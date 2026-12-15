# Inspector

The responsive inspector panel that hosts the Subagents tree (and the BTW tab in trailing placement) without stealing focus from the composer.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Subagent tree](inspector/subagent-tree.md) |
| Code | `PrimeFleet`: `QuietInstrumentRootView`, `QuietInstrumentPanel`; `FleetCore`: `InspectorPlacement`, `SubagentPanelWidth` |

## 1. Purpose and boundaries

- Owns: inspector visibility (open at every app launch, closable for the current window only), responsive placement (`trailing` vs `top`), top-placement height bounds and compact empty strip, tab hosting (`Subagents` and `BTW`), trailing leading-edge resize drag (default 260 pt, range 200–480 pt), view-state preservation across placement flips, focus non-stealing rule, visibility persistence across sidebar switches, and absence of Esc-to-close.
- Does not own: subagent tree rows, disclosure, filter, and tree keyboard navigation → [Subagent tree](inspector/subagent-tree.md).
- Does not own: BTW tab content, layout switching (`Promote to panel` / `Move inline`), and BTW inline fallback when not in trailing placement → [Side questions](side-questions.md).
- Does not own: `Cmd+Option+I` shortcut registration → [Keyboard](keyboard.md).
- Does not own: persisted panel width key in `state.json` → [Persistence](../system/persistence.md).

## 2. Model

```
Trailing placement (window width >= 900 pt and width >= height):
+-----------------------------------+
|  [ Subagents | BTW ]              |  Tab bar (when BTW panel layout active)
+-----------------------------------+
|  Subagent tree  OR  BTW thread    |  Active tab body
+-----------------------------------+
^
leading-edge drag handle (200–480 pt, default 260 pt)

Top placement (window width < 900 pt or width < height):
+----------------------------------------------------+
|  Subagent tree (content-adaptive, capped height)   |  Above conversation, inside main pane
+----------------------------------------------------+  1 pt bottom hairline (no drag handle)
|  Conversation / child view                         |  >= 300 pt preserved at supported heights
+----------------------------------------------------+
```

- **Responsive placement**: placed as a trailing column on the right side of the main pane when window width >= 900 pt and window width >= window height; otherwise placed as a top strip above the conversation inside the main pane column while the sidebar stays on the left. Placement depends only on window dimensions, not sidebar visibility.
- **Top-strip sizing**: height adapts to the rendered tree rows up to `max(132, min(320, floor(0.40 * paneHeight), paneHeight - 300 - 1))` pt (accounting for the 1 pt bottom hairline), scrolling internally once the cap is reached so the conversation keeps at least 300 pt at supported window heights (>= 480 pt). When the session has no subagents, the top strip uses a compact 44 pt empty state.
- **Tabs**: `Subagents` ([Subagent tree](inspector/subagent-tree.md)) in both placements; `BTW` ([Side questions](side-questions.md)) in trailing placement only.
- **Resize handle**: available in trailing placement only; dragging the leading edge resizes the panel between 200 pt and 480 pt (default 260 pt), persisted in `state.json` ([Persistence](../system/persistence.md)). Top placement has no height drag handle, does not read or rewrite the persisted width, and replaces the drag strip with a 1 pt bottom hairline.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Hidden | Closed by user (the inspector starts open at every launch) | Inspector not shown; main pane uses full space | User opens inspector via any toggle |
| Open (`Subagents`, trailing) | Open and window width >= 900 pt and width >= height | Trailing column showing subagent tree without taking composer focus; leading-edge width drag active | User closes inspector, switches to `BTW` tab, or window enters top placement |
| Open (`Subagents`, top) | Open and window width < 900 pt or width < height | Top strip above conversation inside main pane, content-adaptive up to height cap (44 pt when empty), with internal scroll | User closes inspector or window enters trailing placement |
| Open (`BTW` tab, trailing) | User promotes side question to panel or selects `BTW` tab in trailing placement | Shows BTW thread, `Stop`/`Clear`, `Move inline`, and dedicated input | User clicks `Move inline`, switches to `Subagents` tab, closes inspector, or window enters top placement (BTW falls back inline) |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click `⑂`, click conversation/child header `sidebar.right`, or press `Cmd+Option+I` (`View › Show Subagents`) | Any window size | Toggles inspector visibility without taking keyboard focus from the composer (or switches from `BTW` to `Subagents` when the `BTW` tab is showing) |
| Drag leading edge | Inspector visible in trailing placement | Resizes width within 200–480 pt and persists width in `state.json` |
| Resize window across trailing/top boundary | Inspector open | Moves inspector between trailing and top without resetting expanded folds, filter text, tree selection/cursor, keyboard focus, or stored width preference; scrolls selected/focused row into view |
| Switch sidebar row or sidebar tab | Inspector open | Inspector remains open (visibility survives sidebar switches) |

## 5. Edge cases and invariants

- **Never steals focus**: opening the inspector never removes keyboard focus from the composer.
- **No Esc-to-close**: pressing `Esc` never closes the inspector (inside the tree, `Esc` only leaves tree focus; see [Keyboard](keyboard.md)).
- **User-controlled visibility**: the inspector is never force-hidden by window size; it hides only when closed by the user.
- **Open at launch**: the inspector starts open on every app launch, in whichever placement the window size dictates. A manual close lasts for the current window only: visibility is never persisted in `state.json` ([Persistence](../system/persistence.md)).
- **Preserved view identity**: switching between trailing and top placement keeps the inspector's view identity so local tree state and focus survive live resizes, and cancels any in-progress width drag without modifying stored width.
- **Trailing-only BTW**: when placement is `top`, BTW uses its inline fallback without rewriting `sideQuestionLayoutMode` ([Side questions](side-questions.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [UI architecture](../ui.md) — window layout and selection rules.
- [Subagent tree](inspector/subagent-tree.md) — `Subagents` tab contents.
- [Side questions](side-questions.md) — `BTW` tab contents.
- [Status line](status-line.md) — `⑂` toggle trigger.
- [Keyboard](keyboard.md) — `Cmd+Option+I` and Tab focus cycle.
- [Persistence](../system/persistence.md) — persisted panel width in `state.json`.
