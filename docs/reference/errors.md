# Errors

A tool that fails returns a normal tool result with `isError: true`, never a JSON-RPC error. The result's text is a JSON object with a stable `code`, a human-readable `message` and, for some codes, `details`. The same code is in the result's `_meta.error_code`, so a client can switch on it without parsing the text.

```json
{
  "error": {
    "code": "ambiguous",
    "message": "Id 'msg_…' matches copies in several mailboxes; pass mailbox_id.",
    "details": { "id": "msg_…", "candidate_mailbox_ids": ["mbx_…", "mbx_…"] }
  }
}
```

Error text can echo data that came from mail (a MIME type, Mail's own error text), so it is marked `untrusted_content: true` like any other message content.

JSON-RPC errors are kept for protocol problems: an unknown tool name, an unknown prompt or resource, or a malformed request (`-32602`).

| Code | Meaning | `details` | What to do |
|---|---|---|---|
| `not_found` | No message, thread, mailbox, attachment, draft or confirmation has that ID. An ID from an account outside the account allowlist behaves the same way. | `id` | Search again; IDs from another machine or an older index do not carry over. |
| `ambiguous` | The message has copies in several mailboxes and the tool needs one. | `id`, `candidate_mailbox_ids` | Call again with `mailbox_id`. |
| `invalid_argument` | An argument failed the input schema or a rule the schema can't express. Also returned when the on-device language model is unavailable for `get_thread_summary`. | `field`, `reason` | Fix the argument named in `field`. |
| `invalid_query` | The search query doesn't parse. | `position` | See [Search syntax](../guide/search.md). |
| `source_busy` | Mail's data was locked while the index read it. | — | Retry shortly. |
| `permission_missing` | A macOS permission the call needs is not granted. | `permission` (`full_disk_access`, `automation_mail`, `contacts`, `reminders`) | See [Permissions](../guide/permissions.md). |
| `schema_unsupported` | Mail's Envelope Index has a layout this version doesn't know. | `fingerprint` | Update Apple Mail MCP; report the fingerprint if no release supports it. |
| `policy_denied` | The policy refused the call: read-only mode, sending off, an account outside the allowlist, an attachment outside the attachment folder, a declined draft asked again too soon, or a similar rule. | — | See [Configuration](../guide/configuration.md). The message says which rule. |
| `timeout` | Mail or a script did not answer in time. | — | Check that Mail is running and responsive, then retry. |
| `cancelled` | The client cancelled the request. | — | — |
| `verification_failed` | Mail applied a change but the read-back did not confirm it. | `id`, `reason` | Look at the item in Mail before retrying: the change may be partly applied. |
| `mail_unavailable` | Mail could not be reached or refused the script (not running, Automation denied, script error). | — | Open Mail; check Automation → Mail in [Permissions](../guide/permissions.md). |
| `plan_stale` | The mailbox changed since `plan_batch` built the plan. | `plan_id` | Build a new plan. |
| `cursor_expired` | The `list_changes` cursor is from a rebuilt index or older than the retained removals (30 days). | — | Call `list_changes` without a cursor and start again. |
| `rule_changed` | The rule changed in Mail since it was listed. | `name` | Call `list_rules` again and use the new `rule_digest`. |
| `internal_error` | A bug. The reason stays in the server's log, because it may name paths or SQL. | — | Report it with `server_status` output (see `SUPPORT.md`). |

The codes are `ToolErrorCode` in `Packages/Core/Sources/MCPSurface/ToolError.swift`. Every `MailServiceError` case maps to exactly one code, and a new case fails the build until it gets one.
