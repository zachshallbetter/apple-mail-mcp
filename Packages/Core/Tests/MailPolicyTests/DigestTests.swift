import Foundation
import MailIdentity
import MailModel
import Testing

@testable import MailPolicy

// Golden digest vectors (scheme d2, decision 0014).
//
// Derivation (computed independently of the Swift code with python3 hashlib/struct from the byte layout in
// `DraftSnapshot.canonicalFields`): fields = ["d2", account, from, then for each of to/cc/bcc the decimal count and
// per address name and email, subject, body, the decimal attachment count and per attachment name, decimal size
// and the lower-case hex SHA-256 of the file bytes]; each field is encoded as a 4-byte big-endian UTF-8 byte count
// followed by its UTF-8 bytes (nil -> ""); the digest is the lower-case hex SHA-256 of the concatenation.
//
//     def digest(scheme, account, sender, to, cc, bcc, subject, body, atts):
//         fields = [scheme, account or "", sender or ""]
//         for lst in (to, cc, bcc):
//             fields.append(str(len(lst)))
//             for name, email in lst:
//                 fields += [name or "", email]
//         fields += [subject, body, str(len(atts))]
//         for n, s, h in atts:
//             fields += [n, str(s)] + ([h] if scheme == "d2" else [])
//         out = b"".join(struct.pack(">I", len(f.encode())) + f.encode() for f in fields)
//         return hashlib.sha256(out).hexdigest(), len(out)
//
// The attachment hashes in the fixtures are sha256 of b"report-bytes" (basic), b"" (unicode, size 0) and
// b"nihongo-bytes" (unicode, size 4294967296). Byte lengths of the canonical encodings: basic 227, empty 42,
// unicode 367, toOnly 65, ccOnly 65.
//
// The same function with scheme "d1" reproduces the retired d1 digests (basic with attachments
// [("report.pdf", 12345)]: 5c6e3de9..., empty 1faa96e3..., toOnly 0460c1e2..., ccOnly 718e3b0f...). For drafts
// without attachments d2 differs from d1 only in the scheme field, so byte counts are unchanged (42, 65, 65).

private let reportHash = "8d12e294f5797cd47fa08a550b57015d614d86ec8c869d7af53a935340d2c9b6"
private let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
private let nihongoHash = "4b8a6ad8672c10bc0058049ba57557c16912f3367b05784f4a430a65f5fad85e"

private let basic = DraftSnapshot(
    draftID: "msg_draft1", accountID: "acct-1", from: "me@example.com",
    to: [Address(name: "Alice", email: "alice@example.com")], bcc: [Address(name: nil, email: "bob@example.com")],
    subject: "Hello", body: "Body text\nline 2",
    attachments: [AttachmentSnapshot(name: "report.pdf", size: 12345, sha256: reportHash)])

private let unicode = DraftSnapshot(
    draftID: "msg_draft2", accountID: "acct-é", from: "jose@example.com",
    to: [Address(name: "José Ñandú", email: "jose@example.com")],
    cc: [Address(name: "山田", email: "yamada@example.jp")],
    subject: "Café ☕ — 你好", body: "Attached 📎\r\nsecond line",
    attachments: [
        AttachmentSnapshot(name: "résumé.pdf", size: 0, sha256: emptyHash),
        AttachmentSnapshot(name: "日本語.txt", size: 4_294_967_296, sha256: nihongoHash),
    ])

@Suite struct DigestTests {
    @Test(arguments: [
        ("basic", basic, "23823cf92305b13116cac5fbd1cb57486468492dcebcc0b7a7d64b1e36077772", 227),
        ("empty", DraftSnapshot(draftID: "x"), "96ab6b14974a1cbe0a9b2158f0544fea9b45d50175444b46b2a6fa1d5a931268", 42),
        ("unicode", unicode, "3db4745e70b9cbde0aaf39140d214531a6352ec8f4bab62a5ff7a7fb6c8e9f18", 367),
        (
            "toOnly",
            DraftSnapshot(draftID: "x", to: [Address(name: nil, email: "x@example.com")], subject: "s", body: "b"),
            "8ce6595f2d1cb8f2c7f5c4e8513cb4203e4861e6bb68b35d1b2ec99eae63c1a9", 65
        ),
        (
            "ccOnly",
            DraftSnapshot(draftID: "x", cc: [Address(name: nil, email: "x@example.com")], subject: "s", body: "b"),
            "43a4d050f1f12346f9d71c7ea880006830ebfc6bdedbb7a430b0f7924e318f94", 65
        ),
    ])
    func goldenVector(name: String, draft: DraftSnapshot, expected: String, byteCount: Int) throws {
        #expect(try CanonicalSerializer.serialize(draft.canonicalFields()).count == byteCount, "\(name) length")
        #expect(try draft.digest() == expected, "\(name) digest")
    }

    @Test func draftIDIsNotPartOfTheDigest() throws {
        var other = basic
        other.draftID = "msg_other"
        #expect(try other.digest() == basic.digest())
    }

    @Test func everyContentFieldChangesTheDigest() throws {
        let base = try basic.digest()
        var variants: [DraftSnapshot] = []
        func vary(_ change: (inout DraftSnapshot) -> Void) {
            var copy = basic
            change(&copy)
            variants.append(copy)
        }
        vary { $0.accountID = "acct-2" }
        vary { $0.accountID = nil }
        vary { $0.from = "other@example.com" }
        vary { $0.to[0].name = "Alicia" }
        vary { $0.to[0].email = "alice@example.org" }
        vary { $0.to.append(Address(name: nil, email: "c@example.com")) }
        vary { $0.cc = [Address(name: nil, email: "c@example.com")] }
        vary { $0.bcc = [] }
        vary { $0.subject = "Hello!" }
        vary { $0.body = "Body text\nline 3" }
        vary { $0.attachments[0].name = "report2.pdf" }
        vary { $0.attachments[0].size = 12346 }
        vary { $0.attachments[0].sha256 = emptyHash }
        vary { $0.attachments = [] }
        for variant in variants { #expect(try variant.digest() != base) }
        #expect(Set(try variants.map { try $0.digest() }).count == variants.count)
    }

    /// Same name, same size, different bytes: the swap decision 0014 closes.
    @Test func aSameNameSameSizeSwapChangesTheDigest() throws {
        var swapped = basic
        swapped.attachments[0].sha256 = String(repeating: "0", count: 64)
        #expect(swapped.attachments[0].name == basic.attachments[0].name)
        #expect(swapped.attachments[0].size == basic.attachments[0].size)
        #expect(try swapped.digest() != basic.digest())
    }

    @Test func theSchemeIsD2AndLeadsTheCanonicalFields() {
        #expect(DraftSnapshot.digestScheme == "d2")
        #expect(basic.canonicalFields().first == "d2")
    }

    @Test func recipientOrderIsSignificant() throws {
        let a = Address(name: nil, email: "a@example.com")
        let b = Address(name: nil, email: "b@example.com")
        #expect(
            try DraftSnapshot(draftID: "x", to: [a, b]).digest() != DraftSnapshot(draftID: "x", to: [b, a]).digest())
    }

    @Test func fieldBoundariesAreUnambiguous() throws {
        #expect(
            try DraftSnapshot(draftID: "x", subject: "ab", body: "c").digest()
                != DraftSnapshot(draftID: "x", subject: "a", body: "bc").digest())
    }

    @Test func digestIsLowercaseHexSHA256() throws {
        let digest = try basic.digest()
        #expect(digest.count == 64)
        #expect(digest.allSatisfy { "0123456789abcdef".contains($0) })
    }
}
