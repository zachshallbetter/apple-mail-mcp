import Foundation
import MCP

/// The one place DTOs become wire JSON: snake_case keys, ISO 8601 dates, sorted keys for text rendering.
enum MailJSON {
    struct EncodingFailure: Error { var reason: String }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// camelCase to snake_case with `ID`/`IDs` treated as one word (Foundation's own strategy turns
    /// `mailboxIDs` into `mailbox_i_ds`).
    static func snakeCase(_ key: String) -> String {
        let normalized = key.replacingOccurrences(of: "IDs", with: "Ids").replacingOccurrences(of: "ID", with: "Id")
        var out = ""
        var previous: Character?
        for character in normalized {
            if character.isUppercase, let previous, previous.isLowercase || previous.isNumber {
                out.append("_")
            }
            out.append(contentsOf: character.lowercased())
            previous = character
        }
        return out
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .custom { path in
            AnyKey(snakeCase(path.last?.stringValue ?? ""))
        }
        return encoder
    }

    /// Encode a DTO to a `Value` with this encoder's key and date strategies.
    static func value<T: Encodable>(_ dto: T) throws -> Value {
        let data = try makeEncoder().encode(dto)
        return try convert(try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    static func convert(_ any: Any) throws -> Value {
        switch any {
        case is NSNull:
            return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
            return .int(Int(truncatingIfNeeded: number.int64Value))
        case let string as String:
            return .string(string)
        case let array as [Any]:
            return .array(try array.map(convert))
        case let object as [String: Any]:
            return .object(try object.mapValues(convert))
        default:
            throw EncodingFailure(reason: "unsupported JSON node")
        }
    }

    /// Compact JSON text with sorted keys, for text content blocks and resource contents.
    static func render(_ value: Value) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw EncodingFailure(reason: "rendered JSON is not UTF-8")
        }
        return text
    }

    static let untrustedMeta = Metadata(fields: ["untrusted_content": .bool(true)])
}
