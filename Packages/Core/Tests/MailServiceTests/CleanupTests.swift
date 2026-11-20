import Foundation
import MailIndex
import MailModel
import MailPolicy
import MailScripting
import Testing

@testable import MailService

/// Decision 0027: standing cleanups, confirmed once, run on a schedule, reviewed and restored.
@Suite struct CleanupTests {
    /// A message from the jobs sender in the Inbox, `hoursAgo` before the harness clock.
    static func job(
        _ row: Int64, hoursAgo: Double, flagged: Bool = false, url: String = inboxURL, header: String? = nil
    )
        -> IngestItem
    {
        let header = header ?? "job\(row)@x"
        let text =
            "Message-ID: <\(header)>\r\nFrom: jobs@example.com\r\nTo: me@example.com\r\nSubject: Jobs \(row)\r\n"
            + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nRoles\r\n"
        return IngestItem(
            source: SourceMessage(
                rowID: row, mailboxURL: url, messageIDHeader: "<\(header)>", subject: "Jobs \(row)",
                from: Address(name: "Jobs", email: "jobs@example.com"),
                to: [Address(name: nil, email: "me@example.com")],
                dateReceived: Date(timeIntervalSince1970: 1_800_000_000 - hoursAgo * 3_600), read: true,
                flagged: flagged, flagColor: flagged ? 1 : nil),
            payload: .rfc822(Array(text.utf8)))
    }

    static let definition = CleanupDefinition(
        name: "Jobs", query: "from:jobs@example.com", mailboxID: bid(accA, inboxURL), keep: .days(1), action: .trash)

    /// Three old job messages (one flagged) and one from the last day.
    static func seed(_ h: Harness) async throws {
        _ = try await h.store.ingest([
            job(50, hoursAgo: 72), job(51, hoursAgo: 48), job(52, hoursAgo: 30, flagged: true), job(53, hoursAgo: 2),
        ])
    }

    /// Confirms a create the way the host app would and returns the saved cleanup.
    static func create(_ h: Harness, _ definition: CleanupDefinition = definition) async throws -> Cleanup {
        let pending = try await h.service.requestCleanupChange(
            CleanupChangeRequest(kind: .create, definition: definition))
        #expect(pending.state == .pendingConfirmation)
        let applied = try #require(await h.service.applyCleanupChange(confirmationID: pending.confirmationID))
        #expect(applied.state == .applied)
        return try #require(applied.cleanup)
    }

    @Test func keepPeriodsFollowTheCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        // Friday 15 January 2027, 00:00 in Los Angeles (08:00 UTC).
        let now = Date(timeIntervalSince1970: 1_800_000_000 + 3_600)
        let start = { (y: Int, m: Int, d: Int) in calendar.date(from: DateComponents(year: y, month: m, day: d))! }
        #expect(CleanupKeep.period(.day).cutoff(now: now, calendar: calendar) == start(2027, 1, 15))
        #expect(CleanupKeep.period(.week).cutoff(now: now, calendar: calendar) == start(2027, 1, 11))
        #expect(CleanupKeep.period(.month).cutoff(now: now, calendar: calendar) == start(2027, 1, 1))
        #expect(CleanupKeep.days(2).cutoff(now: now, calendar: calendar) == now.addingTimeInterval(-172_800))
        #expect(CleanupKeep(parsing: "Week") == .period(.week) && CleanupKeep(parsing: "7") == .days(7))
        #expect(CleanupKeep(parsing: "0") == nil && CleanupKeep(parsing: "fortnight") == nil)
    }

    @Test func previewSkipsFlaggedAndRecentMailAndChangesNothing() async throws {
        try await withHarness { h in
            try await Self.seed(h)
            let preview = try await h.service.previewCleanup(Self.definition)
            #expect(preview.count == 2 && !preview.truncated)
            #expect(preview.samples.map(\.subject.text) == ["Jobs 50", "Jobs 51"])
            #expect(h.calls.isEmpty)
        }
    }

    @Test func aCleanupIsSavedOnlyAfterConfirmationAndRunsThroughTrash() async throws {
        try await withHarness { h in
            try await Self.seed(h)
            let pending = try await h.service.requestCleanupChange(
                CleanupChangeRequest(kind: .create, definition: Self.definition))
            #expect(try await h.service.listCleanups().isEmpty)
            let prompt = try #require(await h.service.cleanupPrompt(confirmationID: pending.confirmationID))
            #expect(prompt.firstRunCount == 2 && prompt.samples.count == 2)
            #expect(prompt.lines.contains("Then: Move to Trash the rest, every hour"))
            await h.service.declineCleanupChange(confirmationID: pending.confirmationID)
            #expect(try await h.service.cleanupChangeStatus(confirmationID: pending.confirmationID).state == .declined)
            #expect(try await h.service.listCleanups().isEmpty)

            let cleanup = try await Self.create(h)
            #expect(cleanup.confirmedCount == 2 && cleanup.state == .active)
            let run = try await h.service.runCleanup(id: cleanup.id)
            #expect(run.moved == 2 && run.skipped.isEmpty)
            #expect(h.calls(.trashMessage).count == 2)
            #expect(await h.audit.outcomes(.createCleanup) == [.pending, .declined, .pending, .verified])
        }
    }

    @Test func aChangeShownForOtherMailIsNotSaved() async throws {
        try await withHarness { h in
            try await Self.seed(h)
            let pending = try await h.service.requestCleanupChange(
                CleanupChangeRequest(kind: .create, definition: Self.definition))
            _ = try await h.store.ingest([Self.job(54, hoursAgo: 90)])
            let status = try #require(await h.service.applyCleanupChange(confirmationID: pending.confirmationID))
            #expect(status.state == .failed && status.cleanup == nil)
            #expect(try await h.service.listCleanups().isEmpty)
        }
    }

    @Test func definitionsAreChecked() async throws {
        try await withHarness { h in
            for (field, definition) in [
                (
                    "mailbox_id",
                    CleanupDefinition(
                        name: "S", query: "x", mailboxID: bid(accA, draftsURL), keep: .days(1), action: .trash)
                ),
                (
                    "mailbox_id",
                    CleanupDefinition(
                        name: "T", query: "x", mailboxID: bid(accA, trashURL), keep: .days(1), action: .archive)
                ),
                (
                    "name",
                    CleanupDefinition(
                        name: " ", query: "x", mailboxID: bid(accA, inboxURL), keep: .days(1), action: .trash)
                ),
                (
                    "query",
                    CleanupDefinition(
                        name: "Q", query: " ", mailboxID: bid(accA, inboxURL), keep: .days(1), action: .trash)
                ),
            ] {
                await #expect(throws: MailServiceError.self, "\(field)") {
                    _ = try await h.service.previewCleanup(definition)
                }
            }
            _ = try await Self.create(h)
            await #expect(
                throws: MailServiceError.invalidArgument(field: "name", reason: "another cleanup has this name")
            ) {
                _ = try await h.service.requestCleanupChange(
                    CleanupChangeRequest(kind: .create, definition: Self.definition))
            }
        }
    }

    @Test func reviewAndRestore() async throws {
        try await withHarness { h in
            try await Self.seed(h)
            let cleanup = try await Self.create(h)
            let run = try await h.service.runCleanup(id: cleanup.id)
            // What the sync engine would see after the moves: each message now has a copy in Trash.
            _ = try await h.store.ingest([
                Self.job(150, hoursAgo: 72, url: trashURL, header: "job50@x"),
                Self.job(151, hoursAgo: 48, url: trashURL, header: "job51@x"),
            ])
            let review = try await h.service.reviewCleanups(period: .day, cleanupID: nil)
            #expect(review.moved == 2 && review.byCleanup == [CleanupCount(key: "Jobs", count: 2)])
            #expect(review.bySender == [CleanupCount(key: "jobs@example.com", count: 2)])
            #expect(review.items.allSatisfy { $0.runID == run.runID && !$0.restored })
            let trashID = bid(accA, trashURL)
            #expect(review.items.allSatisfy { $0.toMailboxID == trashID })

            let restored = try await h.service.restoreCleanupMessages(runID: run.runID, messageIDs: [])
            #expect(restored.outcomes.count == 2)
            #expect(h.calls(.moveMessage).count == 2)
            let after = try await h.service.reviewCleanups(period: .week, cleanupID: cleanup.id)
            #expect(after.items.allSatisfy { $0.restored })
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.restoreCleanupMessages(runID: run.runID, messageIDs: [])
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.restoreCleanupMessages(runID: run.runID, messageIDs: ["msg_x"])
            }
            // The restored messages are back in the Inbox and still old enough, but the next run leaves them there.
            h.clock.advance(3_600)
            let again = try await h.service.runCleanup(id: cleanup.id)
            #expect(again.moved == 0 && again.outcomes.isEmpty)
        }
    }

    @Test func restoredMovesOutliveTheHistoryHorizon() async throws {
        try await withHarness { h in
            try await Self.seed(h)
            let cleanup = try await Self.create(h)
            let start = h.clock.now()
            try await h.timedActions.recordCleanupRun(
                runID: "run_old", cleanup: cleanup, at: start,
                moves: [("msg_kept", "inbox", "trash"), ("msg_pruned", "inbox", "trash")])
            try await h.timedActions.markRestored(runID: "run_old", messageIDs: ["msg_kept"])
            try await h.timedActions.recordCleanupRun(
                runID: "run_new", cleanup: cleanup, at: start.addingTimeInterval(91 * 86_400), moves: [])
            #expect(try await h.timedActions.restoredMessageIDs(cleanupID: cleanup.id) == ["msg_kept"])
            let left = try await h.timedActions.cleanupMoves(since: .distantPast).map(\.messageID)
            #expect(left == ["msg_kept"])
        }
    }

    @Test func aCleanupThatGrowsPausesAndScheduledRunsWaitAnHour() async throws {
        try await withHarness { h in
            try await Self.seed(h)
            let cleanup = try await Self.create(h)
            let first = await h.service.runDueCleanups()
            #expect(first.map(\.moved) == [2])
            h.clock.advance(600)
            #expect(await h.service.runDueCleanups().isEmpty)

            var grown = cleanup
            grown.confirmedCount = 0
            grown.lastRunAt = nil
            try await h.timedActions.saveCleanup(grown)
            _ = try await h.store.ingest((60..<561).map { Self.job(Int64($0), hoursAgo: 100) })
            let paused = try await h.service.runCleanup(id: cleanup.id)
            #expect(paused.skipped == "paused_grew" && paused.moved == 0)
            #expect(try await h.service.listCleanups().first?.state == .pausedGrew)
            h.clock.advance(3_600)
            #expect(await h.service.runDueCleanups().isEmpty)
        }
    }

    @Test func readOnlyModeSkipsScheduledRuns() async throws {
        try await withHarness(settings: policy(readOnly: true)) { h in
            try await Self.seed(h)
            var cleanup = Cleanup(
                id: "cln_ro", definition: Self.definition, accountID: accA, state: .active, confirmedCount: 2,
                createdAt: h.clock.now(), updatedAt: h.clock.now())
            cleanup.lastRunAt = nil
            try await h.timedActions.saveCleanup(cleanup)
            #expect(await h.service.runDueCleanups().isEmpty)
            #expect(h.calls.isEmpty)
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await h.service.runCleanup(id: "cln_ro")
            }
        }
    }
}
