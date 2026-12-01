#!/bin/bash
# Unit tests. Works with only Xcode Command Line Tools: Swift Testing lives outside
# the default framework search path there, so we pass extra -F / -rpath flags.
# All arguments are forwarded to `swift test`, e.g. `--filter <test or suite
# name>` to run a subset (works for Swift Testing tests on Swift 6+ toolchains).
set -euo pipefail
cd "$(dirname "$0")/.."

# Full Xcode is selected when the developer directory ends in Contents/Developer;
# anything else is Command Line Tools (wherever it is installed) and needs the
# extra framework paths — an exact path match would miss a relocated CLT.
DEV_DIR="$(xcode-select -p)"
if [[ "$DEV_DIR" == */Contents/Developer ]]; then
    exec swift test "$@"
fi
FW="$DEV_DIR/Library/Developer/Frameworks"
LIB="$DEV_DIR/Library/Developer/usr/lib"
exec swift test \
    -Xswiftc -F"$FW" \
    -Xlinker -F"$FW" \
    -Xlinker -rpath -Xlinker "$FW" \
    -Xlinker -rpath -Xlinker "$LIB" \
    "$@"
