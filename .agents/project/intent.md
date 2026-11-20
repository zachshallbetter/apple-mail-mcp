# Project Intent

**Project ID:** `apple-mail-mcp`  
**Project Name:** `Apple Mail MCP`  
**Status:** Active

## Originating intent

People who use Apple Mail on a Mac have no way to give an AI assistant the kind of mailbox access that hosted connectors give Gmail users: search any message or thread, read it, draft and send replies, and file, flag or archive mail. Apple Mail has no public API, so this has to run on the user's own Mac. The project builds an open-source Model Context Protocol (MCP) server that gives any MCP client full, safe, local access to the accounts configured in Apple Mail, at least matching what hosted Gmail connectors offer.

Counts: an MCP client on macOS can search, read, thread, draft, send (under policy), move, flag, archive and trash mail in every account Mail holds, quickly on large mailboxes, with nothing leaving the Mac except what the client requests.

Does not count: a server that only works for one provider, that needs the user's mail passwords, that bypasses Mail by talking IMAP directly, or that can send or delete mail without the user's policy allowing it.

## Desired state

```text
CURRENT CONDITION
  Apple Mail has no programmatic access beyond AppleScript; no first-class MCP server
      ↓
FORMAL / OPERATIONAL WORK
  native Swift host app + MCP shim + local index + MailKit extension (docs/decisions/0001)
      ↓
QUALIFIED TARGET CONDITION
  signed, notarized, publicly released MCP server meeting the success questions below
```

## Constraints

```text
ownership / licensing   Apache-2.0, public repository; sole author: the repository owner
trademark               "Apple" and "Apple Mail" are Apple Inc. marks; NOTICE states non-affiliation
privacy / data          all mail data stays on the Mac; no telemetry; no network calls except
                        those the MCP client requests through Mail itself
security                mail content is untrusted input; writes go only through Mail.app;
                        the server never handles account passwords
sending                 drafts by default; send needs the host-app policy flag plus a client
                        confirmation (docs/decisions/0002)
platform                macOS 26 or later; Swift; Developer ID signing and notarization;
                        distributed outside the Mac App Store
cost                    macOS CI minutes are expensive: local `swift test` is the check of record;
                        hosted CI runs on pull requests only
human authority         stack, index schema, send policy and releases are owner decisions
```

## Non-goals

- Direct IMAP, POP, SMTP or Exchange access that bypasses Mail.app.
- A hosted or remote service; the server runs on the user's Mac.
- Mac App Store distribution.
- Platforms other than macOS (no iOS, iPadOS or visionOS Mail).
- Writing to Mail's own databases or `.emlx` files.
- Commercialization.

## Success questions

At maturity, canonical state should answer:

```text
Which MCP tools, resources and prompts exist, and which are verified against a live Mail?
Which macOS and Mail versions are supported, with evidence?
Which permissions does the host app hold, and what happens without each one?
What send and delete policy is in force, and how is it enforced?
What is Ready, blocked, or awaiting an owner decision?
```

## Termination / dormancy

The project goes dormant if Apple ships a first-party MCP or equivalent API for Mail that covers this scope, or if a macOS release removes the access paths in docs/decisions/0001 with no replacement. It moves to routine maintenance once v1 is released and supports the current and previous macOS versions.
