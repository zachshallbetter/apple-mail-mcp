import Foundation
import MailModel
import Testing

@testable import MailScripting

/// Decision 0022: follow-up reminders go to Reminders, whose refusal is its own permission.
@Suite struct ReminderBridgeTests {
    @Test func createSendsNameBodyAndOffsetAndReturnsTheID() async throws {
        let (bridge, executor) = makeBridge { _ in .list([.string("ok"), .string("x-apple-reminder://A")]) }
        let id = try await bridge.createReminder(
            name: "Follow up: Lease", body: "message://%3Cm@x%3E", secondsFromNow: 90)
        #expect(id == "x-apple-reminder://A")
        let call = try #require(executor.calls.first)
        #expect(call.handler == .createReminder)
        #expect(call.parameters == [.string("Follow up: Lease"), .string("message://%3Cm@x%3E"), .int(90)])
    }

    @Test func aRefusedAppleEventIsTheRemindersPermission() async {
        let (bridge, _) = makeBridge { _ throws(ScriptExecutionError) in
            throw .appleEvent(code: -1743, message: "Not authorized to send Apple events to Reminders.")
        }
        await #expect(throws: MailServiceError.permissionMissing(.reminders)) {
            _ = try await bridge.createReminder(name: "n", body: "b", secondsFromNow: 60)
        }
        await #expect(throws: MailServiceError.permissionMissing(.reminders)) {
            try await bridge.deleteReminder(id: "x-apple-reminder://A")
        }
    }

    @Test func aReminderAlreadyGoneCountsAsDeleted() async throws {
        let (bridge, _) = makeBridge { _ in .list([.string("not_found")]) }
        try await bridge.deleteReminder(id: "x-apple-reminder://A")
    }
}
