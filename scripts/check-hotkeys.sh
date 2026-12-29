#!/bin/bash
# Explicit desktop probe: registers real Carbon hotkeys briefly and delivers
# synthetic events to this process only. Never posts system keystrokes.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pinshot-hotkeys.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror \
    pkg/hotkey/native.m scripts/check-hotkeys.m \
    -framework AppKit -framework Carbon -o "$tmp/check-hotkeys"
"$tmp/check-hotkeys"
