# UI architecture

Prime Fleet renders one macOS window with a single interface — the Prime Fleet interface.

## Purpose

This page defines the window shell, column layout, selection and view-target model, and the map of
UI components. Component-specific layout, states, and keys live in the `ui/` pages linked below.

## Layout

```
+------------------+----------------------------------+----------------------+
| Sidebar (left)   | Main pane (right)                | Inspector (optional) |
| - List switch    | - Conversation / child header    | - Subagents tab      |
| - Row sections   | - Transcript / child body        | - Side questions tab |
|                  | - Status line                    |                      |
| - Recovery footer| - Composer / read-only footer    |                      |
+------------------+----------------------------------+----------------------+
```

- **One window, two primary panes:** a hideable left sidebar listing bots or other root sessions,
  and a right main pane showing the selected bot or session's conversation history and input box.
- **Responsive inspector:** panel for the subagent tree and side-question tab, open by default and closable — placed as a
  trailing column on the right in wide landscape windows, or as a bounded top strip above the
  conversation inside the main pane otherwise ([ui/inspector.md](ui/inspector.md)).
- **Window shell:** owns application keyboard routing, window focus, and the New Session sheet. It
  renders one root interface and supplies the shared view model, voice playback, and relevant focus
  bindings. The UI uses a shared palette ([ui/visual-design.md](ui/visual-design.md)). No skin
  registry or per-skin behaviour is required. The shell presents the
  [state recovery alert](system/persistence.md#3-states-and-transitions) and the
  [voice clip index recovery alert](system/voice.md#5-edge-cases-and-invariants).
  The shell shows one recovery alert at a time, in report order, and waits for any open sheet
  to close first. Each notice stays queued until it is dismissed, and main-window shortcuts stay
  blocked until none remain.

## Component map

| Component | Owns |
|---|---|
| [ui/sidebar.md](ui/sidebar.md) | Sidebar header, list switch, counts, row sections, ordering |
| [ui/sidebar/rows.md](ui/sidebar/rows.md) | Row anatomy, row state table, tint precedence, badges, context menu |
| [ui/sidebar/new-session.md](ui/sidebar/new-session.md) | `+` button, quick create, options sheet, error states |
| [ui/sidebar/lifecycle-actions.md](ui/sidebar/lifecycle-actions.md) | Row action button, retire dialog, archive and Undo banner, recovery footers |
| [ui/sidebar/quick-search.md](ui/sidebar/quick-search.md) | Cross-tab bot/session quick-search overlay, live matching, overlay keys, focus restoration |
| [ui/conversation.md](ui/conversation.md) | Main pane header, body states, follow-the-bottom, history window |
| [ui/conversation/transcript.md](ui/conversation/transcript.md) | Item types, pending bubbles, spawn line, timestamps, streaming indicator |
| [ui/conversation/activity-trace.md](ui/conversation/activity-trace.md) | Collapsed activity groups, disclosure levels, detail cards, accessibility |
| [ui/conversation/markdown-and-media.md](ui/conversation/markdown-and-media.md) | Markdown elements, bot links, tables, inline SVG, local images, passive-media invariant |
| [ui/conversation/subagent-view.md](ui/conversation/subagent-view.md) | Child header and breadcrumb, task card, read-only footer, summary page |
| [ui/composer.md](ui/composer.md) | Editor keys, send button, quick reply, quote, draft restore |
| [ui/composer/popovers.md](ui/composer/popovers.md) | Slash command popover and bot mention popover |
| [ui/voice.md](ui/voice.md) | Mic and Stop control, recording strip, clip bubble states |
| [ui/side-questions.md](ui/side-questions.md) | BTW mode entry/exit, inline card, inspector tab, responsive layouts |
| [ui/status-line.md](ui/status-line.md) | Status items and formats, menus, tooltips, heartbeat popover, rebirth request button and dialog |
| [ui/inspector.md](ui/inspector.md) | Responsive placement, top height bounds, tabs, resize, visibility |
| [ui/inspector/subagent-tree.md](ui/inspector/subagent-tree.md) | Tree rows, header counts, quiet-children disclosure, filter, tree keys |
| [ui/keyboard.md](ui/keyboard.md) | Global shortcut registry, menus, focus cycle, Esc precedence |
| [ui/visual-design.md](ui/visual-design.md) | Palette, status colors, tints, motion, media canvas, icon |

## Shared model: selection and view target

- **Sidebar selection** picks the root (bot or plain session).
- **Tree selection** (a node in that root's subagent tree, defaulting to the root) lives in the
  inspector panel and picks the main pane's **view target**.
- Switching the sidebar row resets the tree selection to the root.
- The main pane follows the tree selection: selecting a child replaces the root conversation with
  the child view ([ui/conversation/subagent-view.md](ui/conversation/subagent-view.md)).
- Clicking the root breadcrumb or selecting the root row in the tree panel returns directly to the
  root (there is no separate return-to-root button). `Cmd+[` moves up one level per press
  ([ui/keyboard.md](ui/keyboard.md)).
- New children never move the selection. Fallback when a viewed descendant disappears is owned by
  [system/subagents.md](system/subagents.md).

## Rules that span components

- **Single interface:** the app has one default interface — the Prime Fleet interface. There are no
  alternative skins, no interface switcher, no `View › Interface` menu, no `Cycle Interface`
  shortcut, and no interface preference. Any `primeFleet.selectedSkinID` value stored by an earlier
  version is ignored.
- **Sidebar visibility:** toggling sidebar visibility (`Cmd+D`, `View → Hide Sidebar` /
  `Show Sidebar`; shortcut owned by [ui/keyboard.md](ui/keyboard.md)) hides or shows the sidebar
  without changing selection. When hidden, the `sidebar.left` button moves from the sidebar header
  to the leading edge of the conversation header, including when nothing is selected, and the chat
  uses the freed width. `Tab` / `Shift+Tab` skip a hidden sidebar ([ui/keyboard.md](ui/keyboard.md)).
  Persistence (`sidebarVisible`) is owned by [system/persistence.md](system/persistence.md).
