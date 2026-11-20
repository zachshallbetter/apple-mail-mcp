import Foundation
import Testing

@testable import MailPolicy

private func write(_ path: String, _ text: String = "data") throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

@Suite struct AttachmentPathValidatorTests {
    @Test func acceptsRegularFileInsideFolder() async throws {
        try await withTemporaryDirectory { dir in
            let folder = dir + "/Attachments"
            try write(folder + "/report.pdf", "12345")
            try write(folder + "/sub/deep.txt", "x")
            let validator = AttachmentPathValidator(folder: folder)
            let ok = try validator.validate(folder + "/report.pdf")
            #expect(ok == ValidatedAttachment(path: folder + "/report.pdf", name: "report.pdf", size: 5))
            #expect(try validator.validate(folder + "/sub/deep.txt").name == "deep.txt")
            #expect(try validator.validate(folder + "//report.pdf").path == folder + "/report.pdf")
        }
    }

    @Test func rejectsTraversal() async throws {
        try await withTemporaryDirectory { dir in
            let folder = dir + "/Attachments"
            try write(folder + "/ok.txt")
            try write(dir + "/secret.txt")
            let validator = AttachmentPathValidator(folder: folder)
            for path in [
                folder + "/../secret.txt", folder + "/sub/../../secret.txt", folder + "/../Attachments/ok.txt",
                "/../" + folder,
            ] {
                #expect(throws: PolicyError.attachmentRejected(.traversal), "\(path)") { try validator.validate(path) }
            }
        }
    }

    @Test func rejectsSymlinkEscapes() async throws {
        try await withTemporaryDirectory { dir in
            let folder = dir + "/Attachments"
            try write(folder + "/ok.txt")
            try write(dir + "/outside/secret.txt")
            let fm = FileManager.default
            try fm.createSymbolicLink(atPath: folder + "/file-link", withDestinationPath: dir + "/outside/secret.txt")
            try fm.createSymbolicLink(atPath: folder + "/dir-link", withDestinationPath: dir + "/outside")
            try fm.createSymbolicLink(atPath: folder + "/rel-link", withDestinationPath: "../outside/secret.txt")
            let validator = AttachmentPathValidator(folder: folder)
            for path in [folder + "/file-link", folder + "/dir-link/secret.txt", folder + "/rel-link"] {
                #expect(throws: PolicyError.attachmentRejected(.outsideFolder), "\(path)") {
                    try validator.validate(path)
                }
            }
        }
    }

    @Test func symlinkInsideFolderIsResolvedAndAccepted() async throws {
        try await withTemporaryDirectory { dir in
            let folder = dir + "/Attachments"
            try write(folder + "/real.txt", "abc")
            try FileManager.default.createSymbolicLink(
                atPath: folder + "/alias.txt", withDestinationPath: folder + "/real.txt")
            let ok = try AttachmentPathValidator(folder: folder).validate(folder + "/alias.txt")
            #expect(ok.path == folder + "/real.txt" && ok.name == "real.txt" && ok.size == 3)
        }
    }

    @Test func symlinkedFolderIsResolvedToo() async throws {
        try await withTemporaryDirectory { dir in
            try write(dir + "/real/ok.txt")
            try FileManager.default.createSymbolicLink(atPath: dir + "/folder-link", withDestinationPath: dir + "/real")
            let validator = AttachmentPathValidator(folder: dir + "/folder-link")
            #expect(try validator.validate(dir + "/folder-link/ok.txt").path == dir + "/real/ok.txt")
            #expect(try validator.validate(dir + "/real/ok.txt").path == dir + "/real/ok.txt")
        }
    }

    @Test func rejectsFilesOutsideTheFolder() async throws {
        try await withTemporaryDirectory { dir in
            let folder = dir + "/Attachments"
            try write(folder + "/ok.txt")
            try write(dir + "/Attachments-evil/x.txt")
            try write(dir + "/other.txt")
            let validator = AttachmentPathValidator(folder: folder)
            for path in [dir + "/other.txt", dir + "/Attachments-evil/x.txt", "/etc/hosts"] {
                #expect(throws: PolicyError.attachmentRejected(.outsideFolder), "\(path)") {
                    try validator.validate(path)
                }
            }
        }
    }

    @Test func rejectsNonRegularFiles() async throws {
        try await withTemporaryDirectory { dir in
            let folder = dir + "/Attachments"
            try FileManager.default.createDirectory(atPath: folder + "/subdir", withIntermediateDirectories: true)
            let validator = AttachmentPathValidator(folder: folder)
            #expect(throws: PolicyError.attachmentRejected(.notRegularFile)) {
                try validator.validate(folder + "/subdir")
            }
            #expect(throws: PolicyError.attachmentRejected(.outsideFolder)) { try validator.validate(folder) }
            let fifo = folder + "/pipe"
            #expect(mkfifo(fifo, 0o600) == 0)
            #expect(throws: PolicyError.attachmentRejected(.notRegularFile)) { try validator.validate(fifo) }
        }
    }

    @Test func rejectsMalformedAndMissing() async throws {
        try await withTemporaryDirectory { dir in
            let folder = dir + "/Attachments"
            try write(folder + "/ok.txt")
            let validator = AttachmentPathValidator(folder: folder)
            #expect(throws: PolicyError.attachmentRejected(.empty)) { try validator.validate("") }
            #expect(throws: PolicyError.attachmentRejected(.notAbsolute)) { try validator.validate("ok.txt") }
            #expect(throws: PolicyError.attachmentRejected(.notAbsolute)) { try validator.validate("~/ok.txt") }
            #expect(throws: PolicyError.attachmentRejected(.containsNUL)) {
                try validator.validate(folder + "/ok.txt\0.png")
            }
            #expect(throws: PolicyError.attachmentRejected(.notFound)) {
                try validator.validate(folder + "/missing.txt")
            }
            let noFolder = AttachmentPathValidator(folder: dir + "/nope")
            #expect(throws: PolicyError.attachmentRejected(.folderUnavailable)) {
                try noFolder.validate(folder + "/ok.txt")
            }
            let root = AttachmentPathValidator(folder: "/")
            #expect(throws: PolicyError.attachmentRejected(.folderUnavailable)) { try root.validate("/etc/hosts") }
        }
    }
}
