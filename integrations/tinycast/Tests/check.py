#!/usr/bin/env python3
"""Offline checks for Pinshot's Tinycast .tcext adapter.

No real Pinshot process, screen capture, clipboard, or Tinycast host is touched.
"""
import hashlib
import json
import os
import select
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time


def fail(message):
    raise AssertionError(message)


def sha256(path):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def check_bundle(bundle, expected_app, expected_binary):
    manifest_path = os.path.join(bundle, "Contents/Resources/extension.json")
    with open(manifest_path, "r", encoding="utf-8") as handle:
        manifest = json.load(handle)
    assert manifest["api"] == "1.0", manifest
    assert manifest["id"] == "pinshot", manifest
    commands = {command["name"]: command for command in manifest["commands"]}
    assert set(commands) == {"capture", "pin-clipboard"}, commands.keys()
    for command in commands.values():
        assert command["mode"] == "no-view", command
        assert not command.get("arguments"), command
    assert manifest["permissions"] == [], manifest

    executable = os.path.join(bundle, "Contents/MacOS/pinshot")
    assert os.path.isfile(executable) and not os.path.islink(executable)
    assert os.access(executable, os.X_OK), executable
    assert sha256(executable) == sha256(expected_binary), "packed binary differs"

    bound_path = os.path.join(bundle, "Contents/Resources/pinshot-app-path")
    with open(bound_path, "r", encoding="utf-8") as handle:
        assert handle.read().strip() == expected_app, "bound app path differs"

    icon = os.path.join(bundle, "Contents/Resources/assets/icon.png")
    assert os.path.isfile(icon) and not os.path.islink(icon)
    with open(icon, "rb") as handle:
        assert handle.read(8) == b"\x89PNG\r\n\x1a\n", "invalid icon PNG"


class FrameReader:
    def __init__(self, fd):
        self.fd = fd
        self.buffer = bytearray()

    def _read_some(self, timeout):
        ready, _, _ = select.select([self.fd], [], [], timeout)
        if not ready:
            fail("timed out waiting for extension frame")
        chunk = os.read(self.fd, 65536)
        if not chunk:
            fail("extension closed stdout early")
        self.buffer.extend(chunk)

    def read(self, timeout=3.0):
        deadline = time.monotonic() + timeout
        while len(self.buffer) < 4:
            self._read_some(max(0.0, deadline - time.monotonic()))
        length = struct.unpack("<I", bytes(self.buffer[:4]))[0]
        assert 1 <= length <= (8 << 20), length
        while len(self.buffer) < length + 4:
            self._read_some(max(0.0, deadline - time.monotonic()))
        payload = bytes(self.buffer[4:4 + length])
        del self.buffer[:4 + length]
        return json.loads(payload.decode("utf-8"))


def write_frame(stdin, frame):
    payload = json.dumps(frame, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    stdin.write(struct.pack("<I", len(payload)) + payload)
    stdin.flush()


def start_frame(command, locale="zh-Hans", arguments=None):
    frame = {
        "type": "start",
        "api": "1.0",
        "command": command,
        "reason": "user",
        "preferences": {},
        "dataFolder": "file:///tmp/",
        "locale": locale,
        "appearance": "light",
    }
    if arguments is not None:
        frame["arguments"] = arguments
    return frame


def make_fixture(root, binary, bind_path=True, bound_app="/tmp/Fake Pinshot.app"):
    bundle = os.path.join(root, "pinshot.tcext")
    executable = os.path.join(bundle, "Contents/MacOS/pinshot")
    resources = os.path.join(bundle, "Contents/Resources")
    os.makedirs(os.path.dirname(executable), exist_ok=True)
    os.makedirs(resources, exist_ok=True)
    shutil.copy2(binary, executable)
    os.chmod(executable, 0o755)
    if bind_path:
        with open(os.path.join(resources, "pinshot-app-path"), "w", encoding="utf-8") as handle:
            handle.write(bound_app + "\n")
    return executable


def make_stub_open(path):
    script = """#!/usr/bin/env python3
import json, os, select, sys
stdin_data = b"<open>"
try:
    ready, _, _ = select.select([0], [], [], 0.3)
    if ready:
        stdin_data = os.read(0, 65536)
except Exception as error:
    stdin_data = ("<error:%s>" % error).encode()
sys.stdout.write("STUB STDOUT NOISE\\n")
sys.stdout.flush()
sys.stderr.write("STUB STDERR NOISE\\n")
sys.stderr.flush()
with open(os.environ["PINSHOT_TEST_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps({
        "args": sys.argv[1:],
        "stdin": stdin_data.decode("utf-8", "replace"),
    }, sort_keys=True) + "\\n")
sys.exit(int(os.environ.get("PINSHOT_TEST_OPEN_STATUS", "0")))
"""
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(script)
    os.chmod(path, stat.S_IRWXU)


class Session:
    def __init__(self, executable, stub, log, status=0):
        env = dict(os.environ)
        env["PINSHOT_OPEN_EXECUTABLE"] = stub
        env["PINSHOT_TEST_LOG"] = log
        env["PINSHOT_TEST_OPEN_STATUS"] = str(status)
        self.process = subprocess.Popen(
            [executable],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            env=env,
        )
        self.reader = FrameReader(self.process.stdout.fileno())

    def send(self, frame):
        write_frame(self.process.stdin, frame)

    def read(self):
        return self.reader.read()

    def close(self, expect_code=0):
        self.send({"type": "stop", "reason": "closed"})
        self.process.stdin.close()
        try:
            code = self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.kill()
            fail("extension did not exit after stop")
        stderr = self.process.stderr.read().decode("utf-8", "replace")
        assert code == expect_code, (code, stderr)
        assert "STUB STDOUT NOISE" not in stderr, stderr
        assert "STUB STDERR NOISE" not in stderr, stderr
        return stderr


def read_log(path):
    if not os.path.exists(path):
        return []
    with open(path, "r", encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


def test_success(binary, root):
    stub = os.path.join(root, "open-stub.py")
    make_stub_open(stub)
    app_path = os.path.join(root, "Fake Pinshot.app")
    os.makedirs(app_path, exist_ok=True)

    cases = [
        ("capture", "--capture", {"unexpected": "--help"}),
        ("pin-clipboard", "--clipboard", {"unexpected": "--capture"}),
    ]
    for index, (command, flag, arguments) in enumerate(cases):
        work = os.path.join(root, "success-%d" % index)
        os.makedirs(work)
        executable = make_fixture(work, binary, bound_app=app_path)
        log = os.path.join(work, "open.log")
        session = Session(executable, stub, log)
        session.send(start_frame(command, arguments=arguments))
        frame = session.read()
        assert frame == {"type": "finish"}, frame
        session.close()
        entries = read_log(log)
        assert len(entries) == 1, entries
        assert entries[0]["args"] == ["-g", "-n", app_path, "--args", flag], entries
        assert entries[0]["stdin"] == "", entries


def test_open_failure(binary, root):
    stub = os.path.join(root, "open-stub.py")
    make_stub_open(stub)
    app_path = os.path.join(root, "Fake Pinshot.app")
    os.makedirs(app_path, exist_ok=True)
    work = os.path.join(root, "open-failure")
    os.makedirs(work)
    executable = make_fixture(work, binary, bound_app=app_path)
    log = os.path.join(work, "open.log")
    session = Session(executable, stub, log, status=7)
    session.send(start_frame("capture", locale="en-US"))
    request = session.read()
    assert request["type"] == "request", request
    assert request["call"]["type"] == "show-toast", request
    assert request["call"]["toast"]["style"] == "failure", request
    assert "Pinshot" in request["call"]["toast"]["message"], request
    session.send({"type": "reply", "id": request["id"]})
    frame = session.read()
    assert frame == {"type": "finish"}, frame
    session.close()
    entries = read_log(log)
    assert entries[0]["args"] == ["-g", "-n", app_path, "--args", "--capture"], entries
    assert entries[0]["stdin"] == "", entries


def test_bound_path_missing(binary, root):
    stub = os.path.join(root, "open-stub.py")
    make_stub_open(stub)
    work = os.path.join(root, "bound-missing")
    os.makedirs(work)
    executable = make_fixture(work, binary, bind_path=False)
    log = os.path.join(work, "open.log")
    session = Session(executable, stub, log)
    session.send(start_frame("capture"))
    request = session.read()
    assert request["type"] == "request", request
    assert request["call"]["type"] == "show-toast", request
    assert request["call"]["toast"]["style"] == "failure", request
    session.send({"type": "reply", "id": request["id"]})
    assert session.read() == {"type": "finish"}
    session.close()
    assert read_log(log) == [], read_log(log)


def test_unknown_command(binary, root):
    stub = os.path.join(root, "open-stub.py")
    make_stub_open(stub)
    app_path = os.path.join(root, "Fake Pinshot.app")
    os.makedirs(app_path, exist_ok=True)
    work = os.path.join(root, "unknown")
    os.makedirs(work)
    executable = make_fixture(work, binary, bound_app=app_path)
    log = os.path.join(work, "open.log")
    session = Session(executable, stub, log)
    session.send(start_frame("capture-extra"))
    request = session.read()
    assert request["type"] == "request", request
    assert request["call"]["type"] == "show-toast", request
    assert request["call"]["toast"]["style"] == "failure", request
    session.send({"type": "reply", "id": request["id"]})
    assert session.read() == {"type": "finish"}
    session.close()
    assert read_log(log) == []


def check_protocol(binary):
    with tempfile.TemporaryDirectory(prefix="pinshot-tinycast-") as root:
        test_success(binary, root)
        test_open_failure(binary, root)
        test_bound_path_missing(binary, root)
        test_unknown_command(binary, root)
    print("Protocol and launch checks passed")


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "bundle":
        check_bundle(sys.argv[2], sys.argv[3], sys.argv[4])
        print("Bundle checks passed")
    elif len(sys.argv) == 3 and sys.argv[1] == "protocol":
        check_protocol(sys.argv[2])
    else:
        print("Usage: check.py bundle <bundle> <app-path> <binary>", file=sys.stderr)
        print("       check.py protocol <binary>", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AssertionError as error:
        print("Offline check failed:", error, file=sys.stderr)
        sys.exit(1)
