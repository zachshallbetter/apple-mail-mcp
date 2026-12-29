import Foundation
import MailModel
import Testing

@testable import MailPolicy

@Suite struct JournalWriterLeaseTests {
    @Test func secondWriterAndReplacedLeaseAreRefused() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("writer-lock").path
        let first = try JournalWriterLease(path: path)
        try first.validate()
        #expect(throws: MailServiceError.sourceBusy) { try JournalWriterLease(path: path) }
        try FileManager.default.removeItem(atPath: path)
        #expect(throws: MailServiceError.self) { try first.validate() }
    }
    @Test func symlinksAreNotFollowed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("writer-lock").path
        try FileManager.default.createSymbolicLink(
            atPath: path, withDestinationPath: dir.appendingPathComponent("target").path)
        #expect(throws: MailServiceError.self) { try JournalWriterLease(path: path) }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("target").path))
    }
}

extension JournalWriterLeaseTests {
    @Test func crossProcessLeaseRejectsCooperatorsButCannotExcludeAnOldWriter() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("writer-lock").path
        let lease = try JournalWriterLease(path: path)
        defer { withExtendedLifetime(lease) {} }
        func run(_ script: String, _ args: [String]) throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-c", script] + args
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }
        let cooperating = try run(
            """
            import fcntl,sys
            with open(sys.argv[1], 'r+') as f:
                try: fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError: sys.exit(42)
            """, [path])
        #expect(cooperating == 42)
        // Deliberate negative capability proof: an old client ignoring the lease can perform its own effect.
        // This writes a synthetic marker only, never accesses Mail or any installed application.
        let marker = dir.appendingPathComponent("legacy-effect").path
        #expect(try run("import pathlib,sys; pathlib.Path(sys.argv[1]).write_text('synthetic')", [marker]) == 0)
        #expect(FileManager.default.fileExists(atPath: marker))
        try lease.validate()
    }

    @Test func kernelBootEvidenceIsStableAndWellFormed() throws {
        let first = try SystemBootSession.current()
        #expect(UUID(uuidString: first) != nil)
        #expect(try SystemBootSession.current() == first)
    }
}
