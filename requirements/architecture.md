# Architecture requirements

See the [requirements index](README.md) for approved targets that have not shipped. An
**Engineering invariant** defines a constraint without freezing its implementation.

## A1. Platform and build

- SwiftUI app, macOS 14+, Swift Package with two app targets: `FleetCore` (logic, unit-tested)
  and `PrimeFleet` (UI). The package also includes the `fleet-daemon-probe` CLI (A5).
  No third-party dependencies. No Xcode project.
- Must build and test with only the Xcode Command Line Tools. `scripts/test.sh` adds the flags needed for
  Swift Testing under Command Line Tools; on machines with Xcode it runs plain `swift test`.
- Tests use Swift Testing (`import Testing`).
- `scripts/build.sh [--install]` builds release, assembles and signs `PrimeFleet.app`, and with
  `--install` copies it to `~/Applications/`. Bundle id `local.prime-fleet`.
- Select the signing identity in this order: nonempty `PRIMEFLEET_CODESIGN_IDENTITY`, a valid
  `PrimeFleet Local Dev` code-signing identity in Keychain, or ad-hoc (`-`). The optional
  stable local signature preserves the microphone permission across rebuilds; fresh checkouts
  and CI need no certificate.
- The window shell owns application keyboard routing, window focus, and the New Session sheet.
  It renders one root interface and supplies the shared view model, voice playback, and relevant
  focus bindings. The UI uses a shared palette. No skin registry or per-skin behaviour is required.
- **Engineering invariant:** routine build, launch, and chat do not require administrator rights
  or system-wide Accessibility or Automation grants. Voice recording uses the OS microphone
  permission. Optional signing setup is not a runtime prerequisite.

## A2. Paths

- Agent dir = `$PRIME_AGENT_CODING_AGENT_DIR`, else `~/.prime/agent`. Override for tests and demos:
  `$PRIME_FLEET_ROOT`.
- Roster: `<agent dir>/fleet/fleet.json`. Transcript: `<agent dir>/sessions/<sessionId>.jsonl`.
- CLI: `prime-agent` resolved against the process `PATH` plus `~/.local/bin`, `/opt/homebrew/bin` and
  `/usr/local/bin` (a GUI launch inherits a minimal `PATH`); override with `$PRIME_FLEET_CLI` (tests use a fake script).
- App state: `~/Library/Application Support/PrimeFleet/state.json` (via system API); override with
  `$PRIME_FLEET_STATE`.
- No absolute or user-specific path is ever hard-coded.

## A3. Thin daemon client

Prime Fleet is a thin client of the Prime Agent daemon, exactly like the terminal UI (`prime-agent attach`):
same socket, protocol, and commands. The app owns presentation and the explicit client-side
input rules below (including Agent Effort); the daemon owns execution and session history.
The app never reads session-file contents or writes session files. File metadata lookup and
passing a path to the daemon for wake do not read contents (A4).

- Discover the daemon's public local socket through `prime-agent status --json`.
  All production app connections share `DaemonDiscovery`'s thread-safe, process-wide cache,
  keyed by resolved CLI executable path. Reuse a cached path only while its socket file exists.
  On connection failure invalidate and rediscover, then retry the connection at most once and
  only if the path changed. Explicit socket paths bypass the cache and retry. Do not replay a
  command as part of socket recovery. The diagnostic `fleet-daemon-probe` uses uncached
  discovery through `DaemonDiscovery.socketPath()`.
- Selecting an online row attaches to its session: render the attach snapshot, then apply live
  events (including streaming assistant deltas). Reconnect with the last event cursor.
- On app quit, wait synchronously for a bounded, best-effort polite `detach` flush for the root
  and any viewed child before process exit. If attach fails after connecting, await a bounded,
  best-effort `detach` before closing the socket, in case the daemon registered the attachment.
- Send genuine user messages through the daemon's `prompt` command with
  `queueIfBusy: true`; composer sends, quick replies and voice transcripts use
  `streamingBehavior: steer` (P6). For non-slash prompts, add one leading
  `[agent-effort: interactive|balanced|deep]` line unless a valid effort line is already present.
  Transcript projection strips one recognized leading line (LF or CRLF) and retains its tier as
  message metadata; pending bubbles reconcile against clean text and the wire tier, and latency
  tracing compares against the wire echo. Unknown tags and tags later in the message are left intact.
  Track each local send by its pending bubble's ID, independently of the bubble's lifetime. The
  provisional-to-durable Sessions rekey moves the in-flight send to the confirmed row, where its
  completion clears the guard and reconciles pending state. A live-only roster row can also rekey
  when the next roster replaces it with a single durable row for the same live worker. Apply
  completion state only to the same session, not a reborn bot that reuses the row key.
- Changing Agent Effort on an online session uses `set_thinking_level` only, then refreshes
  the roster on success. Interactive prefers `off`, `minimal`, then `low` (else the first
  supported level); Balanced prefers `medium`, `low`, `high`, `minimal`, `off`, `xhigh`, then
  `max`; Deep prefers `high` (else the last supported level). Automatic writes require explicit
  supported levels from the attach snapshot or model catalog; a reasoning flag alone is not enough.
  A catalog lookup must identify one model unambiguously: the exact provider + id pair when the
  roster row reports a provider, otherwise exactly one catalog entry with that id — a bare id
  served by several providers never picks one, so the write defers to the attach snapshot.
  Empty and single-level sets cause no write. If an online row is still attaching without confirmed
  thinking levels, defer the latest effort change until its snapshot arrives, unless the user switches
  away or sets a manual thinking level first.
  Sending never uses `append_custom_message`. It normally leaves thinking unchanged, except to
  apply a pending same-session bot conversion. **Approved target (not yet implemented):** apply
  a bot's saved explicit Effort tier when the verified replacement session first reports its
  supported levels. If that update is still pending at a main send, resolve it against that session
  and its current model before dispatch, under the same supported-level and identity checks (A6). The shared main-send
  path uses `set_thinking_level` before `prompt` on the confirmed live target and its current model.
  It rechecks session identity, model and pending intent after waits. A successful app model switch
  invalidates older catalog results; a retry cannot use the last good roster's previous model while
  the app is still waiting for confirmation. Roster requests are ordered at start so a delayed
  result or fallback cannot replace newer rows. Missing selectable levels leave
  the update pending; a refused write fails the send. The app clears the marker after a successful
  update or an explicit override. An explicit write waits for any already-issued conversion write
  to the same live session. There is no daemon-side atomic model-check-and-write operation.
  Because `set_thinking_level` also updates the daemon's global default, creating a plain session
  best-effort applies the mapped Interactive level if it detects an inherited mismatch and has
  explicit supported levels (P9). It skips the automatic write if a model switch invalidates
  those levels during initialization.
- An offline bot is opened through the daemon the same way the terminal UI resumes a saved session.
- `prime-agent send` is not used (it delivers an agent-to-agent message).
- Dependencies point from the SwiftUI app and the protocol probe to `FleetCore`, never from
  `FleetCore` back to the app. The app owns view composition and input affordances. Its views
  use the shared view model for roster, selection, session state, and conversation projection.
  Daemon-backed `FleetCore` services use `DaemonClient` for wire operations; views do not open
  daemon connections or write session state directly (A7).
- **Engineering invariant:** core services own daemon discovery, connection and event lifetime,
  wake and send coordination, roster projection, and persistence. Views consume projected state.
  Socket and disk work must not block UI interaction; long histories and streaming bursts must
  leave scrolling, selection, and typing responsive. Do not prescribe an unmeasured latency target.
- The headless `FleetCore` `TurnLatencyTracer` writes one JSONL record per production send to
  `~/Library/Logs/PrimeFleet/turn-latency.jsonl` (home resolved at runtime). Writes and rotation
  are serialized off the main actor and best-effort. The 5 MB cap keeps two files: the active log
  and its `.1` predecessor. Tests can inject a log URL or sink; demo mode does not log.
- The trace uses `ContinuousClock` for send-to-pending, offline wake, acceptance, first socket
  event, first projected non-empty reasoning and text, and completion. Live traces match the daemon's
  user echo, including echoes filtered out of the normal transcript, against local sends. For equal
  text, steer takes priority over follow-up, in send order within each mode. The daemon supplies no
  client turn ID, so concurrent clients sending the same text can make this match ambiguous.
  A busy follow-up normally waits for the previous agent run to end; a steer can enter that run.
  A busy send is not considered delivered solely because the previous run ended. At `agent_end`,
  an eligible send with no attributable echo is recorded as `unobserved`, without response timings.
  After a traced turn has completed in that run, this fallback for a busy steer requires a later
  `turn_start` followed by `turn_end`; a bare speculative `turn_start` leaves it open for the next run.
  A send without an attachment or whose attachment is lost is also `unobserved`; missing spans are
  omitted. Projection spans measure the model publishing to the UI, not screen paint.
- Trace records allow only generated trace IDs, timing, fixed event/mode/outcome labels, the
  selected `agent_effort` tier, flags, and tool/coalescer counts, plus three optional scalar
  fields (issue #227), each omitted when unknown: `sessionId` (the durable session UUID, only
  when the sidebar row has one distinct from its bot-name fallback — never a session or bot
  display name), `model` (`provider/id` when both are known, else the bare id), and
  `thinkingLevel` (the effective level at send time, e.g. `low`, `medium`, `high`, `off`).
  Never include any conversation or reasoning content, tool arguments or output, session names
  or keys, paths, or credentials. No abort control is implemented, so the
  optional abort-click and visual-stop fields are omitted.

- Side questions (`start_side_question`, `abort_side_question`) are routed by `activeSessionId`
  and client-generated `sideQuestionId`. Start sends raw `question` and only completed exchanges
  as `previousTurns`. The daemon supervisor publishes cumulative `side_question_event` updates
  to attached clients. A separate attachment stays open for start, events, and abort, independent
  of sidebar selection. It filters both IDs and ignores the attach snapshot and main events.
  `running`, `complete`, `cancelled` and `error` update only the side thread, never the transcript,
  main working status, or main turn diagnostics. A lost stream fails without replaying the request.
  The daemon runs side questions without tools.

## A4. Roster

- Bots = active entries of `fleet.json` (FleetOS layer; the daemon does not know about bots).
- Online / working / last activity come from the daemon's session list (same data as
  `prime-agent list --all --json`, so saved and draft sessions are included); a row is online
  when the daemon reports a live worker for it (`workerState` present). For an offline bot's
  last activity, use the daemon's `lastActivityAt` first, then the daemon's `modified` if
  `lastActivityAt` is missing or invalid. Only if neither timestamp is usable does the app
  stat the session file for its `mtime`; it never reads session-file contents.
- The same daemon list supplies optional `cwd` for relative Markdown image paths (P5). Resolve
  against the viewed root or subagent's own directory. If it is unknown, do not guess a base
  directory or read a session file to obtain one; no extra daemon request is needed.
- **Approved target (not yet implemented):** derive worker liveness and activity independently
  of reliable task results. A loaded worker reporting `isBashRunning` counts as active even
  if its other activity fields report idle. Use a reliable explicit result for completion;
  absence of a worker is not a result (P10).
- **Approved target (not yet implemented):** project ordinary Sessions and bot history separately (P4, P12). Classify roots (`rlmDepth` 0)
  by durable session ID using the roster's current and recorded previous session identities.
  Exclude current bot roots, retired bot roots and superseded bot roots from ordinary Sessions.
  Do not infer historical membership from a display-name match. Archive remains a separate
  persistent state keyed by session ID (A6).
- On daemon errors keep the last good roster and show `daemon unreachable`.

- The view model holds side-question turns, panel drafts and card visibility in memory, keyed
  by sidebar row and session identity so a reborn bot does not reuse another session's thread.
  Main and side drafts are independent. Changing the view or panel layout neither
  moves side questions into the main transcript nor loses streamed updates for that session.

## A5. Protocol baseline

The issue #1 spike documented the daemon wire protocol in [Daemon protocol](../docs/daemon-protocol.md).
The client must preserve these verified behaviors: messages arrive as `role: user` without an agent
header; sends work when the session is idle, busy or resumed from disk; the session continues after the
client disconnects; the app can attach alongside a terminal client. Event rendering follows P5.

## A6. Persistence

`state.json` (atomic writes; missing or corrupt file → empty state, no crash):

```json
{ "version": 2,
  "bots": { "pinned": ["bot-alpha", "bot-beta"],
            "lastSentAt": { "bot-alpha": "2026-01-01T00:00:00Z" },
            "lastSeenAt": { "bot-beta": "2026-01-01T00:00:00Z" },
            "selected": "bot-alpha" },
  "sessions": { "pinned": ["session-42"], "lastSentAt": {}, "lastSeenAt": {}, "selected": "session-42" },
  "sidebarList": "bots",
  "sidebarVisible": true,
  "agentEffortBySession": { "session-42": "deep" } }
```

Both sidebar lists are stored the same way (issue #11): a `bots` object keyed by bot name and a
`sessions` object keyed by session id. `sidebarList` remembers the selected list and
`sidebarVisible` remembers whether the sidebar is shown (default: true). Optional fields have
safe defaults, so state files written before the Sessions list existed keep
working. Version 1 files carried the Bots list in flat top-level
`pinned`/`lastSentAt`/`lastSeenAt`/`selected` fields; they are still read (never losing data from
an existing file) and the first save rewrites them in the unified object form.

`archivedSessionKeys` stores archived roots by durable identity, newest first. Seen state is
based, as an **approved target (not yet implemented)**, on an observed completed reply shown in the foreground (P4), not generic roster activity.

### Identity and lifetime

| State or work | Owner / identity | Lifetime |
|---|---|---|
| Bot pin, order and selected row | Fleet roster name | Persist across rebirth; follow a verified rename. |
| Plain-session pin, order, selection and archive | Durable root session ID | Persist for the same session. |
| Main composer draft | Sidebar row | In memory only; a row-keyed draft is not a guarantee of session-scoped delivery. |
| Pending send and wake completion | Original session identity | Rekey only when the roster confirms the same session; never complete against a replacement. |
| Session Agent Effort and provenance | Durable session ID, verified live alias where needed | Automatic defaults, legacy values with unknown provenance and pending writes stay with that session. |
| Explicit bot Agent Effort preference | Fleet bot identity | Carry across verified rebirth and rename; apply using the replacement session's supported levels. |
| Voice clips and transcription | Original durable session ID | Persist clips and follow proven provisional rekeys; no automatic move to a reborn session. |
| Side thread and draft | Sidebar row plus session identity | Run-time only; no cross-rebirth reuse. |

### Agent Effort and voice storage

`agentEffortBySession` stores tiers under the durable session id, or a live alias before a durable id
is known. Without a stored tier, Sessions rows use Interactive and Bots rows use Balanced.
`agentEffortOrigins` records which Interactive tiers were saved automatically and which choices
are keyed by a live alias. A legacy tier without provenance is not assumed to be a default. On
confirmation of a provisional row, its tier and provenance move to the durable key without
replacing an explicit or legacy tier there. If the first durable row is already a bot, a live alias
is linked only by the same daemon live identity. A legacy alias without provenance can move to an
empty durable key when the raw roster uniquely links those IDs to a bot with no rebirth evidence;
this does not give it automatic provenance. An exact durable bot match promotes a proven automatic
default (or an unset plain row observed on the same session) and persists its id in
`pendingBalancedSessionIDs` until the update is applied or overridden. Neither marker follows a bot
name or a rebirth. Both provenance and pending fields are optional and default to empty in older files.
**Approved target (not yet implemented):** an explicit Effort selection for a bot is a separate preference for that bot identity. Reapply
that tier on a verified replacement session using its own model capabilities; do not carry an
old model's thinking level, automatic default, or pending request to the replacement. If the
bot has no explicit preference, use the new-bot default.

`sideQuestionLayoutMode` stores `inline` (the default for older files) or `panel`. A window
narrower than 900 pt uses the inline surface without rewriting this preference. Side-question
turns, running state, drafts and voice clips are never written to `state.json` or to the main
transcript/voice clip store. Temporary audio for a BTW transcription is removed after use.

Records of retired bots are kept. If a roster entry lists `previousNames`, records under an old name move
to the new name.

The voice clip store keeps WAV files and an `index.json` in the configured `voiceClipsDirectory`.
New index entries record the durable `sessionId` alongside `targetKey`. Look up tagged clips
by durable session id across sidebar lists. Older entries without `sessionId` remain readable
and match `targetKey`; the conversation projection applies the legacy timestamp cutoff (P5).
A roster refresh reloads the selected row's clips when its durable session id changes.
When the roster confirms a provisional Sessions row, rekey its clip metadata and in-flight
transcriptions to the confirmed durable id without moving the WAV files. Rebirth does not
modify or delete stored clips.
Missing or blank uses `voice-clips/` next to `state.json`; expand a leading `~/` against the current
user's home. **Approved target (not yet implemented):** do not prune clips automatically, including when reading an older state file
with `voiceClipsMaxCount` set. A manual cleanup mechanism, if provided, must require explicit
user action; this requirement does not introduce a cleanup UI. Optional `voiceInput`
provides the transcription endpoint and model. Record mono Float32 PCM at 16 kHz, then apply
capped peak gain (target −3 dBFS, cap +48 dB, no boost below −80 dBFS) before encoding the
normalized clip as a mono 16-bit PCM WAV.

## A7. Safety

- The app never writes session files; all session changes go through the daemon.
  The one roster write is the Retire / Reinstate action (issue #99): an atomic
  `fleet.json` edit (`.prev` backup + `.tmp` + rename, unknown keys preserved)
  that touches only `status` and `retired` of the named bot. Retire sets
  `status = "retired"` and `retired` to an ISO 8601 timestamp; Reinstate sets
  `status = "active"` and removes `retired`. Neither deletes bot files or transcripts.
- Send only in response to a user action (typed submission, quick reply, stopping and sending
  a voice recording, or retrying its transcription). Wake, attach and roster refresh do not send
  messages by themselves.
- **Engineering invariant:** media rendering is passive. Inline and local SVG must not execute
  scripts, load external references or make network requests. Rendering must not write files;
  opening or revealing a file requires an explicit action (P5).
- **Engineering invariant:** voice transcription sends recording data only as part of a user-initiated
  transcription to the configured service. Resolve credentials from the configured environment
  variable or token command; don't persist returned credentials or write them into diagnostics.
  Neither transcript text nor media may supply that command.
- Test fixtures and demo data are fake (see `AGENTS.md` section 0).
