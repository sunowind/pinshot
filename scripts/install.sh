#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD

open_after=0
for arg in "$@"; do
    case "$arg" in
        --open) open_after=1 ;;
        -h|--help)
            echo "usage: scripts/install.sh [--open]"
            echo "Builds Pinshot.app with a stable local code-signing identity (when available)"
            echo "and installs it into /Applications/Pinshot.app."
            exit 0
            ;;
        *)
            echo "usage: scripts/install.sh [--open]" >&2
            exit 2
            ;;
    esac
done

app_src="$root/build/Pinshot.app"
app_dst="/Applications/Pinshot.app"

scripts/build.sh app

app_bin="$app_dst/Contents/MacOS/Pinshot"
if pgrep -f "$app_bin" >/dev/null 2>&1; then
    echo "Stopping running Pinshot instance..."
    pkill -f "$app_bin" || true
    for _ in $(seq 1 30); do
        if ! pgrep -f "$app_bin" >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done
    if pgrep -f "$app_bin" >/dev/null 2>&1; then
        echo "Force stopping stuck Pinshot instance..."
        pkill -9 -f "$app_bin" || true
        sleep 0.2
    fi
fi

app_stage="/Applications/.Pinshot.app.new.$$"
app_backup="/Applications/.Pinshot.app.old.$$"
cleanup_stage() {
    rm -rf "$app_stage"
}
trap cleanup_stage EXIT

rm -rf "$app_stage" "$app_backup"
ditto "$app_src" "$app_stage"
xattr -dr com.apple.quarantine "$app_stage" 2>/dev/null || true

if [[ -d "$app_dst" ]]; then
    mv "$app_dst" "$app_backup"
fi
if mv "$app_stage" "$app_dst"; then
    rm -rf "$app_backup"
else
    if [[ -d "$app_backup" ]]; then
        mv "$app_backup" "$app_dst" || true
    fi
    echo "Failed to replace $app_dst" >&2
    exit 1
fi

sig_info=$(codesign -dvv "$app_dst" 2>&1 | grep -E '^(Authority|Signature)=' | head -n 2 | tr '\n' ' ')
echo "Installed: $app_dst"
if [[ -n "$sig_info" ]]; then
    echo "Signing:   $sig_info"
    if [[ "$sig_info" == *"Signature=adhoc"* ]]; then
        echo "WARNING: ad-hoc signature may reset macOS Screen Recording permission after reinstall." >&2
    fi
fi

if [[ "$open_after" -eq 1 ]]; then
    open "$app_dst"
    echo "Launched /Applications/Pinshot.app"
else
    echo "Run: open /Applications/Pinshot.app"
fi
