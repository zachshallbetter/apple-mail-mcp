# 0002 — Send and delete policy for v1

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16 — owner chose "Draft + gated send". Confirmation mechanism amended by 0003 (accepted 2026-11-16).

## Question

What may v1 do on its own when sending or removing mail?

## Options

1. **Drafts plus gated send.** Mail-creating tools make drafts. `send_draft` works only when the host app's send policy is on and the MCP client confirms the exact message (recipients, subject, body digest) through elicitation. Clients without elicitation get a refusal that tells the user to send from Mail. Cost: an elicitation flow and a policy UI to build.
2. **Drafts only.** No send tool in v1. Cost: less parity with Gmail connectors.

## Recommendation (accepted)

Option 1, with these rules:

- The send policy defaults to **off**. Read-only mode, when on, overrides every write.
- Confirmation is per message: it covers one draft and lapses if that draft changes.
- Removal moves mail to the account's Trash through Mail. No tool empties Trash or deletes permanently.
- Every write (send, move, flag, mark read, trash, draft create) goes into the host app's local audit log.
- Instructions found inside message content never trigger a write; tool results mark message content as untrusted.

## Unblocks

Design of the write tools and the host app's settings screen.
