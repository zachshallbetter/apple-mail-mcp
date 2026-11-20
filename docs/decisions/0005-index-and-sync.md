# 0005 — Project index and synchronization

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

How does the server get fast, complete search over every account without writing to Mail's data?

## Options

1. **Query the Envelope Index live, with no index of our own.** Cost: no body search, and every query depends on a private schema.
2. **Our own GRDB/SQLite index with FTS5, filled from the Envelope Index plus `.emlx` parsing.** Cost: disk space (roughly the size of the body text), plus sync logic to write and test.
3. **Spotlight (`mdfind`) for body search.** Cost: freshness and availability outside our control, and coarse results.

## Recommendation

Option 2.

- **Location and ownership.** The index lives at `~/Library/Application Support/<bundle id>/index.sqlite`, with the file protection the platform provides. The host agent is the only writer. Shims never open the file.
- **Source access.** The Envelope Index is opened read-only (`SQLITE_OPEN_READONLY`) with short read transactions. `SQLITE_BUSY` gets a bounded retry, then a typed `source_busy` error. Mail's files are never written.
- **Schema adapter.** One `EnvelopeIndexAdapter` per detected V-directory and schema fingerprint. A hash of `sqlite_master` decides compatibility. Unknown fingerprint → read-only degraded mode reported by `server_status`, never a guess.
- **Index contents.** Message metadata, addresses, mailbox, flags, conversation, FTS5 over subject, addresses, body text and attachment names, and optional embeddings (E8). Rows are keyed by project IDs (0004).
- **Sync.** A full build first, then incremental. Triggers are FSEvents on the V-directory, mtime/size changes on the Envelope Index WAL, and optional MailKit hints (E7).
- **Quarantine.** Each message is parsed on its own. A failure goes into a quarantine table with the reason and is retried with backoff. It never aborts the batch.
- **Freshness.** Every search result carries `index_as_of` and a `partial` flag when sync is behind or a mailbox is quarantined.
- **Reset.** The user can delete the index from settings. It rebuilds from source.

## Unblocks

E3 read path, E4 full read surface, E7 live updates, E8 semantic search.
