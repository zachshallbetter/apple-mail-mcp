# Apple Mail MCP — Plan

**Status:** proposed, 2026-11-16. Work items live in `.agents/records/local-work-items.jsonl` until a GitHub board is bound, then move to the board. Requirements: `docs/PRD.md`. Decisions: `docs/decisions/`.

## 1. Critical path

```text
owner decisions (0003–0010)
   └─> S1 TCC attribution + S2 XPC signing (need 0008 test user, 0010 team ID)
          └─> E3 scaffold app/agent/shim
                 └─> E3 read path (accounts → search → message → thread)  = 0.1 preview
                        └─> E5 drafts/organize (needs S4, S5)              = 0.2
                               └─> E5 gated send + E6 confirmation UI      = 0.3
                                      └─> E7 live + E8 intelligence         = 0.4
                                             └─> E9 qualification + E10 release = 1.0
Parallel from day one: S3, S7, S8, S9, S10, E0 pins, PRD acceptance.
```

The biggest risk is S1: whether a signed agent really holds the permissions instead of the launching client. If S1 fails, 0006 falls back to option 1 (the app vends the Mach service and must stay running), and the PRD's differentiator 1 shrinks to "guided permission check".

## 2. Epics

| ID | Epic | Exit criterion |
|---|---|---|
| E0 | Operating substrate | formal resources pinned; ACP/board bound (owner); one reversible cycle recorded (gate B4) |
| E1 | Canonical definition | PRD and memos 0003–0010 accepted or rejected by the owner |
| E2 | Feasibility spikes | S1–S10 each closed with evidence or a recorded negative result |
| E3 | First value path (0.1) | signed dev build: an MCP client lists accounts, searches, reads a message and a thread from the index |
| E4 | Full read surface | body FTS, attachments text, batch get, drafts list, resources |
| E5 | Write surface (0.2–0.3) | drafts with read-back checks, organize, batch plans, gated send, audit log |
| E6 | Host app UX | onboarding and permission check, settings, confirmation dialog, audit viewer, status menu |
| E7 | Live updates | incremental sync from FSEvents/WAL/MailKit; freshness target met; `listChanged` where clients support it |
| E8 | On-device intelligence | embeddings search, thread summaries within 4,096 tokens, triage, awaiting-reply |
| E9 | Qualification | fixture corpus, golden tests, perf benchmarks, security review, macOS 26 + 27 runs, Inspector checks |
| E10 | Distribution | release script, notarized DMG, tap, `.mcpb`, README and docs, CONTRIBUTING/SECURITY |
| E11 | Protocol 2026-07-28 | server works with 2026-07-28 clients (swift-sdk 1.0.0 supports it; `MailMCPServer` is pinned to the handshake revisions until this lands), conformance suite passes |

## 3. Spikes (E2)

Each spike ends with a short report in `docs/spikes/`, an evidence record, and a negative result where applicable.

| ID | Question | Needs | Done when |
|---|---|---|---|
| S1 | Which executable does TCC attribute FDA and Apple Events to: agent via launchd, shim via Claude Desktop/Code? | 0008 test user, 0010 signing | matrix of launch path × permission × observed attribution |
| S2 | `NSXPCConnection` + `setCodeSigningRequirement` between an unsandboxed shim and the agent under Developer ID | 0010 | positive and negative peer tests pass; ad-hoc vs Developer ID behavior recorded |
| S3 | Envelope Index read under WAL while Mail writes; V-dir and schema fingerprint detection | 0008 | concurrent read test, no `SQLITE_BUSY` storms; fingerprint for macOS 26 and 27 |
| S4 | ROWID ↔ `.emlx` path ↔ AppleScript `id` ↔ Message-ID mapping, including duplicates and moves | 0008 | mapping table with counterexamples; resolver design confirmed or 0004 amended |
| S5 | AppleScript draft/reply/forward/send reliability on 26/27 (blockquote bug, draft save, attachments, `opening window`) | 0008 | each operation × account type with outcome and workaround |
| S6 | MailKit action handler: does it fire for every incoming message? App-group IPC to the agent | 0008, 0010 | firing log over the seeded corpus; IPC path working |
| S7 | System SQLite FTS5 availability, or the GRDB custom build | none | `PRAGMA compile_options` result on macOS 26/27; decision recorded |
| S8 | MIME parser: MimeFoundation vs our own | none | correctness score on the corpus; license check |
| S9 | Foundation Models summary quality and latency for chunked threads | Apple Intelligence available | sample outputs on synthetic threads; latency; fallback rule |
| S10 | swift-sdk 0.12.1 server API: structured content, annotations, resource templates, cancellation, list_changed | none | minimal echo server passing Inspector over stdio |
| S11 | A sandboxed app driving Mail through Shortcuts and Mail's App Intents; sandboxed shim and agent over the app group (decision 0026) | 0010 signing | each Mail action run from a sandboxed app with its prompts, focus, latency and failure rate; find results over a throwaway test mailbox; XPC path working, or a recorded negative result |

## 4. Risk register

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| TCC attributes access to the client, not the agent | M | H | S1 first; fallback in 0006 |
| Envelope Index schema changes in a macOS update | H | M | fingerprinted adapters; degraded mode; macOS beta check each June |
| AppleScript compose bugs (blockquote, draft save) | H | M | S5; read-back checks; documented workarounds; fall back to `mailto:` + compose window |
| MCP 2026-07-28 break; SDK lag | H | M | `MCPSurface` isolation; E11; send design is protocol-neutral (0003) |
| Swift SDK license transition, maintenance | L | M | pinned revision; small surface; fork option |
| Crowded field (about 8 servers, one Swift) | — | M | ship the differentiators with published benchmarks |
| Apple trademark complaint over the name | L | M | NOTICE disclaimer; rename plan (identifiers are separate from the display name) |
| Notarization or MailKit entitlement rejection | L | H | S2/S6 early with real signing |
| Prompt injection leads to unwanted writes | M | H | out-of-band send; no content-driven writes; audit log; red-team tests in E9 |
| macOS CI cost | L | M | 0009: PR-only, path filters, one job |

## 5. Test strategy

- **Unit:** synthetic `.emlx` fixtures; golden vectors for 0004 IDs and the query parser; property tests for the MIME parser; fuzzing for `.emlx` and MIME parsing.
- **Contract:** XPC message round-trip and version refusal; MCP tool schemas checked against output.
- **Integration:** only in the 0008 test user, against a seeded corpus; the recipient allowlist enforced.
- **Performance:** a synthetic 250k corpus generator; benchmarks against the PRD §7 targets.
- **Security:** XPC peer-rejection tests; path traversal in attachment saves; injection corpus.
- **Conformance:** MCP Inspector over stdio. The conformance suite needs HTTP, so either run a test-only HTTP front or record NOT EXECUTED.

## 6. Research notes (2026-11-16)

Gathered by four read-only research passes. Local reads were limited to `sw_vers`, `ls` of the Mail directory names, the Mail sdef, and the Envelope Index schema (no rows, no `.emlx`, no AppleScript).

- **MCP spec:** latest 2026-07-28 (stateless, MRTR, `subscriptions/listen`; Roots, Sampling and Logging deprecated). https://modelcontextprotocol.io/specification/2026-07-28/changelog
- **swift-sdk:** 0.12.1 `a0ae212e…` supports 2025-11-25. https://github.com/modelcontextprotocol/swift-sdk
- **mcpb:** v2.1.2, manifest 0.3, `server.type: "binary"`. https://github.com/modelcontextprotocol/mcpb
- **Inspector 2.15.0:** https://github.com/modelcontextprotocol/inspector
- **Conformance v0.1.16 (HTTP):** https://github.com/modelcontextprotocol/conformance
- **Client support:** Claude Desktop does not support resource subscriptions (https://claude.com/docs/connectors/building); Zed has no elicitation (https://zed.dev/docs/ai/mcp).
- **Local Mail data:** macOS 27.2.1, Mail `V10`, Envelope Index in WAL mode, no FTS table. Threading in `conversation_id`, `conversation_id_message_id`, `message_references`. Message-ID header in `message_global_data.message_id_header`.
- **Mail sdef:** `reply`/`forward`/`redirect` take `opening window`; `message.id` is `libraryID`; `outgoing message` supports `send`/`save`.
- **MailKit:** `MEMessageActionHandler` actions are limited to read/unread, archive/junk/trash, flag and color. https://developer.apple.com/documentation/mailkit/memessageaction
- **Foundation Models:** 4,096-token on-device context. https://developer.apple.com/forums/thread/833642
- **Prior art:**
  - patrickfreyer/apple-mail-mcp (256★, AppleScript)
  - sweetrb/apple-mail-mcp (114★)
  - imdinu/apple-mail-mcp (74★, FTS5, read-only, GPL-3.0)
  - parasxos/apple-mail-mcp (37★, SQLite)
  - PsychQuant/che-apple-mail-mcp (11★, Swift, 142 open issues)
  - supermemoryai/apple-mcp (3114★, inactive since 2025-08)
- **Gmail parity:** Google's official Gmail MCP has no send tool (https://developers.google.com/workspace/gmail/api/guides/configure-mcp-server). taylorwilsdon/google_workspace_mcp has the broadest Gmail tool set.
- **Toolchain:** Xcode 27.2, Swift 6.4.2. GRDB.swift 7.12.1 (MIT). Homebrew requires casks to pass Gatekeeper. GitHub macOS runner `macos-26`.

Unverified items are marked as such in the memos and stay open until a spike closes them.
