import Foundation

/// One MIME entity (RFC 2045 section 2.4): its headers, its body, and, for multipart entities and
/// `message/rfc822` attachments, the entities nested inside it.
public struct MIMEPart: Sendable, Hashable {
    public let headers: HeaderFields
    /// The `Content-Type`, defaulted to `text/plain` when absent or invalid (RFC 2045 section 5.2).
    public let contentType: ContentType
    /// The `Content-Disposition`, if the header is present (RFC 2183).
    public let disposition: ContentDisposition?
    public let transferEncoding: TransferEncoding
    /// The `Content-ID` without its angle brackets (RFC 2392), if present.
    public let contentID: String?
    /// The body bytes exactly as they appear in the message, still transfer-encoded. Empty for
    /// multipart entities, whose content lives in ``children``.
    public let rawBody: [UInt8]
    /// For a multipart entity, its parts in order. For a `message/rfc822` entity, a single element: the
    /// embedded message's root entity (its ``headers`` are the embedded message's headers). Empty otherwise.
    public let children: [MIMEPart]

    /// The body after transfer decoding (RFC 2045 section 6). Empty for multipart entities.
    public var decodedBody: [UInt8] { TransferDecoding.decode(rawBody, as: transferEncoding) }

    /// The body after transfer and charset decoding, using the `charset` parameter (see ``CharsetDecoder``).
    public func decodedText() -> DecodedText {
        CharsetDecoder.decode(decodedBody, charset: contentType.charset)
    }

    /// The size in bytes of the transfer-decoded body.
    public var decodedSize: Int { decodedBody.count }

    /// The file name from `Content-Disposition` `filename`, else `Content-Type` `name`. Nil if empty or absent.
    /// Untrusted text; see ``ContentDisposition/filename``.
    public var filename: String? {
        let candidate = disposition?.filename ?? contentType.name
        guard let candidate, !candidate.isEmpty else { return nil }
        return candidate
    }

    public var isMultipart: Bool { contentType.isMultipart }
    /// Whether this entity is an embedded message (RFC 2046 section 5.2.1).
    public var isEmbeddedMessage: Bool { contentType.mimeType == "message/rfc822" }

    /// The entity at a path of child indexes, or nil. An empty path is this entity.
    public func part(at path: [Int]) -> MIMEPart? {
        var current = self
        for index in path {
            guard current.children.indices.contains(index) else { return nil }
            current = current.children[index]
        }
        return current
    }

    /// The members of a TNEF (`winmail.dat`) attachment, if this entity is `application/ms-tnef` or
    /// `application/vnd.ms-tnef` and its body is a TNEF container.
    public var tnefArchive: TNEFArchive? {
        guard ["application/ms-tnef", "application/vnd.ms-tnef"].contains(contentType.mimeType) else { return nil }
        return TNEFArchive(parsing: decodedBody)
    }
}

/// Limits and counters shared across one parse.
struct ParseContext {
    static let maxDepth = 32
    static let maxParts = 10_000

    var issues: [ParseIssue] = []
    var partCount = 0

    mutating func note(_ issue: ParseIssue) {
        if !issues.contains(issue) { issues.append(issue) }
    }
}

enum EntityParser {
    static func parse(_ bytes: [UInt8], depth: Int, context: inout ParseContext) -> MIMEPart {
        context.partCount += 1
        let split = splitHeadAndBody(bytes)
        let headers = HeaderFields(all: HeaderParser.parse(bytes[split.head]))
        var contentType = ContentType(parsing: headers.first(named: "content-type")?.rawValue)
        let transferEncoding = TransferEncoding(
            headerValue: headers.first(named: "content-transfer-encoding")?.rawValue)
        let disposition = headers.first(named: "content-disposition").map { ContentDisposition(parsing: $0.rawValue) }
        let contentID = headers.first(named: "content-id").flatMap(normalizeContentID)
        let body = Array(bytes[split.body])

        var children: [MIMEPart] = []
        var storedBody = body
        let canNest = contentType.isMultipart || contentType.mimeType == "message/rfc822"
        if canNest, depth >= ParseContext.maxDepth {
            context.note(.nestingLimitExceeded)
        } else if canNest, context.partCount >= ParseContext.maxParts {
            context.note(.partLimitExceeded)
        } else if contentType.isMultipart {
            if let boundary = contentType.boundary, !boundary.isEmpty {
                let multipart = splitMultipart(body, boundary: boundary)
                if multipart.sawDelimiter {
                    if !multipart.isClosed { context.note(.missingCloseBoundary) }
                    children = multipart.parts.map { parse($0, depth: depth + 1, context: &context) }
                    storedBody = []
                } else {
                    context.note(.multipartWithoutDelimiters)
                    contentType = .textPlain
                }
            } else {
                context.note(.missingBoundaryParameter)
                contentType = .textPlain
            }
        } else if contentType.mimeType == "message/rfc822" {
            let inner = TransferDecoding.decode(body, as: transferEncoding)
            children = [parse(inner, depth: depth + 1, context: &context)]
        }
        return MIMEPart(
            headers: headers,
            contentType: contentType,
            disposition: disposition,
            transferEncoding: transferEncoding,
            contentID: contentID,
            rawBody: storedBody,
            children: children
        )
    }

    /// Splits at the first empty line (RFC 5322 section 2.1). Input with no empty line is all headers.
    /// An entity that starts with an empty line has no headers (RFC 2046 section 5.1.1: a part may omit them).
    static func splitHeadAndBody(_ bytes: [UInt8]) -> (head: Range<Int>, body: Range<Int>) {
        let count = bytes.count
        if count > 0, bytes[0] == lineFeed { return (0..<0, 1..<count) }
        if count > 1, bytes[0] == carriageReturn, bytes[1] == lineFeed { return (0..<0, 2..<count) }
        var index = 0
        while index < count {
            if bytes[index] == lineFeed {
                let next = index + 1
                if next < count, bytes[next] == lineFeed { return (0..<index, (next + 1)..<count) }
                if next + 1 < count, bytes[next] == carriageReturn, bytes[next + 1] == lineFeed {
                    return (0..<index, (next + 2)..<count)
                }
            }
            index += 1
        }
        return (0..<count, count..<count)
    }

    /// Splits a multipart body at its delimiter lines (RFC 2046 section 5.1.1). A delimiter is a line that
    /// is `--boundary` followed by optional whitespace (transport padding) and the line end; `--boundary--`
    /// closes the body. Text before the first and after the close delimiter is ignored. The line break
    /// before a delimiter belongs to the delimiter.
    static func splitMultipart(
        _ body: [UInt8],
        boundary: String
    ) -> (parts: [[UInt8]], sawDelimiter: Bool, isClosed: Bool) {
        let delimiter = Array("--\(boundary)".utf8)
        var parts: [[UInt8]] = []
        var partStart: Int?
        var sawDelimiter = false
        var lineStart = 0
        let count = body.count

        while lineStart < count {
            if let match = matchDelimiter(delimiter, in: body, at: lineStart) {
                sawDelimiter = true
                if let start = partStart {
                    parts.append(Array(body[start..<stripLineBreak(body, before: lineStart, floor: start)]))
                }
                if match.isClose { return (parts, true, true) }
                partStart = match.next
                lineStart = match.next
                continue
            }
            var cursor = lineStart
            while cursor < count, body[cursor] != lineFeed { cursor += 1 }
            lineStart = cursor + 1
        }
        if let start = partStart, start <= count { parts.append(Array(body[start..<count])) }
        return (parts, sawDelimiter, false)
    }

    private static func matchDelimiter(
        _ delimiter: [UInt8],
        in body: [UInt8],
        at index: Int
    ) -> (isClose: Bool, next: Int)? {
        guard hasPrefix(delimiter, in: body, at: index) else { return nil }
        var cursor = index + delimiter.count
        var isClose = false
        if cursor + 1 < body.count, body[cursor] == 0x2D, body[cursor + 1] == 0x2D {
            isClose = true
            cursor += 2
        }
        while cursor < body.count, isLinearWhitespace(body[cursor]) { cursor += 1 }
        if cursor >= body.count { return (isClose, cursor) }
        if body[cursor] == lineFeed { return (isClose, cursor + 1) }
        if body[cursor] == carriageReturn, cursor + 1 < body.count, body[cursor + 1] == lineFeed {
            return (isClose, cursor + 2)
        }
        return nil
    }

    private static func stripLineBreak(_ body: [UInt8], before end: Int, floor: Int) -> Int {
        var end = end
        if end > floor, body[end - 1] == lineFeed {
            end -= 1
            if end > floor, body[end - 1] == carriageReturn { end -= 1 }
        }
        return end
    }

    private static func normalizeContentID(_ header: HeaderField) -> String? {
        var value = header.rawValue.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("<"), value.hasSuffix(">"), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
        return value.isEmpty ? nil : value
    }
}
