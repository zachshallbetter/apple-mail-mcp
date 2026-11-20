# Apple Mail MCP documentation

Apple Mail MCP is an open-source [Model Context Protocol](https://modelcontextprotocol.io) server for Apple Mail on macOS 26 and later, written in native Swift. A menu-bar app and its background agent hold the macOS permissions and a local search index; MCP clients launch a small shim that relays to the agent. Reads come from the index, writes go through Mail and are read back, and sends wait for your confirmation in the app.

The project is pre-release: what these pages describe is implemented and tested, but no signed build has been published yet.

## Using it

- [Getting started](guide/getting-started.md): build the app, turn on the agent, grant permissions, connect a client.
- [Connecting clients](guide/clients.md): Claude Code, Claude Desktop, Cursor, VS Code and others.
- [Permissions](guide/permissions.md): Full Disk Access, Automation → Mail, Contacts, Reminders.
- [Configuration](guide/configuration.md): `settings.json`, sending, trusted recipients, the account allowlist.
- [Search syntax](guide/search.md): the Gmail-style query language.
- [Features](guide/features.md): drafts, organizing, people, triage, rules, follow-ups, snooze, templates, scheduled send, prompts and resources.
- [Privacy and security](guide/privacy-security.md): the safety model and what is stored where.
- [Troubleshooting](guide/troubleshooting.md).

## Reference

- [Tools, prompts and resources](reference/tools.md), generated from the server's own tool list.
- [Errors](reference/errors.md).

## Contributing

- [Development](contributing/development.md): toolchain, checks, tests, the tool reference and this site.
- [Architecture](contributing/architecture.md): processes, modules, reads, writes and confirmations.
- [Decision records](decisions/README.md) and spike reports.
- [Requirements](PRD.md) and [plan](PLAN.md).

The repository root holds `README.md`, `CONTRIBUTING.md`, `SECURITY.md` and the other project files. Apple Mail MCP is licensed under the Apache License 2.0. Apple and Apple Mail are trademarks of Apple Inc.; this project is not affiliated with Apple.
