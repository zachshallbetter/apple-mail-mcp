import Foundation
import MailModel
import Testing

@testable import MailPolicy

private func permissions(_ path: String) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    return (attributes[.posixPermissions] as? Int) ?? -1
}

private func lines(_ path: String) throws -> [String] {
    try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
}

@Suite struct AuditLogTests {
    private let digest = String(repeating: "ab", count: 32)

    @Test func goldenRecordFormat() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir + "/audit.jsonl"
            let log = AuditLog(configuration: try AuditLogConfiguration(path: path), clock: FakeClock())
            try await log.append(
                AuditEntry(
                    operation: .requestSend, outcome: .pending, ids: ["cfm_1", "msg_2"],
                    digests: [.subject: digest, .draft: digest], reason: nil))
            try await log.append(AuditEntry(operation: .trashMessages, outcome: .denied, reason: .readOnly))
            let written = try lines(path)
            // 1_800_000_000 is 2027-01-15T08:00:00Z.
            #expect(
                written[0]
                    == #"{"v":1,"ts":"2027-01-15T08:00:00.000Z","op":"request_send","outcome":"pending","ids":["cfm_1","msg_2"],"digests":{"draft":"\#(digest)","subject":"\#(digest)"}}"#
            )
            #expect(
                written[1]
                    == #"{"v":1,"ts":"2027-01-15T08:00:00.000Z","op":"trash_messages","outcome":"denied","ids":[],"digests":{},"reason":"read_only"}"#
            )
            for line in written {
                let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                #expect(object["v"] as? Int == 1)
            }
        }
    }

    @Test func fileIsCreated0600AndDirectory0700() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir + "/nested/logs/audit.jsonl"
            let log = AuditLog(configuration: try AuditLogConfiguration(path: path))
            try await log.append(AuditEntry(operation: .createDraft, outcome: .allowed))
            #expect(try permissions(path) == 0o600)
            #expect(try permissions(dir + "/nested/logs") == 0o700)
        }
    }

    @Test func appendsAndNeverTruncates() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir + "/audit.jsonl"
            let config = try AuditLogConfiguration(path: path)
            for _ in 0..<3 {
                let log = AuditLog(configuration: config)
                try await log.append(AuditEntry(operation: .createDraft, outcome: .allowed))
            }
            #expect(try lines(path).count == 3)
        }
    }

    @Test func noBodySubjectOrAddressTextIsWritten() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir + "/audit.jsonl"
            let log = AuditLog(configuration: try AuditLogConfiguration(path: path))
            let sink: any AuditSink = log
            let registry = SendConfirmationRegistry(settings: try PolicySettings(), audit: sink, ids: CountingIDs())
            let draft = DraftSnapshot(
                draftID: "msg_d1", accountID: "acct", from: "sender.private@example.com",
                to: [Address(name: "Alice Private", email: "alice.private@example.com")],
                cc: [Address(name: nil, email: "carol.private@example.org")],
                subject: "Confidential Merger Plans", body: "The BODY-SENTINEL-TEXT must not leak",
                attachments: [
                    AttachmentSnapshot(name: "salary-sheet.pdf", size: 1, sha256: String(repeating: "b", count: 64))
                ])
            let id = try await registry.request(draft).confirmationID
            _ = try await registry.confirm(confirmationID: id, current: draft)
            _ = try await registry.recordFailed(confirmationID: id, error: .mailUnavailable(reason: "REASON-SENTINEL"))
            try await log.append(
                AuditEntry(
                    operation: .moveMessages, outcome: .verified, ids: ["msg_1"],
                    digests: [.query: AuditDigest.sha256Hex("from:private@example.com")]))
            let contents = try String(contentsOfFile: path, encoding: .utf8)
            #expect(!contents.isEmpty)
            for forbidden in [
                "Confidential", "Merger", "BODY-SENTINEL", "private", "example.com", "example.org", "Alice", "salary",
                "REASON-SENTINEL", "@",
            ] {
                #expect(!contents.contains(forbidden), "log leaked \(forbidden)")
            }
            #expect(contents.contains(AuditDigest.sha256Hex("Confidential Merger Plans")))
        }
    }

    @Test func rejectsIDsThatCouldCarryPersonalText() async throws {
        try await withTemporaryDirectory { dir in
            let log = AuditLog(configuration: try AuditLogConfiguration(path: dir + "/a.jsonl"))
            for bad in ["", "a b", "alice@example.com", "x\"y", "x\ny", String(repeating: "a", count: 129), "é"] {
                await #expect(throws: PolicyError.auditInvalidField("id")) {
                    try await log.append(AuditEntry(operation: .createDraft, outcome: .allowed, ids: [bad]))
                }
            }
            for bad in ["", "ABCD", String(repeating: "g", count: 64), String(repeating: "a", count: 63)] {
                await #expect(throws: PolicyError.auditInvalidField("digest")) {
                    try await log.append(AuditEntry(operation: .createDraft, outcome: .allowed, digests: [.body: bad]))
                }
            }
            #expect(!FileManager.default.fileExists(atPath: dir + "/a.jsonl"))
        }
    }

    @Test func rotatesBySizeAndKeepsAtMostNFiles() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir + "/audit.jsonl"
            let config = try AuditLogConfiguration(path: path, maxBytes: 1024, maxRotatedFiles: 2)
            let log = AuditLog(configuration: config)
            let entry = AuditEntry(
                operation: .requestSend, outcome: .pending, ids: ["cfm_1"], digests: [.draft: digest])
            for _ in 0..<40 { try await log.append(entry) }
            let fm = FileManager.default
            #expect(fm.fileExists(atPath: path))
            #expect(fm.fileExists(atPath: path + ".1"))
            #expect(fm.fileExists(atPath: path + ".2"))
            #expect(!fm.fileExists(atPath: path + ".3"))
            for file in [path, path + ".1", path + ".2"] {
                #expect(try permissions(file) == 0o600)
                #expect(try Data(contentsOf: URL(fileURLWithPath: file)).count <= 1024)
            }
            #expect(try lines(path).count >= 1)
        }
    }

    @Test func singleRotatedFileIsReplaced() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir + "/audit.jsonl"
            let log = AuditLog(configuration: try AuditLogConfiguration(path: path, maxBytes: 1024, maxRotatedFiles: 1))
            let entry = AuditEntry(operation: .requestSend, outcome: .pending, digests: [.draft: digest])
            for _ in 0..<30 { try await log.append(entry) }
            #expect(FileManager.default.fileExists(atPath: path + ".1"))
            #expect(!FileManager.default.fileExists(atPath: path + ".2"))
        }
    }

    @Test func refusesLooseOrForeignFiles() async throws {
        try await withTemporaryDirectory { dir in
            let path = dir + "/audit.jsonl"
            #expect(FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o644]))
            let log = AuditLog(configuration: try AuditLogConfiguration(path: path))
            await #expect(throws: PolicyError.auditInsecureFile(reason: "accessible by group or others")) {
                try await log.append(AuditEntry(operation: .createDraft, outcome: .allowed))
            }
            #expect(try lines(path).isEmpty)
        }
    }

    @Test func refusesSymlinkAndDirectoryLogPaths() async throws {
        try await withTemporaryDirectory { dir in
            let target = dir + "/target.txt"
            #expect(
                FileManager.default.createFile(atPath: target, contents: nil, attributes: [.posixPermissions: 0o600]))
            try FileManager.default.createSymbolicLink(atPath: dir + "/link.jsonl", withDestinationPath: target)
            let linked = AuditLog(configuration: try AuditLogConfiguration(path: dir + "/link.jsonl"))
            await #expect(throws: PolicyError.auditIO(operation: "open", errno: ELOOP)) {
                try await linked.append(AuditEntry(operation: .createDraft, outcome: .allowed))
            }
            try FileManager.default.createDirectory(atPath: dir + "/dir.jsonl", withIntermediateDirectories: false)
            let directory = AuditLog(configuration: try AuditLogConfiguration(path: dir + "/dir.jsonl"))
            await #expect(throws: PolicyError.self) {
                try await directory.append(AuditEntry(operation: .createDraft, outcome: .allowed))
            }
            #expect(try String(contentsOfFile: target, encoding: .utf8).isEmpty)
        }
    }

    @Test func configurationValidation() {
        #expect(throws: PolicyError.self) { try AuditLogConfiguration(path: "relative.jsonl") }
        #expect(throws: PolicyError.self) { try AuditLogConfiguration(path: "/tmp/") }
        #expect(throws: PolicyError.self) { try AuditLogConfiguration(path: "/tmp/a", maxBytes: 10) }
        #expect(throws: PolicyError.self) { try AuditLogConfiguration(path: "/tmp/a", maxRotatedFiles: 0) }
    }

    @Test func sha256Helpers() throws {
        #expect(AuditDigest.sha256Hex("Hello") == "185f8db32271fe25f561a6fc938b2e264306ec304eda518007d1764826381969")
        #expect(AuditDigest.sha256Hex("Café") == "73473dcc12b763085904a5279d048c4d5b3b008c46f1f32443b99de04aa83a14")
        #expect(try AuditDigest.sha256Hex(fields: ["ab", "c"]) != AuditDigest.sha256Hex(fields: ["a", "bc"]))
    }

    @Test func defaultRetentionHoldsTenMebibytesInTwentyFiles() throws {
        let config = try AuditLogConfiguration(path: "/tmp/x/audit.log")
        #expect(config.maxBytes == 10 * 1_048_576 && config.maxRotatedFiles == 20)
    }
}
