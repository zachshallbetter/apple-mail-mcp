# Permissions

macOS protects Mail's data, control of Mail, Contacts, Reminders and Calendar behind separate permissions. Apple Mail MCP asks for each one in the signed app's name, so the grants belong to the app and its agent, never to your terminal or MCP client ([decision 0006](../decisions/0006-process-topology.md)). The shim that clients launch needs no permissions at all.

Nothing is asked for in the background: checking a permission never shows a prompt. The two required grants are set up from the app's **Overview** page; the optional ones are asked for the first time a tool needs them.

| Permission | Required? | Used for | Without it |
|---|---|---|---|
| Full Disk Access | yes | Reading Mail's Envelope Index and message files to build the search index | Nothing new can be indexed, so reads return only what is already in the index (nothing on a first run); `server_status` shows `full_disk_access: denied` |
| Automation → Mail | yes, for writes | Every draft, move, flag change, rule and send; reading account addresses, signatures and rules | Reads from the index still work; writes fail with `permission_missing: automation_mail` |
| Contacts | optional | Names, organizations and job titles in `search_people`, `get_person` and `resolve_recipients` | The people tools answer from mail alone and say so in their `contacts` field |
| Reminders | optional | The reminder `set_follow_up` makes when you pass `remind` | `set_follow_up` with `remind` fails with `permission_missing: reminders`; follow-ups without a reminder still work |
| Calendar | optional | `check_invite`: the event matched by its UID and overlapping events, read only | `check_invite` answers from mail alone and its `calendar` field says why |
| Apple Intelligence | optional | `get_thread_summary` | `get_thread_summary` fails with `invalid_argument` |

## Full Disk Access

1. On the app's **Overview** or **Permissions** page, click **Open Settings** next to Full Disk Access.
2. In System Settings › Privacy & Security › Full Disk Access, turn on **Apple Mail MCP**. If it isn't listed, click **+** and choose the app in `/Applications`.
3. Return to the app. The step is done once the agent can read Mail's data.

The grant covers the background agent the app registers. The agent reads Mail's files; it never writes to them.

## Automation → Mail

1. On the **Overview** page, click **Ask Now** next to "Allow control of Mail".
2. macOS asks whether "Apple Mail MCP" may control "Mail". Click **OK**.

If you clicked **Don't Allow** earlier, macOS won't ask again. The button then reads **Open Settings**: in System Settings › Privacy & Security › Automation, expand Apple Mail MCP and turn on **Mail**.

## Contacts

The first call to `search_people`, `get_person` or `resolve_recipients` makes macOS ask whether Apple Mail MCP may access your contacts. If you decline, those tools keep working from the people in your mail, and their `contacts` field reports why Contacts wasn't read. To change your answer later, use System Settings › Privacy & Security › Contacts.

## Reminders

The first `set_follow_up` call with `remind: true` makes macOS ask whether Apple Mail MCP may access Reminders. To change your answer later, use System Settings › Privacy & Security › Reminders.

## Calendar

The first `check_invite` call makes macOS ask whether Apple Mail MCP may access your calendars ([decisions 0018 and 0025](../decisions/0025-calendar-invites.md)). The server only reads them. To change your answer later, use System Settings › Privacy & Security › Calendars.

## Checking permissions

The app's **Permissions** page shows Full Disk Access and control of Mail. For all five, call `server_status` from your client. Its `permissions` object has one key per permission:

| Key | Values |
|---|---|
| `full_disk_access` | `granted`, `denied`, `not_determined`, `unknown` |
| `automation_mail` | same |
| `contacts` | same |
| `reminders` | same |
| `calendar` | same |

`not_determined` means macOS hasn't asked yet. `unknown` means the agent couldn't tell, for example because Mail wasn't running when it checked control of Mail.

## Resetting

To start over, turn the permission off in System Settings and back on. To make macOS forget an answer entirely, reset it for the app's bundle identifier (the `APP_PREFIX` you built with):

```bash
tccutil reset All com.example.applemailmcp
```

The agent has its own bundle identifier (`APP_PREFIX.agent`). Reset it the same way if its entry looks stale.
