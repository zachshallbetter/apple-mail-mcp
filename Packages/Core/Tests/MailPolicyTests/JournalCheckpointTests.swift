import Foundation
import MailModel
import Testing

@testable import MailPolicy

@Suite struct JournalCheckpointTests {
    func withLog(_ body: (AuditLog, AuditLogConfiguration) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = try AuditLogConfiguration(
            path: dir.appendingPathComponent("audit.log").path, maxBytes: 1024, maxRotatedFiles: 2)
        try await body(AuditLog(configuration: config), config)
    }
    @Test func missingAnchorCannotBlessAnExistingRevision() async throws {
        try await withLog { log, _ in
            await #expect(throws: PolicyError.self) {
                try await log.advanceOrganizeCheckpoint(from: "generation:2", to: "generation:3")
            }
        }
    }
    @Test func mismatchAndTruncatedLogFailClosed() async throws {
        try await withLog { log, config in
            try await log.advanceOrganizeCheckpoint(from: "g:0", to: "g:1")
            await #expect(throws: PolicyError.self) { try await log.advanceOrganizeCheckpoint(from: "g:0", to: "g:2") }
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: config.path))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("{broken".utf8))
            try handle.close()
            let reopened = AuditLog(configuration: config)
            await #expect(throws: PolicyError.self) {
                try await reopened.advanceOrganizeCheckpoint(from: "g:1", to: "g:1")
            }
        }
    }
    @Test func expiredAuditAnchorRefusesRatherThanForgettingTheJournal() async throws {
        try await withLog { log, config in
            try await log.advanceOrganizeCheckpoint(from: "g:0", to: "g:1")
            for _ in 0..<100 {
                try await log.append(AuditEntry(operation: .planBatch, outcome: .allowed, ids: ["msg_synthetic"]))
            }
            let reopened = AuditLog(configuration: config)
            await #expect(throws: PolicyError.self) {
                try await reopened.advanceOrganizeCheckpoint(from: "g:1", to: "g:1")
            }
        }
    }
}
