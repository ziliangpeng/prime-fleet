# Conversation model

Projects daemon attach snapshots and live session events into transcript items, reconciles
pending bubbles, and anchors subagent spawn lines.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `Conversation`, `FrameCoalescer` |

## 1. Purpose and boundaries

- Owns: snapshot and live-event projection into transcript items, pending-bubble reconciliation,
  subagent spawn line data sources, transcript replacement classes and row identity across a
  replacement, plus live terminal episode evidence for Continue.
- Does not own: daemon attach/reconnect lifecycle → [daemon-client](daemon-client.md); prompt wire
  dispatch and send-ID tracking → [sending](sending.md); transcript bubble and spawn line rendering →
  [ui/conversation/transcript.md](../ui/conversation/transcript.md); latency trace echo comparison →
  [diagnostics](diagnostics.md).

## 2. Model

Inputs:
- Daemon attach snapshot and live session events (`DaemonClient`).
- Pending local sends (bubble ID, clean text).
- Subagent tree status model ([subagents](subagents.md)).

Outputs:
- Ordered transcript items for the viewed conversation.
- Assistant text segments set `isFinal` only on the assistant’s own `message_end` or a history
  load, independently of `isStreaming`. `isElided` marks segments shortened for streaming display.
- At most one latest settled failure eligible for [Continue](sending/continue.md).
- At most one spawn line item per child (`rlmChildId`) in a parent conversation.

## 3. States and transitions

| Continue evidence | Transition |
|---|---|
| Tracking a run | Observe `agent_start` then `turn_start` after attach. A tool turn can close and another turn can open in the same run. An admitted user echo can follow the start of its own run without discarding that run. |
| Completed attempt | Observe terminal `turn_end.message` and `agent_end.messages` in order for that run. The last assistant result in each must agree for the attempt to qualify. |
| Retrying | `auto_retry_start` after a tracked failure replaces that attempt’s candidacy. A complete new run must precede the next retry boundary. A previous failure of a different status does not disqualify the new attempt. |
| Settled episode | `auto_retry_end` follows the latest completed run, with no outstanding retry start, `success: false`, nonnegative integer `attempt`, and nonblank `finalError`. Without a witnessed start, only attempt zero is accepted; witnessed Quick and Backup retry counters need not match. |

## 4. Interactions and contracts

### Pending reconciliation

- Pending bubbles reconcile against the sent text exactly as written. A send whose prompt has not
  gone out on the wire does not reconcile against a snapshot copy of its text — that copy is an
  earlier one (history), not this send's echo; reconciliation resumes once the prompt is dispatched.

- Guarded bubbles do not reconcile while preparing. Their boundary is sampled before enqueue:
  monotonic receipt time and wall time in milliseconds. Match an exact projected user row, not a
  frame, by text and effort; require a timestamp at or after that boundary, plus receipt after the
  boundary for live rows. Without a timestamp only a qualifying live row counts. A start/end pair
  projects one row. One row clears one matching bubble, oldest first, and used rows are remembered
  for that durable ID while guarded bubbles remain, including across snapshot replacement.
- The roster heuristic for detached rows cannot clear a guarded bubble. Slash commands return to
  the ordinary reconciliation path after acceptance. Another client's identical text arriving
  after the boundary cannot be distinguished; that can affect the bubble, never prompt dispatch.

### Timing in loaded history

- A saved `toolResult` can supply measured kernel elapsed time only with a nonempty
  `toolCallId`, exact `toolName: python_repl`, Boolean `details.kernelRestarted`, and
  `details.status` of `ok`, `error`, or `aborted`. If the result pairs by ID with a saved
  call, that call's original name must also be exactly `python_repl`. An unpaired
  result can supply a measurement only for its own row.
- Read `details.durationMs` as an integral JSON number from 0 through 86,400,000 ms,
  inclusive, and convert it to seconds. Zero is measured time. The 24-hour limit is
  a display guard, not a daemon timeout. Invalid or missing measurements leave the
  time unknown. Do not subtract message timestamps or infer time from text or other tools.
- After attach, accepted execution events and results can update running state and output
  without deriving time from timestamps on snapshot-origin rows. A later qualifying
  `toolResult` can fill a missing measurement on such a row but cannot replace one
  already recorded. This does not change the calculation for live-created rows.
- Loaded thinking rows have no duration. A real assistant end time from the daemon is
  required: neither later message dates nor measured kernel time identify that end.
  The current history projection does not infer it.

### Timing in live tool execution

- A live tool row's execution start comes from its own `tool_execution_start` event:
  the event's `timestamp` when present, else the delivering frame's `meta.emittedAt`,
  else the frame's arrival time at the model. The assistant message start is never a
  tool start: a live tool row without its own execution start stays untimed.
- The execution end is the `tool_execution_end` event's `timestamp` or the tool result
  message's `timestamp`, else the delivering frame's `meta.emittedAt`. An unknown end
  leaves the duration unknown.
- The duration is the difference between the row's execution start and end, recorded
  once: the first end wins, and later duplicate ends or results do not extend it.
  Non-positive differences are ignored.
- Parallel tool batches may mint results only after the whole batch finishes, so a
  tool's wall time can include waiting for its siblings. This imprecision is accepted;
  no queueing is modeled.
- Snapshot-origin rows follow the loaded-history rules above and never take execution
  starts or ends from live timestamps.

### Continue failure evidence

- Use ordered root events from the verified live [attachment](identity.md#continue-attachment-identity), not attach snapshots, history, replay, or the rendered error rows. The terminal assistant messages must have `stopReason: error` and a single unambiguous numeric HTTP `429` or `502` in `provider_stream_failure` diagnostic `details.status`. Do not infer status from other diagnostics, error text, RPC errors, or `message_end`. Normal error projection stays unchanged.
- Discard the episode on a known root Stop, abort, retry cancellation, newer independent main work, compaction, or inconsistent boundaries. Retry success, a missing or ambiguous terminal retry end, or a final attempt that does not qualify cannot reuse an earlier failure. BTW events are not main run evidence.
- Follow strict live cursor order, independently of display projection. Old duplicate frames do not re-arm a failure. Conflicting or invalid proof fails closed. Sequence gaps alone are not evidence of loss: either the daemon or the app may coalesce message deltas without dropping run, retry or Stop boundaries.

### Transcript replacement

A replacement snapshot installed over an already-loaded transcript is classified against the
current projected items:

| Class | Meaning | Install |
|---|---|---|
| Identical | Item arrays are equal | New model state (cursor, working flag, records); the published items revision stays |
| Append | Old items are an exact prefix of the new ones | New model state; revision +1 |
| Diverged | Anything else | New model state; revision +1, then the provable-row check |

- Provable-row check: an item id shared by both lists provably names the same row only when kind and
  evidence match — the tool call ids of an activity group, the child id of a spawn line, or the
  timestamp and text of a message — and that evidence occurs exactly once in both lists.
- A diverged replacement with any unprovable shared id raises the transcript epoch; row identity
  combines the session, the epoch and the item id, so views rebuild rows instead of moving expanded
  state to another row, and row state never crosses a session boundary even when item ids collide.
- A replacement over a never-published transcript always raises the revision, even for an empty
  result; epoch and revision never affect model equality.

### Subagent spawn line sources

- A parent conversation includes one spawn line per child (`rlmChildId`), with no live duration.
- Live `rlm_child_update` session events add the spawn line at the end of the conversation (this
  event never appears in the attach snapshot).
- For finished children, the parent's `rlm_child_terminal_notice` message anchors the spawn line in
  the history.
- A line resolves only to a direct child of its own parent conversation's tree node, matched by
  `rlmChildId` (unique per parent); its status comes from that node in the subagent tree model
  (single source of truth; [subagents](subagents.md)). With no such child, the line has no status.
- Visual format (`⑂ name · status · Open ›`) and click behaviour are owned by
  [ui/conversation/transcript.md](../ui/conversation/transcript.md).

## 5. Edge cases and invariants

- Spawn lines never duplicate for the same `rlmChildId` within one parent conversation.

## 6. Unshipped approved targets

None.

## 7. Related components

- [daemon-client](daemon-client.md) — supplies attach snapshots and live event streams.
- [sending](sending.md) — creates pending sends that reconcile here.
- [subagents](subagents.md) — supplies the single-source status for spawn lines.
- [diagnostics](diagnostics.md) — compares turn latency against the wire echo.
- [ui/conversation/transcript.md](../ui/conversation/transcript.md) — renders projected items and spawn lines.
- [Activity trace](../ui/conversation/activity-trace.md) — displays row times and collapsed summaries.
