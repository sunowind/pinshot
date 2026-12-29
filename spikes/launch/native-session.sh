#!/bin/bash
# Black-box session probe: one long-lived process, three short-lived command
# processes sharing PINSHOT_PROBE_DIR. Run explicitly in a macOS desktop session.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
bin=${1:-"$root/build/SessionProbe"}
timeout_s=${PINSHOT_PROBE_TIMEOUT:-20}

case $timeout_s in
    ''|*[!0-9]*) echo "invalid PINSHOT_PROBE_TIMEOUT: $timeout_s" >&2; exit 2 ;;
esac
(( timeout_s > 0 )) || { echo "invalid PINSHOT_PROBE_TIMEOUT: $timeout_s" >&2; exit 2; }
[[ -x "$bin" ]] || { echo "probe binary not executable: $bin" >&2; exit 2; }

tmp=$(mktemp -d "/tmp/pinshot-native-session.XXXXXX")
tmp=$(cd "$tmp" && pwd -P)
# The probe must only use this absolute, per-run directory for its IPC state.
export PINSHOT_PROBE_DIR="$tmp"

main_pid=

show_logs() {
    local name
    for name in main.out main.err foreign.out foreign.err capture.out capture.err repeat.out repeat.err clipboard.out clipboard.err; do
        if [[ -s "$tmp/$name" ]]; then
            printf '%s:\n' "$name" >&2
            cat "$tmp/$name" >&2
        fi
    done
}

fail() {
    echo "$1" >&2
    show_logs
    exit 1
}

cleanup() {
    local pid
    for pid in $(jobs -pr); do
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    if [[ -n "$main_pid" ]] && kill -0 "$main_pid" 2>/dev/null; then
        kill -KILL "$main_pid" 2>/dev/null || true
        wait "$main_pid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

wait_for_line() {
    local marker=$1 pid=$2 out="$tmp/main.out"
    local tries=$((timeout_s * 20)) i rc
    for ((i = 0; i < tries; i++)); do
        if grep -qx "$marker" "$out" 2>/dev/null; then
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            rc=0
            wait "$pid" 2>/dev/null || rc=$?
            main_pid=
            fail "main process exited (status $rc) before $marker"
        fi
        sleep 0.05
    done
    fail "timed out waiting for $marker"
}

run_command() {
    local flag=$1 name=$2 out="$tmp/$2.out" err="$tmp/$2.err"
    local tries=$((timeout_s * 20)) i rc
    local executable=${3:-$bin} expected=${4:-0}
    "$executable" "$flag" >"$out" 2>"$err" &
    local pid=$!
    for ((i = 0; i < tries; i++)); do
        if ! kill -0 "$pid" 2>/dev/null; then
            rc=0
            wait "$pid" 2>/dev/null || rc=$?
            if (( rc != expected )); then
                fail "$name exited with status $rc (expected $expected)"
            fi
            return 0
        fi
        sleep 0.05
    done
    kill -TERM "$pid" 2>/dev/null || true
    sleep 0.1
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "timed out waiting for $flag"
}

wait_for_main_exit() {
    local tries=$((timeout_s * 20)) i rc
    for ((i = 0; i < tries; i++)); do
        if ! kill -0 "$main_pid" 2>/dev/null; then
            rc=0
            wait "$main_pid" 2>/dev/null || rc=$?
            main_pid=
            if (( rc != 0 )); then
                fail "main process exited with status $rc"
            fi
            return 0
        fi
        sleep 0.05
    done
    fail "timed out waiting for main process exit"
}

"$bin" >"$tmp/main.out" 2>"$tmp/main.err" &
main_pid=$!

wait_for_line READY "$main_pid"
# A second path must not be able to submit a command, even with the same UID.
cp "$bin" "$tmp/foreign"
run_command --clipboard foreign "$tmp/foreign" 1
run_command --capture capture
wait_for_line EDITOR "$main_pid"
run_command --capture repeat
wait_for_line CLOSED "$main_pid"
run_command --clipboard clipboard
wait_for_line PIN "$main_pid"
wait_for_main_exit

echo 'ok: READY -> capture -> EDITOR -> repeat -> CLOSED -> clipboard -> PIN, main exited 0'
