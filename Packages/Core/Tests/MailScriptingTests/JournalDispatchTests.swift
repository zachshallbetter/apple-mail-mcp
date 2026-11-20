import Foundation
import MailModel
import Synchronization
import Testing

@testable import MailScripting

@Suite struct JournalDispatchTests {
    @Test func lastBoundaryRefusesWritesWithoutExecutingButAllowsReadOnlyObservation() async throws {
        let executor = RecordingScriptExecutor()
        let runner = MailScriptRunner(
            executor: executor,
            beforeDispatch: { (handler) async throws(MailServiceError) in
                if !handler.isReadOnly { throw .sourceBusy }
            })
        for handler in [ScriptHandler.moveMessage, .composeNew, .trashMessage, .setState] {
            await #expect(throws: MailServiceError.sourceBusy) { try await runner.call(handler, []) }
        }
        #expect(executor.calls.isEmpty)
        _ = try await runner.call(.inspectRelocation, [])
        #expect(executor.calls.count == 1)
    }
}

extension JournalDispatchTests {
    @Test func hostileReadbackCountsNeverOverflowOrVerify() {
        for before in [Int.max, -1] {
            let back = RelocationReadBack(
                destinationBefore: before, destinationAfter: 0, remainingInSource: 0, libraryID: nil)
            #expect(WriteVerifier.moveOutcome(id: "msg_x", readBack: back).status == .unverified)
            #expect(WriteVerifier.copyOutcome(id: "msg_x", readBack: back).status == .unverified)
        }
    }
}
