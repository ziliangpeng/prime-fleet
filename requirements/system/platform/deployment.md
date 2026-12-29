# Deployment

Safe install, swap, status, and rollback of `PrimeFleet.app` on a machine, through `scripts/deploy.sh`.

| | |
|---|---|
| Parent | [Platform](../platform.md) |
| Subpages | None |
| Code | `scripts/deploy.sh`, `fleet-preflight`, `FleetCore/FleetPreflight` |

## 1. Purpose and boundaries

- Owns: the deploy sequence (build and test gate, stamp capture, recording check,
  designated-requirement comparison, draft-loss confirmation, polite quit, data backups, move-back
  swap, relaunch verification, automatic rollback), `--status` provenance reporting, `--rollback`
  scope, backup names and replacement policy, the deploy environment overrides, and the manual
  read-only fleet preflight gate.
- Does not own: building, stamping, and signing → [platform](../platform.md); the `state.json`
  schema → [persistence](../persistence.md); the clip index schema and its downgrade compatibility →
  [voice](../voice.md).
- Non-goals: no in-app update check and no standing update heartbeat; deploying happens only when
  `scripts/deploy.sh` is run.

## 2. Model

### Modes

| Command | Behaviour |
|---|---|
| `scripts/deploy.sh` | Build, run the unit tests, swap, relaunch; asks for confirmation first |
| `scripts/deploy.sh --yes` | Same, without the interactive confirmation |
| `scripts/deploy.sh --status` | Read-only: the installed build stamp vs main; never builds or quits |
| `scripts/deploy.sh --rollback` | Restore the previous bundle only |

Unknown or combined mode arguments exit with usage and code 2.

### Environment overrides

| Variable | Default | Role |
|---|---|---|
| `PRIME_FLEET_STATE` | `~/Library/Application Support/PrimeFleet/state.json` | State file to back up (the same override the app reads) |
| `PRIMEFLEET_DEPLOY_DEST` | `~/Applications` | Install directory |
| `PRIMEFLEET_DEPLOY_APP` | `<repo>/.build/PrimeFleet.app` | New bundle to deploy |
| `PRIMEFLEET_DEPLOY_REPO` | The script's own checkout | Git tree `--status` compares against |
| `PRIMEFLEET_DEPLOY_SKIP_BUILD` | Unset | When nonempty, skip the build and unit-test gate (hermetic tests, or redeploying an already-built bundle) |
| `PRIMEFLEET_DEPLOY_OPEN` | `open` | Command used to relaunch the installed app |
| `PRIMEFLEET_DEPLOY_QUIT` | Unset | Command used to ask the running app to quit; it receives the app's executable path as its only argument. Unset means the built-in AppleScript sequence; either way the deploy waits up to 30 s for the app to exit and never kills it |
| `TMPDIR` | System default | Where leftover in-progress voice captures are looked for |

### Backups

| Artifact | Backup name | Policy |
|---|---|---|
| Installed bundle | `PrimeFleet.app.bak` (never a launchable `*.app` name) | Moved aside by the swap; each deploy replaces the previous backup |
| `state.json` | `state.json.deploy-backup` | Copied before the swap; the live file stays in place; each deploy replaces the previous backup |
| Clip `index.json` | `index.json.deploy-backup` | Copied before the swap; the live file stays in place; each deploy replaces the previous backup |

The clip directory is resolved the way the app resolves it: `voiceClipsDirectory` from `state.json`
(leading `~` expanded), else `voice-clips/` next to `state.json`. A missing, wrongly-typed
(non-string), or unreadable `voiceClipsDirectory` counts as unset — the same nil handling as the
app — and so does a non-object `state.json`; a clip-index lookup that still fails is a warning and
the deploy continues with the default directory.

## 3. States and transitions

Deploy runs these phases in order. Every abort before the polite quit leaves the machine unchanged
and the app running. The recovery trap is armed before the polite quit and cleared on success. It
handles command failures that abort the script and interruptions by INT, TERM, or HUP. Bash cannot
catch INT if it inherited an ignored INT disposition; run in the foreground for Ctrl-C recovery.

Once bundle changes start, the trap removes an unverified copy or a failed bundle left behind
during automatic rollback, then restores the previous bundle when the install path is empty.
While a deploy is removing the prior backup, that backup is not a source for recovery. The trap
leaves an intact, verified bundle in place unless automatic rollback has begun discarding it.

If the app was running before the quit and is no longer running, the trap attempts to restart it,
even if the terminal or output pipe closed. An interruption after the quit request but before the
app exits can leave the app stopped: the trap sees it still running and does not restart it. The
bundle is unchanged in this case. Recovery reports what it did when output is available and
preserves the original error and nonzero exit code.

| Phase | Aborts when |
|---|---|
| Build and test | `scripts/build.sh` or `scripts/test.sh` fails (whole phase skipped when `PRIMEFLEET_DEPLOY_SKIP_BUILD` is set) |
| Stamp capture | The new bundle has no `PrimeFleetBuildCommit`, or the stamp is `local build` |
| Recording check | The running app holds an open `primefleet-voice-*.wav` file |
| Designated-requirement comparison | The signing identity changed (see below for the both-ad-hoc exception); the comparison only reads the two bundles |
| Confirmation | No `--yes` and no interactive terminal, or the user declines |
| Recording recheck | Same as the first check; catches a recording started during confirmation |
| Polite quit | The app does not exit within 30 s (the app is left running) |
| Data backups | Never aborts: a missing state file or clip index is skipped with a note, a failed copy or clip-index lookup is a warning and the deploy continues |
| Swap | The copy fails or the copied bundle fails verification → the previous bundle is moved back, the app is restarted when it was running, and the deploy exits nonzero |
| Relaunch and verify | The app does not start or stay running, or the installed stamp differs → automatic rollback: the previous bundle returns and is relaunched |

Process detection matches the installed executable path, including paths with spaces. If `lsof`
fails, the script names the failed recording check in a warning and continues unless it found an
open recording file.

After `open` succeeds, both relaunch verification and abort recovery check that a process at the
installed executable path stays up through a short settle period. Abort recovery warns instead
of reporting a restart if the process does not stay up.

Rollback uses the same recording checks around confirmation and quits politely. It moves the
current bundle to a staging name, moves `PrimeFleet.app.bak` into place, then relaunches and verifies
the backup's stamp. If the backup move fails, the staged bundle is moved back; if that move fails,
the recovery trap retries from the active staging directory. When there is no active staged
bundle, the trap restores an empty install path from `PrimeFleet.app.bak`. A missing backup exits
nonzero before anything changes.

## 4. Interactions and contracts

### Read-only fleet preflight

Before swapping the app, run the preflight from the exact candidate source tree against the local
fleet. Set `N` independently to the number of active roster roots expected to pass each check. Do
not take it from the preflight output. An explicitly empty roster can use `N = 0`; a missing
roster is not an empty fleet.

```sh
swift run fleet-preflight --expected-shape-count N
```

- The tool reads the raw fleet roster and a fresh daemon `list(all: true)`, then checks that the
  roster has not changed. It does not select or attach to a session or change the fleet, daemon
  workers, app state, or installed bundle. The deploy script does not run the tool itself.
- **Contextual shape** runs the app's list-side proofs for Rebirth, Retire, and Continue on a copy
  with each target treated as ready and idle. It preserves identity and normalizes only recognized
  work evidence. If unrecognized evidence makes the result inconclusive, retry with a fresh sample
  rather than assuming the worker is idle. Archived targets are excluded from shape; for other
  saved rows, Retire uses the original saved-row proof when no worker needs stopping. The separate
  Rebirth **row shape** is diagnostic only: it scopes out demonstrably unrelated lineage roots,
  retaining possible collisions and actual descendants. It is not a deployment gate.
- **List-side now** uses the untouched list, not the ready/idle copy. It does not prove UI
  availability, attachment, an eligible Continue failure, or absence of app-local work. A verified
  saved row, including an archived one, can qualify for the Retire list-side proof without a
  loaded worker. The now counts do not gate deployment.
- Proceed only on exit `0`: all three contextual shape counts match `N` and all shape rejections are
  explained. Exit `1` means a shape count differs; `2` means invalid usage or input; `3` means
  inconclusive (the inputs could not be sampled reliably or a shape rejection was unexplained).
  Do not deploy on a nonzero result. Keep the aggregate counts and fixed reasons local; never
  publish source roster or daemon data.

### Recording check

- The app records in-process, so the check looks at the running app's own process, never at external
  recorder processes: find the app's PID(s) by exact executable path, then list its open files and
  abort when one matches `primefleet-voice-` + `.wav` (the in-progress capture and the post-stop
  normalized temp file while it is still open).
- When the app is not running, the check is skipped. See [states and transitions](#3-states-and-transitions)
  for the recheck and `lsof` failure handling.
- `primefleet-voice-float-*.wav` files in `$TMPDIR` are a logged secondary signal only, never an
  abort condition by themselves: a stale temp file from a crashed app must not block every deploy.

### Confirmation and polite quit

- Every swap prints that typed composer drafts are memory-only and lost, then requires `--yes` or an
  interactive `y/N`.
- The app is asked to quit by bundle id (falling back to its name); it is never killed or signaled.
  A killed app leaks daemon `attachedClients`; a graceful quit runs the app's own termination path.
- Quit waits up to 30 s for the exact executable path to exit; a timeout aborts the deploy with the
  app left running and the machine unchanged.

### Designated-requirement comparison

Before the confirmation and the polite quit (the comparison only reads the two bundles), compare
the designated requirements of the installed and new bundles. A mismatch aborts with the machine
unchanged and the app still running:

| Case | Result |
|---|---|
| Equal | Proceed |
| Both ad-hoc (cdhash-anchored, no certificate anchor) | Warn (the microphone permission re-prompts after every ad-hoc rebuild anyway) and proceed |
| Any other mismatch (identity ↔ ad-hoc, or two identities) | Abort, printing both requirements and how to rebuild with the same identity |
| No installed bundle | Skip (first deploy) |

### Swap and relaunch verification

- The swap never deletes the old bundle before the new one is in place: the old bundle is moved to
  `PrimeFleet.app.bak`, the new bundle is copied in, then verified (`codesign --verify`, the
  designated requirement unchanged, and the installed stamp equal to the built stamp). On any
  failure the partial copy is removed, the backup moves back, and the restored app is restarted
  when it was running before the quit.
- After the swap the app is relaunched. Its process must appear within about 20 s and then stay up
  as described in [states and transitions](#3-states-and-transitions). The installed stamp must
  match the built stamp. On failure, the previous bundle is restored and relaunched automatically:
  the daily swap runs unattended, and a stopped app is worse than an old app.

### Status

- `--status` prints the installed path, commit, dirty flag, and build date; it exits 0 with a plain
  statement when no app is installed or the installed bundle predates stamping.
- A stamp of `local build`, a stamp that is not a commit in the reference checkout, or a stamp that
  is not an ancestor of the reference is reported as `local build`.
- The reference is `origin/main` when it exists, else `main`, without any network fetch; the report
  is against the locally known main.
- Otherwise the report counts commits after the stamp up to the reference that touch `Sources`,
  `Package.swift`, `Info.plist`, or `Resources` ("N app-source commits behind main"; 0 is up to date).

### Rollback scope

- `--rollback` restores only the bundle. The `state.json` and clip-index backups are never restored:
  restoring them would lose state and recordings saved after the deploy. `--rollback` says so when
  it leaves them in place.

## 5. Edge cases and invariants

- An unstamped or `local build` bundle never replaces a tracked install (deploy aborts; `--status`
  still reports it).
- A deploy never kills the app and never `rm -rf`s the only copy of the installed bundle before the
  new one is verified in place.
- Backup names never use a launchable `*.app` suffix and never collide with the app's own
  `state.json.corrupt-*` / `state.json.vN*` names.
- A failed relaunch after a rollback restore reports the manual steps; rollback never falls back
  further (there is a single backup step by design).

## 6. Unshipped approved targets

None.

## 7. Related components

- [platform](../platform.md) — build, stamp, and signing identity selection that deploy consumes.
- [persistence](../persistence.md) — owns the `state.json` schema stored at the app state path.
- [voice](../voice.md) — owns the clip index schema and the downgrade-compatibility notes the README
  deployment section carries.
- [README](../../../README.md#deployment-and-rollback) — the user-facing deploy and rollback walkthrough.
