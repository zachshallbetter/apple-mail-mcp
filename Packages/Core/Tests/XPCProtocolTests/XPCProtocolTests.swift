import Foundation
import MailModel
import Synchronization
import Testing

@testable import XPCProtocol

// MARK: Fixtures

let fixtureDate = Date(timeIntervalSince1970: 1_700_000_000)

func summary(_ id: String) -> MessageSummary {
    MessageSummary(
        id: id, threadID: "thr_\(id)", accountID: "acc_1", mailboxIDs: ["mbx_1"],
        from: Address(name: "Ann", email: "ann@example.com"), to: [Address(name: nil, email: "me@example.com")],
        subject: UntrustedText("Subject \(id)"), snippet: UntrustedText("snippet"), dateReceived: fixtureDate,
        flags: MessageFlags(read: true, flagged: true, flagColor: 2, junk: false), hasAttachments: true)
}

func detail(_ id: String, rawBytes: Int = 0) -> MessageDetail {
    MessageDetail(
        summary: summary(id), cc: [], replyTo: [], messageIDHeader: "<\(id)@example.com>",
        body: UntrustedText("body \(id)"),
        raw: rawBytes > 0 ? UntrustedText(String(repeating: "x", count: rawBytes)) : nil,
        rawTruncated: false, attachments: [AttachmentSummary(index: 0, filename: nil, mimeType: "text/plain", size: 3)])
}

let fixtureStatus = ServerStatus(
    serverVersion: "0.1.0", protocolVersion: "2025-11-25",
    permissions: [.fullDiskAccess: .granted, .contacts: .denied],
    mailDataVersion: "V10", schemaFingerprint: "fp", schemaSupported: true, indexedMessages: 7, quarantinedMessages: 1,
    indexAsOf: fixtureDate, readOnly: true, sendPolicyEnabled: false)

struct Recorded: Sendable, Equatable {
    var listMailboxes: [String?] = []
    var search: [SearchRequest] = []
    var getMessage: [String] = []
    var getMessages: [[String]] = []
    var getAttachment: [String] = []
    var listDrafts: [String?] = []
    var calls = 0
}

/// Deterministic fake. Ids with the prefix "hang" block until cancelled; "huge" ids return 1 MiB bodies.
final class FakeService: MailReadService, Sendable {
    let recorded = Mutex(Recorded())
    private let hangStarted = Mutex(0)
    private let hangCancelled = Mutex(0)
    var started: Int { hangStarted.withLock { $0 } }
    var cancelled: Int { hangCancelled.withLock { $0 } }

    private func note(_ update: (inout Recorded) -> Void) {
        recorded.withLock {
            update(&$0)
            $0.calls += 1
        }
    }

    private func hang() async throws(MailServiceError) {
        hangStarted.withLock { $0 += 1 }
        do { try await Task.sleep(for: .seconds(120)) } catch {
            hangCancelled.withLock { $0 += 1 }
            throw .cancelled
        }
        throw .internalError(reason: "hang was not cancelled")
    }

    func listAccounts() async throws(MailServiceError) -> [Account] {
        note { _ in }
        return [Account(id: "acc_1", name: "iCloud", kind: "imap", emailAddresses: ["me@example.com"])]
    }

    func listMailboxes(accountID: String?) async throws(MailServiceError) -> [Mailbox] {
        note { $0.listMailboxes.append(accountID) }
        return [Mailbox(id: "mbx_1", accountID: "acc_1", path: "INBOX", role: .inbox, totalCount: 3, unreadCount: 1)]
    }

    func search(_ request: SearchRequest) async throws(MailServiceError) -> SearchPage {
        note { $0.search.append(request) }
        if request.query == "hang" { try await hang() }
        if request.query == "boom" { throw .invalidQuery(message: "bad", position: 2) }
        return SearchPage(items: [summary("a"), summary("b")], nextCursor: "c2", indexAsOf: fixtureDate, partial: true)
    }

    func getMessage(id: String, mailboxID: String?, format: MessageFormat) async throws(MailServiceError)
        -> MessageDetail
    {
        note { $0.getMessage.append("\(id)|\(mailboxID ?? "-")|\(format.rawValue)") }
        if id == "missing" { throw .notFound(id: id) }
        if id == "ambiguous" { throw .ambiguous(id: id, candidateMailboxIDs: ["m1", "m2"]) }
        return detail(id)
    }

    func getMessages(ids: [String]) async throws(MailServiceError) -> [MessageDetail] {
        note { $0.getMessages.append(ids) }
        return ids.map { detail($0, rawBytes: $0.hasPrefix("huge") ? 1_048_576 : 0) }
    }

    func getThread(id: String) async throws(MailServiceError) -> ThreadDetail {
        note { _ in }
        if id.hasPrefix("hang") { try await hang() }
        return ThreadDetail(id: id, messages: [summary("a")])
    }

    func getAttachment(messageID: String, index: Int, mode: AttachmentMode) async throws(MailServiceError)
        -> AttachmentContent
    {
        note { $0.getAttachment.append("\(messageID)|\(index)|\(mode.rawValue)") }
        return AttachmentContent(
            attachment: AttachmentSummary(
                index: index, filename: UntrustedText("f.txt"), mimeType: "text/plain", size: 3),
            text: UntrustedText("abc"), savedPath: mode == .save ? "/tmp/f.txt" : nil)
    }

    func listDrafts(accountID: String?) async throws(MailServiceError) -> [MessageSummary] {
        note { $0.listDrafts.append(accountID) }
        return [summary("d")]
    }

    func findAwaitingReply(_ request: AwaitingReplyRequest) async throws(MailServiceError) -> [MessageSummary] {
        [summary("awaiting-\(request.days)")]
    }

    func listChanges(_ request: ChangesRequest) async throws(MailServiceError) -> ChangePage {
        ChangePage(
            cursor: request.cursor ?? "c1.ab.0", changed: [summary("changed")], removed: ["gone"], hasMore: false)
    }

    func semanticSearch(_ request: SemanticSearchRequest) async throws(MailServiceError) -> [ScoredMessage] {
        [
            ScoredMessage(
                summary: summary("sem-\(request.query)-\(request.limit)-\(request.accountID ?? "-")"), score: 0.5)
        ]
    }

    func getThreadSummary(id: String) async throws(MailServiceError) -> ThreadSummary {
        ThreadSummary(
            threadID: id, summary: UntrustedText("summary-\(id)"), messageCount: 4, includedMessages: 3,
            truncated: true, model: "fake")
    }

    func searchPeople(_ request: PeopleRequest) async throws(MailServiceError) -> PeoplePage {
        PeoplePage(people: [person("\(request.query)-\(request.limit)")], contacts: .denied)
    }

    func getPerson(email: String) async throws(MailServiceError) -> PersonDetail {
        PersonDetail(
            person: person(email), otherNames: [UntrustedText("A.")], organization: "Acme", jobTitle: "CFO",
            recentThreads: ["thr_1"], awaitingYourReply: true, contacts: .granted)
    }

    func listSubscriptions(_ request: SubscriptionsRequest) async throws(MailServiceError) -> [Subscription] {
        [
            Subscription(
                listID: "news.example.com", sender: "news@example.com", senderName: nil, messages: request.days,
                unread: 1, lastReceived: Date(timeIntervalSince1970: 1_700_000_000), everReplied: false,
                unsubscribe: .oneClick, category: .updates)
        ]
    }

    func listInvites(_ request: InvitesRequest) async throws(MailServiceError) -> [InviteSummary] {
        [inviteFixture("inv-\(request.limit)")]
    }

    func getInvite(messageID: String) async throws(MailServiceError) -> InviteDetail {
        InviteDetail(invite: inviteFixture(messageID), attendees: [], attendeeCount: 0, raw: UntrustedText("BEGIN"))
    }

    func checkInvite(messageID: String) async throws(MailServiceError) -> InviteCheck {
        InviteCheck(invite: inviteFixture(messageID), calendar: .denied, onCalendar: nil, conflicts: [])
    }

    func resolveRecipients(names: [String]) async throws(MailServiceError) -> RecipientResolutionPage {
        RecipientResolutionPage(
            resolutions: names.map { RecipientResolution(name: $0, match: .ambiguous, candidates: [person($0)]) },
            contacts: .notDetermined)
    }

    private func person(_ email: String) -> PersonSummary {
        PersonSummary(
            email: email, name: UntrustedText("Ann"), sources: [.mail, .contacts], messagesFrom: 3, messagesTo: 1,
            lastReceived: Date(timeIntervalSince1970: 1_700_000_000), lastSent: nil)
    }

    func status() async throws(MailServiceError) -> ServerStatus {
        note { _ in }
        return fixtureStatus
    }
}

// MARK: Harness

/// In-process anonymous listener, one typed client and one raw connection.
///
/// `@unchecked Sendable` (test only): all properties are immutable lets, and NSXPC objects are used only through
/// their thread-safe entry points (proxy, invalidate).
final class Harness: @unchecked Sendable {
    let listener = NSXPCListener.anonymous()
    let delegate: XPCMailListenerDelegate
    let client: XPCMailClient
    let rawConnection: NSXPCConnection

    init(service: FakeService, writeService: FakeWriteService? = nil, configuration: XPCConfiguration) {
        delegate = XPCMailListenerDelegate(service: service, writeService: writeService, configuration: configuration)
        listener.delegate = delegate
        listener.resume()
        client = XPCMailClient(endpoint: listener.endpoint, configuration: configuration)
        rawConnection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        rawConnection.remoteObjectInterface = MailXPCInterface.make()
        rawConnection.resume()
    }

    func tearDown() {
        client.invalidate()
        rawConnection.invalidate()
        listener.invalidate()
    }

    /// Sends bytes straight to the server, bypassing the client's checks.
    func sendRaw(_ data: Data) async -> Data {
        let shot = OneShot<Data>()
        let proxy = rawConnection.remoteObjectProxyWithErrorHandler { _ in shot.complete(Data()) }
        (proxy as! any MailXPCProtocol).call(data) { shot.complete($0) }
        return await shot.wait()
    }

    func sendRaw(_ envelope: XPCRequestEnvelope) async -> XPCResponseEnvelope? {
        let data = try! XPCCodec.encodeRequest(envelope)
        return try? XPCCodec.decodeResponse(await sendRaw(data))
    }
}

func withHarness(
    service: FakeService = FakeService(), writeService: FakeWriteService? = nil, configuration: XPCConfiguration? = nil,
    _ body: (Harness, FakeService) async throws -> Void
) async throws {
    let configuration = try configuration ?? XPCConfiguration()
    let harness = Harness(service: service, writeService: writeService, configuration: configuration)
    defer { harness.tearDown() }
    try await body(harness, service)
}

/// Opens the harness client's connection before a timed call. Setting up a new in-process XPC connection can take
/// longer than a short deadline under CPU load (several seconds on a 3-core CI runner), so calls are retried until
/// one is answered.
func openConnection(_ harness: Harness, attempts: Int = 12) async {
    for _ in 0..<attempts {
        if (try? await harness.client.status()) != nil { return }
    }
}

func waitUntil(timeout: Duration = .seconds(30), _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now + timeout
    while clock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

func request(
    method: String = "status", id: String = "r1", version: Int = XPCEnvelopeVersion.current, deadlineIn: Int64 = 30_000,
    payload: Data = Data("{}".utf8)
) -> XPCRequestEnvelope {
    XPCRequestEnvelope(
        version: version, requestID: id, method: method,
        deadlineUnixMillis: XPCMailServer.nowMillis() + deadlineIn, payload: payload)
}

// MARK: Round trips

@Test func everyMethodRoundTrips() async throws {
    try await withHarness { harness, service in
        let c = harness.client
        #expect(
            try await c.listAccounts() == [
                Account(id: "acc_1", name: "iCloud", kind: "imap", emailAddresses: ["me@example.com"])
            ])
        #expect(try await c.listMailboxes(accountID: "acc_1").first?.role == .inbox)
        _ = try await c.listMailboxes(accountID: nil)
        let search = SearchRequest(query: "from:ann", limit: 10, cursor: "c1", sort: .relevance)
        let page = try await c.search(search)
        #expect(
            page
                == SearchPage(
                    items: [summary("a"), summary("b")], nextCursor: "c2", indexAsOf: fixtureDate, partial: true))
        #expect(try await c.getMessage(id: "m1", mailboxID: "mbx_9", format: .rawHeaders) == detail("m1"))
        #expect(try await c.getMessage(id: "m2", mailboxID: nil, format: .text) == detail("m2"))
        #expect(try await c.getMessages(ids: ["x", "y"]) == [detail("x"), detail("y")])
        #expect(try await c.getThread(id: "thr_1") == ThreadDetail(id: "thr_1", messages: [summary("a")]))
        let attachment = try await c.getAttachment(messageID: "m1", index: 2, mode: .save)
        #expect(attachment.savedPath == "/tmp/f.txt" && attachment.attachment.index == 2)
        #expect(attachment.text == UntrustedText("abc"))
        #expect(try await c.listDrafts(accountID: "acc_1") == [summary("d")])
        #expect(try await c.listDrafts(accountID: nil) == [summary("d")])
        #expect(
            try await c.semanticSearch(SemanticSearchRequest(query: "lease", limit: 5, accountID: "acc_1"))
                == [ScoredMessage(summary: summary("sem-lease-5-acc_1"), score: 0.5)])
        #expect(
            try await c.getThreadSummary(id: "thr_9")
                == ThreadSummary(
                    threadID: "thr_9", summary: UntrustedText("summary-thr_9"), messageCount: 4, includedMessages: 3,
                    truncated: true, model: "fake"))
        let people = try await c.searchPeople(PeopleRequest(query: "ann", limit: 7))
        #expect(people.contacts == .denied && people.people.map(\.email) == ["ann-7"])
        let detail = try await c.getPerson(email: "ann@example.com")
        #expect(detail.person.email == "ann@example.com" && detail.jobTitle == "CFO" && detail.awaitingYourReply)
        let resolved = try await c.resolveRecipients(names: ["Ann", "Bo"])
        #expect(resolved.resolutions.map(\.name) == ["Ann", "Bo"] && resolved.contacts == .notDetermined)
        #expect(try await c.listInvites(InvitesRequest(limit: 3)).map(\.messageID) == ["inv-3"])
        #expect(try await c.getInvite(messageID: "m9").invite.uid == "uid-m9")
        #expect(try await c.checkInvite(messageID: "m9").calendar == .denied)
        let subscriptions = try await c.listSubscriptions(SubscriptionsRequest(days: 14))
        #expect(subscriptions.map(\.messages) == [14] && subscriptions.first?.unsubscribe == .oneClick)
        #expect(try await c.status() == fixtureStatus)

        let r = service.recorded.withLock { $0 }
        #expect(r.listMailboxes == ["acc_1", nil])
        #expect(r.search == [search])
        #expect(r.getMessage == ["m1|mbx_9|raw_headers", "m2|-|text"])
        #expect(r.getMessages == [["x", "y"]])
        #expect(r.getAttachment == ["m1|2|save"])
        #expect(r.listDrafts == ["acc_1", nil])
        #expect(r.calls == 12)
    }
}

@Test func everyMethodIsCoveredByTheEnvelope() {
    #expect(XPCMethod.allCases.count == 65)
    #expect(Set(XPCMethod.allCases.map(\.rawValue)).count == 65)
}

@Test func serviceErrorsPropagateTyped() async throws {
    try await withHarness { harness, _ in
        await #expect(throws: MailServiceError.notFound(id: "missing")) {
            try await harness.client.getMessage(id: "missing", mailboxID: nil, format: .text)
        }
        await #expect(throws: MailServiceError.ambiguous(id: "ambiguous", candidateMailboxIDs: ["m1", "m2"])) {
            try await harness.client.getMessage(id: "ambiguous", mailboxID: nil, format: .text)
        }
        await #expect(throws: MailServiceError.invalidQuery(message: "bad", position: 2)) {
            try await harness.client.search(SearchRequest(query: "boom"))
        }
    }
}

@Test func concurrentCallsKeepTheirOwnResults() async throws {
    try await withHarness { harness, service in
        let client = harness.client
        let results = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for i in 0..<60 {
                group.addTask {
                    let d = try await client.getMessage(id: "m\(i)", mailboxID: nil, format: .text)
                    return (i, d.summary.id)
                }
            }
            var all: [(Int, String)] = []
            for try await r in group { all.append(r) }
            return all
        }
        #expect(results.count == 60)
        #expect(results.allSatisfy { "m\($0.0)" == $0.1 })
        #expect(service.recorded.withLock { $0.calls } == 60)
    }
}

// MARK: Refusals

@Test func oversizeRequestIsRefusedBeforeDecoding() async throws {
    try await withHarness { harness, service in
        let junk = Data(repeating: 0x7B, count: XPCCodec.maxMessageBytes + 1)
        let response = try XPCCodec.decodeResponse(await harness.sendRaw(junk))
        #expect(response.outcome == .refusal(.messageTooLarge(limit: XPCCodec.maxMessageBytes)))
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func clientRefusesToSendOversizeRequest() async throws {
    try await withHarness { harness, service in
        let query = String(repeating: "a", count: XPCCodec.maxMessageBytes)
        await #expect(throws: MailServiceError.self) { try await harness.client.search(SearchRequest(query: query)) }
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func oversizeResponseIsRefusedNotSent() async throws {
    try await withHarness { harness, _ in
        let ids = (0..<8).map { "huge\($0)" }  // eight 1 MiB bodies, base64-wrapped, exceed 8 MiB
        await #expect(
            throws: MailServiceError.internalError(reason: "xpc response exceeds \(XPCCodec.maxMessageBytes) bytes")
        ) {
            try await harness.client.getMessages(ids: ids)
        }
        let healthy = try await harness.client.status()  // connection still healthy
        #expect(healthy == fixtureStatus)
    }
}

@Test func unknownVersionIsRefused() async throws {
    try await withHarness { harness, service in
        let response = await harness.sendRaw(request(version: 99))
        #expect(response?.outcome == .refusal(.unsupportedVersion(received: 99, supported: 1)))
        // A future format whose other fields differ is still refused as a version, not as malformed.
        let future = Data(#"{"version":2,"anything":[1,2,3]}"#.utf8)
        let r = try XPCCodec.decodeResponse(await harness.sendRaw(future))
        #expect(r.outcome == .refusal(.unsupportedVersion(received: 2, supported: 1)))
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func unknownMethodIsRefused() async throws {
    try await withHarness { harness, service in
        let response = await harness.sendRaw(request(method: "delete_everything", id: "r9"))
        #expect(response?.requestID == "r9")
        #expect(response?.outcome == .refusal(.unknownMethod("delete_everything")))
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func badPayloadIsMalformed() async throws {
    try await withHarness { harness, service in
        let response = await harness.sendRaw(request(method: "get_thread", payload: Data(#"{"id":5}"#.utf8)))
        #expect(response?.outcome == .refusal(.malformedMessage))
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func duplicateRequestIDIsRefused() async throws {
    try await withHarness { harness, service in
        let payload = try XPCCodec.encodePayload(GetThreadArguments(id: "hang1"))
        let first = Task { await harness.sendRaw(request(method: "get_thread", id: "dup", payload: payload)) }
        #expect(await waitUntil { service.started == 1 })
        let second = await harness.sendRaw(request(method: "get_thread", id: "dup", payload: payload))
        #expect(second?.outcome == .refusal(.duplicateRequest))
        let cancelProxy = harness.rawConnection.remoteObjectProxy as! any MailXPCProtocol
        cancelProxy.cancel(requestID: "dup")
        #expect(await first.value?.outcome == .serviceError(.cancelled))
    }
}

@Test func inFlightLimitIsEnforced() async throws {
    let configuration = try XPCConfiguration(maxInFlight: 2)
    try await withHarness(configuration: configuration) { harness, service in
        let payload = try XPCCodec.encodePayload(GetThreadArguments(id: "hang"))
        let a = Task { await harness.sendRaw(request(method: "get_thread", id: "a", payload: payload)) }
        let b = Task { await harness.sendRaw(request(method: "get_thread", id: "b", payload: payload)) }
        #expect(await waitUntil { service.started == 2 })
        let third = await harness.sendRaw(request(method: "get_thread", id: "c", payload: payload))
        #expect(third?.outcome == .refusal(.tooManyInFlight(limit: 2)))
        let proxy = harness.rawConnection.remoteObjectProxy as! any MailXPCProtocol
        proxy.cancel(requestID: "a")
        proxy.cancel(requestID: "b")
        _ = await (a.value, b.value)
    }
}

// MARK: Hostile bytes

@Test func codecNeverTrapsOnHostileBytes() throws {
    var rng = SeededGenerator(seed: 11)
    let valid = try XPCCodec.encodeRequest(request(method: "search", payload: Data(#"{"query":"q"}"#.utf8)))
    var inputs: [Data] = [Data(), Data([0]), Data("null".utf8), Data("[]".utf8), Data(#"{"version":1}"#.utf8)]
    inputs.append(Data(String(repeating: "[", count: 100_000).utf8))  // nesting bomb
    inputs.append(
        Data(
            #"{"version":1,"requestID":"\#(String(repeating: "x", count: 5000))","method":"status","deadlineUnixMillis":1,"payload":""}"#
                .utf8))
    inputs.append(Data(#"{"version":1.5,"requestID":"a"}"#.utf8))
    inputs.append(Data(#"{"version":99999999999999999999999}"#.utf8))
    for cut in stride(from: 0, to: valid.count, by: 3) { inputs.append(valid.prefix(cut)) }
    for _ in 0..<1500 {
        var bytes = Array(valid)
        for _ in 0..<(1 + Int(rng.next() % 6)) {
            bytes[Int(rng.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: rng.next())
        }
        inputs.append(Data(bytes))
    }
    for _ in 0..<500 {
        inputs.append(Data((0..<Int(rng.next() % 200)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }))
    }
    var accepted = 0
    for input in inputs {
        if (try? XPCCodec.decodeRequest(input)) != nil { accepted += 1 }
        _ = try? XPCCodec.decodeResponse(input)
        if let envelope = try? XPCCodec.decodeRequest(input), let m = XPCMethod(rawValue: envelope.method) {
            _ = try? DecodedCall(method: m, payload: envelope.payload)
        }
    }
    #expect(inputs.count > 2000)
    #expect(accepted < inputs.count)
}

@Test func hostileBytesDoNotDisturbTheServer() async throws {
    try await withHarness { harness, _ in
        var rng = SeededGenerator(seed: 5)
        for _ in 0..<50 {
            let junk = Data((0..<Int(1 + rng.next() % 300)).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
            let response = try XPCCodec.decodeResponse(await harness.sendRaw(junk))
            guard case .refusal = response.outcome else {
                Issue.record("expected a refusal")
                continue
            }
        }
        let healthy = try await harness.client.status()
        #expect(healthy == fixtureStatus)
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {  // splitmix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: Envelope format

@Test func envelopeIsSortedKeyJSONWithVersion() throws {
    let data = try XPCCodec.encodeRequest(
        XPCRequestEnvelope(requestID: "r", method: "status", deadlineUnixMillis: 5, payload: Data("{}".utf8)))
    #expect(
        String(decoding: data, as: UTF8.self)
            == #"{"deadlineUnixMillis":5,"method":"status","payload":"e30=","requestID":"r","version":1}"#)
    let response = XPCCodec.encodeResponse(requestID: "r", outcome: .serviceError(.timeout))
    #expect(
        String(decoding: response, as: UTF8.self)
            == #"{"outcome":{"serviceError":{"_0":{"timeout":{}}}},"requestID":"r","version":1}"#)
}

// MARK: Deadlines and cancellation

@Test func cancellationReachesTheServerTask() async throws {
    try await withHarness { harness, service in
        let client = harness.client
        let call = Task { () -> MailServiceError? in
            do throws(MailServiceError) {
                _ = try await client.getThread(id: "hang")
                return nil
            } catch { return error }
        }
        #expect(await waitUntil { service.started == 1 })
        call.cancel()
        #expect(await call.value == .cancelled)
        #expect(await waitUntil { service.cancelled == 1 })
        let healthy = try await client.status()
        #expect(healthy == fixtureStatus)
    }
}

@Test func alreadyCancelledTaskNeverReachesTheServer() async throws {
    try await withHarness { harness, service in
        let client = harness.client
        let call = Task { () -> MailServiceError? in
            while !Task.isCancelled { await Task.yield() }
            do throws(MailServiceError) {
                _ = try await client.status()
                return nil
            } catch { return error }
        }
        call.cancel()
        #expect(await call.value == .cancelled)
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func deadlineExpiryIsTimeoutAndCancelsServerWork() async throws {
    // The deadline must outlast delivery of the request: a server that receives a request already past its deadline
    // refuses it without running the service, and there is then nothing to cancel. Setting up a new connection can
    // take longer than that under CPU load, so the connection is opened before the timed call.
    let configuration = try XPCConfiguration(defaultTimeout: .seconds(5))
    try await withHarness(configuration: configuration) { harness, service in
        await openConnection(harness)
        await #expect(throws: MailServiceError.timeout) { try await harness.client.getThread(id: "hang") }
        #expect(await waitUntil { service.cancelled == 1 })
        let healthy = try await harness.client.status()
        #expect(healthy == fixtureStatus)
    }
}

@Test func expiredDeadlineIsTimeoutWithoutRunningTheService() async throws {
    try await withHarness { harness, service in
        let response = await harness.sendRaw(request(deadlineIn: -1_000))
        #expect(response?.outcome == .serviceError(.timeout))
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func aDeadlineThatWouldWrapIsTimeoutWithoutRunningTheService() async throws {
    try await withHarness { harness, service in
        let hostile = XPCRequestEnvelope(
            requestID: "r1", method: "status", deadlineUnixMillis: .min, payload: Data("{}".utf8))
        let response = await harness.sendRaw(hostile)
        #expect(response?.outcome == .serviceError(.timeout))
        #expect(service.recorded.withLock { $0.calls } == 0)
    }
}

@Test func serverCapsHonouredDeadline() async throws {
    let configuration = try XPCConfiguration(maxTimeout: .milliseconds(150))
    try await withHarness(configuration: configuration) { harness, service in
        let payload = try XPCCodec.encodePayload(GetThreadArguments(id: "hang"))
        // Client asks for an hour; server cuts it to 150 ms.
        let response = await harness.sendRaw(request(method: "get_thread", deadlineIn: 3_600_000, payload: payload))
        #expect(response?.outcome == .serviceError(.timeout))
        #expect(await waitUntil { service.cancelled == 1 })
    }
}

@Test func lostConnectionCancelsServerWork() async throws {
    try await withHarness { harness, service in
        let client = harness.client
        let call = Task { () -> MailServiceError? in
            do throws(MailServiceError) {
                _ = try await client.getThread(id: "hang")
                return nil
            } catch { return error }
        }
        #expect(await waitUntil { service.started == 1 })
        client.invalidate()
        #expect(await call.value != nil)
        #expect(await waitUntil { service.cancelled == 1 })
    }
}

// MARK: Peer requirement

final class RecordingEndpoint: XPCPeerRequirementApplicable {
    var requirements: [String] = []
    func setCodeSigningRequirement(_ requirement: String) { requirements.append(requirement) }
}

@Test func peerRequirementIsAppliedWhenSet() throws {
    let requirement = #"anchor apple generic and identifier "com.example.agent""#
    let configuration = try XPCConfiguration(peerRequirement: requirement)
    let endpoint = RecordingEndpoint()
    configuration.applyPeerRequirement(to: endpoint)
    #expect(endpoint.requirements == [requirement])
}

@Test func peerRequirementIsOmittedWhenUnset() throws {
    let endpoint = RecordingEndpoint()
    try XPCConfiguration().applyPeerRequirement(to: endpoint)
    #expect(endpoint.requirements.isEmpty)
}

@Test func invalidPeerRequirementIsRejected() {
    #expect(throws: XPCConfigurationError.invalidPeerRequirement) {
        try XPCConfiguration(peerRequirement: "this is not ( a requirement")
    }
}

/// A hostile deadline must never wrap into a large positive one (security review 2026-11-17).
@Suite struct DeadlineClampTests {
    @Test func aDeadlineFarInThePastIsExpiredNotWrapped() {
        let now: Int64 = 1_800_000_000_000
        #expect(XPCMailServer.remainingMillis(deadline: .min, now: now, max: 300_000) == 0)
        #expect(XPCMailServer.remainingMillis(deadline: .min, now: 1, max: 300_000) == 0)
        #expect(XPCMailServer.remainingMillis(deadline: now - 1, now: now, max: 300_000) == -1)
    }

    @Test func aDeadlineFarInTheFutureIsClampedToTheMaximum() {
        let now: Int64 = 1_800_000_000_000
        #expect(XPCMailServer.remainingMillis(deadline: .max, now: now, max: 300_000) == 300_000)
        #expect(XPCMailServer.remainingMillis(deadline: .max, now: -5, max: 300_000) == 300_000)
        #expect(XPCMailServer.remainingMillis(deadline: now + 1_000, now: now, max: 300_000) == 1_000)
    }

    @Test func durationsAndDeadlinesSaturate() {
        #expect(XPCMailServer.millis(.seconds(2)) == 2_000)
        #expect(XPCMailServer.millis(.seconds(Int64.max)) == .max)
        #expect(XPCMailServer.millis(.seconds(Int64.min)) == .min)
        #expect(XPCMailServer.deadline(after: .seconds(Int64.max), from: 5) == .max)
        #expect(XPCMailServer.deadline(after: .seconds(3), from: 1_000) == 4_000)
    }
}

func inviteFixture(_ id: String, at seconds: Double = 1_800_000_000) -> InviteSummary {
    InviteSummary(
        messageID: id, accountID: "acc_1", uid: "uid-\(id)", kind: .request, sequence: 0, state: .current,
        summary: UntrustedText("Planning"), location: nil, start: Date(timeIntervalSince1970: seconds),
        end: Date(timeIntervalSince1970: seconds + 3_600), allDay: false, startText: nil, timeZone: "UTC",
        timeUnresolved: false, recurring: false,
        organizer: InvitePerson(email: "org@example.com", name: nil, status: .accepted, rsvp: false),
        yourStatus: .needsAction, dateReceived: Date(timeIntervalSince1970: seconds - 86_400))
}
