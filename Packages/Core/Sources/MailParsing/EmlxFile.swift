/// An Apple Mail `.emlx` file: an ASCII decimal byte count and a line break, that many bytes of RFC 5322
/// message, then an XML property list with Mail's metadata (flags, dates, and so on).
///
/// The layout is Apple's and is not specified by an RFC; this reader follows the documented shape and
/// tolerates the malformed variants seen in the S8 corpus:
/// - A first line that is not a pure decimal number: the whole file is treated as an RFC 5322 message
///   (``ParseIssue/emlxByteCountInvalid``).
/// - A byte count larger than the data that follows: the available bytes are used and the file is
///   flagged partial (``ParseIssue/emlxByteCountExceedsFile(declared:available:)``). Mail writes such
///   files for messages whose attachments are not downloaded.
/// - No trailer: ``trailer`` is empty.
///
/// The byte count is a count of bytes, not characters: 8-bit text counts each UTF-8 byte.
public struct EmlxFile: Sendable, Equatable {
    /// The byte count from the first line, or nil if that line is not a count.
    public let declaredByteCount: Int?
    /// The RFC 5322 message bytes (line endings as stored, normally CRLF or LF).
    public let messageBytes: [UInt8]
    /// The bytes after the message: normally an XML property list. Not parsed here.
    public let trailer: [UInt8]
    /// Deviations from the expected layout.
    public let issues: [ParseIssue]

    /// Whether message bytes are missing (see ``ParseIssue/indicatesPartialContent``).
    public var isPartial: Bool { issues.contains { $0.indicatesPartialContent } }

    /// Unwraps the envelope of an `.emlx` file's bytes.
    /// - Throws: ``MailParsingError/emptyInput`` if there are no bytes at all.
    public init(parsing bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { throw MailParsingError.emptyInput }
        var issues: [ParseIssue] = []
        guard let newline = bytes.firstIndex(of: lineFeed) else {
            declaredByteCount = nil
            messageBytes = bytes
            trailer = []
            self.issues = [.emlxByteCountInvalid]
            return
        }
        var lineEnd = newline
        if lineEnd > 0, bytes[lineEnd - 1] == carriageReturn { lineEnd -= 1 }
        let digits = bytes[0..<lineEnd]
        guard let declared = Self.parseCount(digits) else {
            declaredByteCount = nil
            messageBytes = bytes
            trailer = []
            self.issues = [.emlxByteCountInvalid]
            return
        }
        let start = newline + 1
        let available = bytes.count - start
        var length = declared
        if declared > available {
            issues.append(.emlxByteCountExceedsFile(declared: declared, available: available))
            length = available
        }
        declaredByteCount = declared
        messageBytes = Array(bytes[start..<(start + length)])
        trailer = Array(bytes[(start + length)...])
        self.issues = issues
    }

    /// Parses the message bytes (see ``MIMEMessage/parse(_:sizeLimit:)``), carrying this file's issues
    /// into the result.
    /// - Throws: ``MailParsingError/emptyInput`` if the byte count selects no message bytes.
    public func parseMessage(sizeLimit: Int = MIMEMessage.defaultSizeLimit) throws -> MIMEMessage {
        let message = try MIMEMessage.parse(messageBytes, sizeLimit: sizeLimit)
        return MIMEMessage(root: message.root, issues: issues + message.issues)
    }

    private static func parseCount(_ digits: ArraySlice<UInt8>) -> Int? {
        guard !digits.isEmpty, digits.count <= 18 else { return nil }
        var value = 0
        for digit in digits {
            guard digit >= 0x30, digit <= 0x39 else { return nil }
            value = value * 10 + Int(digit - 0x30)
        }
        return value
    }
}
