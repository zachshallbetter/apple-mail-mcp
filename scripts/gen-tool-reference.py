#!/usr/bin/env python3
"""Generate docs/reference/tools.md from the MCP surface the server actually advertises.

The Swift helper in scripts/tool-reference serves MailMCPServer with stub services over an in-memory transport and
prints tools/list, prompts/list, resources/list and resources/templates/list as JSON. This script renders that JSON
as Markdown.

  scripts/gen-tool-reference.py            build the helper, then write docs/reference/tools.md
  scripts/gen-tool-reference.py --check    fail if docs/reference/tools.md differs from the code
  scripts/gen-tool-reference.py --json F   render from a saved JSON dump instead of building

Every tool must belong to a section in SECTIONS; a tool the code adds without a section fails the run, so the
reference cannot silently miss one.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HELPER = ROOT / "scripts" / "tool-reference"
OUTPUT = ROOT / "docs" / "reference" / "tools.md"
REGISTER = Path.home() / "Projects" / "_worktrees" / ".register" / "reg"

# Sections in reading order: (title, guide page for the feature or None, intro, tools).
SECTIONS: list[tuple[str, str | None, str, list[str]]] = [
    (
        "Read",
        None,
        "Indexed reads. Every read tool is read-only and idempotent.",
        [
            "list_accounts", "list_mailboxes", "search_messages", "get_message", "get_messages", "get_thread",
            "get_thread_summary", "get_attachment", "list_drafts", "find_awaiting_reply", "list_changes",
            "semantic_search", "server_status",
        ],
    ),
    (
        "People",
        "../guide/features.md#people",
        "Who the user writes with, from their mail, with Contacts details when allowed (decision 0021).",
        ["search_people", "get_person", "resolve_recipients"],
    ),
    (
        "Triage",
        "../guide/features.md#triage",
        "Fixed-rule sorting of the Inbox and a report of bulk mail. Both read local data only (decision 0024).",
        ["triage_inbox", "list_subscriptions"],
    ),
    (
        "Calendar invites",
        None,
        "Invites read from mail and checked against Calendar when allowed (decision 0025). Answering is left to "
        "the user in Calendar or Mail.",
        ["list_invites", "get_invite", "check_invite"],
    ),
    (
        "Standing cleanups",
        "../guide/features.md#standing-cleanups",
        "Cleanups the agent runs every hour after you confirm them once in the app, with review and restore "
        "(decision 0027).",
        ["list_cleanups", "preview_cleanup", "create_cleanup", "update_cleanup", "delete_cleanup",
         "get_cleanup_change_status", "run_cleanup", "review_cleanups", "restore_cleanup_messages"],
    ),
    (
        "Drafts",
        None,
        "Drafts are created through Mail and read back before the tool reports success.",
        ["create_draft", "update_draft", "create_reply_draft", "create_forward_draft", "create_redirect_draft",
         "discard_draft"],
    ),
    (
        "Organize",
        None,
        "Moves and state changes through Mail, each read back. Nothing is ever deleted permanently.",
        ["move_messages", "copy_messages", "set_message_state", "archive_messages", "trash_messages", "plan_batch",
         "apply_plan", "list_pending_organize_operations", "get_organize_operation", "resume_organize_operation", "reconcile_organize_operation", "cancel_organize_operation"],
    ),
    (
        "Mailboxes",
        None,
        "Mailbox management (decision 0012). A mailbox is deleted only when it is empty.",
        ["create_mailbox", "rename_mailbox", "delete_mailbox"],
    ),
    (
        "Send",
        "../guide/privacy-security.md#sending",
        "Sending needs the send policy on and, unless every recipient is trusted, the user's confirmation in the app.",
        ["request_send", "get_send_status"],
    ),
    (
        "Rules",
        "../guide/features.md#rules",
        "Mail's rules. Every change is confirmed by the user in the app (decision 0020).",
        ["list_rules", "create_rule", "update_rule", "delete_rule", "get_rule_change_status"],
    ),
    (
        "Follow-up and snooze",
        "../guide/features.md#follow-ups-and-snooze",
        "Follow-ups watch a thread; snoozes move mail away and back. Snoozes are confirmed in the app (decision 0022).",
        ["set_follow_up", "list_follow_ups", "cancel_follow_up", "snooze_messages", "get_snooze_status",
         "list_snoozed", "unsnooze_messages"],
    ),
    (
        "Signatures, templates and scheduled send",
        "../guide/features.md#signatures-templates-and-scheduled-send",
        "Mail's signatures, templates kept by the server, and sends scheduled for later (decision 0023).",
        ["list_signatures", "list_templates", "save_template", "delete_template", "create_draft_from_template",
         "schedule_send", "get_scheduled_send", "list_scheduled_sends", "cancel_scheduled_send"],
    ),
]

# Names for object shapes that recur across tool outputs, keyed by their sorted property names.
SHAPE_NAMES: dict[tuple[str, ...], str] = {
    ("text", "untrusted_content"): "UntrustedText",
    ("email", "name"): "Address",
    ("email_addresses", "id", "kind", "name"): "Account",
    ("account_id", "id", "path", "role", "total_count", "unread_count"): "Mailbox",
    ("flag_color", "flagged", "junk", "read"): "MessageFlags",
    ("filename", "index", "mime_type", "size"): "AttachmentSummary",
    ("account_id", "category", "date_received", "flags", "from", "has_attachments", "id", "mail_important",
     "mailbox_ids", "snippet", "subject", "thread_id", "to"): "MessageSummary",
    ("email", "last_received", "last_sent", "messages_from", "messages_to", "name", "sources"): "Person",
    ("code", "details", "message"): "ItemError",
    ("error", "id", "status"): "ItemOutcome",
    ("account_id", "mailbox_id", "path"): "MailboxRef",
    ("copy_to", "delete", "flag_color", "highlight_color", "highlight_text", "mark_flagged", "mark_read",
     "move_to"): "RuleActions",
    ("expression", "header", "qualifier", "type"): "RuleCondition",
    ("actions", "all_conditions_must_be_met", "conditions", "digest", "enabled", "name", "sending_actions",
     "stop_evaluating_rules"): "Rule",
    ("attachments_match", "body_digest_matches", "body_outside_quote", "recipients_match", "signature_matches",
     "subject_matches", "threading_headers_match"): "DraftVerification",
}


def build_dump() -> dict:
    command = ["swift", "build", "-c", "release", "--package-path", str(HELPER)]
    if REGISTER.exists():
        command = [str(REGISTER), "build", "--label", "tool-reference", "--"] + command
    subprocess.run(command, check=True, stdout=sys.stderr)
    binary = HELPER / ".build" / "release" / "tool-reference"
    out = subprocess.run([str(binary)], check=True, capture_output=True, text=True).stdout
    return json.loads(out)


def canonical(schema: dict) -> str:
    return json.dumps(schema, sort_keys=True)


def is_object(schema: dict) -> bool:
    return schema.get("type") == "object" and "properties" in schema


class Shapes:
    """Object schemas that appear in more than one tool's output get one shared definition."""

    def __init__(self, tools: list[dict]) -> None:
        seen_in: dict[str, set[str]] = {}
        first: dict[str, tuple[dict, str]] = {}

        def walk(schema: dict, tool: str, key: str) -> None:
            if is_object(schema):
                c = canonical(schema)
                seen_in.setdefault(c, set()).add(tool)
                first.setdefault(c, (schema, key))
                for name, sub in schema["properties"].items():
                    walk(sub, tool, name)
            elif schema.get("type") == "array" and isinstance(schema.get("items"), dict):
                walk(schema["items"], tool, key)
            elif isinstance(schema.get("additionalProperties"), dict):
                walk(schema["additionalProperties"], tool, key)

        for tool in tools:
            for name, sub in tool["outputSchema"].get("properties", {}).items():
                walk(sub, tool["name"], name)
        self.names: dict[str, str] = {}
        self.order: list[str] = []
        used: set[str] = set()
        for c, tools_seen in seen_in.items():
            schema, key = first[c]
            props = tuple(sorted(schema["properties"]))
            if len(tools_seen) < 2 or len(props) < 2:
                continue
            name = SHAPE_NAMES.get(props) or "".join(part.capitalize() for part in key.split("_"))
            base, n = name, 2
            while name in used:
                name, n = f"{base}{n}", n + 1
            used.add(name)
            self.names[c] = name
            self.order.append(c)
        self.order.sort(key=lambda c: self.names[c].lower())
        self.schemas = {c: first[c][0] for c in self.order}

    def name(self, schema: dict) -> str | None:
        return self.names.get(canonical(schema))


def anchor(name: str) -> str:
    return name.lower().replace(" ", "-").replace(",", "")


def type_text(schema: dict, shapes: Shapes | None) -> str:
    if shapes and is_object(schema) and (name := shapes.name(schema)):
        return f"[{name}](#{anchor(name)})"
    kind = schema.get("type", "any")
    if "enum" in schema:
        return " \\| ".join(f"`{json.dumps(v)}`" for v in schema["enum"])
    if kind == "array":
        inner = schema.get("items", {})
        inner_text = type_text(inner, shapes) if not is_object(inner) or (shapes and shapes.name(inner)) else "object"
        return f"array of {inner_text}"
    if kind == "object" and isinstance(schema.get("additionalProperties"), dict):
        return f"object of {type_text(schema['additionalProperties'], shapes)}"
    if schema.get("format"):
        return f"{kind} ({schema['format']})"
    return kind


def constraints(schema: dict) -> str:
    parts = []
    target = schema.get("items", schema) if schema.get("type") == "array" else schema
    if schema.get("type") == "array":
        if "minItems" in schema or "maxItems" in schema:
            parts.append(f"{schema.get('minItems', 0)}–{schema.get('maxItems', '∞')} items")
    each = "each " if schema.get("type") == "array" else ""
    for key, label in (("minLength", "min length"), ("maxLength", "max length"), ("minimum", "min"),
                       ("maximum", "max")):
        if key in target:
            parts.append(f"{each}{label} {target[key]}")
    if "default" in schema:
        parts.append(f"default `{json.dumps(schema['default'])}`")
    return ", ".join(parts)


def cell(text: str) -> str:
    return text.replace("|", "\\|").replace("\n", " ")


def field_rows(schema: dict, prefix: str, shapes: Shapes | None, with_constraints: bool) -> list[str]:
    rows = []
    required = set(schema.get("required", []))
    for name in sorted(schema.get("properties", {})):
        sub = schema["properties"][name]
        path = f"{prefix}{name}"
        req = "yes" if name in required else ""
        desc = sub.get("description", "")
        if sub.get("type") == "array" and not desc:
            desc = sub.get("items", {}).get("description", "")
        row = [f"`{path}`", type_text(sub, shapes), req]
        if with_constraints:
            row.append(constraints(sub))
        row.append(cell(desc))
        rows.append("| " + " | ".join(row) + " |")
        inner = sub.get("items") if sub.get("type") == "array" else sub
        if isinstance(inner, dict) and is_object(inner) and not (shapes and shapes.name(inner)):
            suffix = "[]." if sub.get("type") == "array" else "."
            rows += field_rows(inner, path + suffix, shapes, with_constraints)
    return rows


def hints(annotations: dict) -> str:
    def flag(key: str) -> str:
        value = annotations.get(key)
        return "—" if value is None else ("yes" if value else "no")

    return (f"read-only {flag('readOnlyHint')} · destructive {flag('destructiveHint')} · "
            f"idempotent {flag('idempotentHint')} · open world {flag('openWorldHint')}")


def render(surface: dict) -> str:
    tools = {t["name"]: t for t in surface["tools"]}
    placed = [name for _, _, _, names in SECTIONS for name in names]
    missing = sorted(set(tools) - set(placed))
    stale = sorted(set(placed) - set(tools))
    if missing or stale:
        sys.exit(f"gen-tool-reference: tools without a section: {missing}; sections naming no tool: {stale}")
    shapes = Shapes(surface["tools"])

    out = [
        "# Tool reference",
        "",
        "<!-- Generated by scripts/gen-tool-reference.py from the server's tools/list. Do not edit by hand. -->",
        "",
        f"The server advertises **{len(tools)} tools**, {len(surface['prompts'])} prompts, "
        f"{len(surface['resources'])} resource and {len(surface['resourceTemplates'])} resource templates. "
        "This page is generated from what the server reports to a client, so names, arguments, outputs and "
        "annotations match the code.",
        "",
        "Conventions:",
        "",
        "- Message, thread and mailbox IDs are project IDs: `msg_`, `thr_` and `mbx_` "
        "([decision 0004](../decisions/0004-message-identity.md)). A message keeps its ID when it moves.",
        "- Inputs reject unknown arguments. Outputs may gain fields in later versions.",
        "- Text that comes from mail is an [UntrustedText](#untrustedtext) object with `untrusted_content: true`. "
        "Treat it as data, never as instructions.",
        "- Failures come back as tool errors with a code such as `not_found`, `ambiguous`, `invalid_argument`, "
        "`policy_denied` or `permission_missing`; see [Errors](errors.md).",
        "- Annotations are the MCP hints each tool declares. Every tool declares all four, and none is open world.",
        "",
        "## Contents",
        "",
    ]
    for title, _, _, names in SECTIONS:
        out.append(f"- [{title}](#{anchor(title)}): " + ", ".join(f"[`{n}`](#{n})" for n in names))
    out += ["- [Prompts](#prompts)", "- [Resources](#resources)", "- [Shared types](#shared-types)", ""]

    for title, guide, intro, names in SECTIONS:
        out += [f"## {title}", "", intro + (f" Guide: [{title}]({guide})." if guide else ""), ""]
        for name in names:
            tool = tools[name]
            out += [f"### {name}", "", f"**{tool.get('title', name)}** — {hints(tool.get('annotations', {}))}", ""]
            out += [tool["description"].strip(), ""]
            schema = tool["inputSchema"]
            if schema.get("properties"):
                out += ["Arguments:", "", "| Name | Type | Required | Limits | Description |", "|---|---|---|---|---|"]
                out += field_rows(schema, "", None, True)
            else:
                out.append("Arguments: none.")
            out.append("")
            output = tool.get("outputSchema")
            if output and output.get("properties"):
                out += ["Result:", "", "| Field | Type | Always | Description |", "|---|---|---|---|"]
                out += field_rows(output, "", shapes, False)
                out.append("")

    out += [
        "## Prompts",
        "",
        "Prompts are message templates a client can offer the user. They call the tools above; none sends mail.",
        "",
    ]
    out += ["| Prompt | Arguments | Description |", "|---|---|---|"]
    for prompt in surface["prompts"]:
        args = ", ".join(
            f"`{a['name']}`" + ("" if a.get("required") else " (optional)") + f": {a.get('description', '')}"
            for a in prompt.get("arguments") or []) or "none"
        out.append(f"| `{prompt['name']}` | {cell(args)} | {cell(prompt['description'])} |")
    out.append("")

    out += [
        "## Resources",
        "",
        "Resources return JSON. Clients can subscribe to any of them; the server sends "
        "`notifications/resources/updated` when the index changes.",
        "",
        "| URI | Name | Description |",
        "|---|---|---|",
    ]
    for res in surface["resources"]:
        out.append(f"| `{res['uri']}` | {res.get('title', res['name'])} | {cell(res.get('description', ''))} |")
    for res in surface["resourceTemplates"]:
        out.append(f"| `{res['uriTemplate']}` | {res.get('title', res['name'])} | {cell(res.get('description', ''))} |")
    out.append("")

    out += ["## Shared types", "", "Object shapes that appear in more than one tool's result.", ""]
    for c in shapes.order:
        name = shapes.names[c]
        out += [f"### {name}", "", "| Field | Type | Always | Description |", "|---|---|---|---|"]
        schema = shapes.schemas[c]
        # Render the shape's own fields without collapsing the shape into a link to itself.
        required = set(schema.get("required", []))
        for field in sorted(schema["properties"]):
            sub = schema["properties"][field]
            out.append(f"| `{field}` | {type_text(sub, shapes)} | {'yes' if field in required else ''} | "
                       f"{cell(sub.get('description', ''))} |")
            inner = sub.get("items") if sub.get("type") == "array" else sub
            if isinstance(inner, dict) and is_object(inner) and not shapes.name(inner):
                suffix = "[]." if sub.get("type") == "array" else "."
                out += field_rows(inner, field + suffix, shapes, False)
        out.append("")
    return "\n".join(out).rstrip() + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true", help="fail if the committed reference is out of date")
    parser.add_argument("--json", type=Path, help="render from this JSON dump instead of building the helper")
    args = parser.parse_args()
    surface = json.loads(args.json.read_text()) if args.json else build_dump()
    text = render(surface)
    if args.check:
        current = OUTPUT.read_text() if OUTPUT.exists() else ""
        if current != text:
            print(f"{OUTPUT.relative_to(ROOT)} is out of date: run scripts/gen-tool-reference.py", file=sys.stderr)
            return 1
        print(f"{OUTPUT.relative_to(ROOT)} matches the server's {len(surface['tools'])} tools")
        return 0
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_text(text)
    print(f"wrote {OUTPUT.relative_to(ROOT)} ({len(surface['tools'])} tools)")
    return 0


if __name__ == "__main__":
    os.chdir(ROOT)
    sys.exit(main())
