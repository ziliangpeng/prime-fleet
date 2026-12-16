# Diagnostics

Headless, content-free diagnostics for production sends and app metrics. This page defines the local turn-latency trace; the [OTLP app metrics](diagnostics/otlp-metrics.md) subpage owns network export.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | [OTLP app metrics](diagnostics/otlp-metrics.md) |
| Code | `FleetCore`: `TurnLatencyTracer` |

## 1. Purpose and boundaries

- Owns: `TurnLatencyTracer` JSONL logging, file rotation, `ContinuousClock` span definitions, daemon user-echo attribution, `unobserved` fallback rules, and the strict content-free field allowlist.
- Does not own: main send dispatch and pending bubble lifecycle → [Sending](sending.md).
- Does not own: wire echo stripping for transcript display → [Conversation model](conversation-model.md).
- Does not own: runtime path resolution conventions → [Platform](platform.md).

## 2. Model

### Log destination and rotation

| Property | Value |
|---|---|
| Production log path | `~/Library/Logs/PrimeFleet/turn-latency.jsonl` (home resolved at runtime; [Platform](platform.md)) |
| Record format | One JSONL record per production send |
| Threading and reliability | Writes and rotation are serialized off the main actor and best-effort |
| Rotation cap | `5 MB` cap keeping two files: the active log and its `.1` predecessor |
| Test and demo behavior | Tests can inject a log URL or sink; demo mode does not log |

### Allowed trace fields

| Category | Allowed fields | Notes |
|---|---|---|
| Identifiers & labels | Generated trace IDs, fixed event/mode/outcome labels, flags | Never session names or keys |
| Timings | `ContinuousClock` spans: send-to-pending, offline wake, acceptance, first socket event, first projected non-empty reasoning and text, completion | Missing spans are omitted; projection spans measure model publishing to the UI, not screen paint |
| Counts & tier | Tool/coalescer counts, selected `agent_effort` tier | — |
| Optional `sessionId` | Durable session UUID | Omitted when unknown; included only when the sidebar row has a durable UUID distinct from its bot-name fallback — never a session or bot display name |
| Optional `model` | `provider/id` when both are known, else bare `id` | Omitted when unknown |
| Optional `thinkingLevel` | Effective thinking level at send time (for example `low`, `medium`, `high`, `off`) | Omitted when unknown |

## 3. States and transitions

| Trace state | Entered when | Does | Leaves when |
|---|---|---|---|
| Pending echo | Local production send starts | Records send-to-pending, optional offline wake, and acceptance spans; awaits matching daemon user echo | Matching user echo arrives (→ Observed); attachment missing/lost or `agent_end` fallback triggers (→ Unobserved) |
| Observed | Daemon user echo matches the local send | Records first socket event, first projected non-empty reasoning and text, and completion spans | Turn completes and JSONL record is written |
| Unobserved | Send has no attachment, attachment is lost, or `agent_end` fires for an eligible send with no attributable echo | Writes JSONL record with outcome `unobserved` and omits response timings and missing spans | Terminal |

## 4. Interactions and contracts

### User-echo matching

- Live traces match the daemon's user echo — including echoes filtered out of the normal transcript — against local sends, comparing against the wire echo ([Conversation model](conversation-model.md)).
- For equal text, `steer` takes priority over `follow-up`, in send order within each mode.
- Because the daemon supplies no client turn ID, concurrent clients sending identical text can make attribution ambiguous.

### Busy-run and `unobserved` fallback rules

- A busy `follow-up` normally waits for the previous agent run to end; a `steer` can enter that run.
- A busy send is not considered delivered solely because the previous run ended.
- At `agent_end`, an eligible send with no attributable echo is recorded as `unobserved` without response timings.
- After a traced turn has completed in that run, this `unobserved` fallback for a busy `steer` requires a later `turn_start` followed by `turn_end`; a bare speculative `turn_start` leaves it open for the next run.
- A send without an attachment or whose attachment is lost is also recorded as `unobserved`, with missing spans omitted.

## 5. Edge cases and invariants

- **Headless**: turn latency tracing adds no UI controls.
- **Strict content-free invariant**: trace records must never include conversation or reasoning content, tool arguments or output, session names or keys, file paths, or credentials.
- **No abort fields**: no abort control is implemented for main sends, so optional abort-click and visual-stop fields are omitted.
- **No demo logging**: demo mode never writes latency records.
- **Side-question exclusion**: side questions never emit or affect main turn diagnostics ([Side questions](side-questions.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Sending](sending.md) — initiates local sends traced by `TurnLatencyTracer`.
- [Conversation model](conversation-model.md) — supplies wire echo matching and projection publish points.
- [Side questions](side-questions.md) — isolated from main turn diagnostics.
- [Platform](platform.md) — runtime home-directory path resolution and demo mode.
- [Invariants](../invariants.md) — indexes the content-free diagnostic invariant.
