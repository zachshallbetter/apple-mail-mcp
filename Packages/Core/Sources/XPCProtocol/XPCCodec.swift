import Foundation
import MailModel

/// Encoding, decoding and limits for XPC messages. Decoding never traps: every failure is an `XPCRefusal`.
public enum XPCCodec {
    /// Cap for a single message in either direction, checked before any decoding.
    public static let maxMessageBytes = 8 * 1_048_576
    /// Longest accepted request id or method name.
    public static let maxIdentifierLength = 64

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// Encodes a value for use as an envelope payload.
    public static func encodePayload<T: Encodable>(_ value: T) throws(XPCRefusal) -> Data {
        let data: Data
        do { data = try makeEncoder().encode(value) } catch { throw .malformedMessage }
        guard data.count <= maxMessageBytes else { throw .messageTooLarge(limit: maxMessageBytes) }
        return data
    }

    /// Decodes an envelope payload; payloads are bounded by the envelope that carried them.
    public static func decodePayload<T: Decodable>(_ type: T.Type, from data: Data) throws(XPCRefusal) -> T {
        guard data.count <= maxMessageBytes else { throw .messageTooLarge(limit: maxMessageBytes) }
        do { return try makeDecoder().decode(type, from: data) } catch { throw .malformedMessage }
    }

    public static func encodeRequest(_ envelope: XPCRequestEnvelope) throws(XPCRefusal) -> Data {
        let data: Data
        do { data = try makeEncoder().encode(envelope) } catch { throw .malformedMessage }
        guard data.count <= maxMessageBytes else { throw .messageTooLarge(limit: maxMessageBytes) }
        return data
    }

    /// Size check, then version check, then full decode and field validation.
    public static func decodeRequest(_ data: Data) throws(XPCRefusal) -> XPCRequestEnvelope {
        try checkHeader(data)
        let envelope: XPCRequestEnvelope
        do { envelope = try makeDecoder().decode(XPCRequestEnvelope.self, from: data) } catch {
            throw .malformedMessage
        }
        guard !envelope.requestID.isEmpty, envelope.requestID.utf8.count <= maxIdentifierLength else {
            throw .malformedMessage
        }
        return envelope
    }

    /// Encodes a response. A success whose encoding exceeds the cap becomes a `responseTooLarge` refusal.
    public static func encodeResponse(requestID: String, outcome: XPCResponseOutcome) -> Data {
        let encoder = makeEncoder()
        if let data = try? encoder.encode(XPCResponseEnvelope(requestID: requestID, outcome: outcome)),
            data.count <= maxMessageBytes
        {
            return data
        }
        let refusal = XPCResponseEnvelope(
            requestID: requestID, outcome: .refusal(.responseTooLarge(limit: maxMessageBytes)))
        // A refusal envelope is a few dozen bytes and cannot fail to encode.
        return (try? encoder.encode(refusal)) ?? Data()
    }

    public static func decodeResponse(_ data: Data) throws(XPCRefusal) -> XPCResponseEnvelope {
        try checkHeader(data)
        do { return try makeDecoder().decode(XPCResponseEnvelope.self, from: data) } catch {
            throw .malformedMessage
        }
    }

    /// Reads only `version`, so a future format is refused as such instead of as malformed.
    private static func checkHeader(_ data: Data) throws(XPCRefusal) {
        guard data.count <= maxMessageBytes else { throw .messageTooLarge(limit: maxMessageBytes) }
        struct Header: Decodable { let version: Int }
        guard let header = try? makeDecoder().decode(Header.self, from: data) else { throw .malformedMessage }
        guard header.version == XPCEnvelopeVersion.current else {
            throw .unsupportedVersion(received: header.version, supported: XPCEnvelopeVersion.current)
        }
    }
}

/// Per-method request payloads.
/// No arguments: must still be a JSON object. A synthesized decoder for an empty struct accepts anything, `[]`
/// included, so the container is checked here.
struct EmptyArguments: Codable, Sendable, Hashable {
    private enum CodingKeys: CodingKey {}

    init() {}

    init(from decoder: any Decoder) throws {
        _ = try decoder.container(keyedBy: CodingKeys.self)
    }
}

struct ListMailboxesArguments: Codable, Sendable, Hashable { var accountID: String? }

struct GetMessageArguments: Codable, Sendable, Hashable {
    var id: String
    var mailboxID: String?
    var format: MessageFormat
}

struct GetMessagesArguments: Codable, Sendable, Hashable { var ids: [String] }

struct GetThreadArguments: Codable, Sendable, Hashable { var id: String }

struct NameArguments: Codable, Sendable, Hashable { var name: String }

struct ScheduleSendArguments: Codable, Sendable, Hashable {
    var draftID: String
    var at: Date
}

struct GetPersonArguments: Codable, Sendable, Hashable { var email: String }

struct ResolveRecipientsArguments: Codable, Sendable, Hashable { var names: [String] }

struct GetAttachmentArguments: Codable, Sendable, Hashable {
    var messageID: String
    var index: Int
    var mode: AttachmentMode
}

struct ListDraftsArguments: Codable, Sendable, Hashable { var accountID: String? }

// Write payloads. `create_draft` carries a `DraftInput` directly.

struct UpdateDraftArguments: Codable, Sendable, Hashable {
    var id: String
    var patch: DraftPatch
}

struct CreateReplyDraftArguments: Codable, Sendable, Hashable {
    var messageID: String
    var mailboxID: String?
    var replyAll: Bool
    var body: String
    var attachmentPaths: [String]
    var signature: String?
}

struct CreateForwardDraftArguments: Codable, Sendable, Hashable {
    var messageID: String
    var mailboxID: String?
    var to: [Address]
    var body: String
    var includeAttachments: Bool
    var signature: String?
}

struct CreateRedirectDraftArguments: Codable, Sendable, Hashable {
    var messageID: String
    var mailboxID: String?
    var to: [Address]
}

struct IDArguments: Codable, Sendable, Hashable { var id: String }

struct ReviewCleanupsArguments: Codable, Sendable, Hashable {
    var period: CleanupPeriod
    var cleanupID: String?
}

struct RestoreCleanupArguments: Codable, Sendable, Hashable {
    var runID: String?
    var messageIDs: [String]
}

struct IDsArguments: Codable, Sendable, Hashable { var ids: [String] }

struct MoveCopyArguments: Codable, Sendable, Hashable {
    var ids: [String]
    var toMailboxID: String
}

struct SetMessageStateArguments: Codable, Sendable, Hashable {
    var ids: [String]
    var change: MessageStateChange
}

struct PlanBatchArguments: Codable, Sendable, Hashable {
    var query: String
    var actions: [BatchAction]
}

struct CreateMailboxArguments: Codable, Sendable, Hashable {
    var accountID: String
    var path: String
}

struct RenameMailboxArguments: Codable, Sendable, Hashable {
    var id: String
    var newPath: String
}

struct RequestSendArguments: Codable, Sendable, Hashable { var draftID: String }

struct SendStatusArguments: Codable, Sendable, Hashable { var confirmationID: String }
