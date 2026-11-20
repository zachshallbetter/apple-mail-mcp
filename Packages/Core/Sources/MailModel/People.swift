import Foundation

// People (decision 0021): a person is an email address, lower-cased. Facts come from the user's mail (the index) and,
// when allowed, from Contacts: name, organization and job title only.

/// Whether the server may read Contacts, as a people result reports it.
public enum ContactsAccess: String, Codable, Sendable, Hashable, CaseIterable {
    case granted, denied
    case notDetermined = "not_determined"
    /// This server has no Contacts directory (tests, or a host without one).
    case unavailable
}

/// What the server keeps of a Contacts card.
public struct ContactCard: Codable, Sendable, Hashable {
    public var name: String
    /// Lower-cased.
    public var emails: [String]
    public var organization: String?
    public var jobTitle: String?

    public init(name: String, emails: [String], organization: String? = nil, jobTitle: String? = nil) {
        self.name = name
        self.emails = emails
        self.organization = organization
        self.jobTitle = jobTitle
    }
}

/// Contacts, read-only. `access` never prompts; `requestAccess` shows the system prompt once, on first use.
public protocol ContactsDirectory: Sendable {
    func access() -> ContactsAccess
    /// Asks for access if it was never asked; returns the state after the answer, or `notDetermined` if none came.
    func requestAccess() async -> ContactsAccess
    /// Cards whose name, organization or email contains `query`.
    func search(_ query: String, limit: Int) async throws(MailServiceError) -> [ContactCard]
    /// The card holding `email` (lower-cased), if any.
    func card(email: String) async throws(MailServiceError) -> ContactCard?
}

/// Where a person was found.
public enum PersonSource: String, Codable, Sendable, Hashable, CaseIterable { case mail, contacts }

/// One person: what the user's mail and Contacts say about an address.
public struct PersonSummary: Codable, Sendable, Hashable {
    public var email: String
    /// The Contacts name when there is one, else the name most often seen in mail (untrusted, as sent).
    public var name: UntrustedText?
    public var sources: [PersonSource]
    /// Messages from them that the user received.
    public var messagesFrom: Int
    /// Messages the user sent with them in To or Cc.
    public var messagesTo: Int
    public var lastReceived: Date?
    public var lastSent: Date?

    public init(
        email: String, name: UntrustedText?, sources: [PersonSource], messagesFrom: Int, messagesTo: Int,
        lastReceived: Date?, lastSent: Date?
    ) {
        self.email = email
        self.name = name
        self.sources = sources
        self.messagesFrom = messagesFrom
        self.messagesTo = messagesTo
        self.lastReceived = lastReceived
        self.lastSent = lastSent
    }
}

public struct PeopleRequest: Codable, Sendable, Hashable {
    public static let maxLimit = 50
    public static let maxQueryCharacters = 200
    public var query: String
    public var limit: Int

    public init(query: String, limit: Int = 20) {
        self.query = query
        self.limit = limit
    }
}

public struct PeoplePage: Codable, Sendable, Hashable {
    public var people: [PersonSummary]
    public var contacts: ContactsAccess

    public init(people: [PersonSummary], contacts: ContactsAccess) {
        self.people = people
        self.contacts = contacts
    }
}

public struct PersonDetail: Codable, Sendable, Hashable {
    public static let maxNames = 5
    public static let maxThreads = 10
    public var person: PersonSummary
    /// Other names this address was seen with in mail, most frequent first (untrusted, as sent).
    public var otherNames: [UntrustedText]
    public var organization: String?
    public var jobTitle: String?
    /// Threads with them, newest first: thread IDs, or the message ID for a message outside any thread.
    public var recentThreads: [String]
    /// True when the newest message of their most recent thread is theirs, not the user's.
    public var awaitingYourReply: Bool
    public var contacts: ContactsAccess

    public init(
        person: PersonSummary, otherNames: [UntrustedText], organization: String?, jobTitle: String?,
        recentThreads: [String], awaitingYourReply: Bool, contacts: ContactsAccess
    ) {
        self.person = person
        self.otherNames = otherNames
        self.organization = organization
        self.jobTitle = jobTitle
        self.recentThreads = recentThreads
        self.awaitingYourReply = awaitingYourReply
        self.contacts = contacts
    }
}

public enum RecipientMatch: String, Codable, Sendable, Hashable, CaseIterable {
    /// One candidate whose name or address is exactly the one asked for.
    case exact
    case ambiguous
    case notFound = "not_found"
}

public struct RecipientResolution: Codable, Sendable, Hashable {
    public static let maxNames = 20
    public static let maxCandidates = 5
    public var name: String
    public var match: RecipientMatch
    public var candidates: [PersonSummary]

    public init(name: String, match: RecipientMatch, candidates: [PersonSummary]) {
        self.name = name
        self.match = match
        self.candidates = candidates
    }
}

public struct RecipientResolutionPage: Codable, Sendable, Hashable {
    public var resolutions: [RecipientResolution]
    public var contacts: ContactsAccess

    public init(resolutions: [RecipientResolution], contacts: ContactsAccess) {
        self.resolutions = resolutions
        self.contacts = contacts
    }
}
