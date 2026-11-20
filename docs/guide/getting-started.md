# Getting started

This page takes you from source to a working MCP client. It takes four steps: build the app, turn on its agent, grant two permissions, and point a client at the shim.

## Before you start

- A Mac with Apple silicon running macOS 26 or later.
- Apple Mail with at least one account, opened at least once so its data exists.
- Xcode 26 or later (Swift 6.2) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- An Apple Developer account. The app, agent and shim check each other's code signatures, so they must be signed by one team.

No signed release has been published yet. Until one is, build the app yourself.

## 1. Set your signing identity

The identifiers in `Config/Identifiers.xcconfig` belong to the project's maintainer. To build under your own account, create `Config/Local.xcconfig` with your own two values. Git ignores that file, and `Identifiers.xcconfig` reads it when it exists:

```text
APP_PREFIX = com.example.applemailmcp
DEVELOPMENT_TEAM = ABCDE12345
```

`APP_PREFIX` becomes the app's bundle identifier and the prefix of the agent's, the shim's and the Mail extension's. `DEVELOPMENT_TEAM` is your ten-character team ID. Every code-signing requirement between the processes is built from these two values ([decision 0010](../decisions/0010-signing-identity-and-bundle-ids.md)).

Changing either value later changes the app's identity: macOS forgets its permission grants and the agent starts a new index in a new folder.

Debug builds sign with your Apple Development certificate and accept only peers signed the same way. Release builds sign with Developer ID and accept only Developer ID peers. Don't mix a Debug app with a Release shim.

## 2. Build the app

Generate the Xcode project from `App/project.yml`, then build:

```bash
xcodegen generate --spec App/project.yml --project .
```

```bash
xcodebuild -project AppleMailMCP.xcodeproj -scheme AppleMailMCP -configuration Release -derivedDataPath build/DerivedData build
```

The app is at `build/DerivedData/Build/Products/Release/Apple Mail MCP.app`. Move it to `/Applications` before you open it.

## 3. Open the app and finish setup

Open `Apple Mail MCP.app`. It has no Dock icon; it lives in the menu bar. Click the icon to open the main window, or Control-click it for a status panel.

The **Overview** page shows four steps until setup is complete:

| Step | Button | What happens |
|---|---|---|
| Turn on the background agent | **Turn On** | Registers the agent with macOS and opens the app at login. If macOS asks, approve Apple Mail MCP in System Settings › General › Login Items. |
| Allow Full Disk Access | **Open Settings** | Opens Privacy & Security › Full Disk Access. Turn on Apple Mail MCP. The grant covers the agent. |
| Allow control of Mail | **Ask Now** | The agent asks Mail for your account addresses, which makes macOS ask whether Apple Mail MCP may control Mail. Click **OK**. If you declined earlier, the button reads **Open Settings** and opens Privacy & Security › Automation. |
| Connect a client | **Copy Command** | Copies the `claude mcp add` command for this copy of the app. |

The first index of a large mailbox takes a while. Searches work while it runs and report `partial: true` while the index is behind; `server_status` shows how many messages are indexed so far.

Contacts and Reminders are asked for later, when a tool first needs them. See [Permissions](permissions.md).

## 4. Connect a client

Clients launch the shim inside the app over stdio:

```bash
claude mcp add apple-mail -- "/Applications/Apple Mail MCP.app/Contents/Helpers/apple-mail-mcp"
```

[Connecting clients](clients.md) covers Claude Desktop, Cursor, VS Code and others.

## 5. Try it

Ask your client something that reads mail, for example "What's in my inbox from today?" or "Find the last message from my landlord about the lease". Behind the scenes it calls `search_messages`, `get_message` and `get_thread`.

Then check the server's view of things with `server_status`. Every permission should read `granted` (Contacts and Reminders read `not_determined` until first used), `schema_supported` should be `true`, and `indexed_messages` should be climbing or done.

## 6. Decide about sending

Sending is off. Drafts work without it: the model can write a draft, and you send it from Mail yourself. To let the model ask to send, turn on **Allow sending** on the app's **Sending** page. Every send then opens a confirmation panel unless all recipients are on your trusted list. See [Configuration](configuration.md) and [Privacy and security](privacy-security.md).

## Next

- [Search syntax](search.md) for precise queries.
- [Features](features.md) for people, triage, rules, follow-ups, snooze, templates and scheduled send.
- [Troubleshooting](troubleshooting.md) if something doesn't work.
