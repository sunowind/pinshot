#!/bin/bash
# Offline/isolated verification of the packaged `Pinshot --worker` process:
# - starts in a private temp dir (never touches the default launch socket or user clipboard/screen)
# - verifies `worker.sock` creation, unauthorized peer rejection, warm-idle auto-exit, and socket cleanup.
set -euo pipefail
cd "$(dirname "$0")/.."

bin="${1:-build/Pinshot.app/Contents/MacOS/Pinshot}"
if [[ ! -x "$bin" ]]; then
    echo "missing packaged binary: $bin" >&2
    exit 1
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pinshot-worker-check.XXXXXX")
chmod 700 "$tmp"
wpid=""
cleanup() {
    if [[ -n "$wpid" ]] && kill -0 "$wpid" 2>/dev/null; then
        kill "$wpid" 2>/dev/null || true
        wait "$wpid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

"$bin" --worker --worker-dir "$tmp" --idle-ms 600 &
wpid=$!

for _ in $(seq 1 60); do
    [[ -S "$tmp/worker.sock" ]] && break
    sleep 0.05
done
if [[ ! -S "$tmp/worker.sock" ]]; then
    echo "worker.sock was not created" >&2
    exit 1
fi

# A different executable (python3) must be rejected by peer identity check.
reply=$(python3 - "$tmp/worker.sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(2.0)
s.connect(sys.argv[1])
s.sendall(b"CMD 1\n")
data = s.recv(128).decode("utf-8", "replace").strip()
s.close()
print(data)
PY
)
if [[ "$reply" != "ERR unauthorized" ]]; then
    echo "expected ERR unauthorized from worker.sock, got: $reply" >&2
    exit 1
fi

wait "$wpid"
rc=$?
wpid=""
if [[ "$rc" != "0" ]]; then
    echo "worker exited with unexpected status: $rc" >&2
    exit 1
fi
if [[ -e "$tmp/worker.sock" ]]; then
    echo "worker.sock was not removed on idle exit" >&2
    exit 1
fi

echo "ok: packaged --worker rejects unauthorized peers, auto-exits cleanly after idle window and removes worker.sock"
