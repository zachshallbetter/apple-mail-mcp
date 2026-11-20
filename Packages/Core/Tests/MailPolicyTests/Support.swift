import Foundation
import Synchronization

@testable import MailPolicy

final class FakeClock: PolicyClock {
    private let time: Mutex<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { time = Mutex(start) }

    func now() -> Date { time.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { time.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

final class CountingIDs: ConfirmationIDGenerator {
    private let counter = Mutex(0)

    func next() -> String {
        counter.withLock { value in
            value += 1
            return "cfm_test\(value)"
        }
    }
}

actor MemorySink: AuditSink {
    private(set) var entries: [AuditEntry] = []
    private var failing = false

    func setFailing(_ value: Bool) { failing = value }

    func append(_ entry: AuditEntry) throws(PolicyError) {
        if failing { throw .auditIO(operation: "test", errno: 5) }
        entries.append(entry)
    }
}

/// Creates a unique temporary directory (resolved), runs `body`, and removes it.
func withTemporaryDirectory<T>(_ body: (String) async throws -> T) async throws -> T {
    let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("mailpolicy-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: base) }
    let resolved = realpath(base, nil).map { pointer -> String in
        defer { free(pointer) }
        return String(cString: pointer)
    }
    return try await body(resolved ?? base)
}
