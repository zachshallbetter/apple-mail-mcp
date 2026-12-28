# Apple Mail MCP

An open-source [Model Context Protocol](https://modelcontextprotocol.io) server for Apple Mail on macOS. It lets an MCP client such as Claude Desktop, Claude Code, Cursor, VS Code or Zed search, read, draft, organize and (under your control) send mail across every account Mail holds: iCloud, Gmail, Exchange and IMAP.

The menu-bar app and background agent hold the macOS permissions and the local search index. MCP clients connect through a small stdio shim.

> **Pre-release (0.1.0-dev).** No signed build has been published yet; you build it from source. See [Status and limitations](#status-and-limitations).

The project's objective and boundaries are set in [`.agents/project/intent.md`](.agents/project/intent.md); the [requirements](docs/PRD.md) and [decision records](docs/decisions/README.md) refine them.

Apple and Apple Mail are trademarks of Apple Inc. This project is not affiliated with Apple (see [`NOTICE`](NOTICE)).

## How a request reaches Mail

Searches use the local index. Writes go through the policy gate and Apple Mail, then the agent reads back the result before reporting success.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/diagrams/request-flow/routes-still-dark.png">
  <img alt="An MCP client reaches the background agent through a stdio shim. Searches use the local index. Writes go through policy and are verified in Mail." src="docs/diagrams/request-flow/routes-dark.png">
</picture>

[Still image](docs/diagrams/request-flow/routes-still-dark.png) · [Source and replay](docs/diagrams/request-flow/README.md) · [GitHub Next Projections](https://github.com/githubnext/projections).

## Why native Swift

Existing Apple Mail MCP servers either drive Mail through AppleScript for every read (slow, one to two seconds per message on large mailboxes) or read Mail's SQLite files directly (fast, but read-only, and they fail silently without Full Disk Access). Both run inside whichever app launched them, so macOS permissions land on your terminal or your MCP client.

A signed Swift app fixes those problems ([decision 0001](docs/decisions/0001-native-swift-architecture.md)):

- **The app owns the permissions.** Full Disk Access and control of Mail are granted to Apple Mail MCP, not to your terminal or client. The app walks you through each grant and `server_status` reports what is missing instead of failing silently.
- **Fast reads, real writes.** Searches run against a local SQLite FTS5 index built from Mail's Envelope Index and message files. Writes go through Mail's scripting interface, never into Mail's files.
- **Verified writes.** Every draft, move and flag change is read back and checked before the tool reports success.
- **A confirmation the model can't answer.** Sends, rule changes, snoozes and scheduled sends are confirmed in a native panel from the signed app.
- **On-device intelligence.** Meaning-based search and thread summaries run on the Mac with Apple's NaturalLanguage and Foundation Models frameworks. No message text leaves the Mac.

## Requirements

- macOS 26 or later on Apple silicon (Intel builds are best effort and untested).
- Apple Mail set up with at least one account.
- To build: Xcode 26 or later with Swift 6.2, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an Apple Developer account for signing.
- Thread summaries need Apple Intelligence turned on. Everything else works without it.

## Installation

No signed release is published yet, so build the app from source. The [Getting started](docs/guide/getting-started.md) guide has the full steps; in short:

1. Set your own team ID and bundle identifier prefix in `Config/Local.xcconfig` (ignored by Git; see [Getting started](docs/guide/getting-started.md#1-set-your-signing-identity)), then generate the Xcode project and build:

   ```bash
   xcodegen generate --spec App/project.yml --project .
   ```

   ```bash
   xcodebuild -project AppleMailMCP.xcodeproj -scheme AppleMailMCP -configuration Release -derivedDataPath build/DerivedData build
   ```

2. Move `Apple Mail MCP.app` to `/Applications` and open it. It lives in the menu bar and opens a window with four setup steps:
   1. **Turn on the background agent.** macOS may ask you to approve it in System Settings › General › Login Items.
   2. **Allow Full Disk Access** for Apple Mail MCP, so the agent can index Mail's data.
   3. **Allow control of Mail**, so the agent can create drafts and file mail.
   4. **Connect a client** (below).

   Contacts and Reminders are asked for later, only when a tool first needs them. See [Permissions](docs/guide/permissions.md).

## Connect an MCP client

Clients launch the shim inside the app bundle over stdio:

```text
/Applications/Apple Mail MCP.app/Contents/Helpers/apple-mail-mcp
```

Claude Code:

```bash
claude mcp add apple-mail -- "/Applications/Apple Mail MCP.app/Contents/Helpers/apple-mail-mcp"
```

Claude Desktop, Cursor, VS Code, Zed and other clients take the same path as a stdio server command. [Connecting clients](docs/guide/clients.md) has configuration for each, and the app's **Connect a Client** page copies the command for you.

The shim holds no permissions and no data. It only relays MCP to the agent, which accepts connections only from a shim signed by the same team.

## What it can do

74 tools, 4 prompts and 5 resources. The [tool reference](docs/reference/tools.md) is generated from the server's own tool list.

| Area | Tools |
|---|---|
| Read and search | `list_accounts`, `list_mailboxes`, `search_messages` (Gmail-style [query syntax](docs/guide/search.md)), `get_message`, `get_messages`, `get_thread`, `get_attachment`, `list_drafts`, `list_changes`, `server_status` |
| On-device intelligence | `semantic_search`, `get_thread_summary`, `find_awaiting_reply` |
| People | `search_people`, `get_person`, `resolve_recipients` |
| Triage | `triage_inbox`, `list_subscriptions` |
| Drafts | `create_draft`, `update_draft`, `create_reply_draft`, `create_forward_draft`, `create_redirect_draft`, `discard_draft` |
| Organize | `move_messages`, `copy_messages`, `set_message_state`, `archive_messages`, `trash_messages`, `plan_batch`, `apply_plan`, `create_mailbox`, `rename_mailbox`, `delete_mailbox` |
| Organize receipts | `list_pending_organize_operations`, `get_organize_operation`, `resume_organize_operation`, `reconcile_organize_operation`, `cancel_organize_operation` |
| Send | `request_send`, `get_send_status`, `schedule_send`, `get_scheduled_send`, `list_scheduled_sends`, `cancel_scheduled_send` |
| Rules | `list_rules`, `create_rule`, `update_rule`, `delete_rule`, `get_rule_change_status` |
| Follow-up and snooze | `set_follow_up`, `list_follow_ups`, `cancel_follow_up`, `snooze_messages`, `get_snooze_status`, `list_snoozed`, `unsnooze_messages` |
| Signatures and templates | `list_signatures`, `list_templates`, `save_template`, `delete_template`, `create_draft_from_template` |

Prompts: `triage_inbox`, `summarize_thread`, `draft_reply`, `daily_digest`. Resources: `mail://accounts`, `mail://mailbox/{mbx_id}`, `mail://message/{msg_id}`, `mail://thread/{thr_id}`, `mail://message/{msg_id}/attachment/{n}`.

## Safety model

The full model is in [Privacy and security](docs/guide/privacy-security.md).

- **Sending is off until you turn it on.** With sending on, every send opens a confirmation panel from the app showing From, To, Cc, Bcc, subject, attachments and the start of the body. The model has no way to click it. Only sends where every recipient is on your trusted list skip the panel.
- **Standing changes are confirmed too.** Rule changes, snoozes and scheduled sends open the same kind of panel, and a scheduled send goes out only if the draft is unchanged since you confirmed it.
- **A policy gate decides every write.** Read-only mode refuses every change and send. An account allowlist hides other accounts from reads and writes alike. Attachments can only come from, and be saved to, one folder.
- **Nothing is deleted permanently.** Trash moves to Trash; mailboxes are deleted only when empty; clients can never set a rule that forwards, redirects or replies.
- **Every write is audited.** A local JSON Lines log records each write and send with IDs and digests, never message text. The app's Activity page shows and exports it.
- **Message content is untrusted.** Text from mail is marked `untrusted_content: true` so clients treat it as data, not instructions. HTML is never rendered and remote content is never fetched.
- **Local only.** The server makes no network calls of its own and has no telemetry.

## Repository structure

![Apple Mail MCP’s four Xcode targets and their dependencies](docs/diagrams/xcode-targets-dark.png)

[Xcode graph source and refresh command](docs/diagrams/README.md#xcode-targets) · [Core package map](docs/diagrams/README.md#core-package-modules) · [GitHub Next Projections](https://github.com/githubnext/projections)

| Path | Contents |
|---|---|
| [`docs/PRD.md`](docs/PRD.md), [`docs/decisions/`](docs/decisions/README.md) | Requirements and accepted decisions: the canonical specification |
| [`docs/guide/`](docs/guide/getting-started.md), [`docs/reference/`](docs/reference/tools.md), [`docs/contributing/`](docs/contributing/development.md) | User guide, tool reference, contributor guide |
| [`docs/spikes/`](docs/spikes/s1-tcc-attribution.md) | Feasibility spike reports, and the synthetic MIME corpus under `fixtures/` |
| [`Packages/Core/`](Packages/Core/) | The Swift package: every module, the `apple-mail-mcp` executable and the tests (`Tests/`) |
| [`App/`](App/), [`Config/`](Config/) | The app, agent, shim and Mail extension targets (XcodeGen spec) and their build settings |
| [`scripts/`](scripts/), [`packaging/`](packaging/) | Tool reference generator, link checker, `.mcpb` release script and manifest |
| [`.agents/`](.agents/) | Project intent, profile and bindings, work items and evidence records, and the repository's validation tooling |

## Development

The local check of record runs formatting lint, the package tests and the repository's structural checks:

```bash
make check
```

These are different kinds of evidence. `swift test` covers implementation behavior against synthetic data. `.agents/bootstrap/bootstrap validate` checks repository structure and the context lock only. Behavior against real Mail (live reads, writes and sends) is checked separately in a test macOS user and recorded in [`.agents/records/evidence.jsonl`](.agents/records/evidence.jsonl); neither kind of check implies the other. [Development](docs/contributing/development.md) covers the toolchain, the app build, tests and the documentation site.

## Status and limitations

- **Implemented and tested on `main`:** everything on this page and in the [tool reference](docs/reference/tools.md), with tests in `Packages/Core/Tests` and live runs recorded as evidence.
- **Not yet done:** a signed, notarized release (DMG, Homebrew cask) and qualification on macOS 26 and 27 together ([plan](docs/PLAN.md)). The MailKit extension is scaffolded but declares no capabilities. The app has no control yet for the account allowlist; edit `settings.json`.
- **Calendar invites** ([decision 0025](docs/decisions/0025-calendar-invites.md)): reading invites, checking them against Calendar, and invites waiting on you in triage. You answer invites in Calendar or Mail: replies sent through Mail's scripting aren't accepted by organizers.
- **Limits:** Mail's database format is undocumented and can change with macOS; an unknown format stops indexing rather than guessing, and `server_status` reports it. Attachments Mail hasn't downloaded can't be read. Thread summaries need Apple Intelligence.
- **Non-goals:** direct IMAP, POP, SMTP or Exchange access that bypasses Mail; a hosted or remote service; Mac App Store distribution; platforms other than macOS; writing to Mail's own files ([intent](.agents/project/intent.md)).

## Documentation

- User guide: [Getting started](docs/guide/getting-started.md), [Connecting clients](docs/guide/clients.md), [Permissions](docs/guide/permissions.md), [Configuration](docs/guide/configuration.md), [Search syntax](docs/guide/search.md), [Features](docs/guide/features.md), [Troubleshooting](docs/guide/troubleshooting.md), [Privacy and security](docs/guide/privacy-security.md).
- Reference: [Tools, prompts and resources](docs/reference/tools.md), [Errors](docs/reference/errors.md).
- Contributors: [`CONTRIBUTING.md`](CONTRIBUTING.md), [Development](docs/contributing/development.md), [Architecture](docs/contributing/architecture.md), [Decision records](docs/decisions/README.md), [Requirements](docs/PRD.md), [Plan](docs/PLAN.md).
- Project: [`SECURITY.md`](SECURITY.md), [`SUPPORT.md`](SUPPORT.md), [`GOVERNANCE.md`](GOVERNANCE.md), [`VERSIONING.md`](VERSIONING.md), [`CHANGELOG.md`](CHANGELOG.md), [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md), and [`AGENTS.md`](AGENTS.md) for the repository's contributor rules.

The same Markdown builds into a local documentation site; see [Development](docs/contributing/development.md#documentation-site).

## License

[Apache License 2.0](LICENSE).
