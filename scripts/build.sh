#!/bin/bash
# Build a release PrimeFleet.app (ad-hoc signed). --install copies it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
for arg in "$@"; do
    if [[ "$arg" != "--install" ]]; then
        echo "usage: $0 [--install]   (unknown argument: $arg)" >&2
        exit 2
    fi
done
DEST="${1:-}"

swift build -c release

APP=".build/PrimeFleet.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/PrimeFleet "$APP/Contents/MacOS/PrimeFleet"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"

if [[ "$DEST" == "--install" ]]; then
    INSTALL_DIR="${HOME}/Applications"
    rm -rf "$INSTALL_DIR/PrimeFleet.app"
    cp -R "$APP" "$INSTALL_DIR/PrimeFleet.app"
    echo "Installed: $INSTALL_DIR/PrimeFleet.app"
else
    echo "Built: $APP"
fi
