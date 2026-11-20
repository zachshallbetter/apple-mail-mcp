import Foundation
import Testing

@testable import MailIdentity

private struct Golden: Decodable {
    struct Headers: Decodable {
        let date: String
        let from: String
        let to: String
        let subject: String
    }
    struct Message: Decodable {
        let name: String
        let accountID: String
        let messageIDHeader: String
        let headers: Headers?
        let expected: String
    }
    struct Thread: Decodable {
        let name: String
        let accountID: String
        let rootMessageID: String
        let expected: String
    }
    struct Mailbox: Decodable {
        let name: String
        let accountID: String
        let mailboxURL: String
        let normalizedURL: String
        let expected: String
    }
    let messages: [Message]
    let threads: [Thread]
    let mailboxes: [Mailbox]
}

private func loadGolden() throws -> Golden {
    let url = try #require(Bundle.module.url(forResource: "golden", withExtension: "json", subdirectory: "Fixtures"))
    return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
}

@Suite struct GoldenVectorTests {
    @Test func messageIDs() throws {
        let golden = try loadGolden()
        #expect(golden.messages.count >= 9)
        for vector in golden.messages {
            let headers = vector.headers.map {
                NomidHeaders(date: $0.date, from: $0.from, to: $0.to, subject: $0.subject)
            }
            let id = try MessageID(
                accountID: vector.accountID, messageIDHeader: vector.messageIDHeader,
                fallbackHeaders: headers)
            #expect(id.rawValue == vector.expected, "\(vector.name)")
        }
    }

    @Test func threadIDs() throws {
        for vector in try loadGolden().threads {
            let id = try ThreadID(accountID: vector.accountID, rootMessageID: vector.rootMessageID)
            #expect(id.rawValue == vector.expected, "\(vector.name)")
        }
    }

    @Test func mailboxIDsAndNormalization() throws {
        for vector in try loadGolden().mailboxes {
            #expect(try normalizeMailboxURL(vector.mailboxURL) == vector.normalizedURL, "\(vector.name)")
            let id = try MailboxID(accountID: vector.accountID, mailboxURL: vector.mailboxURL)
            #expect(id.rawValue == vector.expected, "\(vector.name)")
        }
    }

    @Test func serializerLayout() throws {
        let bytes = try CanonicalSerializer.serialize(["m1", "", "é"])
        #expect(bytes == [0, 0, 0, 2, 0x6D, 0x31, 0, 0, 0, 0, 0, 0, 0, 2, 0xC3, 0xA9])
    }

    @Test func base32MatchesRFC4648Vectors() {
        // RFC 4648 section 10, lowercased, padding removed.
        let cases = [
            ("", ""), ("f", "my"), ("fo", "mzxq"), ("foo", "mzxw6"), ("foob", "mzxw6yq"),
            ("fooba", "mzxw6ytb"), ("foobar", "mzxw6ytboi"),
        ]
        for (input, expected) in cases {
            #expect(Base32.encode(Array(input.utf8)) == expected)
        }
    }
}
