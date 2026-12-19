import AppKit
import MailModel
import ServiceManagement
import SwiftUI

/// The main window: a sidebar of pages and the page on the right, laid out like Pistachio's.
struct MainWindow: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(AppModel.Page.allCases) { page in
                    NavRow(
                        title: page.title, symbol: page.symbol, count: page == .activity ? attention : nil,
                        badge: page == .activity, selected: model.page == page
                    ) { model.page = page }
                }
                Spacer()
            }
            .padding(10)
            .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 280)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch model.page {
                    case .overview: OverviewPage(model: model)
                    case .permissions: PermissionsPage(model: model)
                    case .connect: ConnectPage(model: model)
                    case .sending: SendingPage(model: model)
                    case .activity: ActivityPage(model: model)
                    }
                }
                .padding(28)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refresh()
        }
    }

    /// Sends waiting for an answer, shown as a badge on Activity.
    private var attention: Int? { model.pendingSends > 0 ? model.pendingSends : nil }
}

// MARK: Shared bits

extension AppModel.Access {
    var label: String {
        switch self {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notDetermined: "Not asked yet"
        case .unknown: "Unknown"
        }
    }
    var dot: Color {
        switch self {
        case .granted: .green
        case .denied: .red
        case .notDetermined: .orange
        case .unknown: .gray
        }
    }
}

extension SMAppService.Status {
    var label: String {
        switch self {
        case .enabled: "On"
        case .notRegistered: "Off"
        case .requiresApproval: "Waiting for approval in Login Items"
        case .notFound: "Not found in the app"
        @unknown default: "Unknown"
        }
    }
    var dot: Color {
        switch self {
        case .enabled: .green
        case .requiresApproval: .orange
        case .notRegistered, .notFound: .red
        @unknown default: .gray
        }
    }
}

/// "16,068 messages, updated 2 minutes ago", or why there's no figure.
enum IndexText {
    @MainActor static func describe(_ model: AppModel) -> String {
        guard model.agentRunning else { return "Agent off" }
        guard let report = model.report else { return model.checkingAgent ? "Checking…" : "Agent not answering" }
        let count = report.indexedMessages.formatted() + " messages"
        guard let date = report.indexDate else { return count }
        return count + ", updated " + date.formatted(.relative(presentation: .named))
    }
}

/// A coloured dot and a word, for the right side of a card row.
struct StatusText: View {
    let text: String
    let dot: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(dot).frame(width: 8, height: 8)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

struct PageTitle: View {
    let symbol: String
    var tint: Color = .blue
    let title: String
    let subtitle: String
    var body: some View { SheetHeader(symbol: symbol, tint: tint, title: title, subtitle: subtitle) }
}

// MARK: Pages

struct OverviewPage: View {
    let model: AppModel

    var body: some View {
        PageTitle(
            symbol: "envelope.fill", title: "Apple Mail MCP",
            subtitle: model.setupComplete
                ? "Ready. MCP clients can search, read and draft your mail."
                : "Finish these steps so MCP clients can reach your mail.")
        if let error = model.actionError {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
        if !model.setupComplete { SetupCard(model: model) }
        Card {
            CardRow(label: "Background agent") {
                HStack(spacing: 10) {
                    StatusText(text: model.agent.label, dot: model.agent.dot)
                    Toggle("", isOn: Binding(get: { model.agentRunning }, set: { model.setAgent(on: $0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
            }
            CardRow(label: "Mail data") {
                StatusText(text: model.fullDiskAccess.label, dot: model.fullDiskAccess.dot)
            }
            CardRow(label: "Index") { Text(IndexText.describe(model)).foregroundStyle(.secondary) }
            CardRow(label: "Sending", last: true) {
                StatusText(
                    text: model.settings?.sendEnabled == true ? "On, with confirmation" : "Off",
                    dot: model.settings?.sendEnabled == true ? .green : .gray)
            }
        }
        VStack(spacing: 10) {
            LinkCard(
                symbol: "hand.raised", title: "Permissions",
                detail: model.fullDiskAccess == .granted ? "Mail data readable" : "Full Disk Access needed",
                dot: model.fullDiskAccess.dot
            ) { model.page = .permissions }
            LinkCard(
                symbol: "point.3.connected.trianglepath.dotted", title: "Connect a Client",
                detail: model.shimPath
            ) { model.page = .connect }
            LinkCard(
                symbol: "clock.arrow.circlepath", title: "Activity",
                detail: model.activity.first.map { "Last: \(ActivityRow.describe($0))" } ?? "Nothing written yet"
            ) { model.page = .activity }
        }
    }
}

struct PermissionsPage: View {
    let model: AppModel

    var body: some View {
        PageTitle(
            symbol: "hand.raised.fill", tint: .orange, title: "Permissions",
            subtitle: "What macOS allows the background agent to do, as the agent reports it.")
        Card {
            CardRow(label: "Full Disk Access") {
                HStack(spacing: 10) {
                    StatusText(text: model.fullDiskAccess.label, dot: model.fullDiskAccess.dot)
                    Button("Open Settings") { model.openFullDiskAccess() }
                }
            }
            CardRow(label: "Control Mail", last: true) {
                HStack(spacing: 10) {
                    StatusText(text: model.mailControl.label, dot: model.mailControl.dot)
                    if model.mailControl == .notDetermined {
                        Button(model.requestingMailAccess ? "Asking…" : "Ask Now") { model.requestMailAccess() }
                            .disabled(model.requestingMailAccess || !model.agentRunning)
                    } else {
                        Button("Open Settings") { model.openAutomation() }
                    }
                }
            }
        }
        Text(
            "Full Disk Access lets the agent read Mail's data to build its search index; turn on Apple Mail MCP in "
                + "that list. Control Mail lets it create drafts, file messages and send what you confirm; macOS asks "
                + "the first time it's needed."
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct ConnectPage: View {
    let model: AppModel

    var body: some View {
        PageTitle(
            symbol: "point.3.connected.trianglepath.dotted", tint: .indigo, title: "Connect a Client",
            subtitle: "Point any MCP client at the server inside this app.")
        Card {
            CardRow(label: "Server") {
                HStack(spacing: 8) {
                    Text(model.shimPath).font(.callout.monospaced()).lineLimit(1).truncationMode(.head)
                        .textSelection(.enabled)
                    Button { model.copy(model.shimPath) } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless).help("Copy path")
                }
            }
            CardRow(label: "Claude Code", last: true) {
                Button("Copy Command") { model.copy(model.addCommand) }
            }
        }
        Text(model.addCommand).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        Text("Only this signed server can reach the agent; other copies are refused.")
            .font(.callout).foregroundStyle(.secondary)
    }
}

struct SendingPage: View {
    let model: AppModel
    @State private var newRecipient = ""

    private static let timeouts: [(String, TimeInterval)] = [
        ("5 minutes", 300), ("10 minutes", 600), ("30 minutes", 1_800), ("1 hour", 3_600), ("1 day", 86_400),
    ]

    var body: some View {
        PageTitle(
            symbol: "paperplane.fill", tint: .green, title: "Sending",
            subtitle: "Mail is only sent after you confirm it, unless every recipient is trusted.")
        if let problem = model.settingsProblem {
            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let error = model.actionError {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let settings = model.settings {
            Card {
                CardRow(label: "Allow sending") {
                    Toggle("", isOn: Binding(get: { settings.sendEnabled }, set: { model.updateSettings(sendEnabled: $0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                CardRow(label: "Read only") {
                    Toggle("", isOn: Binding(get: { settings.readOnly }, set: { model.updateSettings(readOnly: $0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                CardRow(label: "Confirmation stays open for") {
                    Picker("", selection: Binding(
                        get: { settings.confirmationTimeout }, set: { model.updateSettings(confirmationTimeout: $0) })
                    ) {
                        ForEach(Self.timeouts, id: \.1) { Text($0.0).tag($0.1) }
                        if !Self.timeouts.contains(where: { $0.1 == settings.confirmationTimeout }) {
                            Text("\(Int(settings.confirmationTimeout)) seconds").tag(settings.confirmationTimeout)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
                CardRow(label: "Attachments from", last: true) {
                    HStack(spacing: 8) {
                        Text((settings.attachmentFolder as NSString).abbreviatingWithTildeInPath)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        Button("Choose…") { chooseFolder() }
                    }
                }
            }
            Text("Trusted recipients").font(.headline).padding(.top, 4)
            Card {
                ForEach(settings.trustedRecipients.sorted(), id: \.self) { entry in
                    CardRow(label: entry) {
                        Button {
                            var next = settings.trustedRecipients
                            next.remove(entry)
                            model.updateSettings(trustedRecipients: next)
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove")
                    }
                }
                HStack(spacing: 8) {
                    TextField("Address or domain to trust", text: $newRecipient)
                        .textFieldStyle(.plain).onSubmit(add)
                    Button("Add", action: add).disabled(newRecipient.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.vertical, 11)
            }
            Text("Enter a full address or a whole domain (example.com; subdomains don't match). A send to recipients who "
                + "are all trusted skips the confirmation. The agent restarts on its own to apply changes.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func add() {
        let entry = newRecipient.trimmingCharacters(in: .whitespaces).lowercased()
        guard !entry.isEmpty, let settings = model.settings else { return }
        model.updateSettings(trustedRecipients: settings.trustedRecipients.union([entry]))
        if model.actionError == nil { newRecipient = "" }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let url = panel.url { model.updateSettings(attachmentFolder: url.path) }
    }
}

struct ActivityPage: View {
    let model: AppModel
    @State private var filter = Filter.all
    @State private var expanded: String?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", sends = "Sends", changes = "Changes", problems = "Problems"
        var id: Self { self }

        func admits(_ entry: AppModel.ActivityEntry) -> Bool {
            switch self {
            case .all: true
            case .sends: entry.op.contains("send")
            case .changes: !entry.op.contains("send")
            case .problems: ["denied", "failed", "unverified", "declined", "expired"].contains(entry.outcome)
            }
        }
    }

    var body: some View {
        PageTitle(
            symbol: "clock.arrow.circlepath", tint: .purple, title: "Activity",
            subtitle: "Every draft, change and send the agent made, newest first. Message text is never recorded.")
        CleanupReviewSection()
        Text("Writes and sends").font(.headline).padding(.top, 4)
        HStack {
            Picker("", selection: $filter) { ForEach(Filter.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer()
            Button("Export…") { model.exportActivity() }.disabled(model.activity.isEmpty)
        }
        let shown = Array(model.activity.filter(filter.admits).prefix(100))
        if shown.isEmpty {
            Text(model.activity.isEmpty ? "Nothing written yet." : "Nothing matches.").foregroundStyle(.secondary)
        } else {
            Card {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                    ActivityRow(
                        entry: entry, last: index == shown.count - 1, expanded: expanded == entry.id
                    ) { expanded = expanded == entry.id ? nil : entry.id }
                }
            }
        }
    }
}

/// What standing cleanups moved in the last day, week or month, by run, each with a Restore button (decision 0027).
/// It asks the agent over the confirmation channel, which admits only this app.
struct CleanupReviewSection: View {
    @State private var period = CleanupPeriod.day
    @State private var review: CleanupReview?
    @State private var problem: String?
    @State private var restoring: String?
    @State private var note: String?
    @State private var expanded: Set<String> = []

    /// One cleanup run's messages in the review, newest run first.
    struct Run: Identifiable {
        let id: String
        let name: String
        let at: Date
        let items: [CleanupReviewItem]
        var unrestored: Int { items.filter { !$0.restored }.count }
    }

    var body: some View {
        HStack {
            Text("Cleanups").font(.headline)
            Spacer()
            Picker("", selection: $period) {
                ForEach(CleanupPeriod.allCases, id: \.self) { Text(Self.label(for: $0)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .padding(.top, 4)
        Group {
            if let problem {
                Text(problem).foregroundStyle(.secondary)
            } else if let review {
                summary(review)
                let runs = Self.runs(review)
                if !runs.isEmpty {
                    Card {
                        ForEach(Array(runs.enumerated()), id: \.element.id) { index, run in
                            row(run, last: index == runs.count - 1)
                        }
                    }
                }
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: period) { await load() }
    }

    private func summary(_ review: CleanupReview) -> some View {
        var text = "\(review.moved) moved \(Self.window(for: review.period))."
        if review.moved == 0 { text = "Nothing moved \(Self.window(for: review.period))." }
        if review.moved > review.items.count { text += " The newest \(review.items.count) are listed." }
        return VStack(alignment: .leading, spacing: 4) {
            Text(text).foregroundStyle(.secondary)
            if !review.bySender.isEmpty {
                Text(review.bySender.prefix(5).map { "\($0.key) \($0.count)" }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.tertiary).lineLimit(2)
            }
        }
    }

    private func row(_ run: Run, last: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Button {
                    if expanded.contains(run.id) { expanded.remove(run.id) } else { expanded.insert(run.id) }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: expanded.contains(run.id) ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        Text(run.name).foregroundStyle(.primary)
                        Text(run.items.count == 1 ? "1 message" : "\(run.items.count) messages")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        Text(run.at.formatted(.relative(presentation: .named)))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if run.unrestored == 0 {
                    Text("Restored").font(.callout).foregroundStyle(.secondary)
                } else {
                    Button(restoring == run.id ? "Restoring…" : "Restore") { Task { await restore(run) } }
                        .disabled(restoring != nil)
                        .help("Move this run's messages back where they came from")
                }
            }
            .padding(.vertical, 11)
            if expanded.contains(run.id) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(run.items, id: \.message.messageID) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.message.subject.text.isEmpty ? "(not in the index)" : item.message.subject.text)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(item.message.from.map { $0.name ?? $0.email } ?? "")
                                .lineLimit(1).foregroundStyle(.secondary)
                            if item.restored { Image(systemName: "arrow.uturn.backward").foregroundStyle(.secondary) }
                        }
                    }
                }
                .font(.callout)
                .padding(.leading, 20).padding(.bottom, 11)
            }
            if !last { Divider() }
        }
    }

    private func load() async {
        switch await ConfirmationLink.shared.reviewCleanups(period) {
        case .success(let value):
            review = value
            problem = nil
        case .failure(let error):
            review = nil
            problem = Self.describe(error)
        }
    }

    private func restore(_ run: Run) async {
        restoring = run.id
        defer { restoring = nil }
        switch await ConfirmationLink.shared.restoreCleanupRun(run.id) {
        case .success(let result):
            let moved = result.outcomes.filter { $0.status == .verified || $0.status == .unverified }.count
            let failed = result.outcomes.filter { $0.status == .failed }.count
            note = "Restored \(moved) of \(run.unrestored) from \(run.name)." + (failed > 0 ? " \(failed) failed." : "")
        case .failure(let error):
            note = "Couldn't restore \(run.name): \(Self.describe(error))"
        }
        await load()
    }

    /// The review's items grouped by run, in the review's newest-first order.
    static func runs(_ review: CleanupReview) -> [Run] {
        var order: [String] = []
        var grouped: [String: [CleanupReviewItem]] = [:]
        for item in review.items {
            if grouped[item.runID] == nil { order.append(item.runID) }
            grouped[item.runID, default: []].append(item)
        }
        return order.compactMap { id in
            guard let items = grouped[id], let first = items.first else { return nil }
            return Run(id: id, name: first.cleanupName, at: first.at, items: items)
        }
    }

    static func label(for period: CleanupPeriod) -> String {
        switch period {
        case .day: "Day"
        case .week: "Week"
        case .month: "Month"
        }
    }

    static func window(for period: CleanupPeriod) -> String {
        switch period {
        case .day: "in the last 24 hours"
        case .week: "in the last 7 days"
        case .month: "in the last 30 days"
        }
    }

    static func describe(_ error: MailServiceError) -> String {
        switch error {
        case .policyDenied(let reason): "Not allowed: \(reason.replacingOccurrences(of: "_", with: " "))."
        case .notFound: "Nothing left to restore in that run."
        case .internalError(let reason), .mailUnavailable(let reason): reason
        default: String(describing: error)
        }
    }
}

struct ActivityRow: View {
    let entry: AppModel.ActivityEntry
    var last = false
    var expanded = false
    var toggle: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { toggle?() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Circle().fill(Self.tint(entry.outcome)).frame(width: 8, height: 8)
                    Text(Self.describe(entry)).foregroundStyle(.primary)
                    Spacer(minLength: 12)
                    Text(entry.date.map { $0.formatted(.relative(presentation: .named)) } ?? entry.ts)
                        .font(.callout).foregroundStyle(.secondary)
                    if toggle != nil {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.date?.formatted(date: .abbreviated, time: .standard) ?? entry.ts)
                    ForEach(entry.ids, id: \.self) { Text($0).font(.callout.monospaced()).textSelection(.enabled) }
                    if let digests = entry.digests, !digests.isEmpty {
                        Text("Digests: " + digests.keys.sorted().joined(separator: ", "))
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                .padding(.leading, 20).padding(.bottom, 11)
            }
            if !last { Divider() }
        }
    }

    static func tint(_ outcome: String) -> Color {
        switch outcome {
        case "allowed", "verified", "confirmed", "sent", "unchanged": .green
        case "pending": .orange
        case "denied", "failed", "unverified", "declined", "expired": .red
        default: .gray
        }
    }

    /// "Draft created", "Send declined (user declined)" and so on, from the audit log's words.
    static func describe(_ entry: AppModel.ActivityEntry) -> String {
        let operation = entry.op.replacingOccurrences(of: "_", with: " ")
        var text = operation.prefix(1).uppercased() + operation.dropFirst() + ": " + entry.outcome
        if let reason = entry.reason { text += " (\(reason.replacingOccurrences(of: "_", with: " ")))" }
        return text
    }
}
