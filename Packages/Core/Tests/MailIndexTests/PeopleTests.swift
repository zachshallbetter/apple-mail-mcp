import Foundation
import MailModel
import Synchronization
import Testing

@testable import MailIndex

/// Contacts as the people tools see it, with a fixed answer to the first-use prompt.
final class FakeContacts: ContactsDirectory {
    let state: Mutex<ContactsAccess>
    let answer: ContactsAccess
    let cards: [ContactCard]
    let requests = Mutex(0)

    init(_ state: ContactsAccess, answer: ContactsAccess = .granted, cards: [ContactCard] = []) {
        self.state = Mutex(state)
        self.answer = answer
        self.cards = cards
    }

    func access() -> ContactsAccess { state.withLock { $0 } }

    func requestAccess() async -> ContactsAccess {
        requests.withLock { $0 += 1 }
        return state.withLock { value in
            if value == .notDetermined { value = answer }
            return value
        }
    }

    func search(_ query: String, limit: Int) async throws(MailServiceError) -> [ContactCard] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        return Array(
            cards.filter { card in
                let text = ([card.name, card.organization ?? ""] + card.emails).joined(separator: " ").lowercased()
                return words.allSatisfy(text.contains)
            }.prefix(limit))
    }

    func card(email: String) async throws(MailServiceError) -> ContactCard? {
        cards.first { $0.emails.contains(email) }
    }
}

/// Decision 0021: people from the user's mail, ranked, enriched from Contacts when allowed.
@Suite struct PeopleTests {
    private func mail(
        _ row: Int64, _ mailbox: String, from: (String?, String), to: [String], cc: [String] = [], root: String,
        daysAgo: Double
    ) -> IngestItem {
        Spec(
            rowID: row, mailbox: mailbox, messageID: "m\(row)@x", subject: "Subject \(row)", from: from, to: to,
            cc: cc, body: "body", received: Date().addingTimeInterval(-daysAgo * 86_400), root: root
        ).item
    }

    private let me = (Optional("Me"), "me@alpha.test")

    /// To and Cc are bare addresses (the fixture gives them no names). Ann: the user wrote to her and she replied last. Bob: only wrote in, recently. Cara: copied on a sent message
    /// long ago. Dan: in account B only.
    private func seeded(_ dir: URL) async throws -> MailIndexStore {
        let store = try makeStore(in: dir)
        _ = try await store.ingest([
            mail(
                1, alphaSent, from: me, to: ["ann@example.com"], cc: ["cara@example.com"],
                root: "t1", daysAgo: 30),
            mail(2, alphaInbox, from: ("Ann L.", "Ann@Example.com"), to: ["me@alpha.test"], root: "t1", daysAgo: 2),
            mail(3, alphaInbox, from: ("Bob Stone", "bob@example.com"), to: ["me@alpha.test"], root: "t2", daysAgo: 1),
            mail(4, alphaSent, from: me, to: ["ann@example.com"], root: "t3", daysAgo: 10),
            mail(5, betaInbox, from: ("Dan", "dan@example.com"), to: ["me@beta.test"], root: "t4", daysAgo: 3),
        ])
        return store
    }

    private func service(
        _ store: MailIndexStore, contacts: (any ContactsDirectory)? = nil, allowlist: Set<String>? = nil
    ) -> MailIndexService {
        MailIndexService(
            store: store, timeZone: utc, accountAllowlist: allowlist,
            accountAddresses: { [accountA: ["Me@alpha.test"], accountB: ["me@beta.test"]] }, contacts: contacts)
    }

    @Test func peopleTheUserWritesToComeFirstAndOwnAddressesAreLeftOut() async throws {
        try await withTemporaryDirectory { dir in
            let page = try await service(try await seeded(dir)).searchPeople(PeopleRequest(query: "example"))
            #expect(page.contacts == .unavailable)
            #expect(
                page.people.map(\.email) == [
                    "ann@example.com", "cara@example.com", "bob@example.com", "dan@example.com",
                ])
            let ann = page.people[0]
            #expect(ann.messagesTo == 2 && ann.messagesFrom == 1 && ann.sources == [.mail])
            #expect(ann.name?.text == "Ann L.")
            #expect(page.people[2].messagesTo == 0 && page.people[2].messagesFrom == 1)
            let mine = try await service(try makeStore(in: dir, name: "empty.sqlite")).searchPeople(
                PeopleRequest(query: "alpha"))
            #expect(mine.people.isEmpty)
        }
    }

    @Test func everyWordMustMatchANameOrAddress() async throws {
        try await withTemporaryDirectory { dir in
            let people = service(try await seeded(dir))
            let r1 = try await people.searchPeople(PeopleRequest(query: "ann example"))
            #expect(r1.people.map(\.email) == ["ann@example.com"])
            let r2 = try await people.searchPeople(PeopleRequest(query: "stone"))
            #expect(r2.people.map(\.email) == ["bob@example.com"])
            let r3 = try await people.searchPeople(PeopleRequest(query: "ann stone"))
            #expect(r3.people.isEmpty)
            let r4 = try await people.searchPeople(PeopleRequest(query: "%"))
            #expect(r4.people.isEmpty)
        }
    }

    @Test func allowlistKeepsOtherAccountsOut() async throws {
        try await withTemporaryDirectory { dir in
            let page = try await service(try await seeded(dir), allowlist: [accountA]).searchPeople(
                PeopleRequest(query: "example"))
            #expect(!page.people.map(\.email).contains("dan@example.com"))
        }
    }

    @Test func contactsAddNamesAndPeopleWithoutMail() async throws {
        try await withTemporaryDirectory { dir in
            let contacts = FakeContacts(
                .notDetermined, answer: .granted,
                cards: [
                    ContactCard(
                        name: "Ann Lee-Park", emails: ["ann@example.com"], organization: "Acme", jobTitle: "CFO"),
                    ContactCard(name: "Zoe Example", emails: ["zoe@example.com"]),
                ])
            let people = service(try await seeded(dir), contacts: contacts)
            let page = try await people.searchPeople(PeopleRequest(query: "example"))
            #expect(page.contacts == .granted && contacts.requests.withLock { $0 } == 1)
            #expect(
                page.people.first?.name?.text == "Ann Lee-Park" && page.people.first?.sources == [.mail, .contacts])
            #expect(page.people.last?.email == "zoe@example.com" && page.people.last?.sources == [.contacts])
            let ann = try await people.getPerson(email: "ann@example.com")
            #expect(ann.organization == "Acme" && ann.jobTitle == "CFO")
            #expect(ann.otherNames.map(\.text) == ["Ann L."])
        }
    }

    @Test func refusedContactsStillAnswersFromMail() async throws {
        try await withTemporaryDirectory { dir in
            let contacts = FakeContacts(.denied, cards: [ContactCard(name: "Zoe", emails: ["zoe@example.com"])])
            let people = service(try await seeded(dir), contacts: contacts)
            let page = try await people.searchPeople(PeopleRequest(query: "example"))
            #expect(page.contacts == .denied && contacts.requests.withLock { $0 } == 0)
            #expect(!page.people.map(\.email).contains("zoe@example.com"))
            let r5 = try await people.getPerson(email: "ann@example.com")
            #expect(r5.organization == nil)
        }
    }

    @Test func personHasRecentThreadsAndWhetherTheyAwaitAReply() async throws {
        try await withTemporaryDirectory { dir in
            let people = service(try await seeded(dir))
            let ann = try await people.getPerson(email: " ANN@example.com ")
            #expect(ann.person.email == "ann@example.com")
            #expect(ann.recentThreads.count == 2 && ann.awaitingYourReply)
            let cara = try await people.getPerson(email: "cara@example.com")
            #expect(cara.recentThreads.count == 1 && !cara.awaitingYourReply)
            await #expect(throws: MailServiceError.notFound(id: "nobody@example.com")) {
                _ = try await people.getPerson(email: "nobody@example.com")
            }
            await #expect(throws: MailServiceError.self) { _ = try await people.getPerson(email: "me@alpha.test") }
            await #expect(throws: MailServiceError.self) { _ = try await people.getPerson(email: "not an address") }
        }
    }

    @Test func recipientsResolveExactAmbiguousOrNotFound() async throws {
        try await withTemporaryDirectory { dir in
            let people = service(try await seeded(dir))
            let page = try await people.resolveRecipients(names: ["Bob", "example.com", "Quentin", "cara@example.com"])
            #expect(page.resolutions.map(\.match) == [.exact, .ambiguous, .notFound, .exact])
            #expect(page.resolutions[0].candidates.map(\.email) == ["bob@example.com"])
            await #expect(throws: MailServiceError.self) { _ = try await people.resolveRecipients(names: []) }
            await #expect(throws: MailServiceError.self) { _ = try await people.resolveRecipients(names: ["a\u{0}b"]) }
        }
    }

    @Test func invalidSearchesAreRefused() async throws {
        try await withTemporaryDirectory { dir in
            let people = service(try makeStore(in: dir))
            for request in [
                PeopleRequest(query: "  "), PeopleRequest(query: "x", limit: 0), PeopleRequest(query: "x", limit: 51),
                PeopleRequest(query: String(repeating: "a", count: 201)),
            ] {
                await #expect(throws: MailServiceError.self) { _ = try await people.searchPeople(request) }
            }
        }
    }
}
