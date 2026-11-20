# 0023 — Signatures, templates and scheduled send

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

The capability review (item 6) adds compose power: signatures, reusable templates, and sending later. Decision 0018 already says a scheduled send is confirmed when it is scheduled, and the draft's digest (scheme d2) is checked again at send time. What tools, and where does each piece live?

## Options

1. **Signatures from Mail, templates kept by the server, and scheduled send through the agent.**
   - **Signatures:**
     - `list_signatures` returns each signature's name and its text as plain text, marked untrusted.
     - `create_draft`, `create_reply_draft` and `create_forward_draft` take an optional `signature` name. Mail places the signature, and the draft's read-back must show it.
     - Nothing creates or edits signatures.
   - **Templates:**
     - Tools: `list_templates`, `save_template` (name, subject, body, with `{{placeholder}}` names) and `delete_template`.
     - `create_draft_from_template` fills every placeholder from `values`, then calls `create_draft`.
     - A missing or unknown placeholder fails the call, so a draft never goes out with `{{name}}` in it.
     - Templates live in the timed-action store. They change no mail, so no confirmation.
   - **Scheduled send:**
     - **Scheduling:** `schedule_send` (`draft_id`, `at`) needs the send policy on. It is always confirmed in the app, trusted recipients included, with a panel showing the full send and the time. The confirmation covers the d2 digest and the time.
     - **Sending:** at `at`, the agent reads the draft again and sends only if the digest still matches and the send policy is still on. Otherwise the send fails and is recorded, and nothing goes out.
     - **Late sends:** a send more than 60 minutes late, because the Mac was asleep or off, is not sent; it is marked `missed`.
     - **Tools:** `list_scheduled_sends`, `get_scheduled_send` and `cancel_scheduled_send` (until it goes out).
2. **Option 1 without templates.** A client can keep template text itself; the server adds only signatures and scheduled send.
3. **Scheduled send only.**

## Recommendation

Option 1. Signatures come from where the user already keeps them, templates fail closed on unfilled placeholders, and a scheduled send can't go out changed, late or after sending was turned off.

## Unblocks

Item 6 of the review. A follow-up (0022) can later offer to schedule the nudge it drafts.
