"""A new host session ends the older one of its kind: after a Mac sleep, sshd keeps the dead session for hours."""

from __future__ import annotations

import json
import os
import socket
import stat
import struct
import subprocess
import sys
import textwrap
import time
import unittest
from pathlib import Path

from tests.clipboard_fakes import WAIT, Peer, WaylandSession, alive, frame, wait_until

ROOT = Path(__file__).resolve().parents[1]
CLIPBOARD = ROOT / "host" / "diarchy-clipboard-remote"
PORTAL = ROOT / "host" / "diarchy-file-portal-remote"


class TakeoverCase(unittest.TestCase):
    def setUp(self) -> None:
        self.session = WaylandSession()  # its root is also XDG_RUNTIME_DIR
        self.addCleanup(self.session.close)

    def spawn(self, argv: list[str], **kwargs: object) -> subprocess.Popen:
        process = subprocess.Popen(argv, env=self.session.env, **kwargs)

        def stop() -> None:
            if process.poll() is None:
                process.kill()
            process.wait()
            for stream in (process.stdin, process.stdout, process.stderr):
                if stream is not None:
                    stream.close()

        self.addCleanup(stop)
        return process

    def record(self, name: str) -> Path:
        return self.session.root / f"{name}.pid"

    def recorded(self, name: str) -> int:
        return int(self.record(name).read_text())

    def wait_exit(self, process: subprocess.Popen) -> int:
        try:
            return process.wait(timeout=WAIT)
        except subprocess.TimeoutExpired:
            self.fail("the older session is still running")


class ClipboardTakeoverTests(TakeoverCase):
    NAME = "diarchy-clipboard-remote"

    def start(self) -> Peer:
        peer = Peer([sys.executable, str(CLIPBOARD), "--protocol", "2"], self.session.env)
        self.addCleanup(peer.close)
        return peer

    def connect(self) -> Peer:
        """A session that answered and watches the selection."""
        count = len(self.session.watchers())
        peer = self.start()
        self.assertEqual(peer.hello.get(timeout=WAIT), b"HELLO 2\n")
        wait_until(lambda: len(self.session.watchers()) > count, "the selection is not watched")
        return peer

    def watcher_pids(self) -> list[int]:
        return [int(path.name.split("-")[1]) for path in self.session.watchers()]

    def test_a_new_session_ends_the_older_one_and_keeps_its_clipboard_owner(self) -> None:
        old = self.connect()
        old_watcher = self.watcher_pids()[0]
        old.send(frame("text/plain", b"from the Mac"))
        wait_until(lambda: self.session.selection().get("text/plain") == b"from the Mac", "not copied")
        owner = self.session.pids("wl-copy.pids")[-1]

        new = self.connect()

        self.assertEqual(self.wait_exit(old.process), 0)
        wait_until(lambda: not alive(old_watcher), "the old watcher stayed")
        self.assertTrue(alive(owner), "the host clipboard was wiped")
        self.assertEqual(self.recorded(self.NAME), new.process.pid)
        self.assertEqual(stat.S_IMODE(self.record(self.NAME).stat().st_mode), 0o600)
        self.session.copy_text(b"from the host")
        self.assertEqual(new.next_frame(), ("text/plain", b"from the host"))

    def test_two_sessions_that_start_together_leave_exactly_one(self) -> None:
        for _ in range(3):
            peers = [self.start(), self.start()]
            wait_until(lambda: any(peer.process.poll() is not None for peer in peers), "both stayed")
            running = [peer for peer in peers if peer.process.poll() is None]
            self.assertEqual(len(running), 1)
            # The survivor records itself after the other one is gone.
            wait_until(lambda: self.recorded(self.NAME) == running[0].process.pid, "the survivor is not recorded")
            running[0].close()

    def test_a_recorded_pid_that_is_now_another_program_is_left_alone(self) -> None:
        for argv in (["/bin/sleep", "60"], [sys.executable, "-c", "import time; time.sleep(60)", self.NAME]):
            with self.subTest(argv=argv[0]):
                other = self.spawn(argv)
                self.record(self.NAME).write_text(f"{other.pid}\n")
                peer = self.connect()
                self.assertIsNone(other.poll())
                self.assertEqual(self.recorded(self.NAME), peer.process.pid)
                peer.close()

    def test_an_older_session_that_ignores_term_is_killed(self) -> None:
        stubborn_script = self.session.bin / self.NAME
        stubborn_script.write_text(
            "import signal, time, pathlib, sys\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "pathlib.Path(sys.argv[1]).touch()\n"
            "time.sleep(60)\n"
        )
        ready = self.session.root / "stubborn-ready"
        stubborn = self.spawn([sys.executable, str(stubborn_script), str(ready)])
        wait_until(ready.exists, "not ready")
        self.record(self.NAME).write_text(f"{stubborn.pid}\n")
        self.connect()
        self.assertEqual(self.wait_exit(stubborn), -9)

    def test_a_watcher_left_behind_by_a_killed_session_ends_at_the_next_copy(self) -> None:
        peer = self.connect()
        watcher = self.watcher_pids()[0]
        time.sleep(0.3)  # let the first notification pass
        peer.process.kill()
        peer.process.wait()
        self.session.copy_text(b"after the crash")
        wait_until(lambda: not alive(watcher), "the watcher still reads every selection")


def read_record(stream) -> dict:
    header = stream.read(4)
    return json.loads(stream.read(struct.unpack("!I", header)[0]))


class PortalTakeoverTests(TakeoverCase):
    NAME = "diarchy-file-portal-remote"

    def start(self) -> subprocess.Popen:
        return self.spawn(
            [sys.executable, str(PORTAL)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )

    def connect(self) -> subprocess.Popen:
        process = self.start()
        self.assertEqual(read_record(process.stdout), {"type": "session", "status": "ready"})
        return process

    def test_a_new_session_ends_the_older_one_and_takes_the_drops(self) -> None:
        self.session.env["HOME"] = str(self.session.root)
        old = self.connect()
        new = self.connect()
        self.assertEqual(self.wait_exit(old), 0)
        self.assertEqual(self.recorded(self.NAME), new.pid)
        self.assertEqual(stat.S_IMODE(self.record(self.NAME).stat().st_mode), 0o600)
        source = self.session.root / "item.txt"
        source.write_text("x")
        payload = json.dumps({"type": "stage", "paths": [str(source)]}).encode()
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(WAIT)
            connection.connect(str(self.session.root / "diarchy-file-portal.sock"))
            connection.sendall(struct.pack("!I", len(payload)) + payload)
            self.assertEqual(read_record(connection.makefile("rb"))["type"], "queued")
        self.assertEqual(read_record(new.stdout)["name"], "item.txt")

    def test_two_sessions_that_start_together_leave_exactly_one(self) -> None:
        for _ in range(3):
            pair = [self.start(), self.start()]
            wait_until(lambda: any(process.poll() is not None for process in pair), "both stayed")
            running = [process for process in pair if process.poll() is None]
            self.assertEqual(len(running), 1)
            # The survivor records itself after the other one is gone.
            wait_until(lambda: self.recorded(self.NAME) == running[0].pid, "the survivor is not recorded")
            running[0].stdin.close()
            self.wait_exit(running[0])


if __name__ == "__main__":
    unittest.main()
