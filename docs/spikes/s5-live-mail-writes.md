# Mail scripting findings

Public technical summary. Historical host details and personal measurements are omitted.

NSAppleScript execution is serialized on the main thread; callers must not block that thread awaiting the runner. A timeout does not prove a Mail event did not execute. Mail can save drafts asynchronously, and read-back must verify identity and requested fields. Local mailboxes have no account object. Mailbox deletion can fail despite successful rename. Scripted bodies may be wrapped by Mail, so reply rendering and threading require separate verification. Never use whole-inbox body scans as a write locator. Existing uncertain writes must not be retried without reconciliation.

These notes are not new live-Mail verification. Live qualification requires the isolated environment in [decision 0008](../decisions/0008-test-environment.md).
