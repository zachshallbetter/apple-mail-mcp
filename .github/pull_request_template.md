## Work item

Work item id (`.agents/records/local-work-items.jsonl` or board) and any decision memo it depends on.

## Change

The smallest bounded change and why it is needed.

## Scope

- In scope:
- Out of scope:

## Decisions

- Decision memos relied on:
- Changes the tool surface, identity or digest schemes, storage, permissions, or send/delete policy: yes / no (if yes, link the accepted memo)

## Evidence

- `swift build --package-path Packages/Core`:
- `swift test --package-path Packages/Core`:
- `swift format lint --strict`:
- `.agents/bootstrap/bootstrap validate`:
- Negative paths tested:
- Not run, and why:

## Real mail

- [ ] No real mail, addresses or subjects appear in code, tests, fixtures or this description.
- [ ] Nothing was run against Mail outside the test user (decision 0008).
