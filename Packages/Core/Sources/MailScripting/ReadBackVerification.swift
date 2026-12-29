import CryptoKit
import Foundation
import MailModel
import MailParsing

/// How the saved body is compared with the requested one.
public enum BodyMatch: Sendable, Hashable {
    /// Whole body equal after normalization.
    case exact
    /// Saved body starts with the requested text (replies and forwards keep the quoted original after it; Mail may
    /// append a signature to new messages).
    case prefix
}

/// What a draft should look like after the write.
public struct DraftExpectation: Sendable, Hashable {
    /// Nil when Mail chooses the recipients (reply, redirect): the check then only requires a To recipient.
    public var to: [Address]?
    public var cc: [Address]?
    public var bcc: [Address]?
    public var subject: String?
    public var body: String
    public var bodyMatch: BodyMatch
    /// File paths requested; compared by file name with what Mail reports.
    public var attachmentPaths: [String]
    /// Message-ID header (unbracketed) of the original for replies; nil for other drafts.
    public var inReplyTo: String?
    /// Replies and forwards: the requested text must not sit inside the quoted part of the MIME source.
    public var requireUnquotedBody: Bool
    /// The signature's plain text when one was asked for (decision 0023): its first line must appear in the body.
    public var signatureText: String?

    public init(
        to: [Address]? = [], cc: [Address]? = [], bcc: [Address]? = [], subject: String? = "", body: String = "",
        bodyMatch: BodyMatch = .exact, attachmentPaths: [String] = [], inReplyTo: String? = nil,
        requireUnquotedBody: Bool = false, signatureText: String? = nil
    ) {
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.bodyMatch = bodyMatch
        self.attachmentPaths = attachmentPaths
        self.inReplyTo = inReplyTo
        self.requireUnquotedBody = requireUnquotedBody
        self.signatureText = signatureText
    }
}

/// Compares requested draft fields with what Mail reports (PRD §6). Pure functions.
public enum DraftVerifier {
    public static func verify(_ expected: DraftExpectation, against actual: DraftSnapshot) -> DraftVerification {
        DraftVerification(
            recipientsMatch: recipientsMatch(expected, actual),
            subjectMatches: expected.subject.map { $0 == actual.subject } ?? true,
            bodyDigestMatches: bodyMatches(expected.body, actual.body, mode: expected.bodyMatch),
            threadingHeadersMatch: expected.inReplyTo.map { threadingMatches(original: $0, headers: actual.headers) },
            attachmentsMatch: attachmentsMatch(expected.attachmentPaths, actual.attachmentNames),
            bodyOutsideQuote: expected.requireUnquotedBody
                ? bodyOutsideQuote(expected.body, source: actual.source) : nil,
            signatureMatches: expected.signatureText.map { signaturePlaced($0, body: actual.body) })
    }

    /// The signature's first non-empty line appears in the body, after normalizing line ends. A signature with no
    /// text (an image only) can't be checked this way and counts as not placed.
    static func signaturePlaced(_ signature: String, body: String) -> Bool {
        func normalized(_ text: String) -> String {
            text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        guard
            let line = normalized(signature).split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty })
        else { return false }
        return normalized(body).contains(line)
    }

    /// Lower-cased address set equality per field; a nil field is Mail's choice and only needs To to be non-empty.
    static func recipientsMatch(_ expected: DraftExpectation, _ actual: DraftSnapshot) -> Bool {
        func emails(_ a: [Address]) -> Set<String> { Set(a.map { $0.email.lowercased() }) }
        if let to = expected.to, emails(to) != emails(actual.to) { return false }
        if expected.to == nil, actual.to.isEmpty { return false }
        if let cc = expected.cc, emails(cc) != emails(actual.cc) { return false }
        if let bcc = expected.bcc, emails(bcc) != emails(actual.bcc) { return false }
        return true
    }

    /// Whether the first line of `body` sits outside any quote of the original (decision 0015). Mail puts every
    /// scripted body inside its URL-share wrapper, a neutral-styled `<blockquote type="cite">`
    /// (docs/spikes/s5-live-mail-writes.md, defect H). So when the source has HTML, the line must appear after that
    /// wrapper's opening and before any other blockquote, which would be the original's quote. Without HTML, the line
    /// must appear unquoted in the plain-text part. False when the source is missing or the line is only quoted.
    static func bodyOutsideQuote(_ body: String, source: String?) -> Bool {
        let firstLine = normalizedBody(body).split(separator: "\n", omittingEmptySubsequences: true).first
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let firstLine, !firstLine.isEmpty else { return true }
        guard let source, let message = try? MIMEMessage.parse(Array(source.utf8)) else { return false }
        if let html = message.inlineHTML { return htmlLineOutsideQuote(firstLine, html: html) }
        guard let text = message.textBody, text.source == .plain else { return false }
        for line in normalizedBody(text.text).split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(firstLine) { return true }
        }
        return false
    }

    static let urlShareWrapperClass = "Apple-Mail-URLShareWrapperClass"

    /// The escaped `line` appears in `html` with no blockquote opened before it, other than Mail's URL-share wrapper.
    static func htmlLineOutsideQuote(_ line: String, html: String) -> Bool {
        let needle = line.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        var start = html.startIndex
        if let wrapper = html.range(of: urlShareWrapperClass),
            let quote = html.range(
                of: "<blockquote", options: .caseInsensitive, range: wrapper.upperBound..<html.endIndex),
            let close = html.range(of: ">", range: quote.upperBound..<html.endIndex)
        {
            start = close.upperBound
        }
        guard let found = html.range(of: needle, range: start..<html.endIndex) else { return false }
        return html.range(of: "<blockquote", options: .caseInsensitive, range: start..<found.lowerBound) == nil
    }

    /// Normalized line endings, trimmed. Compared by SHA-256 so a mismatch never needs the text itself.
    ///
    /// With an attachment, Mail stores a blank line as a paragraph holding only U+2028 and marks the attachment with
    /// U+FFFC (live run, 2026-11-18). So that paragraph reads as the blank line it was, any other line or paragraph
    /// separator as a line break, and the attachment mark as nothing. Both the requested and the read-back body pass
    /// through here, so a separator the caller sent compares as the line break Mail turns it into.
    public static func normalizedBody(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n\u{2028}\n", with: "\n\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func bodyMatches(_ expected: String, _ actual: String, mode: BodyMatch) -> Bool {
        let want = normalizedBody(expected)
        let have = normalizedBody(actual)
        switch mode {
        case .exact: return digest(want) == digest(have)
        case .prefix: return digest(want) == digest(String(have.prefix(want.count)))
        }
    }

    static func attachmentsMatch(_ paths: [String], _ names: [String]) -> Bool {
        let want = paths.map { ($0 as NSString).lastPathComponent }.sorted()
        return want == names.sorted()
    }

    /// In-Reply-To and References both name the original.
    static func threadingMatches(original: String, headers: String) -> Bool {
        let fields = unfoldedHeaders(headers)
        let needle = "<\(original)>"
        guard let inReplyTo = fields["in-reply-to"], let references = fields["references"] else { return false }
        return inReplyTo.contains(needle) && references.contains(needle)
    }

    static func unfoldedHeaders(_ raw: String) -> [String: String] {
        var fields: [String: String] = [:]
        var current: String?
        for line in raw.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n", omittingEmptySubsequences: false)
        {
            if line.isEmpty { break }
            if line.first == " " || line.first == "\t" {
                if let name = current { fields[name, default: ""] += " " + line.trimmingCharacters(in: .whitespaces) }
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].lowercased()
                current = name
                fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return fields
    }
}

/// Turns read-back facts into `WriteOutcome`s. Pure functions.
public enum WriteVerifier {
    public static func stateOutcome(id: String, change: MessageStateChange, readBack: StateReadBack) -> WriteOutcome {
        if satisfies(change, readBack.before) { return WriteOutcome(id: id, status: .unchanged) }
        return WriteOutcome(id: id, status: satisfies(change, readBack.after) ? .verified : .unverified)
    }

    /// Move, archive and trash: the message now sits in the destination exactly once more, and left the source.
    public static func moveOutcome(id: String, readBack: RelocationReadBack, sameMailbox: Bool = false) -> WriteOutcome
    {
        if sameMailbox { return WriteOutcome(id: id, status: .unchanged) }
        let (expected, overflow) = readBack.destinationBefore.addingReportingOverflow(1)
        let landed =
            !overflow && readBack.destinationBefore >= 0 && readBack.destinationAfter >= 0
            && readBack.remainingInSource >= 0 && readBack.destinationAfter == expected
        return WriteOutcome(id: id, status: landed && readBack.remainingInSource == 0 ? .verified : .unverified)
    }

    /// Copy: one more in the destination and the original is still in the source.
    public static func copyOutcome(id: String, readBack: RelocationReadBack) -> WriteOutcome {
        let (expected, overflow) = readBack.destinationBefore.addingReportingOverflow(1)
        let landed =
            !overflow && readBack.destinationBefore >= 0 && readBack.destinationAfter >= 0
            && readBack.remainingInSource >= 0 && readBack.destinationAfter == expected
        return WriteOutcome(id: id, status: landed && readBack.remainingInSource >= 1 ? .verified : .unverified)
    }

    public static func failedOutcome(id: String, error: MailServiceError) -> WriteOutcome {
        WriteOutcome(id: id, status: .failed, error: error)
    }

    private static func satisfies(_ change: MessageStateChange, _ flags: MessageFlags) -> Bool {
        if let read = change.read, read != flags.read { return false }
        if let junk = change.junk, junk != flags.junk { return false }
        if let color = change.flagColor {
            if !(flags.flagged && flags.flagColor == color) { return false }
        } else if let flagged = change.flagged, flagged != flags.flagged {
            return false
        }
        return true
    }
}
