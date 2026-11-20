# 0024 — Triage intelligence

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-18; maintainer accepted. See the recommendation and amendments below.

## Question

The capability review (item 7) asks for triage: which mail needs the user, which can wait, and which is noise. The server already has `find_awaiting_reply`, the people ranking (0021), follow-ups (0022), thread summaries and the `triage_inbox` prompt, which only tells the client to run `is:unread in:INBOX` and judge each message itself. What does the server add, and where does the judgment live?

## Options

1. **Mail's categories plus a server-side triage tool with stated reasons.**
   - **Categories:**
     - The index stores `category` (`primary | transactions | updates | promotions`, or none) and `mail_important` (from `model_high_impact`).
     - Both are read only for category model versions 2 and 3. Any other version or code is stored as none and counted in `server_status`, so an unknown code is never guessed into a category.
     - Search gains `category:` and `is:important`, and message summaries gain both fields.
     - Subcategories, `automated_conversation` and Mail's summary blobs are not exposed.
   - **`triage_inbox` tool:**
     - Takes `account_id`, `days` (1–30, default 2), `include_read` (default false) and `limit`.
     - Puts each Inbox message in one bucket, in this order of precedence:
       - `needs_reply`: awaiting your reply, from someone you have written to, or a follow-up due.
       - `important`: flagged, urgent, marked important by Mail, or Primary from a person.
       - `read_later`: Updates and Transactions.
       - `low_priority`: Promotions, or bulk mail with an unsubscribe header that you have never replied to.
     - Every item lists the reasons that put it there, as fixed codes such as `awaiting_your_reply`, `you_wrote_to_sender`, `mail_category_promotions` and `has_unsubscribe`.
     - Rules only, with no model: the same mail always gives the same answer, and it reads only the index and the follow-ups the agent keeps.
   - **`list_subscriptions`:**
     - Groups bulk mail by `list_id`, or by sender when there is none.
     - Gives counts, unread share, last received date, whether you ever replied, and the unsubscribe kind.
     - Reports only. Unsubscribing stays with the user, in Mail.
   - **Prompt:** the `triage_inbox` prompt is rewritten to call the tool and judge only the messages the rules leave unclear.
2. **Option 1 without `list_subscriptions`.**
3. **Categories and search only.** No triage tool; the client does all the judging.
4. **On-device model triage.** Classify each unread message with Apple's on-device model. This is slower, gives different answers on different runs, and adds nothing Mail's own classifier hasn't already worked out.

## Recommendation

Option 1. It uses Mail's classifier, which already covers every new Inbox message, and adds what only this server knows: who you write to, what you owe and what is due. Every bucket comes with its reasons, and unsubscribing stays with the user. The category mapping is inferred, so it is pinned to the versions that were checked and fails to "none".

## Unblocks

Item 7 of the review. Calendar invites (item 8) can add `has_invite` as a triage reason.
