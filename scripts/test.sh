#!/bin/bash
# Unit tests. Works with only Xcode Command Line Tools: Swift Testing lives outside
# the default framework search path there, so we pass extra -F / -rpath flags.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(xcode-select -p)" == "/Library/Developer/CommandLineTools" ]]; then
    FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
    LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
    exec swift test \
        -Xswiftc -F"$FW" \
        -Xlinker -F"$FW" \
        -Xlinker -rpath -Xlinker "$FW" \
        -Xlinker -rpath -Xlinker "$LIB"
else
    exec swift test
fi
