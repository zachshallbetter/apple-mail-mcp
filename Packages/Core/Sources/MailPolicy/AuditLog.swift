import CryptoKit
import Foundation
import MailIdentity

/// How an audited operation ended.
public enum AuditOutcome: String, Sendable, Hashable, CaseIterable {
    case allowed, denied
    case pending, confirmed, declined, expired, sent, failed
    case verified, unverified, unchanged
}

/// Fixed vocabulary for the optional reason. There is no free text, so personal text cannot reach the log.
public enum AuditReason: String, Sendable, Hashable, CaseIterable {
    case readOnly = "read_only"
    case sendDisabled = "send_disabled"
    case accountUnspecified = "account_unspecified"
    case accountNotAllowed = "account_not_allowed"
    case digestMismatch = "digest_mismatch"
    case userDeclined = "user_declined"
    case superseded
    case deadlinePassed = "deadline_passed"
    case sendFailed = "send_failed"
    case verificationFailed = "verification_failed"
    case trustedRecipients = "trusted_recipients"
    /// A snoozed message was moved out of Snoozed before its time, so it was left where it was.
    case movedAway = "moved_away"
    /// A scheduled send's time passed by more than an hour before the agent could send it.
    case missed
}

/// What a digest in the log was computed from.
public enum AuditDigestField: String, Sendable, Hashable, CaseIterable {
    case draft, subject, body, recipients, sender, query, path, name, rule, snooze, schedule, cleanup, journal
}

/// SHA-256 helpers for anything personal. The log stores only the hex.
public enum AuditDigest {
    /// Lower-case hex SHA-256 of the text's UTF-8 bytes.
    public static func sha256Hex(_ text: String) -> String {
        hex(SHA256.hash(data: Array(text.utf8)))
    }

    /// Lower-case hex SHA-256 over the canonical (length-prefixed) encoding of several strings.
    public static func sha256Hex(fields: [String]) throws(PolicyError) -> String {
        let bytes: [UInt8]
        do {
            bytes = try CanonicalSerializer.serialize(fields)
        } catch {
            throw .digestUnavailable
        }
        return hex(SHA256.hash(data: bytes))
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// One audit record. Only identifiers, digests and fixed vocabularies; validated when appended.
public struct AuditEntry: Sendable, Hashable {
    public var operation: WriteOperation
    public var outcome: AuditOutcome
    /// Opaque IDs (`msg_…`, `mbx_…`, `cfm_…`): 1–128 characters from `[A-Za-z0-9_.:-]`.
    public var ids: [String]
    /// 64-character lower-case hex digests, keyed by what they cover.
    public var digests: [AuditDigestField: String]
    public var reason: AuditReason?

    public init(
        operation: WriteOperation, outcome: AuditOutcome, ids: [String] = [],
        digests: [AuditDigestField: String] = [:], reason: AuditReason? = nil
    ) {
        self.operation = operation
        self.outcome = outcome
        self.ids = ids
        self.digests = digests
        self.reason = reason
    }
}

public protocol AuditSink: Sendable {
    func append(_ entry: AuditEntry) async throws(PolicyError)
}

public struct AuditLogConfiguration: Sendable, Hashable {
    /// 10 MiB per file and 20 rotated files: a client that loops cannot push the send records out within minutes.
    public static let defaultMaxBytes = 10 * 1_048_576
    public static let defaultMaxRotatedFiles = 20

    public let path: String
    /// A file that would pass this size is rotated first.
    public let maxBytes: Int
    /// How many rotated files (`path.1` newest … `path.N` oldest) are kept.
    public let maxRotatedFiles: Int

    public init(
        path: String, maxBytes: Int = defaultMaxBytes, maxRotatedFiles: Int = defaultMaxRotatedFiles
    ) throws(PolicyError) {
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.hasSuffix("/") else {
            throw .invalidSettings(field: "auditLog.path", reason: "must be an absolute file path")
        }
        guard maxBytes >= 1024 else {
            throw .invalidSettings(field: "auditLog.maxBytes", reason: "must be at least 1024")
        }
        guard (1...100).contains(maxRotatedFiles) else {
            throw .invalidSettings(field: "auditLog.maxRotatedFiles", reason: "must be 1...100")
        }
        self.path = path
        self.maxBytes = maxBytes
        self.maxRotatedFiles = maxRotatedFiles
    }
}

/// Append-only JSON Lines audit log (PRD §6, 0002). One record per line, written in a single `write`:
///
///     {"v":1,"ts":"2026-11-16T09:30:00.000Z","op":"request_send","outcome":"pending","ids":["cfm_…","msg_…"],
///      "digests":{"draft":"<64 hex>","subject":"<64 hex>"},"reason":"…"}
///
/// Keys are in that fixed order, `digests` keys are sorted, and `reason` is omitted when nil (wrapped above; a
/// record has no line break inside). Every value is a constrained string, so nothing needs escaping. The file is
/// created with mode 0600 in one `open` call and refused if it is a symlink, not a regular file, owned by someone
/// else or accessible by group or others. Failures throw; nothing is dropped.
public actor AuditLog: AuditSink {
    private let configuration: AuditLogConfiguration
    private let clock: any PolicyClock
    private var journalAnchorLoaded = false
    private var journalAnchor: String?

    public init(configuration: AuditLogConfiguration, clock: any PolicyClock = SystemPolicyClock()) {
        self.configuration = configuration
        self.clock = clock
    }

    public func append(_ entry: AuditEntry) throws(PolicyError) {
        let line = try Self.encode(entry, timestamp: Self.format(clock.now()))
        let bytes = Array(line.utf8)
        try ensureParentDirectory()
        var fd = try openLog()
        do throws(PolicyError) {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw PolicyError.auditIO(operation: "fstat", errno: errno) }
            if info.st_size > 0, Int(info.st_size) + bytes.count > configuration.maxBytes {
                close(fd)
                fd = -1
                try rotate()
                fd = try openLog()
            }
            try writeAll(fd, bytes)
            guard fsync(fd) == 0 else { throw PolicyError.auditIO(operation: "fsync", errno: errno) }
        } catch {
            if fd >= 0 { close(fd) }
            throw error
        }
        close(fd)
    }

    /// Decision 0028: checkpoint an actions.sqlite generation/revision in the existing fsynced audit format.
    /// A DB-only rollback or missing/rotated anchor fails closed. Rolling back BOTH independent stores cannot be
    /// detected locally and is an explicitly prohibited restore procedure.
    public func advanceOrganizeCheckpoint(from before: String, to after: String) throws(PolicyError) {
        if !journalAnchorLoaded {
            journalAnchor = try loadOrganizeAnchor()
            journalAnchorLoaded = true
        }
        let previous = AuditDigest.sha256Hex(before)
        let next = AuditDigest.sha256Hex(after)
        if let anchor = journalAnchor {
            guard anchor == previous else {
                throw .auditInvalidField("journal rollback or checkpoint mismatch; recovery required")
            }
        } else {
            guard before.hasSuffix(":0") else {
                throw .auditInvalidField("journal checkpoint missing; recovery required")
            }
        }
        if journalAnchor == next { return }
        try append(AuditEntry(operation: .organizeCheckpoint, outcome: .verified, digests: [.journal: next]))
        journalAnchor = next
    }

    private func loadOrganizeAnchor() throws(PolicyError) -> String? {
        for suffix in [""] + (1...configuration.maxRotatedFiles).map({ ".\($0)" }) {
            let fd = open(configuration.path + suffix, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { continue }
                throw .auditIO(operation: "checkpoint-open", errno: errno)
            }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size >= 0,
                info.st_size <= configuration.maxBytes + 65_536
            else {
                close(fd)
                throw .auditInvalidField("unsafe journal checkpoint log")
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let data: Data
            do {
                data = try handle.readToEnd() ?? Data()
                try handle.close()
            } catch { throw .auditIO(operation: "checkpoint-read", errno: EIO) }
            for line in data.split(separator: 10).reversed() {
                let object: [String: Any]
                do {
                    guard let parsed = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                        throw PolicyError.auditInvalidField("invalid checkpoint log")
                    }
                    object = parsed
                } catch { throw .auditInvalidField("invalid checkpoint log") }
                if object["op"] as? String == WriteOperation.organizeCheckpoint.rawValue {
                    guard let digest = (object["digests"] as? [String: String])?["journal"], Self.isValidDigest(digest)
                    else {
                        throw .auditInvalidField("invalid journal checkpoint")
                    }
                    return digest
                }
            }
        }
        return nil
    }

    // MARK: Encoding

    static func encode(_ entry: AuditEntry, timestamp: String) throws(PolicyError) -> String {
        for id in entry.ids where !isValidID(id) { throw .auditInvalidField("id") }
        for (_, digest) in entry.digests where !isValidDigest(digest) { throw .auditInvalidField("digest") }
        var line = "{\"v\":1,\"ts\":\"\(timestamp)\",\"op\":\"\(entry.operation.rawValue)\""
        line += ",\"outcome\":\"\(entry.outcome.rawValue)\""
        line += ",\"ids\":[" + entry.ids.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        let digests = entry.digests.sorted { $0.key.rawValue < $1.key.rawValue }
        line += ",\"digests\":{" + digests.map { "\"\($0.key.rawValue)\":\"\($0.value)\"" }.joined(separator: ",") + "}"
        if let reason = entry.reason { line += ",\"reason\":\"\(reason.rawValue)\"" }
        return line + "}\n"
    }

    /// IDs the log accepts: 1 to 128 bytes of letters, digits, `_`, `.`, `:` and `-`.
    public static func isValidID(_ id: String) -> Bool {
        let bytes = id.utf8
        guard (1...128).contains(bytes.count) else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x5F || byte == 0x2E || byte == 0x3A || byte == 0x2D
        }
    }

    static func isValidDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: File handling

    private func ensureParentDirectory() throws(PolicyError) {
        let parent = (configuration.path as NSString).deletingLastPathComponent
        var info = stat()
        if lstat(parent, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else {
                throw .auditInsecureFile(reason: "parent is not a directory")
            }
            return
        }
        guard errno == ENOENT else { throw .auditIO(operation: "lstat", errno: errno) }
        do {
            try FileManager.default.createDirectory(
                atPath: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .auditIO(operation: "mkdir", errno: Int32((error as NSError).code))
        }
    }

    private func openLog() throws(PolicyError) -> Int32 {
        let fd = open(configuration.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .auditIO(operation: "open", errno: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            throw .auditIO(operation: "fstat", errno: code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw .auditInsecureFile(reason: "not a regular file")
        }
        guard info.st_uid == geteuid() else {
            close(fd)
            throw .auditInsecureFile(reason: "owned by another user")
        }
        guard (info.st_mode & 0o077) == 0 else {
            close(fd)
            throw .auditInsecureFile(reason: "accessible by group or others")
        }
        return fd
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws(PolicyError) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer in
                write(fd, buffer.baseAddress! + offset, bytes.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw .auditIO(operation: "write", errno: errno)
            }
            offset += written
        }
    }

    /// `path.N-1` → `path.N` … `path.1` → `path.2`, then `path` → `path.1`. The oldest file is replaced.
    private func rotate() throws(PolicyError) {
        let path = configuration.path
        var index = configuration.maxRotatedFiles - 1
        while index >= 1 {
            try renameIfPresent(from: "\(path).\(index)", to: "\(path).\(index + 1)")
            index -= 1
        }
        try renameIfPresent(from: path, to: "\(path).1")
    }

    private func renameIfPresent(from: String, to: String) throws(PolicyError) {
        guard rename(from, to) == 0 || errno == ENOENT else { throw .auditIO(operation: "rename", errno: errno) }
    }
}
