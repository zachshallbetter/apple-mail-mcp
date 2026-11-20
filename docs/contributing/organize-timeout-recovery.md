# Organize receipts and recovery

[Decision 0028](../decisions/0028-organize-operation-journal.md) defines the accepted contract. This candidate is not deployed.

## Client contract

`archive_messages`, `move_messages` and `trash_messages` require a caller-generated
UUID `operation_key`. Keep that key before submitting. The maximum batch is 50 unique
IDs. Move is currently restricted to the same account. A retry with the same key and
ordered payload returns the stored receipt; it never resumes writes. A changed
payload under the same key is refused. A new key is not a way to bypass a hold.

After timeout, disconnect or cancellation, query `get_organize_operation` with the
original key. `list_pending_organize_operations` discovers unresolved receipts within
the authenticated service scope and current account allowlist, including internal
workflow attempts whose response was lost. A returned `operation_id` can be used as
`operation_key` for status, cancel, resume or reconcile; it does not authorize writes.
Each receipt retains the original input order and pinned account,
message, source and destination IDs. States are `prepared`, `dispatching`,
`uncertain`, `verified`, `unchanged`, `rejected` and `reconciled`.

- `resume_organize_operation` explicitly admits only never-dispatched `prepared`
  items, after current policy and pinned-identity checks. It cannot replay uncertain
  or terminal items and does not advance a batch containing uncertainty.
- `cancel_organize_operation` atomically rejects only prepared items. It cannot
  recall an Apple event or clear uncertainty. Status and cancellation remain
  available in read-only policy, subject to the current account allowlist.
- `reconcile_organize_operation` only reads Mail and updates receipts. In the same
  process, after the actual executor settles, exact source count zero and destination
  count one may establish the requested current state. `reconciled` is not proof
  the operation caused it. Missing/ambiguous identities, stale index information,
  read errors or other counts preserve the hold.

Every dispatching **or uncertain** item recovered on startup is marked `recovered`.
A process restart alone cannot prove its Apple event finished. Before dispatch the
runtime therefore reads `kern.bootsessionuuid`, validates it as a UUID, and commits
its hash with the dispatch claim. A later **system boot**, read from the kernel by
the new runtime, proves the old local event executors cannot remain alive. No boot
identifier comes from an MCP/XPC argument or wall-clock inference.

Operator recovery uses the existing read-only reconciliation tool:

1. Discover the pending receipt or use the retained key. Cancel any prepared tail
   if it is no longer wanted; cancellation does not clear uncertainty.
2. If the receipt is recovered, keep the hold until a separately authorized system
   restart has occurred. This engineering task does not authorize or perform one.
3. Run `reconcile_organize_operation` with the original key or operation ID. With
   later-boot evidence and a fresh exact identity match, source zero/destination one
   becomes `reconciled`; source one/destination zero becomes `rejected` with reason
   `sourceObserved`. The latter records the current source state, not proof the
   earlier event never applied. Neither state permits replay of the original item.
4. If the requested state is still wanted after `sourceObserved`, a new explicitly
   authorized request with a new key may be submitted. There is no automatic retry
   or retry of the old cleanup restore key. Original plan applications remain
   single-use; their uncertain items never flow into later plan actions.

Other counts, missing identities, unreadable evidence or a record without a dispatch
boot hash retain the hold. Migration never invents boot evidence for an old intent.
There is no unsafe override or row-deletion recovery path. Mail/server sync may
still change mailbox state later; reconciliation establishes a fresh observation,
not causality or permanent server convergence.

An organize pass admits items for 20 seconds. An admitted script retains its existing
30-second timeout plus five-second grace; organize/resume/reconcile XPC calls allow
at least 120 seconds. Plan application, cleanup runs and restores also get that
transport allowance, with a shared 20-second admission window per workflow. Queue/resolver/audit waits can outlive the admission window.
Cancellation abandons the caller, not an already dispatched Apple event. Each receipt
commits independently before index refresh. These limits do not promise completion
within a hard wall-clock bound.

## Durable implementation and privacy

The existing support directory's `actions.sqlite` receives additive migration
`v4-organize-journal` and additive `v5-organize-recovery-workflows`; v1–v3 data
remains intact. v5 also upgrades a v4 candidate without inventing lifetime evidence. No journal is stored in the rebuildable
mail index. SQLite uses `synchronous=FULL` and transactional prepare/claim/settle.

`organize_operations` stores operation UUID, caller/key/request digests, action,
timestamps and account IDs. `organize_items` stores ordinal, pinned IDs, state,
attempt UUID, fixed reason, optional source/destination-before/destination-after
counts, observation time and the dispatch boot-session hash.
`organize_cleanup_links` binds a covered cleanup/restore attempt to its existing run.
The existing cleanup row also retains its latest run ID, so a delayed older receipt
cannot overwrite the newer run’s summary. Verified or reconciled receipts and their
cleanup history projection commit in one
SQLite transaction; uncertain outcomes are never counted as moved or restored. `organize_events` records bounded transitions;
`organize_tombstones` retains the operation metadata and retry digests after details
expire. Batch completion and the 90-day horizon are derived rather than stored as
redundant columns. No per-item details remain in a tombstone. These are implementation
bindings of decision 0028, not a separate storage system.

No subjects, bodies, addresses, raw Message-ID headers, mailbox display paths,
credentials, raw caller keys or free-text errors enter these new tables. Existing
other actions.sqlite tables retain their previous contracts. IDs and digests are
correlatable private metadata, not anonymization. Files must be owned regular files,
0600, without symlinks or hard links; the support directory remains 0700. No new
at-rest encryption is claimed.

Terminal operation details expire after 90 days at startup or the next preparation;
compaction creates a lifetime tombstone. An old key returns `expired: true` with no
items and never executes again. Prepared/uncertain records do not expire. Limits of
100,000 keys or 1,000,000 detailed items refuse new preparation, never evict safety
records. Repeated uncertain observations retain the latest counts and at most eight
events before repeated uncertain observations stop appending; a terminal transition
can add a ninth event. Pending inventory is capped at 100 receipts and filtered
by scope and account policy; normal global admission permits only one unresolved
operation at a time. Completed receipt lookup still requires its key or operation ID.
No maintenance deletion endpoint is added. Compaction is logical deletion: SQLite free pages,
sidecars and backups may retain older bytes; no secure-erasure guarantee is made.
Capacity management requires a reviewed future
maintenance procedure; deleting tombstones is unsupported.

## Concurrency, storage failure and compatibility

A process-lifetime advisory writer lock excludes cooperating agent/direct runtimes.
Transactional claims admit an item only from `prepared`. The runtime checks ownership
and holds again at the serialized script-dispatch boundary, including unrelated
mutation handlers. Holds are conservatively global to this actions store: any
prepared/dispatching/uncertain batch blocks other mutations until cancelled, completed
or safely reconciled. Internal task-local operation context permits only that batch
to advance. Read handlers remain available. Current account authorization still
applies to receipts, including expired receipts; keys confer no authority. Scope is
bound to the OS user and service bundle identity behind the existing XPC signing
checks. MCP clients sharing that service also share its scope; there is no claim of
per-client isolation.

A metadata generation/revision checkpoint is hashed into the existing fsynced audit
format. The SQLite commit precedes its audit checkpoint; failure between them leaves
an intent and refuses further dispatch, rather than pretending rollback. Database-only
rollback, missing checkpoint, unsupported schema and replaced database/lock files
fail closed. Restart scans existing rotated audit files for the latest checkpoint.
If audit rotation has removed the last anchor, writes stop for recovery; retention
must not be bypassed by silently accepting a new baseline. Restoring both database
and audit to a mutually consistent old snapshot cannot be detected locally. This is
not tamper-proof storage or an exactly-once Mail transaction.

New XPC methods have explicit v1 names. Older services refuse them; there is no
fallback. Direct legacy archive/move/trash calls missing a key still fail closed.
Plan application and standing cleanup/restore are now adapted: covered same-account
moves use stable keys derived from workflow/run ID, action ordinal and message ID.
Each returned `WriteOutcome.operationKey` identifies its durable receipt. Changing
chunk boundaries cannot create another attempt. A cleanup run is recorded before
any dispatch, and its verified move/restore projection is atomic with the receipt.
Pending links protect cleanup history from premature retention pruning.

Workflow admission stops on uncertainty and at the shared deadline; remaining
never-admitted items return explicit failures without claiming a receipt exists.
After an uncertain plan action, later actions skip that message. Current policy,
pinned source identity and snapshot validation still apply. Copy/state/send retain
their existing semantics and respect pending journal holds. Cross-account moves
remain refused because they change canonical identity. A completed plan is still
single-use and is not automatically reconstructed or replayed after restart.

An old binary ignores the new advisory lock and tables. A successful additive SQLite
migration does not make mixed-version operation or downgrade safe. Never run an old
writer against this store, reset its keys, restore a pre-journal database and resume,
or assume a service restart clears uncertainty. A cross-process test confirms a
cooperating contender is refused and a simulated legacy writer ignoring the lease
can still perform its independent synthetic effect. Thus old-writer exclusion is
**not enforceable by this lock**. Removing/stopping old copies or denying their Mail
automation capability requires a separate authorized rollout; version negotiation
and a new SQLite migration cannot revoke an old process’s OS-granted capabilities. Pre-journal writes cannot be backfilled as certain by migration.

## Verification and deployment prerequisites

Hermetic tests use synthetic temporary stores, fake services and a recording script
executor. They exercise late success, partial batches, saved-timeout restart,
concurrent claims, migration, transactional failures, expired keys, policy changes,
file/lock replacement, stale database restoration, missing/rotated checkpoints,
hostile counts and lost/cancelled XPC replies. Additional throwaway integration
checks exercise v3→v5 and v4→v5 migration, transactional migration/projection faults,
real child-process lock contention, kernel boot-ID stability and injected later-boot
recovery through the service. These do not simulate a physical reboot or real Mail
server synchronization. These validate the local contract,
not Mail's real-world event lifetime or crash durability on physical hardware.

`make check` lints, runs package tests, validates the local ledger and bootstrap
context. AppleScript compilation tests resolve Mail's dictionary without sending
Apple events; XPC tests use anonymous listeners and fakes. Existing model tests use
synthetic text. The tool-reference helper serves stub services only. The machine
register writes shared build receipts; SwiftPM and Xcode write isolated build outputs
and normal dependency caches. No test requires launching the app or manipulating mail.

## Rollout requirements

The [proposed coordinated rollout](../decisions/0029-coordinated-journal-rollout.md)
requires separate maintainer acceptance and isolated qualification. Before deployment:

1. Review the workflow and crash-recovery contracts, same-account restriction and missing-boot limits.
2. Exclude every legacy writer in an authorized maintenance window and take a consistent SQLite/sidecar and audit backup.
3. Test the coordinated client/agent upgrade, migrations, deliberate process loss and recovery in a separate user with throwaway accounts.
4. Obtain exact deployment/migration authorization and complete signed-peer and OS permission checks.
5. Reconcile any pre-journal uncertain writes from fresh read-only observations; migration never authorizes retry.

Unit and integration fakes do not establish OS-level legacy-writer exclusion or actual
Mail/server event lifetime. No physical reboot or live-Mail test is claimed here.
