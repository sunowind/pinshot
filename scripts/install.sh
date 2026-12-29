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

if pgrep -x Pinshot >/dev/null 2>&1; then
    echo "Stopping running Pinshot instance..."
    pkill -x Pinshot || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if ! pgrep -x Pinshot >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done
fi

rm -rf "$app_dst"
ditto "$app_src" "$app_dst"
xattr -dr com.apple.quarantine "$app_dst" 2>/dev/null || true

sig_info=$(codesign -dvv "$app_dst" 2>&1 | grep -E '^(Authority|Signature)=' | head -n 2 | tr '\n' ' ')
echo "Installed: $app_dst"
if [[ -n "$sig_info" ]]; then
    echo "Signing:   $sig_info"
fi

if [[ "$open_after" -eq 1 ]]; then
    open "$app_dst"
    echo "Launched /Applications/Pinshot.app"
else
    echo "Run: open /Applications/Pinshot.app"
fi
