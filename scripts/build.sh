#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
scripts/bootstrap.sh
export PATH="$root/.local-tools:$PATH"
mkdir -p build
case "${1:-app}" in
    app) target=Pinshot; entry=pinshot.main ;;
    focus) target=FocusProbe; entry=focus.main ;;
    *) echo 'usage: scripts/build.sh [app|focus]' >&2; exit 2 ;;
esac
resolve_codesign_identity() {
    if [[ -n "${PINSHOT_CODESIGN_IDENTITY:-}" ]]; then
        printf '%s\n' "$PINSHOT_CODESIGN_IDENTITY"
        return 0
    fi
    local identities
    identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
    local preferred
    preferred=$(printf '%s\n' "$identities" | sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*\([0-9A-F]\{40\}\)[[:space:]]*"[^"]*Pinshot[^"]*".*/\1/p' | head -n 1)
    if [[ -n "$preferred" ]]; then
        printf '%s\n' "$preferred"
        return 0
    fi
    local first
    first=$(printf '%s\n' "$identities" | sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]*\([0-9A-F]\{40\}\)[[:space:]]*".*/\1/p' | head -n 1)
    if [[ -n "$first" ]]; then
        printf '%s\n' "$first"
        return 0
    fi
    printf '%s\n' "-"
}
identity=$(resolve_codesign_identity)
app="$root/build/$target.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
(
    blood pkg fetch
    blood --frozen build "$entry" -o "$app/Contents/MacOS/$target"
)
if [[ "$target" == Pinshot ]]; then
    xcrun clang -fobjc-arc -Wall -Wextra -O2 -framework AppKit -framework CoreGraphics \
        -framework Foundation -framework ImageIO scripts/make-icon.m -o build/make-icon
    iconset="$root/build/Pinshot.iconset"
    rm -rf "$iconset"
    build/make-icon "$iconset"
    mkdir -p "$app/Contents/Resources"
    iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
fi
plist="$app/Contents/Info.plist"
cp packaging/Info.plist "$plist"
if [[ "$target" == FocusProbe ]]; then
    plutil -replace CFBundleName -string "$target" "$plist"
    plutil -replace CFBundleExecutable -string "$target" "$plist"
    plutil -replace CFBundleIdentifier -string local.pinshot.focus "$plist"
fi
plutil -lint "$plist"
codesign --force --sign "$identity" "$app"
codesign --verify --strict "$app"
echo "$app"
