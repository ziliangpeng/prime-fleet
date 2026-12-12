# Voice

Audio capture, peak normalization, clip store persistence, session-scoped clip projection, transcription delivery, and credential isolation.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `VoiceInput`, `VoiceClipStore`, `VoiceAudioNormalizer`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: transcription endpoint configuration, audio capture and normalization format, WAV/`index.json` clip store, clip ownership and legacy matching, background transcription and steer delivery, BTW temporary-audio cleanup, and voice credential invariants.
- Does not own: mic/Stop composer button, recording strip, waveform player, and clip bubble layout → [Voice UI](../ui/voice.md).
- Does not own: `Cmd+S` / `Esc` global bindings → [Keyboard](../ui/keyboard.md).
- Does not own: offline wake mechanics triggered on recording start → [Waking](waking.md).
- Does not own: general `state.json` schema → [Persistence](persistence.md).

## 2. Model

### Capture and normalization parameters

| Parameter | Value |
|---|---|
| Capture format | Mono `Float32` (32-bit float) PCM at `16 kHz` |
| Peak normalization target | `−3 dBFS` |
| Peak gain cap | `+48 dB` |
| Noise floor (no boost below) | `−80 dBFS` |
| Saved file encoding | Mono `16-bit` PCM WAV |

### Configuration and storage

| Setting / artifact | Location / default | Role |
|---|---|---|
| `voiceInput` | `state.json` (optional) | Configured transcription endpoint and model; required for voice input |
| `voiceClipsDirectory` | `state.json` (optional); missing or blank uses `voice-clips/` next to `state.json`; leading `~/` expands against current user's home | Directory holding WAV files and `index.json` |
| `index.json` | Inside `voiceClipsDirectory` | Clip metadata: durable `sessionId`, `targetKey`, timestamps, transcription/failure details |

## 3. States and transitions

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Idle | No recording active | Ready when `voiceInput` is configured | User starts recording for the selected row (→ Recording) |
| Recording | User clicks mic, presses `Cmd+S`, or activates focused mic | Captures `16 kHz` mono `Float32` PCM; immediately wakes an offline target ([Waking](waking.md)) | User cancels with `Esc` (discards audio, → Idle); user stops recording (→ Normalizing / Saving for main, or temp-audio transcription for BTW) |
| Transcribing | User stops recording (main clip saved as WAV + `index.json` entry; composer returns to Idle immediately) | Runs background transcription against configured `voiceInput` endpoint; waits for any in-flight wake before delivery | Transcription and steer delivery succeed (→ Delivered); empty transcription or transcription/delivery error (→ Failed with Retry) |
| Delivered | Transcript sent as `steer` to the original session | Persists completion metadata on clip | Terminal |
| Failed | Empty transcription, transcription error, or delivery failure | Persists failure details on the playable clip so the user can Retry without re-recording; shows inline composer error only if the original row and session are still selected | User activates Retry (→ Transcribing) |

## 4. Interactions and contracts

### Clip ownership and store operations

- New main-conversation clips belong to the durable session selected when recording began — not the bot name — and record durable `sessionId` alongside `targetKey` in `index.json`.
- Look up tagged clips by durable `sessionId` across sidebar lists.
- **Provisional rekey**: when the roster confirms a provisional Sessions row under its durable ID ([Identity](identity.md)), rekey its clip metadata and in-flight transcriptions to the confirmed durable ID without moving the WAV files.
- Clips and failure details persist across app launches.
- Rebirth never modifies or deletes stored clips.

### Clip selection and conversation projection

- Saved voice clips interleave chronologically with their owning session's transcript ([Transcript](../ui/conversation/transcript.md)).
- A roster refresh reloads the selected row's clips whenever its durable session ID changes.
- A reborn bot switches immediately to the new session's clips even while it stays selected; the previous session still shows its tagged clips when opened.
- **Legacy clips** (older `index.json` entries without `sessionId`): remain readable and match by `targetKey`. Hide legacy clips timestamped more than `60 seconds` before the earliest timestamp in the loaded transcript; keep clips within that grace period and clips still transcribing for the selected session. With no transcript timestamp, keep the legacy clips. Retrying a legacy clip does not bypass the `60 seconds` cutoff in a replacement session.
- **History-load gate**: hold saved clips back while an offline row has no loaded history or its initial attach is still loading an empty transcript — saved clips never appear alone before history loads. Show them with the transcript once the load resolves. Reconnecting when history is already loaded does not hide those clips.

### Transcription delivery

- Delivers the finished transcript to the original session via the shared main-send path as `steer` with the session's Agent Effort prefix ([Sending](sending.md), [Agent effort](agent-effort.md)), without changing the composer draft.
- Waits for an in-flight wake to finish before delivering ([Waking](waking.md)) and never delivers to a reborn replacement session.

## 5. Edge cases and invariants

- **BTW recording isolation**: a Side Question (BTW) recording uses temporary audio only; it never creates a main voice clip, never writes to `index.json` or the clip store, and never consumes or modifies the main composer draft. Temporary BTW audio is removed after use ([Side questions](side-questions.md)).
- **User-initiated upload only**: voice transcription sends recording data only as part of a user-initiated transcription (or explicit Retry) to the configured `voiceInput` service.
- **Credential isolation**: resolve transcription credentials from the configured environment variable or token command; never persist returned credentials or write them into diagnostics. Neither transcript text nor media may supply that token command ([Invariants](../invariants.md)).
- **Rebirth isolation**: an in-flight transcription from before a bot rebirth never delivers to the replacement session.

## 6. Unshipped approved targets

- **Target T3 (not shipped).** Never prune saved main-conversation voice clips automatically — not by age, count (even when reading an older `state.json` with `voiceClipsMaxCount` set), archiving, retirement, or rebirth. Any manual cleanup mechanism, if provided later, must require explicit user action; this target does not introduce a cleanup UI. Listed in [targets](../targets.md).
- **Target T5b (not shipped).** Once the dedicated bot-history entry ships ([Lifecycle actions](../ui/sidebar/lifecycle-actions.md), [Roster](roster.md)), previous reborn-bot sessions are opened from that bot-history entry and display their own tagged clips under their durable session ID. Listed in [targets](../targets.md).

## 7. Related components

- [Voice UI](../ui/voice.md) — mic/Stop control, recording strip, waveform playback, and Retry UI.
- [Waking](waking.md) — immediate wake on recording start and wake-before-delivery coordination.
- [Sending](sending.md) — steer delivery of finished transcripts.
- [Side questions](side-questions.md) — BTW destination routing and temporary-audio isolation.
- [Identity](identity.md) — durable session IDs, provisional rekey, and rebirth detection.
- [Persistence](persistence.md) — `voiceInput`, `voiceClipsDirectory`, and `voiceClipsMaxCount` keys.
- [Invariants](../invariants.md) — indexes the voice credential and user-initiated-send invariants.
