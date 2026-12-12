# Inspector

The resizable trailing column on the right side of the window that hosts the Subagents and BTW tabs without stealing focus from the composer.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Subagent tree](inspector/subagent-tree.md) |
| Code | `PrimeFleet`: `QuietInstrumentPanel`; `FleetCore`: `SubagentPanelWidth` |

## 1. Purpose and boundaries

- Owns: trailing column visibility, tab hosting (`Subagents` and `BTW`), leading-edge resize drag (default ~260 pt, range ~200–480 pt), narrow-window hide threshold (~900 pt), focus non-stealing rule, visibility persistence across sidebar switches, and absence of Esc-to-close.
- Does not own: subagent tree rows, disclosure, filter, and tree keyboard navigation → [Subagent tree](inspector/subagent-tree.md).
- Does not own: BTW tab content, layout switching (`Promote to panel` / `Move inline`), and narrow-window BTW inline fallback → [Side questions](side-questions.md).
- Does not own: `Cmd+Option+I` shortcut registration → [Keyboard](keyboard.md).
- Does not own: persisted panel width key in `state.json` → [Persistence](../system/persistence.md).

## 2. Model

```
+-----------------------------------+
|  [ Subagents | BTW ]              |  Tab bar (no extra column)
+-----------------------------------+
|                                   |
|  Subagent tree  OR  BTW thread    |  Active tab body
|                                   |
+-----------------------------------+
^
leading-edge drag handle (~200–480 pt, default ~260 pt)
```

- **Trailing column**: positioned on the right side of the main pane, independent of what the main pane currently displays (root conversation or child view).
- **Tabs**: `Subagents` ([Subagent tree](inspector/subagent-tree.md)) and `BTW` ([Side questions](side-questions.md)), sharing the single trailing column.
- **Resize handle**: dragging the leading edge resizes the panel between ~200 pt and ~480 pt (default ~260 pt); the chosen width persists in `state.json` ([Persistence](../system/persistence.md)).

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Hidden | Closed by user, or window width < ~900 pt | Trailing column not shown; main pane uses full width | User opens panel (when window >= ~900 pt) or window widens back to >= ~900 pt |
| Open (`Subagents` tab) | Opened via status line `⑂`, child header `sidebar.right`, or `Cmd+Option+I` (`View › Show Subagents`) | Shows subagent tree of the current sidebar root without taking focus from the composer | User closes panel, switches to `BTW` tab, or window narrows below ~900 pt |
| Open (`BTW` tab) | User promotes side question to panel or selects `BTW` tab (window >= ~900 pt) | Shows BTW thread, `Stop`/`Clear`, `Move inline`, and dedicated input | User clicks `Move inline`, switches to `Subagents` tab, closes panel, or window narrows below ~900 pt |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click `⑂`, click child header `sidebar.right`, or press `Cmd+Option+I` (`View › Show Subagents`) | Window >= ~900 pt | Toggles inspector visibility without taking keyboard focus from the composer |
| Drag leading edge | Inspector visible | Resizes width within ~200–480 pt and persists width in `state.json` |
| Switch sidebar row or Bots/Sessions list | Inspector open | Inspector remains open (visibility survives sidebar switches) |

## 5. Edge cases and invariants

- **Never steals focus**: opening the inspector never removes keyboard focus from the composer.
- **No Esc-to-close**: pressing `Esc` never closes the inspector (inside the tree, `Esc` only leaves tree focus; see [Keyboard](keyboard.md)).
- **Narrow window hide**: below ~900 pt window width, the inspector column hides (and BTW falls back to inline without rewriting its preference; see [Side questions](side-questions.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [UI architecture](../ui.md) — three-column window layout and selection rules.
- [Subagent tree](inspector/subagent-tree.md) — `Subagents` tab contents.
- [Side questions](side-questions.md) — `BTW` tab contents.
- [Status line](status-line.md) — `⑂` toggle trigger.
- [Keyboard](keyboard.md) — `Cmd+Option+I` and Tab focus cycle.
- [Persistence](../system/persistence.md) — persisted panel width in `state.json`.
