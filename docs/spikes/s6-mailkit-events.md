# MailKit events

Public technical summary. Historical host details and personal measurements are omitted.

MailKit can deliver Message-ID notifications through a signed app-group Mach service. Index visibility may lag an event. Extension entry points require correct Swift isolation, and crashes can affect later event delivery. Changed service registrations and duplicate development copies need explicit release qualification. Personal message timings and host state are omitted.

These notes are not new live-Mail verification. Live qualification requires the isolated environment in [decision 0008](../decisions/0008-test-environment.md).
