#!/bin/bash
# Compile pkg/hotkey/native.m against the fake Carbon shim and run pure state-machine tests.
# This never links Carbon and cannot register real global hotkeys or touch screen/clipboard.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pinshot-hotkey-stub.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror \
    -I "$root/pkg/hotkey/stub_test" \
    "$root/pkg/hotkey/native.m" \
    "$root/pkg/hotkey/stub_test/native_stub_tests.m" \
    -o "$tmp/hotkey-stub-tests"
"$tmp/hotkey-stub-tests"
