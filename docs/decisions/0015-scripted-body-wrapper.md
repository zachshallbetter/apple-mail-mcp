# 0015 — Living with Mail's wrapper around scripted message text

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-17; maintainer accepted. See the recommendation and amendments below.

## Question

Mail on macOS 27 puts the text of every message composed through AppleScript inside a neutral-styled `<blockquote type="cite">` (S5 defect H). How should replies, forwards and their verification work, given that this cannot be avoided through AppleScript?

## Options

1. **Keep Mail's own replies and forwards, and judge placement from the HTML.** Inserted text keeps threading headers. Verification treats the outer `Apple-Mail-URLShareWrapperClass` blockquote as Mail's wrapper, and passes when the requested text comes before any other `blockquote type="cite"`, which would be the original's quote. Document as a known limitation that the plain-text alternative shows the text as `> ` lines, and file an Apple Feedback report. Leave quoting as the user has set it. With quoting on, check placement in one live run first.
2. **Compose replies and forwards as new messages** (0013 option 2 as built). The wrapper is the same, threading headers are lost, and forwarded attachments have to be staged. Not recommended.
3. **Bypass Mail for message bodies**, for example through SMTP with the account's credentials. That breaks decision 0002 (writes go through Mail) and needs credentials the server must never hold. Not recommended.

## Recommendation

Option 1. Discard branch `reply-as-new` after the negative result is recorded.

## Unblocks

Working `create_reply_draft` and `create_forward_draft` with text. Threaded reply sends. A verifier that does not fail every scripted draft.
