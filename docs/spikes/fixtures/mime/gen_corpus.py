#!/usr/bin/env python3
"""Synthetic MIME/.emlx corpus generator for spike S8.

Every message is built here from literal strings; nothing is read from a mailbox.
Writes corpus/NN-name.{eml,emlx} plus corpus/NN-name.expected.json.
Expected values derive from the same Unicode source strings the bytes are encoded
from, or are written by hand for malformed inputs (documented per case).

Usage: python3 gen_corpus.py   (run from this directory; idempotent)

Expected JSON schema (keys that are absent are not checked):
  subject: str | {"any": [str, ...]}
  from:    {"name": str|null, "address": str}
  parts:   ordered list of leaf entities (multipart containers are not listed;
           message/rfc822 is listed AND its body entities follow it):
           {type, filename, text | sha256, embeddedSubject, tnef:[{name,sha256}]}
           text may be {"any":[...]}
  robust:  true -> case only requires "no crash, parse result returned"
  category: grouping label used in the report
"""
import base64, hashlib, json, os, quopri, struct

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "corpus")
CRLF = b"\r\n"
CASES = []  # (name, ext, bytes, expected)


def sha(b): return hashlib.sha256(b).hexdigest()
def crlf(s): return s.replace("\n", "\r\n")


def b64(raw, width=76, eol=CRLF):
    s = base64.b64encode(raw)
    return eol.join(s[i:i + width] for i in range(0, len(s), width)) + eol


def qp(text, codec):
    return quopri.encodestring(text.encode(codec)).replace(b"\n", CRLF)


def enc_body(text, codec, cte):
    if cte == "base64":
        return b64(crlf(text).encode(codec))
    if cte == "quoted-printable":
        return qp(text, codec)
    return crlf(text).encode(codec)


def entity(headers, body, eol=CRLF):
    h = eol.join(x.encode() if isinstance(x, str) else x for x in headers)
    return (h + eol + eol if headers else eol) + body


def mp(boundary, parts, preamble=b"", epilogue=b"", close=True, eol=CRLF):
    out = preamble
    for p in parts:
        out += b"--" + boundary.encode() + eol + p + eol
    if close:
        out += b"--" + boundary.encode() + b"--" + eol
    return out + epilogue


def top(headers, body, eol=CRLF):
    base = ["From: Alice Example <alice@example.com>", "To: bob@example.net",
            "MIME-Version: 1.0"]
    return entity(base + headers, body, eol)


def leaf_text(t, text, ctype="text/plain", fn=None):
    d = {"type": ctype, "text": text}
    if fn: d["filename"] = fn
    return d


def add(name, data, expected, ext="eml", cat=""):
    expected = dict(expected); expected["category"] = cat
    CASES.append((name, ext, data, expected))


def exp(subject=None, frm="default", parts=None, **kw):
    e = {}
    if subject is not None: e["subject"] = subject
    if frm == "default": e["from"] = {"name": "Alice Example", "address": "alice@example.com"}
    elif frm: e["from"] = frm
    if parts is not None: e["parts"] = parts
    e.update(kw)
    return e


def simple(subject, ctype, text, codec, cte, extra=None, subj_hdr=None):
    hdrs = ["Subject: " + (subj_hdr or subject),
            f"Content-Type: {ctype}",
            f"Content-Transfer-Encoding: {cte}"] + (extra or [])
    return top(hdrs, enc_body(text, codec, cte))


UTF = "Hello ✓ 日本語 \U0001F600 Ünïcödé\nsecond line"
LAT = "Café résumé naïve façade Zürich ñ £\nsecond line"
CP = "Price: €5 “quoted” ‘single’ – dash …\nsecond line"
SJ = "こんにちは世界 日本語のメール\n2行目"
GB = "你好，世界。中文邮件测试 \U00020000\n第二行"
JIS = "日本語テキスト\n二行目"
KOI = "Привет, мир\nвторая"
BIG = "你好世界繁體中文\n第二行"

# ---- charsets (bodies) ----
for i, (nm, txt, cs, codec, cte) in enumerate([
    ("utf8-qp", UTF, "utf-8", "utf-8", "quoted-printable"),
    ("utf8-base64", UTF, "utf-8", "utf-8", "base64"),
    ("latin1-qp", LAT, "iso-8859-1", "latin-1", "quoted-printable"),
    ("latin1-8bit", LAT, "iso-8859-1", "latin-1", "8bit"),
    ("cp1252-qp", CP, "windows-1252", "cp1252", "quoted-printable"),
    ("sjis-base64", SJ, "Shift_JIS", "shift_jis", "base64"),
    ("gb18030-base64", GB, "gb18030", "gb18030", "base64"),
    ("iso2022jp-7bit", JIS, "iso-2022-jp", "iso2022_jp", "7bit"),
    ("koi8r-qp", KOI, "koi8-r", "koi8_r", "quoted-printable"),
    ("big5-base64", BIG, "big5", "big5", "base64"),
    ("utf8-8bit", UTF, "utf-8", "utf-8", "8bit"),
]):
    s = f"charset {nm}"
    add(nm, simple(s, f'text/plain; charset="{cs}"', txt, codec, cte),
        exp(s, parts=[leaf_text(0, txt)]), cat="charset")

# windows-1252 bytes labelled iso-8859-1 (WHATWG treats the label as windows-1252)
add("cp1252-labelled-latin1",
    simple("mislabel", 'text/plain; charset=iso-8859-1', CP, "cp1252", "8bit"),
    exp("mislabel", parts=[leaf_text(0, {"any": [CP]})]), cat="charset-lenient")
# unknown charset label with ASCII-only body
add("charset-unknown-label",
    simple("unknown cs", 'text/plain; charset=x-no-such-charset', "plain ascii body\nline 2", "ascii", "7bit"),
    exp("unknown cs", parts=[leaf_text(0, "plain ascii body\nline 2")]), cat="charset-lenient")
# no charset, raw UTF-8 bytes (RFC default is us-ascii; lenient readers fall back to UTF-8)
add("charset-missing-utf8-bytes",
    simple("no cs", 'text/plain', UTF, "utf-8", "8bit"),
    exp("no cs", parts=[leaf_text(0, UTF)]), cat="charset-lenient")
# 7bit label but 8-bit bytes (latin-1) with charset given
add("cte-7bit-with-8bit-bytes",
    simple("7bit lie", 'text/plain; charset=iso-8859-1', LAT, "latin-1", "7bit"),
    exp("7bit lie", parts=[leaf_text(0, LAT)]), cat="transfer")
# html part
HT = "<html><body><p>Café ✓ <b>bold</b></p></body></html>"
add("html-utf8-qp", simple("html", 'text/html; charset=utf-8', HT, "utf-8", "quoted-printable"),
    exp("html", parts=[leaf_text(0, HT, "text/html")]), cat="charset")

# ---- RFC 2047 ----
def q2047(cs, codec, s):
    out = ""
    for b in s.encode(codec):
        c = chr(b)
        out += c if (c.isalnum() and b < 128) else ("_" if c == " " else "=%02X" % b)
    return f"=?{cs}?Q?{out}?="

def b2047(cs, codec, s):
    return f"=?{cs}?B?{base64.b64encode(s.encode(codec)).decode()}?="

def hdr_case(name, subj_hdr, subj_exp, frm_hdr=None, frm_exp="default", cat="rfc2047", extra=None):
    hs = ["Subject: " + subj_hdr] + (extra or [])
    d = top(hs, crlf("body\n").encode()) if frm_hdr is None else \
        entity([f"From: {frm_hdr}", "To: bob@example.net", "MIME-Version: 1.0"] + hs, crlf("body\n").encode())
    add(name, d, exp(subj_exp, frm_exp, parts=[leaf_text(0, "body")]), cat=cat)

S1 = "Café résumé über"
hdr_case("rfc2047-q-latin1", q2047("iso-8859-1", "latin-1", S1), S1)
S2 = "日本語の件名 ✓"
hdr_case("rfc2047-b-utf8", b2047("UTF-8", "utf-8", S2), S2)
hdr_case("rfc2047-adjacent-words",
         "=?utf-8?Q?Hello?= =?utf-8?Q?_World?=   =?utf-8?Q?=C3=A9?=", "Hello Worldé")
# multibyte char split across two encoded-words (non-conforming, common)
raw = "日本語".encode("utf-8")
hdr_case("rfc2047-split-multibyte",
         f"=?utf-8?B?{base64.b64encode(raw[:4]).decode()}?= =?utf-8?B?{base64.b64encode(raw[4:]).decode()}?=",
         {"any": ["日本語"]}, cat="rfc2047-malformed")
hdr_case("rfc2047-malformed-no-terminator", "Re: =?utf-8?Q?abc def", {"any": ["Re: =?utf-8?Q?abc def"]}, cat="rfc2047-malformed")
hdr_case("rfc2047-malformed-bad-base64", "=?utf-8?B?!!!notbase64!!!?= tail",
         {"any": ["=?utf-8?B?!!!notbase64!!!?= tail", " tail", "tail"]}, cat="rfc2047-malformed")
hdr_case("rfc2047-malformed-unknown-charset", "=?x-bogus-cs?Q?abc?= end",
         {"any": ["abc end", "=?x-bogus-cs?Q?abc?= end"]}, cat="rfc2047-malformed")
hdr_case("rfc2047-malformed-bad-qp-escape", "=?utf-8?Q?a=ZZb?= x",
         {"any": ["a=ZZb x", "=?utf-8?Q?a=ZZb?= x"]}, cat="rfc2047-malformed")
hdr_case("rfc2047-language-ext", "=?utf-8*en?Q?Hello_there?=", "Hello there")
hdr_case("rfc2047-underscore-and-ascii", "=?us-ascii?Q?a_b_c?= d", "a b c d")
hdr_case("rfc2047-folded-multiline",
         q2047("utf-8", "utf-8", "é") + "\r\n " + q2047("utf-8", "utf-8", "è") + "\r\n\t plain tail",
         {"any": ["éè plain tail", "éè\t plain tail"]}, cat="rfc2047")
hdr_case("header-plain-folded", "This is a very long\r\n subject that was folded\r\n\tacross three lines",
         {"any": ["This is a very long subject that was folded across three lines", "This is a very long subject that was folded\tacross three lines"]}, cat="header")
hdr_case("rfc2047-in-from-display-name", "plain", "plain",
         frm_hdr=q2047("utf-8", "utf-8", "Jürgen Müller") + " <jm@example.de>",
         frm_exp={"name": "Jürgen Müller", "address": "jm@example.de"})
hdr_case("rfc2047-inside-quoted-string", "plain", "plain",
         frm_hdr='"' + q2047("utf-8", "utf-8", "Zoë") + '" <zoe@example.org>',
         frm_exp={"name": "Zoë", "address": "zoe@example.org"}, cat="rfc2047-malformed")
hdr_case("from-quoted-comma-name", "plain", "plain",
         frm_hdr='"Doe, John" <john@example.com>',
         frm_exp={"name": "Doe, John", "address": "john@example.com"}, cat="header")
hdr_case("from-comment-form", "plain", "plain",
         frm_hdr='jane@example.com (Jane Q. Public)',
         frm_exp={"name": {"any": ["Jane Q. Public", None]}, "address": "jane@example.com"}, cat="header")
add("subject-missing", top([], crlf("body\n").encode()),
    exp(None, parts=[leaf_text(0, "body")], subject_absent=True), cat="header")
add("header-lf-only-eol", top(["Subject: lf only", "Content-Type: text/plain; charset=utf-8"],
                              b"line one\nline two\n", eol=b"\n"),
    exp("lf only", parts=[leaf_text(0, "line one\nline two")]), cat="header")

# ---- RFC 2231 ----
def att(ct_extra, cd, content=b"hello attachment\r\n", ctype="application/octet-stream"):
    hs = [f"Content-Type: {ctype}{ct_extra}", "Content-Transfer-Encoding: base64"] + cd
    return entity(hs, b64(content)), content

def mixed_att(name, partbytes, content, fn, ctype="application/octet-stream", subject=None):
    body = mp("BND", [entity(["Content-Type: text/plain; charset=us-ascii"], b"see attached\r\n"), partbytes])
    d = top([f"Subject: {subject or name}", 'Content-Type: multipart/mixed; boundary="BND"'], body)
    add(name, d, exp(subject or name, parts=[
        leaf_text(0, "see attached"),
        {"type": ctype, "filename": fn, "sha256": sha(content)}]), cat="rfc2231")

JP = "日本語ファイル.txt"
from urllib.parse import quote
p, c = att("", ["Content-Disposition: attachment; filename*=utf-8''" + quote(JP)])
mixed_att("rfc2231-extended-utf8", p, c, JP)
p, c = att("", ["Content-Disposition: attachment;\r\n filename*0*=utf-8''" + quote("résumé-")
                + ";\r\n filename*1*=" + quote("日本") + ";\r\n filename*2=.pdf"])
mixed_att("rfc2231-continuation-mixed", p, c, "résumé-日本.pdf")
p, c = att("", ['Content-Disposition: attachment; filename*0="very-long-"; filename*1="name-part-"; filename*2="three.bin"'])
mixed_att("rfc2231-continuation-plain", p, c, "very-long-name-part-three.bin")
p, c = att("", ["Content-Disposition: attachment; filename=fallback.txt; filename*=utf-8''" + quote("réel.txt")])
mixed_att("rfc2231-both-forms-extended-wins", p, c, "réel.txt")
p, c = att("", ['Content-Disposition: attachment; filename="' + q2047("utf-8", "utf-8", "näme.txt") + '"'])
mixed_att("rfc2047-encoded-filename-param", p, c, "näme.txt")
p, c = att('; name="only-in-type.dat"', [])
mixed_att("name-param-only-no-disposition", p, c, "only-in-type.dat")
p, c = att("", ["Content-Disposition: attachment; filename*=iso-8859-1'en'%A3%20rates.txt"])
mixed_att("rfc2231-charset-language", p, c, "£ rates.txt")
p, c = att("", ['Content-Disposition: attachment; filename="semi;colon \\"q\\".txt"'])
mixed_att("filename-quoted-specials", p, c, 'semi;colon "q".txt')

# ---- multipart ----
T1, H1 = "Plain é text", "<p>HTML é text</p>"
alt = lambda: [entity(["Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: quoted-printable"], qp(T1, "utf-8")),
               entity(["Content-Type: text/html; charset=utf-8", "Content-Transfer-Encoding: base64"], b64(H1.encode()))]
ALT_EXP = [leaf_text(0, T1), leaf_text(0, H1, "text/html")]
add("multipart-alternative", top(["Subject: alt", 'Content-Type: multipart/alternative; boundary=ALT'], mp("ALT", alt())),
    exp("alt", parts=ALT_EXP), cat="multipart")
PDF = bytes(range(256)) * 5 + b"%%EOF"
pdf_part = entity(["Content-Type: application/pdf; name=report.pdf", "Content-Transfer-Encoding: base64",
                   "Content-Disposition: attachment; filename=report.pdf"], b64(PDF))
inner = mp("ALT", alt())
nested = mp("MIX", [entity(['Content-Type: multipart/alternative; boundary=ALT'], inner), pdf_part])
add("multipart-nested-mixed-alternative", top(["Subject: nested", 'Content-Type: multipart/mixed; boundary=MIX'], nested),
    exp("nested", parts=ALT_EXP + [{"type": "application/pdf", "filename": "report.pdf", "sha256": sha(PDF)}]), cat="multipart")
add("multipart-binary-attachment-sha", top(["Subject: bin", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"x\r\n"), pdf_part])),
    exp("bin", parts=[leaf_text(0, "x"), {"type": "application/pdf", "filename": "report.pdf", "sha256": sha(PDF)}]), cat="multipart")
add("multipart-missing-close-boundary", top(["Subject: unterminated", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"first\r\n"), entity(["Content-Type: text/plain"], b"second\r\n")], close=False)),
    exp("unterminated", parts=[leaf_text(0, "first"), leaf_text(0, {"any": ["second"]})]), cat="multipart-broken")
add("multipart-missing-boundary-param", top(["Subject: noboundary", 'Content-Type: multipart/mixed'],
    b"--B\r\nContent-Type: text/plain\r\n\r\nhi\r\n--B--\r\n"),
    exp("noboundary", robust=True), cat="multipart-broken")
add("multipart-boundary-special-chars", top(["Subject: bnd", 'Content-Type: multipart/mixed; boundary="=_a:b+c/1?d"'],
    mp("=_a:b+c/1?d", [entity(["Content-Type: text/plain"], b"one\r\n"), entity(["Content-Type: text/plain"], b"two\r\n")])),
    exp("bnd", parts=[leaf_text(0, "one"), leaf_text(0, "two")]), cat="multipart")
add("multipart-preamble-epilogue-lwsp-delims", top(["Subject: pe", 'Content-Type: multipart/mixed; boundary=B'],
    b"This is the preamble.\r\n--B  \r\nContent-Type: text/plain\r\n\r\nbody\r\n--B--  \r\nThis is the epilogue.\r\n"),
    exp("pe", parts=[leaf_text(0, "body")]), cat="multipart")
outer = mp("bb", [entity(["Content-Type: multipart/mixed; boundary=b"],
                         mp("b", [entity(["Content-Type: text/plain"], b"inner\r\n")])),
                  entity(["Content-Type: text/plain"], b"outer\r\n")])
add("multipart-boundary-prefix-collision", top(["Subject: prefix", 'Content-Type: multipart/mixed; boundary=bb'], outer),
    exp("prefix", parts=[leaf_text(0, "inner"), leaf_text(0, "outer")]), cat="multipart")
add("multipart-lf-only", top(["Subject: lf mp", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"a\n", eol=b"\n"), entity(["Content-Type: text/plain"], b"b\n", eol=b"\n")], eol=b"\n"),
    eol=b"\n"), exp("lf mp", parts=[leaf_text(0, "a"), leaf_text(0, "b")]), cat="multipart")
add("multipart-part-without-headers", top(["Subject: nohdr", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity([], b"headerless part\r\n"), entity(["Content-Type: text/html"], b"<b>x</b>\r\n")])),
    exp("nohdr", parts=[leaf_text(0, "headerless part"), leaf_text(0, "<b>x</b>", "text/html")]), cat="multipart")
add("multipart-empty-part", top(["Subject: empty", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b""), entity(["Content-Type: text/plain"], b"after\r\n")])),
    exp("empty", parts=[leaf_text(0, ""), leaf_text(0, "after")]), cat="multipart")
add("multipart-unterminated-nested", top(["Subject: nestbroken", 'Content-Type: multipart/mixed; boundary=OUT'],
    b"--OUT\r\nContent-Type: multipart/alternative; boundary=IN\r\n\r\n--IN\r\nContent-Type: text/plain\r\n\r\ninside\r\n"),
    exp("nestbroken", parts=[leaf_text(0, {"any": ["inside"]})]), cat="multipart-broken")
add("multipart-related-inline-image", top(["Subject: related", 'Content-Type: multipart/related; boundary=R'],
    mp("R", [entity(["Content-Type: text/html; charset=utf-8"], b"<img src=cid:x>\r\n"),
             entity(["Content-Type: image/png", "Content-ID: <x>", "Content-Transfer-Encoding: base64"], b64(b"\x89PNG\r\n\x1a\nfake"))])),
    exp("related", parts=[leaf_text(0, "<img src=cid:x>", "text/html"), {"type": "image/png", "sha256": sha(b"\x89PNG\r\n\x1a\nfake")}]), cat="multipart")

# ---- transfer encodings ----
def single_bin(name, cte_hdr, body, decoded, subject, ctype="application/octet-stream", cat="transfer"):
    add(name, top([f"Subject: {subject}", f"Content-Type: {ctype}; name=a.bin",
                   f"Content-Transfer-Encoding: {cte_hdr}", "Content-Disposition: attachment; filename=a.bin"], body),
        exp(subject, parts=[{"type": ctype, "filename": "a.bin", "sha256": sha(decoded)}]), cat=cat)
data = b"\x00\x01\x02binary\xff\xfe payload 12345"
raw64 = base64.b64encode(data)
single_bin("base64-missing-padding", "base64", raw64.rstrip(b"=") + b"\r\n", data, "b64 nopad")
single_bin("base64-whitespace-uneven-lines", "base64", b" ".join([raw64[:7], raw64[7:20]]) + b"\r\n\r\n" + raw64[20:] + b"\r\n", data, "b64 ws")
single_bin("cte-uppercase-base64", "BASE64", b64(data), data, "cte case")
add("qp-softbreaks-lowercase-hex-trailing-ws",
    top(["Subject: qp", "Content-Type: text/plain; charset=iso-8859-1", "Content-Transfer-Encoding: quoted-printable"],
        b"caf=e9 =E9t=E9 =3D sign and a soft=\r\n break join\r\nlast  =\r\n"),
    exp("qp", parts=[leaf_text(0, "café été = sign and a soft break join\nlast  ")]), cat="transfer")
add("qp-invalid-escape-literal",
    top(["Subject: qp bad", "Content-Type: text/plain; charset=us-ascii", "Content-Transfer-Encoding: quoted-printable"],
        b"price =ZZ ten =\r\nmore =4 end\r\n"),
    exp("qp bad", parts=[leaf_text(0, {"any": ["price =ZZ ten more =4 end"]})]), cat="transfer-malformed")
add("qp-with-raw-8bit-bytes",
    top(["Subject: qp8", "Content-Type: text/plain; charset=iso-8859-1", "Content-Transfer-Encoding: quoted-printable"],
        "café raw\r\n".encode("latin-1")),
    exp("qp8", parts=[leaf_text(0, {"any": ["café raw"]})]), cat="transfer-malformed")

# ---- message/rfc822 ----
inner_msg = entity(["From: Carol <carol@example.org>", "Subject: " + q2047("utf-8", "utf-8", "Inner é"),
                    "MIME-Version: 1.0", "Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: 8bit"],
                   "inner body ✓\r\n".encode())
add("rfc822-attached-simple", top(["Subject: fwd", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"forwarded below\r\n"),
             entity(["Content-Type: message/rfc822", "Content-Disposition: attachment; filename=fwd.eml"], inner_msg)])),
    exp("fwd", parts=[leaf_text(0, "forwarded below"),
                      {"type": "message/rfc822", "filename": "fwd.eml", "embeddedSubject": "Inner é"},
                      leaf_text(0, "inner body ✓")]), cat="rfc822")
deep_inner = entity(["From: Dan <dan@example.org>", "Subject: deepest", "MIME-Version: 1.0",
                     "Content-Type: multipart/alternative; boundary=D"], mp("D", alt()))
mid = entity(["From: Carol <carol@example.org>", "Subject: middle", "MIME-Version: 1.0", "Content-Type: multipart/mixed; boundary=M"],
             mp("M", [entity(["Content-Type: text/plain"], b"mid text\r\n"), entity(["Content-Type: message/rfc822"], deep_inner)]))
add("rfc822-doubly-nested", top(["Subject: outer", 'Content-Type: message/rfc822'], mid),
    exp("outer", parts=[{"type": "message/rfc822", "embeddedSubject": "middle"}, leaf_text(0, "mid text"),
                        {"type": "message/rfc822", "embeddedSubject": "deepest"}] + ALT_EXP), cat="rfc822")
add("rfc822-top-level-body-is-message", top(["Subject: wrapper", "Content-Type: message/rfc822"], inner_msg),
    exp("wrapper", parts=[{"type": "message/rfc822", "embeddedSubject": "Inner é"}, leaf_text(0, "inner body ✓")]), cat="rfc822")

# ---- TNEF / winmail.dat ----
def tnef(atts):
    out = struct.pack("<IH", 0x223E9F78, 0x1234)
    def attr(level, aid, data):
        return struct.pack("<BII", level, aid, len(data)) + data + struct.pack("<H", sum(data) & 0xFFFF)
    for name, content in atts:
        out += attr(2, 0x00069002, b"\x00" * 14)
        out += attr(2, 0x00018010, name.encode() + b"\x00")
        out += attr(2, 0x0006800F, content)
    return out
TN = tnef([("hello.txt", b"Hello from TNEF\r\n"), ("data.bin", bytes(range(64)))])
tn_part = lambda t: entity(["Content-Type: application/ms-tnef; name=winmail.dat", "Content-Transfer-Encoding: base64",
                            "Content-Disposition: attachment; filename=winmail.dat"], b64(t))
tn_exp = [{"name": "hello.txt", "sha256": sha(b"Hello from TNEF\r\n")}, {"name": "data.bin", "sha256": sha(bytes(range(64)))}]
add("tnef-winmail-dat-two-files", top(["Subject: tnef", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"outlook sent this\r\n"), tn_part(TN)])),
    exp("tnef", parts=[leaf_text(0, "outlook sent this"),
                       {"type": "application/ms-tnef", "filename": "winmail.dat", "sha256": sha(TN), "tnef": tn_exp}]), cat="tnef")
add("tnef-octet-stream-label", top(["Subject: tnef2", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"x\r\n"),
             entity(["Content-Type: application/octet-stream; name=winmail.dat", "Content-Transfer-Encoding: base64",
                     "Content-Disposition: attachment; filename=winmail.dat"], b64(TN))])),
    exp("tnef2", parts=[leaf_text(0, "x"), {"type": "application/octet-stream", "filename": "winmail.dat", "sha256": sha(TN)}]), cat="tnef")
TNT = TN[:len(TN) // 2]
add("tnef-truncated", top(["Subject: tnef trunc", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"x\r\n"), tn_part(TNT)])),
    exp("tnef trunc", parts=[leaf_text(0, "x"), {"type": "application/ms-tnef", "filename": "winmail.dat", "sha256": sha(TNT)}]), cat="tnef")

# ---- emlx ----
def emlx(msg, plist=True, count=None):
    n = len(msg) if count is None else count
    out = str(n).encode() + b"\n" + msg
    if plist:
        out += (b'<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
                b'"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n<dict>\n'
                b'\t<key>date-sent</key>\n\t<real>1700000000</real>\n\t<key>flags</key>\n\t<integer>8590195713</integer>\n'
                b'\t<key>remote-id</key>\n\t<string>1234</string>\n</dict>\n</plist>\n')
    return out
SIMPLE_EMLX_MSG = simple("emlx simple", 'text/plain; charset="utf-8"', UTF, "utf-8", "quoted-printable")
add("emlx-simple", emlx(SIMPLE_EMLX_MSG), exp("emlx simple", parts=[leaf_text(0, UTF)]), ext="emlx", cat="emlx")
add("emlx-multipart-attachment", emlx(top(["Subject: emlx att", 'Content-Type: multipart/mixed; boundary=B'],
    mp("B", [entity(["Content-Type: text/plain"], b"see file\r\n"), pdf_part]))),
    exp("emlx att", parts=[leaf_text(0, "see file"), {"type": "application/pdf", "filename": "report.pdf", "sha256": sha(PDF)}]), ext="emlx", cat="emlx")
U8 = simple("emlx 8bit", 'text/plain; charset=utf-8', "日本語 ééé\n", "utf-8", "8bit")
add("emlx-bytecount-vs-chars-8bit", emlx(U8), exp("emlx 8bit", parts=[leaf_text(0, "日本語 ééé")]), ext="emlx", cat="emlx")
add("emlx-no-plist-trailer", emlx(SIMPLE_EMLX_MSG, plist=False), exp("emlx simple", parts=[leaf_text(0, UTF)]), ext="emlx", cat="emlx")
add("emlx-bytecount-larger-than-file-truncated", emlx(SIMPLE_EMLX_MSG[:-40], plist=False, count=len(SIMPLE_EMLX_MSG)),
    exp("emlx simple", robust=True), ext="emlx", cat="emlx-broken")
partial = top(["Subject: partial emlx", 'Content-Type: multipart/mixed; boundary=B'],
              b"--B\r\nContent-Type: text/plain; charset=us-ascii\r\n\r\nbody text present\r\n--B\r\n"
              b"Content-Type: application/pdf; name=missing.pdf\r\nContent-Transfer-Encoding: base64\r\n"
              b"Content-Disposition: attachment; filename=missing.pdf\r\n\r\n")
add("emlx-partial-attachment-not-downloaded", emlx(partial),
    exp("partial emlx", parts=[leaf_text(0, "body text present"), {"type": "application/pdf", "filename": "missing.pdf", "sha256": sha(b"")}]),
    ext="emlx", cat="emlx-broken")
add("emlx-nonnumeric-count-line", b"abc\n" + SIMPLE_EMLX_MSG, exp(robust=True, frm=None), ext="emlx", cat="emlx-broken")


def main():
    os.makedirs(OUT, exist_ok=True)
    for f in os.listdir(OUT):
        os.remove(os.path.join(OUT, f))
    assert len({c[0] for c in CASES}) == len(CASES)
    for i, (name, ext, data, e) in enumerate(CASES, 1):
        base = f"{i:02d}-{name}"
        with open(os.path.join(OUT, f"{base}.{ext}"), "wb") as fh: fh.write(data)
        with open(os.path.join(OUT, f"{base}.expected.json"), "w") as fh:
            json.dump(e, fh, ensure_ascii=False, indent=1, sort_keys=True); fh.write("\n")
    print(len(CASES), "cases")

if __name__ == "__main__":
    main()
