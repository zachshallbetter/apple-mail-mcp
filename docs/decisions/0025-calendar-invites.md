# 0025 — Calendar invites

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-18; maintainer accepted. See the recommendation and amendments below.

## Question

The capability review (item 8) asks for calendar invites: what an invite says, whether it clashes with the user's calendar, and answering it. Decision 0018 says Calendar access is asked for on first use. What can the server read, how does it answer, and what needs the user's confirmation?

## Options

1. **Read invites, check them against Calendar, and answer by a confirmed iMIP reply.**
   - **Attachments:**
     - `get_attachment` (and invite parsing) also read the part Mail keeps in its Attachments folder.
     - The part is found by the message's row and MIME part number, and only inside Mail's data folder.
     - This fixes "not downloaded" for every attachment Mail stores that way.
   - **Index:**
     - At ingest the server parses each calendar part and stores the invite in a new table: UID, METHOD, SEQUENCE, summary, start, end, all-day, time zone, location, organizer, attendee count, whether it repeats, and the PARTSTAT of the user's own addresses.
     - Time zones are resolved from IANA names first, then the file's own VTIMEZONE rules. An invite whose time can't be resolved keeps its raw text and is marked `time_unresolved`.
     - Search gains `has:invite`, and triage (0024) gains an `invite` reason that puts a REQUEST waiting on the user in `needs_reply`.
   - **Tools:**
     - `list_invites`: upcoming invites, newest SEQUENCE per UID; a later CANCEL supersedes the request.
     - `get_invite`: one message's parsed event. Text is marked untrusted, and the raw `.ics` is kept within size limits.
   - **Calendar:**
     - `check_invite` says whether the event is already on the user's calendar (by UID) with the user's status there, and lists the user's events that overlap it.
     - It asks for Calendar access the first time (0018). Without access it answers from mail alone and says why.
   - **Answering:**
     - `respond_to_invite` (`message_id`; `accept`, `tentative` or `decline`; optional `comment`) builds an iMIP REPLY: the organizer as recipient, the invite's UID and SEQUENCE, and the user's address as the attendee.
     - It saves the reply as a draft and runs the normal send path (0002, 0003). The user confirms it in the app, with a panel that names the event and the answer. Trusted-recipient skipping does not apply.
     - It needs the send policy, and it refuses an invite that has been cancelled, has a newer SEQUENCE, or doesn't list the user as an attendee.
     - **Ships only after a live check:** one REPLY to a Google invite and one to a Microsoft invite, each sent to an organizer address the owner controls, must update the organizer's event. If either fails, `respond_to_invite` is left out and recorded as a negative result.
2. **Option 1 without answering.** Read, list, check against Calendar and triage invites; the user answers in Calendar or Mail.
3. **Read only.** Attachment reading, invite parsing, `has:invite`, `list_invites` and `get_invite`; no Calendar access and no answering.

## Recommendation

Option 1, with answering gated on the live check. Reading Mail's Attachments folder fixes a gap that also hits ordinary attachments, and every invite is already there. Checking against Calendar is what makes an invite actionable. An answer is an email to the organizer, so it goes through the same confirmation as any send and can't go out for a stale or cancelled invite.

## Unblocks

Item 8, the last item of the review. Follow-up (0022) can later watch an invite you sent until attendees reply.
