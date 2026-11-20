# Summary

[Introduction](README.md)

# User guide

- [Getting started](guide/getting-started.md)
- [Connecting clients](guide/clients.md)
- [Permissions](guide/permissions.md)
- [Configuration](guide/configuration.md)
- [Search syntax](guide/search.md)
- [Features](guide/features.md)
- [Privacy and security](guide/privacy-security.md)
- [Troubleshooting](guide/troubleshooting.md)

# Reference

- [Tools, prompts and resources](reference/tools.md)
- [Errors](reference/errors.md)

# Contributing

- [Development](contributing/development.md)
- [Architecture](contributing/architecture.md)
  - [Read and write walkthrough](diagrams/request-flow/README.md)
  - [Core package map](diagrams/README.md)
- [Decision records](decisions/README.md)
  - [0001 Native Swift architecture](decisions/0001-native-swift-architecture.md)
  - [0002 Send and delete policy](decisions/0002-send-and-delete-policy.md)
  - [0003 Out-of-band send confirmation](decisions/0003-out-of-band-send-confirmation.md)
  - [0004 Message identity](decisions/0004-message-identity.md)
  - [0005 Index and sync](decisions/0005-index-and-sync.md)
  - [0006 Process topology](decisions/0006-process-topology.md)
  - [0007 Dependencies and toolchain](decisions/0007-dependencies-and-toolchain.md)
  - [0008 Test environment](decisions/0008-test-environment.md)
  - [0009 CI and release](decisions/0009-ci-and-release.md)
  - [0010 Signing identity and bundle IDs](decisions/0010-signing-identity-and-bundle-ids.md)
  - [0011 MIME parser and SDK dependency graph](decisions/0011-mime-parser-and-sdk-dependency-graph.md)
  - [0012 Gmail write parity](decisions/0012-gmail-write-parity.md)
  - [0013 Reply text placement](decisions/0013-reply-text-placement.md)
  - [0014 Attachment content in the send digest](decisions/0014-attachment-content-in-send-digest.md)
  - [0015 Scripted body wrapper](decisions/0015-scripted-body-wrapper.md)
  - [0016 Account addresses](decisions/0016-account-addresses.md)
  - [0017 Send confirmation channel](decisions/0017-send-confirmation-channel.md)
  - [0018 Standing changes, permissions, scheduled send](decisions/0018-standing-changes-permissions-scheduled-send.md)
  - [0019 Index v3 and change cursor](decisions/0019-index-v3-and-change-cursor.md)
  - [0020 Mail rules](decisions/0020-mail-rules.md)
  - [0021 People and Contacts](decisions/0021-people-and-contacts.md)
  - [0022 Follow-up and snooze](decisions/0022-follow-up-and-snooze.md)
  - [0023 Signatures, templates, scheduled send](decisions/0023-signatures-templates-scheduled-send.md)
  - [0024 Triage intelligence](decisions/0024-triage-intelligence.md)
  - [0025 Calendar invites](decisions/0025-calendar-invites.md)
  - [0026 App Store edition](decisions/0026-app-store-edition.md)
  - [0027 Standing Inbox cleanups](decisions/0027-standing-cleanups.md)

# Project records

- [Requirements (PRD)](PRD.md)
- [Plan](PLAN.md)
- [Spike reports]()
  - [S1 TCC attribution](spikes/s1-tcc-attribution.md)
  - [S2 XPC peer signing](spikes/s2-xpc-peer-signing.md)
  - [S3–S4 Real Mail read](spikes/s3-s4-real-mail-read.md)
  - [S5 Live Mail writes](spikes/s5-live-mail-writes.md)
  - [S7 SQLite FTS5](spikes/s7-sqlite-fts5.md)
  - [S8 MIME parser](spikes/s8-mime-parser.md)
  - [S6 MailKit events](spikes/s6-mailkit-events.md)
  - [S10 Swift SDK server](spikes/s10-swift-sdk-server.md)
  - [S11 Shortcuts bridge](spikes/s11-shortcuts-bridge.md)

- [Public source snapshot](contributing/public-snapshot.md)

- [Organize receipts and recovery](contributing/organize-timeout-recovery.md)
- [0028 Durable organize receipts](decisions/0028-organize-operation-journal.md)
- [0029 Coordinated journal rollout](decisions/0029-coordinated-journal-rollout.md)
