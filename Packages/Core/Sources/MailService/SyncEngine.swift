import Foundation
import MailIndex
import MailModel
import MailParsing

// The sync engine (decision 0005): keeps the project index current from Mail's Envelope Index and message
// files. Read-only toward Mail: the Envelope Index is opened read-only in short transactions and message
// files are only read. No read transaction is open while a file is read.

/// Tunables of the sync engine. The defaults suit a real mailbox; tests shrink them.
public struct SyncConfiguration: Sendable, Hashable {
    /// Source rows indexed per batch in the incremental pass.
    public var batchSize = 500
    /// Source rows whose flags are re-read per pass in the rolling scan.
    public var rollingBatchSize = 5_000
    /// The rolling scan runs on every Nth pass.
    public var rescanEveryPasses = 1
    /// Passes a new or just-changed row stays in the hot set that is re-read every pass.
    public var hotPasses = 3
    /// Quarantined messages retried per pass.
    public var quarantineRetryLimit = 100
    /// Incomplete messages re-checked for a complete file on every Nth pass.
    public var partialRetryEveryPasses = 6
    public var partialRetryLimit = 200
    /// Message files read at the same time.
    public var fileReadConcurrency = 8
    /// Messages embedded per pass while some lack a vector (newest first).
    public var embeddingBatchSize = 256
    /// Files larger than this are not read; the message is indexed from metadata only.
    public var maxFileBytes = 256 * 1_024 * 1_024

    public init() {}
}

/// What one pass did.
public struct SyncReport: Sendable, Hashable {
    /// Source rows read and indexed for the first time (or re-ingested) in the incremental step.
    public var indexed = 0
    /// Of those, rows held back in quarantine.
    public var quarantined = 0
    /// Quarantined or incomplete messages re-ingested from a retry.
    public var reindexed = 0
    /// Messages whose read, flagged, flag colour or junk value changed.
    public var flagUpdates = 0
    public var removedCopies = 0
    public var removedMessages = 0
    /// Messages given a vector by the backfill step (search results change, flag and content reads do not).
    public var embedded = 0
    /// True when this pass started from an empty index (a full build).
    public var fullBuild = false
    public var cursor: Int64 = 0

    /// Whether the pass changed what reads return (new, re-ingested, updated or removed messages).
    public var changedIndex: Bool {
        indexed > 0 || reindexed > 0 || flagUpdates > 0 || removedCopies > 0 || removedMessages > 0
    }
}

/// A point-in-time snapshot of the engine.
public struct SyncStatus: Sendable, Hashable {
    public enum Schema: Sendable, Hashable {
        /// No pass has read the source yet.
        case unknown
        case supported(fingerprint: String)
        case unsupported(fingerprint: String)
    }

    public var schema: Schema = .unknown
    /// When the last pass finished (successfully or not).
    public var lastPassAt: Date?
    /// When the last pass finished without error.
    public var lastSuccessfulPassAt: Date?
    /// Error of the last pass, nil when it succeeded.
    public var lastError: MailServiceError?
    public var passes = 0
    public var indexedMessages = 0
    public var quarantinedMessages = 0
    /// Messages indexed without a complete message file.
    public var partialMessages = 0
    /// True while the index may be behind or incomplete: no pass has completed, the last pass failed, or
    /// some messages are quarantined or incomplete.
    public var partial = true
    /// The `V<number>` directory the engine reads message files from.
    public var mailDataVersion: String?
    public var running = false

    /// `info` with the facts the engine knows filled in.
    public func apply(to info: ServerStatusInfo) -> ServerStatusInfo {
        var result = info
        result.mailDataVersion = mailDataVersion
        return result
    }
}

public actor SyncEngine {
    private let store: MailIndexStore
    private let adapter: EnvelopeIndexAdapter
    private let mailRoot: URL
    private let configuration: SyncConfiguration
    private let now: @Sendable () -> Date
    private let embedder: (any EmbeddingProvider)?

    private var snapshot = SyncStatus()
    private var locator: MessageFileLocator?
    private var changeObserver: (@Sendable (SyncReport) async -> Void)?
    private var versionDirectory: URL?
    private var rollingCursor: Int64 = 0
    private var partialCursor: Int64 = 0
    /// Source rows re-read every pass, with the passes left for each.
    private var hot: [Int64: Int] = [:]
    /// Rows already re-ingested from a complete file; not retried again in this process.
    private var rebuilt: Set<Int64> = []
    private var inFlight: Task<SyncReport, any Error>?
    private var loop: Task<Void, Never>?

    /// - Parameters:
    ///   - envelopeIndexPath: the Envelope Index file (`<root>/V10/MailData/Envelope Index`).
    ///   - mailRoot: the Mail data root (`~/Library/Mail`); the highest `V<number>` directory under it holds
    ///     the message files.
    ///   - additionalFingerprints: schema fingerprints the caller has verified, on top of
    ///     `EnvelopeIndexAdapter.verifiedFingerprints`.
    public init(
        store: MailIndexStore, envelopeIndexPath: String, mailRoot: URL,
        additionalFingerprints: Set<String> = [], retry: EnvelopeIndexAdapter.BusyRetry = .default,
        configuration: SyncConfiguration = SyncConfiguration(), embedder: (any EmbeddingProvider)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        adapter = EnvelopeIndexAdapter(
            path: envelopeIndexPath,
            supportedFingerprints: EnvelopeIndexAdapter.verifiedFingerprints.union(additionalFingerprints),
            retry: retry)
        self.mailRoot = mailRoot
        self.configuration = configuration
        self.now = now
        self.embedder = embedder
    }

    // MARK: Control

    /// Runs a pass now and every `interval` after it, until `stop()`. Errors are kept in `status()`; the
    /// loop does not end on one.
    public func start(interval: Duration = .seconds(10)) {
        guard loop == nil else { return }
        snapshot.running = true
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                _ = try? await self.syncNow()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    /// Stops the interval loop and cancels a pass in progress. Progress already committed is kept.
    public func stop() {
        loop?.cancel()
        loop = nil
        inFlight?.cancel()
        snapshot.running = false
    }

    public func status() -> SyncStatus { snapshot }

    /// Called after every successful pass that changed the index (E7: MCP resource notifications).
    public func setChangeObserver(_ observer: (@Sendable (SyncReport) async -> Void)?) {
        changeObserver = observer
    }

    /// Runs one pass, or waits for the pass already running. Cancelling the caller that started the pass
    /// cancels it; a caller that joined a running pass waits for it to finish.
    /// Puts every indexed copy of these messages in the hot set, so the next pass reads their state from the source
    /// instead of waiting for the rolling scan. Used after a write made through the server.
    public func markHot(messageIDs: [String]) async {
        guard !messageIDs.isEmpty, let rows = try? await store.sourceRowIDs(messageIDs: messageIDs) else { return }
        for row in rows { hot[row] = configuration.hotPasses }
    }

    public func syncNow() async throws(MailServiceError) -> SyncReport {
        if let running = inFlight { return try await Self.value(of: running) }
        let task = Task { try await self.runPass() }
        inFlight = task
        defer { inFlight = nil }
        let result: Result<SyncReport, MailServiceError> = await withTaskCancellationHandler {
            await Self.outcome(of: task)
        } onCancel: {
            task.cancel()
        }
        return try result.get()
    }

    private static func value(of task: Task<SyncReport, any Error>) async throws(MailServiceError) -> SyncReport {
        try await outcome(of: task).get()
    }

    private static func outcome(of task: Task<SyncReport, any Error>) async -> Result<SyncReport, MailServiceError> {
        do {
            return .success(try await task.value)
        } catch let error as MailServiceError {
            return .failure(error)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure(.internalError(reason: String(describing: type(of: error))))
        }
    }

    // MARK: Pass

    private func runPass() async throws(MailServiceError) -> SyncReport {
        do {
            let report = try await pass()
            let counts = try await store.indexCounts()
            record(counts: counts, error: nil)
            if report.changedIndex, let changeObserver { await changeObserver(report) }
            return report
        } catch {
            if let counts = try? await store.indexCounts() { snapshot.indexedMessages = counts.indexed }
            record(counts: nil, error: error)
            throw error
        }
    }

    private func record(counts: IndexCounts?, error: MailServiceError?) {
        let stamp = now()
        snapshot.passes += 1
        snapshot.lastPassAt = stamp
        snapshot.lastError = error
        if let counts {
            snapshot.indexedMessages = counts.indexed
            snapshot.quarantinedMessages = counts.quarantined
            snapshot.partialMessages = counts.partialContent
        }
        if error == nil {
            snapshot.lastSuccessfulPassAt = stamp
            snapshot.partial = snapshot.quarantinedMessages > 0 || snapshot.partialMessages > 0
        } else {
            snapshot.partial = true
        }
    }

    private func pass() async throws(MailServiceError) -> SyncReport {
        try checkCancelled()
        refreshVersionDirectory()

        let schema = try await adapter.schemaStatus()
        switch schema {
        case .unsupported(let fingerprint):
            snapshot.schema = .unsupported(fingerprint: fingerprint)
            try await store.recordSourceSchema(fingerprint: fingerprint, supported: false)
            throw .schemaUnsupported(fingerprint: fingerprint)
        case .supported(let fingerprint):
            snapshot.schema = .supported(fingerprint: fingerprint)
            try await store.recordSourceSchema(fingerprint: fingerprint, supported: true)
        }

        var report = SyncReport()
        var fresh: [Int64] = []
        try await store.upsertMailboxes(try await adapter.mailboxes())

        // Step 1: incremental ingest from the stored high-water ROWID.
        var cursor = try await store.syncCursor() ?? 0
        let sourceMax = try await adapter.maxRowID()
        if sourceMax < cursor {
            // The top rows were removed from the source; new rows can reuse those ROWIDs.
            cursor = sourceMax
            try await store.setSyncCursor(cursor)
        }
        report.fullBuild = try await store.indexCounts().indexed == 0 && cursor == 0
        while true {
            try checkCancelled()
            let batch = try await adapter.messages(afterRowID: cursor, limit: configuration.batchSize)
            guard let last = batch.last else { break }
            let items = await payloads(for: batch)
            try checkCancelled()
            let ingested = try await store.ingest(items)
            report.indexed += ingested.indexed
            report.quarantined += ingested.quarantined
            fresh += batch.map(\.rowID)
            cursor = last.rowID
            try await store.setSyncCursor(cursor)
        }
        report.cursor = cursor

        // Step 2: quarantined messages whose retry time has come.
        report.reindexed += try await retryQuarantined()

        // Step 3: incomplete messages whose file may have arrived.
        if snapshot.passes % max(1, configuration.partialRetryEveryPasses) == 0 {
            report.reindexed += try await retryPartial()
        }

        // Step 4: flag changes and deletions for rows already indexed.
        let updates = try await rescanFlags(fresh: fresh)
        report.flagUpdates = updates.updated
        report.removedCopies = updates.removedCopies
        report.removedMessages = updates.removedMessages

        // Step 5: a bounded batch of messages that lack a current vector.
        report.embedded = try await embedPending()
        try await store.pruneRemovals()
        return report
    }

    private func embedPending() async throws(MailServiceError) -> Int {
        guard let embedder, configuration.embeddingBatchSize > 0 else { return 0 }
        let models = await embedder.currentModelIDs()
        guard !models.isEmpty else { return 0 }
        let pending = try await store.pendingEmbeddings(
            currentModels: models, limit: configuration.embeddingBatchSize)
        var results: [EmbeddingResult] = []
        results.reserveCapacity(pending.count)
        for item in pending {
            // Stop early on cancel; what is embedded so far is still stored.
            if Task.isCancelled { break }
            results.append(EmbeddingResult(rid: item.rid, embedding: await embedder.embed(item.text)))
        }
        try await store.storeEmbeddings(results)
        return results.count
    }

    private func checkCancelled() throws(MailServiceError) {
        if Task.isCancelled { throw .cancelled }
    }

    // MARK: Flags and deletions

    /// The Envelope Index has no modified timestamp, so changes are found by re-reading flags: every pass for
    /// the hot set (rows indexed or changed in the last few passes), and in a rolling window over all rows,
    /// `rollingBatchSize` rows per pass, wrapping at the end.
    private func rescanFlags(fresh: [Int64]) async throws(MailServiceError) -> SyncUpdateReport {
        var total = SyncUpdateReport()
        func add(_ report: SyncUpdateReport) {
            total.updated += report.updated
            total.removedCopies += report.removedCopies
            total.removedMessages += report.removedMessages
        }

        let hotIDs = hot.keys.sorted()
        if !hotIDs.isEmpty {
            try checkCancelled()
            let states = try await adapter.flagStates(rowIDs: hotIDs)
            let report = try await store.applySourceStates(states, scope: .rowIDs(hotIDs))
            add(report)
            for id in report.updatedRowIDs { hot[id] = configuration.hotPasses }
            for id in hotIDs where !report.updatedRowIDs.contains(id) {
                let left = (hot[id] ?? 1) - 1
                hot[id] = left > 0 ? left : nil
            }
        }

        // Rows ingested this pass carry the source's current state; they are re-read from the next pass on.
        for id in fresh { hot[id] = configuration.hotPasses }

        if snapshot.passes % max(1, configuration.rescanEveryPasses) == 0 {
            try checkCancelled()
            let states = try await adapter.flagStates(afterRowID: rollingCursor, limit: configuration.rollingBatchSize)
            let exhausted = states.count < configuration.rollingBatchSize
            let upper = exhausted ? Int64.max : (states.last?.rowID ?? Int64.max)
            add(try await store.applySourceStates(states, scope: .range(after: rollingCursor, through: upper)))
            rollingCursor = exhausted ? 0 : upper
        }
        return total
    }

    // MARK: Retries

    private func retryQuarantined() async throws(MailServiceError) -> Int {
        let due = Array(try await store.quarantineEntries(dueAt: now()).prefix(configuration.quarantineRetryLimit))
        var reingested = 0
        for entry in due {
            try checkCancelled()
            guard let source = try await sourceMessage(rowID: entry.sourceRowID) else {
                try await store.clearQuarantine(sourceKeys: [entry.sourceKey])
                continue
            }
            if source.mailboxURL != entry.mailboxURL { try await store.clearQuarantine(sourceKeys: [entry.sourceKey]) }
            let items = await payloads(for: [source])
            let report = try await store.ingest(items)
            reingested += report.indexed
        }
        return reingested
    }

    private func retryPartial() async throws(MailServiceError) -> Int {
        var copies = try await store.partialCopies(afterRowID: partialCursor, limit: configuration.partialRetryLimit)
        partialCursor = copies.count < configuration.partialRetryLimit ? 0 : (copies.last?.sourceRowID ?? 0)
        copies.removeAll { rebuilt.contains($0.sourceRowID) }
        var reingested = 0
        for copy in copies {
            try checkCancelled()
            guard let file = await locate(copy.sourceRowID), !file.partial else { continue }
            guard let source = try await sourceMessage(rowID: copy.sourceRowID) else { continue }
            rebuilt.insert(copy.sourceRowID)
            let items = await payloads(for: [source])
            reingested += try await store.ingest(items).indexed
        }
        return reingested
    }

    /// The live source row with this `ROWID`, or nil when it is gone or deleted.
    private func sourceMessage(rowID: Int64) async throws(MailServiceError) -> SourceMessage? {
        try await adapter.messages(afterRowID: rowID - 1, limit: 1).first { $0.rowID == rowID }
    }

    // MARK: Message files

    private func refreshVersionDirectory() {
        let detected = MessageFileLocator.highestVersionDirectory(in: mailRoot)
        if detected != versionDirectory {
            versionDirectory = detected
            locator = detected.map { MessageFileLocator(versionDirectory: $0) }
        }
        snapshot.mailDataVersion = detected?.lastPathComponent
    }

    /// The file for `rowID`. A miss rescans the Mail directory, at most once per pass.
    private func locate(_ rowID: Int64) async -> MessageFile? {
        guard let locator else { return nil }
        let pass = snapshot.passes
        if let file = await locator.file(for: rowID, pass: pass) { return file }
        await locator.rescan(pass: pass)
        return await locator.file(for: rowID, pass: pass)
    }

    /// Bytes of Mail's message file for a source row, for `MailIndexService` (raw source, attachments). Envelope
    /// Index ROWIDs are unique across mailboxes, so the mailbox URL is not needed to find the file.
    public func messageFileBytes(sourceRowID: Int64) async -> [UInt8]? {
        if locator == nil { refreshVersionDirectory() }
        guard let file = await locate(sourceRowID) else { return nil }
        guard case .emlx(let bytes) = Self.read(file, limit: configuration.maxFileBytes) else { return nil }
        return bytes
    }

    /// `messageFileBytes` as the reader `MailIndexService` takes.
    public nonisolated var messageFileReader: MessageFileReader {
        { [self] _, rowID in await self.messageFileBytes(sourceRowID: rowID) }
    }

    /// One part from Mail's Attachments folder for a source row (decision 0025): the single regular file in
    /// `Attachments/<rowid>/<section>/` beside the row's `Messages` folder, within the save limit.
    public func attachmentPartBytes(sourceRowID: Int64, section: String) async -> [UInt8]? {
        if locator == nil { refreshVersionDirectory() }
        guard Self.isSection(section), let file = await locate(sourceRowID) else { return nil }
        let folder = Self.attachmentsFolder(for: file, rowID: sourceRowID).appendingPathComponent(section)
        let files = Self.regularFiles(in: folder)
        guard files.count == 1 else { return nil }
        return Self.contents(files[0], limit: MessageContentLimits.maxSavedAttachmentBytes)
    }

    /// `attachmentPartBytes` as the reader `MailIndexService` takes.
    public nonisolated var attachmentPartReader: AttachmentPartReader {
        { [self] rowID, section in await self.attachmentPartBytes(sourceRowID: rowID, section: section) }
    }

    /// `2`, `1.3`: dot-separated positive numbers, so a section can never leave its folder.
    static func isSection(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.count <= 16
            && parts.allSatisfy {
                !$0.isEmpty && $0.count <= 4 && $0.allSatisfy(\.isASCII) && Int($0).map { $0 > 0 } == true
            }
    }

    /// `…/Data/<n>/Attachments/<rowid>` for a file at `…/Data/<n>/Messages/<rowid>[.partial].emlx`.
    static func attachmentsFolder(for file: MessageFile, rowID: Int64) -> URL {
        URL(fileURLWithPath: file.path).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Attachments").appendingPathComponent(String(rowID))
    }

    /// Regular files directly in `folder`, symbolic links left out, sorted by name.
    static func regularFiles(in folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        return entries.filter { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return values?.isRegularFile == true && values?.isSymbolicLink != true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func contents(_ url: URL, limit: Int) -> [UInt8]? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size <= limit,
            let data = FileManager.default.contents(atPath: url.path)
        else { return nil }
        return Array(data)
    }

    /// Calendar files (`*.ics`) in the row's Attachments folder, at most 8 of up to 1 MiB each.
    static func calendarParts(for file: MessageFile, rowID: Int64) -> [[UInt8]] {
        let root = attachmentsFolder(for: file, rowID: rowID)
        guard let sections = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var parts: [[UInt8]] = []
        for section in sections.sorted() where isSection(section) {
            for url in regularFiles(in: root.appendingPathComponent(section))
            where url.pathExtension.lowercased() == "ics" {
                if let bytes = contents(url, limit: ICalendarLimits.maxBytes) { parts.append(bytes) }
                if parts.count == 8 { return parts }
            }
        }
        return parts
    }

    /// Reads the message file of every source row (a few at a time) and pairs it with the row. A missing,
    /// unreadable or oversized file gives `.none`: the message is indexed from metadata alone and counted
    /// as incomplete.
    private func payloads(for batch: [SourceMessage]) async -> [IngestItem] {
        var located: [(message: SourceMessage, file: MessageFile?)] = []
        located.reserveCapacity(batch.count)
        for message in batch {
            located.append((message, await locate(message.rowID)))
        }
        let limit = configuration.maxFileBytes
        let width = max(1, configuration.fileReadConcurrency)
        var payloads = [(MessagePayload, [[UInt8]])](repeating: (.none, []), count: located.count)
        await withTaskGroup(of: (Int, MessagePayload, [[UInt8]]).self) { group in
            var next = 0
            func launch() {
                guard next < located.count else { return }
                let index = next
                let file = located[index].file
                let rowID = located[index].message.rowID
                next += 1
                group.addTask {
                    (
                        index, file.map { Self.read($0, limit: limit) } ?? .none,
                        file.map { Self.calendarParts(for: $0, rowID: rowID) } ?? []
                    )
                }
            }
            for _ in 0..<width { launch() }
            for await (index, payload, calendar) in group {
                payloads[index] = (payload, calendar)
                launch()
            }
        }
        return zip(located, payloads).map {
            IngestItem(source: $0.message, payload: $1.0, calendarParts: $1.1)
        }
    }

    private static func read(_ file: MessageFile, limit: Int) -> MessagePayload {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int,
            size <= limit, let data = FileManager.default.contents(atPath: file.path)
        else { return .none }
        return .emlx(Array(data))
    }
}

// MARK: Message file locator

/// A message file in Mail's data directory.
struct MessageFile: Sendable, Hashable {
    var path: String
    /// True for `<ROWID>.partial.emlx` (Mail has not downloaded the whole message).
    var partial: Bool
}

/// Maps `messages.ROWID` to its `.emlx` or `.partial.emlx` file under the `V<number>` directory.
///
/// Mail names a message file by the ROWID: `<ROWID>.emlx` or `<ROWID>.partial.emlx`, in a `Messages`
/// directory somewhere under `<account-uuid>/`. The map is built by one walk of the directory, kept, and
/// rebuilt only on request, so a lookup costs a dictionary read. A complete file wins over a partial one.
actor MessageFileLocator {
    private let versionDirectory: URL
    private var files: [Int64: MessageFile] = [:]
    private var scanned = false
    private var lastScanPass = -1

    init(versionDirectory: URL) { self.versionDirectory = versionDirectory }

    /// The file for `rowID`, walking the directory first if it has never been walked.
    func file(for rowID: Int64, pass: Int) async -> MessageFile? {
        if !scanned { await scan(pass: pass) }
        return files[rowID]
    }

    /// Walks the directory again unless it was already walked during `pass`.
    func rescan(pass: Int) async {
        guard lastScanPass != pass else { return }
        await scan(pass: pass)
    }

    private func scan(pass: Int) async {
        let directory = versionDirectory
        files = await Task.detached(priority: .utility) { Self.walk(directory) }.value
        scanned = true
        lastScanPass = pass
    }

    private static func walk(_ directory: URL) -> [Int64: MessageFile] {
        var found: [Int64: MessageFile] = [:]
        guard
            let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return found }
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            let partial = name.hasSuffix(".partial.emlx")
            guard partial || name.hasSuffix(".emlx") else { continue }
            let stem = name.dropLast(partial ? ".partial.emlx".count : ".emlx".count)
            guard let rowID = Int64(stem), url.deletingLastPathComponent().lastPathComponent == "Messages" else {
                continue
            }
            if found[rowID]?.partial == false { continue }
            found[rowID] = MessageFile(path: url.path, partial: partial)
        }
        return found
    }

    /// The highest `V<number>` directory under `root`, or nil when there is none.
    static func highestVersionDirectory(in root: URL) -> URL? {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey])
        else { return nil }
        return entries.compactMap { url -> (Int, URL)? in
            let name = url.lastPathComponent
            guard name.count > 1, name.hasPrefix("V"), let number = Int(name.dropFirst()),
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { return nil }
            return (number, url)
        }.max { $0.0 < $1.0 }?.1
    }
}
