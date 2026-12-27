# Voice UI

The composer's multi-clip toggle, Mic / Stop control, recording strip, unsent-clips send bar, and right-aligned playable voice clip bubble.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentComposer`, `QuietInstrumentConversation`, `SideQuestionView`, `App`, `VoiceClipPlayer`, `VoiceClipTranscriptionStatus`; `FleetCore`: `VoiceInput`, `VoiceClipStore`, `FleetViewModel`, `UnsentVoiceClipsPresentation` |

## 1. Purpose and boundaries

- Owns: small composer multi-clip toggle (`Multi`), Mic vs Stop composer slot swap, focused button `Space`/`Return` activation, `Space`/`Return` activation of the focused unsent-clips **Show all N / Show less** disclosure, recording strip destination indicator (`Main`, `Multi-clip (unsent)`, or `BTW`), unsent-clips send bar above the composer, and voice clip bubble anatomy (Play/Pause, 24-bar waveform, duration/playback/transcription formats, `Transcribing…`, `transcribed …` caption, `Unsent` / `Not sent` badges, inline transcript for unsent or discarded multi-clip clips, `Retry`, and `Undo`).
- Does not own: `Cmd+S`, File menu shortcut binding, `Esc` cancel-and-discard shortcut, and Tab order for clip actions and the Show-all disclosure → [Keyboard](keyboard.md).
- Does not own: audio capture format, peak normalization, `voiceInput` config, clip store, `VoiceClipDeliveryState` persistence, multi-clip transcript joining, duplicate-send guard, session scoping, legacy cutoff, BTW temporary audio, retention, and credentials → [Voice system](../system/voice.md).
- Does not own: when the main composer's submit action falls back to unsent clips → [Composer](composer.md#4-interactions-and-contracts).
- Does not own: immediate offline wake on recording start and delivery waiting for wake → [Waking](../system/waking.md), [Voice system](../system/voice.md).

## 2. Model

```
Unsent clips bar (shown when the selected session has unsent clips, not in inline BTW):
+-------------------------------------------------------------------+
| [Unsent]  1 unsent voice clip ready                 [Send clip]   |
| [▶]  8.4s   3d  Saved transcript preview              [Discard]   |
| [⏸]  6.0s   5m  Failed [Retry]                       [Discard]   |
+-------------------------------------------------------------------+

Composer slot (idle):            [Multi] [Mic] [OK] [Send]
Composer slot (recording, main): [Recording strip: "→ Main" / "→ Multi-clip (unsent)"]  [Multi] [Stop]
Composer slot (recording, BTW):  [Recording strip: "→ BTW"]  [Stop]

Voice clip bubble — sent / single-clip (right-aligned in transcript):
+--------------------------------------------------+
| [▶/⏸]  ▁▃▅▇▃▂▆█▅▃... (24-bar clickable waveform) |
| 3.0s / 8.4s    transcribed 1.4s   [Retry if err] |
+--------------------------------------------------+

Voice clip bubble — unsent multi-clip draft (right-aligned in transcript):
+--------------------------------------------------+
| [▶/⏸]  ▁▃▅▇▃▂▆█▅▃... (24-bar clickable waveform) |
| 8.4s  [Unsent]  transcribed 1.4s  [Retry if err] |
| Transcribed text of this clip (selectable)       |
+--------------------------------------------------+
```

- **Multi-clip toggle (`Multi`)**: compact composer toggle next to Mic (hidden in inline BTW mode and while recording to BTW). Off by default (single-clip auto-send); when on, main-conversation recordings save as unsent clip drafts instead of auto-sending. It stays visible and usable during a main recording: switching it mid-recording decides the disposition of the clip in flight when Stop is pressed.
- **Composer voice slot**: displays Mic when idle and swaps in place to a visible **Stop** control while recording; its tooltip reflects auto-send (single-clip / BTW) vs keeping an unsent clip (multi-clip), matching the `File` menu item ([Keyboard](keyboard.md)).
- **Recording strip**: shown during an active recording; indicates whether the recording routes to `Main`, `Multi-clip (unsent)`, or `BTW` (`Cmd+B`).
- **Unsent-clips bar**: compact card above the main composer when the selected session has unsent clips (hidden in inline BTW mode). The `Unsent` badge describes the clips, independent of the `Multi` toggle. The header shows unsent count/transcription status and an explicit **Send clip** / **Send N clips** button. The rows follow the [voice system's recording order](../system/voice.md#transcription-delivery) and each has Play/Pause, total duration, and a visible age in the [sidebar relative time format](sidebar/rows.md). A ready clip shows a literal, two-line preview with the full saved text on hover. A clip in progress shows `Transcribing…`; a failed or interrupted clip shows its status and `Retry`.
  - The bar starts with the first three clips. For larger batches, **Show all N** grows the list up to eight rows, then the list scrolls to reach the rest of the batch, and **Show less** returns to the first three. Only the list scrolls; the header and actions stay visible. With tight vertical space, at least one complete row remains usable in either state, and the other displayed rows remain reachable by scrolling. The draft viewport yields height and remains scrollable without changing the draft or submit behavior.
- **Voice clip bubble**: right-aligned bubble interleaved chronologically with its owning session's transcript ([Transcript](conversation/transcript.md), [Voice system](../system/voice.md)). Each recorded clip stays a separate playable bubble in the conversation. Contains:
  - **Play/Pause** button.
  - **Clickable 24-bar waveform** supporting seek and play.
  - **Compact time readout**: `8.4s` or `1m 12s` at rest; `3.0s / 8.4s` while playing.
  - **Transcription status / caption**: `Transcribing…` while transcribing (and delivering in single-clip mode), `transcribed 1.4s` when the elapsed time is available, or a `Retry` action when the clip fails and is retryable ([Voice system](../system/voice.md)).
  - **Multi-clip draft styling**: soft accent fill with hairline accent border and selectable inline transcript text beneath the waveform row. Pending clips have an `Unsent` badge; discarded clips have a `Not sent` badge with `Undo` beside it in the main conversation (not in inline BTW mode). Daemon acceptance switches sent clips to the standard sent appearance.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Idle (voice enabled) | `voiceInput` configured and not recording | `Multi` toggle, Mic button, **OK** quick reply, and **Send** in composer | User toggles `Multi`, starts recording (`Cmd+S`, click Mic, File menu, or `Space`/`Return` on focused Mic), or sends unsent clips |
| Recording (single-clip main) | Recording a main destination with `Multi` off, including after a mid-recording toggle | Composer slot swaps Mic for **Stop**; `Multi` stays visible and switchable; **OK** hidden; strip shows `Recording → Main`; starts immediate wake if offline | Stop saves clip, starts background transcription + auto-send, and returns composer to idle Mic immediately; toggling `Multi` mid-recording switches to multi-clip main; `Cmd+B` switches to BTW; `Esc` cancels and discards |
| Recording (multi-clip main) | Recording a main destination with `Multi` on, including after a mid-recording toggle | Composer slot swaps Mic for **Stop**; `Multi` stays visible and switchable; **OK** hidden; strip shows `Recording → Multi-clip (unsent)`; starts immediate wake if offline | Stop saves clip as unsent draft, starts background transcription without auto-sending, and returns composer to idle Mic immediately so another recording can start right away; toggling `Multi` mid-recording switches to single-clip main; `Cmd+B` switches to BTW; `Esc` cancels and discards |
| Recording (BTW) | `Cmd+B` active before or toggled during recording | Recording strip shows `Recording → BTW`; `Multi` toggle hidden; recording continues uninterrupted | Stop sends transcription to BTW thread (no main clip bubble; see [Voice system](../system/voice.md)); `Cmd+B` toggles back to main; `Esc` cancels and discards |
| Clip transcribing | Main recording stopped | Separate right-aligned playable clip bubble shows `Transcribing…` (and `Unsent` badge in multi-clip mode); composer immediately back to idle Mic; unsent-clips Send stays disabled while any unsent clip is transcribing | Transcription (and single-clip delivery) succeeds or fails |
| Clip unsent (ready) | Multi-clip transcript is saved ([Voice system](../system/voice.md)) | Playable clip bubble shows `Unsent` badge, `transcribed …` caption, and selectable inline transcript; unsent-clips bar enables explicit Send | User triggers explicit Send and daemon accepts (→ Clip delivered) |
| Clip discarded | Discard from the clip's unsent row | No longer appears in the unsent-clips bar. The playable bubble stays in the transcript and shows `Not sent` instead of `Unsent` | User activates the bubble's `Undo` (→ prior unsent presentation) |
| Clip delivered | Single-clip auto-send or multi-clip explicit Send accepted by daemon | Each playable clip bubble shows standard sent styling with no `Unsent` badge and the transcription caption when available | — |
| Clip failed / empty | Clip cannot finish transcription, local transcript save, or single-clip delivery | Playable clip bubble shows `Retry` without requiring a new recording. On a transcript save failure, the inline composer error says the recording was kept and directs the user to Retry ([Voice system](../system/voice.md)). | User clicks `Retry` |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click `Multi` toggle | Not in inline BTW mode and not recording to BTW | Toggles multi-clip mode on or off without altering existing unsent clips; during a main recording it also switches the destination of the clip in flight (unsent draft vs auto-send at Stop) without interrupting capture |
| Click Mic or `Space` / `Return` on focused Mic | Voice enabled, idle | Starts recording for the selected row (waking an offline target immediately) |
| Click Stop (second click in same slot) or `Space` / `Return` on focused Stop | Recording active | Stops recording (never discards on second click): routes to BTW if BTW is active, saves and auto-sends if `Multi` is off at Stop, or saves and transcribes as an unsent clip if `Multi` is on at Stop; returns composer to idle Mic immediately |
| `Cmd+B` during recording | Recording active | Toggles destination between main (single- or multi-clip) and BTW without interrupting recording; updates recording strip |
| Click `Send clip` / `Send N clips` on unsent-clips bar | The session can send its ready unsent clips ([Voice system](../system/voice.md#4-interactions-and-contracts)) | Starts the batch send and leaves the typed draft visible and unchanged |
| Activate `Discard` at the trailing edge of a clip's unsent row, separate from Play and Retry | The clip can be discarded ([Voice system](../system/voice.md#transcription-delivery)) | Discards this clip without a confirmation dialog; the control is disabled when the clip cannot be discarded |
| Activate `Undo` next to the `Not sent` badge | Discarded clip's bubble in the main conversation | Restores the clip to the unsent-clips bar without activating Send |
| `Space`, `Return`, or keypad `Enter` on a focused clip action in the custom cycle | Enabled `Discard` or `Undo` has [keyboard focus](keyboard.md#tab-focus-cycle) | Activates only that action, never Send |
| `Space`, `Return`, or keypad `Enter` on the focused **Show all N / Show less** disclosure | The disclosure has [keyboard focus](keyboard.md#tab-focus-cycle) and more than three unsent clips | Expands or collapses the bar list with the same reset rules as the click |
| Click **Show all N** / **Show less** | More than three unsent clips | Expands or collapses the bar list without changing the eligible batch. This view-local state resets when the list, selected row, or session changes, when the bar is hidden, or when the batch drops to at most three clips |
| Click Play/Pause | Voice clip row or bubble visible | Plays or pauses on the shared player; both surfaces reflect the same state |
| Click waveform bar | Voice clip bubble visible | Seeks and plays within the 24-bar waveform |
| Click `Retry` | Voice clip row or bubble shows a retryable failed or interrupted clip | Starts another attempt without a new recording ([Voice system](../system/voice.md#4-interactions-and-contracts)) |

## 5. Edge cases and invariants

- **Second click always stops, never discards**: clicking the voice slot a second time stops the recording; cancelling and discarding requires `Esc` ([Keyboard](keyboard.md)).
- **Playback is scoped to its surface**: the shared player stops when the surface hosting the playing clip's controls goes away or is replaced — the root transcript is replaced by another session's (bot switch), the main pane is replaced by the subagent child view, or the unsent-clips bar sends and clears — so audio never keeps playing without a visible control. Ordinary transcript content changes, epoch bumps, and reconnects within the same surface never stop playback. The player is single-clip and cannot tell which surface started the clip, so any clear of the unsent-clips bar stops playback even when the playing clip came from a transcript bubble.
- **Each clip stays separate in the transcript**: multi-clip mode never collapses or merges separate clip bubbles into one audio item; each retained recording keeps its own playable bubble after sending or discarding.
- **Toggling `Multi` off does not strand or auto-send unsent clips**: existing unsent clips remain visible and sendable via the unsent-clips bar or the [composer's submit action](composer.md#4-interactions-and-contracts) until explicitly sent or discarded.
- **Destination decided at Stop**: toggling `Cmd+B` or `Multi` before or during recording never interrupts capture; the destination active at Stop determines whether a main clip bubble is shown or the transcript routes to BTW, and the `Multi` state at Stop decides unsent draft vs auto-send for a main clip.
- **Sent status not saved**: if the selected session has clips the daemon accepted but the local index could not mark as sent, show an inline composer warning. The warning tells the user to check the conversation before sending again if those clips appear unsent or offer `Retry` after restarting ([Voice system](../system/voice.md#accepted-clip-persistence)).
- **Clip not saved**: when a recording cannot be saved into the clip store, no clip bubble appears. The inline composer error says the clip could not be saved, why, and where the recording was kept ([Voice system](../system/voice.md#4-interactions-and-contracts)).
- **Gating, isolation, and error scoping**: history-load clip gating, BTW temporary-audio/draft isolation, duplicate-send guards, and row/session-scoped inline error eligibility are owned by [Voice system](../system/voice.md).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Composer](composer.md) — host slot, Send button, and **OK** button hiding while recording.
- [Side questions](side-questions.md) — BTW destination for voice recordings.
- [Keyboard](keyboard.md) — `Cmd+S`, File menu items, and `Esc` cancel-and-discard.
- [Voice system](../system/voice.md) — capture format, normalization, clip store, multi-clip delivery rules, and retention.
