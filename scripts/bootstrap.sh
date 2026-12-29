#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=0.0.26
sha=d057a989731a975d68da322a5cee546b72dff5a0553ae9a7df0bf3cdbe2bf028
if [[ "$(uname -sm)" != "Darwin arm64" ]]; then
    echo 'Pinshot requires Apple Silicon macOS.' >&2
    exit 1
fi
xcrun --find clang >/dev/null
if [[ ! -d .local-tools ]]; then
    tmp=$(mktemp -d .blood-install.XXXXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    curl --fail --location --retry 2 --silent --show-error \
        "https://github.com/anomalyco/blood/releases/download/v$version/blood-$version-macos-arm64.tar.gz" \
        -o "$tmp/archive"
    echo "$sha  $tmp/archive" | shasum -a 256 -c -
    tar -xzf "$tmp/archive" -C "$tmp"
    rm "$tmp/archive"
    mv "$tmp" .local-tools
    trap - EXIT
fi
installed=$(.local-tools/blood --version)
echo "$installed"
[[ "$installed" == "blood $version "* ]] || { echo 'Unexpected local Blood version' >&2; exit 1; }
if [[ -f .local-tools/share/skill/SKILL.md ]]; then
    mkdir -p .agents/skills
    ln -sfn ../../.local-tools/share/skill .agents/skills/blood
fi
