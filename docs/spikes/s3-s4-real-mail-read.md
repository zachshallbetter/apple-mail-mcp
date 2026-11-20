# Mail schema and read path

Public technical summary. Historical host details and personal measurements are omitted.

For the supported V10 adapter, messages.global_message_id joins message_global_data. The subject prefix is stored separately. Junk state is represented in message flags. Mailbox URLs and message-file names require version-specific handling. Adapter fingerprints fail closed for unknown schemas. No mailbox measurements or copied messages are included here.

These notes are not new live-Mail verification. Live qualification requires the isolated environment in [decision 0008](../decisions/0008-test-environment.md).
