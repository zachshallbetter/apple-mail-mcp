# Apple Mail MCP — Product Requirements

**Status:** proposed, 2026-11-16. Canonical once the owner accepts it. Intent: `.agents/project/intent.md`. Decisions: `docs/decisions/`.

## 1. Problem

Hosted connectors give Gmail users AI access to their mail. Apple Mail users have no API. The roughly eight open-source Apple Mail MCP servers available today (survey, 2026-11-16) fall into two camps, and both disappoint:

- **AppleScript servers:** slow (1–2 s per message on large mailboxes) and broken compose on macOS 15+.
- **SQLite readers:** fast but read-only, and they fail silently without Full Disk Access.

None of them owns its macOS permissions, verifies what it wrote, or keeps one slow call from blocking the rest.

## 2. Users

- **Primary:** someone on macOS 26+ using Apple Mail with one or more accounts (iCloud, Gmail, Exchange, IMAP), driving an MCP client such as Claude Desktop, Claude Code, Cursor, VS Code or Zed.
- **Secondary:** developers building agents on top of local mail.

## 3. Differentiators (each must be demonstrable with evidence before v1)

1. **Signed native app owns permissions.** A guided permission check replaces silent failures. No grants go to the terminal or the client.
2. **Fast and writable.** Indexed reads with full-body search, and writes only through Mail.
3. **Verified writes.** Every draft and every change is read back and checked before the tool reports success.
4. **Out-of-band send confirmation.** A native dialog the model cannot answer (0003).
5. **Non-blocking and honest.** Calls run in parallel and can be cancelled. Results carry `partial` and `index_as_of` instead of silent misses.
6. **Thread-aware features.** Real threads, awaiting-reply detection, batch plans with dry run, attachment text extraction, and on-device summaries.

## 4. Scope by release

| Release | Contents |
|---|---|
| 0.1 (read-only preview) | accounts, mailboxes, search (metadata and body), message, thread, attachments (metadata and text), status/doctor |
| 0.2 | drafts (create, update, reply, forward) with read-back checks; organize (move, flag, read, archive, trash); batch plans |
| 0.3 | gated send (0002/0003); audit log viewer; resources and prompts |
| 0.4 | live updates (E7); on-device intelligence (E8) |
| 1.0 | qualified on macOS 26 and 27; signed, notarized and distributed (DMG, tap, `.mcpb`) |

## 5. MCP surface (target spec 2025-11-25; 2026-07-28 via E11)

Every ID is a project ID (0004). A message ID stays the same when the message moves. Tools that act on a message accept an optional `mailbox_id`; write tools refuse with `ambiguous` when copies exist in several mailboxes and none is given.

Every tool declares `readOnlyHint`, `destructiveHint`, `idempotentHint` and `openWorldHint=false`, plus an `outputSchema`.

Message content in results sits in fields marked `untrusted_content: true`, both inside `structuredContent` and in `_meta` on text and resource contents (S10; 0011).

### Read (`readOnlyHint: true`)

| Tool | Purpose | Key parameters |
|---|---|---|
| `list_accounts` | accounts Mail holds, after the allowlist, with each account's addresses as Mail reports them (decision 0016) | — |
| `list_mailboxes` | mailbox tree with counts | `account_id?` |
| `search_messages` | indexed search | `query` (Gmail-style: `from:` `to:` `cc:` `subject:` `has:attachment` `filename:` `is:unread` `is:read` `is:flagged` `is:junk` `in:` `account:` `before:` `after:` `older_than:` `newer_than:` `larger:` `smaller:` `list:` `is:replied` `is:forwarded` `is:urgent` `has:unsubscribe` `category:` `is:important` `has:invite` `"phrase"` `-term` `OR`), structured filters, `limit ≤ 100`, `cursor`, `sort` |
| `get_message` | headers, text body, attachment list | `id`, `format: text\|raw_headers\|source` (source is size-capped) |
| `get_messages` | batch fetch | `ids ≤ 25` |
| `get_thread` | ordered conversation | `id` (message or thread) |
| `get_attachment` | metadata, extracted text, or save | `message_id`, `index`, `mode: text\|save` (save goes only to the allowlisted directory) |
| `list_drafts` | drafts across accounts | `account_id?` |
| `find_awaiting_reply` | sent threads with no reply after N days | `days`, `within_days`, `account_id?`, `limit` (shipped ahead of 0.4) |
| `list_changes` | messages added, changed or removed since a cursor, oldest first; `cursor_expired` after a rebuild or 30 days (decision 0019) | `cursor?`, `limit ≤ 500` |
| `semantic_search` | messages closest in meaning to a query (on-device NaturalLanguage sentence embeddings of subject and snippet; scored by cosine similarity; same-language matches; messages are embedded in the background, newest first) | `query`, `account_id?`, `limit ≤ 50` (shipped ahead of 0.4) |
| `get_thread_summary` | neutral summary of a thread written by Apple's on-device language model (no message text leaves the Mac; newest messages first until the model's context is full; reports `included_messages`, `truncated`; the summary is untrusted content; fails with `invalid_argument` when the model is unavailable) | `id` (thread) (shipped ahead of 0.4) |
| `search_people` | people in the user's mail and Contacts matching every word, people the user writes to first; counts each way and latest dates; `contacts` reports whether Contacts was read (decision 0021) | `query`, `limit ≤ 50` |
| `get_person` | one address: counts, other names seen, Contacts organization and job title, recent threads, whether their latest thread awaits the user's reply | `email` |
| `resolve_recipients` | address candidates per name, `exact`, `ambiguous` or `not_found`; compose tools never resolve names | `names ≤ 20` |
| `server_status` | permissions, index freshness, schema adapter, versions, policy, messages with a Mail category the server doesn't recognize | — |

### Organize (`destructiveHint: false` unless stated)

| Tool | Purpose |
|---|---|
| `move_messages` | move up to 50 IDs to a mailbox |
| `set_message_state` | read, flagged, flag color, junk; applies to every copy of a message outside Trash |
| `archive_messages` | the account's archive mailbox |
| `trash_messages` | to Trash (`destructiveHint: true`); never deletes permanently |
| `get_organize_operation` / `list_pending_organize_operations` | stored receipts for move, archive and trash, by the required `operation_key`; unsettled requests (decision 0028) |
| `resume_organize_operation` / `cancel_organize_operation` | continue or drop only the messages never sent to Mail |
| `reconcile_organize_operation` | read where an uncertain message is now and update its receipt; never moves mail |
| `plan_batch` / `apply_plan` | build a dry-run plan from a query and a set of actions; apply only if the snapshot still matches |

### Compose (drafts)

| Tool | Purpose |
|---|---|
| `create_draft` | to, cc, bcc, subject, plain-text body, attachments from the allowlisted directory |
| `update_draft` | replace fields of an existing draft |
| `create_reply_draft` | reply or reply-all with correct `In-Reply-To` and `References` |
| `create_forward_draft` | forward with the original attachments |
| `discard_draft` | moves the draft to Trash |

Write-parity additions accepted in 0012: `copy_messages`, `create_redirect_draft`, and `create_mailbox` / `rename_mailbox` / `delete_mailbox` (delete only when empty). Contracts: `MailModel.MailWriteService`.

### Send (0002, 0003; sends to trusted recipients skip the dialog, 0012 choice A)

| Tool | Purpose |
|---|---|
| `request_send` | `draft_id` → `pending_confirmation` + `confirmation_id`; refused while the send policy is off |
| `get_send_status` | `pending \| sent \| declined \| expired \| failed` |

### Rules (0020; changes confirmed in the host app like sends, 0018)

| Tool | Purpose |
|---|---|
| `list_rules` | Mail's rules with conditions, client-settable actions, `sending_actions` (forward, redirect, reply or sound set in Mail) and a `rule_digest` |
| `create_rule` | a rule with conditions and actions: move, copy, mark read, flag with colour, highlight, move to Trash, stop evaluating; → `pending_confirmation` + `confirmation_id` |
| `update_rule` | replace a rule by `name` and `rule_digest`; sending actions set in Mail stay; `rule_changed` when the rule differs from the digest |
| `delete_rule` | delete a rule by `name` and `rule_digest` |
| `get_rule_change_status` | `pending_confirmation \| applied \| declined \| expired \| failed` |

The three change tools carry `destructiveHint: true`: a rule can move matching mail to Trash. Clients can never set forward, redirect, reply or sound. Changes are refused in read-only mode and while an account allowlist is set (a rule acts on every account). A confirmed change is applied only if the rule still matches what was shown, and the saved rule is read back.

### Follow-up and snooze (0022; snoozes confirmed in the host app, 0018)

| Tool | Purpose |
|---|---|
| `set_follow_up` | watch a thread until `due`; with `remind`, also a reminder in Reminders linking to the message; changes no mail |
| `list_follow_ups` | follow-ups with state `waiting \| due \| answered`, and threads awaiting a reply (3 to 30 days) |
| `cancel_follow_up` | remove a follow-up and the reminder the server made |
| `snooze_messages` | `ids ≤ 50`, `until` → `pending_confirmation` + `confirmation_id`; once confirmed, to a Snoozed mailbox and back to the Inbox, unread, at `until` |
| `get_snooze_status` | `pending_confirmation \| applied \| declined \| expired \| failed`, with each message's outcome |
| `list_snoozed` | snoozed messages: `snoozed \| returned \| moved_away \| failed` |
| `unsnooze_messages` | back to the Inbox now |

Follow-ups and snoozes are kept in `actions.sqlite` beside the index, so rebuilding the index keeps them. The agent checks for due snoozes every minute and on start, so one that came due during sleep returns on wake. A message moved out of Snoozed before its time is left where it is.

### Signatures, templates and scheduled send (0023; scheduled sends confirmed when scheduled, 0018)

| Tool | Purpose |
|---|---|
| `list_signatures` | Mail's signatures, name and text (untrusted) |
| `list_templates` / `save_template` / `delete_template` | templates kept by the server; `{{name}}` placeholders; any other `{{` or `}}` is refused |
| `create_draft_from_template` | fills every placeholder from `values` and creates the draft; a missing or unused value fails the call |
| `schedule_send` | `draft_id`, `at` → `pending_confirmation`; the user confirms the full send and time in the app, trusted recipients included; requires the send policy |
| `get_scheduled_send` / `list_scheduled_sends` | `pending_confirmation \| declined \| expired \| scheduled \| sent \| failed \| missed \| cancelled` |
| `cancel_scheduled_send` | stops a send before it goes out, even with sending off |

`create_draft`, `create_reply_draft` and `create_forward_draft` take an optional `signature`; Mail places it and the read-back must show its first line (`signature_matches`). At its time a scheduled send goes out only if the draft still has the d2 digest the user confirmed and the send policy is on; one more than an hour late is `missed`. Templates and scheduled sends live in `actions.sqlite`.

### Triage (0024; reads local data only, changes no mail)

| Tool | Purpose |
|---|---|
| `triage_inbox` | Inbox mail, newest first (unread only unless `include_read`), each in `needs_reply \| important \| read_later \| low_priority` with every reason that matched |
| `list_subscriptions` | bulk mail grouped by `List-Id`, or by sender when it offers to unsubscribe with no list: counts, unread, last received, ever replied, unsubscribe kind (`none \| mailto \| http \| one_click`), category |

Message summaries carry Mail's `category` (`primary \| transactions \| updates \| promotions`), read from the Envelope Index for category model versions 2 and 3 only, and `mail_important`. Any other code or version shows no category and is counted in `server_status`. Bucket rules, in precedence order:
- **needs_reply:** a follow-up is due, or the user has written to the sender (not one of the user's addresses, not a list) and hasn't replied to this newest message.
- **important:** flagged, urgent, marked important by Mail, or Primary from a person.
- **read_later:** Transactions or Updates, or no rule matched.
- **low_priority:** Promotions, or it offers to unsubscribe and the user never wrote to the sender.

Unsubscribing is left to the user: a one-click unsubscribe is a web request and a `mailto:` unsubscribe is a send.

### Standing cleanups (0027; each definition confirmed in the host app, 0018)

| Tool | Purpose |
|---|---|
| `list_cleanups` | cleanups with definition, state (`active \| paused_grew`), confirmed count and last run |
| `preview_cleanup` | what a definition would move now: cutoff, count, up to 10 samples; changes nothing |
| `create_cleanup` / `update_cleanup` / `delete_cleanup` | ask; the user confirms the definition and the first run's count in the app; `get_cleanup_change_status` reports `pending_confirmation \| applied \| declined \| expired \| failed` |
| `run_cleanup` | runs a confirmed cleanup now (at most 500 messages) |
| `review_cleanups` | what moved in the last `day`, `week` or `month`, with totals per cleanup and sender |
| `restore_cleanup_messages` | moves a run's messages, or listed ones, back where they came from |

A cleanup is a name, a query, a mailbox (not Sent, Drafts or Trash), what to keep (`day`: today's, `week`: since Monday, `month`: since the 1st, or a number of days, in the Mac's time zone) and an action (`archive \| trash`). The agent runs each active cleanup hourly and on start through the archive and trash paths, so each message is gated, moved and read back. Flagged mail is kept, and nothing is deleted permanently. A confirmed change is saved only if the definition still matches what was shown. A run that finds more than the confirmed count plus 500 pauses the cleanup (`paused_grew`) until it is confirmed again. Cleanups and 90 days of run history (message IDs, from and to mailbox, restored) live in `actions.sqlite`. A cleanup never moves a message it moved and the user restored; restored moves are kept past the 90 days for that reason.

The host app's Activity page shows the same review by day, week or month, one row per run with a Restore button. It asks the agent over the confirmation channel, which admits only the signed app (0017), and the agent answers through its write service, so policy, the account allowlist and the audit log apply as they do to a client.

### Calendar invites (0025; Calendar asked for on first use, 0018)

| Tool | Purpose |
|---|---|
| `list_invites` | invites in mail, one per event (the newest request or cancellation per account and UID), upcoming and repeating by default; state `current \| superseded \| cancelled`, time, organizer, the user's own answer |
| `get_invite` | one message's invite: event, attendees and their answers, calendar text as received (up to 64 KiB) |
| `check_invite` | whether the event is on the user's calendar (by UID) with the user's answer there, and overlapping events (declined ones left out); without Calendar access, `calendar` says why |

Invites are read from each message's calendar part at indexing time, including parts Mail keeps in its Attachments folder beside a partial message file, which `get_attachment` now reads too. Times are resolved from IANA zone names, then from the invite's own VTIMEZONE rules; an invite whose time can't be placed is marked `time_unresolved` and keeps the time as written. A current request waiting on the user's answer for an event not yet over is an `invite` reason in `triage_inbox`, which puts it in `needs_reply`. The user answers invites in Calendar or Mail: a reply sent through Mail's scripting carries `text/calendar` without `method=REPLY`, and Google files it as an ordinary attachment (NR-imip-reply-content-type).

### Resources

- `mail://accounts`
- `mail://mailbox/{mbx_id}`
- `mail://message/{msg_id}`
- `mail://thread/{thr_id}`
- `mail://message/{msg_id}/attachment/{n}`

### Prompts

- `triage_inbox`
- `summarize_thread`
- `draft_reply`
- `daily_digest`

## 6. Policy and safety

- **Defaults:** read-only **off**, send policy **off**, account allowlist = all, recipient allowlist = none (for tests: test domains only).
- **Writes:** only through Mail's AppleScript interface. Nothing writes to Mail's files.
- **Read-back checks:** every write re-reads its target and checks it before reporting success:
  - for drafts: recipients, subject, body digest, threading headers
  - for moves: the mailbox
  - for state changes: the flags
- **Account allowlist:** applies to every read as well as every write. A message, mailbox, thread or attachment of an account outside the list behaves exactly like an unknown ID (`not_found`), and lists, search, semantic search, drafts and awaiting-reply never include it.
- **Send dialog:** shows From, To, Cc and Bcc separately, the subject, attachment names with sizes and the first 500 characters of the body, all stripped of control, format and line-separator characters and cut to length. A declined draft cannot be put to the user again for 10 minutes unless it changes. Recipients and names with such characters, commas or angle brackets are refused, and a `from` must be an address of the chosen account.
- **Audit log:** every write and send goes into a local log (in the host app, exportable), kept to 10 MiB per file and 20 files. Message bodies are never logged, only IDs and digests.
- **Local files:** the support directory is owner-only (0700), the index and audit log are 0600, and a `settings.json` that group or others can write is refused at start.
- **Content handling:**
  - HTML is never rendered.
  - Links and remote images are never fetched.
  - Attachments are saved only under `~/Downloads/Apple Mail MCP/`, with sanitized names (no control, bidirectional or format characters), the `com.apple.quarantine` attribute set, partial files removed, and never while read-only mode is on.
- **Prompt injection:** content is untrusted. No tool takes instructions from content. Sends need out-of-band confirmation.
- **Privacy:** no network calls of its own, no telemetry. Logs are redacted.

## 7. Non-functional targets (to be measured in E9; targets, not claims)

All measured on Apple silicon with a synthetic 250k-message corpus.

| Metric | Target |
|---|---|
| `search_messages` | p95 ≤ 100 ms |
| `get_message` | p95 ≤ 50 ms (indexed) |
| `get_thread` (50 messages) | p95 ≤ 150 ms |
| Index freshness after Mail commits | ≤ 5 s (E7) |
| Initial index | ≥ 2,000 messages/s, resumable |
| Write calls | bounded timeout (default 30 s) and cancellable |
| Shim memory | ≤ 30 MB |
| Agent memory, idle | ≤ 150 MB |

## 8. Permissions matrix

| Permission | Holder | Enables | Without it |
|---|---|---|---|
| Full Disk Access | agent | index from Envelope Index and `.emlx` | degraded: AppleScript-only reads, no body search, `server_status` explains |
| Automation → Mail | agent | all writes; fallback reads | read-only from the index |
| Contacts (optional; asked on the first people call, decisions 0018 and 0021) | agent, attributed to the app | names, organizations and job titles in the people tools | people tools answer from mail; `contacts` says why |
| Reminders (optional; asked on the first `set_follow_up` with `remind`, decisions 0018 and 0022; Reminders checks it for the agent's Apple events) | agent, attributed to the app | follow-up reminders | `set_follow_up` with `remind` fails with `permission_missing: reminders`; follow-ups without it work |
| Calendar (optional; asked on the first `check_invite`, decisions 0018 and 0025) | agent, attributed to the app | checking invites against the user's events | `check_invite` answers from mail alone; `calendar` says why |
| Apple Intelligence available | — | thread summaries (E8); triage uses Mail's own categories and needs none | features hidden |
| none | shim | — | — |

## 9. Platforms

- macOS 26 and later on Apple silicon.
- Intel: best effort, not qualified.
- Mail data V-directory detected at runtime (currently `V10` on macOS 27.2.1).

## 10. Out of scope

See intent non-goals. Also out of v1:

- rules editing
- signatures editing
- snooze
- unsubscribe
- scheduled send
- calendar invite actions (all candidates for after 1.0)
