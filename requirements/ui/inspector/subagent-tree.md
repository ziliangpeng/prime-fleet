# Subagent tree

The hierarchical tree view inside the inspector's Subagents tab showing the selected root session's descendants, status indicators, live durations, quiet-child disclosure, and name filter.

| | |
|---|---|
| Parent | [Inspector](../inspector.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentPanel`, `SubagentLinePresentation`; `FleetCore`: `SubagentTree` |

## 1. Purpose and boundaries

- Owns: panel header counts (`N running · M idle`), tree row anatomy (status, name, model and thinking chips, duration) and duration formatting, indentation, always-visible node rules, per-parent quiet-children disclosure, > 20 quiet-descendants name filter, `No subagents` empty state, 1-second live ticking UI lifecycle, tree keyboard navigation (`Up`/`Down`/`Return`/`Esc`), and matching help/VoiceOver labels.
- Does not own: inspector visibility, placement, tabs, and resize → [Inspector](../inspector.md).
- Does not own: child conversation/summary view rendered in the main pane → [Subagent view](../conversation/subagent-view.md).
- Does not own: status color palette rules → [Visual design](../visual-design.md).
- Does not own: roster-only tree construction, status-axis derivation, duration math, and failure-dot clearing → [Subagents](../../system/subagents.md).

## 2. Model

```
+--------------------------------------------+
| 2 running · 3 idle                         |  Header counts
| [Filter quiet subagents...]                |  Shown when > 20 quiet descendants
+--------------------------------------------+
| ● root-session   model  off         1d 0h  |  Root row
|   ● worker-a     model  high      12m 04s  |  Indented child (running)
|   ● worker-b     model             1m 18s  |  Indented child (failed)
|     ○ grand-c           low           42s  |  Grandchild without a model
|   ▸ 1 idle · 2 unloaded                    |  Quiet-children disclosure (per parent)
+--------------------------------------------+
```

- **Header counts**: displays `N running`, appending ` · M idle` in secondary text when `M` is nonzero (counting all running and idle descendants, with scope explained in help).
- **Row anatomy**:
  - **Status dot**: solid green dot = Active, solid red dot = Failed, hollow/dim neutral = Idle / unloaded (classification in [Subagents](../../system/subagents.md); colors in [Visual design](../visual-design.md)).
  - **Name**: middle-truncated.
  - **Model**: read-only chip with the short model label, when present.
  - **Thinking level**: read-only chip styled like the model chip, immediately after it, or alone if no model is reported. Show the reported level (including `off`) without a prefix. Missing, blank, or unrecognized levels show no chip.
  - **Duration**: tabular-digit display of the elapsed or frozen span computed by [Subagents](../../system/subagents.md). Below 24 hours, retain whole seconds (`42s`, `1m 05s`, `1h 05m 09s`). From 24 hours on, show whole days and remaining whole hours without rounding (`1d 0h`, `2d 5h`).
- **Quiet-children disclosure**: per-parent inline chevron header placed before its controlled rows, counting loaded idle and unloaded workers separately (no `+` prefix; same label and position when toggled), with native button label and expanded/collapsed accessibility value. Counts exclude any already-visible selected or required ancestor nodes.
- **Name filter**: case-insensitive filter shown above 20 quiet descendants.
- **Empty state**: a root without children shows `No subagents`.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Empty | Root has no children in the tree | Shows `No subagents` | Child appears in roster |
| Quiet children folded | Default for a parent's non-running, non-failed, non-selected direct children (not required as ancestors) | Stable chevron header counting loaded idle and unloaded separately before controlled rows | User activates disclosure or enters a filter query |
| Quiet children expanded | User activates parent's quiet-children disclosure | Rotates chevron and reveals controlled rows directly below, one level deeper (loaded idle before unloaded, newest first within each group) | User collapses disclosure |
| Filtered | > 20 quiet descendants and non-empty filter text | Case-insensitive name filter reveals matching quiet rows and their ancestors with no fold, without hiding running, failed, or selected nodes | Filter cleared |
| Live ticking | Inspector panel visible and worker is loaded ([Subagents](../../system/subagents.md)) | Refreshes displayed duration every second without emitting live accessibility announcements | Panel hidden or worker unloads (ticks pause/stop) |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click row | Any tree row | Selects node as the main pane's view target (root returns directly to root conversation; child opens [Subagent view](../conversation/subagent-view.md)) |
| `Up` / `Down` | Subagent tree has keyboard focus | Moves visible cursor through tree rows (including fold headers) |
| `Return` | Subagent tree has keyboard focus | Selects the focused node, or toggles a focused quiet-children fold |
| `Esc` | Subagent tree has keyboard focus | Leaves tree focus without closing the inspector panel ([Keyboard](../keyboard.md)) |

## 5. Edge cases and invariants

- **Always-visible nodes**: running, failed, and selected nodes — and every ancestor needed to reach them — stay visible and are never hidden by folding or filtering.
- **Narrow rows**: keep one line and reserve room for a readable name and unbroken duration, accounting for indentation. Tail-truncate the model chip as needed; defer the thinking chip before deferring the model chip when there is not room for both.
- **Chip help and VoiceOver**: expose the labeled full value of each visible chip, even when its text is clipped. Put the labeled full values of deferred chips in the row name's help and VoiceOver label instead, so each known value is spoken once. Missing or unrecognized values are silent.
- **Matching semantics across surfaces**: status help/VoiceOver descriptions and duration help/accessibility labels match between tree rows and the child header ([Subagent view](../conversation/subagent-view.md)). Unloaded durations are labeled as approximate time from creation to last activity (not completion time or work duration).
- **No live accessibility chatter**: 1-second duration ticks never attach live accessibility announcements.
- **No extra polling**: 1-second ticking is purely local and never increases daemon roster polling.
- **Preview identity**: final-answer previews captured from a parent's child-terminal notices or a viewed child's transcript are keyed by the verified parent and child identity — `rlmChildId` is unique only within its parent, so two parents reporting the same child ID (including nested children in one tree) never share a preview; a node with no matching capture falls back to the roster row's own preview field.

## 6. Unshipped approved targets

**Target T1 (not shipped).** Keep a reliably reported child task completion result separate from worker liveness; never infer completion or non-completion from idleness or unload. Full rule in [Subagents](../../system/subagents.md). Listed in [targets](../../targets.md).

## 7. Related components

- [Inspector](../inspector.md) — parent column hosting the Subagents tab.
- [Subagent view](../conversation/subagent-view.md) — child header and body sharing status and duration semantics.
- [Status line](../status-line.md) — `⑂` summary readout and tooltip.
- [Visual design](../visual-design.md) — solid green (running only) and solid red (failure only) status dot rules.
- [Keyboard](../keyboard.md) — Tab focus cycle and Esc precedence.
- [Subagents](../../system/subagents.md) — tree construction, status axes, and duration math.
