#!/bin/bash
# Deploy the built PrimeFleet.app to ~/Applications with a safe swap.
#
# Modes:
#   scripts/deploy.sh              build -> unit tests -> safe swap -> relaunch (asks first)
#   scripts/deploy.sh --yes        same, without the interactive confirmation
#   scripts/deploy.sh --status     read-only: the installed build stamp vs main
#   scripts/deploy.sh --rollback   restore the previous bundle (PrimeFleet.app.bak) only
#
# The swap never kills the app: it asks the running app to quit politely
# (bundle id local.prime-fleet), waits up to 30 s, and aborts on timeout — a
# killed app leaks daemon attachedClients; a graceful quit runs the app's own
# termination path. An active voice recording aborts the deploy before any
# change. The designated-requirement comparison also runs before the quit, so
# an identity change aborts with the machine unchanged and the app still
# running. Typed composer drafts are memory-only and lost on every swap; deploy
# says so and requires --yes or an interactive y/N first. Data backups never
# abort the deploy: a failed copy or a failed clip-index lookup is a warning.
# Before asking the app to quit, arm an exit trap for command failures and
# INT, TERM, or HUP. During the swap it restores the previous bundle when the
# install path is empty or contains a failed install. It restarts the app if
# it was running before the quit, without masking the original error.
# Bash cannot catch an inherited ignored SIGINT; run in the foreground for
# Ctrl-C recovery (not as a background job of a non-job-control shell).
#
# Backups (each deploy replaces the previous deploy's backups):
#   ~/Applications/PrimeFleet.app            -> ~/Applications/PrimeFleet.app.bak
#   <state>.json                             -> <state>.json.deploy-backup
#   <voice clips>/index.json                 -> <voice clips>/index.json.deploy-backup
# --rollback restores only the bundle, never the state or clip-index backups:
# restoring those would lose recordings and state saved since the deploy.
#
# Env overrides (defaults mirror the app's own paths):
#   PRIME_FLEET_STATE            state file to back up
#                                (default ~/Library/Application Support/PrimeFleet/state.json)
#   PRIMEFLEET_DEPLOY_DEST       install directory (default ~/Applications)
#   PRIMEFLEET_DEPLOY_APP        new bundle to deploy (default <repo>/.build/PrimeFleet.app)
#   PRIMEFLEET_DEPLOY_REPO       Git checkout --status compares against (default <repo>)
#   PRIMEFLEET_DEPLOY_SKIP_BUILD when nonempty, skip the build + unit-test gate
#                                (hermetic tests, or redeploying an already-built bundle)
#   PRIMEFLEET_DEPLOY_OPEN       command used to relaunch the app (default open)
#   PRIMEFLEET_DEPLOY_QUIT       command used to ask the running app to quit
#                                (default: the built-in AppleScript sequence);
#                                it receives the app's executable path as its
#                                only argument, like PRIMEFLEET_DEPLOY_OPEN.
#                                Either way the deploy then waits up to 30 s
#                                for the app to exit and never kills it.
#   TMPDIR                       where leftover in-progress voice captures are looked for
set -euo pipefail
SCRIPT_ROOT="$(cd -P "$(dirname "$0")/.." && pwd)"
cd "$SCRIPT_ROOT"

REPO="${PRIMEFLEET_DEPLOY_REPO:-$SCRIPT_ROOT}"
DEST="${PRIMEFLEET_DEPLOY_DEST:-$HOME/Applications}"
NEW_APP="${PRIMEFLEET_DEPLOY_APP:-$SCRIPT_ROOT/.build/PrimeFleet.app}"
STATE="${PRIME_FLEET_STATE:-$HOME/Library/Application Support/PrimeFleet/state.json}"
OPEN_CMD="${PRIMEFLEET_DEPLOY_OPEN:-open}"
QUIT_CMD="${PRIMEFLEET_DEPLOY_QUIT:-}"
APP_WAS_RUNNING=0
BUNDLE_CHANGE_STARTED=0
# Set while copying the new bundle or discarding a failed installation.
INSTALL_DISCARD_ON_ABORT=0

INSTALLED="$DEST/PrimeFleet.app"
BAK="$DEST/PrimeFleet.app.bak"
STAGING="$DEST/PrimeFleet.app.rollback-staging"
# 1 while do_rollback moves bundles through $STAGING, so the abort trap below
# restores from the live staging dir, never from one a crashed older run left.
ROLLBACK_STAGING_LIVE=0
EXE="$INSTALLED/Contents/MacOS/PrimeFleet"
QUIT_TIMEOUT=30
LAUNCH_TIMEOUT=20
LAUNCH_SETTLE_POLLS=4
LAUNCH_SETTLE_INTERVAL=0.25

MODE=deploy
ASSUME_YES=0
usage() {
    echo "usage: $0 [--yes|--status|--rollback]   ($1)" >&2
    exit 2
}
for arg in "$@"; do
    case "$arg" in
        --yes) [[ "$ASSUME_YES" == 0 ]] || usage "--yes given twice"
               ASSUME_YES=1 ;;
        --status) [[ "$MODE" == deploy ]] || usage "--status cannot be combined with --rollback"
                  MODE=status ;;
        --rollback) [[ "$MODE" == deploy ]] || usage "--rollback cannot be combined with --status"
                    MODE=rollback ;;
        *) usage "unknown argument: $arg" ;;
    esac
done
if [[ "$MODE" == status && "$ASSUME_YES" == 1 ]]; then
    usage "--status is read-only and takes no --yes"
fi

die() {
    echo "deploy: $1" >&2
    exit 1
}

# Git in the reference checkout, without any enclosing-repo environment.
repo_git() (
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    git -C "$REPO" "$@"
)

plist_value() {
    /usr/bin/plutil -extract "$1" raw -o - "$2" 2>/dev/null || true
}

escape_regex() {
    printf '%s' "$1" | sed -e 's/[][\.*^$(){}|+?]/\\&/g'
}

# Match the executable at the start of the command line (after /bin/bash for
# a script stand-in). Match the full path literally, including spaces, with a
# boundary after it. Editors and other commands with the path as an argument
# are not the app.
app_pids() {
    local exe="$1" pid cmdline
    local -a matched=()
    for pid in $(pgrep -f "$(escape_regex "$exe")" 2>/dev/null || true); do
        cmdline="$(ps -p "$pid" -ww -o command= 2>/dev/null || true)"
        case "$cmdline" in
            "$exe"|"$exe "*|"/bin/bash $exe"|"/bin/bash $exe "*) matched+=("$pid") ;;
        esac
    done
    if (( ${#matched[@]} )); then
        printf '%s\n' "${matched[@]}"
    fi
    return 0
}

# The designated requirement text of a signed bundle (the `designated =>` line
# onwards; `codesign -d -r-` writes the Executable= line to stderr, not stdout).
dr_of() {
    codesign -d -r- "$1" 2>/dev/null | awk '
        /designated =>/ { on = 1 }
        on { line = $0; sub(/^[[:space:]]*#[[:space:]]*/, "", line); print line }
    '
}

is_adhoc_dr() {
    [[ "$1" == *"cdhash H"* && "$1" != *"anchor"* && "$1" != *"certificate"* ]]
}

# Resolve the voice-clip index.json the way the app does: the configured
# voiceClipsDirectory from state.json (~ expanded), or voice-clips/ next to it.
# A missing, wrongly-typed (non-string), or unreadable value counts as unset —
# the app treats a wrongly-typed value as nil and uses the default directory —
# and a non-object state.json is unset too. Only a lookup error outside these
# cases (e.g. python3 itself failing) can fail; the caller turns that into a
# warning with a default-directory fallback, never an abort.
clip_index_path() {
    python3 - "$STATE" <<'PY'
import json, os, sys
state_path = sys.argv[1]
try:
    with open(state_path, encoding="utf-8") as f:
        loaded = json.load(f)
except (OSError, ValueError):
    loaded = None
configured = ""
if isinstance(loaded, dict):
    value = loaded.get("voiceClipsDirectory")
    if isinstance(value, str):
        configured = value.strip()
if not configured:
    base = os.path.join(os.path.dirname(os.path.abspath(state_path)), "voice-clips")
elif configured.startswith("~"):
    base = os.path.expanduser(configured)
else:
    base = configured
print(os.path.join(base, "index.json"))
PY
}

check_recording() {
    local pids pid files hit failed=0
    pids="$(app_pids "$EXE")"
    if [[ -z "$pids" ]]; then
        echo "PrimeFleet is not running; recording check skipped."
    else
        for pid in $pids; do
            if ! files="$(lsof -p "$pid" -Fn 2>/dev/null)"; then
                echo "Warning: recording check failed (lsof for PrimeFleet pid $pid); a recording may be active." >&2
                failed=1
            fi
            hit="$(printf '%s\n' "$files" | grep -E '^n.*primefleet-voice-.*\.wav$' || true)"
            if [[ -n "$hit" ]]; then
                echo "Refusing to deploy: active voice recording (open file in the running app, pid $pid):" >&2
                echo "$hit" >&2
                die "stop the recording and run deploy again"
            fi
        done
        if (( ! failed )); then
            echo "No active voice recording in the running app."
        fi
    fi
    # Secondary signal only: a leftover in-progress capture from a crashed app
    # must never block a deploy on its own.
    local marker
    for marker in "${TMPDIR:-/tmp}"/primefleet-voice-float-*.wav; do
        [[ -e "$marker" ]] || continue
        echo "Note: leftover $marker in \$TMPDIR is not proof of an active recording; continuing."
    done
}

confirm_draft_loss() {
    echo "Warning: typed composer drafts are memory-only; every swap loses them."
    if [[ "$ASSUME_YES" == 1 ]]; then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        die "no --yes and no interactive terminal; aborting before any change"
    fi
    local reply
    printf 'Continue with the swap? [y/N] '
    read -r reply
    case "$reply" in
        y|Y|yes|Yes|YES) return 0 ;;
        *) die "aborted before any change" ;;
    esac
}

# Ask the running app to quit and wait; never kill (a killed app leaks daemon
# attachedClients). The bundle id and name come from the bundle being replaced
# so a deploy against a sandboxed copy never quits the real app.
polite_quit() {
    local pids plist bundle_id name waited
    pids="$(app_pids "$EXE")"
    if [[ -z "$pids" ]]; then
        echo "PrimeFleet is not running; no quit needed."
        return 0
    fi
    APP_WAS_RUNNING=1
    plist="$INSTALLED/Contents/Info.plist"
    [[ -f "$plist" ]] || plist="$NEW_APP/Contents/Info.plist"
    bundle_id="$(plist_value CFBundleIdentifier "$plist")"
    name="$(plist_value CFBundleName "$plist")"
    [[ -n "$bundle_id" ]] || bundle_id="local.prime-fleet"
    [[ -n "$name" ]] || name="PrimeFleet"
    if [[ -n "$QUIT_CMD" ]]; then
        # Test/automation hook: the override receives the executable path as
        # its only argument (same convention as PRIMEFLEET_DEPLOY_OPEN). The
        # wait-for-exit and never-kill rules below are identical either way.
        if ! "$QUIT_CMD" "$EXE"; then
            echo "Note: $QUIT_CMD quit was not accepted; waiting for the app to exit on its own."
        fi
    elif ! osascript -e "tell application id \"$bundle_id\" to quit" 2>/dev/null; then
        if ! osascript -e "tell application \"$name\" to quit" 2>/dev/null; then
            echo "Note: AppleScript quit was not accepted; waiting for the app to exit on its own."
        fi
    fi
    waited=0
    while [[ -n "$(app_pids "$EXE")" ]]; do
        if (( waited >= QUIT_TIMEOUT )); then
            die "PrimeFleet did not quit within ${QUIT_TIMEOUT} s; aborting (not killed, nothing changed)"
        fi
        sleep 1
        waited=$((waited + 1))
    done
    echo "PrimeFleet quit cleanly."
}

compare_designated_requirements() {
    local old_dr new_dr
    if [[ ! -d "$INSTALLED" ]]; then
        echo "No installed bundle; designated-requirement check skipped (first deploy)."
        return 0
    fi
    if ! old_dr="$(dr_of "$INSTALLED")" || [[ -z "$old_dr" ]]; then
        die "cannot read the designated requirement of $INSTALLED (is it signed?)"
    fi
    new_dr="$NEW_DR"
    if [[ "$old_dr" == "$new_dr" ]]; then
        echo "Designated requirement unchanged."
        return 0
    fi
    if is_adhoc_dr "$old_dr" && is_adhoc_dr "$new_dr"; then
        echo "Warning: both bundles are ad-hoc signed, so their designated requirements never match;"
        echo "the macOS microphone permission re-prompts after every ad-hoc rebuild anyway. Continuing."
        return 0
    fi
    echo "Refusing to deploy: the code-signing identity changed." >&2
    echo "  installed: $old_dr" >&2
    echo "  new build: $new_dr" >&2
    die "rebuild with the same identity (scripts/build.sh: PRIMEFLEET_CODESIGN_IDENTITY or the 'PrimeFleet Local Dev' keychain identity), or remove the installed app yourself"
}

# Data backups never abort the deploy (the deployment contract): a failed
# copy is a loud warning and the deploy continues.
backup_data_files() {
    if [[ -f "$STATE" ]]; then
        if cp -p "$STATE" "$STATE.deploy-backup"; then
            echo "Backed up state: $STATE.deploy-backup"
        else
            echo "Warning: could not back up the state file $STATE; continuing without a state backup." >&2
        fi
    else
        echo "Note: no state file at $STATE; skipped the state backup."
    fi
    local index
    if ! index="$(clip_index_path)" || [[ -z "$index" ]]; then
        echo "Warning: could not resolve the clip index path from $STATE; continuing with the default voice-clips directory next to the state file." >&2
        index="$(dirname "$STATE")/voice-clips/index.json"
    fi
    if [[ -f "$index" ]]; then
        if cp -p "$index" "$index.deploy-backup"; then
            echo "Backed up clip index: $index.deploy-backup"
        else
            echo "Warning: could not back up the clip index $index; continuing without an index backup." >&2
        fi
    else
        echo "Note: no clip index at $index; skipped the index backup."
    fi
}

verify_installed_bundle() {
    codesign --verify "$INSTALLED" 2>/dev/null || return 1
    local dr
    dr="$(dr_of "$INSTALLED")" || return 1
    [[ "$dr" == "$NEW_DR" ]] || return 1
    local commit
    commit="$(plist_value PrimeFleetBuildCommit "$INSTALLED/Contents/Info.plist")"
    [[ "$commit" == "$STAMP_COMMIT" ]] || return 1
    return 0
}

# Armed before the polite quit and cleared on success, the EXIT trap handles
# command failures (including rm/mv errors under set -e) and interruptions from
# INT, TERM, or HUP. It removes a failed install and restores an empty install
# path, but leaves an intact, verified bundle alone. The trap can retry the
# automatic rollback's relaunch if the previous app did not start. Recovery
# keeps the original error and exit code.
abort_trap() {
    local status=$? source
    (( status != 0 )) || exit 0
    set +e
    trap '' PIPE
    # Flush any buffered text from the closed terminal or pipe. Use /bin/echo
    # below because failed Bash 3.2 builtin writes can leak buffered text into
    # command substitutions such as the app_pids check.
    echo >/dev/null
    trap - EXIT
    # Ignore repeat signals in the recovery moves and removals, including in
    # their child processes when the terminal signals the whole group.
    trap '' INT TERM HUP
    if [[ "$INSTALL_DISCARD_ON_ABORT" == 1 && -e "$INSTALLED" ]]; then
        if ! rm -rf "$INSTALLED"; then
            /bin/echo "Warning: could not remove the failed installation at $INSTALLED; it was not restarted." >&2
            exit "$status"
        fi
    fi
    if [[ "$BUNDLE_CHANGE_STARTED" == 1 && ! -e "$INSTALLED" ]]; then
        source=""
        if [[ "$ROLLBACK_STAGING_LIVE" == 1 && -e "$STAGING" ]]; then
            source="$STAGING"
        elif [[ -e "$BAK" ]]; then
            source="$BAK"
        fi
        if [[ -n "$source" ]]; then
            if mv "$source" "$INSTALLED" 2>/dev/null; then
                /bin/echo "Abort recovery: previous bundle restored from $source to $INSTALLED." >&2
            else
                /bin/echo "Warning: could not restore the bundle to $INSTALLED; it is still at $source." >&2
            fi
        else
            /bin/echo "Warning: $INSTALLED is missing and there is no bundle to restore it from." >&2
        fi
    fi
    # Do not pass ignored signal dispositions on to the restarted app.
    trap ':' INT TERM HUP PIPE
    if [[ "$APP_WAS_RUNNING" == 1 && -e "$INSTALLED" && -z "$(app_pids "$EXE")" ]]; then
        if relaunch_and_verify ""; then
            /bin/echo "Restarted the app from the installed bundle: $INSTALLED" >&2
        else
            /bin/echo "Warning: could not restart the app from $INSTALLED or it did not stay running; start it manually." >&2
        fi
    fi
    exit "$status"
}
arm_abort_trap() {
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    trap abort_trap EXIT
}
disarm_abort_trap() {
    trap - EXIT INT TERM HUP
}

swap_bundles() {
    rm -rf "$BAK"
    # The prior backup is not a recovery source for this swap.
    BUNDLE_CHANGE_STARTED=1
    if [[ -e "$INSTALLED" ]]; then
        mv "$INSTALLED" "$BAK"
        echo "Moved the previous bundle aside: $BAK"
    fi
    INSTALL_DISCARD_ON_ABORT=1
    if ! cp -R "$NEW_APP" "$INSTALLED"; then
        die "copying the new bundle failed"
    fi
    if ! verify_installed_bundle; then
        die "the copied bundle failed verification"
    fi
    INSTALL_DISCARD_ON_ABORT=0
    echo "Swapped: $INSTALLED"
}

# Give the app time to start, then require at least one observed PID to remain
# at the executable path through the settle window.
wait_for_running_app() {
    local waited=0 sample pids current survivors pid
    while pids="$(app_pids "$EXE")"; [[ -z "$pids" ]]; do
        if (( waited >= LAUNCH_TIMEOUT )); then
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
    for (( sample=0; sample<LAUNCH_SETTLE_POLLS; sample++ )); do
        sleep "$LAUNCH_SETTLE_INTERVAL"
        current="$(app_pids "$EXE")"
        survivors=""
        for pid in $pids; do
            if [[ $'\n'"$current"$'\n' == *$'\n'"$pid"$'\n'* ]]; then
                survivors+="$pid "
            fi
        done
        [[ -n "$survivors" ]] || return 1
        pids="$survivors"
    done
}

relaunch_and_verify() {
    local expected_commit="$1" commit
    "$OPEN_CMD" "$INSTALLED" >/dev/null 2>&1 || return 1
    wait_for_running_app || return 1
    if [[ -n "$expected_commit" ]]; then
        commit="$(plist_value PrimeFleetBuildCommit "$INSTALLED/Contents/Info.plist")"
        [[ "$commit" == "$expected_commit" ]] || return 1
    fi
    return 0
}

# A stopped app is worse than an old app: the daily swap runs unattended, so a
# failed relaunch restores and relaunches the previous bundle by itself.
auto_rollback_after_failed_launch() {
    echo "Relaunch verification failed; rolling back automatically." >&2
    INSTALL_DISCARD_ON_ABORT=1
    rm -rf "$INSTALLED"
    INSTALL_DISCARD_ON_ABORT=0
    if [[ ! -e "$BAK" ]]; then
        die "no previous bundle to roll back to; the failed bundle was removed from $INSTALLED"
    fi
    mv "$BAK" "$INSTALLED"
    if relaunch_and_verify ""; then
        die "rolled back to the previous bundle and relaunched it: $INSTALLED. Run scripts/deploy.sh --rollback if anything else is left over."
    fi
    die "rolled back to the previous bundle but could not confirm it is running: $INSTALLED. Start it manually."
}

do_deploy() {
    if [[ -z "${PRIMEFLEET_DEPLOY_SKIP_BUILD:-}" ]]; then
        echo "== Building =="
        "$SCRIPT_ROOT/scripts/build.sh"
        echo "== Unit tests =="
        "$SCRIPT_ROOT/scripts/test.sh"
    fi
    [[ -d "$NEW_APP" ]] || die "new bundle not found: $NEW_APP (run scripts/build.sh first, or unset PRIMEFLEET_DEPLOY_SKIP_BUILD)"

    local plist="$NEW_APP/Contents/Info.plist"
    STAMP_COMMIT="$(plist_value PrimeFleetBuildCommit "$plist")"
    STAMP_DIRTY="$(plist_value PrimeFleetBuildDirty "$plist")"
    STAMP_DATE="$(plist_value PrimeFleetBuildDate "$plist")"
    [[ -n "$STAMP_COMMIT" ]] || die "the new bundle has no PrimeFleetBuildCommit stamp; rebuild with scripts/build.sh"
    [[ "$STAMP_COMMIT" != "local build" ]] || die "the new bundle is a local build; an unstamped build must not replace a tracked install"
    NEW_DR="$(dr_of "$NEW_APP")" || die "cannot read the designated requirement of the new bundle"
    [[ -n "$NEW_DR" ]] || die "the new bundle has no designated requirement (unsigned?)"
    echo "New build: commit $STAMP_COMMIT, dirty ${STAMP_DIRTY:-unstamped}, built $STAMP_DATE"

    check_recording
    compare_designated_requirements
    confirm_draft_loss
    check_recording
    arm_abort_trap
    polite_quit
    backup_data_files
    swap_bundles
    if ! relaunch_and_verify "$STAMP_COMMIT"; then
        auto_rollback_after_failed_launch
    fi
    disarm_abort_trap
    echo "Deployed and running: $INSTALLED (commit $STAMP_COMMIT)"
}

do_status() {
    echo "Installed: $INSTALLED"
    if [[ ! -d "$INSTALLED" ]]; then
        echo "No installed PrimeFleet.app."
        return 0
    fi
    local plist="$INSTALLED/Contents/Info.plist"
    local commit dirty date
    commit="$(plist_value PrimeFleetBuildCommit "$plist")"
    if [[ -z "$commit" ]]; then
        echo "The installed bundle has no build stamp (older than stamping builds)."
        return 0
    fi
    dirty="$(plist_value PrimeFleetBuildDirty "$plist")"
    date="$(plist_value PrimeFleetBuildDate "$plist")"
    echo "Build commit: $commit"
    echo "Build dirty: ${dirty:-false}"
    echo "Build date: ${date:-unknown}"
    if [[ "$commit" == "local build" ]]; then
        echo "Provenance: local build."
        return 0
    fi
    local ref refname count
    if ref="$(repo_git rev-parse --verify --quiet refs/remotes/origin/main)"; then
        refname="origin/main"
    elif ref="$(repo_git rev-parse --verify --quiet refs/heads/main)"; then
        refname="main"
    else
        echo "Provenance: no main ref in $REPO to compare against."
        return 0
    fi
    if ! repo_git cat-file -e "$commit^{commit}" 2>/dev/null; then
        echo "Provenance: local build ($commit is not a commit in $REPO)."
        return 0
    fi
    if ! repo_git merge-base --is-ancestor "$commit" "$ref" 2>/dev/null; then
        echo "Provenance: local build ($commit is not an ancestor of $refname)."
        return 0
    fi
    count="$(repo_git rev-list --count "$commit..$ref" -- Sources Package.swift Info.plist Resources)"
    if [[ "$count" == 0 ]]; then
        echo "Up to date with $refname."
    else
        echo "$count app-source commit(s) behind $refname."
    fi
}

do_rollback() {
    [[ -e "$BAK" ]] || die "no backup bundle at $BAK; nothing to roll back to"
    local bak_commit
    bak_commit="$(plist_value PrimeFleetBuildCommit "$BAK/Contents/Info.plist")"
    echo "Rolling back to commit ${bak_commit:-unstamped}."

    check_recording
    confirm_draft_loss
    check_recording
    arm_abort_trap
    polite_quit

    BUNDLE_CHANGE_STARTED=1
    rm -rf "$STAGING"
    if [[ -e "$INSTALLED" ]]; then
        ROLLBACK_STAGING_LIVE=1
        mv "$INSTALLED" "$STAGING"
    fi
    if ! mv "$BAK" "$INSTALLED"; then
        if [[ -e "$STAGING" ]]; then
            mv "$STAGING" "$INSTALLED"
        fi
        die "could not restore the backup bundle from $BAK; the install was left as it was"
    fi
    rm -rf "$STAGING"
    echo "Restored the previous bundle: $INSTALLED"
    if ! relaunch_and_verify "$bak_commit"; then
        die "the restored bundle did not relaunch or verify; start PrimeFleet manually"
    fi
    disarm_abort_trap
    echo "The state and clip-index backups ($STATE.deploy-backup, index.json.deploy-backup) were"
    echo "intentionally left in place: restoring them would lose newer state and recordings."
    echo "Rolled back: $INSTALLED (commit ${bak_commit:-unstamped})"
}

case "$MODE" in
    deploy) do_deploy ;;
    status) do_status ;;
    rollback) do_rollback ;;
esac
