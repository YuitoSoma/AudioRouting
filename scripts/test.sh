#!/bin/zsh
# Generates the Xcode project and runs the tests.
# Usage: scripts/test.sh [extra xcodebuild arguments], e.g.
#   scripts/test.sh -skip-testing:AudioRoutingTests/IntegrationTests
set -euo pipefail
root=${0:A:h:h}
cd "$root"
scripts/xcodegen.sh generate --quiet
xcodebuild test \
    -project AudioRouting.xcodeproj \
    -scheme AudioRouting \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath build \
    "$@"
