import Foundation
import MailModel
import Testing

@testable import MailScripting

@Suite struct VerificationTests {
    private func snapshot(
        subject: String = "S", to: [Address] = [Address(name: "A", email: "A@Example.com")], cc: [Address] = [],
        bcc: [Address] = [], body: String = "Hello", attachments: [String] = [], headers: String = ""
    ) -> DraftSnapshot {
        DraftSnapshot(
            libraryID: 1, messageIDHeader: "d@x", subject: subject, sender: "me", to: to, cc: cc, bcc: bcc, body: body,
            attachmentNames: attachments, headers: headers)
    }

    @Test func fullMatchIsAllMatch() {
        let expected = DraftExpectation(
            to: [Address(name: nil, email: "a@example.com")], subject: "S", body: "Hello\n",
            attachmentPaths: ["/x/f.pdf"])
        let result = DraftVerifier.verify(expected, against: snapshot(body: "Hello\r\n", attachments: ["f.pdf"]))
        #expect(result.allMatch)
        #expect(result.threadingHeadersMatch == nil)
    }

    @Test func eachFieldMismatchIsReported() {
        let base = DraftExpectation(to: [Address(name: nil, email: "a@example.com")], subject: "S", body: "Hello")
        #expect(
            !DraftVerifier.verify(base, against: snapshot(to: [Address(name: nil, email: "z@example.com")]))
                .recipientsMatch)
        #expect(
            !DraftVerifier.verify(base, against: snapshot(cc: [Address(name: nil, email: "c@example.com")]))
                .recipientsMatch)
        #expect(!DraftVerifier.verify(base, against: snapshot(subject: "T")).subjectMatches)
        #expect(!DraftVerifier.verify(base, against: snapshot(body: "Hello there")).bodyDigestMatches)
        #expect(!DraftVerifier.verify(base, against: snapshot(attachments: ["extra.txt"])).attachmentsMatch)
        #expect(!DraftVerifier.verify(base, against: snapshot(subject: "T")).allMatch)
    }

    @Test func prefixModeAllowsQuotedOriginalAndSignature() {
        let expected = DraftExpectation(to: nil, subject: nil, body: "Thanks!", bodyMatch: .prefix)
        let result = DraftVerifier.verify(expected, against: snapshot(body: "Thanks!\n\nOn Mon, Ann wrote:\n> hi"))
        #expect(result.bodyDigestMatches && result.recipientsMatch && result.subjectMatches)
        let wrong = DraftVerifier.verify(expected, against: snapshot(body: "Not thanks\n> hi"))
        #expect(!wrong.bodyDigestMatches)
        let noTo = DraftVerifier.verify(expected, against: snapshot(to: []))
        #expect(!noTo.recipientsMatch)
    }

    @Test func threadingHeadersMustNameTheOriginalInBothFields() {
        let headers =
            "From: me\r\nIn-Reply-To: <orig@x>\r\nReferences: <a@x>\r\n <orig@x>\r\nSubject: Re: S\r\n\r\nIn-Reply-To: <ignored>"
        let good = DraftExpectation(to: nil, subject: nil, bodyMatch: .prefix, inReplyTo: "orig@x")
        #expect(DraftVerifier.verify(good, against: snapshot(headers: headers)).threadingHeadersMatch == true)
        let other = DraftExpectation(to: nil, subject: nil, bodyMatch: .prefix, inReplyTo: "other@x")
        #expect(DraftVerifier.verify(other, against: snapshot(headers: headers)).threadingHeadersMatch == false)
        #expect(
            DraftVerifier.verify(good, against: snapshot(headers: "In-Reply-To: <orig@x>")).threadingHeadersMatch
                == false)
        #expect(!DraftVerifier.verify(other, against: snapshot(headers: headers)).allMatch)
    }

    /// With an attachment, Mail stores a blank line as a paragraph holding U+2028 (live run, 2026-11-18); other line
    /// separators read back as line breaks.
    @Test func lineSeparatorsReadBackAsLineBreaks() {
        let sep = "\u{2028}"
        #expect(DraftVerifier.normalizedBody("One\n" + sep + "\nTwo \u{FFFC}") == "One\n\nTwo")
        #expect(DraftVerifier.normalizedBody("One" + sep + "Two") == "One\nTwo")
        #expect(DraftVerifier.normalizedBody("One\u{2029}Two") == "One\nTwo")
        #expect(DraftVerifier.bodyMatches("Accepted\n\nSee you", "Accepted\n" + sep + "\nSee you ", mode: .exact))
        #expect(!DraftVerifier.bodyMatches("Accepted\n\nSee you", "Accepted\nSee you", mode: .exact))
    }

    @Test func digestIsStableSha256() {
        #expect(DraftVerifier.digest("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func stateOutcomes() {
        let off = MessageFlags(read: false, flagged: false, flagColor: nil, junk: false)
        let read = MessageFlags(read: true, flagged: false, flagColor: nil, junk: false)
        let red = MessageFlags(read: true, flagged: true, flagColor: 0, junk: false)
        func status(_ change: MessageStateChange, _ before: MessageFlags, _ after: MessageFlags) -> WriteOutcome.Status
        {
            WriteVerifier.stateOutcome(id: "m", change: change, readBack: StateReadBack(before: before, after: after))
                .status
        }
        #expect(status(MessageStateChange(read: true), off, read) == .verified)
        #expect(status(MessageStateChange(read: true), read, read) == .unchanged)
        #expect(status(MessageStateChange(read: true), off, off) == .unverified)
        #expect(status(MessageStateChange(flagColor: 0), read, red) == .verified)
        #expect(status(MessageStateChange(flagColor: 3), read, red) == .unverified)
        #expect(status(MessageStateChange(flagged: false), red, read) == .verified)
        #expect(status(MessageStateChange(read: true, flagged: true), off, read) == .unverified)
    }

    @Test func relocationOutcomes() {
        func back(_ b: Int, _ a: Int, _ r: Int) -> RelocationReadBack {
            RelocationReadBack(destinationBefore: b, destinationAfter: a, remainingInSource: r, libraryID: nil)
        }
        #expect(WriteVerifier.moveOutcome(id: "m", readBack: back(0, 1, 0)).status == .verified)
        #expect(WriteVerifier.moveOutcome(id: "m", readBack: back(0, 1, 1)).status == .unverified)
        #expect(WriteVerifier.moveOutcome(id: "m", readBack: back(0, 0, 0)).status == .unverified)
        #expect(WriteVerifier.moveOutcome(id: "m", readBack: back(0, 0, 0), sameMailbox: true).status == .unchanged)
        #expect(WriteVerifier.copyOutcome(id: "m", readBack: back(0, 1, 1)).status == .verified)
        #expect(WriteVerifier.copyOutcome(id: "m", readBack: back(0, 1, 0)).status == .unverified)
        let failed = WriteVerifier.failedOutcome(id: "m", error: .notFound(id: "m"))
        #expect(failed.status == .failed && failed.error == .notFound(id: "m"))
    }
}
