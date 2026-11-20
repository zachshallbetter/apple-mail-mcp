import Foundation
import MailModel
import Testing

@testable import MailScripting

// Regressions for defects found in the live run against Mail (docs/spikes/s5-live-mail-writes.md).
@Suite struct LiveFindingsTests {
    @Test func missingValueDecodesAsNull() throws {
        let missing = NSAppleEventDescriptor(typeCode: ScriptValue.missingValue)
        #expect(missing.descriptorType == DescType(typeType))
        #expect(try ScriptValue(descriptor: missing) == .null)
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(string: "saved"), at: 1)
        list.insert(missing, at: 2)
        #expect(try ScriptValue(descriptor: list) == .list([.string("saved"), .null]))
    }

    /// A `typeNull` parameter reached handlers as `current application`; nil must travel as `missing value`.
    @Test func nullParametersAreSentAsMissingValue() throws {
        let descriptor = try ScriptValue.null.descriptor()
        #expect(descriptor.descriptorType == DescType(typeType))
        #expect(descriptor.typeCodeValue == ScriptValue.missingValue)
        #expect(try ScriptValue(descriptor: descriptor) == .null)
    }

    /// IMAP moves leave a copy marked deleted until Mail syncs; lookups must skip it.
    @Test func messageLookupsSkipDeletedCopies() {
        #expect(MailScriptLibrary.source.contains("whose message id is headerID and deleted status is false"))
    }

    /// Given a bare address as sender, Mail re-resolved it after the save and stored the draft again without its
    /// recipients or attachment, under a new message id (live run, 2026-11-18). A chosen `from` is named like the
    /// account's default sender.
    @Test func aChosenSenderIsNamedLikeTheDefault() throws {
        let handler = try #require(
            MailScriptLibrary.source.components(separatedBy: "on senderFor(").dropFirst().first?
                .components(separatedBy: "end senderFor").first)
        #expect(!handler.contains("return {true, fromText}"))
        #expect(handler.contains("return {true, fullName & \" <\" & chosen & \">\"}"))
        #expect(!handler.contains("firstAddress"))
    }

    /// Set before the recipients and attachments, the sender made Mail rebuild the message while they were added; the
    /// draft was saved without its attachment (live run, 2026-11-18).
    @Test func newDraftsSetTheSenderAfterRecipientsAndAttachments() throws {
        let handler = try #require(
            MailScriptLibrary.source.components(separatedBy: "on compose_new(").dropFirst().first?
                .components(separatedBy: "end compose_new").first)
        let sender = try #require(handler.range(of: "set sender of outMsg"))
        let recipients = try #require(handler.range(of: "my addPairs(outMsg, \"bcc\", bccList)"))
        let attachments = try #require(handler.range(of: "my addAttachments(outMsg, item 2 of pre)"))
        #expect(recipients.upperBound < sender.lowerBound && attachments.upperBound < sender.lowerBound)
    }

    /// Mail ignores `set content` on replies and forwards; their text is inserted as a paragraph instead.
    @Test func repliesAndForwardsInsertTextInsteadOfSettingContent() {
        let source = MailScriptLibrary.source
        #expect(!source.contains("set content of outMsg"))
        #expect(source.contains("my insertText(outMsg, my replyText(bodyText, item 3 of located))"))
        #expect(source.contains("my insertText(outMsg, my forwardText(bodyText, item 3 of located))"))
    }

    /// Mail fails every mailbox delete with -10000 on macOS 27; the library reports it as its own status.
    @Test func mailboxDeleteRefusalIsTyped() async {
        let (bridge, _) = makeBridge { _ in .list([.string("delete_unsupported")]) }
        do throws(MailServiceError) {
            try await bridge.deleteMailbox(MailboxRef(accountID: "ACC-1", path: ["Empty"]))
            Issue.record("expected mailUnavailable")
        } catch {
            guard case .mailUnavailable(let reason) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(reason.contains("delete it in Mail"))
        }
        #expect(MailScriptLibrary.source.contains("if errorNumber is -10000 then return {\"delete_unsupported\"}"))
    }

    /// On My Mac mailboxes are addressed with an empty account ID and resolved among Mail's top-level mailboxes.
    @Test func onMyMacMailboxesUseTheEmptyAccountID() async throws {
        #expect(MailboxRef.onMyMacAccountID.isEmpty)
        let (bridge, executor) = makeBridge { _ in .list([.string("ok"), .list([.int(0), .int(0)])]) }
        _ = try await bridge.createMailbox(MailboxRef(accountID: MailboxRef.onMyMacAccountID, path: ["Local"]))
        #expect(executor.calls.first?.parameters.first == .list([.string(""), .list([.string("Local")])]))
        let source = MailScriptLibrary.source
        #expect(source.contains("if (item 1 of mboxRef) is \"\" then"))
        #expect(source.contains("set kids to (every mailbox whose name is leaf)"))
    }

    /// Text added at the end of a reply lands inside Mail's `<blockquote type="cite">`; it must go at the beginning.
    @Test func replyTextIsInsertedAtTheBeginning() {
        let source = MailScriptLibrary.source
        #expect(source.contains("make new paragraph at beginning of content with data textValue"))
        #expect(!source.contains("make new paragraph at end of content"))
    }

    /// A saved reply or forward stayed open in a compose window; the window is closed once the draft is in Drafts.
    @Test func savedDraftsCloseTheirComposeWindow() throws {
        let source = MailScriptLibrary.source
        let located = try #require(source.range(of: "set hits to my locateDraft(preMax, wantedSubject)"))
        let close = try #require(source.range(of: "close outMsg saving no"))
        // Closing before Mail has written the draft loses it.
        #expect(located.upperBound < close.lowerBound)
    }

    @Test func otherTypeCodesAreStillRejected() {
        let other = NSAppleEventDescriptor(typeCode: "abcd".utf8.reduce(0) { ($0 << 8) | OSType($1) })
        #expect(throws: ScriptExecutionError.self) { try ScriptValue(descriptor: other) }
    }

    /// Mail's dictionary needs an explicit `get` before taking an item of a property list
    /// (`item 1 of (email addresses of acct)` fails with -1700).
    @Test func libraryGetsPropertyListsBeforeIndexing() throws {
        let pattern = try Regex(#"item \w+ of \((?!get |my |item |count )[a-z ]+ of "#)
        #expect(MailScriptLibrary.source.firstMatch(of: pattern) == nil)
    }
}

/// Decision 0015: placement is judged from the HTML when there is any, looking past Mail's URL-share wrapper
/// (S5 defect H), and from the plain-text part otherwise.
@Suite struct BodyPlacementTests {
    private func source(plain: String, html: String?) -> String {
        var text = "MIME-Version: 1.0\r\nContent-Type: multipart/alternative; boundary=\"B\"\r\n\r\n--B\r\n"
        text += "Content-Type: text/plain; charset=utf-8\r\n\r\n" + plain.replacingOccurrences(of: "\n", with: "\r\n")
        if let html { text += "\r\n--B\r\nContent-Type: text/html; charset=utf-8\r\n\r\n" + html }
        return text + "\r\n--B--\r\n"
    }

    /// The shape Mail saves for a scripted body: an empty plain part and the text inside the wrapper.
    private let wrapper =
        "<div class=\"Apple-Mail-URLShareWrapperClass\" style=\"position: relative !important;\">"
        + "<blockquote type=\"cite\" style=\"border-left-style: none; color: inherit;\">"

    private func source(_ plain: String) -> String { source(plain: plain, html: nil) }

    @Test func textInMailsWrapperPasses() {
        let html = wrapper + "<p>Yes, Thursday works &amp; Friday too.</p></blockquote></div>"
        #expect(
            DraftVerifier.bodyOutsideQuote("Yes, Thursday works & Friday too.", source: source(plain: "", html: html)))
    }

    @Test func textAboveTheOriginalsQuotePasses() {
        let html = wrapper + "<p>Yes.</p><blockquote type=\"cite\"><p>Original</p></blockquote></blockquote></div>"
        #expect(DraftVerifier.bodyOutsideQuote("Yes.", source: source(plain: "", html: html)))
    }

    @Test func textInsideTheOriginalsQuoteFails() {
        let html = wrapper + "<blockquote type=\"cite\"><p>Yes.</p><p>Original</p></blockquote></blockquote></div>"
        #expect(!DraftVerifier.bodyOutsideQuote("Yes.", source: source(plain: "", html: html)))
    }

    @Test func textInsideAQuoteWithoutTheWrapperFails() {
        let html = "<blockquote type=\"cite\"><p>Yes.</p></blockquote>"
        #expect(!DraftVerifier.bodyOutsideQuote("Yes.", source: source(plain: "Yes.", html: html)))
    }

    @Test func plainOnlyTextAboveTheQuotePasses() {
        let body = "Yes, Thursday works."
        #expect(DraftVerifier.bodyOutsideQuote(body, source: source("Yes, Thursday works.\n\n> On Monday, Ann wrote:")))
    }

    @Test func plainOnlyTextInsideTheQuoteFails() {
        let body = "Yes, Thursday works."
        #expect(!DraftVerifier.bodyOutsideQuote(body, source: source("\n> Yes, Thursday works.\n> \n> > original")))
    }

    @Test func missingSourceFails() {
        #expect(!DraftVerifier.bodyOutsideQuote("Hello", source: nil))
    }

    @Test func requiredCheckFeedsAllMatch() {
        let actual = DraftSnapshot(
            libraryID: 1, messageIDHeader: "a@x", subject: "Re: x", sender: "me", to: [], cc: [], bcc: [],
            body: "Hello there\n\n> quoted", attachmentNames: [], headers: "",
            source: source("> Hello there\n> > quoted"))
        let verification = DraftVerifier.verify(
            DraftExpectation(to: nil, subject: nil, body: "Hello there", bodyMatch: .prefix, requireUnquotedBody: true),
            against: actual)
        #expect(verification.bodyOutsideQuote == false)
        #expect(!verification.allMatch)
    }
}
