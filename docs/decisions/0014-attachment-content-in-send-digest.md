# 0014 — Attachment content in the send confirmation digest

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

Should the digest a send confirmation binds to (decisions 0003, 0004) cover attachment contents, not only names and sizes?

## Options

1. **Keep `d1`.** Costs: same-size swaps after confirmation would not be detected.
2. **New scheme `d2`: add a SHA-256 of each attachment's bytes, in attachment order, read with `O_NOFOLLOW` at prepare and checked again just before send.** Costs:
   - Hashing large attachments at prepare time.
   - A new scheme version.
   - Golden vectors computed independently, as for `d1`.
   - Confirmations are in memory only, so no stored data migrates.
3. **Copy attachments into a private staging directory at confirmation time and attach the copies.** Costs: disk use; more moving parts.

## Recommendation

Option 2. The digest change is identity-critical by the project rules, so it needs the owner's acceptance, plus before/after evidence that `d1` behaviour is unchanged for drafts without attachments.

## Unblocks

Closing security review finding 9.
