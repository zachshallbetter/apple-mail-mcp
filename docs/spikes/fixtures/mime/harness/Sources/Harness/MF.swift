import Foundation
import MimeFoundation

func mfLeaves(_ entity: MimeEntity, into out: inout [Leaf]) {
    if let mp = entity as? Multipart {
        for child in mp { mfLeaves(child, into: &out) }
    } else if let mpart = entity as? MessagePart {
        out.append(Leaf(type: mpart.contentType.mimeType.lowercased(), filename: mpart.contentDisposition?.fileName ?? mpart.contentType.name,
                        embeddedSubject: mpart.message?.subject))
        if let body = mpart.message?.body { mfLeaves(body, into: &out) }
    } else if let t = entity as? TextPart {
        out.append(Leaf(type: t.contentType.mimeType.lowercased(), filename: t.fileName, text: t.text ?? ""))
    } else if let tn = entity as? TnefPart {
        var l = Leaf(type: tn.contentType.mimeType.lowercased(), filename: tn.fileName, sha256: sha256Hex(mfDecoded(tn)))
        if let atts = try? tn.extractAttachments() {
            l.tnef = atts.compactMap { a in
                guard let p = a as? MimePart, let name = p.fileName else { return nil }
                return (name, sha256Hex(mfDecoded(p)))
            }
        }
        out.append(l)
    } else if let p = entity as? MimePart {
        let d = mfDecoded(p)
        out.append(Leaf(type: p.contentType.mimeType.lowercased(), filename: p.fileName, sha256: sha256Hex(d), size: d.count))
    }
}

func mfDecoded(_ p: MimePart) -> [UInt8] {
    guard let c = p.content else { return [] }
    let ms = MemoryStream()
    try? c.decodeTo(ms)
    return ms.toByteArray()
}

func runMimeFoundation(_ bytes: [UInt8]) {
    do {
        let msg = try MimeMessage.load(MemoryStream(bytes))
        var r = Result()
        r.subject = msg.subject
        if let m = msg.from.first as? MailboxAddress {
            r.hasFrom = true; r.fromName = m.name; r.fromAddress = m.address
        }
        if let b = msg.body { mfLeaves(b, into: &r.leaves) }
        emit(r)
    } catch {
        emitError("\(error)")
    }
}
