# 0017 — How the agent asks the app to confirm a send

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

Decision 0003 puts send confirmation in a native dialog from the signed host app, which the model cannot answer. Today the launch agent shows an `osascript` dialog itself (`ConfirmingWriteService`), a stand-in from direct mode. How do the agent and the app talk, so that the app shows the dialog and only a click there sends?

## Options

1. **A second Mach service on the agent, for the app only.** The agent's plist adds `….agent.confirm`, and its listener requires the app's identity (`….applemailmcp`, with the same Developer ID markers as the shim requirement). The app connects at launch and exports a presenter object. When a send needs confirmation, the agent sends the presenter the pending draft's display fields and the confirmation digest. The app shows the dialog and replies `confirm(id, digest)` or `decline(id)`. The agent checks the digest against the registry, as it does today. If no app is connected, the agent opens the app and waits up to the confirmation timeout; with no answer the confirmation expires.
   - The model's path (shim → MCP service) and the confirmation path are separate names with separate requirements, so no peer-type switching is needed inside one listener.
   - Costs: a new XPC interface and a launchd plist change. The agent must keep the `osascript` dialog only for direct mode.
2. **One listener, two interfaces, chosen by peer identity.** As option 1, but on the existing service, with the agent checking each connection's signature to decide what it may call. Costs: one listener holds both the model's and the user's authority, and a mistake in the check exposes `confirm` to the shim.
3. **Keep the agent's `osascript` dialog** and only enrich its content to match the PRD. Costs: the dialog doesn't come from the signed app, and it can't show attachment sizes or a formatted preview. It falls short of 0003.

## Recommendation

Option 1. Direct mode keeps its `osascript` dialog. The app's dialog follows Pistachio's approval panel: a sheet header, the fields as card rows, and Send/Don't Send in a footer.

## Unblocks

Gap 1 of the app review (2026-11-17): the in-app send confirmation; E6 confirmation dialog; 0.3.
