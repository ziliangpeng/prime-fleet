# Requirements

`requirements/` is the single source of truth for Prime Fleet requirements. Issues and PRs
reference the affected sections and update this directory when the requirements change.

- [Product](product.md) defines the interface and user-visible behaviour.
- [Architecture](architecture.md) defines component boundaries, protocol, and persistence.
- [Milestones](milestones.md) records the original delivery plan. It is historical and does
  not override the product or architecture requirements.

## Approved requirements not yet implemented

The following clauses specify target behaviour, not claims about the current release:

| Requirement | Sections |
|---|---|
| Distinguish a reliably reported child task result from worker liveness; never infer completion from idleness or unload. | P10, A4 |
| Mark unread only for a completed assistant reply; mark it seen only when shown in the foreground. | P4, A6 |
| Do not automatically prune saved main-conversation voice clips, even when older configuration includes a count cap. | P6, A6 |
| Preserve an explicit bot Effort preference across rebirth, not a computed default or pending write. | P5, A6 |
| Confirm archive while the root or a descendant is working, and provide a separate entry for previous and retired bot roots. | P4, P12, A4, A6 |
