import AppKit
import CryptoKit
import Foundation
import MailModel
import MailPolicy
import MailRuntime
import MailService
import XPCProtocol
import os

// Launch agent registered by the app through SMAppService (decision 0006). It keeps the index current from Mail's
// data, reads it, writes through Mail under policy, and serves all of that over XPC to the shim, the only peer the
// listener admits (spike S2). Its index, audit log and settings live in Application Support/<app bundle id>
// (decision 0005).
//
// The main thread must stay free: AppleScriptExecutor runs NSAppleScript there, so the main run loop only runs.

// The subsystem is the agent's own bundle identifier (<APP_PREFIX>.agent), so each build logs under its own prefix.
let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "apple-mail-mcp.agent", category: "agent")
@Sendable func log(_ message: String) { logger.notice("\(message, privacy: .public)") }

func required(_ key: String) -> String {
    guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else {
        logger.fault("missing Info.plist key \(key, privacy: .public)")
        exit(78)  // EX_CONFIG
    }
    return value
}

let serverVersion = required("CFBundleShortVersionString")
let machService = required("AMMMachService")
let configuration: XPCConfiguration
do {
    configuration = try XPCConfiguration(peerRequirement: required("AMMShimRequirement"))
} catch {
    logger.fault("the shim requirement in Info.plist is not a valid code signing requirement")
    exit(78)
}
let support = URL(fileURLWithPath: NSHomeDirectory())
    .appendingPathComponent("Library/Application Support", isDirectory: true)
    .appendingPathComponent(required("AMMSupportFolderName"), isDirectory: true)

nonisolated(unsafe) var settingsWatcher: (any DispatchSourceFileSystemObject)?
// Send confirmations go to the host app over the agent's second service, which admits only the app (decision 0017).
// With no app connected, the agent opens it: the app sits three levels above Contents/Helpers/<agent>.
let appURL = Bundle.main.executableURL?.resolvingSymlinksInPath()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let broker = ConfirmationBroker(requirement: required("AMMAppRequirement")) {
    // A running app reconnects by itself within seconds; opening it again would reopen its main window.
    guard let appURL, let appID = Bundle(url: appURL)?.bundleIdentifier,
        NSRunningApplication.runningApplications(withBundleIdentifier: appID).isEmpty
    else { return }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
        if let error { log("could not open the app for a confirmation: \(error.localizedDescription)") }
    }
}

/// Shows sends and rule changes in the host app; only the app's answer, naming the prompt's digest, counts.
struct AppPrompter: ConfirmationPrompter {
    let broker: ConfirmationBroker
    func ask(_ draft: DraftSnapshot, confirmationID: String, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        let expires = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        guard let prompt = ConfirmationDialog.prompt(for: draft, confirmationID: confirmationID, expiresAt: expires)
        else { return .noAnswer }
        return Self.answer(await broker.ask(.send(prompt)))
    }

    func askRuleChange(_ prompt: RuleChangePrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        Self.answer(await broker.ask(.ruleChange(prompt)))
    }

    func askSnooze(_ prompt: SnoozePrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        Self.answer(await broker.ask(.snooze(prompt)))
    }

    func askScheduledSend(_ prompt: ScheduledSendPrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        Self.answer(await broker.ask(.scheduledSend(prompt)))
    }

    func askCleanupChange(_ prompt: CleanupPrompt, timeoutSeconds: Int) async -> ConfirmationDialog.Answer {
        Self.answer(await broker.ask(.cleanupChange(prompt)))
    }

    static func answer(_ outcome: ConfirmationBroker.Outcome) -> ConfirmationDialog.Answer {
        switch outcome {
        case .send: .send
        case .cancel: .cancel
        case .noAnswer: .noAnswer
        }
    }
}

let runtime: MailRuntime
do {
    runtime = try MailRuntime(
        supportDirectory: support, serverVersion: serverVersion, prompter: AppPrompter(broker: broker), log: log)
} catch {
    logger.fault("\(error.description, privacy: .public)")
    exit(1)
}
// The app's Activity page reviews and restores cleanups over the confirmation channel, through the same write
// service as clients (decision 0027).
let cleanupWriter = runtime.writeService
broker.serve(
    CleanupDesk(
        review: { period, cleanupID throws(MailServiceError) in
            try await cleanupWriter.reviewCleanups(period: period, cleanupID: cleanupID)
        },
        restore: { runID throws(MailServiceError) in
            try await cleanupWriter.restoreCleanupMessages(runID: runID, messageIDs: [])
        }))
runtime.startSync()
runtime.startTimedActions()

// Settings are read once at start. When the app saves new ones the agent exits; launchd starts it again, with the new
// settings, on the next connection.
let settingsPath = support.appendingPathComponent("settings.json").path
func settingsStamp() -> [FileAttributeKey: Any]? {
    (try? FileManager.default.attributesOfItem(atPath: settingsPath))?.filter {
        [.size, .modificationDate, .systemFileNumber].contains($0.key)
    }
}
let startStamp = settingsStamp().map { NSDictionary(dictionary: $0) }
let folderFD = open(support.path, O_EVTONLY)
if folderFD >= 0 {
    // On the main queue: top-level code is main-actor isolated, so its handler must run there. The folder also holds
    // the index and follow-up store, whose side files fire this often; the stamp check makes those no-ops.
    let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folderFD, eventMask: .write, queue: .main)
    watcher.setEventHandler {
        let now = settingsStamp().map { NSDictionary(dictionary: $0) }
        guard now != startStamp else { return }
        log("settings.json changed; exiting so launchd starts the agent with the new settings")
        exit(0)
    }
    watcher.resume()
    settingsWatcher = watcher
}

let delegate = XPCMailListenerDelegate(
    service: runtime.readService, writeService: runtime.writeService, configuration: configuration)
let listener = NSXPCListener(machServiceName: machService)
if let requirement = configuration.peerRequirement { listener.setConnectionCodeSigningRequirement(requirement) }
listener.delegate = delegate
listener.resume()
let confirmListener = NSXPCListener(machServiceName: required("AMMConfirmService"))
confirmListener.setConnectionCodeSigningRequirement(required("AMMAppRequirement"))
confirmListener.delegate = broker
confirmListener.resume()
// Mail events from the MailKit extension (spike S6): each one starts a sync pass, or joins the one running, so a new
// message reaches the index without waiting for the timed pass. Only a short hash of the Message-ID is logged.
final class MailEventsReceiver: NSObject, NSXPCListenerDelegate, MailEventsXPC, @unchecked Sendable {
    let engine: SyncEngine

    init(engine: SyncEngine) { self.engine = engine }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: MailEventsXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func messageArrived(_ messageID: String, reply: @escaping @Sendable (Bool) -> Void) {
        let tag = MailEventsReceiver.tag(messageID)
        reply(true)
        let engine = engine
        Task.detached {
            let started = Date()
            do {
                let report = try await engine.syncNow()
                log(
                    "mail event \(tag): sync \(String(format: "%.2f", Date().timeIntervalSince(started))) s, \(report.indexed) indexed"
                )
            } catch {
                log("mail event \(tag): sync failed: \(error)")
            }
        }
    }

    /// The first 8 hex digits of the Message-ID's SHA-256, enough to match events to messages in a test.
    static func tag(_ messageID: String) -> String {
        guard !messageID.isEmpty else { return "none" }
        return SHA256.hash(data: Data(messageID.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

let eventsReceiver = MailEventsReceiver(engine: runtime.engine)
let eventsListener = NSXPCListener(machServiceName: required("AMMEventsService"))
eventsListener.setConnectionCodeSigningRequirement(required("AMMExtensionRequirement"))
eventsListener.delegate = eventsReceiver
eventsListener.resume()
log("serving mail on \(machService) (server \(serverVersion))")
RunLoop.main.run()
