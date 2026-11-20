import Foundation
import MailIdentity
import MailIndex
import MailModel
import MailPolicy
import MailScripting
import Synchronization

@testable import MailService

// MARK: Fixed dataset

let accA = "ACC-A"
let local1 = "LOCAL-1"
let base = "imap://ACC-A@imap.a.test/"
let inboxURL = base + "INBOX"
let draftsURL = base + "Drafts"
let trashURL = base + "Trash"
let archiveURL = base + "Archive"
let allMailURL = base + "%5BGmail%5D/All%20Mail"
let localURL = "local://LOCAL-1/Notes"

func mid(_ account: String, _ header: String) -> String {
    (try? MessageID(accountID: account, messageIDHeader: header, fallbackHeaders: nil).rawValue) ?? "msg_invalid"
}

func bid(_ account: String, _ url: String) -> String {
    (try? MailboxID(accountID: account, mailboxURL: url).rawValue) ?? "mbx_invalid"
}

func ingestItem(
    row: Int64, url: String, header: String, subject: String, from: String = "alice@example.com",
    to: String = "me@example.com", body: String = "Body text", read: Bool = true, attachments: [String] = []
) -> IngestItem {
    var text = "Message-ID: <\(header)>\r\nDate: Mon, 01 Jan 2024 00:00:00 +0000\r\nFrom: \(from)\r\nTo: \(to)\r\n"
    text += "Subject: \(subject)\r\nMIME-Version: 1.0\r\n"
    if attachments.isEmpty {
        text += "Content-Type: text/plain; charset=utf-8\r\n\r\n\(body)\r\n"
    } else {
        text +=
            "Content-Type: multipart/mixed; boundary=\"BND\"\r\n\r\n--BND\r\nContent-Type: text/plain\r\n\r\n\(body)\r\n"
        for name in attachments {
            text += "--BND\r\nContent-Type: application/pdf; name=\"\(name)\"\r\n"
            text += "Content-Disposition: attachment; filename=\"\(name)\"\r\n"
            text += "Content-Transfer-Encoding: base64\r\n\r\nJVBERi0xLjQK\r\n"
        }
        text += "--BND--\r\n"
    }
    let address = Address(name: nil, email: from)
    return IngestItem(
        source: SourceMessage(
            rowID: row, mailboxURL: url, messageIDHeader: "<\(header)>", subject: subject, from: address,
            to: [Address(name: nil, email: to)], dateReceived: Date(timeIntervalSince1970: 1_700_000_000 + Double(row)),
            read: read),
        payload: .rfc822(Array(text.utf8)))
}

let datasetItems: [IngestItem] = [
    ingestItem(
        row: 1, url: inboxURL, header: "orig1@x", subject: "Hello one", read: false, attachments: ["report.pdf"]),
    ingestItem(row: 2, url: inboxURL, header: "orig2@x", subject: "Hello two", read: false),
    ingestItem(row: 3, url: inboxURL, header: "orig3@x", subject: "Hello three"),
    ingestItem(row: 4, url: allMailURL, header: "orig3@x", subject: "Hello three"),
    ingestItem(row: 5, url: draftsURL, header: "d1@x", subject: "Draft subject", to: "bob@example.net"),
    ingestItem(row: 6, url: trashURL, header: "t1@x", subject: "Old"),
    ingestItem(row: 7, url: archiveURL, header: "a1@x", subject: "Archived"),
    ingestItem(row: 8, url: localURL, header: "loc1@x", subject: "Local note"),
    ingestItem(row: 9, url: "local://LOCAL-1/Drafts", header: "locd@x", subject: "Local draft"),
]

// MARK: Script values

func pair(_ name: String?, _ email: String) -> ScriptValue { .list([.string(name ?? ""), .string(email)]) }

func snapshotValue(
    header: String?, subject: String, sender: String = "Me <me@example.com>", to: [ScriptValue] = [],
    cc: [ScriptValue] = [], bcc: [ScriptValue] = [], body: String, attachments: [String] = [], headers: String = "",
    source: String? = nil
) -> ScriptValue {
    var fields: [ScriptValue] = [
        .int(42), header.map { .string($0) } ?? .null, .string(subject), .string(sender), .list(to), .list(cc),
        .list(bcc), .string(body), .list(attachments.map { .string($0) }), .string(headers),
    ]
    if let source { fields.append(.string(source)) }
    return .list(fields)
}

/// A plain-text MIME source for `body`, the way Mail reports a draft it will send.
func plainSource(_ body: String) -> String {
    "Content-Type: text/plain; charset=utf-8\r\n\r\n" + body.replacingOccurrences(of: "\n", with: "\r\n")
}

func flags(read: Bool = false, flagged: Bool = false, index: Int = -1, junk: Bool = false) -> ScriptValue {
    .list([.bool(read), .bool(flagged), .int(index), .bool(junk)])
}

func relocation(before: Int = 0, after: Int = 1, remaining: Int = 0) -> ScriptValue {
    .list([.string("ok"), .int(before), .int(after), .int(remaining), .int(9)])
}

/// A draft as `read_message` reports it.
struct DraftFixture: Sendable {
    var subject = "Draft subject"
    var to = [pair(nil, "bob@example.net")]
    var body = "Draft body"
    var attachments: [String] = []
    var headers = ""
}

typealias Override = @Sendable (ScriptCall) -> ScriptValue

// MARK: Audit and clock

actor MemoryAudit: AuditSink {
    private(set) var entries: [AuditEntry] = []
    private var failing = false
    private var afterAppend: (@Sendable (AuditEntry) -> Void)?

    func setFailing(_ value: Bool) { failing = value }

    /// Runs `hook` after each entry is recorded, to act between two steps of a send.
    func onAppend(_ hook: @escaping @Sendable (AuditEntry) -> Void) { afterAppend = hook }

    func append(_ entry: AuditEntry) throws(PolicyError) {
        if failing { throw .auditIO(operation: "test", errno: 5) }
        // The real log's rule, so a call that would fail to audit fails here too.
        for id in entry.ids where !AuditLog.isValidID(id) { throw .auditInvalidField("id") }
        entries.append(entry)
        afterAppend?(entry)
    }

    func outcomes(_ operation: WriteOperation) -> [AuditOutcome] {
        entries.filter { $0.operation == operation }.map(\.outcome)
    }
}

final class TestClock: PolicyClock {
    private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    func now() -> Date { time.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { time.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

final class SequenceIDs: ConfirmationIDGenerator {
    private let counter = Mutex(0)
    func next() -> String {
        counter.withLock { value in
            value += 1
            return "cfm_test\(value)"
        }
    }
}

// MARK: Harness

final class FakeState: Sendable {
    let fixtures = Mutex<[String: DraftFixture]>(["d1@x": DraftFixture()])
    let drafts = Mutex(0)
    let refreshes = Mutex(0)
    let touched = Mutex<[String]>([])
    /// Mail's rules as `list_rules` reports them: snapshots in script form.
    let rules = Mutex<[ScriptValue]>([])
    /// Mail's signatures by name, as `list_signatures` reports them.
    let signatures = Mutex<[String: String]>(["Work": "Ann Example\nAcme Corp"])
    /// Names of reminders made through `create_reminder` and not deleted.
    let reminders = Mutex<[String]>([])
}

final class Harness: Sendable {
    let directory: URL
    let folder: String
    let store: MailIndexStore
    let service: AppleMailWriteService
    let registry: SendConfirmationRegistry
    let timedActions: TimedActionStore
    let executor: RecordingScriptExecutor
    let audit = MemoryAudit()
    let clock = TestClock()
    let state = FakeState()

    var refreshes: Int { state.refreshes.withLock { $0 } }
    var calls: [ScriptCall] { executor.calls }
    func calls(_ handler: ScriptHandler) -> [ScriptCall] { executor.calls.filter { $0.handler == handler } }

    init(
        settings: @Sendable (String) throws -> PolicySettings, overrides: [ScriptHandler: Override] = [:],
        responder: RecordingScriptExecutor.Responder? = nil, scriptTimeout: Duration = .seconds(30)
    ) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mailservice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        directory = base
        let folderURL = base.appendingPathComponent("attachments")
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folderURL.appendingPathComponent("notes.txt"))
        try Data("pdf".utf8).write(to: folderURL.appendingPathComponent("report.pdf"))
        // Resolve symlinks (/var vs /private/var) so validated paths compare equal.
        folder =
            realpath(folderURL.path, nil).map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            } ?? folderURL.path

        store = try MailIndexStore(path: base.appendingPathComponent("index.sqlite").path)
        _ = try await store.ingest(datasetItems)

        let policy = try settings(folder)
        let audit = audit
        registry = SendConfirmationRegistry(settings: policy, audit: audit, clock: clock, ids: SequenceIDs())
        let state = state
        let executor = RecordingScriptExecutor { (call) async throws(ScriptExecutionError) in
            if let responder { return try await responder(call) }
            if let override = overrides[call.handler] { return override(call) }
            return Harness.standard(call, state: state)
        }
        self.executor = executor
        let reader = MailIndexService(store: store)
        timedActions = try TimedActionStore(path: base.appendingPathComponent("actions.sqlite").path)
        service = AppleMailWriteService(
            resolver: MailResolver(store: store), reader: reader,
            bridge: MailScriptBridge(
                runner: MailScriptRunner(executor: executor, defaultTimeout: scriptTimeout, grace: .zero)),
            settings: policy, audit: audit,
            registry: registry, clock: clock, planIDs: { "plan_fixed" },
            refresh: { touched in
                state.refreshes.withLock { $0 += 1 }
                state.touched.withLock { $0 += touched }
            }, timedActions: timedActions)
        await service.allowLegacyFixtureWrites()
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }

    /// Default answers: compose handlers echo their parameters, `read_message` reports the fixture for the header.
    static func standard(_ call: ScriptCall, state: FakeState) -> ScriptValue {
        let p = call.parameters
        func names(_ value: ScriptValue) -> [String] {
            (value.listValue ?? []).compactMap { $0.stringValue }.map { ($0 as NSString).lastPathComponent }
        }
        func result(disposition: String, snapshot: ScriptValue, replacing: ScriptValue) -> ScriptValue {
            let replaced: ScriptValue = (replacing.listValue ?? []).isEmpty ? .null : .bool(true)
            if disposition == "send" { return .list([.string("sent"), .bool(true), .null, replaced]) }
            return .list([.string("saved"), .bool(false), snapshot, replaced])
        }
        func newHeader() -> String {
            state.drafts.withLock { value in
                value += 1
                return "new\(value)@mail.test"
            }
        }
        switch call.handler {
        case .composeNew:
            // Mail places a named signature below the body (decision 0023).
            let signature = state.signatures.withLock { $0[p.count > 11 ? p[11].stringValue ?? "" : ""] }
            let body = (p[6].stringValue ?? "") + (signature.map { "\n\n" + $0 } ?? "")
            let snap = snapshotValue(
                header: newHeader(), subject: p[5].stringValue ?? "", to: p[2].listValue ?? [],
                cc: p[3].listValue ?? [],
                bcc: p[4].listValue ?? [], body: body, attachments: names(p[7]))
            return result(disposition: p[8].stringValue ?? "", snapshot: snap, replacing: p[9])
        case .composeReply:
            let original = p[0].listValue?.last?.stringValue ?? ""
            let snap = snapshotValue(
                header: newHeader(), subject: "Re: x", to: [pair(nil, "alice@example.com")],
                body: (p[2].stringValue ?? "") + "\n\n> quoted", attachments: names(p[3]),
                headers: "In-Reply-To: <\(original)>\nReferences: <\(original)>\n",
                source: plainSource((p[2].stringValue ?? "") + "\n\n> quoted"))
            return result(disposition: p[4].stringValue ?? "", snapshot: snap, replacing: p[5])
        case .composeForward:
            let snap = snapshotValue(
                header: newHeader(), subject: "Fwd: x", to: p[1].listValue ?? [],
                body: (p[2].stringValue ?? "") + "\n\nforwarded",
                attachments: p[3].boolValue == true ? ["report.pdf"] : [],
                source: plainSource((p[2].stringValue ?? "") + "\n\nforwarded"))
            return result(disposition: p[4].stringValue ?? "", snapshot: snap, replacing: p[5])
        case .composeRedirect:
            let snap = snapshotValue(
                header: newHeader(), subject: "x", to: p[1].listValue ?? [], body: "original",
                attachments: ["report.pdf"])
            return result(disposition: p[2].stringValue ?? "", snapshot: snap, replacing: p[3])
        case .inspectRelocation:
            return .list([.string("ok"), .int(0), .int(1)])
        case .readMessage:
            let header = p[0].listValue?.last?.stringValue ?? ""
            let fixture = state.fixtures.withLock { $0[header] } ?? DraftFixture()
            return .list([
                .string("ok"),
                snapshotValue(
                    header: header, subject: fixture.subject, to: fixture.to, body: fixture.body,
                    attachments: fixture.attachments, headers: fixture.headers),
            ])
        case .moveMessage, .copyMessage, .archiveMessage, .trashMessage, .discardDraft:
            return relocation(remaining: call.handler == .copyMessage ? 1 : 0)
        case .setState:
            // Read-back follows the request: marking unread reads back unread.
            let unread = p[1] == .bool(false)
            return .list([.string("ok"), flags(read: unread), flags(read: !unread)])
        case .makeMailbox, .renameMailbox:
            return .list([.string("ok"), .list([.int(0), .int(0)])])
        case .deleteMailbox:
            return .list([.string("ok")])
        case .listSignatures:
            let all = state.signatures.withLock { $0 }.sorted { $0.key < $1.key }
            return .list([.string("ok"), .list(all.map { .list([.string($0.key), .string($0.value)]) })])
        case .accountAddresses:
            return .list([.string("ok"), .list([])])
        case .listRules:
            return .list([.string("ok"), .list(state.rules.withLock { $0 })])
        case .readRule:
            let name = p[0].stringValue ?? ""
            let found = state.rules.withLock { $0.filter { $0.listValue?.first?.stringValue == name } }
            if found.isEmpty { return .list([.string("rule_not_found")]) }
            return found.count > 1 ? .list([.string("rule_ambiguous")]) : .list([.string("ok"), found[0]])
        case .saveRule:
            // Echo the spec back as a snapshot, with no sending actions, and keep it.
            let existing = p[0].stringValue ?? ""
            guard let s = p[1].listValue, s.count == 13 else { return .list([.string("internal")]) }
            let snapshot: ScriptValue = .list(Array(s[0..<13]) + [.string(""), .string(""), .string(""), .string("")])
            return state.rules.withLock { rules in
                if existing.isEmpty {
                    if rules.contains(where: { $0.listValue?.first == s[0] }) { return .list([.string("exists")]) }
                    rules.append(snapshot)
                } else {
                    guard let index = rules.firstIndex(where: { $0.listValue?.first?.stringValue == existing }) else {
                        return .list([.string("rule_not_found")])
                    }
                    // An existing rule keeps its own sending actions.
                    var kept = snapshot.listValue ?? []
                    if let old = rules[index].listValue, old.count == 17 {
                        kept.replaceSubrange(13..<17, with: old[13..<17])
                    }
                    rules[index] = .list(kept)
                }
                return .list([
                    .string("ok"),
                    existing.isEmpty ? snapshot : rules.first { $0.listValue?.first == s[0] } ?? snapshot,
                ])
            }
        case .createReminder:
            state.reminders.withLock { $0.append(p[0].stringValue ?? "") }
            return .list([.string("ok"), .string("x-apple-reminder://R\(state.reminders.withLock { $0.count })")])
        case .deleteReminder:
            return state.reminders.withLock { reminders in
                guard !reminders.isEmpty else { return .list([.string("not_found")]) }
                reminders.removeLast()
                return .list([.string("ok")])
            }
        case .deleteRule:
            let name = p[0].stringValue ?? ""
            return state.rules.withLock { rules in
                let before = rules.count
                rules.removeAll { $0.listValue?.first?.stringValue == name }
                return rules.count < before ? .list([.string("ok")]) : .list([.string("rule_not_found")])
            }
        }
    }
}

func withHarness(
    settings: @escaping SettingsFactory = policy(),
    overrides: [ScriptHandler: Override] = [:], _ body: (Harness) async throws -> Void
) async throws {
    let harness = try await Harness(settings: settings, overrides: overrides)
    defer { harness.cleanup() }
    try await body(harness)
}

typealias SettingsFactory = @Sendable (String) throws -> PolicySettings

func policy(
    send: Bool = false, readOnly: Bool = false, allowlist: Set<String>? = nil, trusted: Set<String> = []
) -> SettingsFactory {
    { folder in
        try PolicySettings(
            readOnly: readOnly, sendEnabled: send, accountAllowlist: allowlist, trustedRecipients: trusted,
            attachmentFolder: folder)
    }
}

extension AppleMailWriteService {
    func allowLegacyFixtureWrites() { allowsUnjournaledOrganize = true }
    func requireJournalFixtureWrites() { allowsUnjournaledOrganize = false }
}
