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
- CLI: `prime-agent` on `PATH`; override with `$PRIME_FLEET_CLI` (tests use a fake script).
- App state: `~/Library/Application Support/PrimeFleet/state.json` (via system API); override with
  `$PRIME_FLEET_STATE`.
- No absolute or user-specific path is ever hard-coded.

## A3. Roster — PROPOSED

- Merge `fleet.json` (active bots) with `prime-agent list --json` (live sessions only). A bot is online
  when its `sessionId` is in the live list; `working` when that row's `activity == "working"`.
- Last activity: `lastActivityAt` from the live row; for offline bots the transcript file's modification time.
- Every CLI call has a 5 s timeout. On failure keep the last good roster and show `daemon unreachable`.

## A4. Transcript — PROPOSED

- JSON Lines, one event per line; read in file order. On selection read the whole file on a background
  thread, then watch it (`DispatchSource`) and read appended bytes from the last offset; keep an incomplete
  last line for the next read.
- Event mapping (see product P5): `message` with role `user` / `assistant` (`text` blocks) are visible;
  assistant `toolCall` blocks, `toolResult` messages, `custom_message` with `display: true`, and user
  messages that start with a bracketed agent header (e.g. `[agent-message from …]`, `[fleet] from:`) are
  grouped; `thinking` blocks, `custom_message` with `display: false` and session/model/state bookkeeping
  events are hidden; `compaction` is a divider; unknown event types and malformed lines are skipped.
- Unread: when a non-selected bot's transcript mtime changes, read the last 64 KB and compare the time of
  the last assistant text message with the stored `lastSeenAt`.

## A5. Sending — OPEN until issue "transport spike" is done

- `prime-agent send` is **not** acceptable: it delivers an agent-message (not a user message), has no
  working follow-up/steer option, and does not reach offline sessions.
- The UI depends only on a `Transport` protocol: `send(text, to: bot, mode: .followUp | .steer)` and
  `wake(bot)`.
- Candidates: (A) a per-bot `prime-agent --mode rpc` child process; (B) the daemon's unix socket
  protocol. The spike picks one against these checks: message is `role: user` without agent header; works
  for an online idle session, an online busy session (follow-up queues, steer inserts), and an offline
  session (wakes it); the session keeps running after the app quits; works while a terminal client is
  attached to the same session.
- An optional wake prompt (`--append-system-prompt` text) is a setting, empty by default.

## A6. Persistence — PROPOSED

`state.json` (atomic writes; missing or corrupt file → empty state, no crash):

```json
{ "version": 1,
  "pinned": ["bot-alpha", "bot-beta"],
  "lastSentAt": { "bot-alpha": "2026-01-01T00:00:00Z" },
  "lastSeenAt": { "bot-beta": "2026-01-01T00:00:00Z" },
  "selected": "bot-alpha", "sendMode": "followUp",
  "terminalCommand": null, "wakePrompt": null }
```

Records of retired bots are kept. If a roster entry lists `previousNames`, records under an old name move
to the new name.

## A7. Safety — CONFIRMED

- The app never writes session files or the roster; all changes go through the daemon/CLI.
- The app never sends anything automatically; every message is a user keypress.
- Test fixtures and demo data are fake (see `AGENTS.md` section 0).
