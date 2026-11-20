# 0010 — Signing identity and bundle identifiers

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16. The configured prefix and team are in `Config/Identifiers.xcconfig`; local overrides remain supported.

## Question

Which Apple Developer team signs the app, and what are the bundle identifiers, app group and Mach service name?

## Constraints

- The project needs a Developer ID Application certificate and notarization, and the MailKit extension needs an app group. All of these require an Apple Developer Program membership the owner controls.
- Identifiers become part of the code-signing requirements (0006) and the index location (0005). Changing them later invalidates permission grants and orphans users' indexes.
- The NOTICE disclaims affiliation with Apple. A reverse-DNS prefix must not imply Apple (no `com.apple.*`).

## Options

1. A personal reverse-DNS prefix the owner controls, for example `com.<owner-domain>.applemailmcp`.
2. An organization prefix, if the project will move to an organization.

## Recommendation

Option 1, with names derived from one prefix `P` in an `.xcconfig`:

- host app: `P`
- launch agent: `P.agent`
- MailKit extension: `P.mailextension`
- shim: `P.mcp`
- app group: `<TEAMID>.P`
- Mach service: `P.agent.xpc`

The owner supplies the team ID and the prefix. Agents never handle certificates or keychain items.

## Identifiers (2026-11-17)

| Role | Identifier |
|---|---|
| Host app | `com.zachshallbetter.applemailmcp` |
| Launch agent | `com.zachshallbetter.applemailmcp.agent` |
| MailKit extension | `com.zachshallbetter.applemailmcp.mailextension` |
| MCP shim | `com.zachshallbetter.applemailmcp.mcp` |
| App group | `<DEVELOPMENT_TEAM>.com.zachshallbetter.applemailmcp` |
| Mach service | `com.zachshallbetter.applemailmcp.agent.xpc` |

## Unblocks

Signed builds for spikes S1 and S2, E3 scaffolding, and E10 distribution.
