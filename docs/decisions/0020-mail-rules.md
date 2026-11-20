# 0020 — Mail rules: tools, allowed actions and their confirmation

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

The capability review (item 3) adds Mail rules, the counterpart of Gmail filters and Outlook rules. Decision 0018 says a rule change is a standing change confirmed in the app like a send. Which tools, which actions, and what does the confirmation show and bind to?

## Options

1. **Rules without sending actions.**
   - **Tools:**
     - `list_rules`: read, unconfirmed. Shows every rule, including any sending actions.
     - `create_rule`, `update_rule` (rename, enable or disable, replace conditions or actions) and `delete_rule`, each confirmed in the app.
   - **Actions a client may set:** move, copy, mark read, flag (with color), highlight, delete (Mail moves to Trash), stop evaluating.
   - **Never settable by a client:** forward, redirect, reply text and play sound. A rule that already has them can still be renamed, enabled, disabled or deleted, and the dialog says so.
   - **Addressing:** rules are addressed by name, and update and delete also take the `rule_digest` that `list_rules` returned. If the rule changed since, the call fails `rule_changed`, so a client never edits a rule it hasn't seen.
   - **Confirmation:** the prompt becomes a tagged union, either a send or a rule change, handled exhaustively on both sides.
     - A rule change shows the rule's name, every condition, every action, and for an update the before and after.
     - The reply repeats a digest of the exact change (canonical serializer, like scheme d2).
     - The agent applies only that change, then reads the rule back and verifies it.
2. **Option 1 plus forward and redirect to trusted recipients only** (the 0012 list). Useful for "forward invoices to my accountant", but it is a standing outward channel. It could be added later as its own decision.
3. **Read-only rules:** `list_rules` only.

## Recommendation

Option 1.

## Unblocks

Item 3 of the review. The tagged prompt is also what later standing changes (scheduled sends, follow-ups) will use.
