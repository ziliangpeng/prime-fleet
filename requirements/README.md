# Requirements

`requirements/` is the single source of truth for what Prime Fleet does. Issues and PRs reference these
files by section; they do not restate or change them. Each requirement has a status:

- `CONFIRMED` — agreed by the owner; implement as written.
- `PROPOSED` — the designer's choice; implement as written unless an Issue changes it.
- `OPEN` — not decided; do not implement behaviour that depends on it.

Files:

- `product.md` — what the user sees and does.
- `architecture.md` — data sources, components, build and test.
- `milestones.md` — milestone map and the M1 issue breakdown.
