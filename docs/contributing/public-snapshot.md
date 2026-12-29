# Public source snapshot

This repository starts from a single source snapshot. Earlier private development
history and operational evidence are not part of the public Git ancestry.
Copyright, licensing, implementation, synthetic fixtures and accepted design
requirements are retained. Historical decision evidence and host-specific reports
are condensed or omitted; they are not claims of verification on this snapshot.

The vendored bootstrap attribution template has one privacy edit, recorded in
`.agents/project/vendor-patches.json`. The upstream release manifest remains
unchanged and describes the upstream files, not that locally modified template.

The configured public bundle prefix and developer team identifier are retained for
source fidelity. They are not signing credentials. Contributors use their own
`Config/Local.xcconfig`; no certificate or private configuration is included.

Subsequent changes from private development must be ported as reviewed source
patches, never merged or cherry-picked with private ancestry. Review new docs,
fixtures, commit identities and reachable objects before any public push.

The initial public root does not include the durable organize-operation fix; subsequent candidates must qualify that change separately.
Timeouts can leave uncertain write outcomes; do not retry a timed-out organize batch
without checking its actual state. Publication is not installation or deployment
approval, and this snapshot has not been qualified for a live-Mail rollout.
