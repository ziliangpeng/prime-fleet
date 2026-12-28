# Quick search

Compact floating overlay for searching and jumping to any active bot or root session across all four sidebar tabs (`B`, `S`, `L`, `C`).

| | |
|---|---|
| Parent | [Sidebar](../sidebar.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuickSearchOverlayView`, `QuickSearchTextField`, `QuickSearchFlow`, `QuickSearchKeyMonitor`, `MainWindowView`; `FleetCore`: `QuickSearchMatcher`, `QuickSearchState`, `QuickSearchKeyLogic`, `QuickSearchFocusLogic`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: quick-search overlay layout and compactness, live case-insensitive display-name matching and ranking across `B`/`S`/`L`/`C`, empty-roster and no-match states, overlay-local keys (`Up`/`Down`/`Return`, Tab containment, click-to-open, click-outside-to-dismiss), atomic tab-switch + selection activation, and focus restoration on dismiss and confirm.
- Does not own: global `F` / `Cmd+F` triggers, editable-field gating, menu registration, and `Esc` precedence → [Keyboard](../keyboard.md).
- Does not own: sidebar tab classification and active-row inclusion → [Roster](../../system/roster.md).
- Does not own: row status tint precedence → [Rows](rows.md).
- Does not own: offline dwell-wake state machine and attachment path → [Waking](../../system/waking.md), [Daemon client](../../system/daemon-client.md).

## 2. Model

- **Overlay**: a compact floating card anchored near the top-center of the main window above a light click-to-dismiss backdrop. Contains:
  1. Single-line query input (`Find bot or session…`) with a leading search icon and a clear (`×`) button when the query is non-empty.
  2. Scrollable result list (bounded height) or a single-line empty / no-match message.
  3. Slim footer showing key hints (`↑↓ select`, `↵ open`, `esc close`) and the match count when non-empty.
- **Searchable corpus**: all active visible sidebar rows across `B`, `S`, `L`, and `C` in tab order (`B → S → L → C`, in [sidebar order](../sidebar.md) within each tab). Retired bots, archived sessions, and subagent child nodes are excluded. Each canonical row appears once: when a row is projected into `B` (an opted-in session, or a Long Running bot), its result is shown at its `B` position with a `B` badge.
- **Result row**: status dot (matching [Rows](rows.md) tint precedence and online/offline state), display name (italic when derived from first message), and a compact `B` / `S` / `L` / `C` tab badge with a full tab title tooltip. Each result is exposed to assistive technology as one button labeled with its display name and full tab title; only the highlighted result has the selected trait.
- **Matching and ranking**:
  - Empty or whitespace-only query shows the full searchable corpus in its sidebar order.
  - Non-empty query filters by case-insensitive substring on each row's display name (`localizedCaseInsensitiveContains`), ranked in three tiers while preserving sidebar order within each tier:
    1. Exact case-insensitive match
    2. Case-insensitive prefix match
    3. Case-insensitive substring match

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Closed | Initial state, after confirm, after dismiss, or when a modal sheet or dialog opens | Not rendered | Opened via [Keyboard](../keyboard.md) (`F` outside editable fields, `Cmd+F`, or `Sidebar › Find Bot or Session…`) |
| Open — empty roster | Opened while all four tabs have zero active rows | Focused query field and `No active bots or sessions.`; `Return` is a no-op | Dismissed (`Esc` or click outside) or roster populates |
| Open — browsing / matches | Opened with at least one matching row | Focused query field, highlighted result row (default index `0`), scrollable match list | Confirmed (`Return`, row click, or accessibility activation), query produces zero matches, or dismissed |
| Open — no matches | Live query matches zero active rows | Focused query field and `No matching bots or sessions.`; `Return` is a no-op | Query edited to match, cleared, or dismissed |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Open overlay | [Main-window shortcuts allowed](../keyboard.md#global-shortcut-registry) | Snapshots current live window focus (app focus target including OK quick reply, voice/trace focus, and first responder unwrapped from any shared field editor), clears active focus rings behind the overlay, opens with empty query and index `0`, and focuses the query field as the window's AppKit first responder so the first typed keystroke enters the query immediately without clicking (whether opened via `F`, `Cmd+F`, or the menu) |
| Edit query | Overlay open | Filters results live and resets highlight to index `0` |
| `Up` / `Down` | Overlay open, no active IME composition | Moves highlighted row by `-1` / `+1`, clamped to `0 ..< count`, and scrolls it into view |
| `Return` / Keypad Enter, click a row, or activate a result via assistive technology | Overlay open, highlighted or invoked match exists; keyboard confirmation requires no active IME composition | Closes overlay; atomically switches to the result's badged tab (`B`/`S`/`L`/`C`) and selects the row via the existing selection, persistence, unread-clearing, dwell-wake, and attachment path (returning to root if viewing a subagent child of the same row); restores composer focus if opened from composer, otherwise sidebar focus when visible, unless a composer-focus request is still pending, which wins instead (see Pending composer-focus requests below) |
| `Return` / Keypad Enter | Overlay open, zero matches and no highlighted row | Consumed as a no-op; overlay stays open |
| `Esc` or click outside | Overlay open (for `Esc`: no active IME composition) | Closes overlay without changing active tab or selection, and restores the snapshotted focus (including composer, OK quick reply button, an available voice clip action, the unsent-clips disclosure, a still-listed focused bot link, or non-composer text fields), unless a composer-focus request is still pending, which wins instead (see Pending composer-focus requests below); clicking non-interactive areas inside the card does not dismiss |
| `Tab` / `Shift+Tab` | Overlay open, no active IME composition | Consumed as a no-op so focus stays inside the overlay |
| Roster refresh while open | Overlay open | Preserves highlight on the previously highlighted entry if still in results; otherwise clamps index into bounds |

## 5. Edge cases and invariants

- **Atomic cross-tab selection**: switching to a result on another tab updates both `visibleList` and that tab's selection in one step, without attaching to or clearing unread state on the target tab's previously selected row.
- **Confirmation identity**: `Return` resolves the highlighted row by identity against the latest results, even if the display order changed before the overlay updated. If a highlighted or invoked row disappeared before confirmation, do not activate another row; dismiss and restore prior focus.
- **Immediate AppKit first-responder focus**: the query input is backed by an AppKit `NSTextField` (`QuickSearchTextField`) that claims `window.makeFirstResponder(_:)` on attach and re-asserts on the next main-queue turn (while active and no modal/sheet is present), so clearing `MainWindowView.appFocus` in the same update transaction never leaves `window.firstResponder` on `NSWindow`; clicking the clear (`×`) button also re-asserts first responder on the query field.
- **IME safety**: while the query field has active marked text, programmatic text sync does not overwrite the field and `Esc`, `Return`, `Up`, `Down`, and `Tab` pass through to the input method.
- **Modal preemption**: presenting a modal sheet or confirmation dialog (such as New Session options, Retire, or Model Switch) dismisses an open quick-search overlay without stealing focus back to the main window.
- **Overlay shortcut containment**: while quick search is open, `Cmd+K`, `Ctrl+Tab`, `Cmd+Shift+E`, `Cmd+N`, and `Cmd+Shift+N` do not steal focus or mutate state behind the overlay. The main-window menu key equivalents (`Cmd+B`, `Cmd+S`, `Cmd+D`, `Cmd+Option+I`, `Cmd+E`, `Cmd+[`, `Cmd+'`, `Cmd+Shift+[`/`]`, `Cmd+Shift+X`, `Cmd+1`–`9`) are refused by the main-window action-time gate while the overlay is presented: no focus moves, recordings, or list/selection/pin changes run behind the overlay. The Find Bot or Session menu item stays available.
- **Pending composer-focus requests**: while the overlay is open, a pending composer-focus request from a flow that completed underneath (for example New Session) is neither consumed nor dropped — the overlay keeps keyboard focus; when the overlay closes by dismissal or confirmation (not modal preemption), a still-pending request is re-issued so the composer takes focus exactly once.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Sidebar](../sidebar.md) — owning parent component and `B`/`S`/`L`/`C` tabs.
- [Rows](rows.md) — status tint precedence and derived display-name styling.
- [Keyboard](../keyboard.md) — `F`, `Cmd+F`, menu item, and `Esc` precedence.
- [Roster](../../system/roster.md) — active bot and session membership.
- [Waking](../../system/waking.md) — offline dwell-wake triggered by selecting an offline match.
