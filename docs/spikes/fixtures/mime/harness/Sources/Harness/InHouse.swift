import Foundation
import CoreFoundation

// ---- In-house prototype: only as far as needed for the corpus comparison. ----

typealias Bytes = [UInt8]

private let CR: UInt8 = 0x0D, LF: UInt8 = 0x0A, SP: UInt8 = 0x20, HT: UInt8 = 0x09

// MARK: charset

func ihEncoding(_ label: String?) -> String.Encoding? {
    guard let label, !label.isEmpty else { return nil }
    let cf = CFStringConvertIANACharSetNameToEncoding(label.trimmingCharacters(in: .whitespaces) as CFString)
    if cf == kCFStringEncodingInvalidId { return nil }
    return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
}

func ihDecode(_ b: Bytes, charset: String?) -> String {
    let data = Data(b)
    if let enc = ihEncoding(charset), let s = String(data: data, encoding: enc) { return s }
    if let s = String(data: data, encoding: .utf8) { return s }
    return String(data: data, encoding: .windowsCP1252) ?? String(decoding: b, as: UTF8.self)
}

// MARK: transfer decoding

func ihBase64(_ b: Bytes) -> Bytes {
    var out = Bytes(); var acc: UInt32 = 0; var bits = 0
    for c in b {
        let v: UInt32
        switch c {
        case 0x41...0x5A: v = UInt32(c - 0x41)
        case 0x61...0x7A: v = UInt32(c - 0x61 + 26)
        case 0x30...0x39: v = UInt32(c - 0x30 + 52)
        case 0x2B, 0x2D: v = 62
        case 0x2F, 0x5F: v = 63
        default: continue // whitespace, '=', garbage
        }
        acc = (acc << 6) | v; bits += 6
        if bits >= 8 { bits -= 8; out.append(UInt8((acc >> UInt32(bits)) & 0xFF)) }
    }
    return out
}

func hexVal(_ c: UInt8) -> UInt8? {
    switch c { case 0x30...0x39: return c - 0x30; case 0x41...0x46: return c - 0x41 + 10; case 0x61...0x66: return c - 0x61 + 10; default: return nil }
}

func ihQP(_ b: Bytes, header: Bool = false) -> Bytes {
    var out = Bytes(); var i = 0
    while i < b.count {
        let c = b[i]
        if c == 0x3D { // '='
            if i + 2 < b.count, let h = hexVal(b[i + 1]), let l = hexVal(b[i + 2]) {
                out.append(h << 4 | l); i += 3; continue
            }
            // soft line break: '=' [WSP]* EOL
            var j = i + 1
            while j < b.count, b[j] == SP || b[j] == HT { j += 1 }
            if j < b.count, b[j] == LF { i = j + 1; continue }
            if j + 1 < b.count, b[j] == CR, b[j + 1] == LF { i = j + 2; continue }
            if j >= b.count { i = j; continue }
            out.append(c); i += 1
        } else if header, c == 0x5F { out.append(SP); i += 1 }
        else { out.append(c); i += 1 }
    }
    return out
}

// MARK: headers

struct Header { var name: String; var value: String }

func splitHeadBody(_ d: Bytes) -> (head: Bytes, body: Bytes) {
    if d.first == LF || (d.count >= 2 && d[0] == CR && d[1] == LF) {
        let skip = d.first == LF ? 1 : 2
        return ([], Array(d[skip...]))
    }
    var i = 0
    while i < d.count {
        if d[i] == LF {
            var j = i + 1
            if j < d.count, d[j] == LF { return (Array(d[0..<i]), Array(d[(j + 1)...])) }
            if j + 1 < d.count, d[j] == CR, d[j + 1] == LF { return (Array(d[0..<i]), Array(d[(j + 2)...])) }
        }
        i += 1
    }
    return (d, [])
}

func parseHeaders(_ head: Bytes) -> [Header] {
    // Header bytes: decode as UTF-8 if valid else Latin-1, so raw 8-bit headers survive.
    let text = String(data: Data(head), encoding: .utf8) ?? String(String.UnicodeScalarView(head.map { Unicode.Scalar($0) }))
    var lines: [String] = []
    for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
        let line = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if let f = line.first, f == " " || f == "\t", !lines.isEmpty { lines[lines.count - 1] += line } else { lines.append(line) }
    }
    var out: [Header] = []
    for l in lines {
        guard let colon = l.firstIndex(of: ":") else { continue }
        let name = l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let value = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        out.append(Header(name: name, value: value))
    }
    return out
}

// MARK: RFC 2047

private struct EncodedWord { var bytes: Bytes; var charset: String }

private func parseEncodedWord(_ s: [Character], at start: Int) -> (EncodedWord, Int)? {
    // =?charset?enc?text?=
    guard start + 1 < s.count, s[start] == "=", s[start + 1] == "?" else { return nil }
    var i = start + 2
    var cs = ""; while i < s.count, s[i] != "?" { if s[i] == " " { return nil }; cs.append(s[i]); i += 1 }
    guard i < s.count else { return nil }; i += 1
    guard i + 1 < s.count, s[i + 1] == "?" else { return nil }
    let enc = s[i].lowercased(); i += 2
    var txt = ""; while i + 1 < s.count, !(s[i] == "?" && s[i + 1] == "="), s[i] != " " { txt.append(s[i]); i += 1 }
    guard i + 1 < s.count, s[i] == "?", s[i + 1] == "=" else { return nil }
    let raw = Bytes(txt.utf8)
    let bytes: Bytes
    switch enc { case "b": bytes = ihBase64(raw); case "q": bytes = ihQP(raw, header: true); default: return nil }
    if let star = cs.firstIndex(of: "*") { cs = String(cs[..<star]) } // RFC 2231 language
    return (EncodedWord(bytes: bytes, charset: cs), i + 2)
}

func decodeEncodedWords(_ str: String) -> String {
    let s = Array(str)
    var out = ""; var i = 0
    var pending: EncodedWord? = nil
    var ws = ""
    func flush() { if let p = pending { out += ihDecode(p.bytes, charset: p.charset); pending = nil } }
    while i < s.count {
        if s[i] == "=", let (w, next) = parseEncodedWord(s, at: i) {
            if var p = pending, p.charset.lowercased() == w.charset.lowercased() {
                p.bytes += w.bytes; pending = p // whitespace between encoded words is dropped
            } else { flush(); out += ws; pending = w }
            ws = ""; i = next; continue
        }
        if s[i] == " " || s[i] == "\t" { ws.append(s[i]); i += 1; continue }
        // ordinary character: encoded-word run ends; emit pending, whitespace, char
        flush(); out += ws; ws = ""
        out.append(s[i]); i += 1
    }
    flush(); out += ws
    return out
}

// MARK: parameters (RFC 2045 + 2231)

struct Params { var map: [String: String] = [:]; var value = "" }

func pctDecode(_ s: String) -> Bytes {
    let b = Bytes(s.utf8); var out = Bytes(); var i = 0
    while i < b.count {
        if b[i] == 0x25, i + 2 < b.count + 0, i + 2 <= b.count - 1, let h = hexVal(b[i + 1]), let l = hexVal(b[i + 2]) { out.append(h << 4 | l); i += 3 }
        else { out.append(b[i]); i += 1 }
    }
    return out
}

func parseParams(_ v: String) -> Params {
    let s = Array(v); var i = 0
    var p = Params()
    var head = ""
    while i < s.count, s[i] != ";" { head.append(s[i]); i += 1 }
    p.value = head.trimmingCharacters(in: .whitespaces).lowercased()
    var raw: [(String, String)] = []
    while i < s.count {
        i += 1 // skip ';'
        while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
        var name = ""; while i < s.count, s[i] != "=", s[i] != ";" { name.append(s[i]); i += 1 }
        guard i < s.count, s[i] == "=" else { continue }
        i += 1
        while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
        var val = ""
        if i < s.count, s[i] == "\"" {
            i += 1
            while i < s.count, s[i] != "\"" { if s[i] == "\\", i + 1 < s.count { i += 1 }; val.append(s[i]); i += 1 }
            i += 1
            while i < s.count, s[i] != ";" { i += 1 }
        } else {
            while i < s.count, s[i] != ";" { val.append(s[i]); i += 1 }
            val = val.trimmingCharacters(in: .whitespaces)
        }
        raw.append((name.trimmingCharacters(in: .whitespaces).lowercased(), val))
    }
    // group
    var plain: [String: String] = [:]
    var segs: [String: [(idx: Int, ext: Bool, val: String)]] = [:]
    for (n, val) in raw {
        if let star = n.firstIndex(of: "*") {
            let base = String(n[..<star]); var rest = String(n[n.index(after: star)...])
            var ext = false
            if rest.hasSuffix("*") { ext = true; rest.removeLast() }
            if rest.isEmpty { segs[base, default: []].append((0, true, val)) } // name*=
            else if let k = Int(rest) { segs[base, default: []].append((k, ext, val)) }
        } else { plain[n] = decodeEncodedWords(val) }
    }
    p.map = plain
    for (base, list) in segs {
        var charset: String? = nil; var bytes = Bytes()
        for seg in list.sorted(by: { $0.idx < $1.idx }) {
            var v = seg.val
            if seg.ext {
                if seg.idx == 0, let q1 = v.firstIndex(of: "'") {
                    let after = v[v.index(after: q1)...]
                    if let q2 = after.firstIndex(of: "'") {
                        charset = String(v[..<q1]); v = String(after[after.index(after: q2)...])
                    }
                }
                bytes += pctDecode(v)
            } else { bytes += Bytes(v.utf8) }
        }
        p.map[base] = ihDecode(bytes, charset: charset)
    }
    return p
}


// MARK: addresses

func parseFirstMailbox(_ v: String) -> (name: String?, address: String)? {
    let s = Array(v)
    // locate '<' outside quotes
    var inQ = false; var lt: Int? = nil; var gt: Int? = nil
    var i = 0
    while i < s.count {
        if s[i] == "\\" && inQ { i += 2; continue }
        if s[i] == "\"" { inQ.toggle() }
        else if !inQ, s[i] == "<", lt == nil { lt = i }
        else if !inQ, s[i] == ">", lt != nil, gt == nil { gt = i }
        i += 1
    }
    if let lt, let gt, gt > lt {
        let addr = String(s[(lt + 1)..<gt]).trimmingCharacters(in: .whitespaces)
        var name = String(s[0..<lt]).trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("\""), let close = name.lastIndex(of: "\""), close > name.startIndex {
            var inner = ""; var esc = false
            for ch in name[name.index(after: name.startIndex)..<close] { if esc { inner.append(ch); esc = false } else if ch == "\\" { esc = true } else { inner.append(ch) } }
            name = inner
        }
        return (name.isEmpty ? nil : decodeEncodedWords(name), addr)
    }
    // addr-spec (comment)
    var comment: String? = nil
    var spec = v
    if let o = v.firstIndex(of: "("), let c = v.lastIndex(of: ")"), o < c {
        comment = String(v[v.index(after: o)..<c]); spec = String(v[..<o])
    }
    let a = spec.trimmingCharacters(in: .whitespaces)
    return a.isEmpty ? nil : (comment.map(decodeEncodedWords), a)
}

// MARK: entities

struct Entity {
    var headers: [Header]; var body: Bytes
    func h(_ n: String) -> String? { headers.first { $0.name == n }?.value }
}

func ihDecodeBody(_ e: Entity) -> Bytes {
    switch (e.h("content-transfer-encoding") ?? "").lowercased().trimmingCharacters(in: .whitespaces) {
    case "base64": return ihBase64(e.body)
    case "quoted-printable": return ihQP(e.body)
    default: return e.body
    }
}

func stripTrailingEOL(_ b: Bytes) -> Bytes {
    var b = b
    if b.last == LF { b.removeLast(); if b.last == CR { b.removeLast() } }
    return b
}

func splitMultipart(_ body: Bytes, boundary: String) -> [Bytes] {
    let delim = Bytes("--\(boundary)".utf8)
    var parts: [Bytes] = []
    var cur: (start: Int, active: Bool) = (0, false)
    var i = 0
    func lineStartMatches(_ i: Int) -> (isDelim: Bool, isClose: Bool, next: Int)? {
        guard i + delim.count <= body.count, Array(body[i..<(i + delim.count)]) == delim else { return nil }
        var j = i + delim.count
        var close = false
        if j + 1 < body.count, body[j] == 0x2D, body[j + 1] == 0x2D { close = true; j += 2 }
        var k = j
        while k < body.count, body[k] == SP || body[k] == HT { k += 1 }
        if k >= body.count { return (true, close, k) }
        if body[k] == LF { return (true, close, k + 1) }
        if body[k] == CR, k + 1 < body.count, body[k + 1] == LF { return (true, close, k + 2) }
        return nil // e.g. boundary "b" vs line "--bb": not a delimiter
    }
    while i < body.count {
        if i == 0 || body[i - 1] == LF, let m = lineStartMatches(i) {
            if cur.active { parts.append(stripTrailingEOL(Array(body[cur.start..<i]))) }
            if m.isClose { return parts }
            cur = (m.next, true); i = m.next; continue
        }
        i += 1
    }
    if cur.active { parts.append(Array(body[cur.start...])) } // missing close boundary
    return parts
}

func parseEntity(_ d: Bytes) -> Entity {
    let (h, b) = splitHeadBody(d)
    return Entity(headers: parseHeaders(h), body: b)
}

func tnefExtract(_ d: Bytes) -> [(name: String, sha256: String)]? {
    guard d.count >= 6, d[0] == 0x78, d[1] == 0x9F, d[2] == 0x3E, d[3] == 0x22 else { return nil }
    func u32(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24 }
    var i = 6; var out: [(String, String)] = []
    var name: String? = nil; var data: Bytes? = nil
    func commit() { if let n = name, let dd = data { out.append((n, sha256Hex(dd))) }; name = nil; data = nil }
    while i + 9 <= d.count {
        let id = u32(i + 1), len = u32(i + 5); let s = i + 9
        guard len >= 0, s + len + 2 <= d.count else { break } // truncated attribute: stop
        let payload = Array(d[s..<(s + len)])
        switch id {
        case 0x00069002: commit()
        case 0x00018010: name = String(decoding: payload.prefix { $0 != 0 }, as: UTF8.self)
        case 0x0006800F: data = payload
        default: break
        }
        i = s + len + 2
    }
    commit()
    return out
}

func walk(_ e: Entity, depth: Int, into out: inout [Leaf]) {
    if depth > 64 { return }
    let ct = parseParams(e.h("content-type") ?? "text/plain")
    let type = ct.value.isEmpty || !ct.value.contains("/") ? "text/plain" : ct.value
    let disp = parseParams(e.h("content-disposition") ?? "")
    let filename = disp.map["filename"] ?? ct.map["name"]
    if type.hasPrefix("multipart/") {
        guard let bnd = ct.map["boundary"], !bnd.isEmpty else {
            out.append(Leaf(type: "text/plain", text: ihDecode(e.body, charset: nil))); return // no boundary: degrade to text
        }
        for p in splitMultipart(e.body, boundary: bnd) { walk(parseEntity(p), depth: depth + 1, into: &out) }
        return
    }
    if type == "message/rfc822" {
        let inner = parseEntity(ihDecodeBody(e))
        out.append(Leaf(type: type, filename: filename, embeddedSubject: decodeEncodedWords(inner.h("subject") ?? "")))
        walk(inner, depth: depth + 1, into: &out); return
    }
    let decoded = ihDecodeBody(e)
    if type.hasPrefix("text/") {
        out.append(Leaf(type: type, filename: filename, text: ihDecode(decoded, charset: ct.map["charset"])))
    } else {
        var l = Leaf(type: type, filename: filename, sha256: sha256Hex(decoded))
        if type == "application/ms-tnef" { l.tnef = tnefExtract(decoded) }
        out.append(l)
    }
}

func runInHouse(_ bytes: Bytes) {
    let e = parseEntity(bytes)
    var r = Result()
    r.subject = e.h("subject").map(decodeEncodedWords)
    if let f = e.h("from"), let m = parseFirstMailbox(f) { r.hasFrom = true; r.fromName = m.name; r.fromAddress = m.address }
    walk(e, depth: 0, into: &r.leaves)
    emit(r)
}
