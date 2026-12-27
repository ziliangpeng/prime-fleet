#!/bin/bash
# Hermetic tests for scripts/deploy.sh (issue #309).
#
# Everything is sandboxed through deploy.sh's env overrides under .build/:
# no Swift build, no ~/Applications, no real app state, no network. Fake
# bundles are minimal .app directories with a shell-script executable,
# ad-hoc codesigned (codesign -d -r- then yields a cdhash-anchored
# designated requirement, so the both-ad-hoc DR path is exercised).
#
# Not covered here (needs a real machine, documented in the plan): the real
# polite quit and relaunch through AppleScript/LaunchServices, a real
# identity-signed DR mismatch, and the full build + unit-test gate.
set -euo pipefail
cd -P "$(dirname "$0")/.."

DEPLOY="$PWD/scripts/deploy.sh"
BASE="$PWD/.build/deploy-tests"
rm -rf "$BASE"
mkdir -p "$BASE"
SANDBOX="$(mktemp -d "$BASE/sandbox.XXXXXX")"
cleanup() {
    pkill -f "$SANDBOX" >/dev/null 2>&1 || true
    rm -rf "$BASE"
}
trap cleanup EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1${2:+ — $2}"; }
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

# A minimal ad-hoc-signed .app whose executable is `sleep $secs`.
# Stamp keys are inserted before signing, like scripts/build.sh does.
make_fake_app() { # dir commit [secs] [dirty]
    local dir="$1" commit="$2" secs="${3:-30}" dirty="${4:-}"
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
    printf '#!/bin/bash\nsleep %s\n' "$secs" > "$dir/Contents/MacOS/PrimeFleet"
    chmod +x "$dir/Contents/MacOS/PrimeFleet"
    /usr/bin/plutil -insert PrimeFleetBuildCommit -string "$commit" "$dir/Contents/Info.plist"
    if [[ -n "$dirty" ]]; then
        /usr/bin/plutil -insert PrimeFleetBuildDirty -bool "$dirty" "$dir/Contents/Info.plist"
    fi
    /usr/bin/plutil -insert PrimeFleetBuildDate -date "2026-01-02T03:04:05Z" "$dir/Contents/Info.plist"
    codesign --force --sign - "$dir" >/dev/null 2>&1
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
    /usr/bin/plutil -insert PrimeFleetBuildCommit -string "$commit" "$dir/Contents/Info.plist"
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

# Per-test env, applied through deploy.sh's documented overrides.
D_DEST=""
D_APP=""
D_REPO="$SANDBOX/repo"
D_STATE=""
D_TMP="$SANDBOX/tmp"
OUT=""
RC=0
run_deploy() { # args...
    mkdir -p "$D_TMP"
    set +e
    OUT="$(env \
        PRIMEFLEET_DEPLOY_SKIP_BUILD=1 \
        PRIMEFLEET_DEPLOY_DEST="$D_DEST" \
        PRIMEFLEET_DEPLOY_APP="$D_APP" \
        PRIMEFLEET_DEPLOY_REPO="$D_REPO" \
        PRIME_FLEET_STATE="$D_STATE" \
        PRIMEFLEET_DEPLOY_OPEN="$SANDBOX/fake-open" \
        TMPDIR="$D_TMP" \
        bash "$DEPLOY" "$@" < /dev/null 2>&1)"
    RC=$?
    set -e
}

installed_commit() {
    /usr/bin/plutil -extract PrimeFleetBuildCommit raw -o - "$1/Contents/Info.plist" 2>/dev/null || true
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
assert_contains "fresh install: relaunched" "$(cat "$SANDBOX/open.log")" "$D_DEST/PrimeFleet.app"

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

# 5b: same running process, no open voice file: proceeds (the quit poll waits
# for the stand-in to exit on its own).
D_DEST="$SANDBOX/g5b/apps"; mkdir -p "$D_DEST"
make_fake_app "$D_DEST/PrimeFleet.app" "$A" 2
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
assert_contains "rollback: relaunched" "$(cat "$SANDBOX/open.log")" "$D_DEST/PrimeFleet.app"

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

# --- summary ---------------------------------------------------------------------

echo
echo "passed: $PASS, failed: $FAIL"
if (( FAIL )); then
    exit 1
fi
