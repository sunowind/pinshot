#!/bin/bash
# Offline verification: no Pinshot launch, no screen capture, no system clipboard, no host install.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

swift build --package-path "$script_dir"
swift test --package-path "$script_dir"
bin_dir=$(swift build --package-path "$script_dir" --show-bin-path)
binary="$bin_dir/pinshot"
packer="$bin_dir/PinshotPacker"

fake_app="$tmp/Fake Pinshot.app"
mkdir -p "$fake_app"
bundle="$tmp/pinshot.tcext"
"$packer" "$script_dir/pinshot" "$binary" "$bundle" "$fake_app"
python3 "$script_dir/tests/check.py" bundle "$bundle" "$fake_app" "$binary"

bad_bundle="$tmp/bad.tcext"
if "$packer" "$script_dir/pinshot" "$binary" "$bad_bundle" "relative/Pinshot.app" \
    >"$tmp/bad.log" 2>&1; then
    echo "Packer unexpectedly accepted a relative app path" >&2
    exit 1
fi
[[ ! -e "$bad_bundle" ]]

python3 "$script_dir/tests/check.py" protocol "$binary"
bash -n "$script_dir/build.sh"
echo "Offline Tinycast verification passed"
