# 0013 — Keeping reply and forward text outside Mail's quote

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

How does the server put a reply's or forward's own text above the quoted original, given that Mail's scripting interface cannot reach that position?

## Options

1. **Turn off quoting around each reply.** Inside the serialized write runner: read Mail's quoting preference, turn it off, compose the reply with our own quote, restore the preference whatever happens. Keeps `In-Reply-To` and `References`. Costs:
   - It briefly changes a user preference; a reply the user writes by hand in that second would go out unquoted.
   - The preference key must be found first, by toggling it once in Mail Settings and comparing before and after.
   - One live test is needed before it ships.
2. **Reply as a new message.** `compose_new` with `Re:` plus the subject, the original sender as recipient, and our own quote. Costs: no `In-Reply-To` or `References`. Mail and most clients still group by subject, but threading is weaker.
3. **UI scripting.** Type into a visible reply window through System Events. Costs: needs Accessibility permission, shows windows, breaks easily across macOS versions.

## Recommendation

Option 1, if the single live test passes. Option 2 otherwise. Option 3 is not recommended.

In every case the MIME-source check stays as the safety net, so a quoted reply never goes out silently.

## Correction (2026-11-17)

The outcome above misread the evidence. The `<blockquote type="cite">` in those drafts is Mail's URL-share wrapper, which Mail puts around every scripted body, new messages included (S5 defect H). With quoting off, a native reply holds only that wrapper, so option 1 placed the text as well as anything can. Option 2 was built and tested live (branch `reply-as-new`, kept unmerged): its new messages carry the same wrapper and lose threading headers. Neither option changes what recipients see. See decision 0015.

## Unblocks

Working `create_reply_draft` and `create_forward_draft` with text; sending reply drafts with threading.
