# Keyboard and shortcuts

Global shortcut registry, application menu bindings, window Tab focus cycle, Esc precedence order, and exact-match key rules.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | None |
| Code | `PrimeFleet`: `CommandKeyMonitor`, `ComposerFocusKeyMonitor`, `FocusCycleKeyMonitor`, `ListToggleKeyMonitor`, `MainWindowShortcutGate`, `NewSessionKeyMonitor`, `QuickSearchKeyMonitor`, `App`; `FleetCore`: `FocusCycle`, `BotLinkFocus`, `NewSessionKeyLogic`, `QuickSearchKeyLogic` |

## 1. Purpose and boundaries

- Owns: global shortcut registry, menu items bound to global shortcuts, list-scoped shortcut rule, exact-match key monitoring for `Cmd+N` / `Cmd+Shift+N`, `F` / `Cmd+F`, and `Cmd+Shift+E`, window-wide `Tab` / `Shift+Tab` focus cycle, and `Esc` precedence order.
- Does not own: component-local keys active only inside a focused control — quick search `Up`/`Down`/`Return`/`Tab` → [Quick search](sidebar/quick-search.md); composer Return/Shift+Return/Option+Return/Control+Return/Command+Return → [Composer](composer.md); popover `↑`/`↓`/`Tab`/`Enter`/`Esc` → [Popovers](composer/popovers.md); focused Mic/Stop, clip action, and unsent-clips disclosure activation → [Voice](voice.md); trace `Space`/`Return` → [Activity trace](conversation/activity-trace.md); focused bot link `Return` activation → [Markdown and media](conversation/markdown-and-media.md); tree `Up`/`Down`/`Return` → [Subagent tree](inspector/subagent-tree.md).

## 2. Model

### Global shortcut registry

New Session, list cycling (`Ctrl+Tab`, `Cmd+E`, `Cmd+Shift+E`), composer focus, quick search,
and voice recording shortcuts act only while the main window is key and no sheet, confirmation
dialog, or modal panel is open. Local keyboard monitors share this check and leave keys to the modal
UI. Quote Selection, the recording menu shortcut, and main-window commands in the View and Sidebar
menus use the same gate at action time, whether invoked by a menu click or a key equivalent. The
gate also blocks these commands for a native AppKit sheet or modal window, and while an app dialog
is pending even before its sheet attaches. Switch List, Quote Selection, and the recording item
do not disable their menu key equivalents when an app dialog opens; the action-time gate blocks
their actions. The modal UI's own shortcuts remain available.

| Shortcut | Menu item | Scope / condition | Action | Owning component |
|---|---|---|---|---|
| `F` | — | Main window, exact bare `F` (no Command/Shift/Option/Control), only when focus is not inside an editable text control (including a temporarily disabled composer) | Open cross-tab bot/session quick search | [Quick search](sidebar/quick-search.md) |
| `Cmd+F` | `Sidebar › Find Bot or Session…` | Main window, exact `Cmd+F` (including while composer or another editable field is focused) | Open cross-tab bot/session quick search | [Quick search](sidebar/quick-search.md) |
| `Ctrl+Tab` | — | Main window, including while composer focused (inserts no tab, focus does not move) | Cycle sidebar tabs `B → S → L → C → B` | [Sidebar](sidebar.md) |
| `Cmd+E` | `Sidebar › Switch List` | Main-window action-time gate, including while composer focused (Edit menu has no Find items) | Cycle sidebar tabs `B → S → L → C → B` | [Sidebar](sidebar.md) |
| `Cmd+Shift+E` | `Sidebar › Switch List Backward` | Main window, including while composer focused; exact match only (intercepted ahead of menu matching so it never fires `Cmd+E`); inert while quick search is open | Cycle sidebar tabs in reverse `B → C → L → S → B` | [Sidebar](sidebar.md) |
| `Cmd+Shift+[` | `Sidebar › Show Bots` | Main window (no modal), including while composer focused; no-op if already on Bots | Switch to Bots (`B`) tab | [Sidebar](sidebar.md) |
| `Cmd+Shift+]` | `Sidebar › Show Sessions` | Main window (no modal), including while composer focused; no-op if already on Sessions | Switch to Sessions (`S`) tab | [Sidebar](sidebar.md) |
| — | `Sidebar › Show Long Running` | Menu item | Switch to Long Running (`L`) tab | [Sidebar](sidebar.md) |
| — | `Sidebar › Show Cron` | Menu item | Switch to Cron (`C`) tab | [Sidebar](sidebar.md) |
| `Cmd+D` | `View › Hide Sidebar` / `Show Sidebar` | Main window (no modal) | Toggle sidebar visibility without changing selection | [UI architecture](../ui.md) |
| `Cmd+Shift+X` | `Sidebar › Pin / Unpin` | Visible list only, when the selected row can be pinned (see [Sidebar](sidebar.md)) | Toggle pin/unpin of selected row | [Sidebar](sidebar.md) |
| `Cmd+1`…`Cmd+9` | `Sidebar › Go to Bot/Session 1…9` | Main window (no modal); visible list in [sidebar order](sidebar.md); no-op beyond list length | Select N-th visible row | [Rows](sidebar/rows.md) |
| `Cmd+N` | `Sidebar › New Session` | Exact match only; no `File › New Window` | Quick-create new session (home dir, default model) | [New session](sidebar/new-session.md) |
| `Cmd+Shift+N` | `Sidebar › New Session with Options…` | Exact match only | Open New Session options sheet | [New session](sidebar/new-session.md) |
| `Cmd+K` | — | Main window | Focus composer; if draft is empty, insert `/` to open slash popover (never overwrites an existing draft) | [Composer](composer.md), [Popovers](composer/popovers.md) |
| `Cmd+'` | `Edit › Quote Selection` | Main-window action-time gate; transcript text selected (never editable fields) | Append selection as Markdown blockquote and move focus to end of draft | [Composer](composer.md) |
| `Cmd+S` | `File › Start Voice Recording` / `Stop & Send Voice Recording` / `Stop & Save Voice Clip` (when `Multi` is active on a main recording; replaces Save) | Main-window action-time gate, when voice recording can be toggled | Toggle voice recording | [Voice](voice.md) |
| `Cmd+B` | `View › Toggle Side Question (/btw)` | Main window (also works before or during `Cmd+S` recording) | Toggle Side Question (BTW) mode, or re-route active voice recording to/from BTW | [Side questions](side-questions.md), [Voice](voice.md) |
| `Cmd+Option+I` | `View › Show Subagents` | Anywhere in main window | Toggle inspector without stealing composer focus | [Inspector](inspector.md) |
| `Cmd+[` | `Go to Parent Subagent` | Viewing a descendant in subagent view | Move up one level per press | [Subagent view](conversation/subagent-view.md) |

### Sidebar-focused directional keys

- `Left` / `Right`: step to the adjacent tab in `B | S | L | C` order (clamped at edges) **only** while the sidebar list has keyboard focus (in the composer, arrows keep moving the text cursor).
- `Up` / `Down`: normal row selection while the sidebar has keyboard focus.

### Tab focus cycle

When Accessibility › Keyboard › Full Keyboard Access is on, the window focus monitor leaves
`Tab` and `Shift+Tab` to macOS, regardless of Keyboard navigation or whether Rebirth is
shown. The monitor also leaves native button activation to macOS in either this mode or the
Rebirth key-view loop below. Component-local handling inside quick search, composer popovers,
and IME composition is unchanged.

When the custom cycle applies, `Tab` advances through present targets in order and `Shift+Tab`
reverses. Caps Lock does not change either direction.

1. Composer
2. Voice button
3. OK quick reply button (when shown and enabled; see below)
4. Unsent-clips **Show all N / Show less** disclosure (when the bar shows more than three unsent clips; see [Voice](voice.md))
5. Enabled voice clip actions ([Voice](voice.md)): Discard in unsent row order, then Undo in the mounted transcript's order
6. Visible activity trace controls (when the transcript has activity groups: steps through each group header and each open group's expandable rows before exiting)
7. Bot links in the active transcript, in transcript order (item order, then inline order within the item; [Markdown and media](conversation/markdown-and-media.md))
8. Subagent tree (when visible with subagents)
9. Sidebar (skipped when hidden)

Only present targets participate. The composer stop participates only while its editor is mounted: while a recording runs, the recording strip replaces the editor ([Voice](voice.md)), the composer stop is skipped in both directions, and the Mic / Stop slot keeps its stop. The OK quick reply button participates only while it is shown and enabled ([Composer](composer.md)): a root session is selected, no recording is running, inline Side Question mode is off, and the target is not waking or sending. Otherwise the stop is skipped in both directions and the remaining order is unchanged. There is no Tab trap. Moving focus onto the OK button never sends anything; it activates only on click (or a native button press when Full Keyboard Access is on). Slash and mention popovers keep their own `Tab` completion behavior ([Popovers](composer/popovers.md)).

Focusing a voice clip action reveals its row and does not activate it. Focusing the unsent-clips disclosure does not toggle it; `Space` / `Return` (keypad `Enter`) on the focused disclosure expands or collapses the bar list ([Voice](voice.md)). The cycle skips disabled and collapsed rows and never expands the transcript window. If a focused action or the focused disclosure disappears or becomes disabled, an activation key does nothing; the next `Tab` or `Shift+Tab` re-enters at the first or last available stop, respectively.

Focusing a bot link reveals the link itself — its inline run within the message, so a reply taller than the viewport still brings the link into view, never expanding the transcript render window — and does not open it; `Return` / keypad `Enter` on the focused link activates it with the same selection operation as clicking it ([Markdown and media](conversation/markdown-and-media.md)). `Space` is not bound to bot links. The link stops exist only while the transcript renders links (final, non-elided replies and a roster match), and the whole family is skipped in both directions while the list is empty. If the focused link disappears or its bot leaves the sidebar, an activation key does nothing and the reveal falls back to the link's message row; the next `Tab` or `Shift+Tab` re-enters at the first or last available stop, respectively. A root/child transcript swap or session switch never inherits link focus.

## 3. States and transitions

### `Esc` precedence order

When `Esc` is pressed, the highest matching condition handles it and stops propagation:

| Priority | Condition | Result |
|---|---|---|
| 1 | Focused editor has active IME composition | Handled by IME (never intercepted) |
| 2 | Quick search overlay is open | Dismisses quick search without changing active tab or selection, and restores prior focus |
| 3 | Slash or bot-mention popover is open | Closes popover (keeping typed text; mention dismisses for current token without unfocusing composer) |
| 4 | Voice recording is active | Cancels and discards recording without transcribing, from anywhere in the main window |
| 5 | Inline Side Question (BTW) mode is active | Exits Side Question mode |
| 6 | Voice clip action or the unsent-clips disclosure has keyboard focus | Leaves the action and returns to the sidebar when visible, or the composer otherwise |
| 7 | Activity trace control has keyboard focus | Leaves trace focus without altering composer, voice, subagent tree, or sidebar shortcuts |
| 8 | Bot link has keyboard focus | Leaves the link and focuses the composer (the sidebar when no composer is shown) |
| 9 | Subagent tree has keyboard focus | Leaves tree focus without closing the inspector panel |
| 10 | Composer has focus (popovers closed) | Unfocuses composer and returns focus to the sidebar when visible, so arrow keys navigate the list again |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| `N` + Command key event | Main window shortcuts allowed, any modifier combination with Command + `N` | Local key monitor intercepts ahead of menu matching: exact `Cmd+N` triggers quick create, exact `Cmd+Shift+N` opens options sheet, and other combinations (such as `Cmd+Option+N`) do nothing |
| `F` / `Cmd+F` key event | Main window shortcuts allowed | Local key monitor intercepts ahead of menu matching: exact bare `F` (outside editable text controls, including a temporarily disabled composer) or exact `Cmd+F` opens quick search; other `F` modifier combinations (such as `Cmd+Option+F`, `Cmd+Shift+F`, or `⌃⌘F`) do not trigger `Sidebar › Find Bot or Session…` |
| Hold Command key | Main window focused | Shows `1`…`9` badges on the first 9 visible rows of the visible list ([Rows](sidebar/rows.md)) |

## 5. Edge cases and invariants

- **List-scoped shortcuts**: `Cmd+1`…`Cmd+9`, Command-held number badges, and `Cmd+Shift+X` act exclusively on the currently visible sidebar list.
- **No `File › New Window`**: removed so `Cmd+N` belongs to New Session alone.
- **No `Edit › Find` collision**: Edit menu has no Find items, leaving `Cmd+E` free for `Sidebar › Switch List` and `Cmd+F` free for `Sidebar › Find Bot or Session…`.
- **No Esc-to-close inspector**: `Esc` never closes the inspector.
- **Rebirth confirmation keys**: the status-line item has no global shortcut or custom Tab stop.
  The main-window shortcut rules above apply when the [Rebirth dialog](status-line.md) is open.
  The button and both dialog actions participate in native Full Keyboard
  Access and VoiceOver. Only explicit activation of the confirm action can send. `Esc` cancels;
  initial `Return` cancels or does nothing; focus alone never sends.
- **Rebirth Tab delegation**: with Full Keyboard Access off, a visible Rebirth button and System
  Settings › Keyboard › Keyboard navigation enabled select the native key-view loop. The monitor
  starts it directly when the composer has focus so the editor does not swallow the key. Rebirth
  has no custom stop. Otherwise, with Full Keyboard Access off, the custom cycle applies.

## 6. Unshipped approved targets

None.

## 7. Related components

- [UI architecture](../ui.md) — columns and single-interface rule.
- [Sidebar](sidebar.md) — list switching, pinning, and `Cmd+1`…`Cmd+9`.
- [Quick search](sidebar/quick-search.md) — cross-tab quick-search overlay, `F` / `Cmd+F` triggers, and overlay-local keys.
- [New session](sidebar/new-session.md) — `Cmd+N` / `Cmd+Shift+N` flows.
- [Composer](composer.md) — editor-local Return keys and Quote Selection.
- [Popovers](composer/popovers.md) — popover-local `↑`/`↓`/`Tab`/`Enter`/`Esc`.
- [Voice](voice.md) — `Cmd+S`, File menu, and `Esc` discard.
- [Side questions](side-questions.md) — `Cmd+B` and `Esc` exit.
- [Inspector](inspector.md) — `Cmd+Option+I` and no Esc-to-close.
- [Activity trace](conversation/activity-trace.md) — Tab traversal and `Esc` exit.
