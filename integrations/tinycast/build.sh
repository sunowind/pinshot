#!/bin/bash
# Build build/pinshot.tcext and bind it to an absolute Pinshot.app path.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd "$script_dir/../.." && pwd -P)

if (($# > 1)); then
    echo "Usage: $0 [path/to/Pinshot.app]" >&2
    exit 2
fi

app_input=${1:-"$repo_root/build/Pinshot.app"}
if [[ "$app_input" != /* ]]; then
    app_input="$PWD/$app_input"
fi
if [[ ! -d "$app_input" ]]; then
    echo "Pinshot.app not found: $app_input" >&2
    exit 1
fi
app_path=$(cd "$app_input" && pwd -P)
if [[ "$app_path" != *.app ]]; then
    echo "Expected a .app bundle: $app_path" >&2
    exit 1
fi
if [[ "$app_path" == *$'\n'* || "$app_path" == *$'\r'* ]]; then
    echo "App path must be a single line" >&2
    exit 1
fi

bundle="$repo_root/build/pinshot.tcext"
if [[ -L "$bundle" ]]; then
    echo "Refusing to replace symlink $bundle" >&2
    exit 1
fi
mkdir -p "$repo_root/build"

swift build --package-path "$script_dir" -c release --product pinshot
swift build --package-path "$script_dir" -c release --product PinshotPacker
bin_dir=$(swift build --package-path "$script_dir" -c release --show-bin-path)
"$bin_dir/PinshotPacker" "$script_dir/pinshot" "$bin_dir/pinshot" "$bundle" "$app_path"
echo "$bundle"
