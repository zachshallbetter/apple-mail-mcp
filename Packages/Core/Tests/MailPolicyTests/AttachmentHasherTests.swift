import Foundation
import Testing

@testable import MailPolicy

private func write(_ path: String, _ bytes: Data) throws {
    try bytes.write(to: URL(fileURLWithPath: path))
}

// Expected values come from python3: hashlib.sha256(b"report-bytes"), hashlib.sha256(b""), and
// hashlib.sha256(b"a" * 3_000_000) (spans three 1 MiB read chunks).
@Suite struct AttachmentHasherTests {
    @Test func hashesTheBytesAndReportsTheDescriptorSize() async throws {
        try await withTemporaryDirectory { dir in
            try write(dir + "/r.pdf", Data("report-bytes".utf8))
            try write(dir + "/empty", Data())
            try write(dir + "/big", Data(repeating: 0x61, count: 3_000_000))
            let report = try AttachmentHasher.hash(path: dir + "/r.pdf")
            #expect(report.size == 12)
            #expect(report.sha256 == "8d12e294f5797cd47fa08a550b57015d614d86ec8c869d7af53a935340d2c9b6")
            let empty = try AttachmentHasher.hash(path: dir + "/empty")
            #expect(empty.size == 0)
            #expect(empty.sha256 == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
            let big = try AttachmentHasher.hash(path: dir + "/big")
            #expect(big.size == 3_000_000)
            #expect(big.sha256 == "2a152c894398719c0570f83fac34ac03a0f6e8e474b995c2403aa5434f7b9dd4")
        }
    }

    @Test func aSameSizeSwapChangesTheHash() async throws {
        try await withTemporaryDirectory { dir in
            try write(dir + "/f", Data("AAAA".utf8))
            let before = try AttachmentHasher.hash(path: dir + "/f")
            try write(dir + "/f", Data("BBBB".utf8))
            let after = try AttachmentHasher.hash(path: dir + "/f")
            #expect(before.size == after.size && before.sha256 != after.sha256)
        }
    }

    @Test func refusesSymlinksDirectoriesFifosAndMissingFiles() async throws {
        try await withTemporaryDirectory { dir in
            try write(dir + "/real", Data("x".utf8))
            #expect(symlink(dir + "/real", dir + "/link") == 0)
            #expect(mkfifo(dir + "/fifo", 0o600) == 0)
            #expect(throws: PolicyError.attachmentRejected(.notRegularFile)) {
                try AttachmentHasher.hash(path: dir + "/link")
            }
            #expect(throws: PolicyError.attachmentRejected(.notRegularFile)) {
                try AttachmentHasher.hash(path: dir + "/fifo")
            }
            #expect(throws: PolicyError.attachmentRejected(.notRegularFile)) { try AttachmentHasher.hash(path: dir) }
            #expect(throws: PolicyError.attachmentRejected(.notFound)) {
                try AttachmentHasher.hash(path: dir + "/missing")
            }
            #expect(throws: PolicyError.attachmentRejected(.ioError)) { try AttachmentHasher.hash(path: "") }
        }
    }
}
