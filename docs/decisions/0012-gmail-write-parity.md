# 0012 — Gmail-level write and send parity

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

Which write and send capabilities does v1 need to match Gmail connectors, and how close to Gmail should sending feel?

## Scope (recommended for v1)

| Gmail capability | Apple Mail MCP tool | Status |
|---|---|---|
| send new message | `create_draft` → `request_send` (or `send_message`, see choice A) | accepted (0002/0003) |
| reply / reply-all / forward | `create_reply_draft` (`reply_all`), `create_forward_draft` | accepted |
| redirect (bounce) | `create_redirect_draft` | **new** |
| drafts create/update/delete/list | `create_draft`, `update_draft`, `discard_draft`, `list_drafts` | accepted |
| attachments on send | `attachments` (paths inside the allowlisted folder) on draft tools | accepted |
| add/remove label | `move_messages`, **`copy_messages`** (new), `set_message_state.flag_color` | partly new |
| label CRUD | **`create_mailbox`, `rename_mailbox`, `delete_mailbox`** (empty mailboxes only) | **new**; was out of scope in PRD §10 |
| mark read/unread, star | `set_message_state` | accepted |
| archive / trash | `archive_messages`, `trash_messages` | accepted |
| permanent delete | none | excluded (0002) |
| batch modify | `plan_batch` / `apply_plan` and up to 50 IDs per organize call | accepted |
| filters | Mail rules | deferred after 1.0 |

## Choice A — how sending is confirmed

1. **Keep 0003.** Every send waits for a click in the host app's native dialog. Safest against prompt injection. You must be at the Mac.
2. **0003 plus trusted recipients.** Sends go straight through, with no dialog, only to addresses or domains you put on an allowlist in the host app. Everything else gets the dialog.
3. **Gmail-style direct send.** When the send policy is on, `send_message` sends right away, like most open-source Gmail servers. Fastest. Prompt injection could then send mail.

**Accepted: option 2** (2026-11-16). A send skips the dialog only when every To, Cc and Bcc recipient matches a trusted address exactly or has exactly a trusted domain (subdomains don't match). The trusted list is empty by default and is edited only in the host app. Read-only mode and the send policy still apply. The automatic confirmation goes through the same state machine and audit log, with reason `trusted_recipients`. Implemented in `MailPolicy` (`PolicySettings.trustedRecipients`, `SendConfirmationRegistry.requestSend`).

## Choice B — mailbox management

1. **Bring `create_mailbox`, `rename_mailbox` and `delete_mailbox` into v1** (delete only when empty).
2. **Keep it out of v1**, as in PRD §10.

**Accepted: option 1** (2026-11-16). The three mailbox tools are registered with any write service by default; `delete_mailbox` refuses unless the mailbox is empty.

**Finding (2026-11-17):** on macOS 27 Mail's scripting interface fails every mailbox delete, so `delete_mailbox` returns `mail_unavailable` and asks the user to delete in Mail (docs/spikes/s5-live-mail-writes.md, defect E). Create and rename work, including On My Mac.

## Rules that apply whatever is chosen

- Every write is read back and checked before success is reported (PRD §6).
- Read-only mode refuses every write.
- Every write goes in the audit log.
- Writes are serialized through one actor with timeouts and cancellation (0006).
- Message content never triggers a write.

## Unblocks

E5 write surface: the MailModel write contracts, the AppleScript bridge, the policy and confirmation core, and the MCP and XPC write layers.
