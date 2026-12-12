# Conversation pane

The main content pane displaying the selected root session's header, transcript or wake state, and follow/history controls.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Transcript](conversation/transcript.md), [Activity trace](conversation/activity-trace.md), [Markdown and media](conversation/markdown-and-media.md), [Subagent view](conversation/subagent-view.md) |
| Code | `PrimeFleet`: `QuietInstrumentConversation`, `TranscriptScrollObserver`, `SidebarVisibilityButton`; `FleetCore`: `ConversationFollow`, `TranscriptWindow`, `WakeCoordinator` |

## 1. Purpose and boundaries

- Owns: main conversation header layout, conversation body states (transcript, dwell countdown, waking, wake failure), history expansion (**Show earlier messages**), and follow-the-bottom / **New messages** behavior.
- Does not own: transcript item types, pending bubbles, spawn lines, and gutter timestamps → [Transcript](conversation/transcript.md).
- Does not own: collapsed tool/thinking activity groups → [Activity trace](conversation/activity-trace.md).
- Does not own: Markdown, tables, SVG, and local images → [Markdown and media](conversation/markdown-and-media.md).
- Does not own: child subagent view replacing the main pane → [Subagent view](conversation/subagent-view.md).
- Does not own: composer, side-question card, and status line below the transcript → [Composer](composer.md), [Side questions](side-questions.md), [Status line](status-line.md).
- Does not own: dwell wake timer state machine and daemon wake path → [Waking](../system/waking.md).
- Does not own: snapshot/event projection to transcript items → [Conversation model](../system/conversation-model.md).

## 2. Model

```
+----------------------------------------------------------+
| [◧ when sidebar hidden]  Session title / metadata        |  Header
+----------------------------------------------------------+
|                 [ Show earlier messages ]                |  History expander (when truncated)
|                                                          |
|  Transcript items  OR  Wake countdown / Waking… / Error  |  Body
|                                                          |
|                      [ New messages ]                    |  Jump-to-bottom pill (when scrolled up)
+----------------------------------------------------------+
|  Inline BTW card (when visible)                          |  (side-questions.md)
|  Composer                                                |  (composer.md)
|  Status line                                             |  (status-line.md)
+----------------------------------------------------------+
```

- **Header**: monochrome header with understated metadata ([Visual design](visual-design.md)). When the sidebar is hidden, the `sidebar.left` toggle button appears at the leading edge of the header, including when nothing is selected ([UI architecture](../ui.md)).
- **History expander**: **Show earlier messages** expands the rendered history window, including history before context compactions.
- **Body**: renders either the session's transcript ([Transcript](conversation/transcript.md)) or a wake note when offline with no loaded history.
- **Follow control**: **New messages** appears when the user has scrolled up and new output arrives, returning to the bottom without forcing the user away from what they are reading.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Empty selection | No sidebar row selected | Blank conversation body; header still shows `sidebar.left` if sidebar is hidden | User selects a row |
| Following bottom | Session opens (opens at latest messages) or user scrolls to bottom / clicks **New messages** | Auto-scrolls to follow new streamed output | User scrolls up to read history |
| Reading history | User scrolls up away from bottom | Viewport stays anchored where the user is reading; shows **New messages** when new output arrives; **Show earlier messages** expands older history | User scrolls to bottom or clicks **New messages** |
| Dwell countdown | Offline row selected and dwelling ([Waking](../system/waking.md)) | Shows live countdown note (`Waking in 3 s…` → `Waking in 2 s…` → `Waking in 1 s…`); replaces the transcript while offline with no loaded history | Dwell completes, is cancelled, or row comes online |
| Waking | Wake in progress ([Waking](../system/waking.md)) | Shows `Waking…` | Wake succeeds and attaches, or wake fails |
| Wake failed | Wake returns an error | Shows error note in the conversation area with a **Retry** button | User clicks **Retry** (wakes immediately) or selects another row |
| Subagent child view | A child node is selected in the subagent tree | Main pane is replaced by [Subagent view](conversation/subagent-view.md) | User returns to root or switches sidebar row |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click **Show earlier messages** | Older history exists outside the current window | Expands the rendered transcript window (including pre-compaction history) |
| Scroll up | Transcript is following bottom | Pauses auto-follow so new output does not pull the viewport away |
| Click **New messages** | Scrolled up with new output | Scrolls to the latest messages and resumes following bottom |
| Click **Retry** | Wake failed | Starts the wake immediately without waiting for a dwell |

## 5. Edge cases and invariants

- **Pre-compaction history**: the transcript includes history before context compactions, accessible via **Show earlier messages**.
- **No auto-retry on wake failure**: a failed wake never auto-retries; a roster refresh must not restart the dwell. Reselecting the row later (selecting another row, then returning) starts a new dwell ([Waking](../system/waking.md)).
- **Saved voice clips while offline/loading**: while an offline row has no loaded history (or initial attach is still loading an empty transcript), the wake countdown takes the place of the transcript and saved voice clips do not appear alone before history loads ([Voice](../system/voice.md)).
- **No wake button**: there is no wake button, no Wake context-menu item, and no double-click wake ([Waking](../system/waking.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [UI architecture](../ui.md) — pane layout, selection vs view target, and hidden-sidebar toggle.
- [Transcript](conversation/transcript.md) — transcript item rendering and timestamps.
- [Subagent view](conversation/subagent-view.md) — child conversation view replacing the main pane.
- [Waking](../system/waking.md) — 3 s dwell state machine and cancellation rules.
- [Conversation model](../system/conversation-model.md) — transcript snapshot and live event streaming.
