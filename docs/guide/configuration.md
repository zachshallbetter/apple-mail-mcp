# Configuration

The server's policy lives in one file, `settings.json`, in the agent's support folder. The app's **Sending** page edits most of it. Without the file, every setting takes its default.

## Where the files are

The agent keeps everything in one owner-only folder named after the app's bundle identifier (`APP_PREFIX` in `Config/Identifiers.xcconfig`, or your `Config/Local.xcconfig`):

```text
~/Library/Application Support/<APP_PREFIX>/
```

Settings › General › **Show in Finder** in the app opens it. It holds:

| File | Contents |
|---|---|
| `settings.json` | The policy described below |
| `index.sqlite` (with `-wal` and `-shm`) | The search index built from Mail's data. Safe to delete while the agent is off: it is rebuilt. |
| `actions.sqlite` (with `-wal` and `-shm`) | Follow-ups, snoozes, templates and scheduled sends. Kept apart from the index so a rebuild keeps them. |
| `audit.log`, `audit.log.1` … `audit.log.20` | The [audit log](privacy-security.md#audit-log) |

The folder is 0700 and every file in it 0600. Direct mode (development only) uses `~/Library/Application Support/Apple Mail MCP/` instead.

## settings.json

```json
{
  "readOnly": false,
  "sendEnabled": true,
  "trustedRecipients": ["me@example.com", "example.org"],
  "accountAllowlist": ["<account id>"],
  "attachmentFolder": "/Users/you/Downloads/Apple Mail MCP",
  "confirmationTimeout": 600
}
```

Every key is optional. A missing key takes its default.

| Key | Type | Default | In the app | Meaning |
|---|---|---|---|---|
| `readOnly` | boolean | `false` | Sending › **Read only** | Refuses every change and every send, and saving attachments. Overrides every other setting. |
| `sendEnabled` | boolean | `false` | Sending › **Allow sending** | Lets `request_send` and `schedule_send` ask you to confirm a send. While off they fail with `policy_denied`. |
| `trustedRecipients` | array of strings | `[]` | Sending › Trusted recipients | Addresses (`alice@example.com`) and domains (`example.com`). A send skips the confirmation panel only when every To, Cc and Bcc recipient matches. |
| `accountAllowlist` | array of account IDs, or absent | absent (all accounts) | — | Limits reads and writes to these accounts. An empty list allows none. |
| `attachmentFolder` | absolute path | `~/Downloads/Apple Mail MCP` | Sending › **Attachments from** | The only folder drafts may attach files from and `get_attachment` may save into. |
| `confirmationTimeout` | seconds | `600` | Sending › **Confirmation stays open for** | How long a confirmation panel waits for you. More than 0, at most 86400 (one day). The app offers 5 minutes, 10 minutes, 30 minutes, 1 hour and 1 day. |

### Trusted recipients

Entries are lower case with no spaces: either a full address (`a@b.c`) or a domain (`b.c`). A domain matches only addresses at exactly that domain; `example.com` does not match `mail.example.com`. A send needs at least one recipient, and all of them must be trusted, to skip the panel ([decision 0012](../decisions/0012-gmail-write-parity.md)).

Trusted recipients never skip the panel for a scheduled send: you confirm every scheduled send and its time.

### Account allowlist

Account IDs are the `id` values `list_accounts` returns (Mail's own account identifiers). While an allowlist is set:

- `list_accounts`, mailbox lists, search, semantic search, drafts and awaiting-reply leave out other accounts.
- A message, mailbox, thread or attachment of another account behaves exactly like an unknown ID (`not_found`).
- Writes that touch another account, or that can't say which account they touch, fail with `policy_denied`.
- Rule changes are refused, because a Mail rule applies to every account.

The app has no control for the allowlist yet; edit `settings.json` by hand.

### Attachment folder

`attachmentFolder` must be an absolute path with no `..` part. Drafts can attach only regular files inside it, checked after resolving symlinks, given as absolute paths. Saved attachments get sanitized names and the `com.apple.quarantine` attribute, so Gatekeeper checks them before they open. Saving is refused in read-only mode.

## How changes take effect

The agent reads `settings.json` when it starts and watches its folder. When the file changes, the agent exits and macOS starts it again on the next request, with the new settings. The app writes the file atomically, so edits from the **Sending** page apply within a moment.

If you edit the file by hand:

- Keep it owned by you and not writable by group or others (`chmod 600`). The agent refuses to start with a file that is.
- Keep it valid. A value of the wrong type, a bad trusted recipient, a relative attachment folder or an out-of-range timeout makes the agent refuse to start, and the app's **Sending** page says why: "settings.json can't be used, so the agent won't start".

## Defaults at a glance

Out of the box the server can read every account, create drafts, organize mail, manage mailboxes and change Mail's rules (each rule change confirmed in the app), but it cannot send. Turn on **Read only** for a server that changes nothing, or set an account allowlist to keep it to some accounts.
