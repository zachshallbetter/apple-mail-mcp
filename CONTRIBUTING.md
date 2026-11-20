# Contributing

Apple Mail MCP is a native Swift MCP server for Apple Mail on macOS 26 and later. Contributions are welcome: bug reports, fixes, tests, documentation, and proposals for new capabilities.

Read these first:

- [Architecture](docs/contributing/architecture.md): the app, agent and shim, and the modules in `Packages/Core`.
- [Development](docs/contributing/development.md): toolchain, building, tests, the tool reference and the documentation site.
- [Decision records](docs/decisions/README.md), the [requirements](docs/PRD.md) and the [plan](docs/PLAN.md).
- [`AGENTS.md`](AGENTS.md), the operating contract for automated contributors.

## Ground rules

- **Never use real mail in tests, fixtures, issues or pull requests.** Tests use the synthetic corpus under `docs/spikes/fixtures/mime/` and generated fixtures. Live-Mail testing happens only in a separate macOS user with throwaway accounts ([decision 0008](docs/decisions/0008-test-environment.md)). The same goes for logs and screenshots: no addresses, subjects or message text.
- **Writes go through Mail.app only.** No change may write to `~/Library/Mail` or to Mail's databases.
- **Decisions come before code.** A new tool, storage format, permission, dependency or identity scheme needs a decision record in `docs/decisions/` (question, options with costs, recommendation, what it unblocks) and the maintainer's acceptance. See [`GOVERNANCE.md`](GOVERNANCE.md).
- **Message identity is critical-path.** Changing how `msg_`, `thr_` or `mbx_` IDs are derived needs a new scheme version and before/after evidence ([decision 0004](docs/decisions/0004-message-identity.md)).
- **Message content is untrusted.** Any result field that comes from mail is `UntrustedText`, and no code path takes instructions from it.

## Toolchain

- macOS 26 or later on Apple silicon.
- Xcode 26 or later (Swift 6.2; `swift format` ships with it).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) for the app targets.
- Python 3 for the repository checks.

## Local checks (the check of record)

```bash
make check
```

`make check` runs `swift format lint --strict`, `swift test` for `Packages/Core`, the work-item ledger check and `.agents/bootstrap/bootstrap validate`. Run `make format` to apply the repository's `.swift-format` style, and `make context` when `bootstrap validate` reports a stale context lock.

The app targets are generated from `App/project.yml`:

```bash
xcodegen generate --spec App/project.yml --project .
```

```bash
xcodebuild -project AppleMailMCP.xcodeproj -scheme AppleMailMCP -configuration Debug -derivedDataPath build/DerivedData build
```

Signing needs your own Apple Developer team, set in `Config/Local.xcconfig` (ignored by Git); see [Getting started](docs/guide/getting-started.md#1-set-your-signing-identity).

If you change a tool's definition, regenerate the [tool reference](docs/reference/tools.md) with `python3 scripts/gen-tool-reference.py`. If you change documentation, run `python3 scripts/check-doc-links.py`.

Hosted CI runs on pull requests that touch the package, with the same checks ([decision 0009](docs/decisions/0009-ci-and-release.md)). A change that passes CI but was never run locally isn't ready.

## Pull requests

- Keep each pull request to one change, rebased on the current `main`, and fill in the pull request template.
- Add a line to [`CHANGELOG.md`](CHANGELOG.md) under Unreleased for any user-visible change. See [`VERSIONING.md`](VERSIONING.md).
- Say what you ran and what you observed. Mark anything you did not run as not run.
- Update the docs, decision records and tests your change affects in the same pull request.

## Reporting bugs

Use the bug template. Include `server_status` output, your macOS version, your MCP client and version, and the Mail data directory version (for example `V10`). Never paste message content, addresses or subjects from your mail. Security problems go through private reporting; see [`SECURITY.md`](SECURITY.md).

## Code of conduct

This project follows the [Code of Conduct](CODE_OF_CONDUCT.md).
