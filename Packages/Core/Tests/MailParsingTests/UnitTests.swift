import Foundation
import Testing

@testable import MailParsing

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

private func message(_ text: String) throws -> MIMEMessage {
    try MIMEMessage.parse(bytes(text.replacingOccurrences(of: "\n", with: "\r\n")))
}

private func requireSendable<T: Sendable>(_: T.Type) {}

@Suite("Public API")
struct PublicAPITests {
    @Test func publicTypesAreSendable() {
        requireSendable(MailParsingError.self)
        requireSendable(ParseIssue.self)
        requireSendable(EmlxFile.self)
        requireSendable(MIMEMessage.self)
        requireSendable(MIMEPart.self)
        requireSendable(HeaderField.self)
        requireSendable(HeaderFields.self)
        requireSendable(ContentType.self)
        requireSendable(ContentDisposition.self)
        requireSendable(TransferEncoding.self)
        requireSendable(DecodedText.self)
        requireSendable(Mailbox.self)
        requireSendable(TextBody.self)
        requireSendable(AttachmentInfo.self)
        requireSendable(TNEFArchive.self)
    }

    @Test func emptyInputThrowsTypedError() {
        #expect(throws: MailParsingError.emptyInput) { try MIMEMessage.parse([]) }
        #expect(throws: MailParsingError.emptyInput) { try EmlxFile(parsing: []) }
        #expect(throws: MailParsingError.inputTooLarge(byteCount: 3, limit: 2)) {
            try MIMEMessage.parse(bytes("abc"), sizeLimit: 2)
        }
    }
}

@Suite("Transfer and charset decoding")
struct DecodingTests {
    @Test func base64AcceptsMissingPaddingAndWhitespace() {
        #expect(TransferDecoding.base64(bytes("aGVsbG8")) == bytes("hello"))
        #expect(TransferDecoding.base64(bytes("aGVs\r\nbG8=")) == bytes("hello"))
    }

    @Test func quotedPrintableHandlesSoftBreaksAndBadEscapes() {
        #expect(TransferDecoding.quotedPrintable(bytes("a=3Db=\r\nc=zz")) == bytes("a=bc=zz"))
    }

    @Test func iso88591LabelDecodesAsWindows1252() {
        let decoded = CharsetDecoder.decode([0x80, 0x93, 0x94, 0xE9], charset: "ISO-8859-1")
        #expect(decoded.text == "\u{20AC}\u{201C}\u{201D}\u{E9}")
        #expect(decoded.charset == "windows-1252")
    }

    @Test func unknownCharsetFallsBack() {
        let utf8 = CharsetDecoder.decode(bytes("caf\u{E9}"), charset: "x-no-such-charset")
        #expect(utf8.text == "caf\u{E9}" && utf8.usedFallback)
        let legacy = CharsetDecoder.decode([0x63, 0x61, 0x66, 0xE9], charset: "x-no-such-charset")
        #expect(legacy.text == "caf\u{E9}" && legacy.charset == "windows-1252" && legacy.usedFallback)
    }

    @Test func encodedWordsDecodeAndInvalidOnesStayLiteral() {
        #expect(EncodedWordDecoder.decode("=?utf-8?Q?caf=C3=A9?= au lait") == "caf\u{E9} au lait")
        #expect(EncodedWordDecoder.decode("=?utf-8?B?!!!?= x") == "=?utf-8?B?!!!?= x")
        #expect(EncodedWordDecoder.decode("=?utf-8?Q?abc") == "=?utf-8?Q?abc")
    }
}

@Suite("Headers and structure")
struct StructureTests {
    @Test func headersAreUnfoldedAndDecoded() throws {
        let parsed = try message("Subject: =?utf-8?Q?a?=\n b\nFrom: \"Doe, J\" <j@example.com>, k@example.com\n\nbody")
        #expect(parsed.subject == "a b")
        #expect(parsed.headers.first(named: "SUBJECT")?.rawValue == "=?utf-8?Q?a?= b")
        #expect(
            parsed.from == [
                Mailbox(name: "Doe, J", address: "j@example.com"), Mailbox(name: nil, address: "k@example.com"),
            ])
    }

    @Test func truncatedMultipartIsFlaggedPartial() throws {
        let parsed = try message("Content-Type: multipart/mixed; boundary=B\n\n--B\n\nhello\n--B\n\nwor")
        #expect(parsed.isPartial)
        #expect(parsed.issues.contains(.missingCloseBoundary))
        #expect(parsed.root.children.count == 2)
    }

    @Test func wellFormedMessageIsNotPartial() throws {
        #expect(try message("Subject: x\n\nbody").isPartial == false)
    }

    @Test func deepNestingIsBounded() throws {
        var text = "Content-Type: multipart/mixed; boundary=B0\n\n"
        for level in 0..<80 {
            text += "--B\(level)\nContent-Type: multipart/mixed; boundary=B\(level + 1)\n\n"
        }
        let parsed = try message(text)
        #expect(parsed.issues.contains(.nestingLimitExceeded))
    }

    @Test func emlxUnwrapsCountMessageAndTrailer() throws {
        let body = "Subject: x\r\n\r\n\u{E9}"
        let count = body.utf8.count
        let file = try EmlxFile(parsing: bytes("\(count)\n\(body)<?xml version=\"1.0\"?><plist/>"))
        #expect(file.declaredByteCount == count)
        #expect(file.messageBytes == bytes(body))
        #expect(String(decoding: file.trailer, as: UTF8.self).hasPrefix("<?xml"))
        #expect(file.isPartial == false)
        #expect(try file.parseMessage().subject == "x")
    }

    @Test func emlxWithOversizedCountIsPartial() throws {
        let file = try EmlxFile(parsing: bytes("9999\nSubject: x\r\n\r\nhi"))
        #expect(file.isPartial)
        #expect(try file.parseMessage().isPartial)
    }

    @Test func emlxWithoutCountIsReadAsPlainMessage() throws {
        let file = try EmlxFile(parsing: bytes("Subject: x\r\n\r\nhi"))
        #expect(file.declaredByteCount == nil)
        #expect(file.issues == [.emlxByteCountInvalid])
        #expect(try file.parseMessage().subject == "x")
    }
}

@Suite("Text body and attachments")
struct BodyTests {
    @Test func plainIsPreferredOverHTML() throws {
        let parsed = try message(
            """
            Content-Type: multipart/alternative; boundary=B

            --B
            Content-Type: text/html

            <p>html</p>
            --B
            Content-Type: text/plain

            plain
            --B--
            """
        )
        #expect(parsed.textBody == TextBody(text: "plain", source: .plain, usedCharsetFallback: false))
    }

    @Test func htmlIsConvertedWhenNoPlainExists() throws {
        let parsed = try message(
            "Content-Type: text/html\n\n<style>p{}</style><p>Fish &amp; chips</p><script>x()</script><p>a<br>b</p>"
        )
        #expect(parsed.textBody?.source == .html)
        #expect(parsed.textBody?.text == "Fish & chips\n\na\nb")
    }

    @Test func attachedTextFileIsNotTheBody() throws {
        let parsed = try message(
            """
            Content-Type: multipart/mixed; boundary=B

            --B
            Content-Type: text/plain; name=notes.txt
            Content-Disposition: attachment; filename=notes.txt

            attached
            --B
            Content-Type: text/plain

            body
            --B--
            """
        )
        #expect(parsed.textBody?.text == "body")
    }

    @Test func attachmentMetadata() throws {
        let parsed = try message(
            """
            Content-Type: multipart/related; boundary=B

            --B
            Content-Type: text/html

            <img src="cid:logo">
            --B
            Content-Type: image/PNG; name="logo.png"
            Content-Transfer-Encoding: base64
            Content-ID: <logo>
            Content-Disposition: inline; filename*=utf-8''l%C3%B6go.png

            aGVsbG8
            --B--
            """
        )
        #expect(
            parsed.attachments == [
                AttachmentInfo(
                    filename: "l\u{F6}go.png",
                    mimeType: "image/png",
                    size: 5,
                    contentID: "logo",
                    disposition: .inline,
                    path: [1]
                )
            ]
        )
    }

    @Test func htmlConversionIsLinearOnHostileInput() {
        let hostile = String(repeating: "<a", count: 200_000) + String(repeating: "&#", count: 100_000)
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = HTMLToText.convert(hostile) }
        // Quadratic behaviour on this input takes minutes; the margin is for a loaded CI runner.
        #expect(elapsed < .seconds(30))
    }

    @Test func numericAndNamedEntitiesDecode() {
        #expect(HTMLToText.convert("&#x41;&#66;&euro;&bogus; &#xD800;") == "AB\u{20AC}&bogus; \u{FFFD}")
    }
}
