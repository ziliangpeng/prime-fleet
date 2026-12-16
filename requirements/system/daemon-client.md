# Daemon client

Discovers the Prime Agent daemon's local socket, manages connections, and handles session attach
and polite detach.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `Daemon/` (`DaemonClient`, `DaemonDiscovery`) |

## 1. Purpose and boundaries

- Owns: daemon socket discovery and process-wide caching, connection recovery, session attachment
  lifecycle, polite detach on quit or attach failure, and protocol baseline guarantees.
- Does not own: `prime-agent` CLI path resolution → [platform](platform.md); prompt dispatch and
  send identity rules → [sending](sending.md); snapshot and event projection →
  [conversation-model](conversation-model.md); subagent child attach timing →
  [subagents](subagents.md).

## 2. Model

- `DaemonDiscovery` maintains a thread-safe, process-wide cache of the discovered Unix socket path,
  keyed by resolved CLI executable path ([platform](platform.md)).
- `DaemonClient` provides all wire operations for daemon-backed `FleetCore` services.
- `fleet-daemon-probe` performs uncached discovery through `DaemonDiscovery.socketPath()`.

## 3. States and transitions

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Detached | No session selected or selected row is offline | No active session stream | Online row selected |
| Attaching | Online row selected | Connects to daemon socket and requests attach snapshot | Snapshot received, or attach fails |
| Attached | Attach snapshot received | Renders snapshot, applies live events (including streaming assistant deltas), tracks last event cursor | Row deselected, app quits, or stream disconnects |
| Reconnecting | Live stream drops while row remains selected | Reconnects using the last event cursor | Stream restored or row deselected |
| Detaching | Row deselected, attach fails after connecting, or app quits | Sends bounded best-effort polite `detach` before closing socket | Detach completes or bound expires |

## 4. Interactions and contracts

### Discovery and caching

- Discover the daemon's public local socket through `prime-agent status --json`.
- All production app connections share `DaemonDiscovery`'s thread-safe, process-wide cache, keyed
  by resolved CLI executable path.
- Reuse a cached path only while its socket file exists.
- On connection failure, invalidate the cache and rediscover, then retry the connection at most
  once and only if the discovered path changed.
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

## 5. Edge cases and invariants

- Never replay a command as part of socket recovery.
- On app quit, wait synchronously for a bounded, best-effort polite `detach` flush for the root and
  any viewed child before process exit.
- If attach fails after connecting, await a bounded, best-effort `detach` before closing the socket,
  in case the daemon registered the attachment.

## 6. Unshipped approved targets

None.

## 7. Related components

- [platform](platform.md) — resolves the `prime-agent` CLI path.
- [sending](sending.md) — dispatches `prompt` commands over `DaemonClient`.
- [conversation-model](conversation-model.md) — projects attach snapshots and live events.
- [subagents](subagents.md) — attaches a viewed child only while viewed and detaches on leaving.
- [OTLP metrics](diagnostics/otlp-metrics.md) — defines the content-free cumulative OTLP/HTTP RPC phase metrics recorded by `DaemonClient` and `DaemonDiscovery`.
