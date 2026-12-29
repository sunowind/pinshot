#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
scripts/bootstrap.sh
export PATH="$root/.local-tools:$PATH"
blood pkg fetch
blood --frozen check
blood --frozen lint
blood --frozen test
mkdir -p build
xcrun clang -fobjc-arc -Wall -Wextra -framework AppKit -framework CoreGraphics \
    -framework ScreenCaptureKit scripts/check-screen.m -o build/check-screen
build/check-screen
xcrun clang -fobjc-arc -Wall -Wextra -framework Foundation -framework CoreGraphics \
    -framework CoreText scripts/check-text.m -o build/check-text
build/check-text
xcrun clang -fobjc-arc -Wall -Wextra -framework Foundation -framework CoreGraphics \
    -framework ImageIO scripts/check-png.m -o build/check-png
build/check-png
spikes/launch/self-test.sh
spikes/launch/worker-self-test.sh
scripts/check-launch.sh
scripts/check-mode-prefs.sh
pkg/hotkey/check-native-stub.sh
pkg/desktop_ui/check-native.sh
scripts/build.sh app
bin=build/Pinshot.app/Contents/MacOS/Pinshot
usage=$("$bin" --help 2>&1)
[[ "$usage" == "Usage: Pinshot "* ]]
status=0
invalid=$("$bin" --unknown 2>&1) || status=$?
[[ "$status" == 64 && "$invalid" == "$usage" ]]
echo "ok: packaged startup help and unknown command"
scripts/check-shell-worker.sh "$bin"
