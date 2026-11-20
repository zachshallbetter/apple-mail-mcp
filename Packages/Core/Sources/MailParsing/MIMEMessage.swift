/// A parsed RFC 5322 message with its MIME entity tree.
public struct MIMEMessage: Sendable, Equatable {
    /// Inputs larger than this many bytes are rejected by default (256 MiB).
    public static let defaultSizeLimit = 256 * 1_024 * 1_024

    /// The root entity: the message's own headers and body, with ``MIMEPart/children`` below it.
    public let root: MIMEPart
    /// Deviations found while parsing. Empty for a well-formed message.
    public let issues: [ParseIssue]

    /// The message header fields.
    public var headers: HeaderFields { root.headers }

    /// Whether some content is missing (truncated input, an unclosed multipart, a partial `.emlx`).
    public var isPartial: Bool { issues.contains { $0.indicatesPartialContent } }

    /// Parses RFC 5322 message bytes (CRLF or bare LF line ends).
    ///
    /// Header fields are unfolded; MIME entities are split per RFC 2046 and nested through multipart
    /// and `message/rfc822` entities up to a fixed depth. Malformed or truncated input still produces
    /// a message, with ``issues`` describing what was wrong.
    /// - Throws: ``MailParsingError/emptyInput`` for no bytes; ``MailParsingError/inputTooLarge(byteCount:limit:)``
    ///   if `bytes` exceeds `sizeLimit`.
    public static func parse(_ bytes: [UInt8], sizeLimit: Int = defaultSizeLimit) throws -> MIMEMessage {
        guard !bytes.isEmpty else { throw MailParsingError.emptyInput }
        guard bytes.count <= sizeLimit else {
            throw MailParsingError.inputTooLarge(byteCount: bytes.count, limit: sizeLimit)
        }
        var context = ParseContext()
        let root = EntityParser.parse(bytes, depth: 0, context: &context)
        return MIMEMessage(root: root, issues: context.issues)
    }

    /// The `Subject`, RFC 2047 decoded, or nil if absent.
    public var subject: String? { headers.first(named: "subject")?.decodedValue }
    /// The `From` mailboxes.
    public var from: [Mailbox] { mailboxes(in: "from") }
    /// The `To` mailboxes.
    public var to: [Mailbox] { mailboxes(in: "to") }
    /// The `Cc` mailboxes.
    public var cc: [Mailbox] { mailboxes(in: "cc") }

    private func mailboxes(in header: String) -> [Mailbox] {
        headers.values(named: header).flatMap { Mailbox.parseList($0.rawValue) }
    }
}

/// The best text rendition of a message.
public struct TextBody: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// The text of a `text/plain` entity.
        case plain
        /// Text extracted from a `text/html` entity by ``HTMLToText``.
        case html
    }

    public let text: String
    public let source: Source
    /// True if the entity's charset was unknown or its bytes were invalid in it (see ``DecodedText``).
    public let usedCharsetFallback: Bool
}

extension MIMEMessage {
    /// The best text body: the first inline `text/plain` entity (depth-first), else the first inline
    /// `text/html` entity converted to text. An entity is inline when it is not marked
    /// `Content-Disposition: attachment` and has no file name. A `text/plain` entity that is only
    /// whitespace loses to a `text/html` one. Embedded messages are not searched, except when the whole
    /// message is itself a `message/rfc822` entity. Nil if the message has no text entity.
    public var textBody: TextBody? {
        var plain: MIMEPart?
        var html: MIMEPart?
        Self.collectBodyCandidates(root, isRoot: true, plain: &plain, html: &html)
        if let plain {
            let decoded = plain.decodedText()
            if !decoded.text.allSatisfy(\.isWhitespace) || html == nil {
                return TextBody(text: decoded.text, source: .plain, usedCharsetFallback: decoded.usedFallback)
            }
        }
        if let html {
            let decoded = html.decodedText()
            return TextBody(
                text: HTMLToText.convert(decoded.text),
                source: .html,
                usedCharsetFallback: decoded.usedFallback
            )
        }
        return nil
    }

    /// The decoded markup of the first inline `text/html` entity, chosen as for ``textBody``. Nil if there is none.
    public var inlineHTML: String? {
        var plain: MIMEPart?
        var html: MIMEPart?
        Self.collectBodyCandidates(root, isRoot: true, plain: &plain, html: &html)
        return html?.decodedText().text
    }

    private static func collectBodyCandidates(
        _ part: MIMEPart,
        isRoot: Bool,
        plain: inout MIMEPart?,
        html: inout MIMEPart?
    ) {
        if part.isMultipart || (part.isEmbeddedMessage && isRoot) {
            for child in part.children {
                collectBodyCandidates(child, isRoot: false, plain: &plain, html: &html)
                if plain != nil, html != nil { return }
            }
            return
        }
        guard !part.isAttachment else { return }
        switch part.contentType.mimeType {
        case "text/plain": if plain == nil { plain = part }
        case "text/html": if html == nil { html = part }
        default: break
        }
    }
}

/// Metadata for one attachment-like entity.
public struct AttachmentInfo: Sendable, Equatable {
    /// The file name (untrusted text; see ``ContentDisposition/filename``), if any.
    public let filename: String?
    /// The lowercased `type/subtype`.
    public let mimeType: String
    /// The size in bytes after transfer decoding.
    public let size: Int
    /// The `Content-ID` without angle brackets, if any (used by `cid:` references in HTML).
    public let contentID: String?
    /// The `Content-Disposition` type, if the header is present.
    public let disposition: ContentDisposition.Kind?
    /// The entity's position: child indexes from ``MIMEMessage/root``. Resolve with ``MIMEPart/part(at:)``.
    public let path: [Int]
}

extension MIMEPart {
    /// Whether this entity is an attachment rather than message text or a container: a leaf that is
    /// marked `attachment`, has a file name, is not `text/plain` or `text/html`, or is an embedded message.
    var isAttachment: Bool {
        if isMultipart { return false }
        if isEmbeddedMessage { return true }
        if disposition?.kind == .attachment || filename != nil { return true }
        let mimeType = contentType.mimeType
        return mimeType != "text/plain" && mimeType != "text/html"
    }
}

extension MIMEMessage {
    /// Attachment metadata for every attachment entity, in document order, including those inside
    /// embedded messages. Sizes require transfer-decoding each body.
    public var attachments: [AttachmentInfo] {
        var result: [AttachmentInfo] = []
        Self.collectAttachments(root, path: [], into: &result)
        return result
    }

    private static func collectAttachments(_ part: MIMEPart, path: [Int], into result: inout [AttachmentInfo]) {
        if part.isAttachment {
            result.append(
                AttachmentInfo(
                    filename: part.filename,
                    mimeType: part.contentType.mimeType,
                    size: part.decodedSize,
                    contentID: part.contentID,
                    disposition: part.disposition?.kind,
                    path: path
                )
            )
        }
        for (index, child) in part.children.enumerated() {
            collectAttachments(child, path: path + [index], into: &result)
        }
    }
}
