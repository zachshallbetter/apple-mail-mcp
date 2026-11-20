import Foundation
import MailModel
import Testing

@testable import MailIndex

@Suite struct StatusProviderTests {
    @Test func liveInfoIsReadAtEachStatusCall() async throws {
        try await withTemporaryDirectory { dir in
            let store = try makeStore(in: dir)
            let calls = Counter()
            let service = MailIndexService(
                store: store,
                infoProvider: {
                    calls.increment()
                    return ServerStatusInfo(
                        serverVersion: "9.9.9", permissions: [.fullDiskAccess: .granted, .automationMail: .denied],
                        mailDataVersion: "V10", sendPolicyEnabled: true, readOnly: false)
                })
            let status = try await service.status()
            #expect(status.serverVersion == "9.9.9" && status.mailDataVersion == "V10")
            #expect(status.permissions[.fullDiskAccess] == .granted && status.permissions[.automationMail] == .denied)
            #expect(status.readOnly == false && status.sendPolicyEnabled)
            _ = try await service.status()
            #expect(calls.count == 2)
        }
    }

    @Test func withoutAProviderTheServiceIsReadOnly() async throws {
        try await withTemporaryDirectory { dir in
            let status = try await makeService(try makeStore(in: dir)).status()
            #expect(status.readOnly)
        }
    }
}

/// Thread-safe counter for escaping closures.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
