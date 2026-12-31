# Platform, build, and runtime paths

Defines the macOS target, Swift Package structure, build and test scripts, code signing selection,
and runtime path resolution. App deployment (install, swap, rollback) lives in its subpage
[deployment](platform/deployment.md).

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | [deployment](platform/deployment.md) |
| Code | `Package.swift`, `scripts/`, `FleetCore`: `Paths`, `PrimeFleet`: `AppRuntime`, `BuildStamp` |

## 1. Purpose and boundaries

- Owns: platform target, Swift Package targets, build and test commands, code-signing identity
  selection, build stamp generation and validation, and runtime path resolution with environment overrides.
- Does not own: install, swap, and rollback → [deployment](platform/deployment.md); permission and
  hard-coded path invariants → [invariants](../invariants.md); daemon socket discovery →
  [daemon-client](daemon-client.md); `state.json` schema → [persistence](persistence.md).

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
- NSAlert-style `.alert` sheets never attach to auxiliary windows on GitHub's macOS hosted
  runners, while `.sheet` presentations attach fine. Verify alert presentation with local hosted
  runs and launch probes instead; do not rely on an `.alert` presentation test there.
- `scripts/test.sh` adds the flags needed for Swift Testing under Command Line Tools. It buffers
  SwiftPM output until the run ends and uses `python3` to verify the Swift Testing event file.
  The gate requires a final verdict consistent with SwiftPM's exit status, ordered and complete
  lifecycle events for tests, suites and parameterized cases, and at least one test run. An
  interrupt, failure to capture the console, missing or inconsistent events, or a filter that
  runs no tests fails the gate. The log ends with counts for tests and suites. An interrupt, a
  runner that dies while a helper still holds the output pipe, or helpers left over after the run
  also stop every process remaining in the runner's session, with TERM and then KILL, so no test
  helper outlives the run; processes outside that session (other runs, callers) are never touched,
  and `--raw` runs and a force-killed wrapper are outside this guarantee.
- `scripts/test.sh --raw` forwards arguments and streams unvalidated output for interactive
  diagnostics. Do not use `--raw` for a test gate. The `list` and `last` subcommands and single
  SwiftPM information flags (help, version, list, coverage path) pass through without validation.
- Tests use Swift Testing (`import Testing`). In-process test signals (`RebirthTestSignal`) honour
  task cancellation: when a suite or test time limit cancels the task that is waiting, the wait
  records an issue naming the wait and returns instead of hanging the run. A wait inside an
  unstructured `Task` is not cancelled by the limit. Every suite or test using the signal must set
  a time limit. Run `python3 scripts/test_test_rig.py` to check the test wrapper with a fake
  SwiftPM runner.
- `scripts/build.sh` builds release, assembles and signs `PrimeFleet.app`. It only builds;
  installing or upgrading an installed app is [deployment](platform/deployment.md)'s job.
- Write the build stamp only to the assembled bundle's `Info.plist` before signing. Do not change
  the source plist, `CFBundleShortVersionString`, or `CFBundleVersion`.

| Key | Plist type | Value |
|---|---|---|
| `PrimeFleetBuildCommit` | String | Full lowercase hex Git commit ID (40 or 64 characters), from the source's own checkout only, or `local build` when there is no own checkout. |
| `PrimeFleetBuildDirty` | Boolean | From the source's own checkout only: `true` if pre-build Git status shows staged, unstaged, or nonignored untracked changes; `false` otherwise. Omit this key for local builds. |
| `PrimeFleetBuildDate` | Date | UTC assembly time at second precision (including for local builds). |

- Resolve Git metadata before compilation. Never use the SHA or status of an enclosing repository
  when building a source export. Fail the build if the source's Git marker cannot be resolved, its
  own checkout metadata cannot be read, or the stamp cannot be written.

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
| [Local agent control socket](agent-control.md) | `control.sock` beside app state when enabled | `$PRIME_FLEET_CONTROL_SOCKET` |

## 5. Edge cases and invariants

- No absolute or user-specific path is ever hard-coded ([invariants](../invariants.md)).
- Optional signing setup is not a runtime prerequisite ([invariants](../invariants.md)).
- Capture one immutable snapshot from the bundle at process launch. Replacing the bundle on disk
  does not change the running process's stamp. Provenance is unavailable if the commit and dirty
  flag do not match one of the forms in the schema above. The date is validated independently: it
  must be a native Date with finite Unix seconds in `[0, 253402300800)` (1970 through the end of 9999
  UTC); otherwise the date is unavailable without invalidating provenance.
- The stamp adds no runtime Git or repository lookup, network access, or telemetry fields. It does
  not store user, host, checkout path, branch, remote, or status-file names.

## 6. Unshipped approved targets

None.

## 7. Related components

- [system](../system.md) — layer dependency direction between `PrimeFleet`, `fleet-daemon-probe`, and `FleetCore`.
- [invariants](../invariants.md) — permissions, path, and fake-data invariants.
- [agent-control](agent-control.md) — app control socket path and startup.
- [daemon-client](daemon-client.md) — uses the resolved `prime-agent` CLI path and `fleet-daemon-probe`.
- [persistence](persistence.md) — owns the `state.json` schema stored at the app state path.
- [deployment](platform/deployment.md) — installs, swaps, and rolls back the built app.
- [sidebar](../ui/sidebar.md) — displays the running build stamp.
