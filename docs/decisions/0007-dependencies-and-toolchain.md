# 0007 — Dependencies and toolchain

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

Which external code and tools does the project take on?

## Options for MIME

1. Adopt MimeFoundation after vetting it. Cost: an unknown maintenance record.
2. Write our own RFC 5322/2045–2049/2047/2231 parser with a charset table and a fuzz corpus. Cost: parser work, and correctness risk we have to own.
3. Use the text Mail already decoded. AppleScript `content` is slow and needs Mail running.

## Recommendation

- **MCP SDK:** swift-sdk pinned to an exact version and revision (`exact: "0.12.1"`), behind one `MCPSurface` module so a protocol migration (E11) touches one place.
- **Index:** GRDB.swift pinned `exact: "7.12.0"`. Spike S7 checks system FTS5; if it's missing, use GRDB's custom SQLite build.
- **MIME:** spike S8 compares option 1 and option 2 against a corpus of synthetic and public test messages (charsets, encoded-words, broken multipart, winmail.dat, nested message/rfc822). Pick by measured correctness and license.
- **HTML to text:** keep it inside our own module (or SwiftSoup, MIT, after vetting). Never render HTML. Never fetch remote content.
- **Format and lint:** `swift format` with the repo's `.swift-format`. No SwiftLint.
- **Tests:** Swift Testing for new tests; XCTest only where Xcode targets need it.
- **Language mode:** Swift 6 with complete strict concurrency for every target.
- **Pins:** each dependency is recorded in `.agents/project/formal-resources.json` with its revision. Updates go through Dependabot PRs, batched weekly.

## Unblocks

Package scaffolding (E3) and the formal-resources pin item.
