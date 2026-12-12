# Session controls

Session-scoped status queries, heartbeat retrieval, model and thinking-level switching, and the slash-command skill catalog.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `StatusActions`, `ContextStats`, `SlashCommand`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: data-fetching rules for session stats and heartbeats, `set_model` and `set_thinking_level` switch policies, post-switch metadata refresh and cache invalidation, and `get_commands` skill discovery.
- Does not own: status-line rendering, formatting, tooltips, and menus → [Status line](../ui/status-line.md).
- Does not own: slash popover interaction and filtering → [Popovers](../ui/composer/popovers.md).
- Does not own: Agent Effort tiers and automatic thinking-level mapping → [Agent effort](agent-effort.md).
- Does not own: roster refresh cadence → [Roster](roster.md).

## 2. Model

Data sources feeding session controls and the status line:

| Data | Source | Refresh trigger | Optional / fallback |
|---|---|---|---|
| Model, thinking level, activity detail, subagents, registered cron, queued / steering / follow-up counts | Daemon `list` row | Roster refresh ([Roster](roster.md)) and post-switch refresh | Fields are optional for older daemons |
| Context size (`contextUsage.tokens`) and session totals | Read-only session-scoped `get_session_stats` | On select/attach, and after `turn_end`, `agent_end`, or compaction of the attached session (no other polling) | Missing context field hides the context item |
| Available models and `contextWindow` | Daemon `get_available_models` | Catalog fetch; invalidated on successful app model switch | `contextWindow` is optional |
| Active heartbeats (including agent-owned jobs not flagged by the roster) | Daemon heartbeat query | On select/attach, on `heartbeats_changed` (whether or not the popover is open), and when the popover opens | Empty list hides the item |
| Session skills (`/skill:<name>`) | Daemon `get_commands` | Slash-command catalog fetch | Unsupported or failed query leaves skills out |

## 3. States and transitions

| Operation | Precondition | Action | Post-state |
|---|---|---|---|
| Switch model (immediate) | Online session; target `contextWindow` is unknown, current context size is unknown, or `contextWindow >= contextUsage.tokens` | Send `set_model` immediately without confirmation | On success: invalidate older catalog results, refresh roster, refresh thinking levels from new model metadata (reattach if metadata is missing). On refusal: show error line. |
| Switch model (smaller window) | Online session; target `contextWindow` is known and smaller than `contextUsage.tokens` | Present warning confirmation naming both sizes; send `set_model` only on confirm | Same post-switch refresh as immediate switch; cancel leaves model unchanged. |
| Switch thinking level | Online session; model has selectable thinking levels (not read-only) | Send `set_thinking_level` immediately without confirmation | On success: refresh roster. On refusal: show error line. |

## 4. Interactions and contracts

### Model and thinking-level switching

- Both the status-line menus ([Status line](../ui/status-line.md)) and the composer `/model` and `/thinking` pickers ([Popovers](../ui/composer/popovers.md)) invoke the same switch actions.
- `set_model` is sent immediately unless the target model's optional `contextWindow` from `get_available_models` is known and strictly smaller than the session's current `contextUsage.tokens` from `get_session_stats`. Unknown `contextWindow` or unknown context size never blocks a switch.
- `set_thinking_level` is non-destructive and never shows a confirmation dialog. It is disabled for read-only models (fixed thinking, off-only, routing aliases, or unknown levels).
- Because the daemon emits no session event after `set_model` or `set_thinking_level`, the app triggers a roster refresh after either switch.
- After a model switch, refresh the available thinking levels from the new model's metadata. If both the switch response and the model catalog lack thinking-level metadata, reattach to the session to obtain a fresh snapshot.

### Stats, heartbeats, and skills

- `get_session_stats` is strictly event-driven (select/attach, `turn_end`, `agent_end`, compaction) with no independent polling timer.
- Heartbeat queries include agent-owned heartbeats even when not flagged on the roster row, and refresh on `heartbeats_changed` regardless of whether the heartbeat popover is open.
- `get_commands` populates `/skill:<name>` entries for the slash popover; if the daemon does not support `get_commands` or the request fails, skills are omitted without erroring the popover.

## 5. Edge cases and invariants

- **Catalog invalidation**: a successful app model switch invalidates older model-catalog results; a retry or follow-up check cannot rely on the last good roster's previous model while confirmation is still pending.
- **Older-daemon compatibility**: optional fields in `list`, `get_session_stats`, `get_available_models`, and `get_commands` degrade gracefully by omitting unavailable UI items rather than failing.
- **No extra polling**: neither `get_session_stats` nor heartbeat retrieval adds a background polling loop beyond the defined triggers.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Status line](../ui/status-line.md) — displays model, thinking, activity, context, totals tooltip, and heartbeat popover.
- [Popovers](../ui/composer/popovers.md) — invokes model/thinking switches via `/model` and `/thinking` and lists skills from `get_commands`.
- [Agent effort](agent-effort.md) — maps effort tiers to `set_thinking_level` and shares catalog-invalidation rules.
- [Roster](roster.md) — supplies base status fields and processes post-switch refreshes.
- [Daemon client](daemon-client.md) — transports `get_session_stats`, `get_available_models`, `set_model`, `set_thinking_level`, `get_commands`, and `heartbeats_changed`.
