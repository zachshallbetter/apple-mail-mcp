# 0021 — People: correspondents from the index and lookup in Contacts

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

The capability review (item 4) adds people: who the user writes with, and turning a name into an address. Gmail's and Outlook's servers offer contact search and a ranked people list. Decision 0018 says Contacts is asked for on first use and a refusal affects only the tools that need it. What tools, what data, and where does each fact come from?

## Options

1. **People from mail, enriched from Contacts, read-only.**
   - **`search_people`** (`query`, `limit ≤ 50`):
     - Matches names and addresses in the user's mail and in Contacts.
     - Ranks people the user has written to above those who only wrote in; ties go to the most recent.
     - Each result gives:
       - name
       - addresses
       - source: `mail`, `contacts` or both
       - messages from them, and messages to them
       - the latest of each.
   - **`get_person`** (`email`):
     - The same fields for one address, plus the other names it was seen with and the Contacts card's organization and job title.
     - Their most recent threads (IDs, newest first, up to 10).
     - Whether the latest thread is waiting on the user's reply.
   - **`resolve_recipients`** (`names ≤ 20`):
     - Each name maps to address candidates, ranked as above, marked `exact` or `ambiguous`.
     - Compose tools stay as they are and never resolve names themselves. A client resolves first, then shows or uses the addresses.
   - **Identity:** a person is an email address, lower-cased. There is no new ID scheme. Contact identifiers stay inside the agent.
   - **Data kept out:**
     - phones, postal addresses, birthdays and notes from Contacts
     - the user's own addresses
     - names that only appear in reply-to.
   - **Permission:**
     - Contacts is asked for on the first call that would read it.
     - If Contacts is refused or not yet granted, the tools still answer from mail, with `contacts: "denied"` or `contacts: "not_determined"` in the result. They don't fail, because mail alone still answers the question.
     - `server_status` shows the Contacts state.
   - **Writes:** none. Nothing is written to Contacts.
2. **Option 1 plus creating and updating contacts,** confirmed in the app like a rule change. It's useful for saving a new correspondent, but it is a write to a second system of record. It could be decided later.
3. **People from mail only:** option 1 without Contacts, so no new permission. Name lookup would miss anyone the user has never exchanged mail with.

## Recommendation

Option 1. It answers who someone is and what their address is from data the server already has, and Contacts fills the gap for people the user hasn't written to. It keeps phones and postal addresses out of the model's context.

## Unblocks

Item 4 of the review. Follow-up (item 5) reuses `get_person`'s waiting-on-reply, and triage (item 7) reuses the people ranking.
