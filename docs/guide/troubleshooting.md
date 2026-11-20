# Troubleshooting

Start with two checks: the app's **Overview** page, and `server_status` from your client. Between them they show whether the agent is on, which permissions are granted, whether Mail's data format is supported and how far the index has got.

## The agent won't turn on

| The app shows | Do this |
|---|---|
| Agent: **Waiting for approval in Login Items** | Open System Settings › General › Login Items & Extensions and allow Apple Mail MCP under "Allow in the Background". |
| Agent: **Not found in the app** | The app bundle is incomplete or was built without the agent. Rebuild with the `AppleMailMCP` scheme, which embeds the agent. |
| "settings.json can't be used, so the agent won't start: …" on the **Sending** page | Fix or remove `settings.json`; the message says what is wrong. See [Configuration](configuration.md#how-changes-take-effect). |

The agent also refuses to start if `settings.json` is writable by group or others. Run `chmod 600` on it.

## The client can't connect, or every tool fails

- **Is the agent on?** The shim only relays; with the agent off, calls fail. Turn it on from the app.
- **Is the path right?** Copy it from the app's **Connect a Client** page. The path has spaces, so quote it.
- **Do the builds match?** The agent accepts only a shim signed by the same team, with the expected identifier and the same kind of certificate. A Debug app with a Release shim, or a shim from an app built with a different `APP_PREFIX` or team, is refused. Use the shim inside the app you are running.
- **Read the shim's log.** The shim writes diagnostics to standard error, prefixed `apple-mail-mcp:`. Most clients keep a server's standard error in their MCP logs. A healthy start logs "relaying MCP to the agent at …".

## Searches return nothing or too little

- Check `server_status`: if `full_disk_access` is not `granted`, the agent can't read Mail's data. See [Permissions](permissions.md#full-disk-access).
- `partial: true` on a result means the index was still catching up. The first index of a large mailbox takes a while; `indexed_messages` in `server_status` shows progress.
- An account allowlist hides other accounts completely. Check `accountAllowlist` in `settings.json`.
- Check the query: words match whole words, and `in:` and `account:` need an exact mailbox path or account name. See [Search syntax](search.md).
- `quarantined_messages` in `server_status` counts messages the index couldn't read. They are left out of results.

## `schema_unsupported`

`server_status` shows `schema_supported: false`. Mail's Envelope Index has a layout this version doesn't recognize, usually after a macOS update. The agent stops reading Mail's data rather than guess at it. Update Apple Mail MCP; if no release supports your macOS yet, open an issue with the `schema_fingerprint` and `mail_data_version` from `server_status` (and nothing from your mail).

## Writes fail

| Error | Cause and fix |
|---|---|
| `permission_missing` with `automation_mail` | The agent may not control Mail. Use **Ask Now** on the Overview page, or System Settings › Privacy & Security › Automation. |
| `mail_unavailable` | Mail isn't running or refused the script. Open Mail and try again. |
| `timeout` | Mail didn't answer in time, often while it is busy syncing a large account. Wait and retry. |
| `verification_failed` | Mail made the change but the read-back didn't confirm it. Look at the draft or message in Mail before retrying, since the change may be partly applied. |
| `policy_denied` | Read-only mode, sending off, an account outside the allowlist or a file outside the attachment folder. The message names the rule. |
| `ambiguous` | The message has copies in several mailboxes. Pass `mailbox_id` (one of `candidate_mailbox_ids`). |

## The confirmation panel didn't appear

- The panel comes from the app. If the app isn't running, the agent opens it; if it still can't reach the app, the confirmation expires. Keep **Open Apple Mail MCP at login** on in Settings.
- The panel floats above other windows, but it closes unanswered when the confirmation timeout runs out (10 minutes by default). Check `get_send_status`: `expired` means it timed out.
- If every recipient is trusted, there is no panel: the send goes out directly.
- A draft you declined can't be asked about again for 10 minutes unless it changes.

## `get_thread_summary` fails

It needs Apple's on-device language model. Turn on Apple Intelligence in System Settings and let the model finish downloading. Until then it fails with `invalid_argument`.

## `get_attachment` says the content is not in Mail's file

The server reads attachments from Mail's message files. Mail downloads some attachments only on demand and keeps others in a separate file beside a partially downloaded message; neither can be read yet. Open the message in Mail to download it, and try again.

## The people tools ignore Contacts

Their `contacts` field says why: `denied` means you declined access. Allow Apple Mail MCP in System Settings › Privacy & Security › Contacts.

## Rebuilding the index

If the index seems wrong, rebuild it:

1. Turn the agent off (app Settings › General, or the Overview page).
2. In the support folder (Settings › General › **Show in Finder**), delete `index.sqlite`, `index.sqlite-wal` and `index.sqlite-shm`.
3. Turn the agent on.

Follow-ups, snoozes, templates and scheduled sends live in `actions.sqlite` and survive. `list_changes` cursors from before the rebuild return `cursor_expired`.

## Reporting a problem

Open an issue with your Apple Mail MCP version, macOS version, MCP client and version, the `server_status` output, and the exact tool call and error code. Never include message content, addresses or subjects from your mail. Security problems go through private reporting; see `SECURITY.md` and `SUPPORT.md` in the repository root.
