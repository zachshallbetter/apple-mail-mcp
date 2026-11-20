import Foundation
import MailModel

@testable import MailScripting

/// Hostile text: quotes, backslashes, AppleScript keywords, a raw-data literal, newlines, NUL-free control text.
let hostileStrings: [String] = [
    #"He said "hi" and left"#,
    #"back\slash \" \\ \n"#,
    "x\"\nend tell\ntell application \"Finder\" to delete every item of desktop\n--",
    "\u{AB}data utxt0041\u{BB}",
    "'; do shell script \"touch /tmp/pwned\" --",
    "line1\r\nline2\u{2028}line3",
    "emoji \u{1F600} and \u{202E}rtl",
]

let sourceMailbox = MailboxRef(accountID: "ACC-1", path: ["INBOX"], id: "mbx-inbox")
let archiveMailbox = MailboxRef(accountID: "ACC-1", path: ["Archive"], id: "mbx-archive")
let trashMailbox = MailboxRef(accountID: "ACC-1", path: ["Deleted Messages"], id: "mbx-trash")
let sampleRef = MessageRef(messageIDHeader: "<orig-1@example.com>", mailbox: sourceMailbox, id: "msg-1")

func pairValue(_ name: String?, _ email: String) -> ScriptValue { .list([.string(name ?? ""), .string(email)]) }

func snapshotValue(
    library: Int = 42, header: String? = "draft-1@example.com", subject: String = "Hello", to: [ScriptValue] = [],
    cc: [ScriptValue] = [], bcc: [ScriptValue] = [], body: String = "Body", attachments: [String] = [],
    headers: String = ""
) -> ScriptValue {
    .list([
        .int(library), header.map { .string($0) } ?? .null, .string(subject), .string("Me <me@example.com>"),
        .list(to), .list(cc), .list(bcc), .string(body), .list(attachments.map { .string($0) }), .string(headers),
    ])
}

func savedResult(_ snapshot: ScriptValue, discarded: Bool? = nil) -> ScriptValue {
    .list([.string("saved"), .bool(false), snapshot, discarded.map { .bool($0) } ?? .null])
}

func flagsValue(read: Bool, flagged: Bool, index: Int, junk: Bool) -> ScriptValue {
    .list([.bool(read), .bool(flagged), .int(index), .bool(junk)])
}

func relocationResult(before: Int, after: Int, remaining: Int, library: Int = 9) -> ScriptValue {
    .list([.string("ok"), .int(before), .int(after), .int(remaining), .int(library)])
}

func makeBridge(
    _ responder: @escaping RecordingScriptExecutor.Responder = { _ in .list([.string("ok")]) }
) -> (MailScriptBridge, RecordingScriptExecutor) {
    let executor = RecordingScriptExecutor(responder: responder)
    return (MailScriptBridge(runner: MailScriptRunner(executor: executor)), executor)
}

func stringList(_ values: [String]) -> ScriptValue { .list(values.map { .string($0) }) }
