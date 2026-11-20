# 0006 — Process topology, XPC and permission identity

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted in principle, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

Which process holds Full Disk Access and Automation, and how does the client-launched shim reach it safely?

## Options

1. **The menu-bar app vends the Mach service itself.** Simplest, but mail access stops whenever the app quits.
2. **A launch agent (`SMAppService.agent`) executable inside the app bundle owns the index, Mail access and the Mach service. The menu-bar app is UI only and talks to the agent over the same XPC interface.** Cost: one more target, plus agent lifecycle management.
3. **The shim does everything itself.** This is the prior-art model. It fails the permission-identity goal.

## Recommendation

Option 2, subject to spikes:

- **S1.** Confirm which executable TCC attributes FDA and Apple Events to when the agent is launched by launchd, and when the shim is launched by Claude Desktop or Claude Code.
- **S2.** Confirm `setCodeSigningRequirement` works under Developer ID between the unsandboxed shim and the agent.

Rules:

- The shim holds no permissions and no state. It only translates MCP ↔ XPC.
- Both sides set code-signing requirements pinned to the team ID and the bundle identifiers.
- XPC messages are versioned Codable structs with size caps. Unknown versions are refused.
- Each call carries a deadline. Cancelling on the MCP side cancels the XPC call and any AppleScript in flight (prior art: sweetrb#276).
- Concurrency: reads run in parallel. AppleScript writes are serialized through one actor with a bounded queue and per-call timeouts.

## Unblocks

Scaffolding of the app, agent and shim targets (E3), and the signing scripts (E10).
