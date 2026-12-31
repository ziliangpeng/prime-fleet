# System architecture

Prime Fleet is a thin client of the Prime Agent daemon, using the same socket, protocol, and
commands as the terminal UI (`prime-agent attach`).

## Purpose

This page defines the layer boundaries, dependency direction, service ownership, and the map of
system components.

## Layers and dependencies

```
  PrimeFleet (SwiftUI app)       fleet-daemon-probe (CLI)
             \                          /
              v                        v
               FleetCore (logic & services)
                          |
                          v
             DaemonClient (local Unix socket)
                          |
                          v
                 Prime Agent daemon
```

- Dependencies point from `PrimeFleet` and `fleet-daemon-probe` to `FleetCore`, never from
  `FleetCore` back to the app.
- The app owns presentation, view composition, input affordances, and explicit client-side input
  rules. The daemon owns execution and session history.
- Views use the shared view model (`FleetViewModel`) for roster, selection, session state, and
  conversation projection.
- Daemon-backed `FleetCore` services use `DaemonClient` for wire operations; views never open
  daemon connections or write session state directly ([invariants.md](invariants.md)).

## Ownership

- **Engineering invariant:** core services own daemon discovery, connection and event lifetime,
  wake and send coordination, roster projection, and persistence. Views consume projected state.

## Component map

| Component | Owns |
|---|---|
| [system/platform.md](system/platform.md) | Targets, build, test, signing, runtime paths and overrides, run modes |
| [system/agent-control.md](system/agent-control.md) | Local app control socket, read endpoints, CLI |
| [system/daemon-client.md](system/daemon-client.md) | Discovery and cache, connection, attach/detach, protocol baseline |
| [system/roster.md](system/roster.md) | Bot and session classification, row state, row fields, refresh cadence, failure rule |
| [system/staff-roster.md](system/staff-roster.md) | `staff.json` schema, failure rule, reporting tree |
| [system/identity.md](system/identity.md) | Keys per list, rebirth, rename, provisional rekey, identity and lifetime table |
| [system/persistence.md](system/persistence.md) | `state.json` schema, defaults, migration, atomic writes |
| [system/conversation-model.md](system/conversation-model.md) | Snapshot and events to transcript items, spawn line sources |
| [system/transcript-cache.md](system/transcript-cache.md) | Bounded in-memory copies of verified root transcripts |
| [system/sending.md](system/sending.md) | Wire command, send mode, pending tracking, identity rules, wake-then-send |
| [system/waking.md](system/waking.md) | Dwell wake state machine, wake path, failure rule |
| [system/session-lifecycle.md](system/session-lifecycle.md) | Create, retire, reinstate, archive, restore; the single roster write |
| [system/session-controls.md](system/session-controls.md) | Model and thinking switch policy, stats, heartbeats, command catalog |
| [system/subagents.md](system/subagents.md) | Tree model, status axes, durations, attention rule, child attach |
| [system/voice.md](system/voice.md) | Audio capture, clip store, transcription, delivery, retention, credentials |
| [system/side-questions.md](system/side-questions.md) | Side-question wire protocol, thread state, isolation from main transcript |
| [system/diagnostics.md](system/diagnostics.md) | Local turn latency trace, echo matching, allowed trace fields |
| [system/diagnostics/otlp-metrics.md](system/diagnostics/otlp-metrics.md) | Opt-in daemon and sidebar metrics, OTLP schema and export lifecycle |
