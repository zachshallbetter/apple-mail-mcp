import Testing

@testable import MailIdentity

@Suite struct PropertyTests {
    private let account = "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
    private let alphabet = Set("abcdefghijklmnopqrstuvwxyz234567")

    @Test func deterministic() throws {
        let first = try MessageID(accountID: account, messageIDHeader: "<a@b>", fallbackHeaders: nil)
        for _ in 0..<100 {
            let again = try MessageID(accountID: account, messageIDHeader: "<a@b>", fallbackHeaders: nil)
            #expect(again == first)
        }
    }

    @Test func prefixAndLengthFormat() throws {
        let ids = [
            try MessageID(accountID: account, messageIDHeader: "a@b", fallbackHeaders: nil).rawValue,
            try ThreadID(accountID: account, rootMessageID: "a@b").rawValue,
            try MailboxID(accountID: account, mailboxURL: "imap://x/INBOX").rawValue,
        ]
        for (id, prefix) in zip(ids, ["msg_", "thr_", "mbx_"]) {
            #expect(id.hasPrefix(prefix))
            let body = id.dropFirst(prefix.count)
            #expect(body.count == 26)
            #expect(body.allSatisfy { alphabet.contains($0) })
        }
    }

    @Test func fieldOrderAndBoundariesMatter() throws {
        let ab = try CanonicalSerializer.serialize(["a", "b"])
        let ba = try CanonicalSerializer.serialize(["b", "a"])
        let joined = try CanonicalSerializer.serialize(["ab", ""])
        let shifted = try CanonicalSerializer.serialize(["a", "b", ""])
        #expect(ab != ba)
        #expect(ab != joined)
        #expect(ab != shifted)
        let swapped = try MessageID(accountID: "x@y", messageIDHeader: account, fallbackHeaders: nil)
        let straight = try MessageID(accountID: account, messageIDHeader: "x@y", fallbackHeaders: nil)
        #expect(swapped != straight)
    }

    @Test func schemesAndKindsAreSeparated() throws {
        let message = try MessageID(accountID: account, messageIDHeader: "a@b", fallbackHeaders: nil)
        let thread = try ThreadID(accountID: account, rootMessageID: "a@b")
        #expect(message.rawValue.dropFirst(4) != thread.rawValue.dropFirst(4))
    }

    @Test func normalization() {
        #expect(normalizeMessageID("  <A@b>  ") == "A@b")
        #expect(normalizeMessageID("A@b") == "A@b")
        #expect(normalizeMessageID("<>") == "")
        #expect(normalizeMessageID("<") == "<")
        #expect(normalizeMessageID("<<a@b>>") == "<a@b>")
        #expect(normalizeMessageID("<a@b>") != normalizeMessageID("<A@b>"))
    }

    @Test func noCollisionsOver100kInputs() throws {
        var seen = Set<String>()
        seen.reserveCapacity(100_000)
        for index in 0..<100_000 {
            let id = try MessageID(
                accountID: account, messageIDHeader: "<msg-\(index)@host\(index % 97).example>",
                fallbackHeaders: nil)
            #expect(seen.insert(id.rawValue).inserted)
        }
        #expect(seen.count == 100_000)
    }

    @Test func nomidDependsOnEveryHeaderAndUnfoldingIsNeutral() throws {
        func id(_ headers: NomidHeaders) throws -> MessageID {
            try MessageID(accountID: account, messageIDHeader: nil, fallbackHeaders: headers)
        }
        let base = NomidHeaders(date: "d", from: "f", to: "t", subject: "s")
        let variants = [
            NomidHeaders(date: "d2", from: "f", to: "t", subject: "s"),
            NomidHeaders(date: "d", from: "f2", to: "t", subject: "s"),
            NomidHeaders(date: "d", from: "f", to: "t2", subject: "s"),
            NomidHeaders(date: "d", from: "f", to: "t", subject: "s2"),
            NomidHeaders(date: "f", from: "d", to: "t", subject: "s"),
        ]
        for variant in variants { #expect(try id(variant) != id(base)) }
        let folded = NomidHeaders(date: "d", from: "f", to: "t", subject: "a\r\n b")
        let unfolded = NomidHeaders(date: "d", from: "f", to: "t", subject: "a b")
        #expect(try id(folded) == id(unfolded))
    }

    @Test func typedErrors() {
        #expect(throws: MailIdentityError.emptyAccountID) {
            try MessageID(accountID: "", messageIDHeader: "a@b", fallbackHeaders: nil)
        }
        #expect(throws: MailIdentityError.emptyAccountID) {
            try ThreadID(accountID: "", rootMessageID: "a@b")
        }
        #expect(throws: MailIdentityError.emptyAccountID) {
            try MailboxID(accountID: "", mailboxURL: "imap://x/INBOX")
        }
        #expect(throws: MailIdentityError.missingMessageIDAndHeaders) {
            try MessageID(accountID: "a", messageIDHeader: "<>", fallbackHeaders: nil)
        }
        #expect(throws: MailIdentityError.emptyRootMessageID) {
            try ThreadID(accountID: "a", rootMessageID: " <> ")
        }
        #expect(throws: MailIdentityError.invalidMailboxURL) {
            try MailboxID(accountID: "a", mailboxURL: "not a url")
        }
        #expect(throws: MailIdentityError.invalidMailboxURL) {
            try MailboxID(accountID: "a", mailboxURL: "imap:///INBOX")
        }
    }
}
