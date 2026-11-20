# Versioning

Apple Mail MCP follows Semantic Versioning (decision 0009).

- **Major:** breaks the MCP tool surface (removed or renamed tools, parameters or result fields), the XPC protocol version, the message identity schemes in decision 0004, or the on-disk index in a way that cannot migrate.
- **Minor:** adds tools, optional parameters, result fields, settings, or supported macOS versions without breaking existing clients.
- **Patch:** fixes that restore documented behavior.

Before 1.0, minor releases may break compatibility; each break is listed in `CHANGELOG.md`.

The canonical version is the contents of `VERSION`. Tooling and `server_status` read it; do not hard-code a version elsewhere.

## Independent versions

These keep their own versions and are pinned in `.agents/project/formal-resources.json`:

- the MCP specification revision the server implements
- the XPC envelope version (`XPCProtocol`)
- identity scheme prefixes (`m1`, `t1`, `b1`) and the send-digest scheme (`d1`)
- the index schema version (`MailIndex` migrations)
- the Formal Project Bootstrap release (`.agents/bootstrap/VERSION`)

A release of this project never implies that any of them changed. A change to one of them is called out in the changelog.

## Releases

Bump `VERSION` last: rebase on `main`, take the next free version, and put the changelog section at the top. Releases are signed and notarized on the owner's machine (decision 0009).
