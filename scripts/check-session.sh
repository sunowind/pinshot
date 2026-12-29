#!/bin/bash
# Opens temporary native windows. Run explicitly in a macOS desktop session.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/bootstrap.sh
export PATH="$PWD/.local-tools:$PATH"
mkdir -p build
blood pkg fetch
blood --frozen build pinshot.probe.main --dev -o build/SessionProbe
bash spikes/launch/native-session.sh
echo 'ok: editor survived last pin close, queued memory image opened after cancel, idle runner exited'
