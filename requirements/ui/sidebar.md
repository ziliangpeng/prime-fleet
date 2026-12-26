# Sidebar

The hideable left column that lists active FleetOS bots or ordinary root Prime Agent sessions.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Rows](sidebar/rows.md), [New session](sidebar/new-session.md), [Lifecycle actions](sidebar/lifecycle-actions.md), [Quick search](sidebar/quick-search.md) |
| Code | `PrimeFleet`: `QuietInstrumentSidebar`, `BuildStamp`, `PinnedSortButton`, `SidebarVisibilityButton`; `FleetCore`: `Ordering`, `SidebarList` |

## 1. Purpose and boundaries

- Owns: sidebar header layout (4-tab `B/S/L/C` list switcher, per-tab yellow/green/total counts, tooltips and accessibility labels, `+` placement, sidebar toggle placement), sidebar sections, which sessions are shown in Bots, pin/unpin ordering, drag-to-reorder within Pinned, one-time Pinned sort, Recent sort order, `daemon unreachable` display, and the build footer.
- Does not own: individual row anatomy, tints, badges, and context menu → [Rows](sidebar/rows.md).
- Does not own: new-session creation flow and options sheet → [New session](sidebar/new-session.md).
- Does not own: retire, archive, Undo banner, and recovery footers → [Lifecycle actions](sidebar/lifecycle-actions.md).
- Does not own: cross-tab quick-search overlay and matching → [Quick search](sidebar/quick-search.md).
- Does not own: sidebar hide/show column rule → [UI architecture](../ui.md).
- Does not own: global keyboard shortcuts for switching lists, toggling the sidebar, pinning, or jumping to rows → [Keyboard](keyboard.md).
- Does not own: roster classification, refresh cadence, and identity/persistence schemas → [Roster](../system/roster.md), [Identity](../system/identity.md), [Persistence](../system/persistence.md).

## 2. Model

```
+-------------------------------------------+
| [◧]  [ B | S | L | C ]  [+]              |  Header (each tab shows y/g/t)
+-------------------------------------------+
| PINNED                               [↻]  |  Pinned section (shown when non-empty)
|   row ...                                 |
|   row ...                                 |
+-------------------------------------------+
| SESSIONS                                  |  Bots only (shown when non-empty)
|   row ...                                 |
+-------------------------------------------+
| RECENT                                    |  Recent section
|   row ...                                 |
|   row ...                                 |
+-------------------------------------------+
| ▸ Retired (N)  /  ▸ Archived (N)          |  Recovery footer (when non-empty)
+-------------------------------------------+
| 0123456 - 3d                              |  Build footer
+-------------------------------------------+
```

- **Header**: the `sidebar.left` visibility toggle (moves to the leading edge of the conversation header when the sidebar is hidden; see [UI architecture](../ui.md)), a compact 4-tab segmented control switching between **B** (Bots), **S** (Sessions), **L** (Long Running), and **C** (Cron), and the `+` new-session button ([New session](sidebar/new-session.md)).
- **Per-tab counts (`yellow / green / total`)**: every tab displays its idle-unread count (yellow/amber), working count (green), and total visible row count (all displayed sections, excluding retired/archived rows), independent of which tab is currently selected. Counts follow the row state precedence in [Rows](sidebar/rows.md): working (green) takes precedence over unread (yellow).
- **Tooltips and accessibility**: each tab's tooltip and accessibility label expose its full name (`Bots`, `Sessions`, `Long Running`, `Cron`) and unread / running / total count breakdown.
- **Empty tabs stay available**: all four tabs (including **L** and **C**) remain visible and selectable even when they have zero rows; an empty tab shows its empty message alongside any recovery footer ([Lifecycle actions](sidebar/lifecycle-actions.md)) and preserves sidebar keyboard focus for `Left` / `Right` stepping ([Keyboard](keyboard.md)).
- **Pinned section** (top): rows pinned by the user, ordered manually. When at least two visible pinned rows exist, the header displays a tiny `arrow.clockwise` button next to the Pinned label.
- **Sessions section** (Bots only, between Pinned and Recent): opted-in Sessions rows, sorted by the Recent activity and tie-break rules, regardless of their pins in Sessions. The section is shown only when it has a row.
- **Recent section** (below): all unpinned rows native to the active list, sorted by `lastActivityAt` newest first.
- **Recovery footer**: collapsed disclosure row for retired bots or archived sessions ([Lifecycle actions](sidebar/lifecycle-actions.md)).
- **Build footer**: the final row, outside the scrolling list and below any banners and recovery
  footer. Show it whenever the sidebar is visible, on every tab (including empty tabs), before
  roster load, and even if the daemon is unreachable. Use a small leading-aligned monospaced
  single-line caption in secondary ink. Keep it fully visible at minimum window height: the main
  list is flexible, and expanded recovery rows scroll when they do not fit. The recovery disclosure
  and the build caption stay outside that scroll area. The caption is passive: no actions, focus,
  or selection.
  - **Git:** show the first seven characters of the commit and, when supported, ` - <age>` using the
    sidebar's compact relative time (for example `0123456 - 3d`). A finite future date shows `now`.
    Omit the age suffix when the date or elapsed time is unsupported. Refresh only the age every
    30 seconds while shown. Append ` (dirty)` for a dirty checkout, whether or not age is available.
  - **Local:** show the literal defined in the [platform schema](../system/platform.md#build-and-test),
    without age or a dirty claim. If provenance is unavailable, show `dev` instead.
  - **Help and accessibility:** use the same full text for both. For Git, show `Commit: <full hash>`,
    `Built: <UTC ISO 8601 timestamp>` (or `Built: unavailable`), and `Worktree: clean` or
    `Worktree: dirty`, in that order on separate lines. For local provenance, show the commit as
    unavailable with the schema literal in parentheses, followed by the `Built:` line. For
    unavailable provenance use `Build stamp unavailable`. The help hit area is only the caption.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Bots (`B`) | Segmented control selects `B` (or list shortcut) | Shows plain active bots classified by [Roster](../system/roster.md) and the optional Sessions section; preserves Bots' own selection, bot pins, and manual pinned order | User switches to another tab |
| Sessions (`S`) | Segmented control selects `S` (or list shortcut / new session creation) | Shows ordinary root sessions ([Roster](../system/roster.md), [Identity](../system/identity.md)); preserves Sessions' own selection, pins, manual pinned order, and send times | User switches to another tab |
| Long Running (`L`) | Segmented control selects `L` (or list shortcut) | Shows active long-running bots classified by [Roster](../system/roster.md); stays available even when empty; preserves its own selection, pins, manual pinned order, and send times | User switches to another tab |
| Cron (`C`) | Segmented control selects `C` (or list shortcut) | Shows active cron bots classified by [Roster](../system/roster.md); stays available even when empty; preserves its own selection, pins, manual pinned order, and send times | User switches to another tab |
| Pinned sort button visible | At least 2 visible pinned rows in the active list | Shows `arrow.clockwise` next to the Pinned header label | Fewer than 2 visible pinned rows |
| Daemon unreachable | Daemon error during roster refresh ([Roster](../system/roster.md)) | Keeps the last good rows and displays `daemon unreachable` | Daemon responds on a later refresh |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Switch tabs (`B/S/L/C`) | Segmented control click, `Cmd+E` / `Ctrl+Tab` (`B→S→L→C→B`), `Cmd+Shift+E` (`B→C→L→S→B`), `Cmd+Shift+[` (Bots), `Cmd+Shift+]` (Sessions), `Sidebar` menu items, or Left/Right stepping while sidebar focused | Switches visible tab; restores that tab's independent selection, pins, manual pinned order, and send times; persists choice in [Persistence](../system/persistence.md) |
| Show a session in Bots | Ordinary root session with a confirmed durable ID | Adds it to the Sessions section of Bots without changing tabs or the Sessions list. This is a second presentation of the same session, not a bot conversion. |
| Remove a session from Bots | It was opted in | Removes only the extra presentation. If selected in Bots, use the normal first-visible-row fallback (or no selection when empty). |
| Pin a row | Row is in Recent (context menu or `Cmd+Shift+X`) | Moves row to the end of **Pinned** |
| Unpin a row | Row is in Pinned (context menu or `Cmd+Shift+X`) | Moves row back to **Recent** in its activity-sorted position |
| Drag a pinned row | Dragged within Pinned | Reorders the row manually within Pinned; dragging never pins or unpins a row |
| Click `arrow.clockwise` in Pinned header | At least 2 visible pinned rows | Performs a one-time sort of Pinned using the same activity and tie-break rules as Recent, moving unmatched pinned keys to the end without changing their relative order; result becomes the new manual order (later activity does not reorder it, and drag-and-drop still works) |

## 5. Edge cases and invariants

- **Recent sort order**: unpinned rows sort by `lastActivityAt` descending (matching the relative time displayed on each row). Rows without activity timestamps sort last; ties sort by row key in ascending order.
- **Non-sort keys**: neither selection nor the app's recorded send time is a sort key.
- **List independence**: the tabs keep separate selection, pins, and manual pinned order. A projected session is not pinnable in Bots; its Sessions pin remains unchanged. Shortcuts follow the visible top-to-bottom section order.
- **Projection membership**: only matching active Sessions rows appear in the Bots Sessions section. Membership is not removed when a session is absent, archived, or classified as a bot by the roster. A later return to the active Sessions list shows it in Bots again unless the user opted out.
- **List membership**: tab classification (`B`, `S`, `L`, `C`) and subagent exclusion are owned by [Roster](../system/roster.md).
- **Persistence**: active list choice, pins, manual pinned order, and send times persist across launches ([Persistence](../system/persistence.md)).

## 6. Unshipped approved targets

**Target T5b (not shipped).** Exclude retired and superseded bot roots from the ordinary Sessions list (see [Roster](../system/roster.md)), and provide a separate visible bot-history entry (see [Lifecycle actions](sidebar/lifecycle-actions.md)). Listed in [targets](../targets.md).

## 7. Related components

- [UI architecture](../ui.md) — window layout and sidebar visibility toggle.
- [Rows](sidebar/rows.md) — row anatomy, tints, badges, and context menu.
- [New session](sidebar/new-session.md) — `+` button and options sheet.
- [Lifecycle actions](sidebar/lifecycle-actions.md) — retire, archive, Undo, and recovery footers.
- [Quick search](sidebar/quick-search.md) — compact cross-tab name search overlay.
- [Keyboard](keyboard.md) — list-switching, pinning, and `Cmd+1`…`Cmd+9` shortcuts.
- [Roster](../system/roster.md) — bot and session classification and refresh cadence.
- [Identity](../system/identity.md) — list keys, rebirth, and rename.
- [Persistence](../system/persistence.md) — persisted sidebar state in `state.json`.
- [Platform](../system/platform.md) — build stamp source, validation, and launch snapshot.
