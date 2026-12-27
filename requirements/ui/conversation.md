# Conversation pane

The main content pane displaying the selected root session's header, transcript or wake state, and follow/history controls.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Transcript](conversation/transcript.md), [Activity trace](conversation/activity-trace.md), [Markdown and media](conversation/markdown-and-media.md), [Subagent view](conversation/subagent-view.md) |
| Code | `PrimeFleet`: `QuietInstrumentConversation`, `TranscriptScrollObserver`, `SidebarVisibilityButton`; `FleetCore`: `ConversationFollow`, `TranscriptWindow`, `WakeCoordinator` |

## 1. Purpose and boundaries

- Owns: main conversation header layout, conversation body states (transcript, dwell countdown, waking, wake failure), history expansion (**Show earlier messages**), follow-the-bottom / **New messages** behavior,
  and the root transcript's **Continue** control.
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
|  Transcript and status notices, or empty state          |  Body
|                                                          |
|  [ Continue ] (when available)                          |  Transcript tail
|                      [ New messages ]                    |  Jump-to-bottom pill (when scrolled up)
+----------------------------------------------------------+
|  Inline BTW card (when visible)                          |  (side-questions.md)
|  Composer                                                |  (composer.md)
|  Status line                                             |  (status-line.md)
+----------------------------------------------------------+
```

- **Header**: monochrome header with understated metadata ([Visual design](visual-design.md)). When the sidebar is hidden, the `sidebar.left` toggle button appears at the leading edge of the header, including when nothing is selected ([UI architecture](../ui.md)). The pin button is shown only when the selected row can be pinned in its current tab ([Sidebar](sidebar.md)).
- **History expander**: **Show earlier messages** expands the rendered history window, including history before context compactions.
- **Body**: shows the session's transcript ([Transcript](conversation/transcript.md)) and any applicable wake notice, or a standalone wake state when applicable and there is no transcript content.
- **Continue**: a native button at the main root transcript tail, after the latest failed output and above the composer. It is not a per-error or composer control. See [failure evidence](../system/conversation-model.md#continue-failure-evidence) and [sending](../system/sending/continue.md).
- **Follow control**: **New messages** appears while the user is scrolled up only when the transcript tail changes, such as when a row is appended or the last row is updated. A replacement that only adds rows at the head (such as history expansion) leaves the pill alone. An activity group inserted above an unchanged tail row does not raise the pill; the pill follows the tail row itself. Clicking the pill returns to the bottom.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Empty selection | No sidebar row selected | Blank conversation body; header still shows `sidebar.left` if sidebar is hidden | User selects a row |
| Following bottom | Session opens (opens at latest messages) or user scrolls to bottom / clicks **New messages** | Auto-scrolls to follow new streamed output | User scrolls up to read history |
| Reading history | User scrolls up away from bottom | Viewport stays anchored where the user is reading; shows **New messages** when the transcript tail changes; **Show earlier messages** expands older history | User scrolls to bottom or clicks **New messages** |
| Dwell countdown | Offline row selected and dwelling ([Waking](../system/waking.md)) | Shows live countdown note (`Waking in 1 s…`, the dwell's remaining seconds); replaces the transcript while offline with no loaded history | Dwell completes, is cancelled, or row comes online |
| Waking | Wake in progress ([Waking](../system/waking.md)) | Shows `Waking…` | Wake succeeds and attaches, or wake fails |
| Saved copy | A repeat selection finds a [cached transcript](../system/transcript-cache.md) | Shows it in place. After a 300 ms refresh wait, overlays `Saved copy · updating…`; offline, dwelling or waking, overlays `Saved copy` and keeps the wake strip. | Live snapshot replaces it, manual Retry after rejection, or selection changes |
| Saved copy refresh failed | Refresh fails or its result is rejected | Above the copy shows `Showing a saved copy. Could not refresh: <reason>` and **Retry**; the banner stays during automatic retries. | Refresh installs, Retry clears a rejected copy, or selection changes |
| Wake failed | Wake returns an error | Shows the reason and a **Retry** button above the transcript, leaving history and pending messages visible. With neither history nor pending messages, shows the same reason and action in the empty state. | User clicks **Retry** (wakes immediately) or selects another row |
| Continue available | Sending presents an eligible action | Shows **Continue** without replacing the selectable error | Explicit activation or eligibility loss |
| Continue pending | Activation was claimed | Shows a disabled **Continue** | Delivery outcome or identity change |
| Continue result | Known non-delivery or uncertain delivery | Shows **Not sent** or **Delivery could not be confirmed** at the tail; the latter has no retry action | New episode or identity change |
| Subagent child view | A child node is selected in the subagent tree | Main pane is replaced by [Subagent view](conversation/subagent-view.md) | User returns to root or switches sidebar row |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click **Show earlier messages** | Older history exists outside the current window | Expands the rendered transcript window (including pre-compaction history) |
| Scroll up | Transcript is following bottom | Pauses auto-follow so new output does not pull the viewport away |
| Click **New messages** | Scrolled up with new output | Scrolls to the latest messages and resumes following bottom |
| Click **Retry** | Saved copy refresh failed | Retries attach. An attach failure keeps the saved view; a rejected result clears it for this retry. |
| Click **Retry** | Wake failed | Starts the wake immediately without waiting for a dwell |
| Transcript replaced while reading history | A replacement lands ([Conversation model](../system/conversation-model.md#transcript-replacement)) | Keeps the reading position: a provably-same start row keeps its new index, otherwise the same distance from the end; a start that fell off the new list unpins to the latest messages |
| Activate **Continue** | The native button is available | Claims that action; does not touch the draft |

## 5. Edge cases and invariants

- The saved copy tag is an overlay and does not shift the transcript. VoiceOver reads it as
  `Showing a saved copy.` or `Showing a saved copy. Updating.` and announces a failure once.
  Only the root transcript, not the header, composer or focus host, is keyed by session ID.
- **Continue is distinct from wake Retry**: no Continue in wake-only or read-only child views. No new shortcut or change to follow behavior or the keyboard focus cycle. Focus, hover, and view changes do not activate the button.
- **Pre-compaction history**: the transcript includes history before context compactions, accessible via **Show earlier messages**.
- **Wake failure and manual-wake rules**: no auto-retry, dwell-restart rules, and the absence of manual wake controls are owned by [Waking](../system/waking.md).
- **Voice clip visibility during load**: holding saved voice clips back until history loads is owned by [Voice](../system/voice.md); the wake countdown replaces the transcript body while offline with no loaded history.
- **Only upward movement pauses follow**: a user scroll pauses auto-follow only when the viewport actually moves up relative to the content; bottom-distance growth from new content arriving below the viewport (streaming output, lazy rows mounting) never counts as moving up — keyboard and live (trackpad) scrolls alike.

## 6. Unshipped approved targets

None.

## 7. Related components

- [UI architecture](../ui.md) — pane layout, selection vs view target, and hidden-sidebar toggle.
- [Transcript](conversation/transcript.md) — transcript item rendering and timestamps.
- [Subagent view](conversation/subagent-view.md) — child conversation view replacing the main pane.
- [Waking](../system/waking.md) — dwell state machine and cancellation rules.
- [Conversation model](../system/conversation-model.md) — transcript snapshot and live event streaming.
