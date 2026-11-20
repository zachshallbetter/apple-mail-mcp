import Foundation

/// URI template matching for resources. The SDK has no template router (S10), so this is ours.
///
/// Supported subset of RFC 6570: a template is `scheme://` followed by `/`-separated segments, each either a
/// literal or a whole-segment simple expansion such as `{msg_id}`. A variable matches one non-empty,
/// percent-decoded segment. URIs carrying a query or fragment never match.
struct URITemplate: Sendable, Equatable {
    private enum Segment: Sendable, Equatable {
        case literal(String)
        case variable(String)
    }

    static let maxURILength = 2048

    let template: String
    private let scheme: String
    private let segments: [Segment]

    init?(_ template: String) {
        guard let range = template.range(of: "://") else { return nil }
        let scheme = String(template[..<range.lowerBound])
        let rest = template[range.upperBound...]
        guard !scheme.isEmpty, !rest.isEmpty else { return nil }
        var parsed: [Segment] = []
        for part in rest.split(separator: "/", omittingEmptySubsequences: false) {
            if part.hasPrefix("{") && part.hasSuffix("}") {
                let name = part.dropFirst().dropLast()
                guard !name.isEmpty, !name.contains("{"), !name.contains("}") else { return nil }
                parsed.append(.variable(String(name)))
            } else if part.isEmpty || part.contains("{") || part.contains("}") {
                return nil
            } else {
                parsed.append(.literal(String(part)))
            }
        }
        self.template = template
        self.scheme = scheme
        self.segments = parsed
    }

    /// Variable values when `uri` matches, otherwise nil.
    func match(_ uri: String) -> [String: String]? {
        guard uri.count <= Self.maxURILength, !uri.contains("?"), !uri.contains("#"),
            let range = uri.range(of: "://"), uri[..<range.lowerBound] == scheme
        else { return nil }
        let parts = uri[range.upperBound...].split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == segments.count else { return nil }
        var values: [String: String] = [:]
        for (segment, part) in zip(segments, parts) {
            switch segment {
            case .literal(let literal):
                guard part == literal else { return nil }
            case .variable(let name):
                guard !part.isEmpty, let decoded = String(part).removingPercentEncoding, !decoded.isEmpty,
                    !decoded.contains("/")
                else { return nil }
                values[name] = decoded
            }
        }
        return values
    }
}
