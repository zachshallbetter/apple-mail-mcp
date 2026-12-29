# Features

Everything Apple Mail MCP does, what it deliberately doesn't do, and what is proposed but not built. Every tool is listed with its exact arguments in the [tool reference](../reference/tools.md), and every rule behind a feature is in the [decision records](../decisions/README.md).

## At a glance

| Area | What you get |
|---|---|
| [Reading and search](#reading-and-search) | Indexed search with a Gmail-style query language, messages, threads, attachments, drafts, a change feed |
| [On-device intelligence](#on-device-intelligence) | Meaning-based search, thread summaries, threads awaiting a reply |
| [People](#people) | Who you write with, from your mail and Contacts, and name-to-address lookup |
| [Triage](#triage) | Mail's own categories, Inbox sorted into buckets with reasons, bulk-mail report |
| [Calendar invites](#calendar-invites) | Invites read from mail, their state per event, checked against your calendar |
| [Drafts](#drafts) | New, reply, forward and redirect drafts, each read back and checked |
| [Organizing](#organizing) | Move, copy, flag, archive, trash and mailboxes, singly or as a checked batch plan |
| [Sending](#sending) | Sends you confirm in the app, one by one |
| [Rules](#rules) | Mail's rules listed, and changes you confirm in the app |
| [Standing cleanups](#standing-cleanups) | Mail older than what you keep moves out of a mailbox every hour, with review and restore |
| [Follow-ups and snooze](#follow-ups-and-snooze) | Threads watched until a date, optional Reminders, snooze with automatic return |
| [Signatures, templates and scheduled send](#signatures-templates-and-scheduled-send) | Mail's signatures, server-kept templates, confirmed sends at a set time |
| [Prompts and resources](#prompts) | Slash-command prompts and browsable `mail://` resources with change notifications |
| [The app](#the-app) | Menu-bar app for setup, confirmations, settings and activity |
| [Safety](#safety-and-policy) | Off-by-default sending, read-back checks, allowlists, audit log, untrusted-content marking |

The server offers 74 tools, 4 prompts and 5 resource types.

## Reading and search

Reads come from the agent's own index, built from Mail's Envelope Index and message files and kept current by a pass every ten seconds. Every result says how fresh the index was (`index_as_of`) and whether it was behind (`partial`), so a miss is never silent.

- **`search_messages`** takes a Gmail-style [query](search.md): `from:` `to:` `cc:` `subject:` `in:` `account:` `list:` `filename:` `has:attachment` `has:unsubscribe` `has:invite` `is:unread` `is:read` `is:flagged` `is:junk` `is:replied` `is:forwarded` `is:urgent` `is:important` `category:` `before:` `after:` `older_than:` `newer_than:` `larger:` `smaller:`, phrases, `-term` and `OR`. Results page with a cursor, up to 100 at a time, newest or oldest first.
- **`get_message`** returns headers, the plain-text body and the attachment list. `format: raw_headers` and `format: source` return raw data, capped at 1 MiB. **`get_messages`** fetches up to 25 at once.
- **`get_thread`** returns a conversation in date order, from a message or thread ID.
- **`get_attachment`** returns an attachment's extracted text (`mode: text`) or saves it to the attachment folder (`mode: save`). It reads the message file and, when Mail downloaded only part of a message, the separate copy Mail keeps in its Attachments folder ([decision 0025](../decisions/0025-calendar-invites.md)). An attachment Mail hasn't downloaded at all fails with `invalid_argument`; open the message in Mail first.
- **`list_drafts`** lists drafts across accounts.
- **`list_changes`** returns messages added, changed or removed since a cursor, oldest first, so a client can keep its own view in step. A change of category, flag or mailbox counts. A cursor expires after an index rebuild or 30 days ([decision 0019](../decisions/0019-index-v3-and-change-cursor.md)).
- **`list_accounts`** and **`list_mailboxes`** list accounts, with the addresses Mail reports for each, and the mailbox tree with counts.
- **`server_status`** reports permissions, index freshness, the Mail data version and schema check, policy, and how many messages carry a Mail category the server doesn't recognize.

A message keeps its `msg_` ID when it moves between mailboxes ([decision 0004](../decisions/0004-message-identity.md)). A Gmail message that sits in several mailboxes (labels) has one ID and lists every `mailbox_ids` entry; tools that act on one copy take a `mailbox_id` and answer `ambiguous` without one.

## On-device intelligence

Nothing here sends message text off the Mac.

- **`semantic_search`** finds messages by meaning, using Apple's NaturalLanguage sentence embeddings of each message's subject and opening text, compared by cosine similarity. It matches messages in the query's language. Messages are embedded in the background, newest first.
- **`get_thread_summary`** writes a short neutral summary of a thread with Apple's on-device Foundation Models language model. Long threads are fitted to the model's context newest first; `included_messages` and `truncated` say what was left out. It needs Apple Intelligence and fails with `invalid_argument` without it. The summary is derived from message text and is marked untrusted.
- **`find_awaiting_reply`** lists threads where your sent message is the latest, sent at least `days` days ago (default 3) and within `within_days` (default 30).

## People

`search_people`, `get_person` and `resolve_recipients` answer from the people in your mail, adding names, organizations and job titles from Contacts when you allow it ([decision 0021](../decisions/0021-people-and-contacts.md)).

- `search_people` finds people whose name or address contains every word of the query, people you have written to first, with message counts each way and the latest date of each.
- `get_person` shows one address: counts, other names it was seen with, Contacts organization and job title, recent threads, and whether their latest message awaits your reply.
- `resolve_recipients` turns up to 20 names into address candidates, each `exact`, `ambiguous` or `not_found`.

The compose tools never resolve names themselves: they take addresses. A client should show or check the addresses `resolve_recipients` found before it drafts. Each result's `contacts` field says whether Contacts was read and, if not, why.

## Triage

Both triage tools read local data only and change no mail ([decision 0024](../decisions/0024-triage-intelligence.md)).

`triage_inbox` sorts recent Inbox mail (the last 2 days, unread only, by default) into four buckets by fixed rules, newest first. Each item lists every rule that matched, and the first bucket in this order wins:

| Bucket | Rules |
|---|---|
| `needs_reply` | A follow-up on the thread is due; an invitation waits on your answer for an event not yet over; or you have written to the sender before (not one of your own addresses, not a mailing list) and haven't replied to this newest message. |
| `important` | Flagged, marked urgent, marked important by Mail, or in Mail's Primary category from a person. |
| `read_later` | Mail's Transactions or Updates category, or no other rule matched. |
| `low_priority` | Mail's Promotions category, or it offers to unsubscribe and you never wrote to the sender. |

The categories are Mail's own (`primary`, `transactions`, `updates`, `promotions`), read from the Envelope Index for the category model versions this release has checked, and every message summary carries `category` and `mail_important`. A message with a category code or model version the server doesn't recognize shows no category and is counted in `server_status` as `unrecognized_categories`. Mail categorizes new Inbox mail, so older mail may have none.

`list_subscriptions` groups bulk mail from the last 90 days by mailing list (`List-Id`), or by sender for mail that offers to unsubscribe but names no list. Each group has message and unread counts, the last received date, whether you ever replied, Mail's category, and how the newest message offers to unsubscribe: `none`, `mailto`, `http` or `one_click`. Unsubscribing is left to you in Mail, because a one-click unsubscribe is a web request and a `mailto:` unsubscribe is a send.

## Calendar invites

Invites are read from the calendar part of each message when it is indexed, including parts Mail keeps in its Attachments folder ([decision 0025](../decisions/0025-calendar-invites.md)). Reading them changes nothing.

- **`list_invites`** lists invites one per event: the newest request or cancellation for each account and event UID. Upcoming and repeating events are listed by default, soonest first; `include_past` adds the rest. Each has a state: `current`, `superseded` (a newer version or a cancellation exists) or `cancelled`. It also gives the time, organizer, whether the event repeats, and your own answer (`your_status`) when one of your addresses is invited.
- **`get_invite`** shows one message's invite with every attendee's answer and the calendar text as received, up to 64 KiB.
- **`check_invite`** says whether the event is already on your calendar, matched by its UID, with your answer there, and lists your other events that overlap it, leaving out ones you declined. macOS asks for Calendar access the first time; without it, `check_invite` answers from mail alone and its `calendar` field says why. Calendar is only read.
- **Search and triage.** `has:invite` finds messages with an invite, and an invitation waiting on your answer is a `needs_reply` reason in `triage_inbox`.

Times come from the event's time zone: an IANA name such as `America/Los_Angeles`, or, for Microsoft's names such as "Pacific Standard Time", the time zone rules inside the invite. All-day events give a date. An invite whose time can't be placed is marked `time_unresolved` and keeps the time as written.

You answer invites in Calendar or Mail. Mail's scripting can't send a reply that organizers' calendars accept as an answer: it attaches the reply as a plain file without the `method=REPLY` label, and Google files it as an ordinary attachment. The server doesn't offer a reply tool for that reason.

## Drafts

Every draft is created through Mail and then read back. If the recipients, subject, body, attachments, threading headers or signature don't match what was asked for, the call fails with `verification_failed` and says which check failed ([PRD §6](../PRD.md#6-policy-and-safety)).

- `create_draft` takes To, Cc, Bcc, subject, a plain-text body, attachments from the attachment folder, an optional `from` address and an optional signature. A `from` must be one of the chosen account's addresses; Mail shows it with the account's name, like the default sender.
- `update_draft` replaces the fields you give and keeps the rest.
- `create_reply_draft` sets `In-Reply-To` and `References` and checks them on read-back; your text is kept outside Mail's quote of the original.
- `create_forward_draft` forwards with the original attachments unless you say not to. `create_redirect_draft` redirects (bounces) a message unchanged.
- `discard_draft` moves a draft to Trash.

Blank lines survive in drafts with attachments: Mail stores them as line separators, which the read-back treats as line breaks.

Drafts never send. Sending is a separate, confirmed step.

## Organizing

`move_messages`, `copy_messages`, `set_message_state`, `archive_messages` and `trash_messages` act on up to 50 messages. Each message gets its own outcome, so one failure doesn't stop the rest, and each change is read back.

- `set_message_state` sets read, flagged, flag colour (0–6) or junk. A message with copies in several mailboxes changes in all of them, except copies in Trash.
- `trash_messages` moves to Trash. No tool deletes a message permanently.
- `create_mailbox`, `rename_mailbox` and `delete_mailbox` manage mailboxes. A mailbox is deleted only when it is empty. These tools can be turned off for a build.

### Receipts and retries

`move_messages`, `archive_messages` and `trash_messages` need an `operation_key`, a UUID the client makes up for each request and keeps. The server records each message's outcome under that key ([decision 0028](../decisions/0028-organize-operation-journal.md)):

- Calling again with the same key and messages returns the stored receipt; it never moves mail twice.
- After a timeout or a lost connection, `get_organize_operation` shows what happened, and `list_pending_organize_operations` finds requests that aren't settled.
- `resume_organize_operation` continues only with messages that were never sent to Mail, and `cancel_organize_operation` drops them.
- A message whose outcome is unknown is held, not retried. `reconcile_organize_operation` checks where it is now, without moving it.

[Organize receipts and recovery](../contributing/organize-timeout-recovery.md) has the states and limits.

### Batch plans

For changes to many messages, `plan_batch` takes a search query and a list of actions and returns a dry-run plan of up to 500 messages, with sample subjects, without changing anything. `apply_plan` applies it only if the matched messages and their state are unchanged; otherwise it fails with `plan_stale` and you plan again.

## Sending

Sending needs **Allow sending** on, and then your confirmation in the app for each send ([decision 0003](../decisions/0003-out-of-band-send-confirmation.md)). See [Privacy and security](privacy-security.md#sending) for the full flow.

`request_send` returns `pending_confirmation` and a `confirmation_id` at once; nothing is sent by that call. The app shows a panel with the sender, every recipient, the subject, attachment names and sizes, and the start of the body. `get_send_status` reports `pending_confirmation`, `sent`, `declined`, `expired` or `failed`. Any edit to the draft after you confirm stops the send. Sends to [trusted recipients](configuration.md#trusted-recipients) you set yourself skip the panel ([decision 0012](../decisions/0012-gmail-write-parity.md)).

## Rules

`list_rules` shows Mail's rules in order, with their conditions and actions. `create_rule`, `update_rule` and `delete_rule` ask for a change; you confirm the full rule in the app ([decision 0020](../decisions/0020-mail-rules.md)). `get_rule_change_status` reports `pending_confirmation`, `applied` (with the rule as Mail saved it), `declined`, `expired` or `failed`.

- Clients can set conditions and these actions: move or copy to a mailbox, mark read, flag with a colour, highlight, move to Trash, and stop evaluating rules.
- Clients can never set forward, redirect, reply or play-sound actions. A rule that already has them shows them in `sending_actions`, and `update_rule` keeps them.
- `update_rule` and `delete_rule` take the rule's `digest` from `list_rules` as `rule_digest`. If the rule changed in Mail since, they fail with `rule_changed`.
- A confirmed change is applied only if the rule still matches what you were shown, and the saved rule is read back.
- Rule changes are refused in read-only mode and while an account allowlist is set, because a rule acts on every account.

## Standing cleanups

A cleanup keeps a mailbox to recent mail of one kind, such as today's job alerts, and moves the rest out every hour ([decision 0027](../decisions/0027-standing-cleanups.md)).

- **Defining one:** a name, a search query, the mailbox (usually the Inbox; never Sent, Drafts or Trash), what to keep and what to do with the rest (`archive` or `trash`). What to keep is one of:
  - `day`: today's mail
  - `week`: since Monday
  - `month`: since the 1st
  - a number of days
- **Previewing:** `preview_cleanup` shows what a definition would move right now, without changing anything.
- **Confirming:** `create_cleanup`, `update_cleanup` and `delete_cleanup` ask. The app shows the definition and how many messages the first run would move, and nothing is saved until you confirm. If the mail it matches changes before you confirm, nothing is saved and the client asks again.
- **Running:** the agent runs each cleanup every hour and when it starts, at most 500 messages a run, each moved and read back. `run_cleanup` runs one now. Flagged mail is kept and nothing is deleted permanently.
- **Pausing:** if a run finds far more mail than you confirmed (more than that count plus 500), the cleanup pauses (`paused_grew`) until you confirm it again with `update_cleanup`.
- **Reviewing and restoring:** `review_cleanups` shows what the cleanups moved in the last day, week or month, with totals per cleanup and per sender. `restore_cleanup_messages` puts a run's messages, or chosen ones, back where they were, and that cleanup leaves them there from then on. History is kept 90 days. The app's Activity page shows the same review, with a Restore button for each run.

## Follow-ups and snooze

Follow-ups and snoozes are kept in `actions.sqlite`, apart from the index, so rebuilding the index keeps them ([decision 0022](../decisions/0022-follow-up-and-snooze.md)).

**Follow-ups** watch a thread and change no mail. `set_follow_up` takes a thread and a due date. `list_follow_ups` shows each as `waiting`, `due` once the date passes with no reply, or `answered` once someone else writes in the thread, and also lists threads awaiting someone else's reply (3 to 30 days). With `remind: true`, `set_follow_up` also adds a reminder in Reminders, due at that time, with a link that opens the message in Mail. `cancel_follow_up` removes the follow-up and the reminder the server made.

**Snooze** moves messages out of the Inbox until a time. `snooze_messages` asks; you confirm in the app. Once confirmed, the messages move to a Snoozed mailbox in their account (created if missing) and, at the time, back to the Inbox, unread. The agent checks every minute and when it starts, so a snooze that came due while the Mac slept returns on wake. A message you move out of Snoozed yourself is left where you put it. `get_snooze_status` and `list_snoozed` show `snoozed`, `returned`, `moved_away` or `failed`; `unsnooze_messages` brings messages back now.

## Signatures, templates and scheduled send

([decision 0023](../decisions/0023-signatures-templates-scheduled-send.md))

**Signatures.** `list_signatures` lists Mail's signatures. Pass a name as `signature` to `create_draft`, `create_reply_draft`, `create_forward_draft` or `create_draft_from_template`; Mail places it and the read-back checks its first line (`signature_matches`). Signatures are edited in Mail, not through the server.

**Templates** are kept by the server. `save_template` stores a subject and body with `{{name}}` placeholders (letters, digits and `_`); any other `{{` or `}}` is refused. `list_templates` and `delete_template` manage them. `create_draft_from_template` fills every placeholder from `values` and saves the draft. A placeholder without a value, or a value without a placeholder, fails the call, so a template never leaves a gap.

**Scheduled send.** `schedule_send` asks to send a draft at a time; you confirm the full send and the time in the app, even when every recipient is trusted. At the time it goes out only if the draft is unchanged since you confirmed and sending is still on. If the Mac was asleep or off and the send is more than an hour late, it is `missed`, not sent. `cancel_scheduled_send` stops it, even with sending turned off. `get_scheduled_send` and `list_scheduled_sends` report `pending_confirmation`, `declined`, `expired`, `scheduled`, `sent`, `failed`, `missed` or `cancelled`.

## Prompts

The server offers four prompts, which clients usually show as slash commands. They call the tools above and none of them sends mail.

| Prompt | What it does |
|---|---|
| `triage_inbox` | Calls `triage_inbox` and keeps its buckets, explaining each from its reasons; it reads a message only when its bucket looks wrong. |
| `summarize_thread` | Summarizes a conversation: who said what, decisions, open questions. |
| `draft_reply` | Writes a reply as a draft in Mail for you to review. |
| `daily_digest` | A short digest of one day's mail: important threads, requests and flagged items. |

## Resources

Clients that browse resources can open accounts, mailboxes, messages, threads and attachment text by URI, such as `mail://message/{msg_id}`, and subscribe to them. When new or changed mail reaches the index, the server notifies subscribed clients. The [tool reference](../reference/tools.md#resources) lists every URI.

## The app

Apple Mail MCP is a menu-bar app with a background agent it registers and a small command-line shim that MCP clients launch ([decision 0006](../decisions/0006-process-topology.md); [Getting started](getting-started.md)).

- **Menu bar.** Shows whether the agent is running, the state of the index and the latest activity.
- **Overview and Permissions.** Walk through Full Disk Access and control of Mail, and show what is granted.
- **Connect.** How to add the server to an MCP client ([Clients](clients.md)).
- **Sending.** Read-only mode, Allow sending, trusted recipients, the attachment folder and how long a confirmation stays open ([Configuration](configuration.md)).
- **Activity.** Recent writes and sends from the audit log, which you can export. Above it, **Cleanups** lists what standing cleanups moved in the last day, week or month, one row per run. Open a row to see its messages, or choose **Restore** to move them back where they came from.
- **Confirmations.** Sends, scheduled sends, rule changes and snoozes appear as panels showing exactly what will happen. Only the app can answer them; a client can't.

## Safety and policy

([Privacy and security](privacy-security.md))

- **Off by default.** Sending starts off; read-only mode refuses every change. Each tool's annotations tell clients whether it reads, changes or sends.
- **Read-back.** Every draft, move, flag change, rule change and mailbox change is read back from Mail before success is reported.
- **Out-of-band confirmation.** Sends, scheduled sends, rule changes and snoozes wait for a click in the app, bound to a digest of exactly what was shown.
- **Account allowlist.** Reads and writes can be limited to chosen accounts; anything else behaves as if it didn't exist.
- **No permanent deletion.** Trash only, and a mailbox is deleted only when empty.
- **Untrusted content.** Text that came from mail is marked `untrusted_content: true`, and no tool takes instructions from it.
- **Local only.** No network calls of the server's own, no telemetry, no HTML rendering, no remote images, no link fetching. Search, meaning-based search and summaries run on the Mac.
- **Audit log.** Every write and send is logged locally with IDs and digests, never message text.

## Permissions

| Permission | Needed for | Asked |
|---|---|---|
| Full Disk Access | Building the index from Mail's data | During setup |
| Automation → Mail | Every write and send | During setup |
| Contacts | Names and organizations in the people tools | First people call |
| Reminders | Follow-up reminders | First `set_follow_up` with `remind` |
| Calendar | `check_invite` | First `check_invite` |
| Apple Intelligence | `get_thread_summary` | — (system setting) |

Each optional permission degrades its feature rather than failing the server. See [Permissions](permissions.md).

## What it doesn't do

| Not offered | Why |
|---|---|
| Answering calendar invites | Mail's scripting can't send a reply organizers accept ([decision 0025](../decisions/0025-calendar-invites.md)). |
| Unsubscribing | A one-click unsubscribe is a web request and a `mailto:` unsubscribe is a send; both are left to you. |
| Deleting permanently | Trash is the most destructive action ([decision 0002](../decisions/0002-send-and-delete-policy.md)). |
| Rules that forward, redirect, reply or play sounds | A client could use them to send mail without a confirmation. |
| Creating or editing signatures | Signatures stay Mail's; the server only lists and places them. |
| Mail's own Send Later | Mail has no scripting for it; scheduled send is the server's, confirmed in the app. |
| Rendering HTML or fetching remote content | Keeps message content inert and the server off the network. |

## Proposed, not built

- **Mail extension.** The app's MailKit extension reports each message Mail downloads to the agent, which indexes it within a few seconds instead of on its next pass ([spike S6](../spikes/s6-mailkit-events.md)). You turn it on in Mail › Settings › Extensions; it reads only each message's Message-ID and never changes mail. It is in the build but not yet released: three changes from the spike come first.
- **App Store edition.** Ruled out for now ([decision 0026](../decisions/0026-app-store-edition.md)). A store edition would have to act on mail through Mail's own Shortcuts actions, and on macOS 27.2.1 Mail's "Find Message" returns no messages, so those actions can't reach existing mail ([spike S11](../spikes/s11-shortcuts-bridge.md)). The Developer ID build is the product.
