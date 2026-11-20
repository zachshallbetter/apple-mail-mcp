# 0009 — CI and release policy

> Public edition: personal operational evidence is omitted; accepted design requirements remain.

**Status:** accepted, 2026-11-16; maintainer accepted. See the recommendation and amendments below.

## Question

What runs in hosted CI, and how are signed releases produced?

## Options

1. **CI on every push, with signing in CI.** Cost: build volume, and signing secrets stored on GitHub.
2. **CI on pull requests and pushes to `main` only, and signing on the owner's machine.** Cost: releases are manual.

## Recommendation

Option 2.

- **Check of record:** local `swift test` plus `swift format lint --strict` (through `~/Projects/_worktrees/.register/reg` for agents).
- **One workflow, `ci.yml`:**
  - Triggers: pull requests, plus pushes to `main` only.
  - Path filters: `Packages/**`, `App/**`, `*.xcodeproj/**`, `Package.resolved`, the workflow itself. Changes to docs only never build.
  - `concurrency: { group: ci-${{ github.ref }}, cancel-in-progress: true }`.
  - One job on `macos-26`, `timeout-minutes: 20`, no matrix.
  - It runs SwiftPM tests only. No signing, no Xcode archive.
- **Releases:**
  - `scripts/release.sh`, run by the owner, does the archive → codesign (hardened runtime) → `notarytool submit --wait` → staple → DMG → `.mcpb` sequence.
  - The script produces checksums. The owner uploads the GitHub Release.
  - Signing identities stay in the owner's keychain.
- **Distribution order:** GitHub Release DMG first, then the owner's own Homebrew tap, then official homebrew-cask once the notability bar is met. The `.mcpb` bundle is attached to each release.
- **Versioning:** SemVer, starting at 0.1.0. The changelog follows the bootstrap's VERSIONING.md.

## Unblocks

E10 distribution, and the CI workflow item.
