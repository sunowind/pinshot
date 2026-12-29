#!/bin/bash
# Offline compile check for pkg/desktop_ui/native.m.
# Compiles only to an object file and inspects symbols; it never links or runs the
# AppKit shell, creates windows, touches the menu bar, or requests screen recording permission.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pinshot-desktop-ui.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun clang -fobjc-arc -Wall -Wextra -Werror \
    -c "$root/pkg/desktop_ui/native.m" \
    -o "$tmp/native.o"
symbols=(
    pinshot_ui_tray_sync
    pinshot_ui_tray_hide
    pinshot_ui_poll
    pinshot_ui_app_wait
    pinshot_ui_settings_is_open
    pinshot_ui_pending_capture_spec
    pinshot_ui_pending_clipboard_spec
    pinshot_ui_settings_open
    pinshot_ui_settings_set_error
    pinshot_ui_settings_close
    pinshot_ui_about_open
    pinshot_ui_toast
    pinshot_ui_has_screen_permission
    pinshot_ui_prompt_screen_permission
    pinshot_ui_prefs_load
    pinshot_ui_prefs_save
    pinshot_ui_relaunch
    pinshot_ui_open_save_dir
    pinshot_ui_quick_save_png
    pinshot_ui_copy_text
    pinshot_ui_post_wakeup
)
nm -gU "$tmp/native.o" > "$tmp/symbols.txt"
for sym in "${symbols[@]}"; do
    if ! grep -qx "[0-9a-fA-F]* T _${sym}" "$tmp/symbols.txt"; then
        echo "missing exported symbol: $sym" >&2
        exit 1
    fi
done
echo "ok: pkg/desktop_ui/native.m compiled cleanly with ${#symbols[@]} exported symbols"

xcrun clang -fobjc-arc -Wall -Wextra -Werror \
    "$root/pkg/desktop_ui/check_native_tests.m" \
    -framework AppKit \
    -framework CoreGraphics \
    -framework Foundation \
    -framework ServiceManagement \
    -o "$tmp/check_native_tests"
"$tmp/check_native_tests"
