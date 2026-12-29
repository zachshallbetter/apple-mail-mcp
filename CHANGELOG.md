# Changelog

## Unreleased

- Add durable organize receipts, caller retry keys, per-item outcomes, pending-operation discovery and read-only recovery. Plans and cleanup/restore use the journal. Unknown outcomes are held rather than replayed. Coordinated rollout and legacy-writer exclusion remain required before deployment.

Nothing has been released. Work on `main` toward 0.1:

- **Project base:** initialized from Formal Project Bootstrap 0.8.3 and upgraded to 0.8.4. Intent, PRD, plan, and decisions 0001–0012.
- **Core package** (`Packages/Core`, Swift 6, macOS 26):
  - `MailParsing` — `.emlx` and MIME reader with no third-party dependency (74/74 corpus cases).
  - `MailIdentity` — deterministic `msg_`/`thr_`/`mbx_` IDs (decision 0004).
  - `MailQuery` — Gmail-style search language parser.
  - `MailModel` — shared read and write contracts.
  - `MailIndex` — GRDB/FTS5 search index, Envelope Index adapter verified on real Mail data, per-message quarantine, and raw headers, message source and attachment text or saving read from Mail's message files.
  - `MCPSurface` — read, write, send and mailbox tools on swift-sdk 1.0.0, serving MCP 2025-11-25 and earlier.
  - `XPCProtocol` — versioned, size-capped messages between shim and agent.
  - `MailPolicy` — policy gate, send confirmation with trusted recipients, audit log; the confirmation digest covers attachment contents (decision 0014).
  - Reply and forward text placement is judged from the saved HTML, past Mail's wrapper around scripted text (decision 0015); `list_accounts` reports account addresses from Mail (decision 0016).
  - `MailScripting` — parameterized AppleScript bridge to Mail.app, verified live for drafts, send, reply, forward, flags, mailbox moves and Trash (docs/spikes/s5-live-mail-writes.md).
- **`apple-mail-mcp` (direct mode):** one process serving MCP over stdio with the index, sync engine, write service and a native send-confirmation dialog; verified live for reads, drafts and discard.
- **Security review fixes:** the send dialog shows From, To, Cc, Bcc, attachments and the start of the body; recipients and names are validated in the write service; a declined send cannot be re-asked for 10 minutes; the account allowlist applies to reads; saved attachments are quarantined; support files are owner-only.
- **Documentation:** README, user guide (getting started, clients, permissions, configuration, search syntax, features, privacy and security, troubleshooting), a tool reference generated from the server's own tool list (`scripts/gen-tool-reference.py`), errors, architecture, development guide, decision index, and an mdBook site that builds locally (`mdbook build`).
- **Not yet done:** the host app, agent and shim executables, and signing.
