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
scripts/build.sh app
