#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /tmp/pinshot-launch.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
flags=(-Wall -Wextra -Werror pkg/launch/launch_native.c)
xcrun clang "${flags[@]}" scripts/check-handoff.c -o "$tmp/handoff"
"$tmp/handoff" "$tmp"
xcrun clang "${flags[@]}" pkg/launch/launch_selftest.c -o "$tmp/channel"
cp "$tmp/channel" "$tmp/foreign"
"$tmp/channel" selftest "$tmp" "$tmp/foreign"
