# Product requirements

Prime Fleet is a native macOS chat app for Prime Agent sessions, including sessions registered as
FleetOS bots. This document defines visible design and behaviour; the architecture companion
owns component, protocol, and persistence rules. See [Requirements](README.md) for approved
requirements that are not yet implemented.

## P1. Window layout

- One window, two panes, like a desktop chat-bot app. The window renders the single Prime Fleet
  interface (P13).
- Left: a hideable sidebar (P4) listing bots or other root sessions.
- Right: the selected bot or session's conversation history and input box.

## P2. Which bots are shown

- The Bots list shows exactly the entries of the fleet roster
  (`~/.prime/agent/fleet/fleet.json`) whose `status` is `active`.
  Ordinary sessions and retired bots are not shown (ordinary sessions have their own list; P4).
- The roster is re-read regularly (every 3 s while the app is active, every 15 s otherwise).
  New bots appear, retired bots disappear, without restarting the app.
- A bot's identity is its **name**. When a bot is reborn (same name, new `sessionId`) it keeps its row,
  pin and position; the chat pane switches to the new session.

## P3. Sidebar ordering

- Two sections: **Pinned** (top) and **Recent** (below).
- The user pins and unpins a row from its context menu. A newly pinned row goes to the end of Pinned.
- Drag a pinned row to reorder it within Pinned. Dragging does not pin or unpin a row.
- With at least two visible pinned rows, the Pinned header shows a tiny `arrow.clockwise` button
  next to the Pinned header label. It sorts Pinned once by the same activity and tie-break rules as Recent,
  moving unmatched pinned keys to the end without changing their relative order. The result is the
  new manual order: later activity does not reorder it, and drag and drop still works.
- Recent sorts all unpinned rows by `lastActivityAt`, newest first, matching the relative time
  displayed on each row. Rows without activity timestamps sort last; ties sort by row key in
  ascending order.
- Neither selection nor the app's recorded send time is a sort key.
- Pins, manual pinned order and send times persist across app restarts.

## P4. Sidebar

- A compact segmented control at the top of the sidebar switches between two lists: **Bots**
  (active FleetOS bots, keyed by bot name) and **Sessions** (ordinary non-bot root Prime Agent sessions,
  keyed by session id). The choice is persisted in `state.json`; switching keeps each list's own
  selection, pins, manual pinned order and send times (the P3 rules apply to both lists).
- The Sessions list shows root sessions (`rlmDepth` 0) from the daemon session list that are not
  archived or associated with an active, retired, or previous bot session (A4). Ordinary drafts
  and live/saved roots are shown; subagents are never shown. Historical bot roots remain
  inspectable through the history entry in P12. A session's display name is its `sessionName`; an unnamed session
  shows the first characters of its first message (single line, truncated) in italics, omitting
  a valid leading Agent Effort tag.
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
- `Cmd+D` (View → Hide Sidebar / Show Sidebar) hides or shows the sidebar without changing
  selection. The `sidebar.left` button in the sidebar header moves to the leading edge
  of the conversation header when hidden, including when nothing is selected. The chat uses the
  freed width; `sidebarVisible` in `state.json` remembers the choice across restarts (visible by
  default). Tab / Shift+Tab skip a hidden sidebar (P6).
- A status dot distinguishes online and offline rows: a filled green dot with a soft glow ring
  when online, and a hollow gray ring when offline.
- Bot name. Label pills show beside it, in the order of the bot's `labels` array in
  `fleet.json`. The optional top-level `labels` vocabulary maps IDs to `displayName`, `color`
  and optional `description`. Colors are blue, amber, green, purple, gray and red; a missing
  or unknown color uses gray, and a missing display name uses the ID. `ViewThatFits` shows up
  to three pills and drops trailing pills as space shrinks. The full label list stays available
  via hover and accessibility. Labels are read-only; session rows have none.
- The Sessions count reflects the Pinned and Recent session rows, excluding archived rows and
  independent of which list is selected.
- The trailing activity indicator shows a spinner while the row is working or its last activity
  as a relative time (`2m`, `1h`, `3d`) when idle and known. Hover or selection hides only the
  idle relative time; the spinner stays visible.
- **Approved target (not yet implemented).** An unread dot marks a completed turn with an assistant reply the user has not viewed. In
  both lists, the row background is green while the root or a subagent is running (even if
  unread), warm yellow/amber when no work is running and such a reply is unread, and unchanged
  when idle and read. Tool, heartbeat, and general activity timestamps alone do not mark it
  unread. Mark a reply seen only when that conversation is displayed and the app is in the
  foreground; a row selected behind another app is not enough (A6).
- Sidebar selection takes precedence over a row's hover styling. When no status tint applies,
  Pinned has a shared subtle wash behind the section and hovered rows have a neutral wash.
- Context menu: Pin / Unpin.
- Shortcut: `Cmd+Shift+X` (and Sidebar → Pin / Unpin) toggles pin/unpin of the selected row.
- Shortcuts: `Cmd+1`…`Cmd+9` (and Sidebar → Go to Bot/Session 1…9) select the N-th visible row in
  the sidebar (Pinned first, then Recent); numbers beyond the list length do nothing.
- While the Command key is held, each of the first 9 visible rows shows its shortcut number
  (a small trailing badge); releasing Command or the app losing focus hides the badge. It appears
  alongside whatever activity indicator and row action are already visible.

## P5. Conversation pane

- Shows the current session's transcript, including history before context compactions. It opens
  at the latest messages; **Show earlier messages** expands the rendered history. New output
  follows the bottom until the user scrolls up to read history; **New messages** returns to the
  bottom without forcing the user away from what they are reading.
- Interleave saved voice clips chronologically with their owning session's transcript (P6).
  A reborn bot immediately switches to the new session's clips even when it stays selected;
  the previous session still shows its tagged clips when opened from bot history (P12). For clips
  from older indexes, match the sidebar key and hide clips more than 60 seconds before the
  earliest timestamp in the loaded transcript. Keep clips within that grace period and
  clips still transcribing for the selected session. Retrying a legacy clip does not bypass the
  cutoff in a replacement session. With no timestamp, keep the legacy clips.
- User messages: right-aligned bubbles, plain text.
- Assistant text: left, full width, rendered Markdown (paragraphs, bullet and numbered lists, headings,
  fenced code, tables, standalone images, bold/italic/inline code/links). Text is selectable.
- Complete, decodable `svg` fences render as diagrams with a Diagram/Source switch, source and
  image copy actions, and an expandable lightbox. Incomplete or invalid SVG fences stay plain code.
- Standalone Markdown images load only from local files. Paths may be absolute, home-relative,
  local `file://` URLs, or relative to the viewed session's working directory when known. Files
  must be PNG, JPG/JPEG, GIF, WebP, TIF/TIFF, HEIC, or SVG and no larger than 20 MiB. Remote,
  missing, unsupported, oversized, and unreadable images show a compact non-error placeholder
  with the source and reason. Images show their alt text when present and can be expanded, copied,
  opened in the default app, or revealed in Finder.
- Markdown tables use the full available conversation width, even where prose has
  a narrower reading measure. Cells wrap as the pane resizes. Horizontal scrolling is only used
  when the pane cannot fit all columns at the readable minimum of 60 pt per column, plus gaps and insets.
- Everything between two visible messages that is not user or assistant text (tool calls, tool results,
  subagent replies, heartbeats, messages from other agents, thinking) collapses into one line
  `▸ ran N tools` with two independent disclosure levels in both root and read-only child transcripts:
  the group header toggles only the compact single-line event list (closed by default; first open shows
  compact rows with no auto-opening for errors or newly arrived rows and no bulk expand-all), and each
  eligible row independently toggles its own selectable detail card (truncated to a sane length) rendered
  outside the row button so selecting text never toggles the row. Multiple rows may be open at once.
  Closing and reopening a group in the same session restores its opened rows; switching sessions clears
  disclosure state, and nothing persists to disk. A running row may open before detail arrives (showing a
  running placeholder) and updates in place while streaming; a finished row with empty detail is not
  interactive. Rows keep single-line titles, leading `⌘` tool and `✦` thinking glyphs, unchanged other
  glyphs, timing, and error indicators, and a fixed-width trailing chevron slot so durations stay aligned.
  Group and row buttons are keyboard-operable (Tab / Shift+Tab entry, traversal, and clean exit, Space /
  Return activation, Escape to leave trace focus, without trapping Tab or altering composer/voice/subagent
  tree/sidebar shortcuts) and expose kind, title, duration, and expanded/collapsed state to assistive
  technology. The collapsed summary shows thinking time separately from tool time when those durations
  are known.
- The first user message of a session (the bot's start prompt) is collapsed into `▸ session start prompt`.
- A compaction shows as a thin divider `context compacted`.
- Failed or aborted assistant turns show a short red line with the error.
- New output appears live, as in the terminal UI (streamed from daemon events); a `working` indicator
  shows at the bottom while the bot is busy.
- Transcript timestamps (issues #76, #124): a narrow left gutter carries a tiny
  `HH:MM` per main transcript item, aligned to the item's first line; a time equal to
  the previous row's minute is dimmed further. A main item timestamp on a day other than
  the current one also shows its date (`Dec 1, 14:02`, with the year when it differs from
  the current year; issue #93); the gutter label stays on one line in its fixed
  column. Expanded activity/tool rows show seconds-level time (`HH:MM:SS`) in their own
  gutter column, dimmed when the minute repeats the previous row's, without an inline
  date. Hovering any item or activity-row gutter label shows the row's exact date and
  time (weekday, date, and seconds) as a tooltip. All of it is ~10–11 pt in tertiary /
  quaternary label colors, correct in light and dark mode; 12h/24h follows the system
  setting, and items without a timestamp show nothing.
- The status line under the input bar shows what the selected bot or session is running:
  model (`model.name`, falling back to `model.id`), thinking level, current activity detail
  (compacting, quota parked, running bash, running tools, streaming — the most specific one),
  subagents (P10), registered cron, queued messages (plus steering / follow-up counts), and
  the context size against the model's context window (`ctx 103k / 300k (34%)`). At >= 80% of the
  window the context item uses a warning color. Cumulative input/output tokens and cost are not
  shown inline. Hovering over `ctx` for about 250 ms shows the session totals in a custom,
  non-interactive bubble above the status line (`Session total: 257k in / 2.4k out · $0.29`,
  with cost shown only when reported). The status line's native fallback tooltip shows the same
  totals only when `ctx` is absent. Items that are false or empty are left out. An offline row
  can still show its known model and a read-only thinking readout. Even without `thinkingLevel`,
  known model metadata can yield a derived label or `unknown`. A root with children retains its
  roster-driven `⑂` toggle: `⑂ N` when N descendants are running, `⑂ M idle` when none
  are running and M are idle, and dim `⑂ 0` when neither is present (P10). Most items come from the daemon
  `list` row already fetched during roster refresh (P2); the context item comes from a
  read-only session-scoped `get_session_stats` request, fetched when an entry is selected/attached
  and after each `turn_end` / `agent_end` / compaction event of the attached session — no polling
  beyond that. The fields are optional, so older daemons keep working (a missing context field
  simply hides the context item). The status line also provides model and thinking menus when
  editable, a subagent tree toggle when available (P10), and heartbeat details.
- The status line shows active heartbeats, including agent-owned heartbeats not flagged by the
  roster. One job shows its label and schedule when known; multiple jobs show a count. Click it to
  open a read-only popover with the jobs. The app fetches jobs on selection and attach, refreshes
  on `heartbeats_changed` whether or not a popover is open, and refreshes when a popover opens.
- The status line's model and thinking items offer menus when editable (issue #89). Picking a
  model switches immediately: the daemon `set_model` is sent right away, with
  no confirmation dialog — unless the target model's `contextWindow` (optional
  in the `get_available_models` response) is known and smaller than the
  session's current context size (`get_session_stats`'s `contextUsage.tokens`);
  only then a warning dialog naming both sizes is confirmed before `set_model`
  is sent. Unknown window or unknown context size never blocks the switch.
  Picking a thinking level likewise sends `set_thinking_level` immediately
  (non-destructive, no dialog). After either switch the roster is refreshed
  (the daemon sends no session event), and a refusal shows as an error line.
- After a model switch, refresh the thinking levels from the new model's metadata; if the switch
  response and model catalog lack it, reattach to get a fresh snapshot. Fixed thinking reads
  `always on`; an off-only model reads `none`, or `backend decides` for a routing alias. These are
  read-only, as is `unknown` while no levels are available. If multiple levels are selectable but
  `off` is not, the readout indicates `always on` without offering an off choice.
- The status line shows a compact **Agent Effort** menu for the selected session, even when it is
  offline or has no daemon status. It offers `⚡ Interactive`, `⚖️ Balanced`, and `🔬 Deep`, with
  a checkmark on the current tier. Without a saved tier, plain Sessions rows use Interactive and
  Bots rows use Balanced. A plain session converted into a bot with the same durable id promotes
  an untouched Interactive default to Balanced. An explicitly selected tier (including Interactive)
  or a legacy saved tier with no record of its origin stays unchanged on conversion. When a
  bot is reborn, keep its last explicit Effort selection (**approved target, not yet implemented**); an automatic default or a legacy tier
  with unknown provenance does not carry forward (A6). Changing an online session's tier adjusts its thinking level when the
  current model supports selectable levels. A change made while an online row is still attaching
  without confirmed levels takes effect once selectable levels are reported; the same deferral
  applies when the roster row's bare model id matches several providers and no provider is
  reported, until the attach confirms the model's levels. It never switches
  models. The existing thinking picker can override that level without changing the saved tier.

- Side questions (issue #235) use live session context without interrupting the main turn.
  Inline answers stream in a dismissible card above the composer with Markdown and a teal left
  rule, labeled `not saved to main context`. Dismissing the card hides it without deleting the
  thread. Stop cancels the running question; Clear stops it if needed and erases the thread.
  Side questions and answers never appear in the main transcript.

## P6. Input

- Send latency is measured by a headless, content-free local diagnostic (A3); it adds no UI controls.
- Multi-line input. **Return**, **Option+Return**, and the **Send** button always send as **steer**
  (delivered into the running turn). **Shift+Return** and **Shift+Option+Return** insert a newline.
  Control+Return inserts a line break and Command+Return does nothing (AppKit's own key bindings).
  Return while an input method (e.g. Chinese IME) is composing must not send.
- The composer does not display a steer/follow-up key hint.
- Each queued/pending user message shows a small tag `steer` or `follow-up` until the daemon delivers
  it into the transcript.
- A sent message appears as a pending bubble until it shows up in the transcript.
- On failure the original typed draft is restored if no new draft was entered, and an error line
  is shown on the sending row. Send results do not update a reborn replacement's draft or error.
- Messages arrive at the target as genuine **user** messages (not agent-to-agent messages).
- Typed prompts, voice transcripts, and quick replies carry the selected session's Agent Effort
  as a leading `[agent-effort: <tier>]` line on the wire. Slash commands and prompts that already
  carry a valid effort line are sent unchanged. Pending and transcript bubbles hide that one
  leading line. A successful plain-session send stores Interactive as an automatic default only if
  no tier was saved. Sending normally never reapplies a thinking level. After a same-session
  promotion to Balanced, the first main send with confirmed selectable levels applies the mapped
  Balanced thinking level before dispatch, including after an offline wake. Without confirmed
  selectable levels, send without writing a level and keep the update pending. If a supported
  update fails, do not dispatch the prompt; use the normal send failure and retry behavior. After
  a successful update, an explicit tier selection, or a manual thinking change made after
  conversion, do not apply the conversion update again. A manual thinking change before conversion
  is not a tier choice. Side questions do not run this update.
- Sending to an offline row wakes it automatically and shows `waking…` meanwhile.
- Per-row drafts are kept while the app runs.
- The composer has a one-click **OK** quick reply. It sends `OK` as steer,
  automatically wakes an offline target if needed, and leaves the unsent draft untouched.
  The button is hidden while recording.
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
  shows a brief inline error instead of failing silently. `/thinking` offers the same selectable
  levels as the status line and cannot set a level on a read-only model.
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
- Voice input requires a configured transcription endpoint (`voiceInput` in `state.json`). The
  mic records for the selected row at 16 kHz in mono 32-bit float PCM and uses capped peak
  normalization on stop before saving a 16-bit PCM WAV. While recording, the same composer
  slot replaces Mic with a visible Stop & Send control; a second click in that slot stops the
  recording rather than discarding it. Starting a recording wakes an offline target immediately (P11).
- `Cmd+S` toggles recording from anywhere in the main window when enabled. The File menu replaces
  Save with **Start Voice Recording** / **Stop & Send Voice Recording**. Space/Return on the
  focused mic or Stop button performs the same action. Plain `Esc` cancels and discards an active
  recording without transcribing from anywhere in the window, except when the focused editor
  handles input method composition or an open popover.
- Stop saves a right-aligned **voice clip bubble** with Play/Pause and a clickable 24-bar waveform
  (seek and play), and returns the composer to its idle mic immediately. Clip length, playback
  position and transcription time use a compact format (`8.4s` or `1m 12s`;
  `3.0s / 8.4s` while playing). The clip shows `Transcribing…` during background transcription and
  delivery, then a caption such as `transcribed 1.4s` after delivery. The app sends the
  transcript as steer to the original session without changing its draft; delivery waits for an
  in-flight wake (P11) and does not send to a reborn replacement.
  An empty transcription or a transcription/delivery failure leaves a `Retry` action on the
  playable clip without requiring a new recording. Show the inline composer error
  only if the original row and session are still selected.
- New clips belong to the durable session selected when recording began, not the bot name
  (P5, A6). When the roster confirms a provisional Sessions row under its durable ID, keep
  its saved clips and in-flight transcriptions with that same session. Hold saved clips back
  while an offline row has no loaded history or its initial attach is still loading an empty
  transcript; show them with the transcript when the load resolves. Reconnecting with already loaded history does not hide those clips. Clips and
  failure details persist across launches. **Approved target (not yet implemented):** recordings are not automatically deleted by age,
  count, archiving, retirement, or rebirth (A6).
- `Cmd+K` focuses the composer; with an empty draft it inserts `/` so the slash popover
  opens right away (an existing draft is never overwritten). `Esc` closes an open popover
  (keeping the text); with the popover closed it unfocuses the composer and returns focus
  to the sidebar when visible, so the arrow keys navigate the list again.
- Tab cycles through the composer, voice button, visible activity trace controls (when the
  transcript has activity groups; stepping through each group header and open group's expandable
  rows before exiting), subagent tree (when visible with subagents), and sidebar; Shift+Tab
  reverses the order. Only present targets participate. Slash and mention popovers keep their
  own Tab behavior.

- `Cmd+B`, the status line's `/btw` button, or a bare `/btw` toggles Side Question mode.
  `/btw <question>` (case-insensitive) always routes the question to the side thread, not to
  the main conversation. In inline mode the editor shows the side draft without overwriting the
  main draft. In panel mode the main composer still sends main messages and the inspector has
  its own input. Moving the side thread between layouts preserves its draft.
  While a question is running the same thread cannot submit another one. Side questions send
  without an Agent Effort prefix. Esc exits the mode after popover and recording handling.
- `Cmd+B` can change the destination before or during a `Cmd+S` recording without interrupting
  it. The recording strip shows when it is routed to BTW. The destination at Stop determines
  where the finished transcription goes. A BTW recording uses temporary audio only; it never
  creates a main voice clip or consumes the main draft.

## P7. Open in Terminal — REMOVED (#56)

Removed: the AppleScript Terminal.app launcher requires macOS Automation permission. No replacement; the app still coexists with
terminal clients attached to the same session (A3).

## P8. Out of scope for v1

Aborting a turn; showing bot state files or question counts; notifications or Dock badges;
bot lifecycle actions (create, rebirth, rename —
retire and reinstate are P12); archived sessions beyond the P12 archive/restore
(the Sessions list shows drafts and live/saved sessions only); history of
previous sessions of a reborn bot inside its current Bots conversation (standalone access is governed by P12);
remote Markdown images, attachment uploads and attachment management
(local images and inline SVG are covered by P5);
search; settings UI (settings are edited in the state file); menu bar icon; login item;
Developer ID signing.

## P9. New session (issues #27, #49, #103)

- A small "+" button in the sidebar header, next to the Bots | Sessions control, always shown on
  both the Bots and Sessions lists, without shifting the segmented control when switching lists
  (issue #103); also Sidebar menu items "New Session" with `Cmd+N` and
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
  focused. The first message is typed by the user as usual (P6). If the roster confirms the row
  under a different durable ID during that send, the sending indicator, pending bubble, and send
  result follow it to the confirmed row, even if an earlier listing showed only its live ID.
- Errors (daemon unreachable, create rejected, malformed model) show inline in the sheet, which
  stays open; a create already in flight disables Create, so a double-click never creates two
  sessions; a second quick trigger while a create is in flight does nothing (no second create, no
  sheet). A failed quick create opens the sheet with the error.
- The new plain session starts with **Interactive** Agent Effort, which the app saves as an
  automatic default. If the app detects an inherited thinking level that differs from the model's
  mapped Interactive level, it applies the mapped level when explicit supported levels are
  available. If the model changes while determining that level, the app skips the automatic
  write. Skipping or failing the thinking-level update does not fail session creation.
- The new session is a normal non-bot session; it is not added to `fleet.json`.


## P10. Subagent tree (issue #50)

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
- **Approved target (not yet implemented).** Keep task result separate from worker state. Report completion only from a reliable result
  signal. A worker can be loaded and not executing even after its task completed. When no
  reliable result is available, show only known worker state; no inference of success or
  non-completion from idleness or unload. Only active work uses a solid green dot, and only a
  reported failure uses a solid red dot. The list and child header use matching help and
  VoiceOver descriptions. A row also shows name (middle-truncated), short model and duration.
- Loaded workers (running or idle, including a live root row) show `now - createdAt` regardless
  of whether a task result is known
  (elapsed since session creation, not work time) updating once per second without increasing
  roster polling, using a compact subagent-specific tabular-digit format that keeps seconds at
  every duration (for example `1h 05m 09s`). Rows without a live worker show a
  frozen `lastActivityAt - createdAt` span only when both dates exist, labeled as approximate
  time from creation to last activity (not completion time or work duration); missing dates
  omit the number, and clock skew clamps at zero. Live ticks pause/stop when the panel is hidden
  or the worker unloads, never attach live accessibility announcements, and apply matching
  semantics and native help/accessibility labels in both the tree and the child header.
- The panel header shows `N running` and appends ` · M idle` in secondary text when M is
  nonzero (counting all running/idle descendants, with scope explained in help). Children are
  indented and grandchildren further. Running, failed and selected nodes, and every ancestor
  needed to reach them, stay visible. The remaining direct quiet children
  share one inline disclosure per parent: a stable chevron header that counts loaded idle and
  unloaded workers separately (no `+` prefix; same label and position when toggled)
  placed before its controlled rows, with native button label and expanded/collapsed
  accessibility value. Expanding rotates the chevron and reveals those rows directly below,
  one level deeper (loaded idle before unloaded, newest first within each group); counts exclude any
  already visible selected or required ancestors. Above 20 quiet descendants, a
  case-insensitive name filter reveals matching quiet rows and their ancestors with no fold
  and without hiding running, failed or selected nodes. A root without children shows
  "No subagents".
- Selection: the sidebar selection picks the root; the tree selection (a node in that root's tree,
  the root by default) lives in the panel. Switching the sidebar row resets the tree selection to
  the root. When the tree panel has keyboard focus, Up/Down move a visible cursor through the
  tree rows, Return selects the focused node (or toggles a focused fold), and Esc leaves tree
  focus without closing the panel. The main pane follows the tree
  selection: a selected child replaces the root conversation. Click the root breadcrumb or
  select the root row in the tree panel to return directly to the root (there is no separate
  return-to-root button). In contrast, `Cmd+[` (Go to Parent Subagent) moves up one level per
  press. The child view has a tinted header strip with a clickable breadcrumb
  (root › child › grandchild), status, model, duration, ctx, and a `sidebar.right` tree-panel
  toggle. The child body shows a collapsible task card above the live transcript when shown. A
  child whose worker is loaded shows its live transcript read-only — attached only while it is
  viewed, detached on leaving; the input box is replaced by "Read-only — talk to the parent",
  with the counted `⑂` button in the read-only child footer. Nothing is ever sent to a child. An
  unloaded child shows a summary page only: full task card plus a final answer
  preview (from the parent's child-terminal notice data or the roster row); no wake, no load
  button. Both the live and summary task views omit a valid leading Agent Effort tag. When a
  viewed descendant disappears, the view model falls back to its parent if still listed, otherwise
  to the root, and records a notice if the previous path identifies the missing child; the notice
  is shown only when falling back to the root.
  New children never move the selection. Opening a failed child clears the red dot.
- The status line's `⑂` item remains available with a tree readout even while the root is
  offline. A bare nonzero count (`⑂ N`) means running and uses the accent; `⑂ M idle` uses
  secondary text, and `⑂ 0` is dim. An unopened failure takes precedence and tints it red.
  The tooltip lists running and idle totals with up to five names each, a `+M more` suffix
  if needed, the unopened failure notice when applicable, and the panel shortcut.
- The parent's conversation shows one clickable spawn line where a subagent was spawned:
  `⑂ name · status · Open ›` (issue #52). Live `rlm_child_update` session events add the line at
  the end of the conversation (the event never appears in the attach snapshot); for finished
  children the parent's `rlm_child_terminal_notice` message anchors the line in the history.
  One line per child (`rlmChildId`), no live duration; the status comes from the tree model (one
  source). `Open ›` selects the child in the tree — the same action as clicking its tree row,
  opening the child view — and the panel's visibility is unchanged.
- The parent's sidebar row carries a red dot while a failed descendant is unopened; opening the
  panel clears it (the last open time per root persists in `state.json`).

- The right inspector can show the BTW thread in a second tab next to Subagents without adding
  a column. The BTW tab includes the thread, Stop and Clear actions and a dedicated bottom input.
  `Promote to panel` and `Move inline` switch layouts without losing turns. Inline is the default;
  below 900 pt the BTW surface falls back to inline without changing the stored preference.

## P11. Waking (issue #83; supersedes the wake button of #48 and the double-click wake of #75)

- Selecting an offline row in either list starts a 3 s dwell; staying on the row wakes it through
  the daemon (the same wake the send path uses: `openSavedSession` for bots, `create` with the list
  row's `sessionFile` for sessions) without sending anything, and the selected row attaches to it
  as after a send-wake (P6). Selecting another row, switching Bots/Sessions, or the row coming
  online cancels the dwell, so quickly scanning rows (mouse or arrow keys) wakes nothing. Switching
  to a list whose selected row is offline starts that row's dwell (the shown row counts as
  selected); a selection restored at app launch does not dwell by itself — the user must select a
  row.
- Online rows never schedule a dwell. Sending to an offline row or starting a voice recording
  for it cancels the dwell and starts the wake immediately (P6). Transcription can run during
  the wake, but delivery waits for the in-flight wake to finish rather than racing it.
- While dwelling the conversation area shows a short note whose seconds count down live
  ("Waking in 3 s…" → "Waking in 2 s…" → "Waking in 1 s…"), then "Waking…" while
  the wake runs. A failed wake shows its error in the conversation area with a Retry button that
  wakes at once; the failure never auto-retries — a roster refresh must not restart the dwell —
  and reselecting the row later (another row, then back) starts a new dwell. While offline
  with no loaded history, the countdown takes the place of the transcript; saved clips do not
  appear alone before history loads (P6).
- A wake already in progress when a bot is reborn cannot attach the old transcript or show a
  wake error in the replacement session.
- Subagent child views are unchanged: an offline child shows its summary page only, no wake.
- There is no wake button, no "Wake" context-menu item and no double-click wake.


## P12. Retire and Archive (issue #99)

Zero-token lifecycle actions in the sidebar. Reinstate, Restore, and Archive Undo restore list
visibility; they do not restart stopped work or recover discarded pending UI state. These actions
do not delete session files or bot history. Voice retention is separate (P6, A6).

- **Row action button**: a compact trailing icon button (SF Symbol
  `archivebox`), hidden at rest and shown while the row is hovered or
  selected, on every row of both lists. Tooltip `Retire bot` in Bots,
  `Archive session` in Sessions. Each list's context menu carries the
  matching item (`Retire Bot…` / `Archive Session`).
- **Retire Bot** (Bots list): opens a confirmation dialog (`Retire <name>?` —
  it stops any live worker, hides the bot from Bots, and keeps all files and
  history; 0 tokens). On confirm the live worker is stopped with the daemon
  `kill` (best-effort: an already-stopped worker is not an error), the
  retirement is saved (A7), and the roster refreshes; a retired selected row
  moves the selection to another
  active bot (or none). Retiring never deletes bot files or transcripts.
- **Approved target (not yet implemented).** **Archive Session** (Sessions list): an idle session archives immediately. If the root or a
  descendant is working, require confirmation before stopping work or changing list state.
  On archive, stop any live root worker with the daemon `kill` (best-effort), save the archive
  state (A6), and show a 5-second **Undo** banner. Undo restores list visibility, not stopped work.
- **Recovery footers**: at the bottom of the Bots list a collapsed
  `Retired (N)` disclosure row (shown when at least one retired bot exists)
  that expands to list retired bots, each with a **Reinstate** button
  (A7), after which the roster refreshes. At the
  bottom of the Sessions list a collapsed `Archived (N)` row that expands to
  list archived sessions, each with a **Restore** button (the key leaves
  `archivedSessionKeys`).
- **Approved target (not yet implemented).** Provide a visible history entry for retired and superseded bot roots, separate from ordinary
  Sessions rows. Inspecting one uses its own durable session identity and shows its own clips;
  it does not change or reopen the bot's current conversation (P5, A4).

## P13. Prime Fleet interface

- The app icon uses the compute-grid design (issue #29).

- The app has one default interface — the Prime Fleet interface. There are no alternative skins,
  no interface switcher, no `View › Interface` menu, no `Cycle Interface` shortcut, and no
  interface preference. Any `primeFleet.selectedSkinID` value stored by an earlier version is
  ignored.
- The interface uses a serene neutral design: stone surfaces over charcoal, one calm iris-indigo
  accent with a whisper-soft pinned wash, neutral stone user bubbles with primary text, calm
  green/amber/red status colors, hairline separators, and a monochrome header with understated
  metadata. It is quiet by default and loud only on a state change.
- Inline diagrams and local images (P5) sit on a media canvas that is white in light mode and warm
  off-white in dark mode, without recoloring the image. Media fits the transcript without
  upscaling, up to 420 pt high; the lightbox may enlarge SVGs, not rasters.
- In the subagent UI, green and solid mean actively running, nothing else; the only other solid
  status dot is red for failure. Idle workers do not give their parent a running sidebar tint
  (P4, P10).
- Sidebar row background tints (P4) adapt to light and dark mode and crossfade over 0.25 s. Hover
  strengthens the tint of an unselected row. Status tints overlay the resting pinned wash when
  unselected; a selected running row combines green over the sidebar ground with a 1 pt inset
  accent outline.
- BTW controls and answers (P6) use slate-teal (`#0D9488` light, `#2DD4BF` dark); the inactive
  toggle stays muted and the normal composer keeps the iris accent.
- Activity traces (P5) use two independent disclosure levels with no expand-all: a full-width group
  header toggles the compact single-line rows, and each expandable row toggles its own selectable detail
  card via a quiet trailing chevron in a fixed-width slot. Leading `⌘` (tool) and `✦` (thinking) glyphs,
  other event glyphs, timing, and status indicators stay unchanged; hover and keyboard focus use the
  interface's existing palette tokens.
- Light and dark appearance are both supported. The palette is defined in code, without asset
  catalogs.
