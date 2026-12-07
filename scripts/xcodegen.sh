#!/bin/zsh
# Runs XcodeGen: tools/xcodegen/bin/xcodegen if present (see README), else xcodegen on PATH.
set -euo pipefail
root=${0:A:h:h}
if [[ -x "$root/tools/xcodegen/bin/xcodegen" ]]; then
    exec "$root/tools/xcodegen/bin/xcodegen" "$@"
elif command -v xcodegen >/dev/null; then
    exec xcodegen "$@"
else
    echo "XcodeGen not found. Put it in tools/xcodegen/ or install it (brew install xcodegen); see README." >&2
    exit 1
fi
