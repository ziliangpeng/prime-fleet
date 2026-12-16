# Diagnostics

Headless, content-free diagnostics that record turn-latency spans for production sends (local JSONL) and daemon client RPC phase metrics and sidebar inventory (opt-in OTLP/HTTP protobuf) without adding UI controls.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `TurnLatencyTracer`, `Daemon/DaemonRPCMetrics`, `Daemon/OTLPMetricsEncoder`, `Daemon/OTLPMetricsExporter`, `SidebarInventory`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: `TurnLatencyTracer` JSONL logging and rotation, `ContinuousClock` span definitions, daemon user-echo attribution, `unobserved` fallback rules, `DaemonRPCMetrics` cumulative explicit-bucket histogram aggregation and sidebar inventory sampling, OTLP/HTTP protobuf encoding and `ExportMetricsServiceResponse` partial-success decoding, loopback endpoint opt-in configuration, backpressure/retry/lifecycle policy, and strict content-free field allowlists.
- Does not own: main send dispatch and pending bubble lifecycle → [Sending](sending.md).
- Does not own: daemon socket discovery, caching, and connection recovery → [Daemon client](daemon-client.md).
- Does not own: wire echo stripping for transcript display → [Conversation model](conversation-model.md).
- Does not own: runtime path resolution conventions → [Platform](platform.md).

## 2. Model

### Diagnostic pipelines

| Property | Turn latency (`TurnLatencyTracer`) | App metrics (`DaemonRPCMetrics`) |
|---|---|---|
| Destination | `~/Library/Logs/PrimeFleet/turn-latency.jsonl` (home resolved at runtime; [Platform](platform.md)) | Opt-in OTLP/HTTP binary protobuf push (`POST`, `Content-Type: application/x-protobuf`) to the URL in `UserDefaults` key `otlpMetricsEndpoint` |
| Default state | Active in production app | **Off by default**: absent, empty, or invalid setting creates no metrics recorder, exporter, timer, HTTP session, or telemetry network calls |
| Endpoint allowlist | Local file | Loopback `http` only (`127.0.0.1`, `[::1]`, or `localhost`, normalized to `127.0.0.1` before connecting). A custom path is allowed; user info, query, and fragment are not |
| Format & aggregation | One JSONL record per production send; `5 MB` cap keeping active + `.1` | Cumulative explicit-bucket histograms and the latest sidebar gauge sample held in memory (zero third-party dependencies); no local metrics file |
| Threading and reliability | Serialized off the main actor on a utility queue; best-effort | Lock-only in-memory recording (zero I/O); periodic export on a utility queue; never blocks UI or adds daemon RPCs |
| Test, demo, and probe behavior | Tests inject a log URL or sink; demo mode does not log | Default `nil` in `DaemonClient`/`DaemonDiscovery`; tests inject an in-memory aggregator or stub transport; demo mode and `fleet-daemon-probe` never export |

### Daemon RPC OTLP schema

| Component | Name / Attributes | Notes |
|---|---|---|
| Resource | `service.name="primefleet"`, optional `service.version` (`CFBundleShortVersionString` when bundled as `local.prime-fleet`) | No `service.instance.id`, host, user, socket path, or `server.address` |
| Scope | `primefleet.daemon_client` (no version) | — |
| Metric 1 (`rpc` phase) | `rpc.client.call.duration` (unit `s`, cumulative explicit-bucket histogram); attributes: `rpc.system.name="prime_agent_daemon"`, `rpc.method` (wire `Operation` raw value), `error.type` (only when `outcome != ok`) | Follows OTel RPC metrics semantic conventions; `error.type` omitted on success |
| Metric 2 (non-RPC phases) | `primefleet.daemon.client.phase.duration` (unit `s`, cumulative explicit-bucket histogram); attributes: `primefleet.daemon.phase` (`discovery`, `socket_connect`, `hello_handshake`, `attach_snapshot`), `primefleet.daemon.operation` (`discover`, `connect`, `attach`), `error.type` (only when `outcome != ok`) | Discovery cache hits emit no `discovery` measurement |
| Explicit bucket bounds (`s`) | `[0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60]` | Upper-inclusive buckets (`19` counts for `18` bounds), plus `count` and `sum`; no `min`/`max`/exemplars |
| Finite label enums | `Operation` (21 values: `discover`, `connect`, and every `DaemonCommand` wire type); `Phase` (5 values); `Outcome` (13 values: `ok`, `timeout`, `connection_closed`, `write_failed`, `connect_failed`, `protocol_error`, `daemon_refusal`, `snapshot_failed`, `cancelled`, `cli_not_found`, `cli_failed`, `no_daemon`, `bad_report`) | Closed enums bound series cardinality by construction |

### Sidebar inventory OTLP schema

| Component | Name / Attributes | Notes |
|---|---|---|
| Resource | Same as daemon RPC metrics | Same `ResourceMetrics`; no new resource labels |
| Scope | `primefleet.sidebar` (no version) | Independent of `primefleet.daemon_client` |
| Metric | `primefleet.sidebar.rows` (integer gauge, unit `{row}`) | No cumulative start time or temporality |
| Attributes | `category`: `bots`, `sessions`, `long_running`, `cron`; `measure`: `total`, `visible`, `online`, `running`, `unread` | 20 points per successful sample, including genuine zeros; no per-row attributes |

### Allowed trace fields (`TurnLatencyTracer`)

| Category | Allowed fields | Notes |
|---|---|---|
| Identifiers & labels | Generated trace IDs, fixed event/mode/outcome labels, flags | Never session names or keys |
| Timings | `ContinuousClock` spans: send-to-pending, offline wake, acceptance, first socket event, first projected non-empty reasoning and text, completion | Missing spans are omitted; projection spans measure model publishing to the UI, not screen paint |
| Counts & tier | Tool/coalescer counts, selected `agent_effort` tier | — |
| Optional `sessionId` | Durable session UUID | Omitted when unknown; included only when the sidebar row has a durable UUID distinct from its bot-name fallback — never a session or bot display name |
| Optional `model` | `provider/id` when both are known, else bare `id` | Omitted when unknown |
| Optional `thinkingLevel` | Effective thinking level at send time (for example `low`, `medium`, `high`, `off`) | Omitted when unknown |

## 3. States and transitions

### Turn latency trace states

| Trace state | Entered when | Does | Leaves when |
|---|---|---|---|
| Pending echo | Local production send starts | Records send-to-pending, optional offline wake, and acceptance spans; awaits matching daemon user echo | Matching user echo arrives (→ Observed); attachment missing/lost or `agent_end` fallback triggers (→ Unobserved) |
| Observed | Daemon user echo matches the local send | Records first socket event, first projected non-empty reasoning and text, and completion spans | Turn completes and JSONL record is written |
| Unobserved | Send has no attachment, attachment is lost, or `agent_end` fires for an eligible send with no attributable echo | Writes JSONL record with outcome `unobserved` and omits response timings and missing spans | Terminal |

### OTLP metrics export lifecycle

| Exporter state | Entered when | Does | Leaves when |
|---|---|---|---|
| Off | `otlpMetricsEndpoint` absent/invalid, or demo mode | Allocates no exporter, timer, or HTTP session | Process restart with valid loopback endpoint |
| Idle (running) | `FleetViewModel.start()` with valid endpoint | Exports a snapshot every `60 s` (`10 s` total HTTP deadline) when there are histograms or a fresh sidebar gauge | Export starts (→ In-flight), retryable error/throttle (→ Backoff), or app stops/quits |
| In-flight | Periodic tick or quit flush begins POST | Single active request; overlapping ticks are skipped without queuing | Response or transport error completes |
| Backoff | OTLP/HTTP retryable status (`429`, `502`, `503`, `504`) with `Retry-After` or repeated consecutive retryable/transport failures | Skips ticks until `Retry-After` / capped exponential backoff window elapses | Cooldown passes; next `2xx` resets failure count |
| Quit flush | `FleetViewModel.stopBlocking()` after polite `detach` | Stops periodic timer; sends one bounded best-effort final export (or waits for in-flight) within the explicit `0.25 s` quit flush bound | Bound expires or export finishes |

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

### OTLP transport, partial success, retries, and restart semantics

- **Transport hygiene**: ephemeral `URLSession` with cookies disabled, cache disabled, credential storage disabled, all HTTP/HTTPS/SOCKS/PAC/WPAD proxies explicitly disabled in `connectionProxyDictionary`, `waitsForConnectivity = false`, and a delegate that refuses HTTP redirects and authentication challenges. The deadline covers the entire request even if response bytes keep arriving. Only success bodies are read, streamed into an application buffer of at most `64 KiB`; an oversized success body is canceled and counted as malformed. No App Transport Security exception is added.
- **Partial success**: HTTP `2xx` responses with an `application/x-protobuf` (or unlabelled) non-empty body are decoded as `ExportMetricsServiceResponse`. A `partial_success` with `rejected_data_points > 0` or non-empty `error_message` is counted as a partial success and **never retried**. The warning text is neither retained nor logged, and peer-supplied rejection counts are not summed across exports. Empty `2xx` bodies count as full success; malformed `2xx` bodies are recorded without retrying.
- **No request replay; fresh snapshots and backpressure**: rejected requests are dropped immediately and never replayed or queued. At most one request is in flight. OTLP/HTTP retryable statuses (`429`, `502`, `503`, `504`) honor RFC 9110 `Retry-After` (delta-seconds or HTTP-date, capped at `3600 s`) and apply capped exponential backoff across consecutive retryable/transport failures before the next fresh periodic snapshot. Convert HTTP-date to a delay once when received; measure and enforce the cooldown with a monotonic clock, including at quit, so wall-clock changes neither shorten nor extend it. Non-retryable `3xx`/`4xx`/`5xx` responses (including `400`, `408`, `413`, `415`, `500`) are never retried; future periodic ticks build a new snapshot, advancing histogram timestamps but preserving the sidebar observation time.
- **Restart and timestamp monotonicity**: each process starts with zeroed histograms and a fixed `start_time_unix_nano` captured at aggregator init. Within a process, `time_unix_nano` is clamped so `time_unix_nano >= start_time_unix_nano` and monotonically non-decreasing across exports even if the wall clock steps backward. Relaunching the app produces a new `start_time_unix_nano` and zero-based counts for standard cumulative reset handling.

### Sidebar inventory observation

- Counts follow the [shipped roster](roster.md) and [sidebar switcher and row indicators](../ui/sidebar.md) after applying a successful roster, including local wake and provisional rows and the selected attachment state. `visible` counts every displayed row once per tab (Pinned, Recent, and the Sessions section of Bots). A session shown in Bots still counts in Sessions: both presentations contribute to their respective tab's counts. `online` counts only the online roots among those rows; `running` and `unread` count the green and yellow row tints respectively, so running takes precedence over unread. A running descendant can make an offline root's row green.
- `total` adds retained records known to the app, not an all-time count. In addition to the visible rows in a bot tab, count retired bot entries classified by their current persisted labels, once per name, with active records taking precedence and no extra rows for former names or session IDs. For Sessions, add root records in the daemon roster with archived lifecycle and locally archived keys, including orphans. Deduplicate archived identities using unambiguous active-to-durable pairs from that roster, never names. Exclude archive candidates represented by a visible Sessions row or a current active bot root. Former bot roots still count as Sessions if the app knows about them; a retired bot record and its root are distinct entities. Do not sum the tabs into a grand total.
- Only when export is configured: sample immediately after the first accepted successful roster application, then after the first successful application at least one export interval later, using a monotonic clock. A failed refresh (including last-good fallback) does not count as a new observation. Sampling uses the existing roster updates and adds no timers, daemon calls, transcript scans, or disk I/O.
- Each export uses the latest immutable batch and its original wall-clock observation time. No batch exists before the first successful observation. At age `180 s` or later, omit the entire gauge and continue exporting RPC histograms normally. Missing or expired data is unavailable, not zero. Repeating a recent sample in the existing export request does not renew its timestamp.

## 5. Edge cases and invariants

- **Headless**: diagnostics add no UI controls and never block UI interaction.
- **Strict content-free invariant**: trace records must never include conversation or reasoning content, tool arguments or output, session names or keys, file paths, or credentials. `DaemonRPCMetrics` OTLP payloads additionally exclude all IDs, UUIDs, request IDs, client IDs, `service.instance.id`, `server.address`, payloads, paths, and free-text error descriptions.
- **No extra daemon traffic**: `DaemonRPCMetrics` measures only existing client calls and never initiates daemon RPCs of its own.
- **No abort fields**: no abort control is implemented for main sends, so optional abort-click and visual-stop fields are omitted.
- **No demo or probe mixing**: demo mode never writes diagnostic records or exports OTLP metrics, and `fleet-daemon-probe` never exports metrics.
- **Side-question exclusion**: side questions never emit or affect main turn diagnostics ([Side questions](side-questions.md)); their wire RPCs are still measured at the transport layer by `DaemonRPCMetrics`.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Daemon client](daemon-client.md) — invokes `DaemonRPCMetrics` across discovery, connect, RPC, and attach-snapshot phases.
- [Sending](sending.md) — initiates local sends traced by `TurnLatencyTracer`.
- [Conversation model](conversation-model.md) — supplies wire echo matching and projection publish points.
- [Side questions](side-questions.md) — isolated from main turn diagnostics.
- [Platform](platform.md) — runtime home-directory path resolution, zero-dependency package rule, and demo mode.
- [Invariants](../invariants.md) — indexes the content-free diagnostic invariant.
