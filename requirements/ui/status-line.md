# Status line

The compact metadata and control bar beneath the composer showing the selected session's model, thinking level, Agent Effort, activity detail, subagent count, heartbeats, queue counts, context usage, and `/btw` toggle.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentComposer`, `StatusLineHoverTooltip`, `AgentEffortMenu`; `FleetCore`: `SessionStatus`, `HoverTooltipState`, `ContextStats`, `StatusActions` |

## 1. Purpose and boundaries

- Owns: status line item list and display formats, `ctx` warning threshold (>= 80%), 250 ms hover bubble and native fallback tooltip, `⑂` item forms/colors/tooltip, heartbeat readout and read-only popover, model/thinking/Agent Effort menus, context-window shrink warning dialog, and read-only thinking labels.
- Does not own: daemon `set_model`, `set_thinking_level`, `get_session_stats`, and `heartbeats_changed` refresh contracts → [Session controls](../system/session-controls.md).
- Does not own: Agent Effort defaults, provenance, conversion promotion, and thinking-level sync → [Agent Effort](../system/agent-effort.md).
- Does not own: Side Question mode toggle behavior → [Side questions](side-questions.md).
- Does not own: subagent tree construction and failure tracking → [Subagents](../system/subagents.md).

## 2. Model

```
[Model ▾] [Thinking ▾] [⚡ Interactive ▾]  running tools  [⑂ 2]  [cron]  queued  ctx 103k / 300k (34%)  [/btw]
```

Items that are false or empty are omitted.

| Item | Format / readout | Interactive | Notes |
|---|---|---|---|
| Model | `model.name`, falling back to `model.id` | Menu when editable; read-only offline | Shown offline when model is known |
| Thinking level | Selectable level, or read-only `always on`, `none`, `backend decides`, `unknown` | Menu when selectable; read-only otherwise | Shown offline when known; derived from model metadata even without `thinkingLevel` |
| Agent Effort | `⚡ Interactive`, `⚖️ Balanced`, `🔬 Deep` (checkmark on current tier) | Menu always shown, even offline or with no daemon status | Never switches models |
| Activity detail | Most specific state: `compacting`, `quota parked`, `running bash`, `running tools`, `streaming` | Read-only | Shown when active |
| Subagents (`⑂`) | `⑂ N` (running, accent), `⑂ M idle` (none running, secondary text), `⑂ 0` (dim) | Click toggles [Inspector](inspector.md) | Retained while root is offline if root has children; unopened failure tints `⑂` red (takes precedence) |
| Heartbeats / cron | One active job: label + schedule when known; multiple jobs: count | Click opens read-only popover listing active jobs | Includes agent-owned heartbeats not flagged by the roster |
| Queued messages | Queued count plus steering / follow-up counts | Read-only | Shown when nonzero |
| Context (`ctx`) | `ctx 103k / 300k (34%)` | Non-interactive hover bubble (~250 ms) | Warning color at `>= 80%` of window; hidden when daemon omits stats; cumulative tokens/cost never shown inline |
| `/btw` toggle | `/btw` button | Click toggles [Side questions](side-questions.md) | Slate-teal when active, muted when inactive ([Visual design](visual-design.md)) |

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Context normal | `ctx` usage `< 80%` | Standard color `ctx <used> / <window> (<pct>%)` | Usage reaches `>= 80%` or stats absent |
| Context warning | `ctx` usage `>= 80%` | Warning color on `ctx` item | Usage drops below `80%` (e.g. compaction or larger model) |
| Context hover bubble | Pointer hovers over `ctx` for ~250 ms | Custom, non-interactive bubble above the status line: `Session total: 257k in / 2.4k out · $0.29` (cost shown only when reported) | Pointer leaves `ctx` |
| Native fallback tooltip | `ctx` is absent | Status line's native tooltip shows the same session totals | `ctx` becomes available |
| Thinking read-only | Fixed thinking (`always on`), off-only (`none`), routing alias (`backend decides`), or no levels available (`unknown`) | Non-menu label; if multiple levels are selectable but `off` is not, indicates `always on` without offering an off choice | Model changes to one with selectable levels |
| Model shrink confirmation | User picks a model whose known `contextWindow` is smaller than current `contextUsage.tokens` | Warning dialog naming both sizes before sending `set_model` | User confirms (sends `set_model`) or cancels |
| Heartbeat popover open | User clicks the heartbeat item | Read-only popover listing active jobs; refreshes on open and on `heartbeats_changed` ([Session controls](../system/session-controls.md)) | Popover dismissed |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Pick model in Model menu | Target `contextWindow` unknown, or `>= contextUsage.tokens`, or current context size unknown | Sends daemon `set_model` immediately with no dialog, refreshes roster and thinking levels; refusal shows as an error line ([Session controls](../system/session-controls.md)) |
| Pick smaller-window model | Target `contextWindow` known and `< contextUsage.tokens` | Shows warning dialog naming both sizes; sends `set_model` only on confirm |
| Pick thinking level | Model has selectable thinking levels | Sends `set_thinking_level` immediately (non-destructive, no dialog) and refreshes roster; refusal shows as an error line |
| Pick Agent Effort tier | Any selected session (online or offline) | Saves tier (`⚡ Interactive`, `⚖️ Balanced`, or `🔬 Deep`); adjusts thinking level when online with confirmed selectable levels, without switching models ([Agent Effort](../system/agent-effort.md)) |
| Hover `⑂` item | Subagent toggle visible | Tooltip lists running and idle totals with up to five names each, a `+M more` suffix if needed, the unopened failure notice when applicable, and the panel shortcut (`Cmd+Option+I`) |
| Click `⑂` item | Root session selected | Toggles the right-side [Inspector](inspector.md) without stealing composer focus |
| Click heartbeat item | Active heartbeats present | Opens read-only heartbeat popover and triggers refresh |

## 5. Edge cases and invariants

- **Offline resilience**: offline rows still show known model, read-only thinking readout, Agent Effort menu, and roster-driven `⑂` toggle.
- **Older daemons**: optional stats fields degrade cleanly — missing context stats simply hide `ctx` and expose totals via the native fallback tooltip.
- **Unknown sizes never block**: an unknown target `contextWindow` or unknown current context size never blocks a model switch.
- **Thinking override independence**: using the thinking picker overrides the thinking level without changing the saved Agent Effort tier ([Agent Effort](../system/agent-effort.md)).

## 6. Unshipped approved targets

- **Target T1 (not shipped).** Keep a reliably reported child task result separate from worker liveness in subagent status readouts (see [Subagents](../system/subagents.md)). Listed in [targets](../targets.md).
- **Target T4 (not shipped).** Keep an explicit bot Agent Effort preference across verified rebirth and rename (see [Agent Effort](../system/agent-effort.md)). Listed in [targets](../targets.md).

## 7. Related components

- [Composer](composer.md) — sits directly above the status line.
- [Popovers](composer/popovers.md) — `/model` and `/thinking` share the same switch actions and warning dialog.
- [Inspector](inspector.md) — toggled by the `⑂` item.
- [Side questions](side-questions.md) — toggled by the `/btw` button.
- [Session controls](../system/session-controls.md) — daemon commands, stats fetch cadence, and heartbeat refresh.
- [Agent Effort](../system/agent-effort.md) — tier defaults, provenance, and thinking sync.
- [Subagents](../system/subagents.md) — tree counts and unopened failure state.
