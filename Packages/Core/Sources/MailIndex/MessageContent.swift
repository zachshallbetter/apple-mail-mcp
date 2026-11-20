import Foundation
import GRDB
import MailModel
import MailParsing

/// Reads the bytes of Mail's message file for one source copy: `(mailboxURL, sourceRowID) -> .emlx bytes`, or nil
/// when Mail has no file for it. The sync engine, which owns the ROWID-to-file map, supplies it (decision 0005).
public typealias MessageFileReader = @Sendable (_ mailboxURL: String, _ sourceRowID: Int64) async -> [UInt8]?

/// Reads one part Mail keeps in its Attachments folder beside the message file, by source row and IMAP part number
/// (`2`, `1.3`): transfer-decoded bytes, or nil when Mail has no file for it (decision 0025).
public typealias AttachmentPartReader = @Sendable (_ sourceRowID: Int64, _ section: String) async -> [UInt8]?

/// Limits for content read from message files (PRD §6).
public enum MessageContentLimits {
    /// Largest attachment `get_attachment` saves (50 MiB).
    public static let maxSavedAttachmentBytes = 50 * 1_024 * 1_024
    /// Largest attachment text `get_attachment` returns, in characters.
    public static let maxAttachmentTextCharacters = 1_000_000
}

/// Where `get_attachment` in `save` mode may write: one folder, created on demand (PRD §6).
public struct AttachmentSaveFolder: Sendable, Hashable {
    public let path: String

    public init(path: String) { self.path = path }
}

extension MailIndexService {
    /// The parsed message for the chosen copy of `id`, read from Mail's file.
    func loadMessage(id: String, mailboxID: String?) async throws(MailServiceError) -> (
        MIMEMessage, messageBytes: [UInt8], sourceRowID: Int64
    ) {
        guard let reader = messageFile else {
            throw .invalidArgument(field: "format", reason: "message files are not available to this server")
        }
        let scope = scope
        let copy: (url: String, rowID: Int64) = try await mapServiceErrors {
            try await pool.read { db in
                guard
                    let owner = try Row.fetchOne(
                        db, sql: "SELECT rid, account_id FROM messages WHERE id = ?", arguments: [id]),
                    scope.permits(owner["account_id"])
                else { throw MailServiceError.notFound(id: id) }
                let rid: Int64 = owner["rid"]
                var sql = """
                    SELECT mb.url AS url, mm.source_rowid AS rowid FROM message_mailboxes mm
                    JOIN mailboxes mb ON mb.id = mm.mailbox_id WHERE mm.message_rid = ?
                    """
                var arguments: StatementArguments = [rid]
                if let mailboxID {
                    sql += " AND mm.mailbox_id = ?"
                    arguments += [mailboxID]
                }
                sql += " ORDER BY mm.mailbox_id LIMIT 1"
                guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else {
                    throw MailServiceError.notFound(id: id)
                }
                return (row["url"], row["rowid"])
            }
        }
        guard let bytes = await reader(copy.url, copy.rowID) else {
            throw .notFound(id: id)
        }
        do {
            let emlx = try EmlxFile(parsing: bytes)
            return (try emlx.parseMessage(), emlx.messageBytes, copy.rowID)
        } catch {
            throw .internalError(reason: "message file could not be parsed")
        }
    }

    /// The IMAP part number Mail files a part under in its Attachments folder: child positions from 1, joined by
    /// dots, with a single-part message's body as `1`. Nil inside an embedded message, where IMAP numbering differs.
    static func imapSection(_ path: [Int], root: MIMEPart) -> String? {
        if path.isEmpty { return root.isMultipart ? nil : "1" }
        var current = root
        var numbers: [String] = []
        for index in path {
            guard current.isMultipart, current.children.indices.contains(index) else { return nil }
            numbers.append(String(index + 1))
            current = current.children[index]
        }
        return numbers.joined(separator: ".")
    }

    /// Raw headers or the whole source, decoded as UTF-8 with Latin-1 fallback and capped at `MailLimits.maxRawBytes`.
    static func rawText(_ messageBytes: [UInt8], format: MessageFormat) -> (text: String, truncated: Bool) {
        var bytes = messageBytes
        if format == .rawHeaders, let end = headerEnd(bytes) { bytes = Array(bytes[..<end]) }
        let truncated = bytes.count > MailLimits.maxRawBytes
        if truncated { bytes = Array(bytes.prefix(MailLimits.maxRawBytes)) }
        let text = String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
        return (text, truncated)
    }

    /// Offset just past the header block (the first empty line, CRLF or LF).
    static func headerEnd(_ bytes: [UInt8]) -> Int? {
        var index = 0
        while index + 1 < bytes.count {
            if bytes[index] == 0x0A {
                if bytes[index + 1] == 0x0A { return index + 1 }
                if bytes[index + 1] == 0x0D, index + 2 < bytes.count, bytes[index + 2] == 0x0A { return index + 1 }
            }
            index += 1
        }
        return nil
    }

    /// Text of an attachment entity: `text/*` decoded by its charset, HTML converted to plain text. Other types have no
    /// text and are refused rather than guessed.
    /// `decoded` is the part's body from Mail's Attachments folder when the message file left it out.
    static func attachmentText(_ part: MIMEPart, decoded: [UInt8]? = nil, mimeType: String) throws(MailServiceError)
        -> String
    {
        guard mimeType.hasPrefix("text/") || mimeType == "message/rfc822" || mimeType == "application/ics" else {
            throw .invalidArgument(field: "mode", reason: "no text can be extracted from \(mimeType); use mode save")
        }
        var text =
            decoded.map { CharsetDecoder.decode($0, charset: part.contentType.charset).text }
            ?? part.decodedText().text
        if mimeType == "text/html" { text = HTMLToText.convert(text) }
        return String(text.prefix(MessageContentLimits.maxAttachmentTextCharacters))
    }

    /// File name safe to create inside the save folder: no path separators, control, format (bidirectional overrides
    /// and the like) or line-separator characters, and no leading dots.
    static func safeFilename(_ name: String?, index: Int) -> String {
        let cleaned = (name ?? "").unicodeScalars.filter { scalar in
            !TextSafety.isInvisibleOrControl(scalar) && scalar != "/" && scalar != ":" && scalar != "\\"
        }
        var result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        while result.hasPrefix(".") { result.removeFirst() }
        if result.isEmpty { result = "attachment-\(index)" }
        return String(result.prefix(200))
    }

    /// `write(2)` as `save` calls it; tests substitute one that writes short or fails.
    typealias Writer = (_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int

    /// Gatekeeper's mark for a file that came from outside, so macOS asks before opening what a sender chose to send:
    /// `flags;time(hex);agent;`.
    static func quarantineValue(at date: Date = Date()) -> String {
        "0081;\(String(Int(date.timeIntervalSince1970), radix: 16));Apple Mail MCP;"
    }

    /// Writes `bytes` into `folder` under a unique name (never overwriting) with owner-only permissions and the
    /// quarantine attribute. Short writes are continued; a file that could not be written completely or marked is
    /// removed, never left behind.
    static func save(
        _ bytes: [UInt8], name: String, in folder: AttachmentSaveFolder, write: Writer = { Darwin.write($0, $1, $2) }
    ) throws(MailServiceError) -> String {
        let manager = FileManager.default
        do {
            try manager.createDirectory(
                atPath: folder.path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .internalError(reason: "attachment folder could not be created")
        }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for attempt in 0..<1_000 {
            let candidate = attempt == 0 ? name : (ext.isEmpty ? "\(base) \(attempt)" : "\(base) \(attempt).\(ext)")
            let path = (folder.path as NSString).appendingPathComponent(candidate)
            // O_EXCL refuses an existing file or symlink, so nothing outside the folder is ever written.
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            if fd < 0 {
                if errno == EEXIST { continue }
                throw .internalError(reason: "attachment could not be saved")
            }
            defer { close(fd) }
            let mark = quarantineValue()
            var complete = fsetxattr(fd, "com.apple.quarantine", mark, mark.utf8.count, 0, 0) == 0
            var offset = 0
            while complete, offset < bytes.count {
                let written = bytes.withUnsafeBytes { raw -> Int in
                    guard let start = raw.baseAddress else { return -1 }
                    return write(fd, start + offset, bytes.count - offset)
                }
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    complete = false
                }
            }
            guard complete else {
                unlink(path)
                throw .internalError(reason: "attachment could not be saved")
            }
            return path
        }
        throw .internalError(reason: "no free file name for the attachment")
    }
}
