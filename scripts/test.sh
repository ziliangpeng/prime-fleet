#!/bin/bash
# Unit tests. Works with only Xcode Command Line Tools: Swift Testing lives outside
# the default framework search path there, so we pass extra -F / -rpath flags.
# All arguments are forwarded to `swift test`. Subset selection: `--filter`
# takes a bare suite or test name, or a regex fragment, e.g.
# `--filter MarkdownTests`, `--filter statusLineTokenUnits`,
# `--filter 'tableRows.*Escaped'` (the matcher is case-sensitive; the
# lowercase `escaped` spelling matches no test). The XCTest-style
# `<target>.<suite>`, `<suite>/<test>` and `<suite>.<test>` forms silently
# match NO Swift Testing test on this toolchain (issues #61, #11), so they
# are normalized to the name the matcher accepts (the suite name resp. the
# test name).
set -euo pipefail
cd "$(dirname "$0")/.."

# Translate the XCTest-style filter habits into what `swift test --filter`
# accepts for Swift Testing tests.
normalize_filter() {
    local value="$1"
    value="${value#FleetCoreTests.}"
    value="${value#PrimeFleet.}"
    if [[ "$value" == */* ]]; then
        value="${value##*/}"
    elif [[ "$value" == *Tests.* ]]; then
        # <suite>.<test> (for example MarkdownTests.tableRows): keep the test name.
        value="${value##*Tests.}"
    fi
    # A bare `Suite/` (trailing slash, no test name) would normalize to the
    # empty string, which `swift test --filter` rejects; fall back to the
    # suite name (issue #73).
    if [[ -z "$value" ]]; then
        value="${1%/}"
    fi
    printf '%s' "$value"
}

args=()
filter_next=0
for arg in "$@"; do
    if [[ "$filter_next" == 1 ]]; then
        args+=("--filter" "$(normalize_filter "$arg")")
        filter_next=0
    elif [[ "$arg" == "--filter" ]]; then
        filter_next=1
    elif [[ "$arg" == --filter=* ]]; then
        args+=("--filter=$(normalize_filter "${arg#--filter=}")")
    else
        args+=("$arg")
    fi
done
if [[ "$filter_next" == 1 ]]; then
    args+=("--filter")
fi

# Full Xcode is selected when the developer directory ends in Contents/Developer;
# anything else is Command Line Tools (wherever it is installed) and needs the
# extra framework paths — an exact path match would miss a relocated CLT.
DEV_DIR="$(xcode-select -p)"
if [[ "$DEV_DIR" == */Contents/Developer ]]; then
    exec swift test ${args[@]+"${args[@]}"}
fi
FW="$DEV_DIR/Library/Developer/Frameworks"
LIB="$DEV_DIR/Library/Developer/usr/lib"
exec swift test \
    -Xswiftc -F"$FW" \
    -Xlinker -F"$FW" \
    -Xlinker -rpath -Xlinker "$FW" \
    -Xlinker -rpath -Xlinker "$LIB" \
    ${args[@]+"${args[@]}"}
