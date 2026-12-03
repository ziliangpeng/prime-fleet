# Architecture requirements

## A1. Platform and build — CONFIRMED

- SwiftUI app, macOS 14+, Swift Package with two targets: `FleetCore` (logic, unit-tested) and
  `PrimeFleet` (UI). No third-party dependencies. No Xcode project.
- Must build and test with only the Xcode Command Line Tools. `scripts/test.sh` adds the flags needed for
  Swift Testing under Command Line Tools; on machines with Xcode it runs plain `swift test`.
- Tests use Swift Testing (`import Testing`).
- `scripts/build.sh [--install]` builds release, assembles `PrimeFleet.app` with `Info.plist`, ad-hoc signs
  it, and with `--install` copies it to `~/Applications/`. Bundle id `local.prime-fleet`.

## A2. Paths — CONFIRMED

- Agent dir = `$PRIME_AGENT_CODING_AGENT_DIR`, else `~/.prime/agent`. Override for tests and demos:
  `$PRIME_FLEET_ROOT`.
- Roster: `<agent dir>/fleet/fleet.json`. Transcript: `<agent dir>/sessions/<sessionId>.jsonl`.
- CLI: `prime-agent` resolved against the process `PATH` plus `~/.local/bin`, `/opt/homebrew/bin` and
  `/usr/local/bin` (a GUI launch inherits a minimal `PATH`); override with `$PRIME_FLEET_CLI` (tests use a fake script).
- App state: `~/Library/Application Support/PrimeFleet/state.json` (via system API); override with
  `$PRIME_FLEET_STATE`.
- No absolute or user-specific path is ever hard-coded.

## A3. Thin daemon client — CONFIRMED

Prime Fleet is a thin client of the Prime Agent daemon, exactly like the terminal UI (`prime-agent attach`):
same socket, same protocol, same commands — only the presentation differs. It adds no agent behaviour of
its own and never reads or writes session files behind the daemon's back.

- Connect to the daemon's public local socket (path from `prime-agent status --json`).
- Selecting a bot = attaching to its session: render the attach snapshot, then apply live events
  (including streaming assistant deltas). Reconnect with the last event cursor.
- Sending uses the daemon's own prompt / steer / follow-up commands, so the message is a genuine user
  message, identical to typing it in the terminal UI.
- An offline bot is opened through the daemon the same way the terminal UI resumes a saved session.
- `prime-agent send` is not used (it delivers an agent-to-agent message).
- The UI depends only on a small `DaemonClient` interface so a protocol change touches one module.

## A4. Roster — PROPOSED

- Bots = active entries of `fleet.json` (FleetOS layer; the daemon does not know about bots).
- Online / working / last activity come from the daemon's session list (same data as
  `prime-agent list --all --json`, so saved and draft sessions are included); a row is online
  when the daemon reports a live worker for it (`workerState` present).
- The Sessions sidebar list (P4) = root sessions (`rlmDepth` 0) from that same list, excluding
  active `fleet.json` entries and archived sessions; drafts and live/saved sessions are shown,
  subagents are never shown.
- On daemon errors keep the last good roster and show `daemon unreachable`.

## A5. Protocol spike — OPEN until issue #1 is done

The daemon protocol of the installed Rust build is not publicly documented. Issue #1 implements a minimal
client (handshake, list, attach + snapshot, prompt, follow-up, steer, open saved session) and verifies,
against a throw-away non-bot session: the message lands as `role: user` without an agent header; it works
for an online idle session, an online busy session (follow-up queues, steer inserts) and an offline
session; the session keeps running after the client disconnects; it works while a terminal client is
attached to the same session. Rendering rules for event types follow product P5.

## A6. Persistence — PROPOSED

`state.json` (atomic writes; missing or corrupt file → empty state, no crash):

```json
{ "version": 2,
  "wakePrompt": null,
  "bots": { "pinned": ["bot-alpha", "bot-beta"],
            "lastSentAt": { "bot-alpha": "2026-01-01T00:00:00Z" },
            "lastSeenAt": { "bot-beta": "2026-01-01T00:00:00Z" },
            "selected": "bot-alpha" },
  "sessions": { "pinned": ["session-42"], "lastSentAt": {}, "lastSeenAt": {}, "selected": "session-42" },
  "sidebarList": "bots" }
```

Both sidebar lists are stored the same way (issue #11): a `bots` object keyed by bot name and a
`sessions` object keyed by session id, and `sidebarList` remembers which list is visible. New
fields are optional with defaults, so state files written before the Sessions list existed keep
working. Version 1 files carried the Bots list in flat top-level
`pinned`/`lastSentAt`/`lastSeenAt`/`selected` fields; they are still read (never losing data from
an existing file) and the first save rewrites them in the unified object form.

Records of retired bots are kept. If a roster entry lists `previousNames`, records under an old name move
to the new name.

## A7. Safety — CONFIRMED

- The app never writes session files; all session changes go through the daemon.
  The one roster write is the Retire / Reinstate action (issue #99): an atomic
  `fleet.json` edit (`.prev` backup + `.tmp` + rename, unknown keys preserved)
  that touches only `status` and `retired` of the named bot. It never deletes
  bot files or transcripts.
- The app never sends anything automatically; every message is a user keypress.
- Test fixtures and demo data are fake (see `AGENTS.md` section 0).
