#!/bin/bash
# Build a release PrimeFleet.app (code-signed). --install copies it to ~/Applications.
#
# Signing identity resolution (stable across rebuilds when possible):
#   1. $PRIMEFLEET_CODESIGN_IDENTITY, if set.
#   2. A Keychain identity named "PrimeFleet Local Dev", if it exists and is valid.
#   3. Ad-hoc ("-") otherwise (CI, fresh checkouts).
#
# Why: an ad-hoc signature anchors to the binary's cdhash, so every rebuild invalidates
# it and macOS TCC re-prompts for Microphone permission. A stable identity keeps the
# designated requirement constant, so the grant survives rebuilds.
#
# One-time optional setup (no admin/sudo needed) — create a self-signed Code Signing
# certificate named "PrimeFleet Local Dev" in your login keychain:
#   1. Open Keychain Access, menu: Keychain Access > Certificate Assistant > Create a Certificate...
#   2. Name: "PrimeFleet Local Dev"; Identity Type: "Self Signed Root";
#      Certificate Type: "Code Signing"; uncheck "Let me override defaults".
#   3. Create. (Leave it in the login keychain; do not configure a trust policy.)
# After this, builds sign with that identity automatically and TCC preserves the
# Microphone permission across rebuilds. Without it, behavior is unchanged (ad-hoc).
set -euo pipefail
cd -P "$(dirname "$0")/.."
for arg in "$@"; do
    if [[ "$arg" != "--install" ]]; then
        echo "usage: $0 [--install]   (unknown argument: $arg)" >&2
        exit 2
    fi
done
DEST="${1:-}"
SOURCE_ROOT="$PWD"

source_git() (
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
    git "$@"
)

metadata_error() {
    echo "Build metadata: $1" >&2
    exit 1
}

BUILD_COMMIT="local build"
BUILD_DIRTY=""
# An exported tree must not inherit the enclosing repository's identity.
if [[ -d .git || -f .git ]]; then
    GIT_ROOT="$(source_git rev-parse --show-toplevel)" \
        || metadata_error "unable to resolve the source checkout"
    GIT_ROOT="$(cd -P "$GIT_ROOT" && pwd -P)" \
        || metadata_error "unable to resolve the physical Git root"
    if [[ "$GIT_ROOT" == "$SOURCE_ROOT" ]]; then
        BUILD_COMMIT="$(source_git rev-parse --verify 'HEAD^{commit}')" \
            || metadata_error "unable to read the source commit"
        SOURCE_STATUS="$(source_git status --porcelain=v1 --untracked-files=normal --ignore-submodules=none)" \
            || metadata_error "unable to read the source checkout status"
        if [[ -n "$SOURCE_STATUS" ]]; then
            BUILD_DIRTY=true
        else
            BUILD_DIRTY=false
        fi
        unset SOURCE_STATUS
    fi
fi

# Resolve the signing identity: env override > "PrimeFleet Local Dev" in the keychain > ad-hoc.
if [[ -n "${PRIMEFLEET_CODESIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$PRIMEFLEET_CODESIGN_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"PrimeFleet Local Dev"'; then
    SIGN_IDENTITY="PrimeFleet Local Dev"
else
    SIGN_IDENTITY="-"
fi

swift build -c release

APP=".build/PrimeFleet.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/PrimeFleet "$APP/Contents/MacOS/PrimeFleet"
PLIST="$APP/Contents/Info.plist"
cp Info.plist "$PLIST"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
BUILD_DATE="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
/usr/bin/plutil -insert PrimeFleetBuildCommit -string "$BUILD_COMMIT" "$PLIST"
if [[ -n "$BUILD_DIRTY" ]]; then
    /usr/bin/plutil -insert PrimeFleetBuildDirty -bool "$BUILD_DIRTY" "$PLIST"
fi
/usr/bin/plutil -insert PrimeFleetBuildDate -date "$BUILD_DATE" "$PLIST"
codesign --force --sign "$SIGN_IDENTITY" "$APP"
echo "Signed with: $SIGN_IDENTITY"

if [[ "$DEST" == "--install" ]]; then
    INSTALL_DIR="${HOME}/Applications"
    rm -rf "$INSTALL_DIR/PrimeFleet.app"
    cp -R "$APP" "$INSTALL_DIR/PrimeFleet.app"
    echo "Installed: $INSTALL_DIR/PrimeFleet.app"
else
    echo "Built: $APP"
fi
