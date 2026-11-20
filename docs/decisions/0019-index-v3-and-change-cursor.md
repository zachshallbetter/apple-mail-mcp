# 0019 — Index v3: list, reply and urgency fields, and a change cursor

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17. Bit 2 represents replied and bit 8 forwarded; personal measurements omitted.

## Question

The capability review (2026-11-17, item 2) asks for searches Gmail and Outlook offer that our index can't answer: mailing-list mail, messages already replied to or forwarded, and mail Mail itself marks urgent. It also asks for a way for a client to learn what changed since it last looked. Both need data the index doesn't hold. What should it store, and how is "what changed" expressed?

## Options

1. **Migration v3, expand only, plus a change log.**
   - Add to `messages`: `list_id` (the `List-Id` value, normalized), `unsubscribe` (none, mailto, http, or one-click), `replied`, `forwarded` and `urgent` (0 or 1), and `change_seq` (integer).
   - A counter in `sync_state` raises `change_seq` on every insert or update. A `removals` table keeps the message ID and the sequence at which it left the index.
   - New operators: `list:`, `is:replied`, `is:forwarded`, `is:urgent`, `has:unsubscribe`.
   - New tool `list_changes(cursor?, limit)` returns `{cursor, changed: [summary], removed: [id]}`.
   - The cursor is opaque. It carries the sequence and an index epoch that changes when the index is rebuilt, so a stale cursor gets `cursor_expired` and the client starts over.
   - Existing rows get the new fields on the next full pass, which also advances every row's sequence once.
   - Removals older than 30 days are pruned. A cursor older than that gets `cursor_expired`.
2. **Columns only, no change log.** Adds the operators. Clients still poll by searching again with `newer_than:`, which misses flag and folder changes and removals.
3. **No schema change.** Read the signals from the Envelope Index at query time. This couples every search to Mail's private schema at query time, which the index exists to avoid (0005).

## Recommendation

Option 1. The cursor also gives the shim a cheap way to forward change notifications later.

## Unblocks

Item 2 of the review in full. It also feeds triage (item 7: list and urgency signals) and unsubscribe, which uses the `unsubscribe` field and is confirmed like a send because it acts outward.
