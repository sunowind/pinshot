#!/bin/bash
# Desktop-only probe. The temporary bundle never registers hotkeys or requests capture access.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /tmp/pinshot-menu.XXXXXX)
tmp=$(cd "$tmp" && pwd -P)
domain="local.pinshot.menucheck.$$.$RANDOM"
bundle="$tmp/MenuCheck.app"
helper="$bundle/Contents/MacOS/MenuCheck"
cleanup() {
    defaults delete "$domain" >/dev/null 2>&1 || true
    rm -rf "$tmp"
}
trap cleanup EXIT
mkdir -p "$bundle/Contents/MacOS"
plist="$bundle/Contents/Info.plist"
cp packaging/Info.plist "$plist"
plutil -replace CFBundleIdentifier -string "$domain" "$plist"
plutil -replace CFBundleExecutable -string MenuCheck "$plist"
plutil -replace CFBundleName -string MenuCheck "$plist"
xcrun clang -fobjc-arc -Wall -Wextra -Werror scripts/check-menu-bar.m \
    -framework AppKit -framework CoreGraphics -framework ServiceManagement -o "$helper"
"$helper" hide
"$helper" restore
echo "ok: menu contents, cross-process icon toggle, hidden startup and app reopen"
