import CryptoKit
import Foundation
import MailParsing
import Testing

/// One S8 corpus case: a message file and its `.expected.json`.
struct CorpusCase: Sendable, CustomTestStringConvertible {
    let name: String
    let source: URL
    let expected: URL

    var testDescription: String { name }

    var isEmlx: Bool { source.pathExtension == "emlx" }

    static let directory: URL = {
        guard let root = Bundle.module.resourceURL else { fatalError("test bundle has no resources") }
        return root.appendingPathComponent("Fixtures")
    }()

    /// Every case, sorted by name.
    static let all: [CorpusCase] = {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let suffix = ".expected.json"
        return files.filter { $0.lastPathComponent.hasSuffix(suffix) }
            .map { expected -> CorpusCase in
                let name = String(expected.lastPathComponent.dropLast(suffix.count))
                let source = files.first {
                    $0.lastPathComponent.hasPrefix(name + ".") && !$0.lastPathComponent.hasSuffix(suffix)
                }
                return CorpusCase(name: name, source: source ?? expected, expected: expected)
            }
            .sorted { $0.name < $1.name }
    }()

    func sourceBytes() throws -> [UInt8] { [UInt8](try Data(contentsOf: source)) }

    func parse() throws -> MIMEMessage {
        let bytes = try sourceBytes()
        return isEmlx ? try EmlxFile(parsing: bytes).parseMessage() : try MIMEMessage.parse(bytes)
    }
}

/// A leaf entity flattened to the corpus schema (see `docs/spikes/fixtures/mime/run_corpus.py`).
struct Leaf {
    var type: String
    var filename: String?
    var text: String?
    var sha256: String?
    var embeddedSubject: String?
    var tnef: [(name: String, sha256: String)]?
}

func sha256Hex(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

/// Leaves in document order. An embedded message is a leaf followed by its own leaves.
func flatten(_ part: MIMEPart) -> [Leaf] {
    if part.isMultipart { return part.children.flatMap(flatten) }
    var leaf = Leaf(type: part.contentType.mimeType, filename: part.filename)
    if part.isEmbeddedMessage {
        leaf.embeddedSubject = part.children.first?.headers.first(named: "subject")?.decodedValue ?? ""
        return [leaf] + part.children.flatMap(flatten)
    }
    if part.contentType.type == "text" {
        leaf.text = part.decodedText().text
    } else {
        leaf.sha256 = sha256Hex(part.decodedBody)
        if let archive = part.tnefArchive {
            leaf.tnef = archive.members.map { ($0.name, sha256Hex($0.data)) }
        }
    }
    return [leaf]
}

private func normalizeText(_ text: String?) -> String? {
    guard let text else { return nil }
    var result = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    while result.hasSuffix("\n") { result.removeLast() }
    return result
}

/// Whether `actual` equals the expectation, which is a value or `{"any": [values]}`.
private func matches(_ expected: Any?, _ actual: String?, normalized: Bool = false) -> Bool {
    func adjust(_ text: String?) -> String? { normalized ? normalizeText(text) : text }
    if let dictionary = expected as? [String: Any], let options = dictionary["any"] as? [Any] {
        return options.contains { adjust($0 as? String) == adjust(actual) }
    }
    if expected is NSNull || expected == nil { return actual == nil }
    return adjust(expected as? String) == adjust(actual)
}

/// Scores a parsed message against `.expected.json`; returns the failures (empty means pass).
func score(expectedURL: URL, message: MIMEMessage?) throws -> [String] {
    let data = try Data(contentsOf: expectedURL)
    guard let expected = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ["expected file is not a JSON object"]
    }
    guard let message else { return ["no result"] }
    if expected["robust"] as? Bool == true { return [] }
    var failures: [String] = []

    if expected["subject_absent"] as? Bool == true {
        if let subject = message.subject, !subject.isEmpty {
            failures.append("subject: expected absent, got \(subject)")
        }
    } else if let subject = expected["subject"], !matches(subject, message.subject) {
        failures.append("subject: expected \(subject), got \(String(describing: message.subject))")
    }

    if let from = expected["from"] as? [String: Any] {
        let actual = message.from.first
        if !matches(from["name"], actual?.name) {
            failures.append(
                "from.name: expected \(String(describing: from["name"])), got \(String(describing: actual?.name))")
        }
        if actual?.address != from["address"] as? String {
            failures.append(
                "from.address: expected \(String(describing: from["address"])), got \(String(describing: actual?.address))"
            )
        }
    }

    if let parts = expected["parts"] as? [[String: Any]] {
        let leaves = flatten(message.root)
        if leaves.count != parts.count {
            failures.append("parts: expected \(parts.count) leaves, got \(leaves.count)")
        } else {
            for (index, (want, got)) in zip(parts, leaves).enumerated() {
                if let type = want["type"] as? String, type != got.type {
                    failures.append("part[\(index)].type: expected \(type), got \(got.type)")
                }
                if let value = want["filename"], !matches(value, got.filename) {
                    failures.append(
                        "part[\(index)].filename: expected \(value), got \(String(describing: got.filename))")
                }
                if let value = want["text"], !matches(value, got.text, normalized: true) {
                    failures.append("part[\(index)].text: expected \(value), got \(String(describing: got.text))")
                }
                if let value = want["sha256"] as? String, value != got.sha256 {
                    failures.append("part[\(index)].sha256: expected \(value), got \(String(describing: got.sha256))")
                }
                if let value = want["embeddedSubject"], !matches(value, got.embeddedSubject) {
                    failures.append(
                        "part[\(index)].embeddedSubject: expected \(value), got \(String(describing: got.embeddedSubject))"
                    )
                }
                if let members = want["tnef"] as? [[String: String]] {
                    let actual = (got.tnef ?? []).map { ["name": $0.name, "sha256": $0.sha256] }
                    if actual != members { failures.append("part[\(index)].tnef: expected \(members), got \(actual)") }
                }
            }
        }
    }
    return failures
}
