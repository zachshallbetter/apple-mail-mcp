# 0022 — Follow-up and snooze

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

The capability review (item 5) adds follow-up ("tell me if nobody answers by Friday") and snooze ("get this out of my inbox until Monday"). Gmail's API has no snooze. Outlook has follow-up flags with start and due dates. What can this server do, where is the state held, and which parts are standing changes under decision 0018?

## Options

1. **Follow-ups the agent tracks, and snooze that moves mail back.**
   - **`set_follow_up`** (`thread_id`, `due`, `note?`):
     - The agent records the thread and due date in its own store.
     - When the date passes with no newer message from someone else, the thread is due.
     - With `remind: true`, the agent also creates a reminder in Reminders, carrying the due date and a link to the message, so the user is notified even when no client is open.
     - Neither step changes mail, so no confirmation. Both are audited, and both are refused in read-only mode.
   - **`list_follow_ups`** shows three kinds of follow-up:
     - follow-ups set through the server, with their state (`waiting`, `due`, `answered`)
     - threads awaiting a reply (as `find_awaiting_reply`)
     - Mail's own follow-up and Remind Me dates when present. Reading those waits until their meaning is checked against a sample the owner sets in Mail.
   - **`cancel_follow_up`** removes the follow-up, and the reminder if the server made it.
   - **`snooze_messages`** (`ids ≤ 50`, `until`):
     - Moves the messages to a `Snoozed` mailbox in their account, creating it if needed.
     - At `until`, the agent moves them back to the Inbox and marks them unread.
     - This keeps acting after the call returns, so it is a standing change and is confirmed in the app, one panel per call, listing the messages and the time (0018).
     - At wake time the agent checks each message is still in `Snoozed`. If one was moved, it leaves it where it is and records that.
     - If the Mac was asleep or the agent wasn't running, the move happens as soon as the agent next runs.
   - **`list_snoozed` / `unsnooze_messages`:** list snoozed messages, or move them back now.
   - **State:** a small table of follow-ups and snoozes in the agent's own store, beside the index. Rebuilding the index keeps it.
2. **Follow-ups only:** `set_follow_up`, `list_follow_ups` and `cancel_follow_up` as in option 1, without snooze. There is no standing mail change and no new mailbox.
3. **Reminders only:** a follow-up is just a reminder with a link. The server keeps no state and never moves mail.

## Recommendation

Option 1. It goes beyond what Gmail and Outlook expose: snooze moves mail back to the Inbox, and a follow-up knows whether it was answered. It keeps mail changes that happen later behind the same confirmation as sends, and holds its state where the index can be rebuilt without losing it.

## Unblocks

Item 5 of the review. Scheduled send (item 6) reuses the timed-action store and the wake-time check, and `list_follow_ups` gives triage (item 7) its "owed" and "waiting" lists.
