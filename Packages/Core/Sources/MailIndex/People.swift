import Foundation
import GRDB
import MailModel

// People (decision 0021). Counts come from the index: a message is the user's when it sits in a Sent mailbox; people
// the user wrote to are the To and Cc of those, people who wrote in are the From of the rest. Reply-To is not used.
// The user's own addresses (decision 0016) are left out. Contacts adds names, organization and job title when allowed.

/// One address's counts, as the aggregate query returns them.
private struct MailStats {
    var email: String
    var messagesFrom: Int
    var messagesTo: Int
    var lastReceived: Date?
    var lastSent: Date?
}

extension MailIndexService {
    public func searchPeople(_ request: PeopleRequest) async throws(MailServiceError) -> PeoplePage {
        let query = try Self.peopleQuery(request.query, field: "query")
        guard (1...PeopleRequest.maxLimit).contains(request.limit) else {
            throw .invalidArgument(field: "limit", reason: "must be between 1 and \(PeopleRequest.maxLimit)")
        }
        let access = await contactsAccess()
        let people = try await findPeople(query, limit: request.limit, access: access)
        return PeoplePage(people: people, contacts: access)
    }

    public func getPerson(email: String) async throws(MailServiceError) -> PersonDetail {
        let address = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard address.count <= 320, address.contains("@"), !address.contains(where: \.isWhitespace) else {
            throw .invalidArgument(field: "email", reason: "an email address")
        }
        let access = await contactsAccess()
        let card = access == .granted ? try await contacts?.card(email: address) : nil
        let own = await ownAddresses()
        guard !own.contains(address) else {
            throw .invalidArgument(field: "email", reason: "one of your own addresses")
        }
        let scope = scope
        let found: (stats: MailStats?, names: [String], threads: [String], awaiting: Bool) = try await mapServiceErrors
        {
            try await pool.read { db in
                let stats = try Self.stats(db, scope: scope, emails: [address], own: own, text: [], limit: 1).first
                let names = try Self.names(db, scope: scope, emails: [address])[address] ?? []
                let allowed = scope.condition("m.account_id")
                let threads = try String.fetchAll(
                    db,
                    sql: """
                        SELECT COALESCE(m.thread_id, m.id) AS t FROM addresses a JOIN messages m ON m.rid = a.message_rid
                        WHERE lower(a.email) = ? AND a.kind IN ('from', 'to', 'cc') AND \(allowed.sql)
                        GROUP BY t ORDER BY MAX(m.date_received) DESC, MAX(m.rid) DESC LIMIT ?
                        """,
                    arguments: StatementArguments(
                        [address.databaseValue] + allowed.arguments + [PersonDetail.maxThreads.databaseValue]))
                let awaiting =
                    try threads.first.map { try Self.isAwaitingReply(db, thread: $0, from: address) } ?? false
                return (stats, names, threads, awaiting)
            }
        }
        guard found.stats != nil || card != nil else { throw .notFound(id: address) }
        let stats = found.stats ?? MailStats(email: address, messagesFrom: 0, messagesTo: 0)
        let person = Self.summary(stats, card: card, mailNames: found.names)
        let shown = person.name?.text
        return PersonDetail(
            person: person,
            otherNames: found.names.filter { $0 != shown }.prefix(PersonDetail.maxNames).map(UntrustedText.init),
            organization: card?.organization, jobTitle: card?.jobTitle, recentThreads: found.threads,
            awaitingYourReply: found.awaiting, contacts: access)
    }

    public func resolveRecipients(names: [String]) async throws(MailServiceError) -> RecipientResolutionPage {
        guard (1...RecipientResolution.maxNames).contains(names.count) else {
            throw .invalidArgument(field: "names", reason: "1 to \(RecipientResolution.maxNames) names")
        }
        let queries = try names.map { name throws(MailServiceError) in try Self.peopleQuery(name, field: "names") }
        let access = await contactsAccess()
        var resolutions: [RecipientResolution] = []
        for (name, query) in zip(names, queries) {
            let candidates = try await findPeople(query, limit: RecipientResolution.maxCandidates, access: access)
            let wanted = query.lowercased()
            let equal = candidates.filter { $0.email == wanted || $0.name?.text.lowercased() == wanted }
            let match: RecipientMatch =
                candidates.isEmpty ? .notFound : (candidates.count == 1 || equal.count == 1) ? .exact : .ambiguous
            let ordered = equal.count == 1 ? equal + candidates.filter { $0 != equal[0] } : candidates
            resolutions.append(RecipientResolution(name: name, match: match, candidates: ordered))
        }
        return RecipientResolutionPage(resolutions: resolutions, contacts: access)
    }

    // MARK: Shared

    /// The Contacts state, asking once when it was never asked (decision 0018: on first use).
    func contactsAccess() async -> ContactsAccess {
        guard let contacts else { return .unavailable }
        let state = contacts.access()
        return state == .notDetermined ? await contacts.requestAccess() : state
    }

    func ownAddresses() async -> Set<String> {
        guard let accountAddresses else { return [] }
        return Set(await accountAddresses().values.joined().map { $0.lowercased() })
    }

    /// People matching every word of `query` in mail (address or any name seen) or in Contacts. People the user wrote
    /// to come first, then the most recent; Contacts cards with no mail come last, by name.
    private func findPeople(_ query: String, limit: Int, access: ContactsAccess) async throws(MailServiceError)
        -> [PersonSummary]
    {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let cards = access == .granted ? try await contacts?.search(query, limit: limit) ?? [] : []
        var firstCard: [String: ContactCard] = [:]
        for card in cards { for email in card.emails where firstCard[email] == nil { firstCard[email] = card } }
        let cardByEmail = firstCard
        let own = await ownAddresses()
        let scope = scope
        let found: (stats: [MailStats], names: [String: [String]]) = try await mapServiceErrors {
            try await pool.read { db in
                var stats = try Self.stats(db, scope: scope, emails: nil, own: own, text: words, limit: limit)
                let seen = Set(stats.map(\.email))
                let extra = cardByEmail.keys.filter { !seen.contains($0) && !own.contains($0) }.sorted()
                if !extra.isEmpty {
                    stats += try Self.stats(db, scope: scope, emails: extra, own: own, text: [], limit: extra.count)
                }
                return (stats, try Self.names(db, scope: scope, emails: stats.map(\.email)))
            }
        }
        var people = found.stats.map {
            Self.summary($0, card: cardByEmail[$0.email], mailNames: found.names[$0.email] ?? [])
        }
        people.sort(by: Self.ranksBefore)
        let inMail = Set(people.map(\.email))
        // A card with no mail at all still answers who someone is: its first address that isn't the user's.
        var cardOnly: [PersonSummary] = []
        for card in cards {
            guard let email = card.emails.first(where: { !own.contains($0) }),
                !inMail.contains(email), !cardOnly.contains(where: { $0.email == email })
            else { continue }
            cardOnly.append(
                PersonSummary(
                    email: email, name: card.name.isEmpty ? nil : UntrustedText(card.name), sources: [.contacts],
                    messagesFrom: 0, messagesTo: 0, lastReceived: nil, lastSent: nil))
        }
        cardOnly.sort { ($0.name?.text ?? $0.email) < ($1.name?.text ?? $1.email) }
        return Array((people + cardOnly).prefix(limit))
    }

    private static func ranksBefore(_ a: PersonSummary, _ b: PersonSummary) -> Bool {
        if (a.messagesTo > 0) != (b.messagesTo > 0) { return a.messagesTo > 0 }
        let latestA = max(a.lastSent ?? .distantPast, a.lastReceived ?? .distantPast)
        let latestB = max(b.lastSent ?? .distantPast, b.lastReceived ?? .distantPast)
        if latestA != latestB { return latestA > latestB }
        return a.email < b.email
    }

    private static func summary(_ stats: MailStats, card: ContactCard?, mailNames: [String]) -> PersonSummary {
        let hasMail = stats.messagesFrom + stats.messagesTo > 0
        let sources: [PersonSource] = (hasMail ? [.mail] : []) + (card != nil ? [.contacts] : [])
        let name = card.flatMap { $0.name.isEmpty ? nil : $0.name } ?? mailNames.first
        return PersonSummary(
            email: stats.email, name: name.map(UntrustedText.init), sources: sources, messagesFrom: stats.messagesFrom,
            messagesTo: stats.messagesTo, lastReceived: stats.lastReceived, lastSent: stats.lastSent)
    }

    static func peopleQuery(_ raw: String, field: String) throws(MailServiceError) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= PeopleRequest.maxQueryCharacters,
            !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw .invalidArgument(
                field: field, reason: "1 to \(PeopleRequest.maxQueryCharacters) characters, no control characters")
        }
        return text
    }

    /// Per-address counts over the allowed accounts. `emails` limits the addresses (lower-cased); `text` words must
    /// each appear in the address or in a name it was seen with. Addresses with no counted message are left out.
    private static func stats(
        _ db: Database, scope: AccountScope, emails: [String]?, own: Set<String>, text: [String], limit: Int
    ) throws -> [MailStats] {
        var arguments: [DatabaseValue] = []
        let allowed = scope.condition("m.account_id")
        arguments += allowed.arguments
        var having = ["(n_from > 0 OR n_to > 0)"]
        if let emails {
            having.append("e IN (\(databaseQuestionMarks(count: emails.count)))")
            arguments += emails.map(\.databaseValue)
        }
        if !own.isEmpty {
            having.append("e NOT IN (\(databaseQuestionMarks(count: own.count)))")
            arguments += own.sorted().map(\.databaseValue)
        }
        for word in text {
            let pattern = "%" + likeEscaped(word) + "%"
            having.append("(e LIKE ? ESCAPE '\\' OR MAX(COALESCE(name, '') LIKE ? ESCAPE '\\'))")
            arguments += [pattern.databaseValue, pattern.databaseValue]
        }
        arguments.append(limit.databaseValue)
        let rows = try Row.fetchAll(
            db,
            sql: """
                WITH outbox AS (
                    SELECT DISTINCT mm.message_rid AS rid FROM message_mailboxes mm
                    JOIN mailboxes mb ON mb.id = mm.mailbox_id WHERE mb.role = 'sent'
                ), hits AS (
                    SELECT lower(a.email) AS e, a.kind AS kind, a.name AS name, m.date_received AS d,
                           (m.rid IN (SELECT rid FROM outbox)) AS mine
                    FROM addresses a JOIN messages m ON m.rid = a.message_rid
                    WHERE a.kind IN ('from', 'to', 'cc') AND \(allowed.sql)
                )
                SELECT e,
                       SUM(kind = 'from' AND mine = 0) AS n_from,
                       MAX(CASE WHEN kind = 'from' AND mine = 0 THEN d END) AS last_from,
                       SUM(kind IN ('to', 'cc') AND mine = 1) AS n_to,
                       MAX(CASE WHEN kind IN ('to', 'cc') AND mine = 1 THEN d END) AS last_to
                FROM hits GROUP BY e HAVING \(having.joined(separator: " AND "))
                ORDER BY (n_to > 0) DESC, MAX(COALESCE(last_to, 0), COALESCE(last_from, 0)) DESC, e LIMIT ?
                """,
            arguments: StatementArguments(arguments))
        return rows.map { row in
            MailStats(
                email: row["e"], messagesFrom: row["n_from"], messagesTo: row["n_to"],
                lastReceived: (row["last_from"] as Int64?).map { Date(timeIntervalSince1970: TimeInterval($0)) },
                lastSent: (row["last_to"] as Int64?).map { Date(timeIntervalSince1970: TimeInterval($0)) })
        }
    }

    /// Names each address was seen with in From, To or Cc, most frequent first.
    private static func names(_ db: Database, scope: AccountScope, emails: [String]) throws -> [String: [String]] {
        guard !emails.isEmpty else { return [:] }
        let allowed = scope.condition("m.account_id")
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT lower(a.email) AS e, a.name AS name, COUNT(*) AS n
                FROM addresses a JOIN messages m ON m.rid = a.message_rid
                WHERE a.kind IN ('from', 'to', 'cc') AND a.name IS NOT NULL AND trim(a.name) != ''
                  AND lower(a.email) IN (\(databaseQuestionMarks(count: emails.count))) AND \(allowed.sql)
                GROUP BY e, a.name ORDER BY e, n DESC, a.name
                """,
            arguments: StatementArguments(emails.map(\.databaseValue) + allowed.arguments))
        var result: [String: [String]] = [:]
        for row in rows { result[row["e"] as String, default: []].append(row["name"]) }
        return result
    }

    /// True when the newest message of `thread` (a thread ID, or a message ID standing in for one) is from `email`
    /// and not in a Sent mailbox.
    private static func isAwaitingReply(_ db: Database, thread: String, from email: String) throws -> Bool {
        guard
            let newest = try Int64.fetchOne(
                db,
                sql: """
                    SELECT rid FROM messages WHERE thread_id = ?1 OR (thread_id IS NULL AND id = ?1)
                    ORDER BY date_received DESC, rid DESC LIMIT 1
                    """,
                arguments: [thread])
        else { return false }
        let sent =
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (SELECT 1 FROM message_mailboxes mm JOIN mailboxes mb ON mb.id = mm.mailbox_id
                                   WHERE mm.message_rid = ? AND mb.role = 'sent')
                    """,
                arguments: [newest]) ?? false
        guard !sent else { return false }
        return try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS (SELECT 1 FROM addresses WHERE message_rid = ? AND kind = 'from' AND lower(email) = ?)",
            arguments: [newest, email]) ?? false
    }

    private static func likeEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
