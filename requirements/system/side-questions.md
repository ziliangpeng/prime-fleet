# Side questions

Isolated daemon wire protocol and in-memory thread state for `/btw` side questions that never touch the main conversation.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `SideQuestion`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: `start_side_question` and `abort_side_question` wire routing, dedicated side daemon attachment, `side_question_event` handling, in-memory thread/draft/visibility state, and strict isolation from the main transcript and disk persistence.
- Does not own: BTW mode entry/exit, inline card, inspector tab, and responsive layout switching → [Side questions UI](../ui/side-questions.md).
- Does not own: `sideQuestionLayoutMode` persistence → [Persistence](persistence.md).
- Does not own: temporary BTW voice recording audio cleanup → [Voice](voice.md).
- Does not own: Agent Effort prefix exclusion rule → [Agent effort](agent-effort.md).

## 2. Model

### In-memory thread state

The view model holds all side-question state in memory only, keyed by `(sidebar row, session identity)` so a reborn bot never reuses a previous session's thread ([Identity](identity.md)):

| Field | Scope | Lifetime |
|---|---|---|
| Side-question turns (completed exchanges and active turn) | Sidebar row + session identity | In memory only |
| Side / panel draft | Sidebar row + session identity | In memory only; independent of main composer draft |
| Card visibility | Sidebar row + session identity | In memory only |
| Running state and active `sideQuestionId` | Sidebar row + session identity | In memory only |

### Wire messages

| Direction | Command / event | Key fields |
|---|---|---|
| Client → daemon | `start_side_question` | `activeSessionId`, client-generated `sideQuestionId`, raw `question` (no Agent Effort prefix), `previousTurns` (completed exchanges only) |
| Client → daemon | `abort_side_question` | `activeSessionId`, `sideQuestionId` |
| Daemon → client | `side_question_event` | `activeSessionId`, `sideQuestionId`, cumulative update with state `running`, `complete`, `cancelled`, or `error` |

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
- Clearing local thread history does not establish that a daemon run ended. For guards that need
  live-work evidence ([Sending](sending.md)), keep the run tied to its original session during
  abort and after an abort error; a terminal event retires it even if the thread is hidden.
- The attachment filters incoming events by both `activeSessionId` and `sideQuestionId`, and ignores the attach snapshot and all main session events.
- The daemon executes side questions without tools.

### Isolation and layout independence

- `running`, `complete`, `cancelled`, and `error` events update only the side thread — never the main transcript, main working status, or main turn diagnostics ([Diagnostics](diagnostics.md)).
- Switching sidebar rows or changing between inline and panel layouts neither moves side questions into the main transcript nor loses streamed updates for that session.
- Main composer drafts and side-question drafts are completely independent.

## 5. Edge cases and invariants

- **No persistence**: side-question turns, running state, drafts, and voice clips are never written to `state.json`, the main transcript, or the voice clip store ([Persistence](persistence.md), [Voice](voice.md)).
- **No cross-rebirth reuse**: keying by both sidebar row and session identity ensures a reborn bot starts with a fresh side thread ([Identity](identity.md)).
- **No replay on lost stream**: if the side attachment stream drops while a question is running, the turn fails without replaying `start_side_question`.
- **Single in-flight question per thread**: while a question is running on a thread, that thread cannot submit another question until it finishes or is cancelled.
- **No Agent Effort prefix and no tools**: `start_side_question` sends the raw `question` without an `[agent-effort: ...]` prefix ([Agent effort](agent-effort.md)), and the daemon runs it without tools.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Side questions UI](../ui/side-questions.md) — BTW mode toggle, inline card, inspector tab, and layout transitions.
- [Daemon client](daemon-client.md) — manages the dedicated side attachment and protocol transport.
- [Identity](identity.md) — session identity keying that prevents cross-rebirth thread reuse.
- [Voice](voice.md) — temporary-audio handling when recording into BTW mode.
- [Agent effort](agent-effort.md) — excludes side questions from effort prefixing and conversion writes.
- [Diagnostics](diagnostics.md) — confirms side questions never emit main turn latency records.
