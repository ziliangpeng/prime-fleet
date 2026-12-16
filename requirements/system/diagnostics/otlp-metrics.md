# OTLP app metrics

Opt-in export of daemon RPC latency and aggregate sidebar inventory to a loopback collector.

| | |
|---|---|
| Parent | [Diagnostics](../diagnostics.md) |
| Subpages | None |
| Code | `FleetCore`: `Daemon/DaemonRPCMetrics`, `Daemon/OTLPMetricsEncoder`, `Daemon/OTLPMetricsExporter`, `SidebarInventory`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: OTLP/HTTP protobuf, daemon RPC and lifecycle phase histograms, sidebar inventory sampling, endpoint configuration, export lifecycle, retry handling, and allowed metrics fields.
- Does not own: local turn-latency logging → [Diagnostics](../diagnostics.md); daemon discovery and connection recovery → [Daemon client](../daemon-client.md).

## 2. Model

| Property | Value |
|---|---|
| Destination | Opt-in OTLP/HTTP binary protobuf push (`POST`, `Content-Type: application/x-protobuf`) to the URL in `UserDefaults` key `otlpMetricsEndpoint` |
| Default state | **Off by default**: absent, empty, or invalid setting creates no metrics recorder, exporter, timer, HTTP session, or telemetry network calls |
| Endpoint allowlist | Loopback `http` only (`127.0.0.1`, `[::1]`, or `localhost`; only `localhost` is normalized to the IPv4 address). A custom path is allowed; user info, query, and fragment are not |
| Format & aggregation | Cumulative explicit-bucket histograms and the latest sidebar gauge sample held in memory; no local metrics file |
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
| Idle (running) | `FleetViewModel.start()` with valid endpoint | Exports a snapshot every `60 s` (`10 s` total HTTP deadline) when there are histograms or a fresh sidebar gauge | Export starts (→ In-flight), retryable error/throttle (→ Backoff), or app stops/quits |
| In-flight | Periodic tick or quit flush begins POST | Single active request; overlapping ticks are skipped without queuing | Response or transport error completes |
| Backoff | OTLP/HTTP retryable status (`429`, `502`, `503`, `504`) with `Retry-After` or repeated consecutive retryable/transport failures | Skips ticks until `Retry-After` / capped exponential backoff window elapses | Cooldown passes; next `2xx` resets failure count |
| Stopped | Periodic timer is stopped | Invalidates its generation; queued ticks from that generation cannot start requests, even if the timer is restarted | Restart or quit |
| Quit flush | `FleetViewModel.stopBlocking()` after polite `detach` | Invalidates the periodic timer and reserves one bounded best-effort final export (or waits for in-flight) within the explicit `0.25 s` quit flush bound | Bound expires or export finishes |

## 4. Interactions and contracts

### OTLP transport, partial success, retries, and restart semantics

- **Transport hygiene**: ephemeral `URLSession` with cookies disabled, cache disabled, credential storage disabled, all HTTP/HTTPS/SOCKS/PAC/WPAD proxies explicitly disabled in `connectionProxyDictionary`, `waitsForConnectivity = false`, and a delegate that refuses HTTP redirects and provides no credentials for HTTP authentication challenges, preserving the non-retryable HTTP response (for example `401`). The deadline covers the entire request even if response bytes keep arriving. Only success bodies are read, streamed into an application buffer of at most `64 KiB`; an oversized success body is canceled and counted as malformed. No App Transport Security exception is added.
- **Partial success**: HTTP `2xx` responses with an `application/x-protobuf` (or unlabelled) non-empty body are decoded as `ExportMetricsServiceResponse`. A `partial_success` with `rejected_data_points > 0` or non-empty `error_message` is counted as a partial success and **never retried**. The warning text is neither retained nor logged, and peer-supplied rejection counts are not summed across exports. Empty `2xx` bodies count as full success; malformed `2xx` bodies are recorded without retrying.
- **No request replay; fresh snapshots and backpressure**: rejected requests are dropped immediately and never replayed or queued. At most one request is in flight. OTLP/HTTP retryable statuses (`429`, `502`, `503`, `504`) honor RFC 9110 `Retry-After` (delta-seconds or HTTP-date, capped at `3600 s`) and apply capped exponential backoff across consecutive retryable/transport failures before the next fresh periodic snapshot. Convert HTTP-date to a delay once when received; measure and enforce the cooldown with a monotonic clock, including at quit, so wall-clock changes neither shorten nor extend it. Non-retryable `3xx`/`4xx`/`5xx` responses (including `400`, `408`, `413`, `415`, `500`) are never retried; future periodic ticks build a new snapshot, advancing histogram timestamps but preserving the sidebar observation time.
- **Restart and timestamp monotonicity**: each process starts with zeroed histograms and a fixed `start_time_unix_nano` captured at aggregator init. Within a process, `time_unix_nano` is clamped so `time_unix_nano >= start_time_unix_nano` and monotonically non-decreasing across exports even if the wall clock steps backward. Relaunching the app produces a new `start_time_unix_nano` and zero-based counts for standard cumulative reset handling.

### Sidebar inventory observation

- Counts follow the [shipped roster](../roster.md) and [sidebar switcher and row indicators](../../ui/sidebar.md) after applying a successful roster, including local wake and provisional rows and the selected attachment state. `visible` counts every displayed row once per tab (Pinned, Recent, and the Sessions section of Bots). A session shown in Bots still counts in Sessions: both presentations contribute to their respective tab's counts. `online` counts only the online roots among those rows; `running` and `unread` count the green and yellow row tints respectively, so running takes precedence over unread. A running descendant can make an offline root's row green.
- `total` adds retained records known to the app, not an all-time count. In addition to the visible rows in a bot tab, count retired bot entries classified by their current persisted labels, once per name, with active records taking precedence and no extra rows for former names or session IDs. For Sessions, add root records in the daemon roster with archived lifecycle and locally archived keys, including orphans. Deduplicate archived identities using unambiguous active-to-durable pairs from that roster, never names. Exclude archive candidates represented by a visible Sessions row or a current active bot root. Former bot roots still count as Sessions if the app knows about them; a retired bot record and its root are distinct entities. Do not sum the tabs into a grand total.
- Only when export is configured: sample immediately after the first accepted successful roster application, then after the first successful application at least one export interval later, using a monotonic clock. A failed refresh (including last-good fallback) does not count as a new observation. Sampling uses the existing roster updates and adds no timers, daemon calls, transcript scans, or disk I/O.
- Each export uses the latest immutable batch and its original wall-clock observation time. No batch exists before the first successful observation. Measure age using elapsed monotonic time from observation; wall time supplies only the observation timestamp. At age `180 s` or later, omit the entire gauge and continue exporting RPC histograms normally. Missing or expired data is unavailable, not zero. Repeating a recent sample in the existing export request does not renew its timestamp.

## 5. Edge cases and invariants

- **Headless**: metrics add no UI controls and never block UI interaction during app use.
- **Strict content-free invariant**: OTLP payloads exclude all IDs, UUIDs, client and request IDs, session and bot identities, `service.instance.id`, `server.address`, conversation and reasoning content, tool arguments and output, paths, credentials, and free-text errors.
- **No extra daemon traffic**: metrics measure existing daemon operations only.
- Side-question wire RPCs are measured as daemon transport operations. This does not affect [local turn latency tracing](../diagnostics.md).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Daemon client](../daemon-client.md) — invokes the recorder during discovery, connection, RPC, and attach-snapshot phases.
- [Platform](../platform.md) — defines the app bundle, dependencies, and runtime paths.
- [Invariants](../../invariants.md) — indexes the content-free diagnostics requirements.
