import Foundation
import MailModel
import Synchronization
import Testing

@testable import MailIndex

/// A message with a text body and three attachments (text, HTML, PDF), wrapped as an `.emlx` file.
private func emlx() -> [UInt8] {
    let message = """
        Message-ID: <content-1@example.com>\r
        Date: Mon, 01 Jan 2024 00:00:00 +0000\r
        From: Alice <alice@example.com>\r
        To: bob@example.com\r
        Subject: Content test\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="B"\r
        \r
        --B\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Body text.\r
        --B\r
        Content-Type: text/plain; charset=utf-8; name="notes.txt"\r
        Content-Disposition: attachment; filename="notes.txt"\r
        \r
        Plain notes.\r
        --B\r
        Content-Type: text/html; charset=utf-8; name="page.html"\r
        Content-Disposition: attachment; filename="../page.html"\r
        \r
        <p>Hello <b>page</b></p>\r
        --B\r
        Content-Type: application/pdf; name="doc.pdf"\r
        Content-Disposition: attachment; filename="doc.pdf"\r
        Content-Transfer-Encoding: base64\r
        \r
        JVBERi0xLjQK\r
        --B--\r

        """
    let bytes = Array(message.utf8)
    return Array("\(bytes.count)\n".utf8) + bytes
        + Array("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>\n".utf8)
}

private func setUp(
    in dir: URL, reader: Bool = true, saveFolder: Bool = true, fileExists: Bool = true, savesAllowed: Bool = true
) async throws -> (MailIndexService, String) {
    let store = try makeStore(in: dir)
    let source = SourceMessage(
        rowID: 77, mailboxURL: alphaInbox, messageIDHeader: "<content-1@example.com>", subject: "Content test",
        from: Address(name: "Alice", email: "alice@example.com"), to: [Address(name: nil, email: "bob@example.com")],
        cc: [], dateReceived: date("2024-01-01T00:00:00Z"), size: 900, read: false, flagged: false, flagColor: nil,
        conversationRootMessageID: nil)
    _ = try await store.ingest([IngestItem(source: source, payload: .emlx(emlx()))])
    let file = emlx()
    let readFile: MessageFileReader = { url, rowID in fileExists && url == alphaInbox && rowID == 77 ? file : nil }
    let service = MailIndexService(
        store: store, timeZone: utc, messageFile: reader ? readFile : nil,
        attachmentFolder: saveFolder ? AttachmentSaveFolder(path: dir.appendingPathComponent("saved").path) : nil,
        savesAllowed: savesAllowed)
    let id = try #require(try await service.search(SearchRequest(query: "subject:content")).items.first?.id)
    return (service, id)
}

@Suite struct MessageContentTests {
    @Test func sourceAndRawHeadersComeFromTheMessageFile() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir)
            let source = try await service.getMessage(id: id, mailboxID: nil, format: .source)
            #expect(source.raw?.text.contains("Plain notes.") == true)
            #expect(source.raw?.untrustedContent == true)
            #expect(!source.rawTruncated)
            let headers = try await service.getMessage(id: id, mailboxID: nil, format: .rawHeaders)
            #expect(headers.raw?.text.hasPrefix("Message-ID: <content-1@example.com>") == true)
            #expect(headers.raw?.text.contains("Body text.") == false)
            #expect(headers.body?.text.contains("Body text.") == true)
        }
    }

    @Test func attachmentTextForTextAndHTML() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir)
            let notes = try await service.getAttachment(messageID: id, index: 0, mode: .text)
            #expect(notes.text?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "Plain notes.")
            let page = try await service.getAttachment(messageID: id, index: 1, mode: .text)
            #expect(page.text?.text.contains("Hello page") == true)
            #expect(page.text?.text.contains("<b>") == false)
        }
    }

    @Test func binaryAttachmentHasNoTextButCanBeSaved() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir)
            await #expect(throws: MailServiceError.self) {
                try await service.getAttachment(messageID: id, index: 2, mode: .text)
            }
            let first = try await service.getAttachment(messageID: id, index: 2, mode: .save)
            let second = try await service.getAttachment(messageID: id, index: 2, mode: .save)
            let firstPath = try #require(first.savedPath)
            let secondPath = try #require(second.savedPath)
            #expect(firstPath != secondPath)  // never overwrites
            #expect(try Data(contentsOf: URL(fileURLWithPath: firstPath)) == Data("%PDF-1.4\n".utf8))
            let mode = try FileManager.default.attributesOfItem(atPath: firstPath)[.posixPermissions] as? Int
            #expect(mode == 0o600)
            #expect(firstPath.hasPrefix(dir.appendingPathComponent("saved").path + "/"))
        }
    }

    @Test func savedNamesCannotEscapeTheFolder() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir)
            let saved = try await service.getAttachment(messageID: id, index: 1, mode: .save)
            let path = try #require(saved.savedPath)
            #expect((path as NSString).deletingLastPathComponent == dir.appendingPathComponent("saved").path)
            #expect((path as NSString).lastPathComponent == "page.html")
        }
        #expect(MailIndexService.safeFilename("../../etc/passwd", index: 3) == "etcpasswd")
        #expect(MailIndexService.safeFilename(".hidden", index: 3) == "hidden")
        #expect(MailIndexService.safeFilename(nil, index: 3) == "attachment-3")
    }

    @Test func refusalsWithoutReaderOrFolder() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir, reader: false, saveFolder: false)
            await #expect(throws: MailServiceError.self) {
                try await service.getMessage(id: id, mailboxID: nil, format: .source)
            }
            await #expect(throws: MailServiceError.self) {
                try await service.getAttachment(messageID: id, index: 2, mode: .save)
            }
            let text = try await service.getMessage(id: id, mailboxID: nil, format: .text)
            #expect(text.raw == nil)
        }
    }

    @Test func missingFileIsNotFound() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir, fileExists: false)
            await #expect(throws: MailServiceError.notFound(id: id)) {
                try await service.getMessage(id: id, mailboxID: nil, format: .source)
            }
        }
    }
}

/// Saved attachments come from strangers (security review 2026-11-17).
@Suite struct SavedAttachmentSafetyTests {
    @Test func aSavedFileIsQuarantined() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir)
            let saved = try await service.getAttachment(messageID: id, index: 2, mode: .save)
            let path = try #require(saved.savedPath)
            var buffer = [CChar](repeating: 0, count: 256)
            let length = getxattr(path, "com.apple.quarantine", &buffer, buffer.count, 0, 0)
            #expect(length > 0)
            let value = String(decoding: buffer.prefix(max(0, length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            #expect(value.hasPrefix("0081;") && value.hasSuffix(";Apple Mail MCP;"))
        }
    }

    @Test func bidirectionalAndFormatCharactersNeverReachTheFileName() {
        #expect(MailIndexService.safeFilename("invoice\u{202E}fdp.exe", index: 0) == "invoicefdp.exe")
        #expect(MailIndexService.safeFilename("a\u{200B}b\u{2066}c\u{2028}d\u{2029}e.txt", index: 0) == "abcde.txt")
        #expect(MailIndexService.safeFilename("\u{202E}\u{200F}", index: 4) == "attachment-4")
    }

    @Test func savingIsRefusedWhileReadOnlyButTextStillWorks() async throws {
        try await withTemporaryDirectory { dir in
            let (service, id) = try await setUp(in: dir, savesAllowed: false)
            await #expect(throws: MailServiceError.policyDenied(reason: "read_only")) {
                _ = try await service.getAttachment(messageID: id, index: 2, mode: .save)
            }
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("saved").path))
            let text = try await service.getAttachment(messageID: id, index: 1, mode: .text)
            #expect(text.text != nil)
        }
    }

    private func folder(_ dir: URL) -> AttachmentSaveFolder {
        AttachmentSaveFolder(path: dir.appendingPathComponent("saved").path)
    }

    @Test func shortWritesAreContinuedUntilTheFileIsComplete() async throws {
        try await withTemporaryDirectory { dir in
            let bytes = Array("0123456789abcdefghij".utf8)
            let path = try MailIndexService.save(bytes, name: "a.txt", in: folder(dir)) { fd, buffer, count in
                Darwin.write(fd, buffer, min(count, 3))
            }
            #expect(Array(try Data(contentsOf: URL(fileURLWithPath: path))) == bytes)
        }
    }

    @Test func anInterruptedWriteIsRetried() async throws {
        try await withTemporaryDirectory { dir in
            let interrupted = Mutex(false)
            let bytes = Array("hello".utf8)
            let path = try MailIndexService.save(bytes, name: "a.txt", in: folder(dir)) { fd, buffer, count in
                if !interrupted.withLock({
                    let was = $0
                    $0 = true
                    return was
                }) {
                    errno = EINTR
                    return -1
                }
                return Darwin.write(fd, buffer, count)
            }
            #expect(Array(try Data(contentsOf: URL(fileURLWithPath: path))) == bytes)
        }
    }

    @Test func aFailedWriteLeavesNoPartialFile() async throws {
        try await withTemporaryDirectory { dir in
            let calls = Mutex(0)
            #expect(throws: MailServiceError.internalError(reason: "attachment could not be saved")) {
                _ = try MailIndexService.save(Array("0123456789".utf8), name: "a.txt", in: folder(dir)) {
                    fd, buffer, count in
                    if calls.withLock({
                        $0 += 1
                        return $0
                    }) == 1 {
                        return Darwin.write(fd, buffer, 4)
                    }
                    errno = ENOSPC
                    return -1
                }
            }
            let left = try FileManager.default.contentsOfDirectory(atPath: folder(dir).path)
            #expect(left.isEmpty, "found \(left)")
        }
    }

    @Test func aWriterThatMakesNoProgressFailsInsteadOfSpinning() async throws {
        try await withTemporaryDirectory { dir in
            #expect(throws: MailServiceError.self) {
                _ = try MailIndexService.save(Array("abc".utf8), name: "a.txt", in: folder(dir)) { _, _, _ in 0 }
            }
            let left = try FileManager.default.contentsOfDirectory(atPath: folder(dir).path)
            #expect(left.isEmpty)
        }
    }
}
