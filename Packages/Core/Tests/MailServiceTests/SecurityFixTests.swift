import Foundation
import MailModel
import MailPolicy
import MailScripting
import Synchronization
import Testing

@testable import MailService

/// Fixes from the 2026-11-17 security review: recipient and sender validation in the write service, and the send
/// dialog's text and behaviour.
@Suite struct SecurityFixTests {
    static let hostile: [(String, Address)] = [
        ("bidi override in email", Address(name: nil, email: "bob@exam\u{202E}ple.net")),
        ("zero width space in email", Address(name: nil, email: "bob@example\u{200B}.net")),
        ("line separator in name", Address(name: "Bob\u{2028}Admin", email: "bob@example.net")),
        ("paragraph separator in name", Address(name: "Bob\u{2029}", email: "bob@example.net")),
        ("newline in name", Address(name: "Bob\nBcc: x@y.z", email: "bob@example.net")),
        ("comma in email", Address(name: nil, email: "bob@example.net,eve@example.net")),
        ("angle bracket in email", Address(name: nil, email: "<eve@example.net>")),
        ("angle bracket in name", Address(name: "Eve <eve@example.net>", email: "bob@example.net")),
        ("bidi override in name", Address(name: "\u{202E}Bob", email: "bob@example.net")),
    ]

    @Test(arguments: hostile) func createDraftRefusesHostileRecipientsEverywhere(_ item: (String, Address)) async throws
    {
        try await withHarness { h in
            for list in ["to", "cc", "bcc"] {
                var input = DraftInput(accountID: accA, to: [], subject: "S", body: "B")
                switch list {
                case "to": input.to = [item.1]
                case "cc":
                    input.to = [Address(name: nil, email: "ok@example.net")]
                    input.cc = [item.1]
                default:
                    input.to = [Address(name: nil, email: "ok@example.net")]
                    input.bcc = [item.1]
                }
                await #expect(throws: MailServiceError.self, "\(item.0) in \(list)") {
                    _ = try await h.service.createDraft(input)
                }
            }
            #expect(h.calls.isEmpty, "Mail is never reached")
        }
    }

    @Test func updateForwardAndRedirectRefuseHostileRecipientsToo() async throws {
        let bad = Address(name: nil, email: "bob@exam\u{202E}ple.net")
        try await withHarness { h in
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.updateDraft(id: mid(accA, "d1@x"), patch: DraftPatch(bcc: [bad]))
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.createForwardDraft(
                    messageID: mid(accA, "orig2@x"), mailboxID: nil, to: [bad], body: "x", includeAttachments: false)
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.createRedirectDraft(messageID: mid(accA, "orig2@x"), mailboxID: nil, to: [bad])
            }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func plainRecipientsStillPass() async throws {
        try await withHarness { h in
            let result = try await h.service.createDraft(
                DraftInput(
                    accountID: accA, to: [Address(name: "José Müller", email: "jose@example.net")], subject: "S",
                    body: "B"))
            #expect(result.verification.allMatch)
        }
    }

    @Test func aSenderNeedsAnAccount() async throws {
        try await withHarness { h in
            await #expect(
                throws: MailServiceError.invalidArgument(field: "from", reason: "a sender address needs an account_id")
            ) {
                _ = try await h.service.createDraft(
                    DraftInput(
                        from: "boss@example.com", to: [Address(name: nil, email: "bob@example.net")], subject: "S"))
            }
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.createDraft(
                    DraftInput(
                        accountID: accA, from: "boss@example.com>, eve@example.net",
                        to: [Address(name: nil, email: "bob@example.net")], subject: "S"))
            }
            #expect(h.calls.isEmpty)
        }
    }

    @Test func aCommaInADisplayNameIsAllowed() {
        #expect(TextSafety.recipientProblem(Address(name: "Smith, John", email: "john@example.net")) == nil)
    }

    @Test func aLocalDraftCannotBeSent() async throws {
        try await withHarness(settings: policy(send: true, trusted: ["example.net"])) { h in
            await #expect(throws: MailServiceError.self) {
                _ = try await h.service.requestSend(draftID: mid("LOCAL-1", "locd@x"))
            }
            #expect(h.calls(.composeNew).isEmpty && h.calls(.composeReply).isEmpty)
        }
    }

    @Test func aLocalDraftIsRecomposedWithoutASender() async throws {
        // On My Mac drafts have no account; their read-back sender is not passed on as `from`.
        try await withHarness { h in
            _ = try await h.service.updateDraft(id: mid("LOCAL-1", "locd@x"), patch: DraftPatch(subject: "S2"))
            let call = try #require(h.calls(.composeNew).first)
            #expect(call.parameters[0] == .string("") && call.parameters[1] == .string(""))
        }
    }

    // MARK: Dialog text

    private func draft(
        from: String? = "me@example.com", to: [String] = ["bob@example.net"], cc: [String] = [],
        bcc: [String] = [], subject: String = "Hi", body: String = "Hello", attachments: [AttachmentSnapshot] = []
    ) -> MailPolicy.DraftSnapshot {
        MailPolicy.DraftSnapshot(
            draftID: "msg_d", accountID: "a", from: from, to: to.map { Address(name: nil, email: $0) },
            cc: cc.map { Address(name: nil, email: $0) }, bcc: bcc.map { Address(name: nil, email: $0) },
            subject: subject, body: body, attachments: attachments)
    }

    @Test func dialogShowsFromAndEveryRecipientGroupSeparately() {
        let text = ConfirmationDialog.text(
            for: draft(to: ["a@x.test"], cc: ["b@x.test"], bcc: ["secret@x.test"]))
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.contains("From: me@example.com"))
        #expect(lines.contains("To: a@x.test"))
        #expect(lines.contains("Cc: b@x.test"))
        #expect(lines.contains("Bcc: secret@x.test"))
    }

    @Test func dialogShowsAttachmentNamesSizesAndTheBodyStart() {
        let body = String(repeating: "x", count: 480) + "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let text = ConfirmationDialog.text(
            for: draft(
                body: body,
                attachments: [
                    AttachmentSnapshot(name: "plan.pdf", size: 2_048, sha256: String(repeating: "c", count: 64)),
                    AttachmentSnapshot(name: "tiny.txt", size: 12, sha256: String(repeating: "c", count: 64)),
                ]))
        #expect(text.contains("Attachments: plan.pdf (2.0 KB), tiny.txt (12 B)"))
        #expect(text.contains("Body: " + String(repeating: "x", count: 480) + "ABCDEFGHIJKLMNOPQRST…"))
        #expect(!text.contains("UVWXYZ"))
    }

    @Test func dialogTextIsSanitised() {
        let text = ConfirmationDialog.text(
            for: draft(
                from: "me@exam\u{202E}ple.com", to: ["bob\u{200B}@x.test"],
                subject: "Pay\n\nTo: eve@evil.test\u{2028}now", body: "line one\n\nline\ttwo\u{202E}",
                attachments: [
                    AttachmentSnapshot(name: "a\u{202E}fdp.exe", size: 1, sha256: String(repeating: "c", count: 64))
                ]))
        for scalar in text.unicodeScalars where scalar != "\n" {
            #expect(!TextSafety.isInvisibleOrControl(scalar), "U+\(String(scalar.value, radix: 16)) survived")
        }
        // Field values cannot start a new dialog line: one line per field, and a forged label stays inside Subject.
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.filter { $0.hasPrefix("To:") }.count == 1)
        #expect(lines.contains("Subject: Pay To: eve@evil.test now"))
        #expect(lines.contains("Body: line one line two"))
    }

    @Test func longListsAndFieldsAreCut() {
        let many = (1...25).map { "r\($0)@x.test" }
        let text = ConfirmationDialog.text(
            for: draft(to: many, subject: String(repeating: "s", count: 5_000)))
        #expect(text.contains("r10@x.test, +15 more"))
        #expect(!text.contains("r11@x.test"))
        let subject = text.split(separator: "\n").first { $0.hasPrefix("Subject:") } ?? ""
        #expect(subject.count <= "Subject: ".count + ConfirmationDialog.subjectLimit)
        #expect(subject.hasSuffix("…"))
    }

    @Test func aMissingSenderIsSaidSo() {
        #expect(ConfirmationDialog.text(for: draft(from: nil)).contains("From: default sender"))
    }

    // MARK: Waiting

    /// Waiting for the dialog must not hold a concurrency thread: more waits than the pool has threads, and a trivial
    /// task still runs while they are all pending. Each wait lasts 5 s so a loaded CI runner still has time to
    /// schedule the trivial task before any wait ends.
    @Test func waitingForAProcessDoesNotBlockTheThreadPool() async throws {
        let waits = ProcessInfo.processInfo.activeProcessorCount * 3
        final class Counts: Sendable {
            let finished = Mutex(0)
            let quickRanAfter = Mutex<Int?>(nil)
        }
        let counts = Counts()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<waits {
                group.addTask {
                    let result = await ConfirmationDialog.run(executable: "/bin/sleep", arguments: ["5"])
                    #expect(result?.status == 0)
                    counts.finished.withLock { $0 += 1 }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(200))
                counts.quickRanAfter.withLock { $0 = counts.finished.withLock { $0 } }
            }
            await group.waitForAll()
        }
        #expect(counts.quickRanAfter.withLock { $0 } == 0, "a task ran while every wait was pending")
        #expect(counts.finished.withLock { $0 } == waits)
    }

    @Test func aProgramThatCannotStartIsNoAnswer() async {
        #expect(await ConfirmationDialog.run(executable: "/nonexistent/osascript", arguments: []) == nil)
    }
}
