import Foundation
import CryptoKit

/// One flattened leaf entity in the schema shared by both candidates.
struct Leaf {
    var type: String
    var filename: String?
    var text: String?
    var sha256: String?
    var size: Int?
    var embeddedSubject: String?
    var tnef: [(name: String, sha256: String)]?

    var json: [String: Any] {
        var d: [String: Any] = ["type": type]
        if let filename { d["filename"] = filename }
        if let text { d["text"] = text }
        if let sha256 { d["sha256"] = sha256 }
        if let size { d["size"] = size }
        if let embeddedSubject { d["embeddedSubject"] = embeddedSubject }
        if let tnef { d["tnef"] = tnef.map { ["name": $0.name, "sha256": $0.sha256] } }
        return d
    }
}

struct Result {
    var subject: String?
    var fromName: String?
    var fromAddress: String?
    var hasFrom = false
    var leaves: [Leaf] = []
}

func sha256Hex(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

/// emlx = ASCII byte count line, that many bytes of RFC 5322, then an XML plist.
/// Bad or missing count: treat the whole file as RFC 5322. Count larger than the file: clamp.
func unwrapEmlx(_ data: [UInt8]) -> [UInt8] {
    guard let nl = data.firstIndex(of: 0x0A) else { return data }
    var lineEnd = nl
    if lineEnd > 0, data[lineEnd - 1] == 0x0D { lineEnd -= 1 }
    let digits = data[0..<lineEnd]
    guard !digits.isEmpty, digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
          let n = Int(String(decoding: digits, as: UTF8.self)) else { return data }
    let start = nl + 1
    let end = min(data.count, start + n)
    return Array(data[start..<end])
}

func emit(_ r: Result) {
    var o: [String: Any] = ["ok": true]
    o["subject"] = r.subject ?? NSNull()
    if r.hasFrom { o["from"] = ["name": r.fromName ?? NSNull(), "address": r.fromAddress ?? NSNull()] as [String: Any] }
    o["parts"] = r.leaves.map { $0.json }
    print(String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self))
}

func emitError(_ msg: String) {
    let o: [String: Any] = ["ok": false, "error": msg]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self))
}
