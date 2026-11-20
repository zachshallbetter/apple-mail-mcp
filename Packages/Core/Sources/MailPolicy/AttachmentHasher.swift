import CryptoKit
import Foundation

/// An attachment file read once: the size reported by `fstat` on the descriptor that was hashed, and the SHA-256
/// of the bytes read from that descriptor.
public struct AttachmentContent: Sendable, Hashable {
    public let size: UInt64
    /// Lower-case hex SHA-256 (64 characters).
    public let sha256: String
}

/// Hashes attachment files for the send digest (decision 0014, scheme d2). The file is opened with `O_NOFOLLOW`, and
/// both the size and the bytes come from that one descriptor, so a path swapped after the open cannot make the size
/// and hash describe different files. A file whose length differs from its `fstat` size when the read ends changed
/// while it was read and is refused.
public enum AttachmentHasher {
    private static let chunkSize = 1 << 20

    public static func hash(path: String) throws(PolicyError) -> AttachmentContent {
        guard !path.isEmpty, !path.utf8.contains(0) else { throw .attachmentRejected(.ioError) }
        // O_NONBLOCK keeps a swapped-in FIFO from blocking the open; the regular-file check below refuses it.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw .attachmentRejected(.notFound)
            case ELOOP: throw .attachmentRejected(.notRegularFile)
            default: throw .attachmentRejected(.ioError)
            }
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw .attachmentRejected(.ioError) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw .attachmentRejected(.notRegularFile) }
        let expected = UInt64(info.st_size)

        var hasher = SHA256()
        var total: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, chunkSize) }
            if count < 0 {
                if errno == EINTR { continue }
                throw .attachmentRejected(.ioError)
            }
            if count == 0 { break }
            total += UInt64(count)
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
        }
        guard total == expected else { throw .attachmentRejected(.ioError) }
        return AttachmentContent(size: expected, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}
