#!/bin/bash
# Offline, multi-process probe for fixed-command delivery and peer checks.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "/tmp/pinshot-launch.XXXXXX")
cleanup() {
    # Only terminate children that are still jobs of this shell.
    for pid in $(jobs -pr); do
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    rm -rf "$tmp"
}
trap cleanup EXIT

bin="$tmp/pinshot_launch_probe"
intruder="$tmp/intruder"
xcrun clang -Wall -Wextra -Werror "$here/probe.c" -o "$bin"
# Same bytes, different executable path.
cp "$bin" "$intruder"

wait_ready() {
    local log=$1 sock=$2 pid=$3
    for _ in $(seq 1 150); do
        if grep -q '^ready ' "$log" 2>/dev/null && [[ -S "$sock" ]]; then return 0; fi
        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            cat "$log" >&2 || true
            echo 'server exited before ready' >&2
            return 1
        fi
        sleep 0.02
    done
    cat "$log" >&2 || true
    echo 'server not ready' >&2
    return 1
}

sock="$tmp/launch.sock"
log="$tmp/server.log"
"$bin" server "$sock" >"$log" 2>&1 &
server_pid=$!

wait_ready "$log" "$sock" "$server_pid"

expect_ok() {
    local command=$1 seq=$2 cap=$3 pin=$4 out
    out=$("$bin" client "$sock" "$command")
    local want="OK $command pid=$server_pid seq=$seq capture=$cap pin=$pin"
    [[ "$out" == "$want" ]] || { echo "unexpected response for $command: $out (want $want)" >&2; exit 1; }
}

expect_ok Capture 1 1 0
expect_ok PinClipboard 2 1 1
expect_ok Capture 3 2 1
expect_ok PinClipboard 4 2 2

set +e
out=$("$bin" client "$sock" Copy)
rc=$?
set -e
[[ $rc -eq 1 && "$out" == "ERR unknown-command" ]] || {
    echo "unknown command not rejected: rc=$rc out=$out" >&2; exit 1
}

set +e
out=$("$intruder" client "$sock" Capture)
rc=$?
set -e
[[ $rc -eq 1 && "$out" == "ERR unauthorized" ]] || {
    echo "unrelated binary not rejected: rc=$rc out=$out" >&2; exit 1
}

# Rejection must not consume a sequence number or stop the same process.
expect_ok Capture 5 3 2
grep -q '^reject unknown peer=' "$log"
grep -q '^reject peer pid=.* uid=' "$log"

kill -TERM "$server_pid"
wait "$server_pid"
[[ ! -e "$sock" ]] || { echo 'socket not removed on exit' >&2; exit 1; }
grep -q '^cleanup: socket removed capture=3 pin=2 seq=5' "$log"

echo 'ok: 5 fixed commands to one pid, unknown and unrelated peer rejected, socket removed on exit'

# Four simultaneous starts must yield one ready owner and three lock refusals.
pids=()
for i in 0 1 2 3; do
    "$bin" server "$sock" >"$tmp/start$i.log" 2>&1 &
    pids+=("$!")
done
for _ in $(seq 1 150); do
    if grep -q '^ready ' "$tmp"/start*.log; then break; fi
    sleep 0.02
done
owners=0
for i in 0 1 2 3; do
    if grep -q '^ready ' "$tmp/start$i.log"; then
        server_pid=${pids[$i]}
        owners=$((owners + 1))
    else
        rc=0
        wait "${pids[$i]}" || rc=$?
        [[ $rc == 3 ]] && grep -q 'lock busy' "$tmp/start$i.log" || {
            cat "$tmp"/start*.log >&2
            exit 1
        }
    fi
done
[[ $owners == 1 ]]
expect_ok Capture 1 1 0
socket_id=$(stat -f '%d:%i' "$sock")
rc=0
"$bin" server "$sock" >"$log" 2>&1 || rc=$?
[[ $rc == 3 && "$(stat -f '%d:%i' "$sock")" == "$socket_id" ]]
expect_ok Capture 2 2 0

# A crash leaves the stale socket behind. The replacement starts with fresh state.
kill -KILL "$server_pid"
rc=0
wait "$server_pid" 2>/dev/null || rc=$?
[[ $rc == 137 && -S "$sock" ]]
"$bin" server "$sock" >"$tmp/takeover.log" 2>&1 &
server_pid=$!
wait_ready "$tmp/takeover.log" "$sock" "$server_pid"
expect_ok Capture 1 1 0

# Neither cleanup nor startup may unlink a regular file at the socket path.
rm "$sock"
printf 'sentinel\n' >"$sock"
file_id=$(stat -f '%d:%i' "$sock")
kill -TERM "$server_pid"
wait "$server_pid"
grep -q '^cleanup: socket path changed' "$tmp/takeover.log"
rc=0
"$bin" server "$sock" >"$log" 2>&1 || rc=$?
[[ $rc == 2 && -f "$sock" && "$(cat "$sock")" == sentinel ]]
[[ "$(stat -f '%d:%i' "$sock")" == "$file_id" ]]
grep -q 'not a socket' "$log"
echo 'ok: one concurrent owner, active socket preserved, SIGKILL takeover, regular file preserved'
