# Side questions

Isolated daemon wire protocol and in-memory thread state for `/btw` side questions that never touch the main conversation.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `SideQuestion`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: `start_side_question` and `abort_side_question` wire routing, dedicated side daemon attachment, `side_question_event` handling (including same-session broadcasts observed on an attached main stream), in-memory thread/draft/visibility state, the lifetime of side-question run evidence, and strict isolation from the main transcript and disk persistence.
- Does not own: BTW mode entry/exit, inline card, inspector tab, and responsive layout switching → [Side questions UI](../ui/side-questions.md).
- Does not own: the session-work guards that consume run evidence → [Rebirth](sending.md#rebirth-requests) and [Continue](sending/continue.md).
- Does not own: `sideQuestionLayoutMode` persistence → [Persistence](persistence.md).
- Does not own: temporary BTW voice recording audio cleanup → [Voice](voice.md).

## 2. Model

### In-memory thread state

The view model holds all side-question state in memory only, keyed by `(sidebar row, session identity)` so a reborn bot never reuses a previous session's thread ([Identity](identity.md)):

| Field | Scope | Lifetime |
|---|---|---|
| Side-question turns (completed exchanges and active turn) | Sidebar row + session identity | In memory only |
| Side / panel draft | Sidebar row + session identity | In memory only; independent of main composer draft |
| Card visibility | Sidebar row + session identity | In memory only |
| Running state and active `sideQuestionId` | Sidebar row + session identity | In memory only |
| Stop-request error | Sidebar row + session identity | In memory only; latest failed stop request for the active run, cleared when the run settles, a stop succeeds, or the user clears the thread (`Clear`) |

### Wire messages

| Direction | Command / event | Key fields |
|---|---|---|
| Client → daemon | `start_side_question` | `activeSessionId`, client-generated `sideQuestionId`, raw `question`, `previousTurns` (completed exchanges only) |
| Client → daemon | `abort_side_question` | `activeSessionId`, `sideQuestionId` |
| Daemon → client | `side_question_event` | outer `activeSessionId`, nested `event.id`; cumulative update with status `running`, `complete`, `cancelled`, or `error` |

## 3. States and transitions

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Idle | Thread created or previous question finished | Accepts a new side question; preserves completed exchanges in memory | User submits a side question (→ Running) |
| Running | Client sends `start_side_question` over the dedicated side attachment | Streams cumulative `side_question_event` updates (`running`); blocks submitting another question on the same thread | Daemon emits `complete` (→ Complete / Idle), `cancelled` (→ Cancelled / Idle), `error` (→ Error / Idle), or stream drops (→ Error / Idle without replay) |
| Complete | `side_question_event` with `complete` | Appends completed exchange to `previousTurns` for future side questions in this thread | Next submission |
| Cancelled | `side_question_event` with `cancelled` after `abort_side_question` | Stops the active turn without adding an incomplete exchange to `previousTurns` | Next submission |
| Error | `side_question_event` with `error` or lost stream | Records failure on the side thread; never replays a lost request | Next submission |

## 4. Interactions and contracts

### Separate daemon attachment

- Side questions use a dedicated daemon attachment that stays open for `start_side_question`, `side_question_event`, and `abort_side_question`, independent of sidebar selection.
- The daemon broadcasts `side_question_event` to attached clients. On the attached main stream,
  the app independently records a `running` broadcast as side-question work on the attached
  session, scoped to live ID, run and durable store when known. A matching `running` broadcast
  can add a veto while the foreground attachment generation is still current, even if that route
  can no longer settle work. Without a valid route it only records work not already observed on
  a compatible route. If the echo identifies an existing record unambiguously, it refreshes the
  observation time and fills in a missing durable ID without changing the owner or ending its
  listener's coverage. Main-stream side-question frames must include string `question` and
  `answer` fields, which the daemon sends. A matching terminal from either stream settles both
  forms of evidence, but main-stream settlement requires a valid route. Broadcasts carry no
  worker instance, even for a local run's main-stream echo. That echo can retain a veto through
  a same-live-ID relaunch even when an instance-stamped local ACK marker can be retired. An
  inferred local instance is used only for list-based stop proof, not to split settlement of one
  run. This evidence is
  independent of the dedicated side stream, the local thread, and thread visibility, and never
  projects another client's thread into the side panel, transcript, or main working status.
- Run evidence outlives local failures. Clearing thread history, an abort error, or a dropped or
  closed dedicated stream never establishes that the daemon stopped the run: the evidence stays
  tied to its original session until a terminal `side_question_event` (even after the thread was
  hidden or an abort error was shown), a matching `session_closed` on a valid foreground route,
  or proof that the start was not admitted. A `session_closed` on a route already invalidated
  by a topology notice does not settle the run. With Rebirth off, Continue can stay gated until
  another matching settlement or an app restart. Only an explicit pre-dispatch failure or
  correlated definitive refusal retires the marker on a local failure; a generic transport
  failure leaves the run unknown. The sending
  guards use this evidence only for the original identity. A locally outstanding start remains a separate veto during handshake, attach and admission: a stopped
  predecessor does not prove the start cannot reach its successor. An ACK updates the local
  observation time. If the verified main attachment's live ID and instance did not change across
  the dedicated RPC, Fleet uses that instance as a hint, not per-run proof: a successor can ACK
  before the roster notices. Route matching requires the same live ID and run and, if both sides
  know the durable ID, the same store. An unbound admitted or unknown record can also be retired
  by a matching close or a qualifying fresh list that proves a stop or a different-live successor.
  Same-live idle or relaunch is not that proof. Replay does not restore missed BTW events;
  the daemon does not advertise an external run already active before attach.
  The guards share run observation and settlement. The Rebirth opt-in enables list-based retirement
  of these shared work markers.
  Work tracking never changes the ordinary Stop/Clear route or the dedicated stream's answer,
  status or history. The route keeps the original live ID until Clear or a local terminal
  outcome for the visible run. An already
  settled run cannot recreate guard work from stale dedicated running frames, but those frames
  still reach the ordinary side thread. A late dedicated terminal still settles the same run's
  unbound main-stream evidence, even after list proof already retired its local marker.
- When sidebar navigation leaves a committed root with a valid route and outstanding side-question
  evidence, the app keeps that subscription only to witness terminal events for those recorded
  runs or local starts. Returning to the row still uses a fresh full attachment. The held listener
  accepts only `complete`, `cancelled`, or `error` for the same live ID and a nonempty recorded
  run ID. Durable IDs from the frame, listener, and recorded run must not conflict. It settles only
  the captured local run or attached evidence still owned by that subscription: a newer
  subscription with a valid route takes ownership of the same run even when it learns a previously
  unknown durable ID. The listener does not discover runs, project conversation or side-thread
  content, or authorize a send. A terminal may remove a veto; normal send guards still apply.
  A route invalidated before navigation is not retained. On socket loss, the app processes frames
  already received before retiring the listener. It also detaches a held listener on route loss,
  when it no longer covers unresolved evidence, or when the app stops. Dropping the listener,
  an unqualified close on it, and an idle roster or empty snapshot never establish settlement.
  A terminal lost on all eligible streams cannot be recovered by reattaching.
- The dedicated attachment filters incoming updates by `activeSessionId` and nested `event.id`.
  It ignores attach snapshots and ordinary transcript events, but handles `session_closed` and
  `session_detached` on that socket independently of the main attachment.
- The daemon executes side questions without tools.

### Isolation and layout independence

- `running`, `complete`, `cancelled`, and `error` events update only the side thread — never the main transcript, main working status, or main turn diagnostics ([Diagnostics](diagnostics.md)).
- Switching sidebar rows or changing between inline and panel layouts neither moves side questions into the main transcript nor loses streamed updates for that session.
- Main composer drafts and side-question drafts are completely independent.

## 5. Edge cases and invariants

- **No persistence**: side-question turns, running state, drafts, and voice clips are never written to `state.json`, the main transcript, or the voice clip store ([Persistence](persistence.md), [Voice](voice.md)).
- **No cross-rebirth reuse**: keying by both sidebar row and session identity ensures a reborn bot starts with a fresh side thread ([Identity](identity.md)).
- **No replay on lost stream**: if the side attachment stream drops while a question is running, the turn fails without replaying `start_side_question`; the failure does not prove the daemon stopped the run, so the run evidence persists until a terminal event or proven stop (§4).
- **Single in-flight question per thread**: while a question is running on a thread, that thread cannot submit another question until it finishes or is cancelled.
- **No prefix and no tools**: `start_side_question` sends the raw `question` unmodified, and the daemon runs it without tools.
- **Failed stop keeps the run live**: a failed `abort_side_question` request does not end the run locally — the turn stays Running, later `side_question_event` updates still apply, Stop remains available, and the failure is shown as a stop-request error until the run settles or a later stop request succeeds.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Side questions UI](../ui/side-questions.md) — BTW mode toggle, inline card, inspector tab, and layout transitions.
- [Daemon client](daemon-client.md) — manages the dedicated side attachment and protocol transport.
- [Identity](identity.md) — session identity keying that prevents cross-rebirth thread reuse.
- [Voice](voice.md) — temporary-audio handling when recording into BTW mode.
- [Diagnostics](diagnostics.md) — confirms side questions never emit main turn latency records.
