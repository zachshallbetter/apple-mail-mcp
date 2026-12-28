# Architecture

Apple Mail MCP is three signed executables in one app bundle, built on one Swift package. This page describes how they fit together; the reasons are in the [decision records](../decisions/README.md).

## Process topology

```text
                ┌──────────────────────── Apple Mail MCP.app ────────────────────────┐
                │                                                                     │
 MCP client ─stdio─▶ Contents/Helpers/apple-mail-mcp   (shim: no permissions, no state) │
                │        │                                                            │
                │        │ XPC  <APP_PREFIX>.agent.xpc   (peer must be the signed shim)  │
                │        ▼                                                            │
                │   Contents/Helpers/<agent>   (launch agent, SMAppService)            │
                │     • Full Disk Access, Automation → Mail, Contacts, Reminders       │
                │     • index.sqlite, actions.sqlite, audit.log, settings.json         │
                │     • policy gate, confirmation registry, timed actions             │
                │        ▲                                                            │
                │        │ XPC  <APP_PREFIX>.agent.confirm (peer must be the signed app) │
                │   Contents/MacOS/Apple Mail MCP   (menu-bar app: setup, settings,     │
                │                                    confirmations, activity)         │
                └─────────────────────────────────────────────────────────────────────┘
                         │ read-only                           │ AppleScript
                         ▼                                     ▼
              ~/Library/Mail/V*/ (Envelope Index, .emlx)      Mail.app
```

- **Shim** (`apple-mail-mcp`, bundle ID `<APP_PREFIX>.mcp`). MCP clients launch it over stdio. Inside the app it relays every request to the agent over XPC and opens nothing itself ([decision 0006](../decisions/0006-process-topology.md)). It finds the agent's Mach service and code-signing requirement in the enclosing app's `Info.plist`.
- **Agent** (`<APP_PREFIX>.agent`). A launch agent registered with `SMAppService.agent`, running from inside the app bundle. It owns the index, every macOS permission, the policy and the audit log. launchd starts it on demand when the shim connects. It vends two Mach services with separate code-signing requirements: one for the shim, one for the app.
- **App** (`<APP_PREFIX>`). A menu-bar app (`LSUIElement`) for setup, the **Sending** settings, the confirmation panel and the activity log. It connects to the agent's confirmation service at launch and exports a presenter the agent calls when a send, rule change, snooze or scheduled send needs the user ([decision 0017](../decisions/0017-send-confirmation-channel.md)). Only this path can confirm; it is absent from the shim's interface and from MCP.
- **Mail extension** (`<APP_PREFIX>.mailextension`). Scaffolded for live MailKit events but declares no capabilities yet.

Each XPC side checks its peer's code signature: team ID, bundle identifier, and the certificate type (Apple Development for Debug builds, Developer ID for Release), so a Debug peer can't talk to a Release one ([spike S2](../spikes/s2-xpc-peer-signing.md), [decision 0010](../decisions/0010-signing-identity-and-bundle-ids.md)). Spike [S1](../spikes/s1-tcc-attribution.md) found that macOS matches the agent's Full Disk Access grant to its app, so the user grants it once, to Apple Mail MCP.

XPC messages are versioned `Codable` envelopes with size caps; an unknown version is refused. Every call carries a deadline (30 seconds by default), and cancelling an MCP request cancels the XPC call.

### Direct mode

The same `apple-mail-mcp` executable, run from anywhere other than `*.app/Contents/Helpers`, is a complete server in one process: index, sync, writes and an `osascript` confirmation dialog. It keeps its data in `~/Library/Application Support/Apple Mail MCP/`. macOS attributes its permissions to whatever launched it. Direct mode is for development and for the `.mcpb` bundle `scripts/release.sh` builds; the app is the supported way to run the server.

## Swift package

`Packages/Core` is a Swift 6.2 package (Swift 6 language mode, macOS 26) with two pinned dependencies: [GRDB.swift](https://github.com/groue/GRDB.swift) 7.12.1 and the [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk) 1.0.0 ([decisions 0007](../decisions/0007-dependencies-and-toolchain.md) and [0011](../decisions/0011-mime-parser-and-sdk-dependency-graph.md)).

| Module | Depends on | Role |
|---|---|---|
| `MailParsing` | — | `.emlx` and MIME reader with no third-party dependency: headers, encodings, multipart, text extraction. |
| `MailIdentity` | — | Deterministic `msg_`, `thr_` and `mbx_` IDs ([decision 0004](../decisions/0004-message-identity.md)). |
| `MailQuery` | — | Lexer and parser for the Gmail-style query language. |
| `MailModel` | — | Shared DTOs, the `MailReadService` and `MailWriteService` protocols, and `MailServiceError`. |
| `MailIndex` | MailModel, MailParsing, MailQuery, MailIdentity, GRDB | The SQLite index: schema and migrations, the Envelope Index adapter, FTS5 and trigram search, people, triage, embeddings, thread summaries, and the store for follow-ups, snoozes, templates and scheduled sends. Implements `MailReadService`. |
| `MailScripting` | MailModel, MailParsing | The AppleScript bridge to Mail and Reminders. Values travel as Apple event parameters, never spliced into script source. |
| `MailPolicy` | MailModel, MailIdentity | Policy settings and gate, confirmation registry and digests, attachment path checks, support-file permissions, audit log. |
| `MailService` | MailModel, MailIndex, MailScripting, MailPolicy, MailIdentity | The write service (drafts, organize, send, rules, follow-ups, snooze, templates, scheduled send, triage) and the sync engine. Implements `MailWriteService`. |
| `MCPSurface` | MailModel, MCP | The MCP server: tool definitions with input and output schemas, schema validation of every call and result, prompts, resources, subscriptions, error mapping. |
| `XPCProtocol` | MailModel | The XPC envelope, codec and configuration, the client the shim uses, the server the agent runs, and the confirmation channel. |
| `MailRuntime` | MailService, MailIndex, MailPolicy, MailScripting, MailModel | Wires the services together from a support folder, checks permissions, and hosts direct mode's confirmation dialog. |
| `AppleMailMCP` (executable `apple-mail-mcp`) | MCPSurface, MailRuntime, XPCProtocol | The shim and direct mode. |

The app targets in `App/` (`AppleMailMCP`, `Agent`, `Shim`, `MailExtension`) are generated into an Xcode project by XcodeGen from `App/project.yml` and depend on the package's products.

## Reads

The agent keeps its own index ([decision 0005](../decisions/0005-index-and-sync.md), [0019](../decisions/0019-index-v3-and-change-cursor.md)):

1. The sync engine opens Mail's Envelope Index read-only with short transactions. A schema adapter, chosen by a fingerprint of the database layout, isolates Mail's undocumented schema; an unknown fingerprint is reported by `server_status`, never guessed at.
2. It reads each message's `.emlx` file with `MailParsing`. A message that fails to parse is quarantined on its own and never aborts a batch.
3. It writes to `index.sqlite` through GRDB: metadata, addresses, mailboxes, flags, threads, an FTS5 table over subject, addresses, body text and attachment names, and a trigram table for substring matches on subject and addresses.
4. A pass runs every 10 seconds. Mail's database has no change timestamps, so a pass re-reads recent and recently changed rows every time and the rest on a rolling schedule. Each pass that changes the index advances the `list_changes` cursor and notifies subscribed MCP clients.
5. In the background, messages are embedded newest first with NaturalLanguage sentence embeddings for `semantic_search`.

Search compiles the parsed query to SQL over the index. Results carry `index_as_of` and `partial`.

## Writes

Every write goes through Mail's scripting interface ([decision 0012](../decisions/0012-gmail-write-parity.md)):

1. `MCPSurface` validates the arguments against the tool's input schema.
2. The write service resolves IDs to Mail's objects through the index, and asks the policy gate. The gate is deny-by-default: read-only, sending off, and the account allowlist each refuse.
3. `MailScripting` runs one parameterized AppleScript handler. Writes are serialized through one actor with a bounded queue and per-call timeouts; reads run in parallel.
4. The service reads the result back from Mail and checks it: recipients, subject, body digest, threading headers, signature and attachments for drafts; the mailbox for moves; the flags for state changes. A mismatch is `verification_failed`.
5. The audit log records the outcome with IDs and digests.

Reply and forward text is placed outside Mail's quote and checked from the saved HTML past Mail's wrapper around scripted text ([decisions 0013](../decisions/0013-reply-text-placement.md), [0015](../decisions/0015-scripted-body-wrapper.md)).

## Confirmations

Sends, rule changes, snoozes and scheduled sends are two-step ([decisions 0002](../decisions/0002-send-and-delete-policy.md), [0003](../decisions/0003-out-of-band-send-confirmation.md), [0018](../decisions/0018-standing-changes-permissions-scheduled-send.md)):

1. The tool call registers a pending confirmation with a digest of exactly what would happen (for a send: sender, recipients, subject, body and the SHA-256 of every attachment's contents, [decision 0014](../decisions/0014-attachment-content-in-send-digest.md)) and returns `pending_confirmation`.
2. The agent sends the display fields and digest to the app's presenter. The app shows the panel.
3. The user's answer returns over the confirmation service. On confirm, the agent re-checks the digest against the current draft or rule and only then acts.
4. The client polls the status tool for the outcome.

Scheduled sends and snoozes are stored in `actions.sqlite`; the agent checks for due ones every minute and when it starts.

## Wire format

`MCPSurface` builds every result from `MailModel` DTOs through one encoder (`MailJSON`): snake_case keys, ISO 8601 dates. Each tool declares an `outputSchema`, and every result is validated against it before it is sent; a result that doesn't match is replaced by `internal_error` rather than sent. Text from mail is wrapped as `{ "text": …, "untrusted_content": true }`, and results that carry it are marked in `_meta`. The server targets MCP specification revision 2025-11-25. The SDK can also serve 2026-07-28; `MailMCPServer` turns that off until E11 in the [plan](../PLAN.md).

## Where to look

| To change | Start in |
|---|---|
| A tool's schema or description | `Packages/Core/Sources/MCPSurface/*Tools.swift`, then run `scripts/gen-tool-reference.py` |
| What a read returns | `MailIndex/MailIndexService.swift` |
| How a write is done or checked | `MailService/WriteService.swift`, `MailScripting/` |
| The policy | `MailPolicy/PolicyGate.swift`, `MailPolicy/PolicySettings.swift` |
| The XPC surface | `XPCProtocol/` and `App/Agent/main.swift` |
| The app's UI | `App/AppleMailMCP/` |
