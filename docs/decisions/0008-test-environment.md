# 0008 — Test environment for live-Mail work

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

Where do spikes and integration tests run against a live Mail.app without touching the owner's real mail?

## Options

1. **A separate macOS user account on this Mac** ("mailmcp-test"), with its own Mail set up only with throwaway accounts. Cost: switching users, and a one-time setup by the owner.
2. **A macOS VM** (Virtualization.framework, for example UTM or tart) with throwaway accounts. Cost: disk space, plus Apple ID and VM limits for iCloud. IMAP test accounts work.
3. **The owner's own account, read-only.** Cost: this touches real data. Rejected unless the owner says otherwise for a specific spike.

## Recommendation

Option 1 now, option 2 later for automated integration runs.

- The owner creates the user and the throwaway accounts: one IMAP (for example a fresh Fastmail or Gmail test address) and optionally one iCloud alias. Agents never create accounts or enter credentials.
- A seeding script sends a fixed synthetic corpus to the test accounts. Agents may run it only inside the test user.
- Sends from tests go only to the test accounts. The agent's send policy has a recipient allowlist of the test domains.

## Unblocks

Spikes S1, S3, S4, S5 and S6, and qualification epic E9.
