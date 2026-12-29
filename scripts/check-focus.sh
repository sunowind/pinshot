#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build.sh focus
log=$(mktemp "$PWD/build/focus.XXXXXXXX")
# LaunchServices may report success even if the app hits a Blood assertion.
open -g -n -W --stderr "$log" build/FocusProbe.app
cat "$log"
grep -q '^closed ' "$log" && ! grep -q 'blood trap:' "$log" || {
    echo "Focus probe did not complete. See $log" >&2
    exit 1
}
