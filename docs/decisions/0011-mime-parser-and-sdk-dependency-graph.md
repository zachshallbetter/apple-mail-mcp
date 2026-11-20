# 0011 — In-house MIME reader; full swift-sdk dependency graph

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

Spikes S8 and S10 are done. What do they change in 0007?

## Options

1. **Our own MIME and `.emlx` reader** (RFC 5322, 2045–2049, 2047, 2231; charsets through Foundation/CoreFoundation). Cost: we own its correctness.
2. **Adopt MimeFoundation.** Cost: two known correctness defects, an unreleased single-maintainer upstream, and three crypto dependencies we don't use.

## Recommendation

- **MIME:** option 1.
  - It lives in a `MailParsing` module in `Packages/Core`, with no third-party dependency.
  - The S8 corpus becomes its conformance suite. Add public test corpora (license permitting) and fuzzing before 0.1.
  - The two cases that fail for both options define the required behavior. Case 12: ISO-8859-1-labelled Windows-1252 decodes as Windows-1252. Case 22: an invalid encoded-word is kept as literal text, never dropped.
- **SDK dependencies:** amend 0007's evidence line to list the full resolved graph. Only the `MCP` product links into our targets. Our build must never link the SDK's conformance products.
- **PRD §5 (also from S10):**
  - The untrusted marker goes inside `structuredContent` and in `_meta` on text and resource contents. `Resource.Annotations` can't carry it.
  - We implement output-schema validation, template matching, subscription tracking and log-level filtering ourselves in `MCPSurface`.

## Unblocks

E3 scaffolding (module list), and the PRD §5 marker wording.
