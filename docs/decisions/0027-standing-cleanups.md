# 0027 — Standing Inbox cleanups

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-18; maintainer accepted. See the recommendation and amendments below.

## Question

Recurring time-sensitive mail should to leave the Inbox once it is a day old. Decision 0018 says standing changes are confirmed like sends. What should a cleanup that runs by itself look like, and what must it never do?

## Options

1. **Cleanups kept and run by the agent, each confirmed once.**
   - **What a cleanup is:**
     - A name, a search query, and the mailbox it applies to, which is the Inbox unless another mailbox is named.
     - What to keep, as a calendar period or a number of days:
       - `day` keeps today's mail.
       - `week` keeps mail since the start of this week (Monday, local time).
       - `month` keeps mail since the 1st of this month.
       - `N` days keeps the last N days, where N is at least 1.
       - Anything older is cleaned up. Periods follow the Mac's local time zone.
     - An action, either archive or move to Trash.
     - The account, which comes from the mailbox.
   - **Tools:**
     - `list_cleanups` and `get_cleanup`.
     - `preview_cleanup`: a dry run that changes nothing. It returns what would move now, with a count and sample subjects.
     - `create_cleanup`, `update_cleanup` and `delete_cleanup`: each asks; the user confirms the full definition in the app (0018), including how many messages the first run would move.
     - `run_cleanup`: runs a cleanup now, with no further confirmation.
     - `review_cleanups`: what the cleanups moved in the last `day`, `week` or `month`, for one cleanup or all. It gives counts per cleanup and per sender, plus each message's subject, date and where it went.
     - `restore_cleanup_messages`: moves messages a cleanup moved back to the mailbox they came from, by run or by message. It is a mutation under the usual policy, with no confirmation, since it only undoes the server's own move.
   - **Running:**
     - The agent runs each enabled cleanup once an hour and when it starts. It goes through the plan path, so each run is limited to 500 messages, read back, and audited.
     - Flagged messages are never moved.
     - A run that would move more than the cleanup's confirmed first count plus 500 stops and marks the cleanup `paused: grew`, so a query that starts matching much more mail can't run away.
     - A run is skipped in read-only mode or for an account outside the allowlist.
   - **What it never does:** delete permanently, touch Sent or Drafts, or change mail newer than its age.
   - **Storage:** cleanups and their run history live in `actions.sqlite`, so rebuilding the index keeps them. The history records each run with the message IDs it moved, where from and where to, and is kept 90 days, so a review can cover a month and a restore can find its messages.
   - **App:** the app's Activity page shows the same review by day, week or month, with a Restore button per run.
2. **Option 1 limited to archive.** Nothing moves to Trash, which is safer still, but it does not cover the trash use case.
3. **No standing feature.** A client asks for `plan_batch` and `apply_plan` when it wants to clear old mail, for example from a scheduled task. That needs a client running on a schedule, and each run is a fresh request the user doesn't confirm.

## Recommendation

Option 1. It handles recurring cleanup, with the guards a standing change needs:
- one confirmation of the exact definition
- a dry run first, and a review of what was moved by day, week or month, with restore
- no permanent deletion
- flagged mail left alone
- an automatic pause if the query starts matching far more than was confirmed

Synthetic example: keep today's mail matching `from:alerts@example.com` and move older matches to Trash after confirmation.

## Unblocks

A later decision could let triage (0024) suggest cleanups for senders the user never reads.
