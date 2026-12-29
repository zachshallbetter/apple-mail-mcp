# Decision records

Every choice that adds a capability, a permission, a dependency, a stored format or an identity scheme is written up here before it is built: the question, the evidence, the options with their costs, a recommendation, and what it unblocks. The maintainer accepts or rejects each one, and the status line records the answer.

A record is not rewritten once accepted. A later record amends or supersedes it and says so in its status.

| # | Decision | Status |
|---|---|---|
| [0001](0001-native-swift-architecture.md) | Native Swift architecture: host app, shim and MailKit extension in Swift | accepted |
| [0002](0002-send-and-delete-policy.md) | Send and delete policy for v1: drafts plus gated send, no permanent deletion | accepted; confirmation amended by 0003 |
| [0003](0003-out-of-band-send-confirmation.md) | Out-of-band send confirmation in a native dialog the model can't answer | accepted |
| [0004](0004-message-identity.md) | Canonical message, thread and mailbox identity | accepted |
| [0005](0005-index-and-sync.md) | The project's own index and how it syncs with Mail | accepted |
| [0006](0006-process-topology.md) | Process topology, XPC and permission identity: app, launch agent, shim | accepted in principle, confirmed by spikes S1 and S2 |
| [0007](0007-dependencies-and-toolchain.md) | Dependencies and toolchain | accepted; amended by 0011 |
| [0008](0008-test-environment.md) | Test environment for live-Mail work: a separate macOS user | accepted |
| [0009](0009-ci-and-release.md) | CI and release policy: the local check is the check of record | accepted |
| [0010](0010-signing-identity-and-bundle-ids.md) | Signing identity and bundle identifiers | accepted |
| [0011](0011-mime-parser-and-sdk-dependency-graph.md) | In-house MIME reader; the full MCP SDK dependency graph | accepted |
| [0012](0012-gmail-write-parity.md) | Gmail-level write and send parity: trusted recipients, mailbox management | accepted |
| [0013](0013-reply-text-placement.md) | Keeping reply and forward text outside Mail's quote | superseded by 0015 |
| [0014](0014-attachment-content-in-send-digest.md) | Attachment contents in the send confirmation digest | accepted, implemented |
| [0015](0015-scripted-body-wrapper.md) | Living with Mail's wrapper around scripted message text | accepted, implemented |
| [0016](0016-account-addresses.md) | Where `list_accounts` gets each account's addresses | accepted, implemented |
| [0017](0017-send-confirmation-channel.md) | How the agent asks the app to confirm a send | accepted |
| [0018](0018-standing-changes-permissions-scheduled-send.md) | Standing changes, extra permissions and scheduled send | accepted |
| [0019](0019-index-v3-and-change-cursor.md) | Index v3: list, reply and urgency fields, and a change cursor | accepted |
| [0020](0020-mail-rules.md) | Mail rules: tools, allowed actions and their confirmation | accepted |
| [0021](0021-people-and-contacts.md) | People: correspondents from the index and lookup in Contacts | accepted |
| [0022](0022-follow-up-and-snooze.md) | Follow-up and snooze | accepted |
| [0023](0023-signatures-templates-scheduled-send.md) | Signatures, templates and scheduled send | accepted |
| [0024](0024-triage-intelligence.md) | Triage intelligence | accepted |
| [0025](0025-calendar-invites.md) | Calendar invites | accepted; answering left out after its live check failed |
| [0026](0026-app-store-edition.md) | App Store edition | accepted; no store edition after spike S11 failed |
| [0027](0027-standing-cleanups.md) | Standing Inbox cleanups | accepted |
| [0028](0028-organize-operation-journal.md) | Durable organize operation receipts | accepted |
| [0029](0029-coordinated-journal-rollout.md) | Coordinated journal rollout and rollback | proposed |

## Spike reports

Spikes answer a feasibility question with evidence before a decision depends on it.

| Spike | Question |
|---|---|
| [S1](../spikes/s1-tcc-attribution.md) | Which process macOS holds responsible for Full Disk Access and Automation |
| [S2](../spikes/s2-xpc-peer-signing.md) | Code-signing checks between the shim and the agent over XPC |
| [S3–S4](../spikes/s3-s4-real-mail-read.md) | Reading Mail's real data: the Envelope Index and message files |
| [S5](../spikes/s5-live-mail-writes.md) | Live writes through Mail's scripting interface |
| [S7](../spikes/s7-sqlite-fts5.md) | SQLite FTS5 for the index |
| [S8](../spikes/s8-mime-parser.md) | The MIME parser |
| [S6](../spikes/s6-mailkit-events.md) | MailKit message events to the agent |
| [S10](../spikes/s10-swift-sdk-server.md) | The MCP Swift SDK as a server |
| [S11](../spikes/s11-shortcuts-bridge.md) | Driving Mail through Shortcuts and Mail's App Intents |

## Writing a new record

Copy the shape of a recent record: a title `# NNNN — Title`, a `**Status:**` line, then **Question**, **Evidence**, **Options** (each with its costs), **Recommendation** and **Unblocks**. Number it after the highest existing record. Propose it in a pull request on its own, before the code that depends on it, and add it to this table.
