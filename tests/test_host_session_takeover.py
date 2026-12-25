"""A new host session ends the older one of its kind: after a Mac sleep, sshd keeps the dead session for hours."""

from __future__ import annotations

import os
import stat
import subprocess
import sys
import time
import unittest
from pathlib import Path

from tests.clipboard_fakes import WAIT, Peer, WaylandSession, alive, frame, wait_until

ROOT = Path(__file__).resolve().parents[1]
CLIPBOARD = ROOT / "host" / "diarchy-clipboard-remote"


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


if __name__ == "__main__":
    unittest.main()
