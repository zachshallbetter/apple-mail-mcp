import Darwin
import Foundation
import MailModel

/// Advisory ownership for journal-aware processes. Old binaries do not honor this lock and must be excluded by
/// rollout procedure. The descriptor lives until deinit; no method closes it while another thread uses it.
public final class JournalWriterLease: @unchecked Sendable {
    private let descriptor: Int32
    private let path: String
    private let device: dev_t
    private let inode: ino_t

    public init(path: String) throws(MailServiceError) {
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .internalError(reason: "cannot open journal writer lease") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_nlink == 1, info.st_mode & 0o077 == 0
        else {
            close(fd)
            throw .policyDenied(reason: "unsafe journal writer lease")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw .sourceBusy
        }
        descriptor = fd
        self.path = path
        device = info.st_dev
        inode = info.st_ino
    }

    public func validate() throws(MailServiceError) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_dev == device, info.st_ino == inode,
            info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0
        else {
            throw .policyDenied(reason: "journal writer lease replaced; recovery required")
        }
    }

    deinit { close(descriptor) }
}
