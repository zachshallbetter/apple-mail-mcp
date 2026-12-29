import Foundation
import MailIndex
import MailModel
import MailPolicy
import MailScripting
import MailService

/// A startup failure, described for the log. The process cannot serve mail without what failed.
public struct MailRuntimeError: Error, CustomStringConvertible, Sendable {
    public let description: String
}

/// The mail services one process serves: the index kept current from Mail's data, reads from it, and writes through
/// Mail under policy. Direct mode serves them over stdio; the launch agent serves them over XPC (decision 0006).
///
/// The main thread must stay free: AppleScriptExecutor runs NSAppleScript there (docs/spikes/s5-live-mail-writes.md).
public final class MailRuntime: Sendable {
    public let engine: SyncEngine
    public let readService: MailIndexService
    public let writeService: any MailWriteService
    /// The concrete writer, for the snooze timer.
    private let writer: AppleMailWriteService
    private let log: @Sendable (String) -> Void

    /// Opens or creates the index and audit log in `supportDirectory` (owner-only) and reads `settings.json` from it.
    /// `prompter` shows sends for confirmation: the agent passes the host app's (0017); direct mode keeps the dialog.
    public init(
        supportDirectory: URL, serverVersion: String, prompter: any ConfirmationPrompter = DialogPrompter(),
        log: @escaping @Sendable (String) -> Void
    ) throws(MailRuntimeError) {
        self.log = log
        // Everything this process creates (index, audit log, saved attachments) holds the user's mail: owner-only.
        umask(0o077)
        let mailRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Mail")
        do {
            try FileManager.default.createDirectory(
                at: supportDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw MailRuntimeError(description: "cannot create \(supportDirectory.path): \(error)")
        }
        // createDirectory applies its mode only to a directory it creates; an older one may be looser.
        do { try SupportFiles.restrictDirectory(supportDirectory.path) } catch {
            throw MailRuntimeError(description: "cannot secure \(supportDirectory.path): \(error)")
        }
        let settings = try Self.loadSettings(in: supportDirectory)
        guard let envelopePath = Self.envelopeIndexPath(in: mailRoot) else {
            throw MailRuntimeError(
                description:
                    "no Mail data found under \(mailRoot.path); is Mail set up, and does this process have Full Disk Access?"
            )
        }
        let store: MailIndexStore
        do {
            store = try MailIndexStore(path: supportDirectory.appendingPathComponent("index.sqlite").path)
        } catch {
            throw MailRuntimeError(description: "cannot open the index: \(error)")
        }
        // The index and its SQLite side files hold message text: owner-only.
        for suffix in ["", "-wal", "-shm"] {
            do {
                try SupportFiles.restrictFile(supportDirectory.appendingPathComponent("index.sqlite" + suffix).path)
            } catch {
                throw MailRuntimeError(description: "cannot secure the index: \(error)")
            }
        }

        let auditPath = supportDirectory.appendingPathComponent("audit.log").path
        let audit: AuditLog
        do {
            audit = try AuditLog(configuration: AuditLogConfiguration(path: auditPath))
        } catch {
            throw MailRuntimeError(description: "cannot open the audit log: \(error)")
        }
        do { try SupportFiles.restrictFile(auditPath) } catch {
            throw MailRuntimeError(description: "cannot secure the audit log: \(error)")
        }
        // Follow-ups and snoozes live beside the index, not in it, so a rebuilt index keeps them (decision 0022).
        let actionsPath = supportDirectory.appendingPathComponent("actions.sqlite").path
        // Fail closed if an existing installation lost its durable state; do not silently create a fresh journal.
        if !FileManager.default.fileExists(atPath: actionsPath),
            FileManager.default.fileExists(atPath: supportDirectory.appendingPathComponent("audit.log").path)
        {
            throw MailRuntimeError(
                description: "actions.sqlite is missing from an existing installation; recovery required")
        }
        let writerLease: JournalWriterLease
        do {
            writerLease = try JournalWriterLease(path: actionsPath + ".writer-lock")
        } catch { throw MailRuntimeError(description: "journal writer ownership unavailable: \(error)") }
        let timedActions: TimedActionStore
        do {
            timedActions = try TimedActionStore(
                path: actionsPath,
                organizeCheckpointObserver: { (before, after) async throws(MailServiceError) in
                    do throws(PolicyError) { try await audit.advanceOrganizeCheckpoint(from: before, to: after) } catch
                    { throw error.serviceError }
                })
        } catch {
            throw MailRuntimeError(description: "cannot open the follow-up store: \(error)")
        }
        for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: actionsPath + suffix) {
            do { try SupportFiles.restrictFile(actionsPath + suffix) } catch {
                throw MailRuntimeError(description: "cannot secure the follow-up store: \(error)")
            }
        }

        let bridge = MailScriptBridge(
            runner: MailScriptRunner(
                executor: AppleScriptExecutor(),
                beforeDispatch: { (handler) async throws(MailServiceError) in
                    try writerLease.validate()
                    if !handler.isReadOnly {
                        let checkpoint = try await timedActions.organizeCheckpoint()
                        do throws(PolicyError) {
                            try await audit.advanceOrganizeCheckpoint(from: checkpoint, to: checkpoint)
                        } catch { throw error.serviceError }
                    }
                    if !handler.isReadOnly,
                        try await timedActions.organizeHasHolds(excluding: MailMutationContext.operationID)
                    {
                        throw .sourceBusy
                    }
                }))
        let embedder = NLSentenceEmbedder()
        let contacts = SystemContactsDirectory()
        let calendar = SystemCalendarDirectory()
        let engine = SyncEngine(store: store, envelopeIndexPath: envelopePath, mailRoot: mailRoot, embedder: embedder)
        let readService = MailIndexService(
            store: store,
            info: ServerStatusInfo(serverVersion: serverVersion, sendPolicyEnabled: settings.sendEnabled),
            messageFile: engine.messageFileReader, attachmentPart: engine.attachmentPartReader,
            attachmentFolder: AttachmentSaveFolder(path: settings.attachmentFolder),
            infoProvider: { [settings, envelopePath] in
                ServerStatusInfo(
                    serverVersion: serverVersion,
                    permissions: [
                        .fullDiskAccess: Permissions.fullDiskAccess(envelopeIndexPath: envelopePath),
                        .automationMail: Permissions.automationMail(),
                        .contacts: Permissions.contacts(contacts.access()),
                        .reminders: Permissions.reminders(),
                        .calendar: Permissions.calendar(calendar.access()),
                    ],
                    mailDataVersion: await engine.status().mailDataVersion, sendPolicyEnabled: settings.sendEnabled,
                    readOnly: settings.readOnly)
            }, embedder: embedder, summarizer: FoundationModelsThreadSummarizer(),
            accountAllowlist: settings.accountAllowlist, savesAllowed: !settings.readOnly,
            // Addresses come from Mail when asked (decision 0016); if Mail cannot be scripted they stay empty and
            // server_status reports the Automation permission.
            accountAddresses: { (try? await bridge.accountAddresses()) ?? [:] },
            // Asked for on the first people call (decisions 0018, 0021); refused, the people tools answer from mail.
            contacts: contacts,
            // Asked for on the first check_invite (decisions 0018, 0025); refused, it answers from mail alone.
            calendar: calendar)

        let registry = SendConfirmationRegistry(settings: settings, audit: audit)
        let writer = AppleMailWriteService(
            resolver: MailResolver(store: store), reader: readService, bridge: bridge, settings: settings, audit: audit,
            registry: registry,
            refresh: { touched in
                await engine.markHot(messageIDs: touched)
                do { _ = try await engine.syncNow() } catch { log("refresh after write failed: \(error)") }
            }, timedActions: timedActions,
            journalScope: "uid:\(getuid());service:\(Bundle.main.bundleIdentifier ?? "direct-mail-service")",
            validateJournalOwnership: { () throws(MailServiceError) in try writerLease.validate() })
        self.engine = engine
        self.readService = readService
        self.writer = writer
        self.writeService = ConfirmingWriteService(
            inner: writer, registry: registry, timeoutSeconds: Int(settings.confirmationTimeout), prompter: prompter,
            log: log)
    }

    /// First sync pass in the background, so serving is not held up; later passes every 10 seconds.
    public func startSync() {
        let engine = engine
        let log = log
        Task.detached {
            do {
                let report = try await engine.syncNow()
                log("initial sync: \(report.indexed) indexed, \(report.quarantined) quarantined")
            } catch {
                log("initial sync failed: \(error)")
            }
            await engine.start(interval: .seconds(10))
        }
    }

    /// Runs timed actions when their time comes: once now, to catch up after sleep or a restart, then every minute.
    /// Snoozed messages move back (decision 0022); scheduled sends go out if unchanged and on time (decision 0023);
    /// cleanups run once an hour (decision 0027).
    public func startTimedActions() {
        let writer = writer
        let log = log
        Task.detached {
            while !Task.isCancelled {
                let returned = await writer.returnDueSnoozes()
                if !returned.isEmpty { log("snoozes: \(returned.count) returned or settled") }
                for send in await writer.sendDueScheduled() {
                    log("scheduled send \(send.id): \(send.state.rawValue)")
                }
                for run in await writer.runDueCleanups() where run.moved > 0 || !run.skipped.isEmpty {
                    log(
                        "cleanup \(run.cleanupID): moved \(run.moved)\(run.skipped.isEmpty ? "" : ", skipped: \(run.skipped)")"
                    )
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Policy settings from `settings.json` in the support directory; defaults (send off) when the file is absent.
    static func loadSettings(in supportDirectory: URL) throws(MailRuntimeError) -> PolicySettings {
        let url = supportDirectory.appendingPathComponent("settings.json")
        do { try SupportFiles.checkSettingsFile(url.path) } catch {
            throw MailRuntimeError(description: "settings.json is not trustworthy, refusing to start: \(error)")
        }
        guard let data = FileManager.default.contents(atPath: url.path) else {
            do { return try PolicySettings() } catch {
                throw MailRuntimeError(description: "default settings are invalid: \(error)")
            }
        }
        do {
            return try JSONDecoder().decode(PolicySettings.self, from: data)
        } catch {
            throw MailRuntimeError(description: "settings.json is invalid, refusing to start: \(error)")
        }
    }

    /// `Envelope Index` inside the highest `V<number>` directory of Mail's data, if any.
    static func envelopeIndexPath(in mailRoot: URL) -> String? {
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: mailRoot.path)) ?? []
        let highest = versions.compactMap { name -> (Int, String)? in
            guard name.first == "V", let number = Int(name.dropFirst()) else { return nil }
            return (number, name)
        }.max { $0.0 < $1.0 }
        return highest.map { mailRoot.appendingPathComponent("\($0.1)/MailData/Envelope Index").path }
    }
}
