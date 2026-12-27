# Voice

Audio capture, peak normalization, clip store persistence, session-scoped clip projection, single-clip and multi-clip transcription delivery, and credential isolation.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `VoiceInput`, `VoiceClipStore`, `VoiceAudioNormalizer`, `Conversation`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: transcription endpoint configuration, audio capture and normalization format, WAV/`index.json` clip store (`VoiceClipDeliveryState` and stored `transcript`), clip ownership and legacy matching, background transcription, default single-clip auto-send delivery, multi-clip draft accumulation, discard and restore, explicit single-prompt batch delivery, duplicate-send guards, BTW temporary-audio cleanup, the microphone permission retention statement, and voice credential invariants.
- Does not own: multi-clip toggle, mic/Stop composer button, recording strip, unsent-clips bar, waveform player, and clip bubble layout → [Voice UI](../ui/voice.md).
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
| `voiceClipsMaxCount` | `state.json` (optional); defaults to `200`, with a minimum of `1` | Global cap for ordinary clip history, applied when saving a recording |
| `index.json` | Inside `voiceClipsDirectory` | Clip metadata: durable `sessionId`, `targetKey`, timestamps, transcription/failure details, optional `transcript` (for multi-clip drafts), and optional `deliveryState` (`autoSend`, `unsent`, `discarded`, `sent`; absent in older indexes decodes as `autoSend`). Timestamps persist as millisecond-fractional ISO 8601; whole-second entries from older builds decode with `.000` milliseconds |
| `index.json.corrupt-<sha256>` | Inside `voiceClipsDirectory` | Byte-exact backup of an `index.json` that failed to decode, written beside it before a fresh index replaces it; the digest suffix identifies the exact corrupt bytes ([corrupt index recovery](#5-edge-cases-and-invariants)) |

## 3. States and transitions

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Idle | No recording active | Ready when `voiceInput` is configured | User starts recording for the selected row (→ Recording) |
| Recording | User clicks mic, presses `Cmd+S`, or activates focused mic | Captures `16 kHz` mono `Float32` PCM; immediately wakes an offline target ([Waking](waking.md)) | User cancels with `Esc` (discards audio, → Idle); user stops recording (→ Transcribing for main, or temp-audio transcription for BTW) |
| Transcribing (single-clip, `autoSend`) | User stops a main recording with multi-clip mode off at stop (main clip saved as WAV + `index.json` entry; composer returns to Idle immediately) | Runs background transcription against configured `voiceInput` endpoint; waits for any in-flight wake before delivery | Transcription and steer delivery succeed (→ Delivered / `sent`); empty transcription or transcription/delivery error (→ Failed with Retry) |
| Transcribing (multi-clip, `unsent`) | User stops a main recording with multi-clip mode on at stop (main clip saved with `deliveryState = unsent`; composer returns to Idle immediately so additional clips can be recorded right away) | Runs background transcription against configured `voiceInput` endpoint without calling the daemon | Transcription and transcript save succeed (→ Unsent ready); empty transcription, transcription error, or transcript save failure (→ Failed with Retry, keeping `deliveryState = unsent`) |
| Unsent ready (`unsent`) | Multi-clip transcript is saved | Holds clip and its `transcript` as an unsent draft scoped to its durable `sessionId` across row switches and app restarts | User triggers explicit Send and daemon accepts the joined prompt (→ Delivered / `sent`); send failure leaves clips in `unsent`; explicit Discard (→ Discarded) |
| Discarded (`discarded`) | User explicitly discards a ready or failed `unsent` clip for the selected session | Retains the WAV and all transcript metadata without sending or offering Retry | User explicitly undoes Discard (→ prior `unsent` status) |
| Delivered (`sent`) | Single-clip auto-send or multi-clip explicit Send is accepted by the daemon | Updates completion metadata (`deliveryState = sent`); see [Accepted-clip persistence](#accepted-clip-persistence) | Terminal |
| Failed | Empty transcription, transcription error, multi-clip transcript save failure, or single-clip delivery failure | Keeps the playable clip for Retry; saves failure details when the index is writable and scopes the inline error to the owning session | User activates Retry (→ Transcribing in the clip's own delivery mode: `autoSend` or `unsent`); explicit Discard for `unsent` clips (→ Discarded) |

## 4. Interactions and contracts

### Clip ownership and store operations

- New main-conversation clips belong to the durable session selected when recording began — not the bot name — and record durable `sessionId` alongside `targetKey` in `index.json`.
- Look up tagged clips by durable `sessionId` across sidebar lists.
- **Provisional rekey**: when the roster confirms a provisional Sessions row under its durable ID ([Identity](identity.md)), rekey its clip metadata, in-flight transcriptions, and any in-flight multi-clip batch send to the confirmed durable ID without moving the WAV files.
- Clips, multi-clip transcripts, and failure details persist across app launches, subject to the history retention rule.
- Discard and Undo change only the stored delivery state, using an atomic index write before changing the projection. If the write fails, the prior state stays in effect and the selected session gets an inline error. Neither operation deletes audio or prunes history.
- When saving a recording, the history cap prunes the oldest eligible clips across all sessions. Discarded clips count as ordinary history. Unsent multi-clip drafts do not count against the cap and are never pruned; the new recording and clips with active transcription or auto-send are protected during that save. A batch's accepted clips are eligible for pruning after their sent state is saved. The updated index is committed before any evicted WAV is removed, and evicted IDs are removed from cached rows.
- A recording whose clip-store save fails is never deleted: the WAV is moved into the clips directory as `unsaved-<id>.wav` (kept at its temporary location if even that move fails), unindexed and without a clip bubble, and the inline voice error ([Voice UI](../ui/voice.md)) says the clip could not be saved and names the actual kept path. Cancel and side-question temporary-audio deletion are unchanged.
- Rebirth never modifies or deletes stored clips.

### Clip selection and conversation projection

- Saved voice clips interleave chronologically with their owning session's transcript ([Transcript](../ui/conversation/transcript.md)), preserving each clip as its own item.
- A roster refresh reloads the selected row's clips whenever its durable session ID changes.
- A reborn bot switches immediately to the new session's clips even while it stays selected; the previous session still shows its tagged clips when opened.
- **Legacy clips** (older `index.json` entries without `sessionId`): remain readable and match by `targetKey`. Hide legacy clips timestamped more than `60 seconds` before the earliest timestamp in the loaded transcript; keep clips within that grace period and clips still transcribing for the selected session. With no transcript timestamp, keep the legacy clips. Retrying a legacy clip does not bypass the `60 seconds` cutoff in a replacement session.
- **History-load gate**: hold saved clips back while an offline row has no loaded history or its initial attach is still loading an empty transcript — saved clips never appear alone before history loads. Show them with the transcript once the load resolves. Reconnecting when history is already loaded does not hide those clips. A visible [saved transcript](transcript-cache.md) also counts as loaded history.

### Transcription delivery

- **Discard and Undo** are local actions scoped to the selected durable session. Discard is refused for the clip while it is transcribing or included in an in-flight batch after handoff. Discarding a captured clip before a guarded handoff refuses the batch ([Sending](sending.md#sending-from-a-saved-transcript)). A discarded clip cannot be retried or delivered; Undo restores eligibility under the existing `unsent` rules but does not start transcription or a send. See [Voice UI](../ui/voice.md) for the controls.
- **Single-clip default (`autoSend`)**: delivers the finished transcript automatically to the original session via the shared main-send path as `steer` ([Sending](sending.md)), without changing the composer draft. Waits for an in-flight wake to finish before delivering ([Waking](waking.md)) and never delivers to a reborn replacement session. See [Accepted-clip persistence](#accepted-clip-persistence).
- At Stop, active BTW mode routes the transcription to the recording's original session's side
  thread, even if another row is now selected. It never creates a main clip or sends a main prompt.
  For a main auto-send, a saved copy at Start or Stop makes the action guarded, including during
  transcription. Clip Retry is a new action for its owning row and follows that row's current
  admission rules.
- **Multi-clip batch send (`unsent` → `sent`)**:
  - Recording mode defaults to single-clip (`isMultiClipVoiceMode = false`, in-memory toggle). The mode is read when a recording stops, so toggling it during a main recording decides that clip's disposition (`unsent` vs `autoSend`) at Stop; BTW routing always takes precedence over the toggle.
  - Stopping a multi-clip recording saves and transcribes the clip into `deliveryState = unsent` with its stored `transcript`, without issuing a daemon `prompt`. Additional separate recordings can start immediately even while earlier clips are still transcribing.
  - Explicit Send collects only ready `unsent` clips whose durable `sessionId` matches the target session, in recording order (`timestamp` ascending, stable), joins their trimmed transcripts with blank lines (`\n\n`), and issues **exactly one** daemon `prompt` (`steer`) via the shared main-send path without modifying any typed composer draft.
  - Explicit Send is blocked while any `unsent` clip for that session is still transcribing, or while a send/wake/batch-send is already in flight for that row or durable `sessionId`.
  - See [Accepted-clip persistence](#accepted-clip-persistence) for the state change on acceptance.
  - On wake, preparation, or daemon failure, all unsent clips and their transcripts remain `unsent` and any typed draft is preserved.
  - A multi-clip transcript becomes ready only after it is saved in `index.json`. A failed save keeps the WAV and clip in `unsent` without making it eligible for the batch. The local-save error survives selection reloads in the running app even if it cannot be written to the index. Retrying a failed `unsent` clip re-transcribes it and keeps it `unsent` (never auto-sends).

### Accepted-clip persistence

- Only after the daemon accepts the `prompt`, mark the included clips `sent` in memory, then atomically mark them `sent` in `index.json` and clear their transcription errors. The initial single-clip update also saves the elapsed transcription time. IDs absent from the loaded index are skipped without recreating them, showing a save warning, or retrying them on their own. If none remain, no write is needed.
- If the index is unavailable or could not be decoded or written, the accepted IDs stay sent and cannot be retried in the running app, including on clip reload. Later selection reloads and later accepted clips or batches retry only the local index update, never the prompt. See [Voice UI](../ui/voice.md) for the local-save warning, scoped to the selected durable session. A successful later index update preserves the sent state on restart, but does not restore the elapsed transcription time. If the app exits before the sent state is saved, the clips may appear unsent or offer Retry after restart; there is no exactly-once delivery guarantee across app restarts.

### Microphone permission text

- The `NSMicrophoneUsageDescription` string in `Info.plist` is a privacy statement and must state this page's retention facts: voice clips are kept locally in the clip store as clip history, including after they are sent or discarded (Discard and Undo change only the delivery state and never delete audio); the oldest clips may be removed only by the `voiceClipsMaxCount` cap when a new recording is saved; and only side-question (BTW) audio is temporary and removed after use.
- Transcripts are stored in `index.json` only for multi-clip recordings, and stay there after Send or Discard until the clip is pruned. Single-clip transcripts are not stored in the clip store. The permission text must not claim that transcripts are kept in the clip history for all clips.
- The permission text must not claim that recordings are deleted right after transcription; that is true only of side-question audio.
- `Tests/FleetCoreTests/VoicePermissionTextTests.swift` reads the shipped `Info.plist` and this page and enforces the agreement.

## 5. Edge cases and invariants

- **Downgrade compatibility**: older builds without `discarded` fail to decode the entire `index.json` when that value is present. Other unknown delivery-state values also reject the index; they are not treated as a sendable state. An index rejected this way takes the [corrupt index recovery](#5-edge-cases-and-invariants) path below. See the [deployment and rollback notes](../../README.md#deployment-and-rollback).
- **Fractional timestamps (downgrade hazard)**: after this build's first save rewrites `index.json`, every entry's `timestamp` carries a millisecond fraction. An older build's plain ISO 8601 decoder may reject fractional strings, so a rollback can treat the index as corrupt and take the [corrupt index recovery](#5-edge-cases-and-invariants) path below: the index is backed up and a fresh, empty index hides all clips, unsent drafts included. The WAV files stay safe — a fresh index never lists old clips, so the history cap cannot evict them. Repair follows that entry's procedure, stripping the fractional part from each `timestamp` value in the repaired copy; which copy to repair depends on the live file. While the rejected bytes are still the live `index.json` (no new recording saved since the rollback), repair a copy of the live file. Once a new recording has replaced it, the live index holds only the new clips — repair a copy of the matching `index.json.corrupt-<sha256>` backup instead. Reinserting a repaired older copy carries that procedure's post-recovery cautions: merge clips saved after the recovery back by hand, and re-check what was already sent before sending clips that reappear as unsent. Clips that the pre-fix build already truncated to whole seconds stay `.000` and may sit misplaced next to same-second transcript items; the lost digits are unrecoverable.
- **Corrupt index recovery**: an `index.json` that cannot be decoded (garbage, truncated, empty, or otherwise invalid) is backed up byte-exact beside itself as `index.json.corrupt-<sha256>` (see the storage table above); identical corrupt bytes reuse one backup, and an earlier recovery copy is never replaced. Only saving a new recording may then replace the unreadable index, and only after that backup exists. Reads continue on a fresh, empty index, so previously indexed clips stay hidden until a repaired `index.json` is put in place with the app quit; the repair procedure is documented in the [deployment and rollback notes](../../README.md#deployment-and-rollback). A failed backup blocks index writes rather than overwriting the unreadable index. Each distinct recovery outcome is reported once as a dismissible alert ([UI architecture](../ui.md)): the backup's path, or that the original file is still in place and index writes stay blocked until it is repaired, removed, or a backup succeeds. [Accepted-clip persistence](#accepted-clip-persistence) keeps failing on an unreadable index instead of recovering to a fresh one.
- **Session scoping and cross-session isolation**: unsent multi-clip drafts are matched strictly by durable `sessionId`. Switching rows, viewing another session, or rebirthing a bot never includes another session's unsent clips in a send and never marks another session's clips as sent.
- **Duplicate-send guard**: concurrent or repeated explicit Send invocations for the same row or durable `sessionId` (including across Bots and Sessions views of the same session) are ignored while a batch send is in flight.
- **BTW recording isolation**: a Side Question (BTW) recording uses temporary audio only regardless of multi-clip mode; it never creates a main voice clip, never writes to `index.json` or the clip store, and never consumes or modifies the main composer draft or unsent voice clips. Temporary BTW audio is removed after use ([Side questions](side-questions.md)). The BTW transcription task has no ordinary production cancellation caller; cancellation checkpoints do not change that flow.
- **User-initiated upload only**: voice transcription sends recording data only as part of a user-initiated transcription (or explicit Retry) to the configured `voiceInput` service.
- **Credential isolation**: resolve transcription credentials from the configured environment variable or token command; never persist returned credentials or write them into diagnostics. The token command runs off the main actor with stdout and stderr drained concurrently while it runs, and its completion is bounded: the child is terminated after 10 seconds (SIGTERM escalating to SIGKILL) and its combined output is capped at 1 MB. A failed token command reports only the exit status or the exceeded bound — never the command's output. Neither transcript text nor media may supply that token command ([Invariants](../invariants.md)).
- **Rename and rebirth**: single-clip and BTW transcriptions follow the original session across a bot rename and wait for its in-flight wake under the new name. An in-flight transcription or batch send from before a bot rebirth never delivers to the replacement session.

## 6. Unshipped approved targets

- **Target T3 (not shipped).** Never prune saved main-conversation voice clips automatically — not by age, count (even when reading an older `state.json` with `voiceClipsMaxCount` set), archiving, retirement, or rebirth. Any manual cleanup mechanism, if provided later, must require explicit user action; this target does not introduce a cleanup UI. Listed in [targets](../targets.md).
- **Target T5b (not shipped).** Once the dedicated bot-history entry ships ([Lifecycle actions](../ui/sidebar/lifecycle-actions.md), [Roster](roster.md)), previous reborn-bot sessions are opened from that bot-history entry and display their own tagged clips under their durable session ID. Listed in [targets](../targets.md).

## 7. Related components

- [Voice UI](../ui/voice.md) — multi-clip toggle, mic/Stop control, recording strip, unsent-clips bar, waveform playback, and Retry UI.
- [Waking](waking.md) — immediate wake on recording start and wake-before-delivery coordination.
- [Sending](sending.md) — steer delivery of finished single-clip and joined multi-clip transcripts.
- [Side questions](side-questions.md) — BTW destination routing and temporary-audio isolation.
- [Identity](identity.md) — durable session IDs, provisional rekey, and rebirth detection.
- [Persistence](persistence.md) — `voiceInput`, `voiceClipsDirectory`, and `voiceClipsMaxCount` keys.
- [Invariants](../invariants.md) — indexes the voice credential and user-initiated-send invariants.
