# Product requirements

Prime Fleet is a native macOS chat app for long-running Prime Agent sessions that are registered as
FleetOS bots. It is a prototype: simple, usable, expected to be rewritten.

## P1. Window layout — CONFIRMED

- One window, two panes, like a desktop chat-bot app.
- Left: a sidebar with one row ("tab") per bot.
- Right: the conversation with the selected bot: the full history of the bot's output and an input box.

## P2. Which bots are shown — CONFIRMED

- The Bots list shows exactly the entries of the fleet roster
  (`~/.prime/agent/fleet/fleet.json`) whose `status` is `active`.
  Ordinary sessions and retired bots are not shown (ordinary sessions have their own list; P4).
- The roster is re-read regularly (PROPOSED: every 3 s while the app is frontmost, every 15 s otherwise).
  New bots appear, retired bots disappear, without restarting the app.
- A bot's identity is its **name**. When a bot is reborn (same name, new `sessionId`) it keeps its row,
  pin and position; the chat pane switches to the new session.

## P3. Sidebar ordering — CONFIRMED

- Two sections: **Pinned** (top) and **Recent** (below).
- The user pins and unpins a bot from the row's context menu. A newly pinned bot goes to the end of Pinned.
- Pinned bots keep the order the user gives them by drag and drop (drag only within Pinned — PROPOSED).
- Recent sorts all unpinned rows together, newest first. A row uses the time of the last successful
  send from this app (`lastSentAt`), or its last activity (`lastActivityAt`) if never messaged from
  this app. Rows with no timestamp sort last; ties sort by row key in ascending order.
- Selecting a row does not change its sort timestamp. Background activity does not change the
  sort timestamp for rows already messaged from the app.
- Pins, order and send times persist across app restarts, keyed by bot name.

## P4. Sidebar — CONFIRMED (v1 scope)

- A compact segmented control at the top of the sidebar switches between two lists: **Bots**
  (active FleetOS bots, keyed by bot name) and **Sessions** (all other root Prime Agent sessions,
  keyed by session id). The choice is persisted in `state.json`; switching keeps each list's own
  selection, pins, manual pinned order and send times (the P3 rules apply to both lists).
- The Sessions list shows root sessions (`rlmDepth` 0) from the daemon session list that are not
  active `fleet.json` entries and are not archived; drafts and live/saved sessions are shown,
  subagents are never shown. A session's display name is its `sessionName`; an unnamed session
  shows the first characters of its first message (single line, truncated) in italics.
- Ctrl+Tab toggles between Bots and Sessions, also while the input bar has focus (the composer
  inserts no tab and keyboard focus does not move). `Cmd+E` (and Sidebar → Switch List) toggles the
  same way — a left-hand alternative that also works while the input bar has focus (the app's Edit
  menu has no Find items, so nothing else claims the key). Cmd+1…9, the Command-held number badges and
  Cmd+Shift+X act only on the visible list.
- Shortcuts: `Cmd+Shift+[` shows Bots and `Cmd+Shift+]` shows Sessions (also Sidebar → Show Bots /
  Show Sessions); they work while the input bar has focus, and pressing the key for the list already
  shown does nothing. Left / Right arrow keys also show Bots / Sessions, but only while the sidebar
  list has keyboard focus; in the composer, arrows keep moving the text cursor. Up/Down in the
  sidebar keep normal row selection.
- `Cmd+D` (View → Hide Sidebar / Show Sidebar) hides or shows the sidebar in every skin without
  changing selection. The sidebar header and, when hidden, the leading edge of the conversation
  header provide the same toggle, including when nothing is selected. The chat uses the freed
  width and the app remembers the choice across restarts. Keyboard focus skips a hidden sidebar.
- Status dot: online (green), offline (hollow grey; the whole row greyed out).
- Bot name.
- Right side: a spinner and `working` while the bot is running a turn; otherwise the relative time of last
  activity (`2m`, `1h`, `3d`).
- Unread dot when the bot has a new assistant reply the user has not viewed; cleared when the row is selected.
- Pinned rows have a subtle light blue rounded background (light and dark mode) so Pinned stands out from
  Recent; the selection highlight takes precedence when a pinned row is selected. Recent rows have no row tint.
- Context menu: Pin / Unpin.
- Shortcut: `Cmd+Shift+X` (and Sidebar → Pin / Unpin) toggles pin/unpin of the selected row.
- Shortcuts: `Cmd+1`…`Cmd+9` (and Sidebar → Go to Bot/Session 1…9) select the N-th visible row in
  the sidebar (Pinned first, then Recent); numbers beyond the list length do nothing.
- While the Command key is held, each of the first 9 visible rows shows its shortcut number
  (a small trailing number capsule); releasing Command or the app losing focus hides them.

## P5. Conversation pane — CONFIRMED

- Shows the current session's transcript, including history before context compactions.
- User messages: right-aligned bubbles, plain text.
- Assistant text: left, full width, rendered Markdown (paragraphs, bullet and numbered lists, headings,
  fenced code, tables, bold/italic/inline code/links). Text is selectable.
- Markdown tables use the full available conversation width in every skin, even where prose has
  a narrower reading measure. Cells wrap as the pane resizes. Horizontal scrolling is only used
  when the pane cannot fit all columns at the readable minimum of 60 pt per column, plus gaps and insets.
- Everything between two visible messages that is not user or assistant text (tool calls, tool results,
  subagent replies, heartbeats, messages from other agents, thinking) collapses into one line
  `▸ ran N tools` that expands to one line per event and, on a second click, the full content
  (truncated to a sane length).
- The first user message of a session (the bot's start prompt) is collapsed into `▸ session start prompt`.
- A compaction shows as a thin divider `context compacted`.
- Failed or aborted assistant turns show a short red line with the error.
- New output appears live, as in the terminal UI (streamed from daemon events); a `working` indicator
  shows at the bottom while the bot is busy.
- Transcript timestamps (issues #76, #124): a narrow left gutter carries a tiny
  `HH:MM` per item and per tool row, aligned to the item's first line; a time equal to
  the previous row's minute is dimmed further. A timestamp on a day other than the
  current one also shows its date (`Dec 1, 14:02`, with the year when it differs from
  the current year; issue #93); the gutter label stays on one line in its fixed
  column. Hovering a gutter label shows the row's exact time as a tooltip. All of it
  is ~10 pt in tertiary / quaternary label colors, correct in light and dark mode;
  12h/24h follows the system setting, and items without a timestamp show nothing.
- A read-only status line under the input bar shows what the selected bot or session is running:
  model (`model.name`, falling back to `model.id`), thinking level, current activity detail
  (compacting, quota parked, running bash, running tools, streaming — the most specific one),
  running subagents, registered cron, queued messages (plus steering / follow-up counts), the
  cumulative input/output token counts (`257k in / 2.4k out`, token counts in k/M, shown next to
  the context item whenever at least one side is non-zero) and the context size against the
  model's context window (`ctx 103k / 300k (34%)`). At >= 80% of the window the context item uses
  a warning color. The cumulative cost (`$0.29`, two decimals) is not a line item; it shows in the
  context and token items' tooltips. Items that are false or empty are left out; an offline entry shows only
  what is known (the model) or nothing. Most items come from the daemon `list` row the roster
  refresh already fetched and update with the refresh cadence (P2); the context item comes from a
  read-only session-scoped `get_session_stats` request, fetched when an entry is selected/attached
  and after each `turn_end` / `agent_end` / compaction event of the attached session — no polling
  beyond that. The fields are optional, so older daemons keep working (a missing context field
  simply hides the context item).
- The status line's model and thinking items are menus (issue #89). Picking a
  model switches immediately: the daemon `set_model` is sent right away, with
  no confirmation dialog — unless the target model's `contextWindow` (optional
  in the `get_available_models` response) is known and smaller than the
  session's current context size (`get_session_stats`'s `contextUsage.tokens`);
  only then a warning dialog naming both sizes is confirmed before `set_model`
  is sent. Unknown window or unknown context size never blocks the switch.
  Picking a thinking level likewise sends `set_thinking_level` immediately
  (non-destructive, no dialog). After either switch the roster is refreshed
  (the daemon sends no session event), and a refusal shows as an error line.

## P6. Input — CONFIRMED

- Multi-line input. **Return**, **Option+Return**, and the **Send** button always send as **steer**
  (delivered into the running turn). **Shift+Return** and **Shift+Option+Return** insert a newline.
  Control+Return inserts a line break and Command+Return does nothing (AppKit's own key bindings).
  Return while an input method (e.g. Chinese IME) is composing must not send.
- The composer does not display a steer/follow-up key hint.
- Each queued/pending user message shows a small tag `steer` or `follow-up` until the daemon delivers
  it into the transcript.
- A sent message appears as a pending bubble until it shows up in the transcript.
- On failure the text stays in the input and an error line is shown.
- Messages must arrive at the bot as a genuine **user** message (not an agent-to-agent message).
- Sending to an offline bot wakes it automatically and shows `waking…` meanwhile.
- Per-bot drafts are kept while the app runs.
- Quote Selection (issue #185): select transcript text, then use Edit › Quote Selection
  (`Cmd+'`) or click the floating Quote button when shown. The selection is appended as
  a Markdown blockquote and focus moves to the end of the draft. Repeat to answer multiple
  quotes in one message. The command does not quote editable fields or leave changed
  clipboard contents.
- Slash commands (issue #94): typing `/` as the **first character** of the composer opens an
  inline popover directly above the input box (a `/` mid-sentence or on a later line never
  does). It lists `/model`, `/thinking` and the session's skills (daemon `get_commands`,
  shown as `/skill:<name>`; an unsupported or failed query just leaves the skills out),
  filtered live while typing (case-insensitive substring), at most ~7 rows with the active
  row scrolled into view. `↑`/`↓` move the selection, `Tab` completes the command name,
  `Enter` accepts the selected row (while the popover is open a half-typed command is never
  sent), and a mouse click accepts too. `/model` and `/thinking` enter a second-level
  picker of the available models / thinking levels, filtered the same way; accepting one
  calls the same immediate-switch action as the status line's menus (including the
  context-window warning) and clears the composer. Accepting a skill inserts
  `/skill:<name> ` so the user types the request and sends it as a normal message. While
  the row is offline the two commands stay listed with an offline note, and accepting them
  shows a brief inline error instead of failing silently.
- Bot mentions (issue #107): typing `@` at the start of the composer or right after whitespace opens
  an inline popover directly above the input box listing the active bots (sidebar order, Pinned then
  Recent) with their online status dots; an `@` inside a word (e.g. an email address) never opens it.
  It offers the other bots while chatting with a bot (never the bot itself) and all active bots in a
  non-bot session, on both the Bots and the Sessions tabs. Typing after the `@` filters live
  (case-insensitive substring); `↑`/`↓` move the selection, `Tab`/`Enter` or a mouse click accepts and
  inserts `@<bot-name> ` at the cursor (no double space when one already follows), also mid-sentence.
  `Esc` dismisses the popover for the current token without unfocusing the composer; typing on
  re-opens it. None of the keys are intercepted while an input method has active marked text. The
  mention is plain text — no special wire protocol or routing.
- Voice input (issues #115, #127): the mic button in the input bar records a 16 kHz WAV clip for one
  row; Stop (or Space/Return on the focused mic button) immediately shows the recording as a
  right-aligned **voice clip bubble** in the chat — a Play/Pause button, a clickable 24-bar waveform
  (click a position to seek and play), and the clip duration (`0:08`, or `0:03 / 0:08` while playing) —
  and the input bar returns to the idle mic button at once. The clip shows `Transcribing…` while
  transcription and delivery run in the background. The transcript is sent as a normal user
  message to the recorded row (waking it if offline, never touching the unsent draft). After
  delivery the clip shows a compact `transcribed 1.4s` caption. An empty transcript or a failure
  in either step shows the inline voice error and leaves a `Retry` action on the playable clip
  in every skin (issue #179), without requiring a new recording. Clips and their failure details
  persist across restarts (bounded to the 200 most recent) and stay playable after switching rows.
  While recording (issues #192, #197), `Cmd+S` stops and sends the recording from anywhere in the
  main window. Plain `Esc` cancels and discards it without transcribing, also from anywhere in the
  main window. If the focused composer editor is handling input method composition or an open
  popover, it keeps its normal `Esc` behavior.
- `Cmd+K` focuses the composer; with an empty draft it inserts `/` so the slash popover
  opens right away (an existing draft is never overwritten). `Esc` closes an open popover
  (keeping the text); with the popover closed it unfocuses the composer and returns focus
  to the sidebar, so the arrow keys navigate the list again.

## P7. Open in Terminal — REMOVED (#56)

Removed: unused by the owner, and its AppleScript Terminal.app launcher asks for macOS Automation
permission, which is hard to grant on a managed machine. No replacement; the app still coexists with
terminal clients attached to the same session (A3).

## P8. Out of scope for v1 — CONFIRMED

Aborting a turn; showing bot state files, question counts, costs, models or
heartbeats; notifications or Dock badges; bot lifecycle actions (create, rebirth, rename —
retire and reinstate are P12); archived sessions beyond the P12 archive/restore
(the Sessions list shows drafts and live/saved sessions only); history of
previous sessions of a reborn bot; images and attachments;
search; settings UI (settings are edited in the state file); menu bar icon; login item;
Developer ID signing.

## P9. New session — CONFIRMED (issues #27, #49, #103)

- A small "+" button in the sidebar header, next to the Bots | Sessions control, always shown on
  both the Bots and Sessions lists (issue #103); also Sidebar menu items "New Session" with `Cmd+N` and
  "New Session with Options…" with `Cmd+Shift+N`. All of them also work from the Bots list and
  switch to Sessions (as the conversation pane follows the new row). The two keyboard shortcuts
  are matched exactly (a local key monitor owns every N+Command key event ahead of menu matching,
  so `Cmd+Shift+N` can never fire the `Cmd+N` item and other combinations like `Cmd+Option+N` do
  nothing) and do nothing while the options sheet is open; the app has no File > New Window item,
  so `Cmd+N` belongs to New Session alone.
- "+" and `Cmd+N` create immediately, without the sheet: the working directory is the home
  directory and the model is the daemon/CLI default (issue #49).
- Option-click on "+" and `Cmd+Shift+N` open the sheet (issue #27): working directory (default:
  the home directory; text field plus a folder picker) and an optional model as `provider/model`
  (empty means the daemon/CLI default). Create / Cancel.
- The "+" tooltip says both: "New session (⌥-click for options)".
- Create sends the daemon `create` command without a sessionPath (docs/daemon-protocol.md); on
  success the new session appears in the Sessions list at once (immediate roster refresh; a
  provisional row stands in if the roster lags), is selected and attached, and the input bar is
  focused. The first message is typed by the user as usual (P6).
- Errors (daemon unreachable, create rejected, malformed model) show inline in the sheet, which
  stays open; a create already in flight disables Create, so a double-click never creates two
  sessions; a second quick trigger while a create is in flight does nothing (no second create, no
  sheet). A failed quick create opens the sheet with the error.
- The new session is a normal non-bot session; it is not added to `fleet.json`.


## P10. Subagent tree — CONFIRMED (issue #50)

- A right-side panel shows the subagent tree of the current top-level session (the sidebar's
  selected row). It opens from the status line's `⑂` item or `Cmd+Option+I` (View › Show Subagents)
  and stays independent from what the main pane shows; opening it never takes focus from the input
  box. It is a trailing panel column, user-resizable by dragging its leading edge
  (default ~260 pt, range ~200–480 pt; the chosen width persists in `state.json`),
  hidden below a minimum window width (~900 pt). Its visibility survives sidebar
  switches; there is no Esc-to-close.
- The tree is built from the daemon roster only (`list --all`): a child row links to its parent by
  `parentSessionPath` matching the parent row's `sessionFile`, exactly one `rlmDepth` below it;
  `rlmChildId` rides along. It works while the root and the children are offline; no session files
  are read. Rows whose parent path matches nothing are orphans and stay out of the tree.
- A node's status has two axes: outcome (running, idle, done, cancelled, error — from the row's
  liveness and activity, `taskState`/`statusLabel` when the daemon reports them) and worker
  (loaded = filled dot, unloaded = hollow dot). A live worker with `isBashRunning` is running
  even when the row's activity is idle.
- The panel shows the tree only: root, children indented, grandchildren further, in stable spawn
  order (`created`). Running and idle nodes come first; error nodes always stay visible (red);
  done/cancelled nodes fold into one `+ N finished` row (newest first once expanded, with a filter
  field above 20 finished rows). The selected node is never folded away. A row shows status dot,
  name (middle-truncated), short model and duration. A root without children shows
  "No subagents".
- Selection: the sidebar selection picks the root; the tree selection (a node in that root's tree,
  the root by default) lives in the panel. Switching the sidebar row resets the tree selection to
  the root. Arrows move the tree selection; Return selects. The main pane follows the tree
  selection: a selected child replaces the root conversation until the user returns to the root
  (breadcrumb click, `Cmd+[`, or selecting the root in the panel). The child view has a tinted
  header strip with a clickable breadcrumb (root › child › grandchild), status, model, duration,
  ctx and a collapsible task prompt. A child whose worker is loaded shows its live transcript
  read-only — attached only while it is viewed, detached on leaving; the input box is replaced by
  "Read-only — talk to the parent", the status line shows the child's model/ctx and keeps the root's
  `⑂` item, and nothing is ever sent to a child. An unloaded or finished child shows a summary page
  only: full task plus a final answer preview (from the parent's child-terminal notice data or the
  roster row); no wake, no load button. A deleted viewed child falls back to its parent with a
  notice; new children never move the selection. Opening a failed child clears the red dot.
- The status line's `⑂` item shows while the root ever had children: `⑂ N` with N = live
  descendants (running + idle). The count uses the accent color while any descendant is running,
  normal text color when all live descendants are idle, and dim text when none are live. An unseen
  failure takes precedence and tints it red. The tooltip lists running and live-idle names separately.
- The parent's conversation shows one clickable spawn line where a subagent was spawned:
  `⑂ name · status · Open ›` (issue #52). Live `rlm_child_update` session events add the line at
  the end of the conversation (the event never appears in the attach snapshot); for finished
  children the parent's `rlm_child_terminal_notice` message anchors the line in the history.
  One line per child (`rlmChildId`), no live duration; the status comes from the tree model (one
  source). `Open ›` selects the child in the tree — the same action as clicking its tree row,
  opening the child view — and the panel's visibility is unchanged.
- The parent's sidebar row carries a red dot while a failed descendant is unopened; opening the
  panel clears it (the last open time per root persists in `state.json`).

## P11. Waking — CONFIRMED (issue #83; supersedes the wake button of #48 and the double-click wake of #75)

- Selecting an offline row in either list starts a 3 s dwell; staying on the row wakes it through
  the daemon (the same wake the send path uses: `openSavedSession` for bots, `create` with the list
  row's `sessionFile` for sessions) without sending anything, and the selected row attaches to it
  as after a send-wake (P6). Selecting another row, switching Bots/Sessions, or the row coming
  online cancels the dwell, so quickly scanning rows (mouse or arrow keys) wakes nothing. Switching
  to a list whose selected row is offline starts that row's dwell (the shown row counts as
  selected); a selection restored at app launch does not dwell by itself — the user must select a
  row.
- Online rows never schedule a dwell. Sending to an offline row still wakes it at once (P6,
  unchanged); a dwell dies when a send-wake starts, so a row is never woken twice.
- While dwelling the conversation area shows a short note whose seconds count down live
  ("Waking in 3 s…" → "Waking in 2 s…" → "Waking in 1 s…"), then "Waking…" while
  the wake runs. A failed wake shows its error in the conversation area with a Retry button that
  wakes at once; the failure never auto-retries — a roster refresh must not restart the dwell —
  and reselecting the row later (another row, then back) starts a new dwell.
- Subagent child views are unchanged: an offline child shows its summary page only, no wake.
- There is no wake button, no "Wake" context-menu item and no double-click wake.


## P12. Retire and Archive — CONFIRMED (issue #99)

Zero-token lifecycle actions in the sidebar, all of them reversible; no bot or
session data is ever deleted.

- **Row action button**: a compact trailing icon button (SF Symbol
  `archivebox`), hidden at rest and shown while the row is hovered or
  selected, on every row of both lists. Tooltip `Retire bot` in Bots,
  `Archive session` in Sessions. Each list's context menu carries the
  matching item (`Retire Bot…` / `Archive Session`).
- **Retire Bot** (Bots list): opens a confirmation dialog (`Retire <name>?` —
  it stops any live worker, hides the bot from Bots, and keeps all files and
  history; 0 tokens). On confirm the live worker is stopped with the daemon
  `kill` (best-effort: an already-stopped worker is not an error), `fleet.json`
  is updated atomically (`status = "retired"`, `retired = <ISO 8601
  timestamp>`, `.prev` backup + `.tmp` + rename, unknown keys preserved), and
  the roster refreshes; a retired selected row moves the selection to another
  active bot (or none). Retiring never deletes bot files or transcripts.
- **Archive Session** (Sessions list): archives immediately, no confirmation,
  and shows a 5-second **Undo** banner at the bottom of the sidebar. The live
  worker is stopped with the daemon `kill` (best-effort), the session's key is
  recorded in `state.json` (`archivedSessionKeys`, most recent first) so it is
  hidden from the active list (Pinned/Recent), and Undo (within the window)
  removes the key again.
- **Recovery footers**: at the bottom of the Bots list a collapsed
  `Retired (N)` disclosure row (shown when at least one retired bot exists)
  that expands to list retired bots, each with a **Reinstate** button
  (`status = "active"`, `retired` removed, atomic write, refresh). At the
  bottom of the Sessions list a collapsed `Archived (N)` row that expands to
  list archived sessions, each with a **Restore** button (the key leaves
  `archivedSessionKeys`).

## P13. Interface skins — CONFIRMED (issues #136, #139)

- The app is one shell whose surfaces, colors and geometry come from an interface
  skin: the shell is shared, a skin is a pure token set (`FleetSkin`), and the
  `View › Interface` menu switches between the shipped skins at runtime.
- Five skins ship: **Field Index** (the default on a fresh launch), **Atmospheric
  Precision**, **Quiet Instrument**, **Ember & Graphite**, and **Classic**.
- `View › Interface` lists every skin with a checkmark on the active one, and a
  top-level `Cycle Interface` item (`Cmd+Option+Shift+U`, right below the
  submenu) steps through them for rapid side-by-side comparison.
- A compact in-window skin picker on the conversation header's trailing edge (a
  palette icon plus the active skin's name, listing all skins with a checkmark)
  switches designs with one click from inside the window; it writes the same key
  as the menu, so the two never disagree.
- The choice persists across launches (`UserDefaults` key `primeFleet.selectedSkinID`;
  an unknown stored value falls back to `Field Index`) and applies live with zero
  restart: the switch repaints the whole window over the same single view tree
  (no teardown), so the scroll position, IME composition state, per-row drafts and
  active voice-clip playback all survive. A switch also resets the mic button's
  focus flag, so no stale mic focus ring lingers.
- **Classic** is the native macOS look — system sidebar vibrancy, system dividers,
  system accent — and stays visually unchanged in both light and dark mode.
- **Field Index** is an archival paper & moss-green ledger palette: a warm sage
  sidebar and subagent panel over a parchment canvas, a moss accent, archival amber
  warnings and terracotta errors, crisp 8 pt bubble/composer/clip geometry, a wider
  56 pt timestamp gutter, a roomier 244 pt sidebar, and a moss-tinted ledger header
  strip over the conversation (status, `BOT`/`SESSION` badge, current model).
- **Atmospheric Precision** is a clean high-clarity studio palette: a cool slate
  sidebar and inspector panel over a white canvas with slate hairlines, a vivid
  cobalt accent, solid cobalt user bubbles with white text, generous 14 pt
  bubble/clip and 12 pt composer geometry, a 50 pt timestamp gutter, a 238 pt
  sidebar, and a clean white/slate precision header bar with a cobalt live dot,
  capsule model pill and bottom hairline.
- **Quiet Instrument** is a serene neutral palette: stone surfaces over charcoal,
  a calm iris-indigo accent with a whisper-soft pinned tint, quiet neutral stone
  user bubbles with primary text at 10 pt corners, calm green/amber/red semantic
  colors, a 52 pt timestamp gutter, a 236 pt sidebar, and an ultra-quiet
  monochrome instrument header strip with a muted iris dot and understated
  metadata.
- **Ember & Graphite** is a warm graphite studio palette: graphite sidebar and
  panel over a warm gray canvas, a rich ember amber-copper accent, warm
  ember-tinted user and voice bubbles with primary text at crisp 6 pt corners,
  warm green/ember/red semantic colors, a 54 pt timestamp gutter, a 242 pt
  sidebar, and a graphite cockpit header bar with a warm ember accent indicator
  and monospaced uppercase metadata.
- All skin colors are dynamic light/dark pairs declared in code as hex values;
  there are no asset catalogs.
