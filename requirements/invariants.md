# Invariants

Cross-cutting rules that apply across the whole app and have no single component owner.

## Global invariants

- **Session files:** the app never reads session-file contents or writes session files; all session
  changes go through the daemon. File metadata lookup (`stat` for `mtime`, see
  [system/roster.md](system/roster.md)) and passing a path to the daemon for wake
  ([system/waking.md](system/waking.md)) do not read contents. The sole roster file write is Retire /
  Reinstate on `fleet.json` ([system/session-lifecycle.md](system/session-lifecycle.md)).
- **User-initiated sends:** send only in response to a user action (typed submission, quick reply,
  stopping and sending a voice recording, retrying its transcription, explicitly confirming a
  [Rebirth request](system/sending.md#rebirth-requests), or explicitly activating
  [Continue](system/sending/continue.md)). Wake, attach, and roster
  refresh do not send messages by themselves.
- **Paths:** no absolute or user-specific path is ever hard-coded.
- **Permissions (Engineering invariant):** routine build, launch, and chat do not require
  administrator rights or system-wide Accessibility or Automation grants. Voice recording uses the
  OS microphone permission. Optional signing setup is not a runtime prerequisite.
- **Responsiveness (Engineering invariant):** socket and disk work must not block UI interaction;
  long histories and streaming bursts must leave scrolling, selection, and typing responsive. Do
  not prescribe an unmeasured latency target.
- **Fake data:** test fixtures and demo data are fake (see `AGENTS.md` section 0).

## Component-owned invariants

These invariants belong to a single component and are defined there:

- Passive Markdown media (no scripts, no remote fetches) → [ui/conversation/markdown-and-media.md](ui/conversation/markdown-and-media.md)
- Voice transcription credentials and audio handling → [system/voice.md](system/voice.md)
- Content-free app diagnostics → [local trace](system/diagnostics.md) and [OTLP metrics](system/diagnostics/otlp-metrics.md)
- Atomic `fleet.json` Retire / Reinstate write → [system/session-lifecycle.md](system/session-lifecycle.md)
