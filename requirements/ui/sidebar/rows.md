# Sidebar rows

Visual anatomy, status indicators, background tints, shortcut badges, and context menu for each row across all sidebar tabs.

| | |
|---|---|
| Parent | [Sidebar](../sidebar.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentSidebar`, `SidebarRowTintBackground`, `BotLabelPillsView`; `FleetCore`: `SidebarList` |

## 1. Purpose and boundaries

- Owns: row layout (status dot, display name, label pills, Bots presentation badge, trailing activity indicator, shortcut badge), row state table, tint precedence, and row context menu items.
- Does not own: Sidebar sectioning and sort order → [Sidebar](../sidebar.md).
- Does not own: row lifecycle action button (`archivebox`), dialogs, Undo banner, and recovery footers → [Lifecycle actions](lifecycle-actions.md).
- Does not own: color values, tint crossfade timing, and selection outline styling → [Visual design](../visual-design.md).
- Does not own: `Cmd+1`…`Cmd+9` and `Cmd+Shift+X` key bindings → [Keyboard](../keyboard.md).
- Does not own: online/working/unread state computation and failed-descendant tracking → [Roster](../../system/roster.md), [Subagents](../../system/subagents.md).

## 2. Model

```
+----------------------------------------------------------+
| (●)  Name  [B]  [pill] [pill]   [2m / ⟳] [1] [archivebox] |
+----------------------------------------------------------+
```

- **Status dot**: filled green dot with a soft glow ring when online; hollow gray ring when offline (the accessible grey from [Visual design](../visual-design.md)'s sidebar contrast rule). A parent row also carries a red dot while a failed descendant is unopened (cleared by opening the subagent panel; see [Subagents](../../system/subagents.md)).
- **Display name**: single-line truncated label supplied by [Roster](../../system/roster.md); unnamed Sessions rows render their fallback text in italics.
- **Staff indentation**: in the [Staff section](../sidebar.md#2-model), the status dot and name move right by `15 pt` per reporting level (dot width plus item spacing), so a report's dot sits under the start of its manager's name label. Levels below the third use the third level's indent. Hover, selection, and status backgrounds keep the full row width, and trailing items keep their positions. There are no guide lines or disclosure controls.
- **Staff badge**: when specified by the [staff roster](../../system/staff-roster.md#2-model), its text and a space prefix the display name in the Staff section only.
- **Staff details**: the name's tooltip and accessibility label add, when known, the title, `Reports to <manager>`, and `1 direct report` / `N direct reports`. They describe the tree as drawn and come before the labels.
- **Label pills** (bot rows only; session rows have none): read-only pills shown beside the bot name using the label order, display names, and color fallbacks from [Roster](../../system/roster.md). `ViewThatFits` renders up to three pills and drops trailing pills as space shrinks; the full label list remains available via hover and accessibility.
- **Bots presentation badge** (`B`): a compact passive chip beside the name in Sessions or Long Running when that row is also shown in Bots ([Sidebar](../sidebar.md)). Tooltip `Shown in Bots`. The glyph is hidden from accessibility; the name's accessibility label includes `Shown in Bots` and preserves any bot label summary.
- **Trailing activity indicator**: a spinner while the row is working, or the last activity as a relative time (`2m`, `1h`, `3d`) when idle and known. Hover or selection hides only the idle relative time; the spinner stays visible.
- **Shortcut number badge**: while the Command key is held, each of the first 9 visible rows shows a small trailing number badge (`1`…`9`) alongside whatever activity indicator and row action are already visible.
- **Trailing row action**: `archivebox` button shown on hover or selection ([Lifecycle actions](lifecycle-actions.md)).

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Offline | No live worker | Hollow gray ring, relative time (when known) | Live worker reported |
| Online idle (read) | Live worker present, no work running, read | Filled green dot with soft glow ring, relative time (when known), no status tint | Work starts, unread state set, or worker stops |
| Working | Root or a subagent is running (even if unread) | Spinner (stays visible on hover/selection), green row tint | Root and all subagents stop running |
| Idle unread | No work running and unread | Warm yellow/amber row tint, unread dot | Row is selected (clears unread) or work starts |
| Command-held | Command key held while app is focused | Trailing shortcut number badges (`1`…`9`) on the first 9 visible rows | Command released or app loses focus |

Precedence: selection takes precedence over hover styling; working (green tint) takes precedence over unread (amber tint); status tints overlay the Pinned section wash when unselected. When no status tint applies, Pinned has a shared subtle wash behind the section and hovered rows have a neutral wash.

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Right-click row (context menu) | Native FleetOS bot row in `B`, `L`, or `C` that is not a [fixed row](../sidebar.md#2-model) | Shows `Pin` / `Unpin` and `Retire Bot…`. An eligible Long Running row also shows `Show in Bots` or `Remove from Bots` (see [Sidebar](../sidebar.md)). |
| Right-click row (context menu) | Long Running row shown in `B` | Shows `Remove from Bots` and `Retire Bot…`, but no pin action. |
| Right-click row (context menu) | Fixed bot row in `B` | Shows `Retire Bot…` |
| Right-click row (context menu) | Row in `S` | Shows `Pin` / `Unpin` and `Archive Session`. For an eligible session, also shows `Show in Bots` or `Remove from Bots` (see [Sidebar](../sidebar.md)). |
| Right-click row (context menu) | Session row shown in `B` | Shows `Remove from Bots` and `Archive Session`. |
| Hover or select row | Idle row with relative time | Hides the idle relative time and reveals the `archivebox` action button; spinner stays visible if working |
| Hold Command key | App has focus | Displays shortcut number badges on the first 9 visible rows in [sidebar order](../sidebar.md) |

## 5. Edge cases and invariants

- **Idle workers never tint the parent green**: idle loaded subagents or idle root workers never give a sidebar row a running (green) tint.
- **No label pills on Sessions**: label pills appear only on bot rows and are strictly read-only.
- **Badge coexistence**: Command-held shortcut badges appear alongside any visible activity indicator and row action without replacing them.
- **B badge is passive**: it marks presentation only (no click target, no state change). Long names still truncate, and trailing controls keep their layout.

## 6. Unshipped approved targets

- **Target T2 (not shipped).** Mark a row unread only for a completed turn with an assistant reply (never from tool, heartbeat, or generic activity timestamps alone), and mark it seen only when that conversation is displayed while the app is in the foreground (a row selected behind another app is not enough). Full rule in [Roster](../../system/roster.md). Listed in [targets](../../targets.md).
- **Target T5b (not shipped).** Retired and superseded bot roots are excluded from ordinary Sessions rows (see [Roster](../../system/roster.md) and [Lifecycle actions](lifecycle-actions.md)). Listed in [targets](../../targets.md).

## 7. Related components

- [Sidebar](../sidebar.md) — sectioning, ordering, and list switching.
- [Lifecycle actions](lifecycle-actions.md) — `archivebox` button, retire/archive flows, and footers.
- [Visual design](../visual-design.md) — tint colors, 0.25 s crossfade, hover strength, and selected-running outline.
- [Keyboard](../keyboard.md) — `Cmd+1`…`Cmd+9` and `Cmd+Shift+X` bindings.
- [Roster](../../system/roster.md) — row state, unread logic, and `fleet.json` label loading.
- [Subagents](../../system/subagents.md) — unopened failure red dot rule.
