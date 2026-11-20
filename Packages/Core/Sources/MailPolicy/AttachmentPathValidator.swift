import Foundation

/// An attachment that passed validation. `path` is the fully resolved location.
public struct ValidatedAttachment: Sendable, Hashable {
    public let path: String
    public let name: String
    public let size: UInt64
}

/// Checks attachment paths against the allowlisted folder (PRD §6). The path must be absolute, contain no `..`
/// component, and after resolving every symlink (`realpath`) lie strictly inside the resolved folder and name a
/// regular file. The check is not atomic with later use; callers hash the file with `AttachmentHasher` (O_NOFOLLOW,
/// one descriptor) when they build the draft snapshot, so a swap after validation changes the send digest.
public struct AttachmentPathValidator: Sendable {
    public let folder: String

    public init(folder: String) { self.folder = folder }

    public init(settings: PolicySettings) { self.folder = settings.attachmentFolder }

    public func validate(_ path: String) throws(PolicyError) -> ValidatedAttachment {
        guard !path.isEmpty else { throw .attachmentRejected(.empty) }
        guard !path.utf8.contains(0) else { throw .attachmentRejected(.containsNUL) }
        guard path.hasPrefix("/") else { throw .attachmentRejected(.notAbsolute) }
        guard !path.split(separator: "/", omittingEmptySubsequences: true).contains("..") else {
            throw .attachmentRejected(.traversal)
        }
        guard folder.hasPrefix("/"), !folder.utf8.contains(0), let resolvedFolder = Self.realPath(folder),
            resolvedFolder != "/"
        else {
            throw .attachmentRejected(.folderUnavailable)
        }
        guard let resolved = Self.realPath(path) else {
            throw .attachmentRejected(errno == ENOENT || errno == ENOTDIR ? .notFound : .ioError)
        }
        guard resolved.hasPrefix(resolvedFolder + "/") else { throw .attachmentRejected(.outsideFolder) }
        var info = stat()
        guard lstat(resolved, &info) == 0 else { throw .attachmentRejected(.ioError) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw .attachmentRejected(.notRegularFile) }
        return ValidatedAttachment(
            path: resolved, name: (resolved as NSString).lastPathComponent, size: UInt64(info.st_size))
    }

    /// `realpath(3)`; nil on failure with `errno` set.
    private static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
