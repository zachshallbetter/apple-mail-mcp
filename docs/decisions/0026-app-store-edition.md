# 0026 — App Store edition

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-18; maintainer accepted. See the recommendation and amendments below.

## Question

Apple Mail MCP ships outside the Mac App Store, signed with Developer ID and notarized (decisions 0001, 0006, 0009 and 0010). It isn't sandboxed: it reads Mail's files with Full Disk Access and changes mail by scripting Mail. Can a second edition pass App Store review, and through which route to Mail?

## Options

1. **A Shortcuts-bridged App Store edition, decided by a spike first.**
   - **Spike S11 runs before anything is built.** It answers, with a sandboxed test app and a small set of shortcuts:
     - **Calling:** whether a sandboxed app can run a named shortcut and receive its output on macOS 27, and how it learns the shortcut is missing.
     - **Prompts and focus:** whether each run asks for permission or brings Shortcuts or Mail to the front, for find, archive, move, flag, read, compose and save draft, and send draft with and without a send-later date.
     - **Speed:** round-trip time and failure rate over 100 runs.
     - **Find:** what Mail's find action returns over a large mailbox. That means which filters, how many results, and whether there is a stable ID that maps to a message.
     - **Install:** how shortcuts reach the user (an iCloud link, or a file the app opens) and what the user must approve.
     - **Sandbox plumbing:** whether a sandboxed shim and agent can talk over the app group.
   - **If S11 passes, the store edition is the same code with its features switched for that build:**
     - **Reading:** by default, messages the MailKit extension stores as they arrive, from install onwards. Optionally, full history from the Mail folder you choose, kept off unless App Review accepts it.
     - **Organizing:** archive, delete, move, flag, read and junk through Mail's own actions.
     - **Composing:** compose, reply, forward and drafts through Mail's own actions. Sending uses Mail's send action, after the same in-app confirmation as today (0003). Scheduled send uses Mail's send-later date.
     - **New mail:** live events from the extension (S6).
     - **Left out:** rules, creating and renaming folders, raw headers and source, snooze, and the server's own templates and scheduled send where Mail's actions can't verify the result.
   - **The Developer ID edition stays the complete product.**
   - **If S11 fails,** the finding is recorded as a negative result and there is no store edition.
2. **A sandbox edition built on MailKit and the compose access group.** No Shortcuts. It covers composing, new-mail capture and arrival-time triage only; existing mail can't be organized.
3. **A server-backed edition.** IMAP and SMTP, Gmail and Graph, with OAuth. It is the most capable programmatically, but it is a different product with its own network policy and Google's yearly assessment.
4. **No store edition.** Keep Developer ID only, and consider Setapp if a curated store matters.

## Recommendation

Option 1, with S11 as the gate. Mail's own App Intents are the route Apple built for other software to act on mail. They cover organizing and composing, which the scripting access group doesn't, and nothing about them needs an entitlement exception. The spike decides whether calling them through Shortcuts is fast and quiet enough to stand behind MCP tool calls before any edition is built.

## Unblocks

Spike S11, and S6, which the store edition needs for new mail. A store edition would be its own epic in PLAN.md after S11.
