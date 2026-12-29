#!/bin/bash
# Offline, two-process probe for fixed-command delivery and peer checks.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pinshot-launch.XXXXXX")
server_pid=
cleanup() {
    if [[ -n "${server_pid:-}" ]] && kill -0 "$server_pid" 2>/dev/null; then
        kill -KILL "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

bin="$tmp/pinshot_launch_probe"
intruder="$tmp/intruder"
xcrun clang -Wall -Wextra -Werror "$here/probe.c" -o "$bin"
# Same bytes, different executable path.
cp "$bin" "$intruder"

sock="$tmp/launch.sock"
log="$tmp/server.log"
"$bin" server "$sock" >"$log" 2>&1 &
server_pid=$!

for _ in $(seq 1 100); do
    if grep -q '^ready ' "$log" 2>/dev/null && [[ -S "$sock" ]]; then break; fi
    kill -0 "$server_pid" 2>/dev/null || { cat "$log" >&2; echo 'server exited early' >&2; exit 1; }
    sleep 0.02
done
grep -q '^ready ' "$log" && [[ -S "$sock" ]] || { cat "$log" >&2; echo 'server not ready' >&2; exit 1; }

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
for _ in $(seq 1 100); do
    kill -0 "$server_pid" 2>/dev/null || break
    sleep 0.02
done
if kill -0 "$server_pid" 2>/dev/null; then
    echo 'server did not exit on SIGTERM' >&2
    exit 1
fi
set +e
wait "$server_pid"
server_rc=$?
set -e
server_pid=
[[ $server_rc -eq 0 ]] || { cat "$log" >&2; echo "server exit $server_rc" >&2; exit 1; }
[[ ! -e "$sock" ]] || { echo 'socket not removed on exit' >&2; exit 1; }
grep -q '^cleanup: socket removed capture=3 pin=2 seq=5' "$log"

echo 'ok: 5 fixed commands to one pid, unknown and unrelated peer rejected, socket removed on exit'
