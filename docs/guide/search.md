# Search syntax

`search_messages` takes a Gmail-style query. Words and operators are combined with AND unless you write `OR`. Results are message summaries, newest first by default; `get_message` and `get_thread` fetch the rest.

```text
from:alice subject:"quarterly report" has:attachment newer_than:30d
invoice OR receipt -category:promotions
(from:bank OR from:card) is:unread after:2026-10-01
```

## Words and phrases

| Query | Matches |
|---|---|
| `budget` | messages containing the word in the subject, addresses, body or attachment names |
| `"project kickoff"` | the exact phrase |
| `-budget` | messages without the word |

Words match whole words, ignoring case and accents (`resume` finds `Résumé`). Body text is searched for every message whose file Mail has downloaded.

## Operators

The value follows the colon directly: `from:bob` or `from:"Bob Smith"`. `from: bob` is an error. Operator names are case-insensitive; values keep their case.

| Operator | Matches |
|---|---|
| `from:` `to:` `cc:` | the sender, a To recipient or a Cc recipient whose name or address contains the text |
| `subject:` | the words or phrase in the subject |
| `has:attachment` | messages with attachments |
| `filename:` | an attachment whose name contains the text, ignoring case |
| `has:unsubscribe` | messages that offer a way to unsubscribe |
| `is:unread` `is:read` | unread or read |
| `is:flagged` | flagged |
| `is:junk` | marked as junk |
| `is:replied` `is:forwarded` | Mail's marks for messages you answered or forwarded |
| `is:urgent` | Mail's urgency mark |
| `is:important` | Mail marked the message important |
| `category:` | Mail's category: `primary`, `transactions`, `updates` or `promotions` |
| `list:` | mail from a mailing list whose `List-Id` contains the text |
| `in:` | in a mailbox, by `mbx_` ID or by its full path, ignoring case (`in:INBOX`, `in:"Work/Projects"`) |
| `account:` | in an account, by account ID (from `list_accounts`) or by its name, ignoring case |
| `before:` | received before the start of that day |
| `after:` | received on or after that day |
| `older_than:` | received more than this long ago |
| `newer_than:` | received within this long |
| `larger:` `smaller:` | message size in bytes, with an optional `K` or `M` suffix (1024-based: `5K`, `2M`) |

Dates are `YYYY-MM-DD` or `YYYY/MM/DD`, month and day may be one digit, and days begin at midnight in the Mac's time zone. Ages are a number and a unit: `d` days, `w` weeks, `m` months, `y` years (`7d`, `2w`, `3m`, `1y`), at most 9999.

Mail's categories are read for Inbox mail Mail has sorted; older mail and accounts Mail doesn't categorize have none. See [Triage](features.md#triage).

## Combining

| Syntax | Meaning |
|---|---|
| `a b` | both (implicit AND) |
| `a OR b` | either. `OR` must be upper case; `or` is an ordinary word. |
| `-a` | not. The `-` must touch what it negates. |
| `( … )` | grouping |

Precedence, tightest first: `-`, then AND, then `OR`. So `a b OR c` means `(a b) OR c`.

A word with a colon must start with a known operator: `foo:bar` is an error, not a search for that text. Quote it to search literally: `"foo:bar"`. Inside quotes, `\"` and `\\` are escapes.

Queries are at most 2,000 characters and 32 levels of grouping and negation.

## Paging and sorting

| Argument | Meaning |
|---|---|
| `limit` | results per page, 1 to 100 (default 25) |
| `cursor` | the `next_cursor` from the previous page |
| `sort` | `newest` (default), `oldest`, or `relevance` (best word matches first) |

Every result carries `partial` and `index_as_of`. `partial: true` means the index was still catching up with Mail, or a mailbox couldn't be read, so a missing message may simply not be indexed yet.

## Errors

A query that doesn't parse fails with `invalid_query` and the character `position` of the problem, for example an unknown operator, an empty value, an unbalanced parenthesis or an invalid date.

## Searching by meaning

`semantic_search` takes a plain-language description instead ("the email where someone offered to cover my shift") and ranks messages by meaning using on-device sentence embeddings of the subject and opening text. It matches messages in the query's language. Messages are embedded in the background, newest first, so very recent or very old mail may be missing until it catches up.

## People

To find an address before searching, use `search_people` or `resolve_recipients`. See [People](features.md#people).
