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
app="$root/build/$target.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
(
    blood pkg fetch
    blood --frozen build "$entry" -o "$app/Contents/MacOS/$target"
)
plist="$app/Contents/Info.plist"
cp packaging/Info.plist "$plist"
if [[ "$target" == FocusProbe ]]; then
    plutil -replace CFBundleName -string "$target" "$plist"
    plutil -replace CFBundleExecutable -string "$target" "$plist"
    plutil -replace CFBundleIdentifier -string local.pinshot.focus "$plist"
fi
plutil -lint "$plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app"
