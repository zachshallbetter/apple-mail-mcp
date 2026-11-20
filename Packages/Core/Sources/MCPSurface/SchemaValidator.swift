import MCP

/// A schema violation, located by a JSONPath-like string. Never carries the offending value, only its type,
/// because values can be message content.
struct SchemaViolation: Error, Equatable {
    var path: String
    var reason: String
}

/// Validator for the JSON Schema subset this server emits (S10: the SDK validates nothing).
///
/// Supported keywords: `type` (string, integer, number, boolean, object, array, null), `enum`, `required`,
/// `properties`, `additionalProperties` (false or a schema), `items`, `minimum`, `maximum`, `minItems`,
/// `maxItems`, `minLength`, `maxLength`. `description`, `title`, `default` and `format` are annotations and are ignored.
/// A test asserts that every schema the server emits uses only these keywords.
enum SchemaValidator {
    static let validatingKeywords: Set<String> = [
        "type", "enum", "required", "properties", "additionalProperties", "items", "minimum", "maximum",
        "minItems", "maxItems", "minLength", "maxLength",
    ]
    static let annotationKeywords: Set<String> = ["description", "title", "default", "format"]

    static func validate(_ value: Value, against schema: Value, path: String = "$") throws(SchemaViolation) {
        guard case .object(let keywords) = schema else {
            throw SchemaViolation(path: path, reason: "schema is not an object")
        }
        if let type = keywords["type"] {
            guard case .string(let name) = type else {
                throw SchemaViolation(path: path, reason: "unsupported type declaration")
            }
            try checkType(value, name: name, path: path)
        }
        if case .array(let allowed)? = keywords["enum"], !allowed.contains(value) {
            throw SchemaViolation(path: path, reason: "value is not one of the allowed values")
        }
        if let minimum = keywords["minimum"], let bound = number(minimum), let actual = number(value), actual < bound {
            throw SchemaViolation(path: path, reason: "below minimum \(minimum)")
        }
        if let maximum = keywords["maximum"], let bound = number(maximum), let actual = number(value), actual > bound {
            throw SchemaViolation(path: path, reason: "above maximum \(maximum)")
        }
        if case .string(let text) = value, case .int(let minLength)? = keywords["minLength"], text.count < minLength {
            throw SchemaViolation(path: path, reason: "shorter than \(minLength) characters")
        }
        if case .string(let text) = value, case .int(let maxLength)? = keywords["maxLength"],
            text.unicodeScalars.count > maxLength
        {
            throw SchemaViolation(path: path, reason: "longer than \(maxLength) characters")
        }
        if case .array(let items) = value {
            if case .int(let minItems)? = keywords["minItems"], items.count < minItems {
                throw SchemaViolation(path: path, reason: "fewer than \(minItems) items")
            }
            if case .int(let maxItems)? = keywords["maxItems"], items.count > maxItems {
                throw SchemaViolation(path: path, reason: "more than \(maxItems) items")
            }
            if let itemSchema = keywords["items"] {
                for (index, item) in items.enumerated() {
                    try validate(item, against: itemSchema, path: "\(path)[\(index)]")
                }
            }
        }
        if case .object(let fields) = value {
            if case .array(let required)? = keywords["required"] {
                for case .string(let name) in required where fields[name] == nil {
                    throw SchemaViolation(path: "\(path).\(name)", reason: "required property is missing")
                }
            }
            let properties = keywords["properties"]?.objectValue ?? [:]
            for (name, field) in fields.sorted(by: { $0.key < $1.key }) {
                if let propertySchema = properties[name] {
                    try validate(field, against: propertySchema, path: "\(path).\(name)")
                } else if let additional = keywords["additionalProperties"] {
                    if case .bool(false) = additional {
                        throw SchemaViolation(path: "\(path).\(name)", reason: "unknown property")
                    }
                    if case .object = additional {
                        try validate(field, against: additional, path: "\(path).\(name)")
                    }
                }
            }
        }
    }

    /// Integer value of `.int`, or of a `.double` that is exactly integral (JSON clients may send `25.0`).
    static func integer(_ value: Value) -> Int? {
        switch value {
        case .int(let i): return i
        case .double(let d): return d.rounded() == d ? Int(exactly: d) : nil
        default: return nil
        }
    }

    private static func number(_ value: Value) -> Double? {
        switch value {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }

    private static func checkType(_ value: Value, name: String, path: String) throws(SchemaViolation) {
        let ok: Bool
        switch (name, value) {
        case ("string", .string), ("boolean", .bool), ("object", .object), ("array", .array), ("null", .null),
            ("number", .int), ("number", .double):
            ok = true
        case ("integer", _):
            ok = integer(value) != nil
        default:
            ok = false
        }
        if !ok {
            throw SchemaViolation(path: path, reason: "expected \(name), found \(typeName(value))")
        }
    }

    static func typeName(_ value: Value) -> String {
        switch value {
        case .null: return "null"
        case .bool: return "boolean"
        case .int: return "integer"
        case .double: return "number"
        case .string, .data: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    /// All keywords used anywhere in `schema` that this validator neither checks nor ignores as annotations.
    static func unsupportedKeywords(in schema: Value) -> Set<String> {
        guard case .object(let keywords) = schema else { return [] }
        var unsupported = Set(keywords.keys).subtracting(validatingKeywords).subtracting(annotationKeywords)
        if case .object(let properties)? = keywords["properties"] {
            for child in properties.values { unsupported.formUnion(unsupportedKeywords(in: child)) }
        }
        if let items = keywords["items"] { unsupported.formUnion(unsupportedKeywords(in: items)) }
        if let additional = keywords["additionalProperties"] {
            unsupported.formUnion(unsupportedKeywords(in: additional))
        }
        return unsupported
    }
}
