# S7 — SQLite FTS5 availability

**Work item:** `s7.sqlite-fts5` · **Date:** 2026-11-16 · **Result:** FTS5 is available in the system SQLite library on macOS 27.2.1. macOS 26 was NOT EXECUTED.

## Question

Does the system `libsqlite3` ship FTS5, and what does GRDB.swift 7.12.0 need to use it (memo 0005, 0007)?

## Method

1. Read compile options from `/usr/bin/sqlite3`.
   - That binary does not link `libsqlite3.dylib` (`otool -L` lists only libz, libncurses, libedit), so its options say nothing about the system library.
2. Compiled a Swift probe against the `SQLite3` module. It links `/usr/lib/libsqlite3.dylib` (compatibility 9.0.0, current 408.0.0).
   - The probe works on an in-memory database. No database under `~/Library/Mail` was opened.
   - Built through the register: `reg build --label s7-fts5 -- swiftc -O probe.swift`, with Swift 6.4.2 and the macOS 27.2 SDK.

## Observed (system `libsqlite3.dylib`)

```text
libversion 3.54.0 | source 2026-04-09 12:25:13 8fa8248e…aapl
ENABLE_FTS5 used: 1 | threadsafe: 2
unicode61+diacritics: OK rows=["Café meeting"]        -- MATCH 'cafe AND resume'
trigram: OK rows=["invoice-2026-0042"]                 -- MATCH '0042'
porter: OK rows=["meetings scheduled"]                 -- MATCH 'meeting schedule'
bm25+snippet: rows=["[résumé] attached -1.0e-06"]
```

- `threadsafe: 2` means multi-thread mode: a connection must not be shared across threads at the same time. GRDB's `DatabasePool` and `DatabaseQueue` already enforce this.
- The CLI's own compile options also list `ENABLE_FTS5`, `ENABLE_SNAPSHOT`, `ENABLE_SETLK_TIMEOUT` and `ENABLE_PREUPDATE_HOOK`. These apply to the CLI binary only.

## Probe source

```swift
import SQLite3
var db: OpaquePointer?
precondition(sqlite3_open(":memory:", &db) == SQLITE_OK)
print("libversion", String(cString: sqlite3_libversion()), "| source", String(cString: sqlite3_sourceid()))
print("ENABLE_FTS5 used:", sqlite3_compileoption_used("ENABLE_FTS5"), "| threadsafe:", sqlite3_threadsafe())
// exec(): sqlite3_exec; query(): prepare_v2 + step + column_text(0)
// CREATE VIRTUAL TABLE t USING fts5(subject, body, tokenize='unicode61 remove_diacritics 2') …
// CREATE VIRTUAL TABLE g USING fts5(x, tokenize='trigram') …
// CREATE VIRTUAL TABLE p USING fts5(x, tokenize='porter unicode61') …
```

## Conclusion for 0005 / 0007

- **Use the system SQLite.** No custom SQLite build is needed for FTS5 on macOS 27.2.1.
- **Tokenizers.** The index can use `unicode61 remove_diacritics 2` for words, with `porter` as an optional stemmed column. A separate `trigram` table can serve substring search on identifiers (invoice numbers, order IDs).
- **Unverified.** Whether GRDB 7.12.0's typed FTS5 API (`FTS5`, `FTS5Pattern`) needs a compile-time flag when built against the system SQLite. Raw-SQL FTS5 through `Database.execute(sql:)` works either way. The scaffolding item (`e3.scaffold`) checks the typed API with one test.
- **NOT EXECUTED.** The same probe on macOS 26, the declared minimum. Run it on a macOS 26 host or the `macos-26` CI image before 0.1.
