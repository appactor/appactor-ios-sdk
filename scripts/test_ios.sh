#!/usr/bin/env bash
# Runs the test suite on an iOS simulator (macOS `swift test` skips UIKit-gated code).
# Usage: scripts/test_ios.sh [device-name] [test-suite]
set -euo pipefail

cd "$(dirname "$0")/.."

DEVICE="${1:-}"
FILTER="${2:-}"

if [ -z "$DEVICE" ]; then
  DEVICE=$(xcrun simctl list devices available \
    | sed -n 's/^ *\(iPhone[^(]*\) (.*/\1/p' \
    | sed 's/ *$//' \
    | head -1)
fi

if [ -z "$DEVICE" ]; then
  echo "error: no iPhone simulator is available. Install one from Xcode > Settings > Components." >&2
  exit 1
fi

echo "Running tests on: $DEVICE"

# `AppActor-Package`, not `AppActor`: SwiftPM's per-target scheme has no test
# action, and xcodebuild refuses it with "not currently configured for the test
# action". The package-wide scheme is the one that carries the test targets.
ARGS=(
  -scheme AppActor-Package
  -destination "platform=iOS Simulator,name=$DEVICE"
  -skipPackagePluginValidation
  # The hostless simulator XCTest runner cannot access the system Keychain.
  'OTHER_SWIFT_FLAGS=$(inherited) -DAPPACTOR_SIMULATOR_TESTS'
)

if [ -n "$FILTER" ]; then
  ARGS+=(-only-testing:"AppActorTests/$FILTER")
fi

# `xcodebuild test` rather than `swift test --destination`: SwiftPM can compile
# for the simulator triple from the command line but cannot link an XCTest
# bundle for it, so the run fails at the link step with nothing useful to say.
set -o pipefail
xcodebuild test "${ARGS[@]}" 2>&1 | tail -60
