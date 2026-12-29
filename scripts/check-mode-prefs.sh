#!/bin/bash
# Verifies mode preference persistence through real bundle/NSUserDefaults resolution.
set -euo pipefail
cd "$(dirname "$0")/.."

tmp=$(mktemp -d /tmp/pinshot-mode-prefs.XXXXXX)
domain="local.pinshot.prefscheck.$$.$RANDOM"
bundle="$tmp/ModePrefsCheck.app"
helper="$bundle/Contents/MacOS/ModePrefsCheck"

cleanup() {
    defaults delete "$domain" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/$domain.plist" 2>/dev/null || true
    rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$bundle/Contents/MacOS"
cp packaging/Info.plist "$bundle/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$domain" "$bundle/Contents/Info.plist"
plutil -replace CFBundleName -string ModePrefsCheck "$bundle/Contents/Info.plist"
plutil -replace CFBundleExecutable -string ModePrefsCheck "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist" >/dev/null

xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation \
    pinshot/styles.m scripts/check-mode-prefs.m -o "$helper"

run_helper() {
    local label=$1 expected=$2
    shift 2
    local out="$tmp/$label.out" err="$tmp/$label.err"
    "$helper" "$@" >"$out" 2>"$err"
    if [[ -s "$err" ]]; then
        cat "$err" >&2
        echo "unexpected stderr from $label" >&2
        exit 1
    fi
    local got
    got=$(<"$out")
    if [[ "$got" != "$expected" ]]; then
        echo "$label: expected $expected, got $got" >&2
        exit 1
    fi
}

expect_pref() {
    local expected=$1 got
    if ! got=$(defaults read "$domain" PinshotLaunchKeysV1 2>/dev/null); then
        echo "missing persisted preference in $domain" >&2
        exit 1
    fi
    if [[ "$got" != "$expected" ]]; then
        echo "persisted preference: expected $expected, got $got" >&2
        exit 1
    fi
}

run_helper initial 0 load
run_helper initial-specs "0 0" load-specs
run_helper save-positive 18248 save 18248
run_helper save-specs "" save-specs
run_helper standalone-specs "1007a 10400" load-specs
expect_pref 18248
run_helper load-positive 18248 load
run_helper save-negative -18248 save -18248
expect_pref -18248
run_helper load-negative -18248 load
run_helper command-specs "1007a 10400" load-specs

echo "ok: real bundle persisted mode and both custom shortcuts across processes"
