# Development

How to build, test and change Apple Mail MCP. The ground rules (no real mail anywhere, writes only through Mail, decisions before code) are in `CONTRIBUTING.md` in the repository root.

## Toolchain

| Tool | Version | Used for |
|---|---|---|
| macOS | 26 or later, Apple silicon | everything |
| Xcode | 26 or later (Swift 6.2 toolchain, includes `swift format`) | the package, the app |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | current | generating `AppleMailMCP.xcodeproj` from `App/project.yml` |
| Python | 3 | repository checks, the tool reference generator, the link checker |
| [mdBook](https://rust-lang.github.io/mdBook/) | 0.4 or later | the documentation site (optional) |

The Swift package pins its two dependencies exactly in `Packages/Core/Package.swift`; `Package.resolved` is committed.

## Layout

| Path | Contents |
|---|---|
| `Packages/Core/` | The Swift package: every module, the `apple-mail-mcp` executable, and the tests. See [Architecture](architecture.md). |
| `App/` | The app, agent, shim and Mail extension targets, and `project.yml` for XcodeGen. |
| `Config/` | Build settings: identifiers and signing (`Identifiers.xcconfig`, overridden by an untracked `Local.xcconfig`), Debug and Release. |
| `docs/` | This documentation, the PRD and plan, decision records and spike reports. |
| `scripts/` | `release.sh` (the `.mcpb` package), `gen-tool-reference.py` and its helper package, `check-doc-links.py`. |
| `packaging/mcpb/` | The `.mcpb` manifest for Claude Desktop. |
| `.agents/` | Project records and the operating contract for automated contributors (`AGENTS.md`). |

## The check of record

`make check` is what a change must pass before review ([decision 0009](../decisions/0009-ci-and-release.md)):

```bash
make check
```

It runs, in order:

| Target | Command |
|---|---|
| `make lint` | `swift format lint --strict --recursive` over `Packages/Core/Sources`, `Tests` and `Package.swift` |
| `make test` | `swift test --package-path Packages/Core` |
| — | `python3 .agents/bootstrap/scripts/validate-local-work-items.py` |
| — | `.agents/bootstrap/bootstrap validate` (repository structure and the context lock) |

Other targets: `make build` builds the package, `make format` rewrites sources with `swift format` using the repository's `.swift-format`, and `make context` refreshes the context lock after you change files it covers (`bootstrap validate` says when).

Hosted CI runs the same checks on pull requests that touch the package, never on documentation-only changes. A change that passed CI but was never run locally isn't ready.

## Tests

Tests use Swift Testing and live in `Packages/Core/Tests/<Module>Tests`. They never touch real mail:

- MIME and `.emlx` parsing runs against the synthetic corpus in `docs/spikes/fixtures/mime/`.
- Message identity has golden vectors in `Tests/MailIdentityTests/Fixtures`.
- Index tests build Envelope Index–shaped databases and message files in temporary folders.
- Scripting tests use a recording executor instead of Mail.
- MCP tests run the real server against fake services over the SDK's in-memory transport.

Run one module's tests with a filter:

```bash
swift test --package-path Packages/Core --filter MailQueryTests
```

Live checks against Mail happen only in a separate macOS user with throwaway accounts ([decision 0008](../decisions/0008-test-environment.md)), and their results are recorded as evidence, not as tests.

## Building the app

```bash
xcodegen generate --spec App/project.yml --project .
```

```bash
xcodebuild -project AppleMailMCP.xcodeproj -scheme AppleMailMCP -configuration Debug -derivedDataPath build/DerivedData build
```

Regenerate the project whenever `App/project.yml` changes. Signing needs your own team: see [Getting started](../guide/getting-started.md#1-set-your-signing-identity). Changing `APP_PREFIX` or `DEVELOPMENT_TEAM` changes the code-signing requirements and the support folder, so macOS asks for permissions again.

Debug builds use your Apple Development certificate; Release builds use Developer ID and are what you notarize.

## Direct mode

For quick iteration without the app, build and run the executable directly:

```bash
swift build --package-path Packages/Core -c release --product apple-mail-mcp
```

```bash
claude mcp add apple-mail-dev -- "$PWD/Packages/Core/.build/release/apple-mail-mcp"
```

Outside an app bundle the executable indexes Mail, serves MCP and drives Mail in one process, with its data in `~/Library/Application Support/Apple Mail MCP/` and an `osascript` dialog for send confirmations. macOS attributes Full Disk Access and Automation to the app that launched it (your terminal or MCP client), so grant them there, ideally in your test user.

`scripts/release.sh --unsigned` packages the direct-mode executable as a `.mcpb` bundle and a zip in `dist/`. Without `--unsigned` it signs and notarizes using `SIGNING_IDENTITY` and `NOTARY_PROFILE` from your environment and keychain.

## Changing the MCP surface

Tools are defined in `Packages/Core/Sources/MCPSurface/*Tools.swift` and registered in `MailMCPServer.defaultTools`. A new tool, or a change to a tool's arguments or results, needs:

1. A decision record if it adds a capability, a permission, a stored format or an identity scheme (see `CONTRIBUTING.md`).
2. The input schema (closed: unknown arguments are refused) and an output schema. Every result is validated against it.
3. All four annotations: `readOnlyHint`, `destructiveHint`, `idempotentHint`, and `openWorldHint: false`.
4. `carriesMessageContent: true` if any result field comes from mail, with those fields as `UntrustedText`.
5. Tests in `MCPSurfaceTests`.
6. The tool reference regenerated:

   ```bash
   python3 scripts/gen-tool-reference.py
   ```

   This builds a small helper package in `scripts/tool-reference/` that serves `MailMCPServer` with stub services and lists its tools, prompts and resources the way a client sees them, then writes `docs/reference/tools.md`. A tool that isn't assigned to a section in the script fails the run. `--check` fails when the committed reference differs from the code.

7. The user guide updated where behavior changed ([Features](../guide/features.md) and the README's tool table).

## Documentation site

The Markdown under `docs/` is the documentation. It reads correctly on GitHub as plain files, and [mdBook](https://rust-lang.github.io/mdBook/) builds it into a static site with navigation and offline search. mdBook is one self-contained binary that renders the same CommonMark-with-tables files, follows the relative `.md` links between them, and needs no runtime, package manifest or theme in this repository. Swift-DocC was the other candidate; it is built for API reference and wants its own link syntax, which doesn't render on GitHub.

`book.toml` at the repository root configures it. The table of contents is `docs/SUMMARY.md`; a page that isn't listed there isn't built.

Install mdBook once:

```bash
brew install mdbook
```

Build the site into `build/site/` (ignored by Git) and check every relative link and anchor in the repository's Markdown:

```bash
mdbook build
```

```bash
python3 scripts/check-doc-links.py
```

Or serve it locally with live reload at `http://localhost:3000`:

```bash
mdbook serve
```

The site builds locally only. There is no CI job, hosted build or deploy for it; publishing it is the maintainer's decision.

## Pull requests

See `CONTRIBUTING.md`: one work item per pull request, rebased on `main`, with a `CHANGELOG.md` line for user-visible changes and a note of what you ran and saw.
