import AppKit
import MailModel
import SwiftUI
import Synchronization
import XPCProtocol

/// The app's end of the confirmation channel (decision 0017): connects to the agent's confirmation service, keeps
/// the connection up, and shows each prompt in a floating panel. Only a click there answers.
@MainActor
final class ConfirmationLink {
    static let shared = ConfirmationLink()
    private var connection: NSXPCConnection?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        connect()
    }

    private func connect() {
        guard let service = Bundle.main.object(forInfoDictionaryKey: "AMMConfirmService") as? String,
            let requirement = Bundle.main.object(forInfoDictionaryKey: "AMMAgentRequirement") as? String
        else { return }
        let presenter = ConfirmationPresenter { request, reply in
            Task { @MainActor in ConfirmationWindow.shared.show(request, reply: reply) }
        }
        let connection = NSXPCConnection(machServiceName: service, options: [])
        // An interrupted connection (the agent quit or restarted) stays silent until the app sends on it, so the
        // new agent never sees a presenter: drop it, which reconnects through the invalidation handler below.
        connection.interruptionHandler = {
            Task { @MainActor in ConfirmationLink.shared.connection?.invalidate() }
        }
        // When the agent restarts or isn't running, try again shortly; launchd starts it on the next connection.
        connection.invalidationHandler = {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                ConfirmationLink.shared.connect()
            }
        }
        presenter.connect(connection, agentRequirement: requirement)
        self.connection = connection
    }

    /// What cleanups moved in the last day, week or month (decision 0027).
    func reviewCleanups(_ period: CleanupPeriod) async -> Result<CleanupReview, MailServiceError> {
        await call { agent, reply in agent.reviewCleanups(period.rawValue, cleanupID: nil, reply: reply) }
    }

    /// Moves a cleanup run's messages back where they came from.
    func restoreCleanupRun(_ runID: String) async -> Result<WriteResult, MailServiceError> {
        await call { agent, reply in agent.restoreCleanupRun(runID, reply: reply) }
    }

    private func call<Value: Codable & Sendable>(
        _ send: (ConfirmationAgentXPC, @escaping @Sendable (Data) -> Void) -> Void
    ) async -> Result<Value, MailServiceError> {
        guard let connection else { return .failure(.internalError(reason: "The app isn't connected to the agent.")) }
        return await withCheckedContinuation { continuation in
            let resumed = Mutex(false)
            let finish: @Sendable (Result<Value, MailServiceError>) -> Void = { result in
                let first = resumed.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: result) }
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                finish(.failure(.internalError(reason: error.localizedDescription)))
            }
            guard let agent = proxy as? ConfirmationAgentXPC else {
                finish(.failure(.internalError(reason: "The agent's channel has the wrong interface.")))
                return
            }
            send(agent) { data in
                switch try? JSONDecoder().decode(CleanupDeskReply<Value>.self, from: data) {
                case .value(let value): finish(.success(value))
                case .failure(let error): finish(.failure(error))
                case nil: finish(.failure(.internalError(reason: "The agent's reply couldn't be read.")))
                }
            }
        }
    }
}

@MainActor
final class ConfirmationWindow {
    static let shared = ConfirmationWindow()
    private var panel: NSPanel?
    private var reply: (@Sendable (ConfirmationReply.Answer?) -> Void)?
    private var expiry: Task<Void, Never>?

    func show(_ request: ConfirmationRequest, reply: @escaping @Sendable (ConfirmationReply.Answer?) -> Void) {
        finish(nil)
        self.reply = reply
        let decide: (ConfirmationReply.Answer?) -> Void = { [weak self] in self?.finish($0) }
        let host: NSViewController
        switch request {
        case .send(let prompt): host = NSHostingController(rootView: ConfirmationView(prompt: prompt, decide: decide))
        case .ruleChange(let prompt): host = NSHostingController(rootView: RuleChangeView(prompt: prompt, decide: decide))
        case .snooze(let prompt): host = NSHostingController(rootView: SnoozeView(prompt: prompt, decide: decide))
        case .scheduledSend(let prompt):
            host = NSHostingController(rootView: ConfirmationView(prompt: prompt.send, sendAt: prompt.at, decide: decide))
        case .cleanupChange(let prompt):
            host = NSHostingController(rootView: CleanupChangeView(prompt: prompt, decide: decide))
        }
        let panel = KeyPanel(contentViewController: host)
        // Non-activating: the panel comes forward and takes the keyboard on its own, without bringing the app's other
        // windows (the main window, if it's open behind other apps) forward with it.
        panel.styleMask = [.titled, .fullSizeContentView, .nonactivatingPanel]
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.center()
        self.panel = panel
        panel.orderFrontRegardless()
        panel.makeKey()
        let wait = max(request.expiresAt.timeIntervalSinceNow, 0)
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            if !Task.isCancelled { self?.finish(nil) }
        }
    }

    /// Closes the panel and answers once: `nil` when it closes unanswered.
    private func finish(_ answer: ConfirmationReply.Answer?) {
        expiry?.cancel()
        expiry = nil
        panel?.orderOut(nil)
        panel = nil
        if let reply {
            self.reply = nil
            reply(answer)
        }
    }
}

/// A panel that can take the keyboard while the app stays inactive.
final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The send confirmation, laid out like Pistachio's approval panel: what's being sent, field by field.
struct ConfirmationView: View {
    let prompt: ConfirmationPrompt
    /// A scheduled send (decision 0023): when it goes out. Nil for a send now.
    var sendAt: Date?
    let decide: (ConfirmationReply.Answer?) -> Void
    @State private var decided = false

    private func finish(_ answer: ConfirmationReply.Answer) {
        guard !decided else { return }
        decided = true
        decide(answer)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let sendAt {
                SheetHeader(
                    symbol: "clock.badge.checkmark.fill", tint: .green, title: "Send this email later?",
                    subtitle: "An MCP client asked to schedule it. It goes out then only if the draft is unchanged.")
                Card {
                    CardRow(label: "Sends", last: true) {
                        Text(sendAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    }
                }
            } else {
                SheetHeader(
                    symbol: "paperplane.fill", tint: .green, title: "Send this email?",
                    subtitle: "An MCP client asked to send it. Nothing is sent unless you choose Send.")
            }
            Card {
                CardRow(label: "From") { Text(prompt.from).foregroundStyle(.secondary).lineLimit(1) }
                CardRow(label: "To", last: prompt.cc.isEmpty && prompt.bcc.isEmpty && prompt.attachments.isEmpty) {
                    Text(prompt.to.joined(separator: ", ")).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
                if !prompt.cc.isEmpty {
                    CardRow(label: "Cc", last: prompt.bcc.isEmpty && prompt.attachments.isEmpty) {
                        Text(prompt.cc.joined(separator: ", ")).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if !prompt.bcc.isEmpty {
                    CardRow(label: "Bcc", last: prompt.attachments.isEmpty) {
                        Text(prompt.bcc.joined(separator: ", ")).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if !prompt.attachments.isEmpty {
                    CardRow(label: "Attachments", last: true) {
                        Text(prompt.attachments.joined(separator: ", ")).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(prompt.subject.isEmpty ? "(no subject)" : prompt.subject).font(.headline)
                ScrollView {
                    Text(prompt.bodyExcerpt + (prompt.bodyTruncated ? "…" : ""))
                        .font(.callout).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 140)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.35)))
            SheetFooter(note: "Expires " + prompt.expiresAt.formatted(.relative(presentation: .named)), noteSymbol: "clock") {
                Button(sendAt == nil ? "Don't Send" : "Don't Schedule") { finish(.cancel) }
                    .keyboardShortcut(.cancelAction)
                Button(sendAt == nil ? "Send" : "Schedule") { finish(.send) }
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

/// A rule change (decision 0020): the rule as it is and as it will be. Confirm answers like Send.
struct RuleChangeView: View {
    let prompt: RuleChangePrompt
    let decide: (ConfirmationReply.Answer?) -> Void
    @State private var decided = false

    private func finish(_ answer: ConfirmationReply.Answer) {
        guard !decided else { return }
        decided = true
        decide(answer)
    }

    private var title: String {
        switch prompt.kind {
        case .create: "Add the rule \u{201C}\(prompt.name)\u{201D}?"
        case .update: "Change the rule \u{201C}\(prompt.name)\u{201D}?"
        case .delete: "Delete the rule \u{201C}\(prompt.name)\u{201D}?"
        }
    }

    private var confirmLabel: String {
        switch prompt.kind {
        case .create: "Add Rule"
        case .update: "Change Rule"
        case .delete: "Delete Rule"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(
                symbol: prompt.kind == .delete ? "trash.fill" : "line.3.horizontal.decrease.circle.fill",
                tint: prompt.kind == .delete ? .red : .blue, title: title,
                subtitle: "An MCP client asked for this. Mail's rules stay as they are unless you confirm.")
            if !prompt.before.isEmpty { section(prompt.after.isEmpty ? "Rule" : "Now", prompt.before) }
            if !prompt.after.isEmpty { section(prompt.before.isEmpty ? "Rule" : "After", prompt.after) }
            if !prompt.notes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(prompt.notes, id: \.self) { note in
                        Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            SheetFooter(note: "Expires " + prompt.expiresAt.formatted(.relative(presentation: .named)), noteSymbol: "clock") {
                Button("Don't Change") { finish(.cancel) }.keyboardShortcut(.cancelAction)
                Button(confirmLabel, role: prompt.kind == .delete ? .destructive : nil) { finish(.send) }
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func section(_ heading: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(heading).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.35)))
    }
}

/// A snooze (decision 0022): the messages, and when they come back. Snooze answers like Send.
struct SnoozeView: View {
    let prompt: SnoozePrompt
    let decide: (ConfirmationReply.Answer?) -> Void
    @State private var decided = false

    private func finish(_ answer: ConfirmationReply.Answer) {
        guard !decided else { return }
        decided = true
        decide(answer)
    }

    private var title: String {
        prompt.messages.count == 1 ? "Snooze this message?" : "Snooze \(prompt.messages.count) messages?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(
                symbol: "moon.zzz.fill", tint: .indigo, title: title,
                subtitle: "An MCP client asked for this. Nothing moves unless you choose Snooze.")
            Card {
                CardRow(label: "Back in Inbox", last: true) {
                    Text(prompt.until.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Messages").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(prompt.messages.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.callout).lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                }
                .frame(maxHeight: 160)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.35)))
            Label(
                "They move to a Snoozed mailbox now and back to the Inbox, unread, at that time.",
                systemImage: "info.circle"
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SheetFooter(note: "Expires " + prompt.expiresAt.formatted(.relative(presentation: .named)), noteSymbol: "clock") {
                Button("Don't Snooze") { finish(.cancel) }.keyboardShortcut(.cancelAction)
                Button("Snooze") { finish(.send) }
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

/// A standing cleanup change (decision 0027): the definition in words and, for a new or changed cleanup, what its
/// first run would move.
struct CleanupChangeView: View {
    let prompt: CleanupPrompt
    let decide: (ConfirmationReply.Answer?) -> Void
    @State private var decided = false

    private func finish(_ answer: ConfirmationReply.Answer) {
        guard !decided else { return }
        decided = true
        decide(answer)
    }

    private var verb: String {
        switch prompt.kind {
        case .create: "Add"
        case .update: "Change"
        case .delete: "Delete"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(
                symbol: "sparkles", tint: .teal, title: "\(verb) the cleanup “\(prompt.name)”?",
                subtitle: "An MCP client asked for this. Nothing changes unless you choose \(verb).")
            Card {
                ForEach(Array(prompt.lines.enumerated()), id: \.offset) { index, line in
                    Text(line).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                    if index < prompt.lines.count - 1 { Divider() }
                }
            }
            if prompt.kind != .delete {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        prompt.firstRunCount == 1
                            ? "Right now it would move 1 message" : "Right now it would move \(prompt.firstRunCount) messages"
                    )
                    .font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(prompt.samples.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.callout).lineLimit(1).truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .textSelection(.enabled)
                    }
                    .frame(maxHeight: 160)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.35)))
                Label(
                    "It runs every hour. Flagged mail is kept, nothing is deleted permanently, and you can review and restore what it moved.",
                    systemImage: "info.circle"
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            SheetFooter(note: "Expires " + prompt.expiresAt.formatted(.relative(presentation: .named)), noteSymbol: "clock") {
                Button("Don't \(verb)") { finish(.cancel) }.keyboardShortcut(.cancelAction)
                Button(verb) { finish(.send) }
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}
