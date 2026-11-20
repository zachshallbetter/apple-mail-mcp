# 0001 — Native Swift architecture

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

What technology and structure give the MCP server the most capability over Apple Mail?

## Options

1. **Swift throughout: host app, MCP shim, MailKit extension.** Most capability: a MailKit extension for live new-mail events and compose context, its own entry in macOS privacy settings, and access to Contacts, EventKit, NaturalLanguage and Foundation Models. Cost: an Apple Developer Program membership, fewer contributors who know Swift, and a younger MCP SDK.
2. **TypeScript server running `osascript`.** Most contributors, the most mature MCP SDK, and `npx` install. Cost: no MailKit extension, privacy permissions granted to whichever app launched the server, and slow AppleScript reads.
3. **TypeScript server with a signed Swift helper.** Keeps the TypeScript ecosystem and gets native permissions. Cost: two runtimes plus an IPC layer to build and maintain.

## Recommendation (accepted)

Option 1.

- **Host app** (menu-bar, always running, Developer ID–signed and notarized). It holds the Automation and Full Disk Access permissions and runs the MailKit extension. It keeps the project's own SQLite index built from Mail's `Envelope Index` and `.emlx` files: full-text search, threads and optional on-device embeddings. Its settings cover the account allowlist, send policy, read-only mode and an audit log of every write.
- **`apple-mail-mcp` shim**: a command-line program launched by MCP clients over stdio, talking to the host app over XPC. A localhost HTTP transport may come later.
- **Reads** come from the project's index. Mail's undocumented schema is isolated in one adapter, versioned per macOS release. Without Full Disk Access, reads fall back to AppleScript only.
- **Writes** go only through Mail's AppleScript interface, via ScriptingBridge or OSAKit. Nothing writes to Mail's files.
- **Packaging**: notarized DMG, a Homebrew cask, and an `.mcpb` bundle for Claude Desktop.
- **Minimum OS**: macOS 26, so Foundation Models features need no runtime gating.

## Unblocks

Project scaffolding (Swift package layout, Xcode project for the app and extension), pinning formal resources (MCP specification revision, Swift MCP SDK revision), and the index schema decision.

## Open items this does not decide

- The index schema (a new canonical store: its own memo).
- Bundle identifiers and the signing team (they need the owner's Apple Developer account).
