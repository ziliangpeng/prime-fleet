# Daemon client

Discovers the Prime Agent daemon's local socket, manages connections, and handles session attach
and polite detach.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `AttachmentLifecycle`, `EventGate`, `SessionAttacher`, and `Daemon/` (`DaemonClient`, `DaemonDiscovery`, `ChildProcessRunner`) |

## 1. Purpose and boundaries

- Owns: daemon socket discovery and process-wide caching, connection recovery, session attachment
  lifecycle, root and child reconnect and event admission, the root's captured durable ID and single
  attach commit step, full-snapshot proof recording, attach retry backoff, polite detach on quit or
  attach failure, and protocol baseline guarantees.
- Does not own: `prime-agent` CLI path resolution → [platform](platform.md); prompt dispatch and
  send identity rules → [sending](sending.md); snapshot and event projection →
  [conversation-model](conversation-model.md); subagent child attach timing →
  [subagents](subagents.md).

## 2. Model

- `DaemonDiscovery` maintains a thread-safe, process-wide cache of the discovered Unix socket path,
  keyed by resolved CLI executable path ([platform](platform.md)).
- `DaemonClient` provides all wire operations for daemon-backed `FleetCore` services.
- `fleet-daemon-probe` performs uncached discovery through `DaemonDiscovery.socketPath()`.
- `AttachmentLifecycle` owns the subscription phase, local epoch, accepted binding, retry work and
  cursor generation history. The selected root and the viewed child have separate instances: looking
  at a child leaves the root attached. The view model runs daemon I/O and transcript, status and action
  effects from lifecycle decisions. Retained root side-question listeners are outside the active
  lifecycle and may settle only work they own.
- The snapshot assembler validates the wire stream; the lifecycle decides whether the assembled
  result still belongs to this attempt and may install. `EventGate` independently revokes guarded
  handoff at ingress under its lock, using the same cursor generation history rules without waiting
  for the main actor. It does not schedule retries or publish connection state.

## 3. States and transitions

| Phase | Entered when | Transitions |
|---|---|---|
| Detached | No online target, matching root close, or stop/quit | No target or binding. Stop keeps the root's last presentation; the child clears it. An online selection or wake can start a first attach. |
| Attaching | First attach starts, or a current wait starts a recovery attempt | Capture a new local epoch and the target. Recovery still shows the reconnecting banner. A current, accepted result begins install; a failed first attach enters Error, and a failed recovery goes back to Reconnect wait in the same mode. |
| Installing | An assembled result passes admission | Make the binding available for install effects without changing the prior presentation. Update the model and publish Attached, then start delivery in the same main-actor turn. |
| Attached | Install publishes the binding | Another selection or a forced retry supersedes the binding. A drop enters Reconnect wait; an unknown generation enters Replacement wait. |
| Error | First attach fails, or a result is rejected while a saved copy is displayed | Retain the target and reason without a binding. Retry on selection, explicit Retry, or an eligible roster tick. |
| Reconnect wait | A current stream drops or a recovery attempt fails | Retain the target and reason without a binding. Duplicate drops do not schedule another retry. An unknown generation can instead start Replacement wait. |
| Replacement wait | A current event names an unknown cursor generation | Remove the binding, then detach it and wait before starting a full attach. Ignore duplicate replacement signals and late drops. The child invalidates the old epoch immediately; the root keeps it until the next attempt. |

Callbacks match the target and local epoch, not just the attached presentation. The root can still
observe queued events during either wait, but no longer has a binding to settle side-question work.
Matching close invalidates a root wait without advancing the epoch or cancelling its task. For the
child, matching close uses normal teardown. A new selection invalidates old callbacks and retry work
before detaching the former binding.

## 4. Interactions and contracts

### Discovery and caching

- Discover the daemon's public local socket through `prime-agent status --json`.
- One discovery has a 10 s awake-monotonic deadline between resolving the executable and receiving
  complete output. Parsing at most 1 MiB of combined stdout and stderr is outside the deadline.
  The caller gets a timeout even if launch is still blocked; cleanup never holds up the caller or quit.
  This bounds each discovery, not a whole connection (socket recovery can discover twice).
- Launch with `posix_spawn`, null stdin, only standard descriptors passed to the child, and a reset
  signal mask and dispositions. A single owner queue exclusively launches, drains, signals and reaps
  this child, never the daemon or any process group. It checks `waitpid` before signalling and can
  never signal a reaped child. If an exit notification arrives before the child is waitable, the
  owner rechecks until it can reap. On abort, close the pipes, send TERM and send KILL after 1 s if the
  child remains. A late launch after timeout still follows this cleanup.
- Output is not complete until the child exits. At exit, drain the nonblocking pipes only until EOF
  or no bytes are available, even when a descendant still holds the pipes. Each reader has one
  closure path. More than 1 MiB of combined output is a bad report; launch or abnormal exit fails.
- On discovery timeout the roster retains last-good rows and reports daemon unreachability. An
  attach reports the error with Retry. See [OTLP metrics](diagnostics/otlp-metrics.md) for timing.
- All production app connections share `DaemonDiscovery`'s thread-safe, process-wide cache, keyed
  by resolved CLI executable path.
- Reuse a cached path only while its socket file exists.
- On connection failure, invalidate the cache and rediscover, then retry the connection at most
  once. The retry also runs when rediscovery reports the same path again: a daemon restart
  re-creates its fixed per-user socket, and the discovery round-trip is the restart window.
- Explicit socket paths bypass both the cache and the retry.
- `fleet-daemon-probe` bypasses the cache and uses `DaemonDiscovery.socketPath()`.

### Protocol baseline

- The wire protocol is documented in [Daemon protocol](../../docs/daemon-protocol.md).
- Verified behaviours the client must preserve:
  - Sends work when the session is idle, busy, or resumed from disk.
  - The session continues running after the client disconnects.
  - The app can attach alongside a terminal client.
- Genuine user message format (`role: user`) is owned by [sending](sending.md); event projection
  by [conversation-model](conversation-model.md) and
  [ui/conversation/transcript.md](../ui/conversation/transcript.md).

### Root attach and reconnect

- The root never sends a resume cursor: every root attach (selection, retry, reconnect, wake)
  requests a fresh full snapshot.
- Every root attach captures the row's durable session ID before the request, and the durable ID is
  never taken from the response.
- One shared commit step installs every accepted attach result in a single main-actor turn
  (model, cursor, connection state, retry counters, event delivery start). A stale result —
  superseded attach, changed target, conflicting known durable IDs, or cancellation — detaches once
  and is dropped. Wake reuses a same-target installed binding or waits for the whole owned first-attach
  task, including its post-attach work. Wake supersedes reconnect/replacement waits and in-flight
  recovery, and runs a new direct attach in the caller's task.
- If a saved copy is shown, an unproven result or a lower sequence under the same live ID,
  worker and generation is rejected before install. The result detaches once, starts no event
  delivery and binds no attachment or action. The view enters the attach error state.
- On reconnect the loaded transcript stays visible until the fresh snapshot arrives, and the new
  snapshot's header decides the working state.
- An empty full snapshot clears the view on every root reconnect, whatever caused the reconnect.

### Child reconnect

- On an ordinary stream drop or `daemon_closing`, the viewed child reconnects with its last applied
  cursor if it has one. It keeps the transcript and watermark on an empty replay only if the request
  actually sent a cursor, the snapshot and nonempty prior conversation match the viewed live ID, and
  the snapshot has no generation, an empty generation, or the generation sent with the cursor.
  Otherwise the snapshot replaces the view.
- An unknown generation uses the full-recovery path below, not cursor resume. Retries of that recovery
  also send no cursor.

### Event admission

One check runs before every other use of a `session_event` frame for an attached root or viewed child.
For the current live ID, keep at most the last four distinct generations committed by accepted
snapshots; the latest commit is current. Live frames never add to that history. A snapshot without a
generation or with an empty generation clears it. Changing the loaded root row clears root history;
previous generations are sent on a root request only if they belong to its exact live ID. The child
clears its history on teardown. An empty frame generation is metadata, not an absent generation.

| Frame | Admission |
|---|---|
| Other or missing live ID | Ignore |
| No generation on the frame, or no committed generation | Use the legacy model path |
| Current generation, sequence at or below the model's watermark for that generation | Ignore |
| Current generation, sequence above its watermark or no comparable sequence | Use; a sequence gap is normal |
| Generation of an earlier attachment retained for this live ID | Ignore outright (no watermark move, no side effects) |
| Unknown generation relative to a committed generation | Do not use; start one fresh full attach with no cursor, at once unless it repeats (below) |

- An unknown cursor generation means the worker was replaced, not that connectivity failed. Detach
  the current handle once, reset reconnect counters, and keep the transcript visible until the
  authoritative full snapshot arrives. Its generation and working state take over, and an empty
  full snapshot clears the view. Failure enters the normal reconnect backoff path.
- The first replacement attach for a live ID starts at once. Each further one is scheduled no earlier
  than the reconnect backoff delay after the previous scheduled start: the base delay, doubling up to
  the 30 s cap. One needed 30 s or more after the previous scheduled start counts as the first again.
  The schedule does not include the time the old connection takes to detach, so a slow detach can
  shorten one actual gap by up to that time. The old connection is detached before the wait, its late
  drop does not shorten the wait, and the transcript stays visible. The root and the viewed child
  count separately. Selecting another row or node attaches at once.
- Management frames (`session_closed`, `daemon_closing`, `heartbeats_changed`,
  `side_question_event`, `session_binding`, `session_replaced`/`resynced`/`attached`/`detached`)
  keep their own rules. Root binding and topology notices naming the current live ID revoke guarded
  handoff and side-question settlement, but keep the subscription and observation route. An unscoped
  topology or close notice revokes guarded handoff without revoking settlement or closing the view.

### Snapshot stream completeness

- Before a chunked attach snapshot is accepted, the assembler validates it against the stream
  metadata: a chunk index delivered more than once, an index run that is not the contiguous
  0-based sequence, or an advertised `chunkCount` that disagrees with the chunks delivered, fails
  the attach as a snapshot failure. The verdict is decided once, at the first end frame of the
  stream. A stream that fails these checks is never installed; the
  normal attach retry path re-requests a fresh full snapshot. Losses the checks cannot see (an
  indexed stream whose last chunk is lost with no advertised count, a chunk with no messages
  array, unindexed duplicates without a count) still pass; the full-snapshot proof records them
  as not proven.
- A stream that carries neither chunk indexes nor an advertised `chunkCount` (older daemons) has
  nothing to validate against and is accepted as before. Inline (non-chunked) snapshots are not
  affected.

### Full-snapshot proof

- The snapshot assembler records whether an attach snapshot is provably a complete full snapshot of
  the attached root session, decided only from raw wire facts — the request, the attach response,
  and the accepted stream frames up to the end frame — never from assembled display fields.
- Missing proof does not fail an ordinary attachment. Saved-copy admission, the
  [transcript cache](transcript-cache.md) and [guarded sending](sending.md) consult the proof.
  A chunk stream that fails validation fails the attach before a proof verdict exists (see Snapshot
  stream completeness).

### Attach retries after failure

- After a failed first attach, automatic retries (roster ticks) wait for the existing reconnect
  backoff, tracked by their own consecutive-failure counter; any attach success resets it.
- A manual **Retry**, selecting another row, or a new live ID retries at once. A roster-proven worker
  replacement forces a retry without waiting for the first-failure window. An online selection change
  resets the first-failure count; direct wake inherits it.
- The same rule covers the viewed child's attachment: roster-tick retries of a failed child attach
  wait on the same backoff with the child's own counter; the child view's **Retry**, selecting
  another node, or a new live ID attaches at once.
- A live drop counts once per attachment, however many signals report it (`daemon_closing`, socket
  close). The first reconnect waits the base delay; each consecutive failed reconnect doubles it up
  to the cap, and a successful attach resets it. The root and the viewed child count separately.

## 5. Edge cases and invariants

- `session_closed` ends a root or viewed-child attachment only when its live ID is the attached one;
  a close with another or no live ID is ignored.
- Never replay a command as part of socket recovery.
- On app quit, wait synchronously for a bounded, best-effort polite `detach` flush for the root and
  any viewed child before process exit.
- If attach fails after connecting, await a bounded, best-effort `detach` before closing the socket,
  in case the daemon registered the attachment.
- A polite detach outside app quit queues the command and waits at most 1 s for the reply. The handle
  disconnects even if the peer never drains an earlier write. Replacement waits for this detach;
  selecting another row or node does not, and app quit keeps its own bound.
- The reader and each write use their own duplicate of the connection's socket descriptor. Disconnect
  shuts the socket down and closes only the connection's own descriptor, so a late read or write ends
  on this socket and never reaches another connection.

## 6. Unshipped approved targets

None.

## 7. Related components

- [platform](platform.md) — resolves the `prime-agent` CLI path.
- [sending](sending.md) — dispatches `prompt` commands over `DaemonClient`.
- [conversation-model](conversation-model.md) — projects attach snapshots and live events.
- [subagents](subagents.md) — attaches a viewed child only while viewed and detaches on leaving.
- [OTLP metrics](diagnostics/otlp-metrics.md) — defines the content-free cumulative OTLP/HTTP RPC phase metrics recorded by `DaemonClient` and `DaemonDiscovery`.
