# Platform, build, and runtime paths

Defines the macOS target, Swift Package structure, build and test scripts, code signing selection,
and runtime path resolution.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `Package.swift`, `scripts/`, `FleetCore`: `Paths` |

## 1. Purpose and boundaries

- Owns: platform target, Swift Package targets, build and test commands, code-signing identity
  selection, and runtime path resolution with environment overrides.
- Does not own: permission and hard-coded path invariants → [invariants](../invariants.md); daemon
  socket discovery → [daemon-client](daemon-client.md); `state.json` schema →
  [persistence](persistence.md).

## 2. Model

- SwiftUI app targeting macOS 14+.
- Swift Package with no third-party dependencies and no Xcode project.
- Bundle identifier: `local.prime-fleet`.

| Target | Role |
|---|---|
| `FleetCore` | Core logic and services; unit-tested. |
| `PrimeFleet` | SwiftUI desktop app UI. |
| `fleet-daemon-probe` | Diagnostic CLI for uncached daemon protocol checks ([daemon-client](daemon-client.md)). |

## 3. States and transitions

None.

## 4. Interactions and contracts

### Build and test

- Must build and test with only the Xcode Command Line Tools.
- `scripts/test.sh` adds the flags needed for Swift Testing under Command Line Tools; on machines
  with Xcode it runs plain `swift test`.
- Tests use Swift Testing (`import Testing`).
- `scripts/build.sh [--install]` builds release, assembles and signs `PrimeFleet.app`, and with
  `--install` copies it to `~/Applications/`.

### Signing identity selection

`scripts/build.sh` selects the code-signing identity in this order:

| Priority | Source | Notes |
|---|---|---|
| 1 | Nonempty `PRIMEFLEET_CODESIGN_IDENTITY` | Explicit override. |
| 2 | Valid `PrimeFleet Local Dev` identity in Keychain | Preserves the OS microphone permission across rebuilds. |
| 3 | Ad-hoc (`-`) | Default for fresh checkouts and CI; requires no certificate. |

### Runtime paths and overrides

| Resource | Default resolution | Override |
|---|---|---|
| Agent dir | `$PRIME_AGENT_CODING_AGENT_DIR`, else `~/.prime/agent` | `$PRIME_FLEET_ROOT` (tests and demos) |
| Fleet roster | `<agent dir>/fleet/fleet.json` | Follows agent dir |
| Session transcript | `<agent dir>/sessions/<sessionId>.jsonl` | Follows agent dir |
| `prime-agent` CLI | Process `PATH` plus `~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin` (a GUI launch inherits a minimal `PATH`) | `$PRIME_FLEET_CLI` (tests use a fake script) |
| App state | `~/Library/Application Support/PrimeFleet/state.json` (via system API) | `$PRIME_FLEET_STATE` |

## 5. Edge cases and invariants

- No absolute or user-specific path is ever hard-coded ([invariants](../invariants.md)).
- Optional signing setup is not a runtime prerequisite ([invariants](../invariants.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [system](../system.md) — layer dependency direction between `PrimeFleet`, `fleet-daemon-probe`, and `FleetCore`.
- [invariants](../invariants.md) — permissions, path, and fake-data invariants.
- [daemon-client](daemon-client.md) — uses the resolved `prime-agent` CLI path and `fleet-daemon-probe`.
- [persistence](persistence.md) — owns the `state.json` schema stored at the app state path.
