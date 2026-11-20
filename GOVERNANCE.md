# Governance

Apple Mail MCP grows by evidence, not by accumulation. The maintainer holds release and decision authority. Automation may prepare, verify and recommend; it does not manufacture approval.

## Change classes

- **Correction:** restores documented behavior. A pull request with tests.
- **Capability:** adds a tool, setting, module or check within accepted decisions. A pull request that names its work item.
- **Decision change:** changes the tool surface, a storage format, a permission, the identity or digest schemes, the send or delete policy, a dependency, or the process topology. It needs a memo in `docs/decisions/` (question, options with costs, recommendation, what it unblocks) and the maintainer's acceptance before code depends on it.

## Anti-bloat test

Before adding a concept, check whether an existing tool, setting or module can carry it. New abstractions without an observed need stay proposals.

## Evidence

A change states the problem it closes and how it was verified. Claims about performance, compatibility or Mail behavior cite a recorded run in `.agents/records/evidence.jsonl` or a spike report in `docs/spikes/`.

## Authority

When sources disagree, `AGENTS.md` §1 sets the order. File a contradiction issue rather than reconciling silently.
