import Foundation
import MailModel
import MailPolicy

/// The native send dialog of direct mode (decision 0003) and the text it shows.
///
/// The dialog shows what a send would do, from the exact draft the confirmation digest covers: sender, every
/// recipient grouped as To, Cc and Bcc, the subject, attachment names with sizes and the start of the body. All of it
/// is mail-controlled, so every field goes through `TextSafety.displayLine` and long lists are cut.
public enum ConfirmationDialog {
    public static let bodyExcerptCharacters = 500
    static let maxListed = 10
    static let addressLimit = 120
    static let subjectLimit = 200
    static let attachmentNameLimit = 80

    public enum Answer: Sendable, Equatable { case send, cancel, noAnswer }

    /// The dialog text for `draft`.
    public static func text(for draft: DraftSnapshot) -> String {
        var lines = ["Send this email?", ""]
        lines.append(
            "From: " + (draft.from.map { TextSafety.displayLine($0, limit: addressLimit) } ?? "default sender"))
        lines.append("To: " + list(draft.to))
        if !draft.cc.isEmpty { lines.append("Cc: " + list(draft.cc)) }
        if !draft.bcc.isEmpty { lines.append("Bcc: " + list(draft.bcc)) }
        lines.append("Subject: " + TextSafety.displayLine(draft.subject, limit: subjectLimit))
        if !draft.attachments.isEmpty {
            let shown = draft.attachments.prefix(maxListed).map {
                "\(TextSafety.displayLine($0.name, limit: attachmentNameLimit)) (\(size($0.size)))"
            }
            lines.append("Attachments: " + more(shown, total: draft.attachments.count))
        }
        let excerpt = TextSafety.displayLine(String(draft.body.prefix(bodyExcerptCharacters)), limit: Int.max)
        lines.append("")
        lines.append("Body: " + excerpt + (draft.body.count > bodyExcerptCharacters ? "…" : ""))
        return lines.joined(separator: "\n")
    }

    /// The same content as `text(for:)`, field by field, for the host app's dialog (decision 0017). Nil when the
    /// draft's digest can't be computed: no prompt is better than one that can't be bound to the draft.
    public static func prompt(for draft: DraftSnapshot, confirmationID: String, expiresAt: Date) -> ConfirmationPrompt?
    {
        guard let digest = try? draft.digest() else { return nil }
        func addresses(_ list: [Address]) -> [String] {
            let shown = list.prefix(maxListed).map { TextSafety.displayLine($0.email, limit: addressLimit) }
            return list.count > shown.count ? shown + ["+\(list.count - shown.count) more"] : shown
        }
        let files = draft.attachments.prefix(maxListed).map {
            "\(TextSafety.displayLine($0.name, limit: attachmentNameLimit)) (\(size($0.size)))"
        }
        let extra = draft.attachments.count - files.count
        return ConfirmationPrompt(
            confirmationID: confirmationID, digest: digest,
            from: draft.from.map { TextSafety.displayLine($0, limit: addressLimit) } ?? "default sender",
            to: addresses(draft.to), cc: addresses(draft.cc), bcc: addresses(draft.bcc),
            subject: TextSafety.displayLine(draft.subject, limit: subjectLimit),
            attachments: extra > 0 ? files + ["+\(extra) more"] : Array(files),
            bodyExcerpt: TextSafety.displayLine(String(draft.body.prefix(bodyExcerptCharacters)), limit: Int.max),
            bodyTruncated: draft.body.count > bodyExcerptCharacters, expiresAt: expiresAt)
    }

    /// The direct-mode dialog text for a rule change (decision 0020): the prompt's own display-safe lines.
    public static func text(for prompt: RuleChangePrompt) -> String {
        let verb =
            switch prompt.kind {
            case .create: "Create this Mail rule?"
            case .update: "Change this Mail rule?"
            case .delete: "Delete this Mail rule?"
            }
        var lines = [verb, ""]
        if !prompt.before.isEmpty { lines += (prompt.kind == .update ? ["Now:"] : []) + prompt.before + [""] }
        if !prompt.after.isEmpty { lines += (prompt.kind == .update ? ["After:"] : []) + prompt.after + [""] }
        lines += prompt.notes
        return lines.joined(separator: "\n")
    }

    /// A scheduled send (decision 0023): the send as for sending now, then when it goes out.
    public static func text(for prompt: ScheduledSendPrompt) -> String {
        let send = prompt.send
        var lines = [
            "Send this email later?", "",
            "Sends " + prompt.at.formatted(date: .abbreviated, time: .shortened)
                + ", only if the draft is unchanged then.", "",
            "From: " + send.from, "To: " + send.to.joined(separator: ", "),
        ]
        if !send.cc.isEmpty { lines.append("Cc: " + send.cc.joined(separator: ", ")) }
        if !send.bcc.isEmpty { lines.append("Bcc: " + send.bcc.joined(separator: ", ")) }
        lines.append("Subject: " + send.subject)
        if !send.attachments.isEmpty { lines.append("Attachments: " + send.attachments.joined(separator: ", ")) }
        lines += ["", send.bodyExcerpt + (send.bodyTruncated ? "…" : "")]
        return lines.joined(separator: "\n")
    }

    /// A snooze (decision 0022): the messages, then when they come back. Lines are display-safe already.
    public static func text(for prompt: SnoozePrompt) -> String {
        let shown = prompt.messages.prefix(maxListed)
        var lines = [
            "Snooze \(prompt.messages.count == 1 ? "this message" : "these \(prompt.messages.count) messages")?", "",
        ]
        lines += shown
        if prompt.messages.count > shown.count { lines.append("+\(prompt.messages.count - shown.count) more") }
        lines += [
            "",
            "They move to Snoozed now and back to the Inbox, unread, "
                + prompt.until.formatted(date: .abbreviated, time: .shortened) + ".",
        ]
        return lines.joined(separator: "\n")
    }

    public static func text(for prompt: CleanupPrompt) -> String {
        let verb =
            switch prompt.kind {
            case .create: "Add"
            case .update: "Change"
            case .delete: "Delete"
            }
        var lines = ["\(verb) the cleanup “\(prompt.name)”?", ""] + prompt.lines
        if prompt.kind != .delete {
            lines += [
                "", "Right now it would move \(prompt.firstRunCount) message\(prompt.firstRunCount == 1 ? "" : "s").",
            ]
            lines += prompt.samples.prefix(maxListed)
        }
        return lines.joined(separator: "\n")
    }

    private static func list(_ addresses: [Address]) -> String {
        more(
            addresses.prefix(maxListed).map { TextSafety.displayLine($0.email, limit: addressLimit) },
            total: addresses.count)
    }

    private static func more(_ shown: [String], total: Int) -> String {
        shown.joined(separator: ", ") + (total > shown.count ? ", +\(total - shown.count) more" : "")
    }

    static func size(_ bytes: UInt64) -> String {
        switch bytes {
        case ..<1_024: return "\(bytes) B"
        case ..<1_048_576: return String(format: "%.1f KB", Double(bytes) / 1_024)
        default: return String(format: "%.1f MB", Double(bytes) / 1_048_576)
        }
    }

    /// Shows the dialog and waits for the click, without holding a thread: the wait is a continuation resumed by the
    /// process's termination handler. The text is passed to `osascript` as an argument, never as script source.
    public static func ask(text: String, timeoutSeconds: Int) async -> Answer {
        let script = """
            on run argv
            	set r to display dialog (item 1 of argv) with title "Apple Mail MCP" buttons {"Cancel", "Send"} ¬
            		default button "Cancel" cancel button "Cancel" giving up after ((item 2 of argv) as integer) with icon caution
            	if gave up of r then return "noAnswer"
            	return button returned of r
            end run
            """
        guard
            let result = await run(
                executable: "/usr/bin/osascript", arguments: ["-e", script, text, String(timeoutSeconds)])
        else { return .noAnswer }
        switch result.output.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "Send": return .send
        case "noAnswer": return .noAnswer
        default: return .cancel  // the Cancel button exits with error -128 and no output
        }
    }

    /// Runs a program to completion and returns its exit status and standard output; nil when it cannot start. No
    /// thread waits for it.
    static func run(executable: String, arguments: [String]) async -> (status: Int32, output: String)? {
        await withCheckedContinuation { (continuation: CheckedContinuation<(status: Int32, output: String)?, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                let data = output.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: (finished.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
            do { try process.run() } catch { continuation.resume(returning: nil) }
        }
    }
}
