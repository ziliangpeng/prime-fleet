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
| [Rebirth button look](#rebirth-button-look) | Mockup C |

## Rebirth button look

The product owner chose mockup C for the Rebirth button: a quiet chip beside the `ctx` item that turns amber at high context. The behaviour (placement, color tokens, threshold, which rows offer it, confirmation, sending) is owned by [Status line](status-line.md), [Identity](../system/identity.md) and [Sending](../system/sending.md); this page only records the choice.
