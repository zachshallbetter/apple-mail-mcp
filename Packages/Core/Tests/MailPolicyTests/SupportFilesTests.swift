import Foundation
import Testing

@testable import MailPolicy

@Suite struct SupportFilesTests {
    private func mode(_ path: String) throws -> Int {
        var info = stat()
        guard stat(path, &info) == 0 else { throw PolicyError.auditIO(operation: "stat", errno: errno) }
        return Int(info.st_mode & 0o777)
    }

    @Test func aLooseDirectoryIsTightenedToOwnerOnly() async throws {
        try await withTemporaryDirectory { dir in
            let support = dir + "/support"
            try FileManager.default.createDirectory(
                atPath: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            #expect(try mode(support) == 0o755)
            try SupportFiles.restrictDirectory(support)
            #expect(try mode(support) == 0o700)
        }
    }

    @Test func aLooseFileIsTightenedAndAMissingOneIsFine() async throws {
        try await withTemporaryDirectory { dir in
            let file = dir + "/index.sqlite"
            #expect(
                FileManager.default.createFile(
                    atPath: file, contents: Data("x".utf8), attributes: [.posixPermissions: 0o644]))
            try SupportFiles.restrictFile(file)
            #expect(try mode(file) == 0o600)
            try SupportFiles.restrictFile(dir + "/index.sqlite-wal")
        }
    }

    @Test func aSymlinkIsNotFollowedOrTightened() async throws {
        try await withTemporaryDirectory { dir in
            let target = dir + "/target"
            #expect(
                FileManager.default.createFile(atPath: target, contents: Data(), attributes: [.posixPermissions: 0o644])
            )
            try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: target)
            #expect(throws: PolicyError.self) { try SupportFiles.restrictFile(dir + "/link") }
            #expect(try mode(target) == 0o644)
        }
    }

    @Test func aSettingsFileOthersCanWriteIsRefused() async throws {
        try await withTemporaryDirectory { dir in
            let file = dir + "/settings.json"
            #expect(
                FileManager.default.createFile(
                    atPath: file, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o600]))
            try SupportFiles.checkSettingsFile(file)
            try SupportFiles.checkSettingsFile(dir + "/absent.json")
            for loose in [0o620, 0o602, 0o666, 0o660] {
                chmod(file, mode_t(loose))
                #expect(throws: PolicyError.self, "mode \(String(loose, radix: 8))") {
                    try SupportFiles.checkSettingsFile(file)
                }
            }
            chmod(file, 0o644)  // readable by others is fine; writable is the problem
            try SupportFiles.checkSettingsFile(file)
        }
    }
}
