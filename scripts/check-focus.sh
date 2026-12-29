#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-background}" in
    background) launch=(-g -n -W) ;;
    foreground) launch=(-n -W) ;;
    *) echo 'usage: scripts/check-focus.sh [background|foreground]' >&2; exit 2 ;;
esac
scripts/build.sh focus
log=$(mktemp "$PWD/build/focus.XXXXXXXX")
# LaunchServices may report success even if the app hits a Blood assertion.
open "${launch[@]}" --stderr "$log" build/FocusProbe.app
cat "$log"
grep -q '^closed ' "$log" && ! grep -q 'blood trap:' "$log" || {
    echo "Focus probe did not complete. See $log" >&2
    exit 1
}
