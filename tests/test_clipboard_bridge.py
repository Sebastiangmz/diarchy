from __future__ import annotations

import base64
import os
import signal
import stat
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import types
import unittest
from pathlib import Path

from tests.clipboard_fakes import PNG_SIGNATURE, WAIT, WaylandSession, alive, frame, wait_until

ROOT = Path(__file__).resolve().parents[1]
CLIENT = ROOT / "client" / "diarchy-clipboard-bridge"
REMOTE = ROOT / "host" / "diarchy-clipboard-remote"
IDENTITY = "diarchy-clipboard-bridge-runtime-v1"


def load_bridge() -> types.ModuleType:
    source = CLIENT.read_text().split("# PYTHON_MODULE_START\n", 1)[1]
    module = types.ModuleType("diarchy_clipboard_bridge")
    exec(compile(source, str(CLIENT), "exec"), module.__dict__)
    return module


# Stands for the pasteboard helper: it records the frames it gets and writes the files dropped in `emit-*`.
FAKE_HELPER = """\
import base64, os, sys, threading, time
from pathlib import Path

root = Path(os.environ["FAKE_HELPER_DIR"])


def receive():
    stream = sys.stdin.buffer
    while header := stream.readline():
        _, mime, _, length = header.decode().split()
        payload = stream.read(int(length))
        with open(root / "received", "a") as log:
            log.write(mime + " " + base64.b64encode(payload).decode() + "\\n")
    os._exit(0)


threading.Thread(target=receive, daemon=True).start()
(root / "helper.pid").write_text(str(os.getpid()))
while True:
    for path in sorted(root.glob("emit-*")):
        data = memoryview(path.read_bytes())
        path.unlink()
        while data:
            data = data[os.write(1, data):]
    time.sleep(0.01)
"""

# Stands for `ssh`: the mode file says what the host does. The host end is its own process, as behind sshd: killing
# ssh only closes its pipes.
FAKE_SSH = """\
#!/bin/bash
printf '%s\\n' "$*" >>"$FAKE_SSH_LOG"
case $(cat "$FAKE_SSH_MODE") in
  up) "$FAKE_PYTHON" "$FAKE_REMOTE" --protocol 2 <&0; exit $? ;;
  noisy) echo 'Last login: today'; "$FAKE_PYTHON" "$FAKE_REMOTE" --protocol 2 <&0; exit $? ;;
  old) echo 'error: unrecognized arguments: --protocol 2' >&2; exit 2 ;;
  stuck) exec "$FAKE_PYTHON" "$FAKE_STUCK" ;;
  *) exit 255 ;;
esac
"""

# A host that sends a text when asked and never reads what the Mac sends: a very slow route.
FAKE_STUCK = """\
import hashlib, os, time
from pathlib import Path

root = Path(os.environ["FAKE_HELPER_DIR"])
os.write(1, b"HELLO 2\\n")
(root / "stuck.pid").write_text(str(os.getpid()))
while True:
    send = root / "stuck-send"
    if send.exists():
        payload = send.read_bytes()
        send.unlink()
        os.write(1, f"CLIP2 text/plain {hashlib.sha256(payload).hexdigest()} {len(payload)}\\n".encode() + payload)
    time.sleep(0.01)
"""


class BridgeCase(unittest.TestCase):
    def setUp(self) -> None:
        self.session = WaylandSession()
        self.addCleanup(self.session.close)
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.emitted = 0
        self.mode = self.root / "ssh.mode"
        self.ssh_log = self.root / "ssh.log"
        self.debug_log = self.root / "debug.log"
        self.runtime_dir = self.root / f"diarchy-clipboard-bridge-{os.getuid()}"
        self.reachable = self.root / "reachable"
        self.reachable.touch()
        config = self.root / "diarchy.conf"
        config.write_text(
            "# Managed by Diarchy\n"
            "DIARCHY_SSH_USER=labuser\n"
            "DIARCHY_LAN_HOST=192.0.2.10\n"
            "DIARCHY_TAILSCALE_HOST=100.64.0.10\n"
            "DIARCHY_HOST_KEY_ALIAS=diarchy-test-host\n"
        )
        helper = self.tool("helper", f"#!{sys.executable}\n{FAKE_HELPER}")
        (self.root / "stuck.py").write_text(FAKE_STUCK)
        self.env = self.session.env | {
            "TMPDIR": str(self.root),
            "DIARCHY_CONFIG": str(config),
            "DIARCHY_CLIPBOARD_ROUTE_SH": str(CLIENT.parent / "diarchy-route.sh"),
            "DIARCHY_CLIPBOARD_DEBUG_LOG": str(self.debug_log),
            "PASTEBOARD_BIN": str(helper),
            "SSH_BIN": str(self.tool("ssh", FAKE_SSH)),
            "PING_BIN": str(self.tool("ping", "#!/bin/sh\nprintf '0%% packet loss\\ntime=1.0 ms\\n'\n")),
            "ROUTE_BIN": str(self.tool("route", "#!/bin/sh\nprintf ' interface: en0\\n'\n")),
            "CONNECT_BIN": str(self.tool("nc", '#!/bin/sh\ntest -e "$FAKE_REACHABLE"\n')),
            "FAKE_REACHABLE": str(self.reachable),
            "FAKE_HELPER_DIR": str(self.root),
            "FAKE_SSH_LOG": str(self.ssh_log),
            "FAKE_SSH_MODE": str(self.mode),
            "FAKE_PYTHON": sys.executable,
            "FAKE_REMOTE": str(REMOTE),
            "FAKE_STUCK": str(self.root / "stuck.py"),
        }
        self.set_mode("up")

    def tool(self, name: str, body: str) -> Path:
        path = self.root / name
        path.write_text(body)
        path.chmod(0o755)
        return path

    def set_mode(self, mode: str) -> None:
        self.mode.write_text(mode)

    def start(self) -> subprocess.Popen[bytes]:
        process = subprocess.Popen(
            [str(CLIENT)], env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )

        def stop() -> None:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=WAIT)

        self.addCleanup(stop)
        return process

    def state(self) -> str:
        try:
            return (self.runtime_dir / "state").read_text().strip()
        except FileNotFoundError:
            return ""

    def wait_state(self, expected: str) -> None:
        wait_until(lambda: self.state() == expected, f"the state never became {expected}: {self.log_text()}")

    def log_text(self) -> str:
        return self.debug_log.read_text() if self.debug_log.exists() else ""

    def attempts(self) -> list[str]:
        return self.ssh_log.read_text().splitlines() if self.ssh_log.exists() else []

    def connected(self) -> subprocess.Popen[bytes]:
        process = self.start()
        self.wait_state("on")
        wait_until(self.session.watchers, "the host does not watch its selection")
        return process

    def helper_pid(self) -> int:
        path = self.root / "helper.pid"
        return int(wait_until(lambda: path.read_text() if path.exists() else "", "the helper did not start"))

    def mac_copy(self, mime: str, payload: bytes) -> None:
        """The pasteboard helper reports a copy made on the Mac."""
        self.emitted += 1
        temporary = self.root / "emit.tmp"
        temporary.write_bytes(frame(mime, payload))
        os.replace(temporary, self.root / f"emit-{self.emitted:04d}")

    def mac_received(self) -> list[tuple[str, bytes]]:
        path = self.root / "received"
        if not path.exists():
            return []
        lines = path.read_text().splitlines()
        return [(mime, base64.b64decode(data)) for mime, data in (line.split(" ") for line in lines)]

    def host_copies(self) -> list[str]:
        path = self.session.root / "wl-copy.log"
        return path.read_text().splitlines() if path.exists() else []

    def wait_host_text(self, text: bytes) -> None:
        wait_until(
            lambda: self.session.selection().get("text/plain") == text,
            f"{text!r} did not reach the host: {self.log_text()}",
        )


class RelayTests(BridgeCase):
    def test_copies_cross_in_both_directions(self) -> None:
        self.connected()
        png = PNG_SIGNATURE + bytes(range(200))
        self.mac_copy("text/plain", b"from the Mac")
        self.wait_host_text(b"from the Mac")
        self.session.copy_text(b"from the host")
        wait_until(lambda: self.mac_received() == [("text/plain", b"from the host")], "the Mac did not get the text")
        self.mac_copy("image/png", png)
        wait_until(lambda: self.session.selection() == {"image/png": png}, "the host did not get the image")
        self.session.copy({"image/png": png + b"host"})
        wait_until(lambda: self.mac_received()[-1] == ("image/png", png + b"host"), "the Mac did not get the image")

    def test_what_arrived_from_the_host_is_not_sent_back(self) -> None:
        self.connected()
        self.session.copy_text(b"from the host")
        wait_until(lambda: self.mac_received(), "the Mac did not get the text")
        self.mac_copy("text/plain", b"from the host")  # a clipboard manager writes it again
        self.mac_copy("text/plain", b"a real copy")
        self.wait_host_text(b"a real copy")
        self.assertEqual(len(self.host_copies()), 1, self.host_copies())

    def test_output_before_the_greeting_does_not_break_the_connection(self) -> None:
        self.set_mode("noisy")
        self.connected()
        self.mac_copy("text/plain", b"hello")
        self.wait_host_text(b"hello")

    def test_logs_hold_sizes_and_never_content_or_digests(self) -> None:
        self.connected()
        self.mac_copy("text/plain", b"short-secret")
        self.wait_host_text(b"short-secret")
        wait_until(lambda: "bytes=12" in self.log_text(), "nothing was logged")
        self.assertNotIn("short-secret", self.log_text())
        self.assertNotIn(frame("text/plain", b"short-secret").split()[2].decode()[:8], self.log_text())
        self.assertEqual(stat.S_IMODE(self.debug_log.stat().st_mode), 0o600)


class ConnectionTests(BridgeCase):
    def test_ssh_is_strict_and_notices_a_dead_connection_in_15_seconds(self) -> None:
        self.connected()
        argv = self.attempts()[0]
        for option in ("StrictHostKeyChecking=yes", "BatchMode=yes", "HostName=192.0.2.10", "User=labuser"):
            self.assertIn(option, argv)
        self.assertEqual(argv.split("ServerAliveInterval=")[1].split()[0], "5")
        self.assertEqual(argv.split("ServerAliveCountMax=")[1].split()[0], "3")
        self.assertTrue(argv.endswith("$HOME/.local/bin/diarchy-clipboard-remote --protocol 2"), argv)

    def test_an_unreachable_host_is_connecting_until_it_is_back(self) -> None:
        self.reachable.unlink()
        process = self.start()
        self.wait_state("connecting")
        time.sleep(1.5)
        self.assertIsNone(process.poll())
        self.assertEqual((self.state(), self.attempts()), ("connecting", []))
        self.reachable.touch()
        self.wait_state("on")

    def test_a_host_of_the_first_protocol_is_outdated_until_it_is_updated(self) -> None:
        self.set_mode("old")
        self.start()
        self.wait_state("outdated")
        wait_until(lambda: len(self.attempts()) >= 2, "it stopped trying")
        self.assertEqual(self.state(), "outdated")
        self.set_mode("up")
        self.wait_state("on")

    def test_reconnect_signal_drops_the_connection_and_starts_one_at_once(self) -> None:
        process = self.connected()
        process.send_signal(signal.SIGUSR1)
        wait_until(lambda: len(self.attempts()) == 2, "no new connection")
        self.wait_state("on")
        self.assertIsNone(process.poll())

    def test_reconnect_signal_forgets_the_backoff(self) -> None:
        self.set_mode("down")
        process = self.start()
        wait_until(lambda: len(self.attempts()) == 3, "no retries")  # the next one is 4 s away
        started = time.monotonic()
        process.send_signal(signal.SIGUSR1)
        wait_until(lambda: len(self.attempts()) == 4, "no attempt after the signal")
        self.assertLess(time.monotonic() - started, 3.5)
        wait_until(lambda: len(self.attempts()) == 5, "no retry after the signal")
        self.assertLess(time.monotonic() - started, 9)  # the pause is 1 s again, not 8 s

    def test_after_a_reconnect_nothing_is_sent_until_something_is_copied(self) -> None:
        process = self.connected()
        self.mac_copy("text/plain", b"before")
        self.wait_host_text(b"before")
        self.set_mode("down")
        process.send_signal(signal.SIGUSR1)
        self.wait_state("connecting")
        self.mac_copy("text/plain", b"copied while away")
        wait_until(lambda: "dropped:offline" in self.log_text(), "the copy was not seen")
        self.session.copy_text(b"newer on the host")
        self.set_mode("up")
        process.send_signal(signal.SIGUSR1)
        self.wait_state("on")
        wait_until(lambda: len(self.session.watchers()) == 2, "the host does not watch again")
        self.mac_copy("image/png", PNG_SIGNATURE + b"marker")
        wait_until(lambda: "image/png" in self.session.selection(), "the marker did not arrive")
        self.assertEqual([line.split()[1] for line in self.host_copies()], ["text/plain", "image/png"])
        self.assertEqual(self.mac_received(), [])

    def test_a_big_image_on_a_slow_route_blocks_neither_incoming_text_nor_the_signals(self) -> None:
        self.set_mode("stuck")
        process = self.start()
        self.wait_state("on")
        self.mac_copy("image/png", PNG_SIGNATURE + b"\0" * (20 * 1024 * 1024 - 8))
        wait_until(lambda: not list(self.root.glob("emit-*")), "the helper did not write the image")
        (self.root / "stuck-send").write_bytes(b"from the host")
        wait_until(lambda: self.mac_received() == [("text/plain", b"from the host")], "incoming text was blocked")
        process.send_signal(signal.SIGUSR1)
        wait_until(lambda: len(self.attempts()) == 2, "the reconnect was blocked")
        self.wait_state("on")
        self.mac_copy("image/png", PNG_SIGNATURE + b"\0" * (1024 * 1024))
        process.terminate()
        self.assertEqual(process.wait(timeout=10), 0)

    def test_a_helper_that_dies_is_restarted_and_the_link_is_not_on_meanwhile(self) -> None:
        self.connected()
        first = self.helper_pid()
        (self.root / "helper.pid").unlink()
        os.kill(first, signal.SIGKILL)
        self.wait_state("crashed")
        second = self.helper_pid()
        self.assertNotEqual(first, second)
        self.wait_state("on")
        self.mac_copy("text/plain", b"after the restart")
        self.wait_host_text(b"after the restart")

    def test_stopping_the_bridge_ends_the_connection_and_removes_its_metadata(self) -> None:
        process = self.connected()
        helper = self.helper_pid()
        watcher = int(self.session.watchers()[0].name.split("-")[1])
        self.assertEqual((self.runtime_dir / "pid").read_text(), f"{process.pid}\n{IDENTITY}\n")
        process.terminate()
        self.assertEqual(process.wait(timeout=WAIT), 0)
        self.assertFalse(self.runtime_dir.exists())
        wait_until(lambda: not alive(helper) and not alive(watcher), "a child outlived the bridge")


class BackoffTests(unittest.TestCase):
    def setUp(self) -> None:
        self.backoff = load_bridge().Backoff()

    def test_the_pause_doubles_up_to_30_seconds(self) -> None:
        self.assertEqual([self.backoff.next(0.1) for _ in range(7)], [1, 2, 4, 8, 16, 30, 30])

    def test_a_long_healthy_session_and_a_reset_start_over(self) -> None:
        self.assertEqual([self.backoff.next(life) for life in (0.1, 0.1, 120, 0.1)], [1, 2, 1, 2])
        self.backoff.reset()
        self.assertEqual(self.backoff.next(0.1), 1)


class RuntimeMetadataTests(unittest.TestCase):
    def setUp(self) -> None:
        self.client = load_bridge()
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.tmpdir = Path(temporary.name)
        self.runtime_dir = self.tmpdir / f"diarchy-clipboard-bridge-{os.getuid()}"
        self.runtime_env = {"TMPDIR": str(self.tmpdir)}

    def test_sec33_runtime_paths_fall_back_to_user_cache_not_tmp(self) -> None:
        home = self.tmpdir / "home"
        env = {"HOME": str(home)}
        cache = home / "Library" / "Caches"
        self.assertEqual(self.client.runtime_dir(env), cache / f"diarchy-clipboard-bridge-{os.getuid()}")
        self.assertEqual(self.client.runtime_lock_path(env), cache / f"diarchy-clipboard-bridge-{os.getuid()}.lock")
        runtime = self.client.acquire_runtime(env)
        try:
            self.assertTrue((cache / f"diarchy-clipboard-bridge-{os.getuid()}").is_dir())
        finally:
            self.client.release_runtime(runtime)

    def test_sec33_runtime_dir_owned_by_another_user_or_symlink_is_rejected(self) -> None:
        self.runtime_dir.mkdir(mode=0o700)
        original = self.client._current_uid
        try:
            self.client._current_uid = lambda: os.getuid() + 1
            with self.assertRaises(RuntimeError):
                self.client.acquire_runtime(self.runtime_env)
        finally:
            self.client._current_uid = original
        self.runtime_dir.rmdir()
        target = self.tmpdir / "elsewhere"
        target.mkdir()
        self.runtime_dir.symlink_to(target)
        with self.assertRaises(RuntimeError):
            self.client.acquire_runtime(self.runtime_env)

    def test_live_owner_is_rejected_and_stale_metadata_is_replaced_identity_safely(self) -> None:
        self.runtime_dir.mkdir()
        pid_file = self.runtime_dir / "pid"
        pid_file.write_text(f"777\n{IDENTITY}\n")
        with self.assertRaisesRegex(RuntimeError, "already running"):
            self.client.acquire_runtime(env=self.runtime_env, command_identity=lambda pid: IDENTITY)
        self.assertEqual(pid_file.read_text(), f"777\n{IDENTITY}\n")
        pid_file.write_text(f"888\n{IDENTITY}\n")
        acquired = self.client.acquire_runtime(env=self.runtime_env, command_identity=lambda pid: "ssh host")
        self.assertEqual(Path(acquired), self.runtime_dir)
        self.assertEqual(pid_file.read_text(), f"{os.getpid()}\n{IDENTITY}\n")
        self.client.release_runtime(acquired)

    def test_runtime_lock_blocks_contender_during_pid_write_window(self) -> None:
        entered = threading.Event()
        release = threading.Event()
        results: list[str] = []

        def first_owner() -> None:
            runtime = self.client.acquire_runtime(
                env=self.runtime_env, before_pid_write=lambda: (entered.set(), release.wait(WAIT))
            )
            results.append("first-acquired")
            self.client.release_runtime(runtime)

        thread = threading.Thread(target=first_owner)
        thread.start()
        self.addCleanup(thread.join, WAIT)
        self.assertTrue(entered.wait(WAIT))
        with self.assertRaises(RuntimeError):
            self.client.acquire_runtime(env=self.runtime_env)
        release.set()
        thread.join(WAIT)
        self.assertEqual(results, ["first-acquired"])

    def test_runtime_release_keeps_contender_on_same_stable_lock_inode(self) -> None:
        original_close = self.client.os.close
        contender = None
        second = None
        existed_when_contender_started = None
        owner = self.client.acquire_runtime(env=self.runtime_env)
        lock_path = owner.lock_path
        inode = lock_path.stat().st_ino
        owner_fd = owner.lock_fd

        def close_and_acquire_contender(fd: int) -> None:
            nonlocal contender, existed_when_contender_started
            original_close(fd)
            if fd == owner_fd:
                existed_when_contender_started = self.runtime_dir.exists()
                contender = self.client.acquire_runtime(env=self.runtime_env)

        self.client.os.close = close_and_acquire_contender
        try:
            self.client.release_runtime(owner)
            self.assertFalse(existed_when_contender_started)
            self.assertIsNotNone(contender)
            self.assertEqual(lock_path.stat().st_ino, inode)
            with self.assertRaises(RuntimeError):
                second = self.client.acquire_runtime(env=self.runtime_env)
        finally:
            self.client.os.close = original_close
            if second is not None:
                self.client.release_runtime(second)
            if contender is not None:
                self.client.release_runtime(contender)

    def test_debug_diagnostics_are_bounded_and_private(self) -> None:
        debug_log = self.tmpdir / "clipboard-debug.log"
        previous, previous_stderr = os.environ.get("DIARCHY_CLIPBOARD_DEBUG_LOG"), sys.stderr
        os.environ["DIARCHY_CLIPBOARD_DEBUG_LOG"] = str(debug_log)
        with open(os.devnull, "w") as quiet:
            sys.stderr = quiet
            try:
                for index in range(2500):
                    self.client.emit_diagnostic(f"sent direction=local bytes={index}")
            finally:
                sys.stderr = previous_stderr
                if previous is None:
                    os.environ.pop("DIARCHY_CLIPBOARD_DEBUG_LOG", None)
                else:
                    os.environ["DIARCHY_CLIPBOARD_DEBUG_LOG"] = previous
        self.assertLessEqual(debug_log.stat().st_size, 65536)
        self.assertEqual(stat.S_IMODE(debug_log.stat().st_mode), 0o600)
        self.assertIn("bytes=2499", debug_log.read_text())


if __name__ == "__main__":
    unittest.main()
