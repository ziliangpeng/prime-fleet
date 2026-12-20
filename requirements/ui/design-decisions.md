# UI design decisions

Record of UI design options the product owner explicitly chose from presented alternatives. Later Issues, mockups, and reviews follow a recorded choice instead of reopening it.

This is a record page, not a component page: it uses no component template and owns no runtime behaviour. Every rule a decision touches (thresholds, palette tokens, semantics, which rows offer an action) stays in its owning page; a decision links to those pages and never restates them.

## Inclusion rule

- Records only options the product owner explicitly chose from presented alternatives.
- Records the chosen option and the visible attributes that define it.
- Does not record rejected alternatives, rationale, discussion summaries, dates, issue tags, or where the mockups live — git and Issues hold that history.
- Never restates a rule owned by another page (ownership rule in the [requirements index](../README.md)).

## Decisions

| Decision | Chosen option |
|---|---|
| [Rebirth button look](#rebirth-button-look) | Mockup C: quiet `ink-3` chip beside `ctx`, always visible, amber at `>= 80%` context |

## Rebirth button look

The Rebirth button is a small chip in the status line beside the `ctx` item:

- **Always visible** — not hover-only, and not conditional on high context.
- **Quiet at rest** — `ink-3` foreground ([Visual design](visual-design.md)), no accent fill, no strong prominence.
- **Amber at high context** — turns amber when context usage reaches `>= 80%`, reusing the warning threshold and color owned by [Status line](status-line.md).
- Which rows offer Rebirth, and what Rebirth does, are owned by [Identity](../system/identity.md) and [Session lifecycle](../system/session-lifecycle.md); this decision fixes only the button's look and visibility.
