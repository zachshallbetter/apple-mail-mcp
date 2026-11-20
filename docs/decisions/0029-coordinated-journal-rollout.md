# 0029 — Coordinated journal rollout and rollback

**Status:** proposed. This record does not authorize an identity, permission or production change.

## Question

How can a journal-aware release exclude legacy writers that ignore its advisory lock?

## Evidence

Cooperating runtimes respect the writer lease; a legacy binary can ignore it. SQLite
schema compatibility and a new XPC contract cannot revoke an old process's Mail access.
A settings change may restart the agent and must not be treated as a harmless pause.

## Options and recommendation

Retaining the existing identity minimizes setup but does not exclude old binaries.
Recommend a coordinated identity transition with separately approved OS permissions,
retirement of every old automation route and an explicit maintenance window. A new
bundle identifier alone is insufficient: qualification must prove macOS attributes
and denies every retired direct-mode and helper route. If that cannot be proved,
keep automation paused and redesign the boundary.

Preserve the explicitly selected support directory and current journal/audit state.
Never infer an empty store from a changed identity. Unexpected schemas or caller
scopes require separate migration review. The exact new identity remains a release
decision; no runtime identity is changed by this candidate.

## Qualification and activation

Use the isolated test environment in [0008](0008-test-environment.md). Verify signed
peer identity, old-writer relaunch denial, migration, lost replies, process loss,
reconciliation, cleanup restore and paused rollback using throwaway accounts.

At an authorized production boundary, pause submissions, disable old relaunch paths,
retire their automation grants, and stop verified old runtimes. Obtain independent
proof that outstanding events have settled; where necessary, a separately authorized
reboot supplies later-boot evidence. Take a consistent SQLite backup and audit snapshot.
Verify exact migration and deployment capabilities independently, then recheck source
hashes, checkpoint consistency and exclusion before enabling new writes.

## Rollback

Preserve the current journal and audit after any migration or dispatch intent. Do not
restore an older pair: even matching older files can erase retry-prevention evidence.
A software rollback requires a qualified journal-aware predecessor. The first journal
release has none, so its fallback is paused automation and a fix forward. Historical
backup restoration is a separately authorized recovery operation.

## Unblocks

Maintainer acceptance permits implementation and isolated qualification of the new
identity boundary. Production activation still requires its own evidence and authorization.

## Hermetic rehearsal

`scripts/rehearse-organize-upgrade.py` models ordering, stale capabilities, writer
respawn, checkpoint mismatch and paused rollback using synthetic evidence and
temporary SQLite stores. It is not an installer or authorization verifier and
cannot prove actual OS-level denial, physical reboot or Mail-server convergence.
