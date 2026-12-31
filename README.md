# Prime Fleet

A native macOS chat app for [Prime Agent](https://github.com/PrimeIntellect-ai/prime-agent) sessions.
The [sidebar](requirements/ui/sidebar.md) lists bots and ordinary root sessions. The right pane
shows the selected conversation and its input box.

Status: early prototype. See `requirements/` for what it does and `AGENTS.md` for how work is done.

## Build and test

Requires macOS 14+ and the Swift toolchain (Xcode Command Line Tools are enough).

```
scripts/test.sh             # unit tests
scripts/test.sh --filter X  # unit tests matching X (suite or test name, or regex)
scripts/build.sh            # builds a signed PrimeFleet.app (build only)
scripts/deploy.sh           # builds, tests, and safely swaps it into ~/Applications
python3 scripts/check_hygiene.py
```

`Fixtures/` holds fake data (fake roster, transcripts and a fake `prime-agent` CLI) used by tests
and demos; it never contains real session data. Run the app against an in-process fake daemon
(including a few fake non-bot sessions for the Sessions list) without touching real bots via:

```
swift run PrimeFleet --fixtures     # or PRIME_FLEET_DEMO=1
```

Demo mode also serves a Rebirth request fixture on `bot-delta`, independent of the opt-in below.
The demo workspace reuses the `fleet.json` roster already present in its root and never resets it
implicitly, so a fresh `bot-delta` demo needs an explicitly isolated, fresh fixtures root:

```
fixture_root=$(mktemp -d) && PRIME_FLEET_ROOT="$fixture_root" \
  PRIME_FLEET_STATE="$fixture_root/state.json" swift run PrimeFleet --fixtures
```

Select `bot-delta` in Bots. `--reset-demo` rewrites the roster at the given demo root in place;
only use it with a known fixture directory.

`scripts/test.sh` adds the framework paths that Swift Testing needs when only Command Line Tools
are installed.

Hosted CI runs `hygiene` on Ubuntu and `build-test` on `macos-15`. If GitHub cancels
`build-test` because no hosted runner was acquired, the **CI capacity retry** workflow
reruns the failed jobs, up to four times, and leaves real test failures alone. To send
`build-test` to a self-hosted Mac instead, install a runner with the Swift toolchain and
set the repository variable `PRIME_FLEET_MACOS_RUNNER` to that runner's label. Fork pull
requests still use GitHub-hosted `macos-15`.

`scripts/make-icon.sh` regenerates `Resources/AppIcon.icns` from `Resources/AppIcon.svg` (needs
only `swift` and `iconutil` from the Command Line Tools). The icns is committed, so a normal build
does not need to re-render the icon.

## Local agent control

Use [`scripts/fleetctl`](requirements/system/agent-control.md) to read status, sidebar rows, or the
selected root conversation from a running instance. For a fixture instance launched as above, use
`PRIME_FLEET_STATE="$fixture_root/state.json" scripts/fleetctl status`.

## Voice recordings

Voice clips are kept locally as clip history, including after they are sent or discarded, and
only side-question audio is temporary. The exact retention rules and the microphone permission
text are owned by [Voice](requirements/system/voice.md#microphone-permission-text).

## Deployment and rollback

`scripts/deploy.sh` builds and tests, refuses to swap while a voice recording is active, asks the
running app to quit politely (never kills it), backs up the installed bundle, `state.json`, and the
voice-clip `index.json`, swaps the new bundle in with move-back on failure, and relaunches and
verifies it. `--yes` skips the confirmation, `--status` reports the installed build against main,
and `--rollback` restores the previous bundle only. The full contract — recording check, backups,
status semantics, rollback scope — is owned by
[Deployment](requirements/system/platform/deployment.md). Before a swap, run the
[read-only fleet preflight](requirements/system/platform/deployment.md#read-only-fleet-preflight).

Rolling back is the risky direction, in two ways. A build that predates Discard in the unsent
voice-clips bar cannot read an `index.json` that contains a `discarded` clip, and after this
build has rewritten `index.json`, an older build's decoder may reject it the same way: all
saved clips are hidden. Builds with corrupt-index recovery still save new recordings after a
successful backup; sufficiently old builds without it fail to save until the index is repaired.
The timestamp format and, for a fractional-timestamp rejection, the choice of repair source
are owned by [Voice](requirements/system/voice.md#5-edge-cases-and-invariants); the common
repair steps below apply as usual. `--rollback` relaunches the
app, so quit the app before restoring an index copy
manually. Then save a separate copy of the current `index.json` first (the `index.json.deploy-backup`
that every deploy writes is a snapshot from before that deploy, not the current index; without your
own copy, clip metadata saved since the deploy would be overwritten with no copy kept), and only
then restore the pre-deploy copy over `index.json`. Leave the WAV files in place. Restoring the
older index also restores its pending statuses and omits metadata created after the backup. Check
what was already sent before sending any clips that reappear as unsent.

Builds with corrupt-index recovery handle an unreadable `index.json`
differently: a byte-exact copy is kept beside it in the [configured voice
clips directory](requirements/system/voice.md#configuration-and-storage) as
`index.json.corrupt-<digest>`, and saving a new recording starts a fresh
index. When saved clips disappear and such a backup has appeared, the index
could not be read, not necessarily that it was damaged. To attempt a repair: quit the app, copy
the current `index.json` aside, repair a *copy* of whichever file still holds the unreadable
entries — the live `index.json` while the rejected bytes are still in place, or the matching
`index.json.corrupt-<digest>` once a new recording has replaced it (editing a corrupt backup in
place breaks the digest check) — and put the repaired copy at `index.json`, leaving the WAV
files in place. Alternatively, restore a copy of an available pre-deploy snapshot
(`index.json.deploy-backup`, a snapshot from before that deploy; copy it aside before each
deploy) when repair is not possible or preferred. Clips
recorded after the recovery are absent from the restored index
unless merged by hand. Check what was already sent before sending any clips
that reappear as unsent. An empty or badly truncated source cannot be
repaired; restore a copy of the pre-deploy snapshot instead. The app's corrupt-index recovery
behavior is owned by
[Voice](requirements/system/voice.md#5-edge-cases-and-invariants).

## Optional app metrics

Prime Fleet does not export metrics by default. To send aggregate daemon RPC timings and sidebar
counts to your own local OTLP/HTTP receiver, quit the app, set the endpoint, and relaunch:

```sh
defaults write local.prime-fleet otlpMetricsEndpoint -string 'http://127.0.0.1:4318/v1/metrics'
```

To turn export off, quit the app, run `defaults delete local.prime-fleet otlpMetricsEndpoint`,
and relaunch. The receiver must accept OTLP/HTTP protobuf. Demo mode never exports.
A loopback collector is not a privacy boundary: it can store or forward the aggregate metrics.
See [OTLP app metrics](requirements/system/diagnostics/otlp-metrics.md) for the endpoint restrictions and exported fields.

## Optional Rebirth requests

Rebirth requests are off by default outside demo mode. Enable them only after the bot-side
procedure has passed an isolated handoff verification. Quit the app, run this command, and relaunch:

```sh
defaults write local.prime-fleet rebirthRequestsEnabled -bool true
```

To turn requests off, quit the app, run `defaults delete local.prime-fleet rebirthRequestsEnabled`,
and relaunch. Neither change needs a rebuild. Demo mode ignores this setting. See
[Rebirth opt-in](requirements/ui/status-line.md#5-edge-cases-and-invariants).

## Shortcuts

In the input bar, `Return` and `Option+Return` both send the message as **steer** (delivered into
the running turn). `Shift+Return` and `Shift+Option+Return` insert a newline. `Control+Return` inserts
a line break and `Command+Return` does nothing (AppKit's own bindings). Each pending message carries
a small mode tag until the daemon delivers it.

- `Ctrl+Tab` — toggle the sidebar between **Bots** and **Sessions** (works while typing in the
  input bar; no tab is inserted and focus does not move).
- `Cmd+E` — toggle the sidebar between **Bots** and **Sessions** as a left-hand alternative (also
  the **Sidebar** menu's "Switch List"); works while typing in the input bar too.
- `Cmd+Shift+E` — cycle the sidebar tabs backwards (`B → C → L → S → B`; also the **Sidebar**
  menu's "Switch List Backward"); works while typing in the input bar, and does nothing while
  quick search is open.
- `Cmd+Shift+[` / `Cmd+Shift+]` — show **Bots** / **Sessions** (also in the **Sidebar** menu; works
  while typing in the input bar; pressing the key for the list already shown does nothing).
- `←` / `→` — show **Bots** / **Sessions** while the sidebar list has keyboard focus; in the input
  bar the arrows keep moving the text cursor.
- `Cmd+Shift+X` — Pin / Unpin the selected row when eligible (also in the **Sidebar** menu).
- `Cmd+1`…`Cmd+9` — Go to the N-th row of the visible list in
  [sidebar order](requirements/ui/sidebar.md) (also in the **Sidebar** menu).
- `Cmd+N` — create a new session right away in your home folder with the daemon's default model
  (also the "+" button in the sidebar header while Sessions is visible, and the **Sidebar** menu).
  The shortcut is matched exactly, so it works from the Bots list too and does nothing while the
  New Session sheet is open.
- `Cmd+Shift+N` — the New Session sheet with folder and model options (also Option-click the "+"
  button, and the **Sidebar** menu's "New Session with Options…").
- `Cmd+Option+I` — Show Subagents (also the **View** menu and the status line's `⑂` item): the
  right-side panel with the selected session's subagent tree. It hides below a ~900 pt window
  width; arrows move the tree selection and Return selects.
- `Cmd+[` — go to the parent of the subagent selected in the tree panel (also the **View** menu's
  "Go to Parent Subagent"); at the root it does nothing. Selecting a subagent shows it in the main
  pane: a live read-only conversation while its worker is loaded, a summary page (task, status,
  model, duration, final answer preview) otherwise — no waking, no loading, and nothing is ever
  sent to a subagent.
- `Cmd+'` — quote selected transcript text in the composer (also **Edit › Quote Selection**, or
  the floating **Quote** button). Repeat to reply to multiple quotes in one draft.
- Hold `Cmd` — the first 9 visible rows show their `Cmd+N` shortcut number.

Offline rows (both lists) wake themselves: stay on a selected offline row for 1 second and the app
starts its session worker through the daemon (the conversation area shows "Waking in 1 s…", then
"Waking…" while it runs). Selecting another row or switching lists cancels, so quickly scanning
rows wakes nothing; sending to an offline row still wakes it at once. A failed wake shows its error
in the conversation area with a **Retry** button.

The Bots / Sessions choice, each list's pins, order and selection, and per-row send times are
persisted in `state.json` (bots keyed by name, sessions keyed by session id).

## Creating a session

While the Sessions list is visible, the "+" button in the sidebar header (or the Sidebar menu's
"New Session", `Cmd+N`) starts a new root Prime Agent session through the daemon right away — like
running `prime-agent` in a terminal: the working directory is your home folder and the model is the
daemon/CLI default. The new session appears in the list, is selected and attached, and the input bar
is ready for its first message. It is a normal non-bot session (never a fleet bot).

For the rare case of a different folder or model, Option-click the "+" button or press
`Cmd+Shift+N`: the New Session sheet lets you pick the working directory (default: your home
directory) and an optional `provider/model`. A failed quick create opens the sheet with the error.
The two shortcuts are matched with exact modifiers (a local key event monitor ahead of the menu's
own key-equivalent matching — any other Command combination with N, like `Cmd+Option+N`, does
nothing), and the app has no File > New Window item — `Cmd+N` always means New Session.

Package layout: `Sources/FleetCore` (logic, unit-tested), `Sources/PrimeFleet` (SwiftUI app).
