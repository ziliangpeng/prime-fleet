# The Prime Agent daemon protocol, as used by Prime Fleet

Findings of the issue #1 spike, verified against the installed prime-agent 0.10.2
(Rust build, protocol `prime-agent.daemon` v7). Everything below was learned from
the open-source client implementations (`pa-tui`, `pa-cli`) and confirmed live
against a throw-away non-bot session. Nothing here is Prime Fleet-specific: any
client that speaks this protocol behaves like the terminal UI.

## Transport and framing

- The daemon supervisor owns a public local Unix socket. The path is
  machine-specific (under the system temp dir), so it must be discovered at
  runtime: run `prime-agent status --json` and read `socketPath` from the entry
  with `isDefault: true` (fall back to the first entry).
- Framing is JSONL: one JSON object per line, UTF-8, newline-terminated. The
  same socket carries commands, responses, and events. Multiple frames routinely
  arrive in a single socket read (for example an `attach` response followed
  immediately by `session_snapshot_begin` / `chunk` / `end`), so a client must
  keep a persistent read buffer across lines.
- On connect the daemon immediately sends one `daemon_hello` frame. A client
  must wait for it before sending commands (a daemon loading a large session can
  take seconds to greet; the official clients allow 15 s).
- `daemon_hello` carries `protocol` (`name`, `version`), `schemaId`,
  `appVersion`, and `serverCapabilities`. A client that does not recognize
  `protocol.name` must refuse to talk. The protocol version to send in
  envelopes is the minimum of the daemon's and the client's (both are 7 today).

## Commands

A command travels as an envelope:

```json
{"type": "command", "id": "daemon_1",
 "protocol": {"name": "prime-agent.daemon", "version": 7},
 "clientId": "my-client:unique-per-connection",
 "command": {"type": "prompt", "activeSessionId": "...", "message": "..."}}
```

- The `command` object is tagged by `type` (snake_case); its fields are
  camelCase.
- The daemon answers with `{"type": "response", "id": <envelope id>,
  "command": <type>, "success": true|false, "data": ..., "error": ...}`.
  Responses are matched by `id`, so one connection can serve several clients or
  pipelines; ids are opaque to the daemon.
- `success: false` is a definitive refusal (e.g. `no such session`); it is data,
  not a transport failure.
- The commands Prime Fleet needs:
  - `list` (optionally `all`) — the session roster, same data as
    `prime-agent list --json`. Without `all` only live workers are listed; with
    `all: true` the roster also includes saved (passivated), draft and archived
    sessions. Rows carry `activeSessionId`, `sessionId`, `sessionName`,
    `activity` (`idle`/...), `lifecycle` (`live`/`draft`/`archived`),
    `attachedClients`, `sessionFile`, `rlmDepth` (0 for root sessions, 1+ for
    subagents), optional `parentSessionPath` (string), `firstMessage`,
    `lastActivityAt`, and `modified` (saved rows have no `lastActivityAt` but
    always have a `modified` value). A `workerState` value is
    present only while a live worker serves the session, so a client treats it
    as the online signal when listing with `all`. Rows also carry runtime
    status fields (all optional — decode them as optional so older daemons
    keep working): `model` (`id`, `name`, `provider`), `thinkingLevel`
    (`off`/`low`/`medium`/`high`), `isStreaming`, `isRunningTools`,
    `isBashRunning`, `isCompacting`, `isQuotaParked`, `hasRunningSubagents`,
    `hasRegisteredCronJob`, `sessionActions` (`queuedCount` plus `steering` /
    `followUps` arrays), and `usage` (`inputTokens`, `outputTokens`, `cost`). See
    [roster requirements](../requirements/system/roster.md) for how the app
    distinguishes created-root lineage from subagent parent links.
  - `create` with `sessionPath` — opens a saved (offline) session through the
    daemon; this is exactly how the terminal UI resumes a saved session. The
    response's `data.activeSessionId` is the live id to attach to.
    `create` without `sessionPath` starts a new session; `config` carries
    `cwd`, `provider`, `model` (the session's model is chosen here, not per
    message).
  - `attach` with `activeSessionId` and `capabilities` — subscribe to one
    session: snapshot first, then live events. `detach` (or just closing the
    socket) unsubscribes.
  - `prompt`, `steer`, `follow_up` — deliver a message as a **genuine user
    message** (see below).
  - `kill` — stop a session. `delete_saved_session` with `sessionPath` — delete
    a saved session file.
  - Status-line commands (all session-scoped: they carry `activeSessionId`
    inside the `command` object, like `prompt`):
    - `get_available_models` — the models the session can switch to;
      `data.models[]` carries `provider`, `id`, `name` (plus metadata such as
      `reasoning` and the optional `contextWindow`, the model's context window
      in tokens — a client warns before switching to a model whose window is
      smaller than the session's current context).
    - `set_model` with `provider` and `modelId` — switch the session's model;
      the response `data` is the new model object. The daemon sends NO session
      event afterwards, so a client refreshes its roster itself after a
      success.
    - `set_thinking_level` with `level` (`off`, `minimal`, `low`, `medium`,
      `high`, `xhigh`, `max`). Also without a follow-up event: refresh after
      success. Which levels the current model supports comes from the attach
      snapshot's `state.availableThinkingLevels`, or `off` only for models
      with `reasoning: false`.
    - `cron_list` with `includeInactive` — the session's registered cron jobs
      (heartbeats); `data.jobs[]` carries `label`, `schedule.expression`,
      `nextRunAt`, `lastRunAt`, `status`, `deliveryMode`, `runCount` and the
      `prompt` text.
    - `get_rlm_children` — the session's subagents; `data.children[]` carries
      `sessionName`, `model`, `status`, `durationMs` and `label` (a task
      preview).
    - `get_session_stats` — the session's cumulative stats, the source of the
      status line's context item. `data` carries message counts
      (`userMessages`, `assistantMessages`, `toolCalls`, `toolResults`,
      `totalMessages`), cumulative `tokens` (`input`, `output`, `cacheRead`,
      `cacheWrite`, `total`), `cost`, and — the part the app reads —
      `contextUsage`: `tokens` (the current context size), `contextWindow`
      (the model's window) and `percent`. Example with fake values:
      `{"contextUsage": {"tokens": 103000, "contextWindow": 300000,
      "percent": 34.33}}`. An older daemon that omits `contextUsage` simply
      hides the context item.
    - `get_commands` — the session's slash commands: prompt templates first,
      then skills. `data.commands[]` carries `name`, `source` (`prompt` |
      `skill`), `sourceInfo`, and optional `argumentHint` / `description`;
      skill names are prefixed `skill:`. Prime Fleet's slash popover decodes
      the skill entries only (like the terminal UI's completion); a daemon
      that refuses the command (older build) or a failed query degrades to
      an empty skill list.
    - `get_state` — the session's current runtime state; the response `data`
      is the same shape as a `list` row (the app reads the roster's `list`
      rows instead, so it has no need to call this).

## Attach, snapshot, and events

`attach` declares client capabilities. The relevant ones:

- `attach_snapshot`, `event_sequence` — the standard pair (assumed when the
  client sends none).
- `slim_attach` — the snapshot rides inside `data.snapshot` instead of
  duplicated at the top level.
- `chunked_snapshot` — the attach response omits the transcript; it streams as
  `session_snapshot_begin` / `session_snapshot_chunk` / `session_snapshot_end`
  frames right after the response, each tagged with the same `snapshotId`
  (also announced in `data.snapshotStream.id`). Chunks are arrays of transcript
  messages under a ~512 KB serialized budget; the end frame carries
  `chunkCount`, `lastEventSequence`, and `lastEventCursor` (generation +
  sequence). A failed stream sends `session_snapshot_failed` with `error`.
- `windowed_snapshot`, `elide_snapshot_images` — tail-window and image-elision
  optimizations Prime Fleet can adopt later.

The attach transcript contains the inner role-tagged messages, both inline and
in chunks. Their `timestamp` values are dates (Prime Fleet reads positive Unix
milliseconds or ISO 8601 strings). The assistant message date marks the start
of generation; the snapshot contains no assistant completion field, and
assistant `usage` has no duration. Live finalization timestamps (on the event
or frame `meta.emittedAt`) are not fields in the attached transcript. A
`toolResult` date marks creation of the result message, not execution start.
The built-in `python_repl` may include `details.durationMs`, measured kernel
elapsed time in milliseconds, with `details.status` and `details.kernelRestarted`.
This is specific to that result shape, not a generic tool duration field.

After the snapshot, every session activity arrives as:

```json
{"type": "session_event", "activeSessionId": "...", "event": {...},
 "meta": {"id": "...", "sequence": 7, "cursor": {"generation": "g1", "sequence": 7}}}
```

- `event.type` includes `message_start` / `message_update` / `message_end`
  (assistant streaming deltas are full-message `message_update` frames),
  `agent_start`/`turn_start`, `turn_end`, `agent_end`, `compaction_*`,
  `session_info_changed`, and more; treat unknown types as opaque.
- When a subagent is spawned or changes status, the parent session receives
  a `rlm_child_update` session event — **live only**: it never appears in an
  attach snapshot, so a client re-attaching sees no trace of past updates.
  Example with fake values:

  ```json
  {"type": "session_event", "activeSessionId": "<parent-active-session-id>",
   "event": {"type": "rlm_child_update",
             "child": {"id": "sub-1a2b3c4d",
                       "activeSessionId": "<child-active-session-id>",
                       "sessionName": "fake-worker",
                       "label": "<the task prompt, truncated>",
                       "status": "running", "durationMs": 0,
                       "sessionDir": ".../session-artifacts/<parent-session-id>/sub-1a2b3c4d",
                       "model": "fake-provider/fake-model"}},
   "meta": {"sequence": 62, "cursor": {"generation": "g1", "sequence": 62}}}
  ```

  The child object mirrors a `get_rlm_children` row. Observed `status`
  values: `running` while the child works, `done` / `cancelled` / `error`
  once it settled; the event re-emits on status changes. A client that needs
  the authoritative status should read the roster rows instead (Prime
  Fleet's spawn lines do — issue #52: the event only tells the client *that*
  a child exists, the tree model owns the status).
- When a subagent terminates, the parent session receives a custom message
  `rlm_child_terminal_notice` (in the snapshot history and as a live
  `message_end` event): `details.childId` (the `rlmChildId`), `details.kind`
  (for example `completed`, `completed_without_reply`), `details.sessionName`
  and `details.lastAssistantTextPreview` — the child's final answer preview.
  Prime Fleet's child summary page reads it from the parent's snapshot and
  events (issue #51).
- The daemon also broadcasts bare frames such as
  `{"type": "heartbeats_changed"}` (no `activeSessionId`) when a session's
  cron jobs change; a client showing a heartbeats list refetches it then.
- `meta.sequence` is the reconnect cursor: re-attach with
  `resumeCursor: {generation, sequence}` to resume from it (plus `replay`
  info in the response). A cursor does not promise that only later events
  arrive — the daemon can redeliver or coalesce frames, so a client admits
  frames by cursor instead of trusting the cursor to filter. A client can
  also attach without a cursor to request a fresh full snapshot. See
  [Daemon client](../requirements/system/daemon-client.md#event-admission) for
  Prime Fleet's reconnect and event admission rules.
- A session the daemon stops sends `session_closed` with a `reason`.
- `daemon_closing` announces the supervisor going down (e.g. for an update):
  keep the UI mounted and reconnect.

## Sending a message as a user message

The terminal UI sends **one** command for both modes:

- `prompt` with `streamingBehavior: "followUp" | "steer"` and
  `queueIfBusy: true`.

The protocol also has dedicated `follow_up` and `steer` commands with the same
payload shape. All three were verified live:

- Online idle session: the message starts a turn and appears in the transcript
  as `role: "user"` with the plain text — no agent header (unlike
  `prime-agent send`, which delivers an agent-to-agent message that bots treat
  as coming from another agent, not the human).
- Online busy session (`activity: "working"`): `followUp` (or `prompt` with
  `queueIfBusy`) queues behind the running turn and starts its own turn
  afterwards; `steer` is delivered into the running turn ahead of any queued
  `followUp`.
- Offline (saved) session: open it with `create` + `sessionPath` first (the
  "wake"), then send normally.

`prime-agent send` is NOT usable for this: it delivers an agent-to-agent
message (custom message with an agent header), and 0.10.2 rejects its
`--follow-up`/`--steer` flags.

## Custom messages in the transcript

Besides `user` / `assistant` / `toolResult` messages, a snapshot or a
`message_start` / `message_end` event can deliver a **custom message**:
`role: "custom"` with a `customType`, an optional `display` flag, a `content`
string and a `details` object. A client hides the bookkeeping ones and
collapses the rest into activity entries. The shapes Prime Fleet classifies
(all values below are fake):

- A heartbeat firing arrives as a heartbeat prompt:

  ```json
  {"role": "custom", "customType": "heartbeat_prompt", "display": true,
   "content": "Check queue status", "timestamp": "2026-01-02T03:04:05Z"}
  ```

  `customType` `"heartbeat"` is the older spelling. Both render as one
  collapsed `heartbeat` activity entry.

- Messages from other agents (`agent_message`) carry the sender in `details`:

  ```json
  {"role": "custom", "customType": "agent_message", "display": true,
   "content": "[agent-message from child worker]\nWorker done.",
   "details": {"senderRole": "child"}, "timestamp": "2026-01-02T03:04:05Z"}
  ```

  `details.senderRole` (or `fromRole` / `role`) `"child"` — or a content
  prefix like `[agent-message from child` / `[subagent` — marks it as a
  **subagent reply**; anything else is an agent message. A relayed agent
  message can also arrive with `role: "user"` and a `[fleet] from:` content
  prefix; that prefix (and only it) is classified on plain user text.
- A finished background shell reports itself as:

  ```json
  {"role": "custom", "customType": "async_bash_completion", "display": true,
   "content": "Background build finished with exit code 0.",
   "timestamp": "2026-01-02T03:04:05Z"}
  ```

- A subagent's terminal notice (`rlm_child_terminal_notice`) is described
  above: in the snapshot history and as a live `message_end` event, with
  `details.childId`, `details.kind`, `details.sessionName` and
  `details.lastAssistantTextPreview`.

Unknown `customType` values render as a collapsed entry labelled with the
type, and `display: false` (plus a few hidden bookkeeping types) never shows
at all — so a newer daemon's new custom messages degrade gracefully.

## Lifecycle behaviour that matters to a client

- Closing the client socket only detaches: the session worker keeps running
  (that is how the terminal UI can exit and re-attach). Verified: after the
  probe disconnected, the session stayed `lifecycle: live`.
- Multiple clients can attach to the same session at once (the terminal UI and
  Prime Fleet coexist); `list` reports `attachedClients`.
- A session stopped with `kill` disappears from the live roster but its saved
  file remains; `create` with `sessionPath` brings it back with history.
- Idle workers are passivated by the daemon after a while (observed
  `idleEvictionMinutes` 90), so "offline" is a normal state, not an error.

## What the spike did NOT verify

- The private worker transport (direct socket link with length-prefixed
  frames, `get_direct_worker_transport`): the supervisor routes everything the
  spike needs; the TUI uses the direct link only as an optimization.
- Reconnect with a resume cursor was implemented (envelope support) but only
  exercised in unit tests, not live.
- Windowed snapshots and image elision (not requested by v1).
