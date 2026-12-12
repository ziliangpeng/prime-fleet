# Subagent tree

The hierarchical tree view inside the inspector's Subagents tab showing the selected root session's descendants, status indicators, live durations, quiet-child disclosure, and name filter.

| | |
|---|---|
| Parent | [Inspector](../inspector.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentPanel`, `SubagentLinePresentation`; `FleetCore`: `SubagentTree` |

## 1. Purpose and boundaries

- Owns: panel header counts (`N running · M idle`), tree row anatomy (status dot, middle-truncated name, short model, duration), indentation, always-visible node rules, per-parent quiet-children disclosure, > 20 quiet-descendants name filter, `No subagents` empty state, 1-second live ticking UI lifecycle, tree keyboard navigation (`Up`/`Down`/`Return`/`Esc`), and matching help/VoiceOver labels.
- Does not own: inspector column visibility, tabs, and resize → [Inspector](../inspector.md).
- Does not own: child conversation/summary view rendered in the main pane → [Subagent view](../conversation/subagent-view.md).
- Does not own: status color palette rules → [Visual design](../visual-design.md).
- Does not own: roster-only tree construction, status-axis derivation, duration math, and failure-dot clearing → [Subagents](../../system/subagents.md).

## 2. Model

```
+-----------------------------------+
| 2 running · 3 idle                |  Header counts
| [Filter quiet subagents...]       |  Shown when > 20 quiet descendants
+-----------------------------------+
| ● root-session   model  1h 05m 09s|  Root row
|   ● worker-a     model     12m 04s|  Indented child (running)
|   ● worker-b     model     01m 18s|  Indented child (failed)
|     ○ grand-c    model     00m 42s|  Further indented grandchild
|   ▸ 1 idle · 2 unloaded           |  Quiet-children disclosure (per parent)
+-----------------------------------+
```

- **Header counts**: displays `N running`, appending ` · M idle` in secondary text when `M` is nonzero (counting all running and idle descendants, with scope explained in help).
- **Row anatomy**:
  - **Status dot**: solid green dot = active work (including `isBashRunning` even when activity is idle), solid red dot = reported failure (`taskState == "error"` or `statusLabel == "failed"`), hollow/dim neutral = idle or unloaded ([Visual design](../visual-design.md), [Subagents](../../system/subagents.md)).
  - **Name**: middle-truncated.
  - **Model**: short model label.
  - **Duration**: compact subagent-specific tabular-digit format keeping seconds at every duration (for example `1h 05m 09s`); live `now - createdAt` for loaded workers, or frozen `lastActivityAt - createdAt` for unloaded rows when both dates exist (omitted if missing, clamped at zero on clock skew; see [Subagents](../../system/subagents.md)).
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
| Live ticking | Inspector panel visible and worker is loaded (running or idle, including live root) | Updates `now - createdAt` once per second without increasing roster polling; never emits live accessibility announcements | Panel hidden or worker unloads (ticks pause/stop) |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click row | Any tree row | Selects node as the main pane's view target (root returns directly to root conversation; child opens [Subagent view](../conversation/subagent-view.md)) |
| `Up` / `Down` | Subagent tree has keyboard focus | Moves visible cursor through tree rows (including fold headers) |
| `Return` | Subagent tree has keyboard focus | Selects the focused node, or toggles a focused quiet-children fold |
| `Esc` | Subagent tree has keyboard focus | Leaves tree focus without closing the inspector panel ([Keyboard](../keyboard.md)) |

## 5. Edge cases and invariants

- **Always-visible nodes**: running, failed, and selected nodes — and every ancestor needed to reach them — stay visible and are never hidden by folding or filtering.
- **Matching semantics across surfaces**: status help/VoiceOver descriptions and duration help/accessibility labels match between tree rows and the child header ([Subagent view](../conversation/subagent-view.md)). Unloaded durations are labeled as approximate time from creation to last activity (not completion time or work duration).
- **No live accessibility chatter**: 1-second duration ticks never attach live accessibility announcements.
- **No extra polling**: 1-second ticking is purely local and never increases daemon roster polling.

## 6. Unshipped approved targets

**Target T1 (not shipped).** Keep a reliably reported child task completion result separate from worker liveness; never infer completion or non-completion from idleness or unload. Full rule in [Subagents](../../system/subagents.md). Listed in [targets](../../targets.md).

## 7. Related components

- [Inspector](../inspector.md) — parent column hosting the Subagents tab.
- [Subagent view](../conversation/subagent-view.md) — child header and body sharing status and duration semantics.
- [Status line](../status-line.md) — `⑂` summary readout and tooltip.
- [Visual design](../visual-design.md) — solid green (running only) and solid red (failure only) status dot rules.
- [Keyboard](../keyboard.md) — Tab focus cycle and Esc precedence.
- [Subagents](../../system/subagents.md) — tree construction, status axes, and duration math.
