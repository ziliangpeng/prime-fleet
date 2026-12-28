# OTLP app metrics

Opt-in export of daemon RPC latency, root conversation timing, and aggregate sidebar inventory to a loopback collector.

| | |
|---|---|
| Parent | [Diagnostics](../diagnostics.md) |
| Subpages | None |
| Code | `FleetCore`: `Daemon/DaemonRPCMetrics`, `Daemon/OTLPMetricsEncoder`, `Daemon/OTLPMetricsExporter`, `ConversationTiming`, `SidebarInventory`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: OTLP/HTTP protobuf, daemon RPC and lifecycle phase histograms, root conversation timing, sidebar inventory sampling, endpoint configuration, export lifecycle, retry handling, and allowed metrics fields.
- Does not own: local turn-latency logging → [Diagnostics](../diagnostics.md); daemon discovery and connection recovery → [Daemon client](../daemon-client.md).

## 2. Model

| Property | Value |
|---|---|
| Destination | Opt-in OTLP/HTTP binary protobuf push (`POST`, `Content-Type: application/x-protobuf`) to the URL in `UserDefaults` key `otlpMetricsEndpoint` |
| Default state | **Off by default**: absent, empty, or invalid setting creates no metrics recorder, exporter, timer, HTTP session, or telemetry network calls |
| Endpoint allowlist | Loopback `http` only (`127.0.0.1`, `[::1]`, or `localhost`; only `localhost` is normalized to the IPv4 address). A custom path is allowed; user info, query, and fragment are not |
| Format & aggregation | Cumulative explicit-bucket histograms, a cumulative monotonic sum, and the latest sidebar gauge sample held in memory; no local metrics file |
| Threading and reliability | Lock-only in-memory recording (zero I/O); periodic export on a utility queue |
| Test, demo, and probe behavior | Default `nil` in `DaemonClient`/`DaemonDiscovery`; tests inject an in-memory aggregator or stub transport; demo mode and `fleet-daemon-probe` never export |

### Daemon RPC OTLP schema

| Component | Name / Attributes | Notes |
|---|---|---|
| Resource | `service.name="primefleet"`, optional `service.version` (`CFBundleShortVersionString` when running in the bundled app defined by [Platform](../platform.md)) | No `service.instance.id`, host, user, socket path, or `server.address` |
| Scope | `primefleet.daemon_client` (no version) | — |
| Metric 1 (`rpc` phase) | `rpc.client.call.duration` (unit `s`, cumulative explicit-bucket histogram); attributes: `rpc.system.name="prime_agent_daemon"`, `rpc.method` (wire `Operation` raw value), `error.type` (only when `outcome != ok`) | Follows OTel RPC metrics semantic conventions; `error.type` omitted on success |
| Metric 2 (non-RPC phases) | `primefleet.daemon.client.phase.duration` (unit `s`, cumulative explicit-bucket histogram); attributes: `primefleet.daemon.phase` (`discovery`, `socket_connect`, `hello_handshake`, `attach_snapshot`), `primefleet.daemon.operation` (`discover`, `connect`, `attach`), `error.type` (only when `outcome != ok`) | Discovery cache hits emit no `discovery` measurement |
| Explicit bucket bounds (`s`) | `[0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60]` | Upper-inclusive buckets (`19` counts for `18` bounds), plus `count` and `sum`; no `min`/`max`/exemplars |
| Finite label enums | `Operation` (21 values: `discover`, `connect`, and every `DaemonCommand` wire type); `Phase` (5 values); `Outcome` (13 values: `ok`, `timeout`, `connection_closed`, `write_failed`, `connect_failed`, `protocol_error`, `daemon_refusal`, `snapshot_failed`, `cancelled`, `cli_not_found`, `cli_failed`, `no_daemon`, `bad_report`) | Closed enums bound series cardinality by construction |

### Root conversation timing OTLP schema

| Component | Name / Attributes | Notes |
|---|---|---|
| Resource | Same as daemon RPC metrics | Same `ResourceMetrics`; no new resource labels |
| Scope | `primefleet.conversation` (no version) | Separate from app-wide daemon phases |
| Attach duration | `primefleet.attach.phase.duration` (histogram, `s`): `primefleet.attach.phase`, `primefleet.attach.trigger`, `primefleet.connect.round` (connect phases only), `error.type` (non-`ok` only) | Same cumulative explicit bounds as daemon RPC metrics |
| Selection duration | `primefleet.selection.phase.duration` (histogram, `s`): `primefleet.selection.phase`, `primefleet.selection.start`, `primefleet.selection.source`, `primefleet.selection.result` (totals only, if known), `error.type` (non-`ok` only) | Same cumulative explicit bounds as daemon RPC metrics |
| Slow attempts | `primefleet.attach.slow` (cumulative monotonic integer sum, `{attempt}`): `primefleet.attach.phase`, `primefleet.attach.trigger` | No zero series, round, or error labels |

Phase values are defined by the timing boundaries below. Other label values are closed:

- `primefleet.attach.trigger`: `selection`, `user_retry`, `roster`, `reconnect`, `wake`.
- `primefleet.connect.round`: `first`, `second`.
- `primefleet.selection.source`: `memory` if a saved copy was published at selection, `none` otherwise.
- `primefleet.selection.start`: `launch`, `online`, `offline`. `launch` takes precedence for the first selection.
- `primefleet.selection.result`: `transcript`, `empty`, `offline_idle`.
- `error.type`: the same finite non-`ok` values as daemon RPC metrics.

The attach duration histogram has at most 975 series (9 ordinary phases and 3 connect phases with 2 rounds each, times 5 triggers and 13 outcomes). Each conversation metric can export on its own, without RPC or sidebar data.

### Sidebar inventory OTLP schema

| Component | Name / Attributes | Notes |
|---|---|---|
| Resource | Same as daemon RPC metrics | Same `ResourceMetrics`; no new resource labels |
| Scope | `primefleet.sidebar` (no version) | Independent of `primefleet.daemon_client` |
| Metric | `primefleet.sidebar.rows` (integer gauge, unit `{row}`) | No cumulative start time or temporality |
| Attributes | `category`: `bots`, `sessions`, `long_running`, `cron`; `measure`: `total`, `visible`, `online`, `running`, `unread` | 20 points per successful sample, including genuine zeros; no per-row attributes |

## 3. States and transitions

| Exporter state | Entered when | Does | Leaves when |
|---|---|---|---|
| Off | `otlpMetricsEndpoint` absent/invalid, or demo mode | Allocates no exporter, timer, or HTTP session | Process restart with valid loopback endpoint |
| Idle (running) | `FleetViewModel.start()` with valid endpoint | Exports a snapshot every `60 s` (`10 s` total HTTP deadline) when there are histograms, slow attempt counts, or a fresh sidebar gauge | Export starts (→ In-flight), retryable error/throttle (→ Backoff), or app stops/quits |
| In-flight | Periodic tick or quit flush begins POST | Single active request; overlapping ticks are skipped without queuing | Response or transport error completes |
| Backoff | OTLP/HTTP retryable status (`429`, `502`, `503`, `504`) with `Retry-After` or repeated consecutive retryable/transport failures | Skips ticks until `Retry-After` / capped exponential backoff window elapses | Cooldown passes; next `2xx` resets failure count |
| Stopped | Periodic timer is stopped | Invalidates its generation; queued ticks from that generation cannot start requests, even if the timer is restarted | Restart or quit |
| Quit flush | `FleetViewModel.stopBlocking()` after polite `detach` | Invalidates the periodic timer and reserves one bounded best-effort final export (or waits for in-flight) within the explicit `0.25 s` quit flush bound | Bound expires or export finishes |

## 4. Interactions and contracts

### OTLP transport, partial success, retries, and restart semantics

- **Transport hygiene**: ephemeral `URLSession` with cookies disabled, cache disabled, credential storage disabled, all HTTP/HTTPS/SOCKS/PAC/WPAD proxies explicitly disabled in `connectionProxyDictionary`, `waitsForConnectivity = false`, and a delegate that refuses HTTP redirects and provides no credentials for HTTP authentication challenges, preserving the non-retryable HTTP response (for example `401`). The deadline covers the entire request even if response bytes keep arriving. Only success bodies are read, streamed into an application buffer of at most `64 KiB`; an oversized success body is canceled and counted as malformed. No App Transport Security exception is added.
- **Partial success**: HTTP `2xx` responses with an `application/x-protobuf` (or unlabelled) non-empty body are decoded as `ExportMetricsServiceResponse`. A `partial_success` with `rejected_data_points > 0` or non-empty `error_message` is counted as a partial success and **never retried**. The warning text is neither retained nor logged, and peer-supplied rejection counts are not summed across exports. Empty `2xx` bodies count as full success; malformed `2xx` bodies are recorded without retrying.
- **No request replay; fresh snapshots and backpressure**: rejected requests are dropped immediately and never replayed or queued. At most one request is in flight. OTLP/HTTP retryable statuses (`429`, `502`, `503`, `504`) honor RFC 9110 `Retry-After` (delta-seconds or HTTP-date, capped at `3600 s`) and apply capped exponential backoff across consecutive retryable/transport failures before the next fresh periodic snapshot. Convert HTTP-date to a delay once when received; measure and enforce the cooldown with a monotonic clock, including at quit, so wall-clock changes neither shorten nor extend it. Non-retryable `3xx`/`4xx`/`5xx` responses (including `400`, `408`, `413`, `415`, `500`) are never retried; future periodic ticks build a new snapshot, advancing cumulative metric timestamps but preserving the sidebar observation time.
- **Restart and timestamp monotonicity**: each process starts with zeroed histograms and slow counts and a fixed `start_time_unix_nano` captured at aggregator init. Within a process, `time_unix_nano` is clamped so `time_unix_nano >= start_time_unix_nano` and monotonically non-decreasing across exports even if the wall clock steps backward. Relaunching the app produces a new `start_time_unix_nano` and zero-based counts for standard cumulative reset handling.

### Root attach attempt timing

An attempt starts when the attach work begins, including attach after waking a root. Waiting for a retry is not part of an attempt.

| Phase | From | To |
|---|---|---|
| `queue_wait` | Attach work queued | Worker starts |
| `discovery` | Discovery starts | Discovery ends; absent on a cache hit |
| `socket_connect` | Socket connect starts | Socket connect ends |
| `hello` | Socket connected | Hello accepted or fails |
| `attach_response` | Attach request sent | Attach response received |
| `snapshot_stream` | Attach response received | Last snapshot frame received |
| `main_resume` | Last snapshot frame received | Main actor continues, including up to `10 ms` of existing polling |
| `load` | Before projection | After projection |
| `total` | Attempt starts | Model installed or attempt fails |
| `present` | Model installed | Next main run-loop turn after the view update (not a pixel measurement) |
| `attaching_visible` | “Attaching...” view appears | It disappears or the attempt changes |
| `post_attach` | Attached | Context stats and heartbeats finish |

- `discovery`, `socket_connect`, and `hello` always carry a connect round, including on failure. After a first connect fails, rediscovery is labeled `second` even if it fails or returns the same path. A second socket connect or hello occurs whenever the first connect failed, including when rediscovery returned the same path again. These are measurements for this attempt; the app-wide daemon histograms are unchanged. Do not subtract percentiles from different histograms to derive a phase.
- If the attempt changes while “Attaching...” stays visible, close the old observation and start one for the new attempt. `post_attach` does not hold the spinner; in the wake path, a waiting send still waits for it.
- If an attempt is still running at `5 s`, increment the slow count once using its current phase. An open request to wake a root that is still running at `5 s` instead uses phase `wake` and trigger `wake`. The `wake` phase is not an attach duration; the selection histogram can measure the open request separately. A utility-queue timer reads the current phase under a lock; a blocked main actor can still be measured as `main_resume`. Ending a slow attempt records its duration separately. A crash or forced quit before export can lose a slow count.

### Root selection timing

| Phase | From | To |
|---|---|---|
| `first_roster` | App start | First successful roster applied |
| `dwell` | Dwell starts | It fires or is cancelled |
| `wake` | Open request starts | It returns |
| `visible_total` | Selection | Saved copy, live transcript or empty state first presented |
| `live_total` | Selection | Live snapshot installed |

- Track a selection through its first success or failure, or until the row is left. Later attempts use their own trigger. Selecting the same root through another tab is not a new selection. An offline row restored at launch does not dwell; it ends as `offline_idle`, not an error.
- Attempts and selections use separate in-memory IDs for correlation. Record a phase and total once, ignoring callbacks for old IDs even when returning to the same row. Leaving a row, superseding an attempt, or quitting settles its open measurement and total as `cancelled`. A late success cannot replace a timeout. At quit, settle before the final export.
- Without an exporter in the app, do not create conversation timing state, start its timers, or record its measurements.

### Sidebar inventory observation

- Counts follow the [shipped roster](../roster.md) and [sidebar switcher and row indicators](../../ui/sidebar.md) after applying a successful roster, including local wake and provisional rows and the selected attachment state. `visible` counts every displayed row once per tab, across all sidebar sections. A session shown in Bots still counts in Sessions, and a Long Running bot shown in Bots still counts in Long Running: both presentations contribute to their respective tab's counts. `online` counts only the online roots among those rows; `running` and `unread` count the green and yellow row tints respectively; [Sidebar rows](../../ui/sidebar/rows.md) defines how those tints are assigned.
- `total` adds retained records known to the app, not an all-time count. In addition to the visible rows in a bot tab, count retired bot entries classified by their current persisted labels, once per name, with active records taking precedence and no extra rows for former names or session IDs. For Sessions, add root records in the daemon roster with archived lifecycle and locally archived keys, including orphans. Deduplicate archived identities using unambiguous active-to-durable pairs from that roster, never names. Exclude archive candidates represented by a visible Sessions row or a current active bot root. Former bot roots still count as Sessions if the app knows about them; a retired bot record and its root are distinct entities. Do not sum the tabs into a grand total.
- Only when export is configured: sample immediately after the first accepted successful roster application, then after the first successful application at least one export interval later, using a monotonic clock. A failed refresh (including last-good fallback) does not count as a new observation. Sampling uses the existing roster updates and adds no timers, daemon calls, transcript scans, or disk I/O.
- Each export uses the latest immutable batch and its original wall-clock observation time. No batch exists before the first successful observation. Measure age using elapsed monotonic time from observation; wall time supplies only the observation timestamp. At age `180 s` or later, omit the entire gauge and continue exporting cumulative metrics normally. Missing or expired data is unavailable, not zero. Repeating a recent sample in the existing export request does not renew its timestamp.

## 5. Edge cases and invariants

- **Headless**: metrics add no UI controls and never block UI interaction during app use.
- **Strict content-free invariant**: OTLP payloads exclude all IDs, UUIDs, client and request IDs, session and bot identities, `service.instance.id`, `server.address`, conversation and reasoning content, tool arguments and output, paths, credentials, and free-text errors. Conversation timing adds no names, sizes, or error descriptions.
- **No extra daemon traffic**: metrics measure existing daemon operations only.
- Side-question wire RPCs are measured as daemon transport operations. This does not affect [local turn latency tracing](../diagnostics.md).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Daemon client](../daemon-client.md) — invokes the recorder during discovery, connection, RPC, and attach-snapshot phases.
- [Platform](../platform.md) — defines the app bundle, dependencies, and runtime paths.
- [Invariants](../../invariants.md) — indexes the content-free diagnostics requirements.
