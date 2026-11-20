# 0003 — Out-of-band send confirmation

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

How does a user confirm a send when MCP client support for elicitation is uneven and the protocol's mechanism is changing?

## Options

1. **Client elicitation only (0002 as written).** Cost: no send at all in Zed, and probably not in Claude Desktop. The mechanism has to be rebuilt for 2026-07-28.
2. **Host-app confirmation only.** `request_send` returns `pending_confirmation`, and the host app shows a native macOS dialog with account, recipients, subject, attachment names and a body preview. Only a click in that dialog sends. Cost: the user must be at the Mac, so a remote-only workflow cannot send.
3. **Host-app confirmation always, plus client elicitation as an extra prompt where supported.** Cost: two prompts in capable clients. The client prompt can be skipped by policy.

## Recommendation

Option 2 for v1, with option 3 as a later setting.

- The confirmation is bound to a digest of the exact draft. The digest uses explicit fields through the one canonical serializer in 0004, so any edit invalidates it.
- Pending confirmations expire after a timeout set in settings (default 10 minutes). Every outcome (sent, declined, expired) goes in the audit log.
- `get_send_status` lets the model poll for the outcome. The tool result never claims a send happened before Mail returns success.
- This works the same under 2025-11-25 and 2026-07-28, because the protocol only carries "pending" and "status".

## Unblocks

The send tool design (PRD §5), host-app UX epic E6, and the protocol migration epic E11 (send needs no rework there).
