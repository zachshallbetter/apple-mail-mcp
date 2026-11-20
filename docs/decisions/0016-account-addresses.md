# 0016 — Where `list_accounts` gets each account's addresses

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

`list_accounts` returns every account with `email_addresses: []`. `MailIndexService.listAccounts` reads the index's `accounts` table, which holds only `id`, `name` and `kind`, because the Envelope Index records accounts only through mailbox URLs. Clients need the addresses to tell the user's own messages from other people's, and to pick a sender. Where should they come from?

## Options

1. **Ask Mail when `list_accounts` is called; store nothing.** The server merges the index's accounts with one AppleScript call that returns each account's ID and addresses. No schema change, and no addresses at rest. If Mail cannot be scripted (Automation denied or Mail not running), the list is returned with empty addresses and `server_status` already reports the permission. Costs: one Apple event per call, and Mail is launched if it is not running.
2. **Store addresses in the index.** Migration v3 adds an `account_addresses` table, expand-only, filled by the sync engine from the same AppleScript call. Costs: addresses held at rest in the index, plus a schema change that every later migration carries. The sync engine also gains a dependency on scripting Mail, which until now only reads files.
3. **Infer addresses from the Sent mailbox.** Take the From addresses of sent messages. Costs: wrong for aliases and for accounts with nothing sent yet, so it is a heuristic, not a source.

## Recommendation

Option 1: one source (Mail), no PII at rest, and no migration. Mail being reachable is already a condition for writes.

## Unblocks

`e9.account-addresses`. Correct own-address handling anywhere the server needs it (reply-all, the sender check, `find_awaiting_reply`).
