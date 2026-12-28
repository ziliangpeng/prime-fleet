# Sidebar

The hideable left column that lists active FleetOS bots or ordinary root Prime Agent sessions.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Rows](sidebar/rows.md), [New session](sidebar/new-session.md), [Lifecycle actions](sidebar/lifecycle-actions.md), [Quick search](sidebar/quick-search.md) |
| Code | `PrimeFleet`: `QuietInstrumentSidebar`, `BuildStamp`, `PinnedLockButton`, `SidebarVisibilityButton`; `FleetCore`: `Ordering`, `SidebarList` |

## 1. Purpose and boundaries

- Owns: sidebar header layout (4-tab `B/S/L/C` list switcher, per-tab yellow/green/total counts, tooltips and accessibility labels, `+` placement, sidebar toggle placement), sidebar sections, fixed bot placement, which sessions and Long Running bots are shown in Bots, pin/unpin ordering, drag-to-reorder within Pinned, Pinned order lock toggle, Recent sort order, `daemon unreachable` display, and the build footer.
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
| STAFF                                     |  Staff section (Bots only, shown when non-empty)
|   row ...                                 |  Reporting tree (staff roster)
+-------------------------------------------+
| PINNED                              [🔒]  |  Pinned section (shown when non-empty)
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
| LONG RUNNING                              |  Bots only (shown when non-empty)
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
- **Staff section** (Bots only): the bots of the [staff roster](../system/staff-roster.md), above the regular sections, drawn as a reporting tree: each manager is followed directly by its reports. Without a staff roster, active native Bots rows matching the [local fixed-bot preference](../system/persistence.md#local-app-preferences), in its order and without a tree. The passive `Staff` heading has the same style as the Sessions / Recent headers (no button). The heading and the block appear only when the block has at least one row; missing matches leave no space. The tree is always fully expanded. The rows are fixed: ordinary rows without Pinned wash or an extra focus stop, and never pinnable. A matching offline bot is a normal row.
- **Pinned section**: shows native rows pinned by the user, in the active tab's current Pinned mode. The section is absent when empty. The header shows a small, inline, plain button next to the Pinned label if and only if the active tab has at least two visible pinned rows. The button gives hover feedback.
  - **Locked** (`lock`): “Pinned order locked. Unlock to sort by last activity.”
  - **Unlocked** (`lock.open`): “Pinned order unlocked. Lock to keep the current order.”
  - Use the full state/action text for both help and the accessibility label. Expose one native button with a decorative icon. Allow native activation through macOS accessibility navigation, including VoiceOver. Focus alone does not activate the button. Do not add an app-defined Tab stop, shortcut, menu item, or focus handling; ordinary Keyboard Navigation is not guaranteed to reach it.
- **Sessions section** (Bots only, between Pinned and Recent): opted-in Sessions rows, in [Recent sort order](#recent-sort-order) regardless of their pins in Sessions. The section is shown only when it has a row.
- **Long Running section** (Bots only, after Recent): every active bot the [roster](../system/roster.md) classifies as Long Running, in [Recent sort order](#recent-sort-order). The section is shown only when it has a row. Each row is a second presentation of the same bot, not a conversion: it is not pinnable in Bots, its Long Running pins, manual order and selection are unchanged, and runtime state (unread, working, drafts, sends, wakes) is shared with the Long Running tab through the row's canonical identity. The section sits below Recent so plain bots keep the first-visible-row fallback and their `Cmd+1`…`9` numbers.
- **Recent section** (below): all native rows that are neither fixed nor pinned, in [Recent sort order](#recent-sort-order).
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

Each tab restores its own Pinned mode with its other per-tab state. [Persistence](../system/persistence.md) owns the default and serialization.

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Bots (`B`) | Segmented control selects `B` (or list shortcut) | Shows plain active bots classified by [Roster](../system/roster.md) with the fixed block, the Sessions section and the Long Running section when populated; preserves Bots' own selection, bot pins, and manual pinned order | User switches to another tab |
| Sessions (`S`) | Segmented control selects `S` (or list shortcut / new session creation) | Shows ordinary root sessions ([Roster](../system/roster.md), [Identity](../system/identity.md)); preserves Sessions' own selection, pins, manual pinned order, and send times | User switches to another tab |
| Long Running (`L`) | Segmented control selects `L` (or list shortcut) | Shows active long-running bots classified by [Roster](../system/roster.md); stays available even when empty; preserves its own selection, pins, manual pinned order, and send times | User switches to another tab |
| Cron (`C`) | Segmented control selects `C` (or list shortcut) | Shows active cron bots classified by [Roster](../system/roster.md); stays available even when empty; preserves its own selection, pins, manual pinned order, and send times | User switches to another tab |
| Pinned order locked | Restored with the tab's state, or user locks the order | Visible pins follow the saved manual order | User unlocks the order |
| Pinned order unlocked | Restored with the tab's state, or user unlocks the order | Visible pins follow [Recent sort order](#recent-sort-order) | User locks the order or completes a drag that changes the visible order |
| Daemon unreachable | Daemon error during roster refresh ([Roster](../system/roster.md)) | Keeps the last good rows and displays `daemon unreachable` | Daemon responds on a later refresh |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Switch tabs (`B/S/L/C`) | Segmented control or existing [Keyboard](keyboard.md) bindings and `Sidebar` menu items | Switches visible tab and restores its state (§3); persists the tab choice in [Persistence](../system/persistence.md) |
| Show a session in Bots | Ordinary root session with a confirmed durable ID | Adds it to the Sessions section of Bots without changing tabs or the Sessions list. This is a second presentation of the same session, not a bot conversion. |
| Remove a session from Bots | It was opted in | Removes only the extra presentation. If selected in Bots, use the normal first-visible-row fallback (or no selection when empty). |
| Pin a row | Row is in Recent; use the context menu or the existing [Keyboard](keyboard.md#global-shortcut-registry) command | Appends the pin to the saved order. It appears at the end of **Pinned** when locked or in activity order when unlocked. Membership changes do not change the mode. |
| Unpin a row | Row is in Pinned; use the same commands | Moves the row back to **Recent** in its activity-sorted position, without changing the mode. |
| Unlock Pinned order | Activate the Pinned header button for the active tab while locked | Immediately shows the active tab's visible pins in [Recent sort order](#recent-sort-order); leaves the saved manual order unchanged. |
| Lock Pinned order | Activate the Pinned header button for the active tab while unlocked | Saves the current visible order in the manual order's visible slots (§5) and locks it without changing the displayed order. |
| Drag a pinned row | Drop on a different visible pin in the same active tab | Move within the current visible order (onto a row above to insert before it, below to insert after it). If the move changes that order, save it in the manual order's visible slots and leave the tab locked, even if the new order matches the previously saved order. Drag never pins or unpins a row. |

## 5. Edge cases and invariants

- **Activity refresh**: unlocked Pinned updates alongside Recent when updated row activity timestamps reach the sidebar, using [Roster's refresh cadence](../system/roster.md#refresh-cadence) and existing local row updates. It does not add a refresh source or respond to individual transcript or streaming updates. Activity does not change locked order or rewrite the saved manual order.
- **Absent pins**: an absent row retains its saved pin under the existing membership rules. When locking or committing a drag reorder, write the result only into saved slots that belong to visible pins. Absent keys stay in their original slots. A returning row uses its saved slot when locked and activity order when unlocked.
- **Fixed placement**: fixed rows cannot be pinned, unpinned, dragged, or used as Pinned drop targets. They do not count toward the Pinned order control threshold. A saved pin for a fixed row keeps its slot, like an absent pin, until ordinary pin behavior resumes. Fixed placement does not change classification, selection rules, or [lifecycle actions](sidebar/lifecycle-actions.md). Reinstating an eligible bot restores its fixed placement. Rebirth keeps the position under the same roster name (see [Identity](../system/identity.md)).
- **Drop validity**: drag start and hover do not change mode or order. At drop, resolve both row identities in the latest visible Pinned order, not at their drag-start positions. A cancelled, self, no-op, wrong-tab, or stale-row drop changes neither mode nor saved order. A drop with too few visible pins to reorder also does nothing.
- **Tab independence**: a mode change affects only the active tab. Switching tabs, hiding/showing the sidebar, or dropping below the button's visibility threshold does not reset any mode. A restored unlocked tab applies activity order once rows are available, keeping the last good rows on roster failure just as Recent does.
- **Selection and navigation**: a mode change, drag reorder, or activity refresh preserves the selected row by identity while it exists, even when its position changes. It does not reset the conversation, draft, child view, attachment, or dwell timer, or force a scroll to the top or a focus change. Keep the first-visible fallback only when selection becomes invalid, and keep normal reattachment when the underlying session changes (see [Identity](../system/identity.md)). Up/Down steps from the selected row's current position. Row shortcuts, badges, and `Sidebar` menu titles and targets follow the current top-to-bottom order. [Keyboard](keyboard.md#global-shortcut-registry) owns the bindings; [Quick search](sidebar/quick-search.md) keeps its own matching and highlight rules.
- **Projection membership**: only matching active Sessions rows appear in the Bots Sessions section. A projected session is not pinnable in Bots; its Sessions pin remains unchanged. Membership is not removed when a session is absent, archived, or classified as a bot by the roster. A later return to the active Sessions list shows it in Bots again unless the user opted out.
- **Long Running projection**: every active Long Running bot also appears in the Bots Long Running section, decided only by [roster classification](../system/roster.md) — never by the Long Running tab's pins, selection or manual order, and there is no opt-in or opt-out. The projected row keeps its canonical Long Running identity, so it is not pinnable in Bots and shares runtime state with the Long Running tab. A bot reclassified between Bots and Long Running keeps the bot selected in Bots; in Long Running a bot that leaves the tab follows the normal first-visible-row fallback (see [Identity](../system/identity.md)). A bot reclassified to Cron or retired leaves the section; a returning Long Running bot appears again.
- **List membership**: tab classification (`B`, `S`, `L`, `C`) and subagent exclusion are owned by [Roster](../system/roster.md).

### Recent sort order

Rows sort by `lastActivityAt` descending (matching the relative time displayed on each row). Rows without an activity timestamp sort last; ties sort by row key in ascending order. Wall clock, selection, `lastSentAt`, and `lastSeenAt` are not sort inputs.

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
- [Persistence](../system/persistence.md) — persisted sidebar state in `state.json` and local fixed-bot preference.
- [Platform](../system/platform.md) — build stamp source, validation, and launch snapshot.
