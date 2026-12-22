from __future__ import annotations

import json
import os
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from tests.clipboard_fakes import WAIT, alive, wait_until

ROOT = Path(__file__).resolve().parents[1]
RECEIVER = ROOT / "client" / "diarchy-file-portal-receiver"

# Stands for `ssh` and the host portal behind it. The mode file says what the host does.
FAKE_SSH = """\
#!__PYTHON__
import json, os, struct, sys
from pathlib import Path

root = Path(__file__).parent
with open(root / "attempts", "a") as log:
    log.write(f"{os.getpid()}\\n")
mode = (root / "mode").read_text()
if mode == "down":
    sys.exit(255)


def send(record):
    payload = json.dumps(record).encode()
    os.write(1, struct.pack("!I", len(payload)) + payload)


send({"type": "session", "status": "ready"})
if mode == "item" and not (root / "acks").exists():
    send({"type": "ready", "id": "one", "name": "item.txt", "kind": "file", "size": 1, "mtime": 1})
stream = sys.stdin.buffer
while header := stream.read(4):
    with open(root / "acks", "a") as log:
        log.write(stream.read(struct.unpack("!I", header)[0]).decode() + "\\n")
"""

# Stands for `diarchy-file get`: it runs until the test releases it.
FAKE_GET = """\
#!__PYTHON__
import os, time
from pathlib import Path

root = Path(__file__).parent
(root / "get-started").touch()
while not (root / "release").exists():
    time.sleep(0.01)
print("get name=item.txt status=ok")
"""


class ReconnectTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for name, body in (("ssh", FAKE_SSH), ("get", FAKE_GET)):
            path = self.root / name
            path.write_text(body.replace("__PYTHON__", sys.executable))
            path.chmod(0o755)
        route = self.root / "route.sh"
        route.write_text(
            "select_diarchy_route() { DIARCHY_SSH_ALIAS=test; diarchy_ssh_options=(-o BatchMode=yes); }\n"
        )
        self.ready = self.root / "runtime" / "receiver.ready"
        self.env = os.environ | {
            "HOME": str(self.root),
            "SSH_BIN": str(self.root / "ssh"),
            "DIARCHY_FILE_BIN": str(self.root / "get"),
            "DIARCHY_FILE_ROUTE_SH": str(route),
            "DIARCHY_FILE_PORTAL_READY_FILE": str(self.ready),
        }
        self.mode("up")

    def mode(self, value: str) -> None:
        (self.root / "mode").write_text(value)

    def start(self) -> subprocess.Popen[bytes]:
        process = subprocess.Popen([str(RECEIVER)], env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def stop() -> None:
            (self.root / "release").touch()
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=WAIT)

        self.addCleanup(stop)
        return process

    def attempts(self) -> list[int]:
        path = self.root / "attempts"
        return [int(line) for line in path.read_text().split()] if path.exists() else []

    def test_reconnect_signal_drops_the_session_and_starts_one_at_once(self) -> None:
        process = self.start()
        wait_until(self.ready.exists, "never ready")
        first = self.attempts()[0]
        process.send_signal(signal.SIGUSR1)
        wait_until(lambda: len(self.attempts()) == 2, "no new session")
        wait_until(self.ready.exists, "not ready again")
        wait_until(lambda: not alive(first), "the old session stayed")
        self.assertIsNone(process.poll())

    def test_reconnect_signal_forgets_the_backoff(self) -> None:
        self.mode("down")
        process = self.start()
        wait_until(lambda: len(self.attempts()) == 3, "no retries")  # the next one is 4 s away
        started = time.monotonic()
        process.send_signal(signal.SIGUSR1)
        wait_until(lambda: len(self.attempts()) == 4, "no attempt after the signal")
        self.assertLess(time.monotonic() - started, 3.5)

    def test_reconnect_signal_during_a_transfer_waits_for_its_answer(self) -> None:
        self.mode("item")
        process = self.start()
        wait_until((self.root / "get-started").exists, "the transfer never started")
        process.send_signal(signal.SIGUSR1)
        time.sleep(0.5)
        self.assertEqual(len(self.attempts()), 1)
        (self.root / "release").touch()
        wait_until(lambda: len(self.attempts()) == 2, "no new session after the transfer")
        acks = [json.loads(line) for line in (self.root / "acks").read_text().splitlines()]
        self.assertEqual(acks, [{"type": "ack", "id": "one", "status": "ok"}])

    def test_termination_ends_a_session_and_a_pause(self) -> None:
        for mode in ("up", "down"):
            with self.subTest(mode=mode):
                self.mode(mode)
                (self.root / "attempts").unlink(missing_ok=True)
                process = self.start()
                wait_until(lambda: len(self.attempts()) == (1 if mode == "up" else 3), "not started")
                process.terminate()
                process.wait(timeout=3)
                self.assertFalse(self.ready.exists())
                wait_until(lambda: not any(alive(pid) for pid in self.attempts()), "a session stayed")


if __name__ == "__main__":
    unittest.main()
