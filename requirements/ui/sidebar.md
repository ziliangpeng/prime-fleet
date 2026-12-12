# Sidebar

The hideable left column that lists active FleetOS bots or ordinary root Prime Agent sessions, split into Pinned and Recent sections.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Rows](sidebar/rows.md), [New session](sidebar/new-session.md), [Lifecycle actions](sidebar/lifecycle-actions.md) |
| Code | `PrimeFleet`: `QuietInstrumentSidebar`, `PinnedSortButton`, `SidebarVisibilityButton`; `FleetCore`: `Ordering`, `SidebarList` |

## 1. Purpose and boundaries

- Owns: sidebar header layout (list switcher, Sessions count, `+` placement, sidebar toggle placement), Pinned and Recent sections, pin/unpin ordering, drag-to-reorder within Pinned, one-time Pinned sort, Recent sort order, and `daemon unreachable` display.
- Does not own: individual row anatomy, tints, badges, and context menu → [Rows](sidebar/rows.md).
- Does not own: new-session creation flow and options sheet → [New session](sidebar/new-session.md).
- Does not own: retire, archive, Undo banner, and recovery footers → [Lifecycle actions](sidebar/lifecycle-actions.md).
- Does not own: sidebar hide/show column rule → [UI architecture](../ui.md).
- Does not own: global keyboard shortcuts for switching lists, toggling the sidebar, pinning, or jumping to rows → [Keyboard](keyboard.md).
- Does not own: roster classification, refresh cadence, and identity/persistence schemas → [Roster](../system/roster.md), [Identity](../system/identity.md), [Persistence](../system/persistence.md).

## 2. Model

```
+-------------------------------------+
| [ Bots | Sessions (N) ]  [+]  [◧]   |  Header
+-------------------------------------+
| PINNED                         [↻]  |  Pinned section (shown when non-empty)
|   row ...                           |
|   row ...                           |
+-------------------------------------+
| RECENT                              |  Recent section
|   row ...                           |
|   row ...                           |
+-------------------------------------+
| ▸ Retired (N)  /  ▸ Archived (N)    |  Recovery footer (when non-empty)
+-------------------------------------+
```

- **Header**: a compact segmented control switching between **Bots** and **Sessions**, the `+` new-session button ([New session](sidebar/new-session.md)), and the `sidebar.left` visibility toggle (moves to the leading edge of the conversation header when the sidebar is hidden; see [UI architecture](../ui.md)).
- **Sessions count**: reflects the Pinned and Recent session rows, excluding archived rows, independent of which list is currently selected.
- **Pinned section** (top): rows pinned by the user, ordered manually. When at least two visible pinned rows exist, the header displays a tiny `arrow.clockwise` button next to the Pinned label.
- **Recent section** (below): all unpinned rows in the active list, sorted by `lastActivityAt` newest first.
- **Recovery footer**: collapsed disclosure row for retired bots or archived sessions ([Lifecycle actions](sidebar/lifecycle-actions.md)).

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Bots list | Segmented control selects Bots (or list shortcut) | Shows the active Bots list ([Roster](../system/roster.md), [Identity](../system/identity.md)); preserves Bots' own selection, pins, manual pinned order, and send times | User switches to Sessions |
| Sessions list | Segmented control selects Sessions (or list shortcut / new session creation) | Shows the ordinary Sessions list ([Roster](../system/roster.md), [Identity](../system/identity.md)); preserves Sessions' own selection, pins, manual pinned order, and send times | User switches to Bots |
| Pinned sort button visible | At least 2 visible pinned rows in the active list | Shows `arrow.clockwise` next to the Pinned header label | Fewer than 2 visible pinned rows |
| Daemon unreachable | Daemon error during roster refresh ([Roster](../system/roster.md)) | Keeps the last good rows and displays `daemon unreachable` | Daemon responds on a later refresh |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Switch Bots / Sessions | Segmented control click, `Ctrl+Tab`, `Cmd+E`, `Cmd+Shift+[`, `Cmd+Shift+]`, or Left/Right while sidebar focused | Switches visible list; restores that list's independent selection, pins, manual pinned order, and send times; persists choice in [Persistence](../system/persistence.md) |
| Pin a row | Row is in Recent (context menu or `Cmd+Shift+X`) | Moves row to the end of **Pinned** |
| Unpin a row | Row is in Pinned (context menu or `Cmd+Shift+X`) | Moves row back to **Recent** in its activity-sorted position |
| Drag a pinned row | Dragged within Pinned | Reorders the row manually within Pinned; dragging never pins or unpins a row |
| Click `arrow.clockwise` in Pinned header | At least 2 visible pinned rows | Performs a one-time sort of Pinned using the same activity and tie-break rules as Recent, moving unmatched pinned keys to the end without changing their relative order; result becomes the new manual order (later activity does not reorder it, and drag-and-drop still works) |

## 5. Edge cases and invariants

- **Recent sort order**: unpinned rows sort by `lastActivityAt` descending (matching the relative time displayed on each row). Rows without activity timestamps sort last; ties sort by row key in ascending order.
- **Non-sort keys**: neither selection nor the app's recorded send time is a sort key.
- **List independence**: both Bots and Sessions follow the exact same Pinned/Recent ordering rules while keeping separate selection, pins, manual pinned order, and send times.
- **List membership**: Bots/Sessions membership and subagent exclusion are owned by [Roster](../system/roster.md).
- **Persistence**: active list choice, pins, manual pinned order, and send times persist across launches ([Persistence](../system/persistence.md)).

## 6. Unshipped approved targets

**Target T5b (not shipped).** Exclude retired and superseded bot roots from the ordinary Sessions list (see [Roster](../system/roster.md)), and provide a separate visible bot-history entry (see [Lifecycle actions](sidebar/lifecycle-actions.md)). Listed in [targets](../targets.md).

## 7. Related components

- [UI architecture](../ui.md) — window layout and sidebar visibility toggle.
- [Rows](sidebar/rows.md) — row anatomy, tints, badges, and context menu.
- [New session](sidebar/new-session.md) — `+` button and options sheet.
- [Lifecycle actions](sidebar/lifecycle-actions.md) — retire, archive, Undo, and recovery footers.
- [Keyboard](keyboard.md) — list-switching, pinning, and `Cmd+1`…`Cmd+9` shortcuts.
- [Roster](../system/roster.md) — bot and session classification and refresh cadence.
- [Identity](../system/identity.md) — list keys, rebirth, and rename.
- [Persistence](../system/persistence.md) — persisted sidebar state in `state.json`.
