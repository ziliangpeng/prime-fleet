#!/bin/bash
# Hermetic tests for scripts/deploy.sh (issue #309).
#
# Everything is sandboxed through deploy.sh's env overrides under .build/:
# no Swift build, no ~/Applications, no real app state, no network. Fake
# bundles are minimal .app directories with a shell-script executable,
# ad-hoc codesigned (codesign -d -r- then yields a cdhash-anchored
# designated requirement, so the both-ad-hoc DR path is exercised).
#
# Not covered here (needs a real machine, documented in the plan): a real
# AppleScript quit of the real app, a real relaunch through LaunchServices,
# and the full build + unit-test gate. The quit path runs through the
# PRIMEFLEET_DEPLOY_QUIT override (a fake-quit stand-in that kills the
# stand-in processes on demand), except one test (5d) that exercises the
# default path's wait-for-natural-exit fallback with a short-lived stand-in.
# A real identity-signed DR mismatch is approximated by re-signing the
# installed fixture with a custom designated requirement.
set -euo pipefail
cd -P "$(dirname "$0")/.."

DEPLOY="$PWD/scripts/deploy.sh"
# Each run gets its own base directory. A shared, wiped base let two
# concurrent suite runs in one worktree corrupt each other (fixtures and
# plists deleted mid-run, stamps reading empty, cascading failures); with a
# per-run base the cleanup trap touches only this run's files and processes.
# Stale bases from crashed runs older than a day are swept at startup.
TESTROOT="$PWD/.build/deploy-tests"
mkdir -p "$TESTROOT"
find "$TESTROOT" -maxdepth 1 -name 'run.*' -mtime +1 -exec rm -rf {} + 2>/dev/null || true
BASE="$(mktemp -d "$TESTROOT/run.XXXXXX")"
SANDBOX="$(mktemp -d "$BASE/sandbox.XXXXXX")"
cleanup() {
    pkill -f "$SANDBOX" >/dev/null 2>&1 || true
    rm -rf "$BASE"
}
trap cleanup EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() {
    FAIL=$((FAIL + 1))
    echo "  FAIL $1${2:+ — $2}"
    # Enough state to explain a future flake from the log alone: the tail of
    # the last deploy's captured output, plus what the sandbox looks like
    # now (installed/backup stamps, anything still running at the exe path).
    if [[ -n "${OUT:-}" ]]; then
        echo "    | last deploy output (tail):"
        printf '%s\n' "$OUT" | tail -n 12 | sed 's/^/    |   /'
    fi
    if [[ -n "${D_DEST:-}" && -d "$D_DEST" ]]; then
        local exe="$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
        echo "    | sandbox: installed=[$(installed_commit "$D_DEST/PrimeFleet.app")] backup=[$(installed_commit "$D_DEST/PrimeFleet.app.bak")]"
        if pgrep -f "$exe" >/dev/null 2>&1; then
            echo "    | sandbox: process at $exe: pid(s) $(pgrep -f "$exe" | tr '\n' ' ')"
        else
            echo "    | sandbox: no process at $exe"
        fi
    fi
}
assert_eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "expected [$2], got [$3]"; fi
}
assert_contains() { # name haystack needle
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1" "missing [$3] in output"; fi
}
assert_absent() { # name haystack needle
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1" "unexpected [$3] in output"; fi
}
assert_exists() { if [[ -e "$2" ]]; then pass "$1"; else fail "$1" "missing $2"; fi }
assert_missing() { if [[ ! -e "$2" ]]; then pass "$1"; else fail "$1" "unexpected $2"; fi }

# --- fixtures ---------------------------------------------------------------

# plutil has been seen to fail transiently under heavy machine load (one
# flaky run read a bundle's stamp back as empty); retry so a fixture is
# never silently built wrong or read wrong.
plutil_retry() { # plutil args...
    local i out
    for i in 1 2 3 4 5; do
        if out="$(/usr/bin/plutil "$@" 2>/dev/null)"; then
            printf '%s\n' "$out"
            return 0
        fi
        sleep 0.3
    done
    return 1
}

# A minimal ad-hoc-signed .app whose executable is `sleep $secs`.
# Stamp keys are inserted before signing, like scripts/build.sh does.
# Stand-ins are long-lived by default: a test must never depend on a
# stand-in dying on its own (that races machine load); stand-ins are cleaned
# up per-test (kill_installed) and by the harness trap. plutil and codesign
# can fail transiently under heavy load, so both are retried, and the
# fixture verifies its own stamp before any test can act on it.
make_fake_app() { # dir commit [secs] [dirty] [single-process]
    local dir="$1" commit="$2" secs="${3:-300}" dirty="${4:-}" mode="${5:-}"
    mkdir -p "$dir/Contents/MacOS" "$dir/Contents/Resources"
    cat > "$dir/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>PrimeFleet</string>
<key>CFBundleIdentifier</key><string>local.prime-fleet-test</string>
<key>CFBundleName</key><string>PrimeFleetDeployTest</string>
</dict></plist>
EOF
    if [[ "$mode" == single-process ]]; then
        printf '#!/bin/bash\nexec -a "$0" /bin/sleep %s\n' "$secs" > "$dir/Contents/MacOS/PrimeFleet"
    else
        printf '#!/bin/bash\nsleep %s\n' "$secs" > "$dir/Contents/MacOS/PrimeFleet"
    fi
    chmod +x "$dir/Contents/MacOS/PrimeFleet"
    plutil_retry -insert PrimeFleetBuildCommit -string "$commit" "$dir/Contents/Info.plist"
    if [[ -n "$dirty" ]]; then
        plutil_retry -insert PrimeFleetBuildDirty -bool "$dirty" "$dir/Contents/Info.plist"
    fi
    plutil_retry -insert PrimeFleetBuildDate -date "2026-01-02T03:04:05Z" "$dir/Contents/Info.plist"
    local i
    for i in 1 2 3; do
        codesign --force --sign - "$dir" >/dev/null 2>&1 && break
        sleep 0.5
    done
    if [[ "$(plutil_retry -extract PrimeFleetBuildCommit raw -o - "$dir/Contents/Info.plist")" != "$commit" ]]; then
        echo "fixture error: $dir has a wrong or unreadable build stamp" >&2
        exit 3
    fi
}

# An unsigned plist-only bundle (no recording/quit/launch machinery).
make_stamp_only_app() { # dir commit
    local dir="$1" commit="$2"
    mkdir -p "$dir/Contents/MacOS"
    cat > "$dir/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>PrimeFleet</string>
<key>CFBundleIdentifier</key><string>local.prime-fleet-test</string>
</dict></plist>
EOF
    plutil_retry -insert PrimeFleetBuildCommit -string "$commit" "$dir/Contents/Info.plist"
}

# A synthetic git checkout: A (Sources) -> B (docs only) -> C (Sources) on
# main, plus a side commit not on main. origin/main points at C.
setup_fixture_repo() { # dir
    local repo="$1"
    mkdir -p "$repo"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email "deploy-test@example.invalid"
    git -C "$repo" config user.name "Deploy Test"
    mkdir -p "$repo/Sources" "$repo/docs"
    echo a > "$repo/Sources/a.swift"
    git -C "$repo" add -A && git -C "$repo" commit -qm "A: sources"
    echo d > "$repo/docs/d.md"
    git -C "$repo" add -A && git -C "$repo" commit -qm "B: docs only"
    echo s > "$repo/Sources/s.swift"
    git -C "$repo" add -A && git -C "$repo" commit -qm "C: sources"
    git -C "$repo" checkout -q -b side HEAD~2
    echo x > "$repo/Sources/x.swift"
    git -C "$repo" add -A && git -C "$repo" commit -qm "side: sources"
    git -C "$repo" checkout -q main
    git -C "$repo" update-ref refs/remotes/origin/main "$(git -C "$repo" rev-parse HEAD)"
}

# The relaunch stand-in for `open`: records the launch and starts the bundle's
# own executable, so deploy.sh's running-process poll finds it.
cat > "$SANDBOX/fake-open" <<EOF
#!/bin/bash
echo "\$1" >> "$SANDBOX/open.log"
"\$1/Contents/MacOS/PrimeFleet" &
exit 0
EOF
chmod +x "$SANDBOX/fake-open"
rm -f "$SANDBOX/open.log"

# A relaunch stand-in whose first call fails; later calls behave like
# fake-open. Exercises the automatic rollback after a failed launch.
cat > "$SANDBOX/fail-first-open" <<EOF
#!/bin/bash
if [[ ! -e "$SANDBOX/open-failed-once" ]]; then
    touch "$SANDBOX/open-failed-once"
    exit 1
fi
echo "\$1" >> "$SANDBOX/open.log"
"\$1/Contents/MacOS/PrimeFleet" &
exit 0
EOF
chmod +x "$SANDBOX/fail-first-open"

# The quit stand-in for PRIMEFLEET_DEPLOY_QUIT: kills exactly the processes
# whose command line runs the given executable path, then exits 0, so
# deploy.sh's wait-for-exit poll sees them gone immediately — no AppleScript
# latency, no race against a stand-in's natural death. The path is
# regex-escaped and its first character bracketed so pkill can never match
# this script's own command line (which carries the plain path as $1).
cat > "$SANDBOX/fake-quit" <<'EOF'
#!/bin/bash
exe="$1"
pat="$(printf '%s' "$exe" | sed -e 's/[][\.*^$(){}|+?]/\\&/g')"
pat="[${pat:0:1}]${pat:1}"
echo "$exe" >> "$(dirname "$0")/quit.log"
pkill -f "$pat" 2>/dev/null
exit 0
EOF
chmod +x "$SANDBOX/fake-quit"
rm -f "$SANDBOX/quit.log"

# Per-test env, applied through deploy.sh's documented overrides.
D_DEST=""
D_APP=""
D_REPO="$SANDBOX/repo"
D_STATE=""
D_TMP="$SANDBOX/tmp"
D_OPEN="$SANDBOX/fake-open"
D_QUIT="$SANDBOX/fake-quit"
D_PATH_PREPEND=""
D_RECORD_AT_PROMPT=""
D_CLOSE_PTY=0
OUT=""
RC=0
run_deploy() { # args...
    mkdir -p "$D_TMP"
    local -a runner=(bash "$DEPLOY")
    if [[ -n "$D_RECORD_AT_PROMPT" ]]; then
        runner=(python3 "$SANDBOX/record-at-prompt.py" "$D_RECORD_AT_PROMPT" "${runner[@]}")
    elif [[ "$D_CLOSE_PTY" == 1 ]]; then
        runner=(python3 "$SANDBOX/close-copy-pty.py" "${runner[@]}")
    fi
    set +e
    OUT="$(env \
        PRIMEFLEET_DEPLOY_SKIP_BUILD=1 \
        PRIMEFLEET_DEPLOY_DEST="$D_DEST" \
        PRIMEFLEET_DEPLOY_APP="$D_APP" \
        PRIMEFLEET_DEPLOY_REPO="$D_REPO" \
        PRIME_FLEET_STATE="$D_STATE" \
        PRIMEFLEET_DEPLOY_OPEN="$D_OPEN" \
        PRIMEFLEET_DEPLOY_QUIT="$D_QUIT" \
        TMPDIR="$D_TMP" \
        PATH="${D_PATH_PREPEND:+$D_PATH_PREPEND:}$PATH" \
        "${runner[@]}" "$@" < /dev/null 2>&1)"
    RC=$?
    set -e
}

installed_commit() {
    plutil_retry -extract PrimeFleetBuildCommit raw -o - "$1/Contents/Info.plist" || true
}

# Log reads that explain themselves when the log is missing (one flaky run
# hit an assert over a missing open.log with no way to tell why from the log).
open_log() {
    if [[ -f "$SANDBOX/open.log" ]]; then
        cat "$SANDBOX/open.log"
    else
        echo "(no open.log yet)"
    fi
}
quit_log() {
    if [[ -f "$SANDBOX/quit.log" ]]; then
        cat "$SANDBOX/quit.log"
    else
        echo "(no quit.log yet)"
    fi
}

# Kill the stand-in processes whose command line runs exactly this
# executable path (the same regex-escape + first-character-bracket trick as
# fake-quit, so the pkill never matches this harness's own command lines).
kill_exe() { # exe-path
    local pat
    pat="$(printf '%s' "$1" | sed -e 's/[][\.*^$(){}|+?]/\\&/g')"
    pat="[${pat:0:1}]${pat:1}"
    pkill -f "$pat" 2>/dev/null || true
}
kill_installed() { # per-test cleanup of stand-ins at the current install path
    [[ -n "${D_DEST:-}" ]] || return 0
    [[ -d "$D_DEST/PrimeFleet.app" ]] || return 0
    kill_exe "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
}

# A process is running at exactly this executable path (same whole-word
# command-line check deploy.sh uses), for restart assertions.
proc_at() { # name exe — the process may still be spawning under load, so poll
    local tries pid cmdline token found=0
    for tries in $(seq 1 20); do
        found=0
        for pid in $(pgrep -f "$2" 2>/dev/null || true); do
            cmdline="$(ps -p "$pid" -o command= 2>/dev/null || true)"
            for token in $cmdline; do
                if [[ "$token" == "$2" ]]; then found=1; break 2; fi
            done
        done
        if [[ "$found" == 1 ]]; then break; fi
        sleep 0.5
    done
    if [[ "$found" == 1 ]]; then pass "$1"; else fail "$1" "no process at $2"; fi
}
proc_absent() { # name exe
    local pid cmdline token found=0
    for pid in $(pgrep -f "$2" 2>/dev/null || true); do
        cmdline="$(ps -p "$pid" -o command= 2>/dev/null || true)"
        for token in $cmdline; do
            if [[ "$token" == "$2" ]]; then found=1; break 2; fi
        done
    done
    if [[ "$found" == 0 ]]; then pass "$1"; else fail "$1" "unexpected process at $2"; fi
}

# --- group 0: argument handling ---------------------------------------------

echo "group 0: argument handling"
set +e
OUT="$(bash "$DEPLOY" --bogus 2>&1)"; RC=$?
OUT2="$(bash "$DEPLOY" --yes --status 2>&1)"; RC2=$?
OUT3="$(bash "$DEPLOY" --status --rollback 2>&1)"; RC3=$?
set -e
assert_eq "unknown argument exits 2" 2 "$RC"
assert_contains "unknown argument usage" "$OUT" "usage:"
assert_eq "--yes --status exits 2" 2 "$RC2"
assert_eq "--status --rollback exits 2" 2 "$RC3"

# --- group 1: --status --------------------------------------------------------

echo "group 1: --status"
REPO="$SANDBOX/repo"
setup_fixture_repo "$REPO"
A="$(git -C "$REPO" rev-parse main~2)"
C="$(git -C "$REPO" rev-parse main)"
SIDE="$(git -C "$REPO" rev-parse side)"

D_DEST="$SANDBOX/g1/none"; mkdir -p "$D_DEST"
run_deploy --status
assert_eq "no install: exit 0" 0 "$RC"
assert_contains "no install: says so" "$OUT" "No installed PrimeFleet.app"

D_DEST="$SANDBOX/g1/nostamp"; mkdir -p "$D_DEST"
make_stamp_only_app "$D_DEST/PrimeFleet.app" ""
run_deploy --status
assert_eq "no stamp: exit 0" 0 "$RC"
assert_contains "no stamp: says older build" "$OUT" "no build stamp"

D_DEST="$SANDBOX/g1/local"; mkdir -p "$D_DEST"
make_stamp_only_app "$D_DEST/PrimeFleet.app" "local build"
run_deploy --status
assert_eq "local build stamp: exit 0" 0 "$RC"
assert_contains "local build stamp: reported" "$OUT" "Provenance: local build"

D_DEST="$SANDBOX/g1/garbage"; mkdir -p "$D_DEST"
make_stamp_only_app "$D_DEST/PrimeFleet.app" "not-a-commit"
run_deploy --status
assert_eq "garbage stamp: exit 0" 0 "$RC"
assert_contains "garbage stamp: local build" "$OUT" "local build"

D_DEST="$SANDBOX/g1/side"; mkdir -p "$D_DEST"
make_stamp_only_app "$D_DEST/PrimeFleet.app" "$SIDE"
run_deploy --status
assert_eq "not an ancestor: exit 0" 0 "$RC"
assert_contains "not an ancestor: local build" "$OUT" "not an ancestor of origin/main"

D_DEST="$SANDBOX/g1/behind"; mkdir -p "$D_DEST"
make_stamp_only_app "$D_DEST/PrimeFleet.app" "$A"
run_deploy --status
assert_eq "behind: exit 0" 0 "$RC"
assert_contains "behind: counts only Sources commits" "$OUT" "1 app-source commit(s) behind origin/main"

D_DEST="$SANDBOX/g1/current"; mkdir -p "$D_DEST"
make_stamp_only_app "$D_DEST/PrimeFleet.app" "$C"
run_deploy --status
assert_eq "current: exit 0" 0 "$RC"
assert_contains "current: up to date" "$OUT" "Up to date with origin/main"

# main fallback when no origin/main exists
REPO2="$SANDBOX/repo2"
setup_fixture_repo "$REPO2"
git -C "$REPO2" update-ref -d refs/remotes/origin/main
A2="$(git -C "$REPO2" rev-parse main~2)"
D_REPO="$REPO2"
D_DEST="$SANDBOX/g1/fallback"; mkdir -p "$D_DEST"
make_stamp_only_app "$D_DEST/PrimeFleet.app" "$A2"
run_deploy --status
assert_eq "main fallback: exit 0" 0 "$RC"
assert_contains "main fallback: counts against main" "$OUT" "behind main"
D_REPO="$REPO"

# --- group 2: fresh install ---------------------------------------------------

echo "group 2: fresh install"
D_DEST="$SANDBOX/g2/apps"; mkdir -p "$D_DEST"
D_APP="$SANDBOX/g2/new/PrimeFleet.app"
make_fake_app "$D_APP" "$A"
D_STATE="$SANDBOX/g2/state/state.json"
mkdir -p "$SANDBOX/g2/state" "$SANDBOX/g2/clips"
printf '{"voiceClipsDirectory": "%s"}' "$SANDBOX/g2/clips" > "$D_STATE"
printf '{"clips": []}' > "$SANDBOX/g2/clips/index.json"
D_TMP="$SANDBOX/g2/tmp"
run_deploy --yes
assert_eq "fresh install: exit 0" 0 "$RC"
assert_eq "fresh install: stamp in place" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "fresh install: no bundle backup" "$D_DEST/PrimeFleet.app.bak"
assert_exists "fresh install: state backup" "$D_STATE.deploy-backup"
assert_exists "fresh install: index backup" "$SANDBOX/g2/clips/index.json.deploy-backup"
assert_contains "fresh install: skipped DR check" "$OUT" "first deploy"
assert_contains "fresh install: recording check skipped" "$OUT" "recording check skipped"
assert_contains "fresh install: relaunched" "$(open_log)" "$D_DEST/PrimeFleet.app"
kill_installed

# no state file at all: deploys with a note, no state backup
D_DEST="$SANDBOX/g2b/apps"; mkdir -p "$D_DEST"
D_APP="$SANDBOX/g2b/new/PrimeFleet.app"
make_fake_app "$D_APP" "$A"
D_STATE="$SANDBOX/g2b/state/state.json"
D_TMP="$SANDBOX/g2b/tmp"
run_deploy --yes
assert_eq "no state: exit 0" 0 "$RC"
assert_contains "no state: noted" "$OUT" "no state file"
assert_missing "no state: no backup file" "$D_STATE.deploy-backup"
kill_installed

# --- group 3: swap ------------------------------------------------------------

echo "group 3: swap"
D_DEST="$SANDBOX/g3/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g3/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g3/state/state.json"
mkdir -p "$SANDBOX/g3/state" "$SANDBOX/g3/clips"
printf '{"voiceClipsDirectory": "%s"}' "$SANDBOX/g3/clips" > "$D_STATE"
printf '{"clips": []}' > "$SANDBOX/g3/clips/index.json"
D_TMP="$SANDBOX/g3/tmp"
run_deploy --yes
assert_eq "swap: exit 0" 0 "$RC"
assert_eq "swap: new stamp installed" "$C" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_exists "swap: bundle backup exists" "$D_DEST/PrimeFleet.app.bak"
assert_eq "swap: backup is the old build" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app.bak")"
if [[ "$D_DEST/PrimeFleet.app.bak" == *.app ]]; then
    fail "swap: backup name is not launchable"
else
    pass "swap: backup name is not launchable"
fi
assert_exists "swap: state backup" "$D_STATE.deploy-backup"
assert_exists "swap: index backup" "$SANDBOX/g3/clips/index.json.deploy-backup"
assert_contains "swap: both-ad-hoc DR warning" "$OUT" "ad-hoc"
kill_installed

# --- group 4: failed swap moves back -------------------------------------------

echo "group 4: failed swap moves back"
# 4a: bundle valid for codesign -d but tampered after signing, so the
# post-copy codesign --verify fails and the previous bundle must return.
D_DEST="$SANDBOX/g4/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g4/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
printf 'tampered' >> "$D_APP/Contents/MacOS/PrimeFleet"
D_STATE="$SANDBOX/g4/state/state.json"
mkdir -p "$SANDBOX/g4/state" "$SANDBOX/g4/clips"
printf '{"voiceClipsDirectory": "%s"}' "$SANDBOX/g4/clips" > "$D_STATE"
printf '{"clips": []}' > "$SANDBOX/g4/clips/index.json"
D_TMP="$SANDBOX/g4/tmp"
run_deploy --yes
assert_eq "tampered bundle: deploy fails" 1 "$RC"
assert_contains "tampered bundle: says verification failed" "$OUT" "failed verification"
assert_contains "tampered bundle: says restored" "$OUT" "restored"
assert_eq "tampered bundle: old app back in place" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "tampered bundle: backup consumed by move-back" "$D_DEST/PrimeFleet.app.bak"
assert_exists "tampered bundle: data backups still made" "$D_STATE.deploy-backup"

# 4b: new bundle with no executable: aborts at the DR read, before any change.
D_DEST="$SANDBOX/g4b/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g4b/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
rm -rf "$D_APP/Contents/MacOS"
codesign --force --sign - "$D_APP" >/dev/null 2>&1 || true
D_STATE="$SANDBOX/g4b/state/state.json"
D_TMP="$SANDBOX/g4b/tmp"
run_deploy --yes
assert_eq "missing executable: deploy fails" 1 "$RC"
assert_contains "missing executable: DR read failure" "$OUT" "designated requirement"
assert_eq "missing executable: old app untouched" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "missing executable: no backup created" "$D_DEST/PrimeFleet.app.bak"
assert_missing "missing executable: no state backup" "$D_STATE.deploy-backup"

# --- group 5: active recording --------------------------------------------------

echo "group 5: active recording"
# 5a: a process at the installed app path holds an open voice wav: abort
# before any change.
D_DEST="$SANDBOX/g5/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g5/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g5/state/state.json"
mkdir -p "$SANDBOX/g5/state"
D_TMP="$SANDBOX/g5/tmp"
mkdir -p "$D_TMP"
touch "$D_TMP/primefleet-voice-float-77.wav"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" 3<"$D_TMP/primefleet-voice-float-77.wav" &
DUMMY=$!
sleep 0.5
run_deploy --yes
assert_eq "recording active: deploy fails" 1 "$RC"
assert_contains "recording active: names the open file" "$OUT" "primefleet-voice-float-77.wav"
assert_contains "recording active: refuses" "$OUT" "Refusing to deploy"
assert_eq "recording active: old app untouched" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "recording active: no backup" "$D_DEST/PrimeFleet.app.bak"
assert_missing "recording active: no state backup" "$D_STATE.deploy-backup"
disown "$DUMMY" 2>/dev/null || true
kill "$DUMMY" 2>/dev/null || true

# 5b: same running process, no open voice file: proceeds. The quit goes
# through the fake-quit override, so the running stand-in dies on demand and
# the quit poll is deterministic (no AppleScript latency, no natural-death
# race).
D_DEST="$SANDBOX/g5b/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g5b/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g5b/state/state.json"
D_TMP="$SANDBOX/g5b/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
run_deploy --yes
assert_eq "no open voice file: exit 0" 0 "$RC"
assert_contains "no open voice file: recording check passed" "$OUT" "No active voice recording"
assert_eq "no open voice file: new stamp installed" "$C" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_contains "no open voice file: quit override used" "$(quit_log)" \
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 5c: app not running, but a stale float wav sits in TMPDIR: logged, proceeds.
D_DEST="$SANDBOX/g5c/apps"; mkdir -p "$D_DEST"
D_APP="$SANDBOX/g5c/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g5c/state/state.json"
D_TMP="$SANDBOX/g5c/tmp"
mkdir -p "$D_TMP"
touch "$D_TMP/primefleet-voice-float-stale.wav"
run_deploy --yes
assert_eq "stale marker: exit 0" 0 "$RC"
assert_contains "stale marker: logged as leftover" "$OUT" "leftover"
assert_contains "stale marker: continuing" "$OUT" "continuing"
kill_installed

# 5d: the ONE test of the default quit path's fallback — no quit override,
# so deploy.sh tries AppleScript, the fake app does not answer it, and the
# deploy must wait for the stand-in to exit on its own inside the 30 s
# window, then proceed. The stand-in is short-lived (8 s) so the window
# holds even under heavy machine load.
D_DEST="$SANDBOX/g5d/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 8
D_APP="$SANDBOX/g5d/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g5d/state/state.json"
D_TMP="$SANDBOX/g5d/tmp"
D_QUIT=""
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
SECONDS=0
run_deploy --yes
FALLBACK_ELAPSED=$SECONDS
D_QUIT="$SANDBOX/fake-quit"
assert_eq "quit fallback: exit 0" 0 "$RC"
assert_contains "quit fallback: quit acknowledged" "$OUT" "quit cleanly"
assert_eq "quit fallback: new stamp installed" "$C" "$(installed_commit "$D_DEST/PrimeFleet.app")"
if (( FALLBACK_ELAPSED >= 6 )); then
    pass "quit fallback: waited for the stand-in (${FALLBACK_ELAPSED}s)"
else
    fail "quit fallback: waited for the stand-in" "deploy finished in ${FALLBACK_ELAPSED}s"
fi
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 5e: exact process matching works when the installed executable path has
# a space. The stale-file heuristic cannot cause this refusal (not in TMPDIR).
D_DEST="$SANDBOX/g5e/test apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 300 "" single-process
D_APP="$SANDBOX/g5e/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C" 300 "" single-process
D_STATE="$SANDBOX/g5e/state/state.json"
D_TMP="$SANDBOX/g5e/tmp"
VOICE="$SANDBOX/g5e/primefleet-voice-space.wav"
touch "$VOICE"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" 3<"$VOICE" &
DUMMY=$!
sleep 0.5
run_deploy --yes
assert_eq "space in install path: active recording aborts" 1 "$RC"
assert_contains "space in install path: names voice file" "$OUT" "$VOICE"
assert_eq "space in install path: old bundle unchanged" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
kill "$DUMMY" 2>/dev/null || true

# A command that merely has the executable path as an argument is not the
# app, even if it has a recording open. Confirm with the same spaced path.
tail -f "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" 3<"$VOICE" >/dev/null &
DUMMY=$!
sleep 0.5
run_deploy --yes
assert_eq "path as argument: deploy continues" 0 "$RC"
assert_contains "path as argument: recording check skipped" "$OUT" "recording check skipped"
assert_absent "path as argument: app not asked to quit" "$(quit_log)" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 5f: a failed lsof is visible and does not masquerade as a completed check.
mkdir -p "$SANDBOX/nolsof"
printf '#!/bin/bash\nexit 1\n' > "$SANDBOX/nolsof/lsof"
chmod +x "$SANDBOX/nolsof/lsof"
D_DEST="$SANDBOX/g5f/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 300 "" single-process
D_APP="$SANDBOX/g5f/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C" 300 "" single-process
D_STATE="$SANDBOX/g5f/state/state.json"
D_TMP="$SANDBOX/g5f/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
D_PATH_PREPEND="$SANDBOX/nolsof"
run_deploy --yes
D_PATH_PREPEND=""
assert_eq "failed lsof: deploy continues" 0 "$RC"
assert_contains "failed lsof: warns about recording check" "$OUT" "Warning: recording check failed (lsof"
assert_absent "failed lsof: does not claim recording check passed" "$OUT" "No active voice recording"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# --- group 6: draft confirmation -------------------------------------------------

echo "group 6: draft confirmation"
D_DEST="$SANDBOX/g6/apps"; mkdir -p "$D_DEST"
D_APP="$SANDBOX/g6/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g6/state/state.json"
D_TMP="$SANDBOX/g6/tmp"
run_deploy
assert_eq "no --yes, no TTY: deploy fails" 1 "$RC"
assert_contains "no --yes, no TTY: draft warning shown" "$OUT" "drafts are memory-only"
assert_contains "no --yes, no TTY: aborts" "$OUT" "aborting before any change"
assert_missing "no --yes, no TTY: nothing installed" "$D_DEST/PrimeFleet.app"
assert_missing "no --yes, no TTY: no backup" "$D_DEST/PrimeFleet.app.bak"

# Exercise the real interactive confirmation using a pseudo-terminal. The
# same stand-in is idle for the first check, then opens the voice file while
# deploy waits for a reply. Its acknowledgement makes the race deterministic.
cat > "$SANDBOX/record-at-prompt.py" <<'PY'
import os
import pty
import select
import subprocess
import sys
import time

voice_file, *command = sys.argv[1:]
exe = os.path.join(os.environ["PRIMEFLEET_DEPLOY_DEST"], "PrimeFleet.app/Contents/MacOS/PrimeFleet")


def read_through(pipe, token):
    output = b""
    deadline = time.monotonic() + 30
    while token not in output:
        if not select.select([pipe], [], [], max(0, deadline - time.monotonic()))[0]:
            raise RuntimeError(f"timed out waiting for {token!r} after {output!r}")
        chunk = os.read(pipe.fileno(), 4096)
        if not chunk:
            raise RuntimeError(f"process exited before {token!r}: {output!r}")
        output += chunk
    return output


with subprocess.Popen([exe, voice_file], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as recorder:
    master, slave = pty.openpty()
    try:
        read_through(recorder.stdout, b"idle\n")
        with subprocess.Popen(command, stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as deploy:
            try:
                before = read_through(deploy.stdout, b"Continue with the swap? [y/N]")
                recorder.stdin.write(b"record\n")
                recorder.stdin.flush()
                read_through(recorder.stdout, b"recording\n")
                os.write(master, b"y\n")
                after, _ = deploy.communicate(timeout=30)
                sys.stdout.buffer.write(before + after)
                status = deploy.returncode
            finally:
                if deploy.poll() is None:
                    deploy.terminate()
    finally:
        os.close(master)
        os.close(slave)
        recorder.stdin.close()
sys.exit(status)
PY
D_DEST="$SANDBOX/g6b/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
cat > "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" <<'SH'
#!/bin/bash
printf 'idle\n'
read -r trigger || exit 0
exec 3<"$1"
printf 'recording\n'
read -r trigger
SH
codesign --force --sign - "$D_DEST/PrimeFleet.app" >/dev/null 2>&1
make_fake_app "$D_DEST/PrimeFleet.app.bak" "$C"
D_APP="$SANDBOX/g6b/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g6b/state/state.json"
D_TMP="$SANDBOX/g6b/tmp"
D_RECORD_AT_PROMPT="$SANDBOX/g6b/primefleet-voice-prompt.wav"
touch "$D_RECORD_AT_PROMPT"
for flow in deploy rollback; do
    flow_args=()
    if [[ "$flow" == rollback ]]; then flow_args=(--rollback); fi
    run_deploy ${flow_args[@]+"${flow_args[@]}"}
    assert_eq "$flow recording at prompt: fails" 1 "$RC"
    assert_contains "$flow recording at prompt: initial check passed" "$OUT" "No active voice recording"
    assert_contains "$flow recording at prompt: detects new recording" "$OUT" "active voice recording (open file"
    assert_contains "$flow recording at prompt: names the open file" "$OUT" "primefleet-voice-prompt.wav"
    assert_absent "$flow recording at prompt: app not asked to quit" "$(quit_log)" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
    assert_eq "$flow recording at prompt: installed bundle untouched" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
    assert_eq "$flow recording at prompt: backup untouched" "$C" "$(installed_commit "$D_DEST/PrimeFleet.app.bak")"
done
D_RECORD_AT_PROMPT=""

# --- group 7: rollback -----------------------------------------------------------

echo "group 7: rollback"
D_DEST="$SANDBOX/g7/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$C"
make_fake_app "$D_DEST/PrimeFleet.app.bak" "$A"
D_APP="$SANDBOX/g7/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g7/state/state.json"
mkdir -p "$SANDBOX/g7/state" "$SANDBOX/g7/clips"
printf '{"voiceClipsDirectory": "%s"}' "$SANDBOX/g7/clips" > "$D_STATE"
printf '{"clips": []}' > "$SANDBOX/g7/clips/index.json"
printf 'STATE-BACKUP-SENTINEL' > "$D_STATE.deploy-backup"
printf 'INDEX-BACKUP-SENTINEL' > "$SANDBOX/g7/clips/index.json.deploy-backup"
D_TMP="$SANDBOX/g7/tmp"
run_deploy --rollback --yes
assert_eq "rollback: exit 0" 0 "$RC"
assert_eq "rollback: backup bundle restored" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "rollback: backup consumed" "$D_DEST/PrimeFleet.app.bak"
assert_missing "rollback: staging cleaned up" "$D_DEST/PrimeFleet.app.rollback-staging"
assert_eq "rollback: state backup untouched" "STATE-BACKUP-SENTINEL" "$(cat "$D_STATE.deploy-backup")"
assert_eq "rollback: index backup untouched" "INDEX-BACKUP-SENTINEL" "$(cat "$SANDBOX/g7/clips/index.json.deploy-backup")"
assert_contains "rollback: live state untouched" "$(cat "$D_STATE")" '"voiceClipsDirectory"'
assert_contains "rollback: says backups left in place" "$OUT" "intentionally left in place"
assert_contains "rollback: relaunched" "$(open_log)" "$D_DEST/PrimeFleet.app"
kill_installed

# missing .bak: exit 1, nothing changed
D_DEST="$SANDBOX/g7b/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$C"
D_APP="$SANDBOX/g7b/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g7b/state/state.json"
D_TMP="$SANDBOX/g7b/tmp"
run_deploy --rollback --yes
assert_eq "no backup: rollback fails" 1 "$RC"
assert_contains "no backup: says nothing to roll back" "$OUT" "nothing to roll back"
assert_eq "no backup: installed untouched" "$C" "$(installed_commit "$D_DEST/PrimeFleet.app")"

# --- group 8: abort and relaunch semantics ---------------------------------------

echo "group 8: abort and relaunch semantics"

# 8a: the installed bundle carries a custom (non-ad-hoc) designated
# requirement while the new build is ad-hoc signed: the deploy aborts at the
# DR comparison, which runs before the quit, so the machine is unchanged and
# the running app is never asked to quit.
D_DEST="$SANDBOX/g8/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
codesign --force --sign - -r='designated => identifier "other"' \
    "$D_DEST/PrimeFleet.app" >/dev/null 2>&1
D_APP="$SANDBOX/g8/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8/state/state.json"
mkdir -p "$SANDBOX/g8/state"
D_TMP="$SANDBOX/g8/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
run_deploy --yes
assert_eq "DR mismatch: deploy fails" 1 "$RC"
assert_contains "DR mismatch: refuses" "$OUT" "Refusing to deploy"
assert_contains "DR mismatch: names the identity change" "$OUT" "code-signing identity changed"
assert_eq "DR mismatch: old app untouched" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "DR mismatch: no bundle backup" "$D_DEST/PrimeFleet.app.bak"
assert_missing "DR mismatch: no state backup" "$D_STATE.deploy-backup"
proc_at "DR mismatch: app still running, no quit attempted" \
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
disown "$DUMMY" 2>/dev/null || true
kill "$DUMMY" 2>/dev/null || true

# 8b: the app is running and quits, then the swap fails (the tampered new
# bundle passes the DR read but fails post-copy verification): the previous
# bundle is restored and the app is restarted from it.
D_DEST="$SANDBOX/g8b/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g8b/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
printf 'tampered' >> "$D_APP/Contents/MacOS/PrimeFleet"
D_STATE="$SANDBOX/g8b/state/state.json"
mkdir -p "$SANDBOX/g8b/state"
D_TMP="$SANDBOX/g8b/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
run_deploy --yes
assert_eq "post-quit swap failure: deploy fails" 1 "$RC"
assert_contains "post-quit swap failure: says verification failed" "$OUT" "failed verification"
assert_contains "post-quit swap failure: says restored" "$OUT" "previous bundle restored"
assert_contains "post-quit swap failure: says restarted" "$OUT" "Restarted the app"
assert_eq "post-quit swap failure: old app back in place" "$A" \
    "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "post-quit swap failure: backup consumed" "$D_DEST/PrimeFleet.app.bak"
sleep 0.5
proc_at "post-quit swap failure: old app running again" \
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
disown "$DUMMY" 2>/dev/null || true
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8c: the relaunch of the swapped-in bundle fails (the open stand-in fails its
# first call): automatic rollback restores the old bundle and relaunches it.
D_DEST="$SANDBOX/g8c/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g8c/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8c/state/state.json"
mkdir -p "$SANDBOX/g8c/state"
D_TMP="$SANDBOX/g8c/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
rm -f "$SANDBOX/open-failed-once"
D_OPEN="$SANDBOX/fail-first-open"
run_deploy --yes
D_OPEN="$SANDBOX/fake-open"
assert_eq "failed launch: deploy fails" 1 "$RC"
assert_contains "failed launch: says rolling back" "$OUT" "rolling back automatically"
assert_contains "failed launch: says relaunched" "$OUT" "rolled back to the previous bundle and relaunched"
assert_eq "failed launch: old bundle back in place" "$A" \
    "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "failed launch: backup consumed" "$D_DEST/PrimeFleet.app.bak"
proc_at "failed launch: old app running again" \
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
disown "$DUMMY" 2>/dev/null || true
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8d: the state backup cannot be written (read-only state directory): a loud
# warning, never an abort; the swap happens and the deploy succeeds.
D_DEST="$SANDBOX/g8d/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g8d/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8d/state/state.json"
mkdir -p "$SANDBOX/g8d/state" "$SANDBOX/g8d/clips"
printf '{"voiceClipsDirectory": "%s"}' "$SANDBOX/g8d/clips" > "$D_STATE"
printf '{"clips": []}' > "$SANDBOX/g8d/clips/index.json"
chmod 555 "$SANDBOX/g8d/state"
D_TMP="$SANDBOX/g8d/tmp"
run_deploy --yes
chmod 755 "$SANDBOX/g8d/state"
assert_eq "unreadable state dir: deploy continues" 0 "$RC"
assert_contains "unreadable state dir: warns about the state backup" "$OUT" \
    "could not back up the state file"
assert_missing "unreadable state dir: no state backup file" "$D_STATE.deploy-backup"
assert_exists "unreadable state dir: index backup still made" \
    "$SANDBOX/g8d/clips/index.json.deploy-backup"
assert_eq "unreadable state dir: swap happened" "$C" \
    "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_contains "unreadable state dir: relaunched" "$(open_log)" \
    "$D_DEST/PrimeFleet.app"
kill_installed

# 8e: state.json carries a NON-STRING voiceClipsDirectory (the number 5).
# The app treats a wrongly-typed value as nil and uses the default directory;
# the deploy lookup must do the same: the deploy proceeds and the default
# voice-clips/index.json next to the state file is backed up.
D_DEST="$SANDBOX/g8e/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g8e/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8e/state/state.json"
mkdir -p "$SANDBOX/g8e/state/voice-clips"
printf '{"voiceClipsDirectory": 5}' > "$D_STATE"
printf '{"clips": []}' > "$SANDBOX/g8e/state/voice-clips/index.json"
D_TMP="$SANDBOX/g8e/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
run_deploy --yes
assert_eq "non-string clip dir: deploy proceeds" 0 "$RC"
assert_contains "non-string clip dir: default index backed up" "$OUT" \
    "Backed up clip index: $SANDBOX/g8e/state/voice-clips/index.json"
assert_exists "non-string clip dir: default index backup file" \
    "$SANDBOX/g8e/state/voice-clips/index.json.deploy-backup"
assert_eq "non-string clip dir: new stamp installed" "$C" \
    "$(installed_commit "$D_DEST/PrimeFleet.app")"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8f: the clip-index lookup itself fails (python3 resolves to a failing stub
# through a PATH prepend): a warning, never an abort; the deploy continues
# with the default voice-clips directory next to the state file and still
# backs up its index (the configured directory in this state is a decoy that
# must be ignored by the fallback).
mkdir -p "$SANDBOX/nopython"
printf '#!/bin/bash\necho "python3 stub: failing on purpose" >&2\nexit 1\n' \
    > "$SANDBOX/nopython/python3"
chmod +x "$SANDBOX/nopython/python3"
D_DEST="$SANDBOX/g8f/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g8f/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8f/state/state.json"
mkdir -p "$SANDBOX/g8f/state/voice-clips"
printf '{"voiceClipsDirectory": "%s"}' "$SANDBOX/g8f/clips" > "$D_STATE"
printf '{"clips": []}' > "$SANDBOX/g8f/state/voice-clips/index.json"
D_TMP="$SANDBOX/g8f/tmp"
D_PATH_PREPEND="$SANDBOX/nopython"
run_deploy --yes
D_PATH_PREPEND=""
assert_eq "failed clip lookup: deploy continues" 0 "$RC"
assert_contains "failed clip lookup: warns" "$OUT" "could not resolve the clip index path"
assert_contains "failed clip lookup: default index backed up" "$OUT" \
    "Backed up clip index: $SANDBOX/g8f/state/voice-clips/index.json"
assert_exists "failed clip lookup: default index backup file" \
    "$SANDBOX/g8f/state/voice-clips/index.json.deploy-backup"
kill_installed

# 8g: the install directory is read-only, so the move-aside in swap_bundles
# fails AFTER the polite quit (review case b): exit 1, the old bundle still
# in place, and the abort trap restarts it.
D_DEST="$SANDBOX/g8g/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A"
D_APP="$SANDBOX/g8g/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8g/state/state.json"
D_TMP="$SANDBOX/g8g/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
chmod 555 "$D_DEST"
run_deploy --yes
chmod 755 "$D_DEST"
assert_eq "read-only dest: deploy fails" 1 "$RC"
assert_eq "read-only dest: old bundle still in place" "$A" \
    "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "read-only dest: no backup made" "$D_DEST/PrimeFleet.app.bak"
assert_contains "read-only dest: trap says restarted" "$OUT" \
    "Restarted the app from the installed bundle: $D_DEST/PrimeFleet.app"
sleep 0.5
proc_at "read-only dest: old app running again" \
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8h: the same read-only install directory against --rollback: the move to
# the staging name fails after the quit (review case c); exit 1, the current
# bundle and the backup both stay in place, and the abort trap restarts the
# current bundle. Scenario 8k covers the trap's restore-from-staging branch
# with an mv stand-in that lets the initial staging move succeed.
D_DEST="$SANDBOX/g8h/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$C"
make_fake_app "$D_DEST/PrimeFleet.app.bak" "$A"
D_APP="$SANDBOX/g8h/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8h/state/state.json"
D_TMP="$SANDBOX/g8h/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
chmod 555 "$D_DEST"
run_deploy --rollback --yes
chmod 755 "$D_DEST"
assert_eq "rollback read-only dest: fails" 1 "$RC"
assert_eq "rollback read-only dest: current bundle stays" "$C" \
    "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_eq "rollback read-only dest: backup stays" "$A" \
    "$(installed_commit "$D_DEST/PrimeFleet.app.bak")"
assert_missing "rollback read-only dest: no staging left" "$D_DEST/PrimeFleet.app.rollback-staging"
assert_contains "rollback read-only dest: trap says restarted" "$OUT" \
    "Restarted the app from the installed bundle: $D_DEST/PrimeFleet.app"
sleep 0.5
proc_at "rollback read-only dest: current app running again" \
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8i: the backup bundle is immutable (uchg), so --rollback moves the current
# bundle to staging but cannot restore the backup: the staged bundle returns
# to the install path and the abort trap restarts it.
D_DEST="$SANDBOX/g8i/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$C"
make_fake_app "$D_DEST/PrimeFleet.app.bak" "$A"
chflags uchg "$D_DEST/PrimeFleet.app.bak"
D_APP="$SANDBOX/g8i/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8i/state/state.json"
D_TMP="$SANDBOX/g8i/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
run_deploy --rollback --yes
chflags nouchg "$D_DEST/PrimeFleet.app.bak" 2>/dev/null || true
assert_eq "immutable backup: rollback fails" 1 "$RC"
assert_contains "immutable backup: says could not restore" "$OUT" \
    "could not restore the backup bundle"
assert_eq "immutable backup: staged bundle returned" "$C" \
    "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_eq "immutable backup: backup untouched" "$A" \
    "$(installed_commit "$D_DEST/PrimeFleet.app.bak")"
assert_missing "immutable backup: staging cleaned up" "$D_DEST/PrimeFleet.app.rollback-staging"
assert_contains "immutable backup: trap says restarted" "$OUT" \
    "Restarted the app from the installed bundle: $D_DEST/PrimeFleet.app"
sleep 0.5
proc_at "immutable backup: current app running again" \
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8j: no installed bundle and an immutable backup: --rollback cannot move the
# backup into place and nothing is staged, so the abort trap attempts the
# restore from the backup itself, fails, and reports it — the original error
# and the nonzero exit stay untouched.
D_DEST="$SANDBOX/g8j/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app.bak" "$A"
chflags uchg "$D_DEST/PrimeFleet.app.bak"
D_APP="$SANDBOX/g8j/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C"
D_STATE="$SANDBOX/g8j/state/state.json"
D_TMP="$SANDBOX/g8j/tmp"
run_deploy --rollback --yes
chflags nouchg "$D_DEST/PrimeFleet.app.bak" 2>/dev/null || true
assert_eq "no install, immutable backup: fails" 1 "$RC"
assert_contains "no install, immutable backup: trap restore warning" "$OUT" \
    "Warning: could not restore the bundle to $D_DEST/PrimeFleet.app; it is still at $D_DEST/PrimeFleet.app.bak"
assert_missing "no install, immutable backup: nothing installed" "$D_DEST/PrimeFleet.app"
assert_exists "no install, immutable backup: backup still there" "$D_DEST/PrimeFleet.app.bak"

# 8k: the staging move succeeds, the move of .bak into the install path
# fails, and the first attempt to move the staged bundle back also fails.
# Only the trap's retry can put that staged bundle back in place.
mkdir -p "$SANDBOX/fail-rollback-mv"
cat > "$SANDBOX/fail-rollback-mv/mv" <<'SH'
#!/bin/bash
case "$1" in
    *.app.bak) exit 1 ;;
    *.app.rollback-staging)
        marker="$(dirname "$0")/failed-once"
        if [[ ! -e "$marker" ]]; then
            touch "$marker"
            exit 1
        fi ;;
esac
exec /bin/mv "$@"
SH
chmod +x "$SANDBOX/fail-rollback-mv/mv"
D_DEST="$SANDBOX/g8k/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$C" 300 "" single-process
make_fake_app "$D_DEST/PrimeFleet.app.bak" "$A" 300 "" single-process
D_STATE="$SANDBOX/g8k/state/state.json"
D_TMP="$SANDBOX/g8k/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
D_PATH_PREPEND="$SANDBOX/fail-rollback-mv"
run_deploy --rollback --yes
D_PATH_PREPEND=""
assert_eq "rollback with failed move-back: fails" 1 "$RC"
assert_contains "rollback with failed move-back: trap restored staging" "$OUT" \
    "Abort recovery: previous bundle restored from $D_DEST/PrimeFleet.app.rollback-staging"
assert_eq "rollback with failed move-back: installed stamp" "$C" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_eq "rollback with failed move-back: original backup stays" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app.bak")"
assert_missing "rollback with failed move-back: no staging left" "$D_DEST/PrimeFleet.app.rollback-staging"
proc_at "rollback with failed move-back: previous app restarted" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8l: interrupt the parent deploy shell from a cp stand-in, after writing a
# partial bundle at the final install path. Return success from cp so only
# the signal handler (not the ordinary copy-failure path) can yield 143.
mkdir -p "$SANDBOX/interrupt-copy"
cat > "$SANDBOX/interrupt-copy/cp" <<'SH'
#!/bin/bash
if [[ "$1" == -R && "$3" == "$PRIMEFLEET_DEPLOY_DEST/PrimeFleet.app" ]]; then
    mkdir -p "$3"
    touch "$3/partial-copy"
    kill -TERM "$PPID"
    exit 0
fi
exec /bin/cp "$@"
SH
chmod +x "$SANDBOX/interrupt-copy/cp"
D_DEST="$SANDBOX/g8l/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 300 "" single-process
D_APP="$SANDBOX/g8l/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C" 300 "" single-process
D_STATE="$SANDBOX/g8l/state/state.json"
D_TMP="$SANDBOX/g8l/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
D_PATH_PREPEND="$SANDBOX/interrupt-copy"
run_deploy --yes
D_PATH_PREPEND=""
assert_eq "interrupted copy: preserves TERM exit status" 143 "$RC"
assert_contains "interrupted copy: trap restored backup" "$OUT" \
    "Abort recovery: previous bundle restored from $D_DEST/PrimeFleet.app.bak"
assert_eq "interrupted copy: restored stamp" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "interrupted copy: partial bundle removed" "$D_DEST/PrimeFleet.app/partial-copy"
assert_missing "interrupted copy: backup consumed" "$D_DEST/PrimeFleet.app.bak"
proc_at "interrupted copy: old app restarted" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8m/n: the first open succeeds and starts the real fixture executable. The
# ps stand-in lets deploy see its command line before ending that process, so
# these cases test the settle check rather than the launch timeout. Later
# open calls use the normal stand-in, including the automatic rollback.
mkdir -p "$SANDBOX/exit-after-sighting"
cat > "$SANDBOX/exit-after-sighting/open" <<'SH'
#!/bin/bash
here="$(dirname "$0")"
if [[ -e "$here/started" ]]; then
    exec "$here/../fake-open" "$@"
fi
"$1/Contents/MacOS/PrimeFleet" &
echo "$!" > "$here/started"
SH
cat > "$SANDBOX/exit-after-sighting/ps" <<'SH'
#!/bin/bash
here="$(dirname "$0")"
cmdline="$(/bin/ps "$@")" || exit $?
if [[ "$1" == -p && -f "$here/started" && ! -e "$here/exited" ]]; then
    read -r launched < "$here/started"
    exe="$PRIMEFLEET_DEPLOY_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
    if [[ "$2" == "$launched" && "$cmdline" == "$exe "* ]]; then
        kill -KILL "$launched"
        touch "$here/exited"
    fi
fi
printf '%s\n' "$cmdline"
SH
chmod +x "$SANDBOX/exit-after-sighting/"{open,ps}
for scenario in abort deploy; do
    D_DEST="$SANDBOX/g8-crash-$scenario/apps"; mkdir -p "$D_DEST"
    make_fake_app "$D_DEST/PrimeFleet.app" "$A" 300 "" single-process
    D_APP="$SANDBOX/g8-crash-$scenario/new/PrimeFleet.app"
    make_fake_app "$D_APP" "$C" 300 "" single-process
    D_STATE="$SANDBOX/g8-crash-$scenario/state/state.json"
    D_TMP="$SANDBOX/g8-crash-$scenario/tmp"
    if [[ "$scenario" == abort ]]; then
        printf 'tampered' >> "$D_APP/Contents/MacOS/PrimeFleet"
    fi
    "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
    DUMMY=$!
    sleep 0.5
    rm -f "$SANDBOX/exit-after-sighting/"{started,exited}
    D_PATH_PREPEND="$SANDBOX/exit-after-sighting"
    D_OPEN="$D_PATH_PREPEND/open"
    run_deploy --yes
    D_OPEN="$SANDBOX/fake-open"
    D_PATH_PREPEND=""
    assert_exists "$scenario crash: tested a process that was visible" "$SANDBOX/exit-after-sighting/exited"
    assert_eq "$scenario crash: exits nonzero" 1 "$RC"
    assert_eq "$scenario crash: previous bundle installed" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
    if [[ "$scenario" == abort ]]; then
        assert_contains "abort crash: warns restart did not stay up" "$OUT" "did not stay running; start it manually"
        assert_absent "abort crash: does not claim restart" "$OUT" "Restarted the app"
    else
        assert_contains "deploy crash: triggers auto-rollback" "$OUT" "rolling back automatically"
        assert_contains "deploy crash: confirms old app relaunched" "$OUT" "rolled back to the previous bundle and relaunched"
        proc_at "deploy crash: old app running again" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
    fi
    kill "$DUMMY" 2>/dev/null || true
    kill_installed
done

# 8o: after open fails, interrupt auto-rollback while it is removing the
# failed bundle. Leave its executable in place so an incorrect trap can
# launch it. Send a second TERM to the deploy and its cleanup rm to model
# a repeated group signal; only the old stamped bundle may be relaunched.
mkdir -p "$SANDBOX/interrupt-discard"
cat > "$SANDBOX/interrupt-discard/rm" <<'SH'
#!/bin/bash
here="$(dirname "$0")"
if [[ "$1" == -rf && "$2" == "$PRIMEFLEET_DEPLOY_DEST/PrimeFleet.app" ]]; then
    if [[ ! -e "$here/interrupted" ]]; then
        /bin/rm -f "$2/Contents/Info.plist"
        touch "$here/interrupted"
        kill -TERM "$PPID"
        exit 0
    fi
    touch "$here/repeat-signal"
    kill -TERM "$PPID" "$$"
fi
exec /bin/rm "$@"
SH
cat > "$SANDBOX/interrupt-discard/open" <<'SH'
#!/bin/bash
here="$(dirname "$0")"
if [[ ! -e "$here/opened-once" ]]; then
    touch "$here/opened-once"
    exit 1
fi
/usr/bin/plutil -extract PrimeFleetBuildCommit raw -o - "$1/Contents/Info.plist" > "$here/restarted-stamp"
exec "$here/../fake-open" "$@"
SH
chmod +x "$SANDBOX/interrupt-discard/"{rm,open}
D_DEST="$SANDBOX/g8o/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 300 "" single-process
D_APP="$SANDBOX/g8o/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C" 300 "" single-process
D_STATE="$SANDBOX/g8o/state/state.json"
D_TMP="$SANDBOX/g8o/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
D_PATH_PREPEND="$SANDBOX/interrupt-discard"
D_OPEN="$D_PATH_PREPEND/open"
run_deploy --yes
D_OPEN="$SANDBOX/fake-open"
D_PATH_PREPEND=""
assert_eq "interrupted automatic rollback: preserves TERM exit status" 143 "$RC"
assert_exists "interrupted automatic rollback: hit interrupted removal" "$SANDBOX/interrupt-discard/interrupted"
assert_exists "interrupted automatic rollback: signaled the recovery removal" "$SANDBOX/interrupt-discard/repeat-signal"
assert_eq "interrupted automatic rollback: restores old bundle" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_eq "interrupted automatic rollback: open only restarts the old build" "$A" \
    "$(cat "$SANDBOX/interrupt-discard/restarted-stamp" 2>/dev/null || true)"
assert_missing "interrupted automatic rollback: backup consumed" "$D_DEST/PrimeFleet.app.bak"
proc_at "interrupted automatic rollback: old app running again" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8p: quit has stopped the app and then the deploy is interrupted. Recovery
# was already armed, so it restarts the untouched installed app.
cat > "$SANDBOX/quit-then-interrupt" <<'SH'
#!/bin/bash
"$(dirname "$0")/fake-quit" "$@"
kill -TERM "$PPID"
SH
chmod +x "$SANDBOX/quit-then-interrupt"
D_DEST="$SANDBOX/g8p/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 300 "" single-process
D_APP="$SANDBOX/g8p/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C" 300 "" single-process
D_STATE="$SANDBOX/g8p/state/state.json"
D_TMP="$SANDBOX/g8p/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
D_QUIT="$SANDBOX/quit-then-interrupt"
run_deploy --yes
D_QUIT="$SANDBOX/fake-quit"
assert_eq "interrupted quit: preserves TERM exit status" 143 "$RC"
assert_eq "interrupted quit: installed stamp unchanged" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "interrupted quit: did not move installed bundle aside" "$D_DEST/PrimeFleet.app.bak"
assert_contains "interrupted quit: restarted old app" "$OUT" "Restarted the app"
proc_at "interrupted quit: old app running again" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# 8q: a fresh install with a stale backup must never restore that backup
# while old-backup cleanup is interrupted or fails after partial deletion.
mkdir -p "$SANDBOX/partial-backup-rm"
cat > "$SANDBOX/partial-backup-rm/rm" <<'SH'
#!/bin/bash
if [[ "$1" == -rf && "$2" == "$PRIMEFLEET_DEPLOY_DEST/PrimeFleet.app.bak" ]]; then
    /bin/rm -f "$2/Contents/Info.plist"
    case "${PRIMEFLEET_DEPLOY_DEST%/apps}" in
        */signal) kill -TERM "$PPID" ;;
        */error) exit 1 ;;
    esac
    exit 0
fi
exec /bin/rm "$@"
SH
chmod +x "$SANDBOX/partial-backup-rm/rm"
for mode in signal error; do
    D_DEST="$SANDBOX/g8q/$mode/apps"; mkdir -p "$D_DEST"
    make_fake_app "$D_DEST/PrimeFleet.app.bak" "$A" 300 "" single-process
    D_APP="$SANDBOX/g8q/$mode/new/PrimeFleet.app"
    make_fake_app "$D_APP" "$C" 300 "" single-process
    D_STATE="$SANDBOX/g8q/$mode/state/state.json"
    D_TMP="$SANDBOX/g8q/$mode/tmp"
    expected_rc=1
    if [[ "$mode" == signal ]]; then expected_rc=143; fi
    D_PATH_PREPEND="$SANDBOX/partial-backup-rm"
    run_deploy --yes
    D_PATH_PREPEND=""
    assert_eq "stale backup cleanup ($mode): preserves abort status" "$expected_rc" "$RC"
    assert_exists "stale backup cleanup ($mode): partial backup stays at backup path" \
        "$D_DEST/PrimeFleet.app.bak/Contents/MacOS/PrimeFleet"
    assert_missing "stale backup cleanup ($mode): simulated partial deletion" \
        "$D_DEST/PrimeFleet.app.bak/Contents/Info.plist"
    assert_missing "stale backup cleanup ($mode): no install created" "$D_DEST/PrimeFleet.app"
    assert_absent "stale backup cleanup ($mode): app not opened" "$(open_log)" "$D_DEST/PrimeFleet.app"
done

# 8r: use a real controlling terminal and close its master during the copy.
# This delivers HUP and makes the deploy's own output unavailable. The open
# stand-in is detached from terminal I/O and ignores HUP like a GUI launch.
mkdir -p "$SANDBOX/close-copy-pty"
cat > "$SANDBOX/close-copy-pty/cp" <<'SH'
#!/bin/bash
if [[ "$1" == -R && "$3" == "$PRIMEFLEET_DEPLOY_DEST/PrimeFleet.app" ]]; then
    mkdir -p "$3"
    touch "$3/partial-copy"
    printf 'Partial copy in place\n'
    exec /bin/sleep 10
fi
exec /bin/cp "$@"
SH
cat > "$SANDBOX/close-copy-pty/open" <<'SH'
#!/bin/bash
trap '' HUP
exec "$(dirname "$0")/../fake-open" "$@" </dev/null >/dev/null 2>&1
SH
chmod +x "$SANDBOX/close-copy-pty/"{cp,open}
cat > "$SANDBOX/close-copy-pty.py" <<'PY'
import os
import pty
import select
import signal
import sys
import time

command = sys.argv[1:]
pid, master = pty.fork()
if pid == 0:
    os.execvp(command[0], command)

output = b""
try:
    deadline = time.monotonic() + 30
    while b"Partial copy in place" not in output:
        if not select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
            raise RuntimeError(f"timed out waiting for the interrupted copy: {output!r}")
        chunk = os.read(master, 4096)
        if not chunk:
            raise RuntimeError(f"deploy exited before the interrupted copy: {output!r}")
        output += chunk
finally:
    os.close(master)

signal.alarm(30)
_, status = os.waitpid(pid, 0)
signal.alarm(0)
sys.stdout.buffer.write(output)
rc = os.waitstatus_to_exitcode(status)
sys.exit(rc if rc >= 0 else 128 - rc)
PY
D_DEST="$SANDBOX/g8r/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 300 "" single-process
D_APP="$SANDBOX/g8r/new/PrimeFleet.app"
make_fake_app "$D_APP" "$C" 300 "" single-process
D_STATE="$SANDBOX/g8r/state/state.json"
D_TMP="$SANDBOX/g8r/tmp"
"$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet" &
DUMMY=$!
sleep 0.5
D_PATH_PREPEND="$SANDBOX/close-copy-pty"
D_OPEN="$D_PATH_PREPEND/open"
D_CLOSE_PTY=1
run_deploy --yes
D_CLOSE_PTY=0
D_OPEN="$SANDBOX/fake-open"
D_PATH_PREPEND=""
assert_contains "closed PTY: copy reached partial install" "$OUT" "Partial copy in place"
assert_eq "closed PTY: preserves HUP exit status" 129 "$RC"
assert_eq "closed PTY: restored old stamp" "$A" "$(installed_commit "$D_DEST/PrimeFleet.app")"
assert_missing "closed PTY: removed partial bundle" "$D_DEST/PrimeFleet.app/partial-copy"
assert_contains "closed PTY: reopened installed app" "$(open_log)" "$D_DEST/PrimeFleet.app"
proc_at "closed PTY: old app running again" "$D_DEST/PrimeFleet.app/Contents/MacOS/PrimeFleet"
kill "$DUMMY" 2>/dev/null || true
kill_installed

# --- summary ---------------------------------------------------------------------

echo
echo "passed: $PASS, failed: $FAIL"
if (( FAIL )); then
    exit 1
fi
