# Voice UI

The composer's Mic / Stop & Send control, recording strip, and right-aligned playable voice clip bubble.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentComposer`, `VoiceClipPlayer`, `VoiceClipTranscriptionStatus`; `FleetCore`: `VoiceInput`, `VoiceClipStore` |

## 1. Purpose and boundaries

- Owns: Mic vs Stop & Send composer slot swap, focused button `Space`/`Return` activation, recording strip BTW-routing indicator, voice clip bubble anatomy (Play/Pause, 24-bar waveform, duration/playback/transcription formats, `Transcribing…`, `transcribed …` caption, `Retry` action), and inline composer error visibility rule.
- Does not own: `Cmd+S`, File menu items, and `Esc` cancel-and-discard shortcut → [Keyboard](keyboard.md).
- Does not own: audio capture format, peak normalization, `voiceInput` config, clip store, durable-session ownership, legacy cutoff, BTW temporary audio, retention, and credentials → [Voice system](../system/voice.md).
- Does not own: immediate offline wake on recording start and delivery waiting for wake → [Waking](../system/waking.md), [Voice system](../system/voice.md).

## 2. Model

```
Composer slot (idle):       [Mic]
Composer slot (recording):  [Recording strip: "→ BTW" if routed to BTW]  [Stop & Send]

Voice clip bubble (right-aligned in transcript):
+--------------------------------------------------+
| [▶/⏸]  ▁▃▅▇▃▂▆█▅▃... (24-bar clickable waveform) |
| 3.0s / 8.4s    transcribed 1.4s   [Retry if err] |
+--------------------------------------------------+
```

- **Composer voice slot**: displays Mic when idle (when `voiceInput` is configured in `state.json`) and swaps in place to a visible **Stop & Send** control while recording.
- **Recording strip**: shown during an active recording; indicates when the recording is routed to BTW (`Cmd+B`).
- **Voice clip bubble**: right-aligned bubble interleaved chronologically with its owning session's transcript ([Transcript](conversation/transcript.md), [Voice system](../system/voice.md)). Contains:
  - **Play/Pause** button.
  - **Clickable 24-bar waveform** supporting seek and play.
  - **Compact time readout**: `8.4s` or `1m 12s` at rest; `3.0s / 8.4s` while playing.
  - **Transcription status / caption**: `Transcribing…` while transcribing and delivering, then a caption such as `transcribed 1.4s` after delivery, or a `Retry` action on empty transcription / transcription failure / delivery failure.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Idle (voice enabled) | `voiceInput` configured and not recording | Mic button in composer slot; **OK** quick reply visible | User starts recording (`Cmd+S`, click Mic, File menu, or `Space`/`Return` on focused Mic) |
| Recording (main) | Recording started while BTW destination not active | Composer slot swaps Mic for **Stop & Send**; **OK** button hidden; starts immediate wake if offline | User clicks **Stop & Send** / `Cmd+S` (saves clip bubble and returns composer to idle Mic immediately), presses `Cmd+B` (switches to BTW destination without interrupting), or presses `Esc` (cancels and discards) |
| Recording (BTW) | `Cmd+B` active before or toggled during recording | Recording strip shows BTW routing; recording continues uninterrupted | Stop sends transcription to BTW thread (temporary audio only, no main clip bubble); `Cmd+B` toggles back to main; `Esc` cancels and discards |
| Clip transcribing | Main recording stopped | Right-aligned playable clip bubble shows `Transcribing…`; composer immediately back to idle Mic | Transcription and delivery succeed or fail |
| Clip delivered | Background transcription and steer delivery succeed | Playable clip bubble shows caption (e.g. `transcribed 1.4s`) | — |
| Clip failed / empty | Empty transcription, transcription error, or delivery error | Playable clip bubble shows `Retry` action without requiring a new recording; inline composer error is shown only if the original row and session are still selected | User clicks `Retry` |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click Mic or `Space` / `Return` on focused Mic | Voice enabled, idle | Starts recording for the selected row (waking an offline target immediately) |
| Click Stop & Send (second click in same slot) or `Space` / `Return` on focused Stop | Recording active | Stops recording and sends to the destination active at Stop (never discards on second click); for main destination, creates playable clip bubble and returns composer to idle Mic immediately |
| `Cmd+B` during recording | Recording active | Toggles destination between main and BTW without interrupting recording; updates recording strip |
| Click Play/Pause or click waveform bar | Voice clip bubble visible | Plays, pauses, or seeks and plays within the 24-bar waveform |
| Click `Retry` | Clip has empty transcription or failed transcription/delivery | Retries transcription/delivery on the saved clip without a new recording |

## 5. Edge cases and invariants

- **Second click always stops, never discards**: clicking the voice slot a second time stops and sends; cancelling and discarding requires `Esc` ([Keyboard](keyboard.md)).
- **Destination decided at Stop**: toggling `Cmd+B` before or during recording never interrupts capture; only the destination active at Stop decides whether the transcript goes to the main session (with a saved clip bubble) or to BTW (temporary audio only, never creating a main voice clip or consuming the main draft).
- **Scoped inline error**: an inline composer error from a failed voice transcription or delivery appears only if the original row and session are still selected.
- **Hidden while offline/empty load**: saved clips do not appear alone while an offline row has no loaded history or initial attach is still loading an empty transcript ([Conversation pane](conversation.md), [Voice system](../system/voice.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Composer](composer.md) — host slot and **OK** button hiding while recording.
- [Side questions](side-questions.md) — BTW destination for voice recordings.
- [Keyboard](keyboard.md) — `Cmd+S`, File menu items, and `Esc` cancel-and-discard.
- [Voice system](../system/voice.md) — capture format, normalization, clip store, delivery, and retention.
