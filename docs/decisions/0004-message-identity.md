# 0004 — Canonical message, thread and mailbox identity

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

Which identifier does every tool, resource URI, index row and audit entry use for a message, a thread and a mailbox?

## Options

1. **Expose ROWID.** Fast, but the ID breaks on a rebuild or migration and leaks a private implementation detail.
2. **Expose the raw Message-ID.** Stable, but ambiguous when there are duplicates or none.
3. **An opaque, deterministic project ID derived from stable fields, resolved to ROWID or `libraryID` at call time.**

## Recommendation

Option 3.

- `msg_` + base32(SHA-256(canonical bytes))[0..26]. The canonical bytes are a length-prefixed UTF-8 encoding, in this fixed order, of:
  1. `"m1"` (scheme version)
  2. account identifier (Mail account UUID from the mailbox URL)
  3. normalized Message-ID (angle brackets removed, trimmed, case kept)
- The mailbox is **not** part of the ID, so a message keeps its ID when it moves. This keeps the audit log, saved references and send-confirmation digests (0003) valid across moves.
- If Message-ID is missing, field 3 becomes `"nomid:" + SHA-256 of the raw header block bytes as stored` (Date, From, To, Subject in that order, unfolded).
- When one ID matches copies in several mailboxes (Gmail "All Mail", Sent plus Inbox), the resolver returns typed `ambiguous` with the candidate `mbx_` IDs, unless the caller passes `mailbox_id`. Read tools may return any copy and say so; write tools require an unambiguous target.
- No time, randomness, ROWID or JSON serialization goes into the hash. One serializer function, with golden-vector tests, is the only producer.
- `thr_` IDs hash `"t1"`, the account ID and the root Message-ID of the conversation. They are resolved through `conversation_id` at call time.
- `mbx_` IDs hash `"b1"`, the account ID and the normalized mailbox URL.
- A resolver maps project ID (plus optional `mbx_` ID) → current ROWID / `libraryID` and fails with a typed `not_found` or `ambiguous` error. It never guesses.
- Changing a scheme needs a new version prefix and before/after equivalence evidence.

## Unblocks

Index schema (0005), every tool signature, resource URIs, the audit log, and the send-confirmation digest (0003).
