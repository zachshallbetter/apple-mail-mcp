# 0018 — Standing changes, extra permissions and scheduled send

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

The capability review set an order of work: send confirmation in the app, search depth and changes, Mail rules, people, follow-up, compose power, triage and calendar. Three policy questions came out of it. Which changes need the user's confirmation, how the server asks for permissions beyond Full Disk Access and Mail, and when a scheduled send is confirmed.

## Decisions

1. **Standing changes are confirmed like sends.** Creating, changing, enabling or deleting a Mail rule, and any later change that keeps acting after the call returns, goes through the same out-of-band confirmation in the app as a send (decision 0017). The dialog shows the full change: for a rule, every condition and every action. Plans, moves and flags stay unconfirmed, as they are one-off and audited.
2. **Further permissions are asked on first use.** Contacts, Calendar and Reminders are requested only when a tool that needs them is first called. A denied permission makes that tool return `permission_denied` naming the permission; nothing else stops working. `server_status` reports each permission's state.
3. **A scheduled send is confirmed when it is scheduled.** The user is at the Mac when scheduling, and may not be when it goes out. The confirmation covers the draft's digest (scheme d2). At send time the agent reads the draft again, and sends only if the digest still matches; otherwise the send fails and is recorded, and nothing goes out. A scheduled send can be cancelled until it goes out.

## Consequences

- Rules (work item 3) depend on 0017's channel and present rule changes in the same dialog.
- People, follow-up and calendar features each add a permission path and a `server_status` entry.
- Scheduled send needs the agent running at the scheduled time; the app shows scheduled sends and lets them be cancelled.
