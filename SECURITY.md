# Security Policy

## Supported releases

Security fixes go to the latest release line. Before 1.0, only the latest release gets fixes. No release has been published yet; until one is, fixes land on `main`.

## Reporting a vulnerability

Report privately through GitHub's **Report a vulnerability** button (Security → Advisories) on this repository. Do not open a public issue for security problems, and do not include real mail content, credentials or tokens in a report.

A useful report gives the affected version or commit, the boundary crossed, the expected behavior, what you observed, reproduction steps with synthetic data, and the likely impact.

## Threat model

Apple Mail MCP gives an MCP client, and the language model behind it, access to a user's mail. The design assumes the model may be manipulated by the mail it reads, and that other local processes may try to borrow the server's permissions. The protections, from [PRD §6](docs/PRD.md#6-policy-and-safety) and the decision records:

- **Permissions belong to the signed agent.** Full Disk Access, Automation, Contacts and Reminders are granted to the app's launch agent. The shim that clients launch holds none and opens no data ([decision 0006](docs/decisions/0006-process-topology.md)).
- **XPC peers are pinned.** The agent's MCP service accepts only the signed shim, and its confirmation service accepts only the signed app, each checked by team ID, bundle identifier and certificate type ([decision 0010](docs/decisions/0010-signing-identity-and-bundle-ids.md), [0017](docs/decisions/0017-send-confirmation-channel.md)).
- **Sends and standing changes need the user, out of band.** Sending is off by default. A send, rule change, snooze or scheduled send is confirmed in a panel from the signed app that the model has no way to answer, and is carried out only if the draft or rule still matches the digest the user saw ([decisions 0002](docs/decisions/0002-send-and-delete-policy.md), [0003](docs/decisions/0003-out-of-band-send-confirmation.md), [0014](docs/decisions/0014-attachment-content-in-send-digest.md), [0018](docs/decisions/0018-standing-changes-permissions-scheduled-send.md)). Only sends whose every recipient is on the user's trusted list skip the panel.
- **No permanent deletion and no sending rules.** Trash moves to Trash, mailboxes are deleted only when empty, and clients can't create rules that forward, redirect or reply.
- **A deny-by-default policy gate** applies read-only mode, the send switch and the account allowlist to every write; the allowlist applies to reads too.
- **Content is untrusted.** Text from mail is marked `untrusted_content: true`. HTML is never rendered, links and remote images are never fetched, and no tool takes instructions from content.
- **Files are confined.** Attachments come from and are saved to one folder, with symlinks resolved, names sanitized and the quarantine attribute set.
- **Data stays local and private.** No network calls, no telemetry. The support folder is owner-only, `settings.json` is refused if others can write it, and the audit log and diagnostic logs never contain message text.

The user-facing description is [Privacy and security](docs/guide/privacy-security.md).

## In scope

- **Permission boundary:** anything that lets a process other than the signed agent use the agent's Full Disk Access, Automation, Contacts or Reminders grants.
- **XPC peer validation:** connecting to either of the agent's services without passing its code-signing requirement, or reaching the confirmation path from the shim.
- **Send and change policy:** sending, changing a rule, snoozing or scheduling a send without the app's confirmation; a confirmed action carried out on content other than what was shown; permanent deletion; writes while read-only mode is on; reads or writes outside the account allowlist.
- **Prompt injection:** message content causing a write, a send, or a policy change.
- **File handling:** attachment saves or draft attachments escaping the allowlisted folder; path traversal in names.
- **Data exposure:** message content in logs, the audit log, crash reports or network traffic.

## Out of scope

Vulnerabilities in macOS, Mail.app or MCP clients themselves. Report those to their vendors.
