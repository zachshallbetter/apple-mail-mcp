import Foundation

/// Permissions of the files this server keeps (PRD §6): the support directory is owner-only, the index and the audit
/// log are owner-only files, and a settings file that anyone else could write is not trusted, since it decides what
/// may be sent.
public enum SupportFiles {
    /// Sets `path` to 0700. Fails when it is not a directory the caller owns.
    public static func restrictDirectory(_ path: String) throws(PolicyError) {
        try restrict(path, mode: 0o700, directory: true)
    }

    /// Sets `path` to 0600 when it exists; a missing file is fine (SQLite creates its side files on demand).
    public static func restrictFile(_ path: String) throws(PolicyError) {
        var info = stat()
        if lstat(path, &info) != 0, errno == ENOENT { return }
        try restrict(path, mode: 0o600, directory: false)
    }

    private static func restrict(_ path: String, mode: mode_t, directory: Bool) throws(PolicyError) {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw .invalidSettings(field: "supportFiles", reason: "cannot inspect \(path) (errno \(errno))")
        }
        let kind = info.st_mode & S_IFMT
        guard kind == (directory ? S_IFDIR : S_IFREG), info.st_uid == getuid() else {
            throw .invalidSettings(
                field: "supportFiles", reason: "\(path) is not an owned \(directory ? "directory" : "regular file")")
        }
        guard chmod(path, mode) == 0 else {
            throw .invalidSettings(field: "supportFiles", reason: "cannot restrict \(path) (errno \(errno))")
        }
    }

    /// Refuses a settings file that group or others can write, or that someone else owns. A missing file is fine.
    public static func checkSettingsFile(_ path: String) throws(PolicyError) {
        var info = stat()
        guard stat(path, &info) == 0 else {
            if errno == ENOENT { return }
            throw .invalidSettings(field: "settings.json", reason: "cannot be inspected")
        }
        guard info.st_uid == getuid() else {
            throw .invalidSettings(field: "settings.json", reason: "is owned by another user")
        }
        guard info.st_mode & 0o022 == 0 else {
            throw .invalidSettings(field: "settings.json", reason: "is writable by group or others; run chmod 600")
        }
    }
}
