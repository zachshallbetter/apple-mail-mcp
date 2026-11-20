import AppKit
import MailPolicy
import Observation
import ServiceManagement

/// What the window and menu bar show: the agent's registration, the agent's own status asked through the shim
/// (`AgentReport`), and the agent's `settings.json` and audit log in its support folder (decision 0005). The app never
/// opens the index.
@MainActor @Observable
final class AppModel {
    enum Page: String, CaseIterable, Identifiable {
        case overview, permissions, connect, sending, activity
        var id: Self { self }
        var title: String {
            switch self {
            case .overview: "Overview"
            case .permissions: "Permissions"
            case .connect: "Connect a Client"
            case .sending: "Sending"
            case .activity: "Activity"
            }
        }
        var symbol: String {
            switch self {
            case .overview: "gauge.with.dots.needle.33percent"
            case .permissions: "hand.raised"
            case .connect: "point.3.connected.trianglepath.dotted"
            case .sending: "paperplane"
            case .activity: "clock.arrow.circlepath"
            }
        }
    }

    enum Access: Equatable {
        case granted, denied, notDetermined, unknown
    }

    /// One line of the audit log (MailPolicy.AuditLog): what was done, how it ended and why.
    struct ActivityEntry: Identifiable, Hashable, Decodable {
        var ts: String
        var op: String
        var outcome: String
        var ids: [String]
        var digests: [String: String]?
        var reason: String?
        var id: String { ts + op + (ids.first ?? "") }
        var date: Date? { try? Date(ts, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }
    }

    var page: Page = .overview
    private(set) var agent: SMAppService.Status = .notFound
    private(set) var fullDiskAccess: Access = .unknown
    private(set) var report: AgentReport?
    private(set) var checkingAgent = false
    private(set) var settings: PolicySettings?
    private(set) var settingsProblem: String?
    private(set) var activity: [ActivityEntry] = []
    var actionError: String?
    private(set) var requestingMailAccess = false
    var openMainWindow: () -> Void = {}
    var openSettingsWindow: () -> Void = {}

    let supportFolder: URL
    private let service: SMAppService?

    init(bundle: Bundle = .main) {
        // The agent's folder is named after the app's bundle identifier (AMMSupportFolderName = APP_PREFIX). A built
        // app always has one; the fallback is direct mode's folder name.
        let prefix = bundle.bundleIdentifier ?? "Apple Mail MCP"
        supportFolder = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(prefix, isDirectory: true)
        service = (bundle.object(forInfoDictionaryKey: "AMMAgentPlistName") as? String).map {
            SMAppService.agent(plistName: $0)
        }
    }

    /// The shim inside this app, for MCP client setup.
    var shimPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/apple-mail-mcp").path }

    var addCommand: String { "claude mcp add apple-mail -- \"\(shimPath)\"" }

    var agentRunning: Bool { agent == .enabled }

    func refresh() {
        agent = service?.status ?? .notFound
        loadSettings()
        loadActivity()
        guard agentRunning else {
            report = nil
            fullDiskAccess = .unknown
            return
        }
        guard !checkingAgent else { return }
        checkingAgent = true
        let shim = URL(fileURLWithPath: shimPath)
        Task {
            let fetched = await AgentReport.fetch(shim: shim)
            report = fetched
            fullDiskAccess = fetched?.access("full_disk_access") ?? .unknown
            checkingAgent = false
        }
    }

    /// Has the agent ask Mail for account addresses, which shows macOS's prompt for it to control Mail if that hasn't
    /// been answered, then reads the status again. Waits up to two minutes for the answer.
    func requestMailAccess() {
        guard agentRunning, !requestingMailAccess else { return }
        requestingMailAccess = true
        let shim = URL(fileURLWithPath: shimPath)
        Task {
            let fetched = await AgentReport.fetch(shim: shim, first: "list_accounts", timeout: 120)
            if let fetched {
                report = fetched
                fullDiskAccess = fetched.access("full_disk_access")
            }
            requestingMailAccess = false
        }
    }

    /// Steps left before a client can use the agent, in order.
    var setupComplete: Bool { agentRunning && fullDiskAccess == .granted && mailControl == .granted }

    /// Permission to control Mail as the agent reports it; unknown until the agent answers.
    var mailControl: Access { report?.access("automation_mail") ?? .unknown }

    /// Turns the agent on or off. Turning it on also opens the app at login, so the menu bar icon is there after a
    /// restart; that can be turned off on its own in Settings.
    func setAgent(on: Bool) {
        guard let service else {
            actionError = "The app's Info.plist does not name the agent."
            return
        }
        do {
            if on {
                try service.register()
                if SMAppService.mainApp.status == .notRegistered { try? SMAppService.mainApp.register() }
            } else {
                try service.unregister()
            }
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
        refresh()
    }

    /// Whether the app opens at login (SMAppService.mainApp).
    var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            actionError = nil
        } catch {
            actionError = error.localizedDescription
        }
        refresh()
    }

    /// What the menu bar icon shows.
    enum Condition { case ready, needsSetup, off, waiting }

    var condition: Condition {
        if pendingSends > 0 { return .waiting }
        if !agentRunning { return .off }
        return setupComplete ? .ready : .needsSetup
    }

    /// Sends waiting for confirmation: confirmations whose newest audit record is still `pending` and that are younger
    /// than the confirmation window (an expired one may never get a closing record).
    var pendingSends: Int {
        let window = settings?.confirmationTimeout ?? PolicySettings.defaultConfirmationTimeout
        var settled = Set<String>()
        var pending = 0
        for entry in activity.prefix(200) where entry.op == "request_send" || entry.op == "confirm_send" {
            guard let id = entry.ids.first, !settled.contains(id) else { continue }
            settled.insert(id)
            if entry.outcome == "pending", let date = entry.date, Date().timeIntervalSince(date) < window { pending += 1 }
        }
        return pending
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    func openFullDiskAccess() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
    }

    func openAutomation() { open("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") }

    /// Saves the whole audit log, oldest record first (rotated files `audit.log.N` … `audit.log.1`, then `audit.log`),
    /// as one JSON Lines file the user picks.
    func exportActivity() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Apple Mail MCP activity.jsonl"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let base = supportFolder.appendingPathComponent("audit.log")
        var parts: [URL] = (1...20).reversed().map { URL(fileURLWithPath: base.path + ".\($0)") }
        parts.append(base)
        var data = Data()
        for part in parts { if let chunk = try? Data(contentsOf: part) { data.append(chunk) } }
        do {
            try data.write(to: destination, options: .atomic)
            actionError = nil
        } catch {
            actionError = "The activity wasn't exported: \(error.localizedDescription)"
        }
    }

    func revealSupportFolder() { NSWorkspace.shared.activateFileViewerSelecting([supportFolder]) }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }

    /// Builds new settings from the current ones with `change` applied, validates them (PolicySettings checks every
    /// field), and writes them to the agent's folder. The agent restarts itself when the file changes.
    func updateSettings(
        readOnly: Bool? = nil, sendEnabled: Bool? = nil, trustedRecipients: Set<String>? = nil,
        attachmentFolder: String? = nil, confirmationTimeout: TimeInterval? = nil
    ) {
        let current = settings ?? (try? PolicySettings())
        guard let current else { return }
        do {
            let next = try PolicySettings(
                readOnly: readOnly ?? current.readOnly, sendEnabled: sendEnabled ?? current.sendEnabled,
                accountAllowlist: current.accountAllowlist,
                trustedRecipients: trustedRecipients ?? current.trustedRecipients,
                attachmentFolder: attachmentFolder ?? current.attachmentFolder,
                confirmationTimeout: confirmationTimeout ?? current.confirmationTimeout)
            try Self.write(next, to: supportFolder.appendingPathComponent("settings.json"))
            settings = next
            settingsProblem = nil
            actionError = nil
        } catch {
            actionError = "Settings weren't saved: \(error)"
        }
    }

    /// Writes owner-only (0600) to a new file beside the target and renames it over the target, so the agent never
    /// reads a half-written file and `SupportFiles.checkSettingsFile` accepts the result.
    static func write(_ settings: PolicySettings, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".settings-\(UUID().uuidString).json")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func loadSettings() {
        let url = supportFolder.appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            settingsProblem = nil
            settings = try? PolicySettings()
            return
        }
        do {
            try SupportFiles.checkSettingsFile(url.path)
            settings = try JSONDecoder().decode(PolicySettings.self, from: Data(contentsOf: url))
            settingsProblem = nil
        } catch {
            settings = nil
            settingsProblem = "settings.json can't be used, so the agent won't start: \(error)"
        }
    }

    /// The newest 200 entries, newest first. Lines that don't parse are skipped: the agent wrote them, and a
    /// display error must not hide the rest.
    private func loadActivity() {
        let url = supportFolder.appendingPathComponent("audit.log")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            activity = []
            return
        }
        let decoder = JSONDecoder()
        activity = text.split(separator: "\n").suffix(200).reversed().compactMap {
            try? decoder.decode(ActivityEntry.self, from: Data($0.utf8))
        }
    }
}
