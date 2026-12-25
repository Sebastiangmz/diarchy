from __future__ import annotations

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from dataclasses import dataclass
from pathlib import Path

from tests.clipboard_fakes import WAIT, alive, wait_until
from tests.test_clipboard_bridge import BridgeCase

ROOT = Path(__file__).resolve().parents[1]
LINK = ROOT / "client" / "diarchy-link"

BRIDGE_IDENTITY = "diarchy-clipboard-bridge-runtime-v1"
BRIDGE_PID = 42420

EVENT = (
    "event() { "
    "local n=0; "
    "[[ -f \"$FAKE_EVENT_COUNTER\" ]] && n=$(cat \"$FAKE_EVENT_COUNTER\"); "
    "n=$((n + 1)); "
    "printf '%s' \"$n\" >\"$FAKE_EVENT_COUNTER\"; "
    "printf '%04d:%s\\n' \"$n\" \"$1\" >>\"$FAKE_EVENT_LOG\"; "
    "}\n"
)

FAKE_PS = """\
[[ $1 == -p && $3 == -o && $4 == command= ]] || exit 1
file_has() { [[ -f $1 && $(head -n 1 "$1") == "$2" ]]; }
if file_has "$FAKE_BRIDGE_DIR/pid" "$2"; then
  event "bridge-ps"
  [[ -n $FAKE_BRIDGE_COMMAND ]] && printf '%s\\n' "$FAKE_BRIDGE_COMMAND"
else
  exit 1
fi
"""

# Signals for a process that is not the fake bridge are real.
FAKE_KILL = """\
[[ $2 == "$FAKE_BRIDGE_PID" ]] || exec /bin/kill "$1" "$2"
printf '%s %s\\n' "$1" "$2" >>"$FAKE_KILL_LOG"
[[ $1 == -USR1 ]] && exit 0
event "bridge-kill:$1"
case "$FAKE_KILL_MODE:$1" in
  term_exits:-TERM|needs_kill:-KILL) rm -rf "$FAKE_BRIDGE_DIR" ;;
esac
"""

FAKE_NOHUP = """\
printf 'start:%s\\n' "$*" >>"$FAKE_BRIDGE_LOG"
[[ -z ${DIARCHY_CLIPBOARD_DEBUG_LOG:-} ]] || printf 'debug:%s\\n' "$DIARCHY_CLIPBOARD_DEBUG_LOG" >>"$FAKE_BRIDGE_LOG"
[[ $FAKE_BRIDGE_START_MODE == fail ]] && exit 1
[[ $FAKE_BRIDGE_START_MODE != slow ]] || /bin/sleep 1
mkdir -p "$FAKE_BRIDGE_DIR"
printf '%s\\n%s\\n' "$FAKE_BRIDGE_PID" diarchy-clipboard-bridge-runtime-v1 >"$FAKE_BRIDGE_DIR/pid"
"""

FAKE_SLEEP = """\
[[ ${FAKE_REAL_SLEEP:-0} == 1 ]] && /bin/sleep "$1"
exit 0
"""


@dataclass
class Fixture:
    root: Path
    env: dict[str, str]
    bridge_dir: Path
    portal_dir: Path
    app: Path
    receiver: Path

    def log(self, name: str) -> list[str]:
        path = self.root / name
        return path.read_text().splitlines() if path.exists() else []

    def events(self) -> list[str]:
        return [line.split(":", 1)[1] for line in self.log("events.log")]

    def kills(self) -> list[str]:
        return self.log("kill.log")


def run_link(command: str, state: Fixture) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(LINK), command], env=state.env, text=True, capture_output=True, check=False, timeout=60
    )


class LinkCase(unittest.TestCase):
    def make_fixture(
        self,
        *,
        installed: bool = True,
        bridge_running: bool = False,
        bridge_state: str | None = "on",
        bridge_command: str | None = None,
        bridge_start_mode: str = "success",
        kill_mode: str = "term_exits",
    ) -> Fixture:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        bin_dir = root / "bin"
        tmp = root / "tmp"
        bin_dir.mkdir()
        tmp.mkdir()
        (root / "home").mkdir()

        def tool(path: Path, body: str) -> Path:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("#!/usr/bin/env bash\n" + EVENT + body)
            path.chmod(0o755)
            return path

        bridge = bin_dir / "diarchy-clipboard-bridge"
        helper = bin_dir / "diarchy-pasteboard"
        if installed:
            for path in (bridge, helper):
                tool(path, "exit 0\n")

        bridge_dir = tmp / f"diarchy-clipboard-bridge-{os.getuid()}"
        portal_dir = tmp / f"diarchy-file-portal-{os.getuid()}"
        if bridge_running:
            bridge_dir.mkdir()
            (bridge_dir / "pid").write_text(f"{BRIDGE_PID}\n{BRIDGE_IDENTITY}\n")
            if bridge_state:
                (bridge_dir / "state").write_text(f"{bridge_state}\n")

        # Where an older version kept its file portal. Never the user's own: `off` ends what runs from there.
        app = root / "Diarchy File Portal.app" / "Contents" / "MacOS" / "diarchy-file-portal"
        receiver = bin_dir / "diarchy-file-portal-receiver"
        env = os.environ | {
            "HOME": str(root / "home"),
            "TMPDIR": str(tmp),
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "FILE_PORTAL_APP": str(app.parents[2]),
            "FILE_PORTAL_RECEIVER_BIN": str(receiver),
            "FILE_PORTAL_RUNTIME_DIR": str(portal_dir),
            "CLIPBOARD_BRIDGE_BIN": str(bridge),
            "PASTEBOARD_BIN": str(helper),
            "PS_BIN": str(tool(root / "ps", FAKE_PS)),
            "KILL_BIN": str(tool(root / "kill", FAKE_KILL)),
            "SLEEP_BIN": str(tool(root / "sleep", FAKE_SLEEP)),
            "NOHUP_BIN": str(tool(root / "nohup", FAKE_NOHUP)),
            "FAKE_EVENT_LOG": str(root / "events.log"),
            "FAKE_EVENT_COUNTER": str(root / "events.seq"),
            "FAKE_BRIDGE_LOG": str(root / "bridge.log"),
            "FAKE_KILL_LOG": str(root / "kill.log"),
            "FAKE_BRIDGE_DIR": str(bridge_dir),
            "FAKE_BRIDGE_PID": str(BRIDGE_PID),
            "FAKE_BRIDGE_START_MODE": bridge_start_mode,
            "FAKE_KILL_MODE": kill_mode,
            "FAKE_BRIDGE_COMMAND": bridge_command
            if bridge_command is not None
            else f"python3 -c payload --{BRIDGE_IDENTITY}",
        }
        return Fixture(root, env, bridge_dir, portal_dir, app, receiver)


class OnOffTests(LinkCase):
    def test_on_starts_the_bridge_and_returns_without_a_connection(self) -> None:
        state = self.make_fixture()
        result = run_link("on", state)
        self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: started\n"), result.stderr)
        self.assertEqual(state.log("bridge.log"), [f"start:{state.env['CLIPBOARD_BRIDGE_BIN']}"])
        status = run_link("status", state)
        self.assertEqual(status.returncode, 1)
        self.assertEqual(status.stdout, "Diarchy Link: connecting (clipboard: connecting)\n")

    def test_on_leaves_a_running_bridge_alone_also_while_it_restarts_its_helper(self) -> None:
        for bridge_state in ("connecting", "crashed"):
            with self.subTest(bridge_state=bridge_state):
                state = self.make_fixture(bridge_running=True, bridge_state=bridge_state)
                result = run_link("on", state)
                self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: already running\n"),
                                 result.stderr)
                self.assertEqual(state.log("bridge.log") + state.kills(), [])

    def test_on_needs_every_part(self) -> None:
        for part in ("diarchy-clipboard-bridge", "diarchy-pasteboard"):
            with self.subTest(part=part):
                state = self.make_fixture()
                (state.root / "bin" / part).unlink()
                result = run_link("on", state)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("clipboard bridge is not installed", result.stderr)
                self.assertEqual(state.events(), [])

    def test_a_bridge_that_does_not_start_is_reported_and_leaves_the_link_off(self) -> None:
        state = self.make_fixture(bridge_start_mode="fail")
        result = run_link("on", state)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("clipboard bridge did not start", result.stderr)
        self.assertEqual(run_link("status", state).stdout, "Diarchy Link: off (clipboard: off)\n")

    def test_off_stops_the_bridge(self) -> None:
        state = self.make_fixture(bridge_running=True)
        result = run_link("off", state)
        self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: stopped\n"), result.stderr)
        self.assertEqual(state.kills(), [f"-TERM {BRIDGE_PID}"])
        self.assertFalse(state.bridge_dir.exists())
        self.assertEqual(run_link("off", state).stdout, "Diarchy Link: already stopped\n")

    def test_off_stops_a_verified_bridge_after_the_installed_files_are_gone(self) -> None:
        state = self.make_fixture(bridge_running=True)
        shutil.rmtree(state.root / "bin")
        result = run_link("off", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state.kills(), [f"-TERM {BRIDGE_PID}"])

    def test_off_never_signals_an_unrelated_process(self) -> None:
        for command in ("/usr/bin/python3 unrelated", f"python3 --x{BRIDGE_IDENTITY}x"):
            with self.subTest(command=command):
                state = self.make_fixture(bridge_running=True, bridge_command=command)
                status = run_link("status", state)
                self.assertEqual(status.stdout, "Diarchy Link: degraded (clipboard: crashed)\n")
                result = run_link("off", state)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(state.kills(), [])
                self.assertFalse(state.bridge_dir.exists())

    def test_a_broken_pid_file_is_crashed_and_off_cleans_it_without_a_signal(self) -> None:
        state = self.make_fixture()
        state.bridge_dir.mkdir()
        (state.bridge_dir / "pid").write_text("not-a-pid\n")
        status = run_link("status", state)
        self.assertEqual(status.stdout, "Diarchy Link: degraded (clipboard: crashed)\n")
        self.assertEqual(run_link("off", state).returncode, 0)
        self.assertEqual(state.kills(), [])
        self.assertFalse((state.bridge_dir / "pid").exists())

    def test_off_escalates_to_kill(self) -> None:
        state = self.make_fixture(bridge_running=True, kill_mode="needs_kill")
        result = run_link("off", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state.kills(), [f"-TERM {BRIDGE_PID}", f"-KILL {BRIDGE_PID}"])
        self.assertFalse(state.bridge_dir.exists())

    def test_a_bridge_that_cannot_be_stopped_stays_crashed_until_a_later_off(self) -> None:
        state = self.make_fixture(bridge_running=True, kill_mode="never_exits")
        self.assertEqual(run_link("off", state).returncode, 0)
        self.assertEqual(run_link("status", state).stdout, "Diarchy Link: degraded (clipboard: crashed)\n")
        refused = run_link("on", state)
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(state.log("bridge.log"), [])
        state.env["FAKE_KILL_MODE"] = "needs_kill"
        self.assertEqual(run_link("off", state).returncode, 0)
        self.assertFalse(state.bridge_dir.exists())


class LegacyPortalTests(LinkCase):
    """The File Portal app and receiver that a version up to 0.3 left running, as real processes."""

    def start(self, argv: list[str], executable: str | None = None) -> subprocess.Popen[bytes]:
        process = subprocess.Popen(argv, executable=executable, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
        self.addCleanup(lambda: (process.kill(), process.wait(), process.stdin.close()))
        return process

    def start_portals(self, state: Fixture, *, stubborn: bool = False) -> list[subprocess.Popen[bytes]]:
        ignore = "import signal; signal.signal(signal.SIGTERM, signal.SIG_IGN)\n" if stubborn else ""
        ready = state.root / "receiver-ready"
        state.receiver.write_text(f"{ignore}import pathlib, sys\npathlib.Path({str(ready)!r}).touch()\nsys.stdin.read()\n")
        app = self.start([str(state.app)], executable="/bin/cat")
        receiver = self.start([sys.executable, str(state.receiver)])
        wait_until(ready.exists, "the receiver did not start")
        state.portal_dir.mkdir()
        (state.portal_dir / "app.pid").write_text(f"{app.pid}\n")
        (state.portal_dir / "receiver.pid").write_text(f"{receiver.pid}\n")
        (state.portal_dir / "receiver.ready").write_text("ready\n")
        return [app, receiver]

    def assert_ended(self, processes: list[subprocess.Popen[bytes]]) -> None:
        for process in processes:
            wait_until(lambda: process.poll() is not None, "a file portal process is still running")

    def test_on_ends_them_and_removes_what_they_left(self) -> None:
        state = self.make_fixture()
        processes = self.start_portals(state, stubborn=True)
        result = run_link("on", state)
        self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: started\n"), result.stderr)
        self.assert_ended(processes)
        self.assertFalse(state.portal_dir.exists())

    def test_off_ends_them_also_without_a_bridge(self) -> None:
        state = self.make_fixture()
        processes = self.start_portals(state)
        result = run_link("off", state)
        self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: stopped\n"), result.stderr)
        self.assert_ended(processes)
        self.assertEqual(run_link("off", state).stdout, "Diarchy Link: already stopped\n")

    def test_processes_that_only_name_the_portal_are_left_alone(self) -> None:
        state = self.make_fixture()
        state.receiver.write_text("import sys\nsys.stdin.read()\n")
        other = state.root / "other.py"
        other.write_text("import sys\nsys.stdin.read()\n")
        processes = [
            self.start([sys.executable, str(other), str(state.receiver)]),
            self.start(["/usr/bin/tail", "-f", str(state.receiver)]),
        ]
        time.sleep(0.3)
        self.assertEqual(run_link("off", state).stdout, "Diarchy Link: already stopped\n")
        time.sleep(0.3)
        self.assertEqual([process.poll() for process in processes], [None, None])

    def test_a_symlinked_runtime_directory_is_not_cleaned_through(self) -> None:
        state = self.make_fixture()
        elsewhere = state.root / "elsewhere"
        elsewhere.mkdir()
        (elsewhere / "receiver.pid").write_text("1\n")
        state.portal_dir.symlink_to(elsewhere)
        self.assertEqual(run_link("off", state).returncode, 0)
        self.assertEqual([path.name for path in elsewhere.iterdir()], ["receiver.pid"])


class StatusTests(LinkCase):
    def test_status_lines_and_exit_codes(self) -> None:
        cases = (
            (dict(installed=False), "absent (clipboard: absent)"),
            (dict(), "off (clipboard: off)"),
            (dict(bridge_running=True), "on (clipboard: on)"),
            (dict(bridge_running=True, bridge_state="connecting"), "connecting (clipboard: connecting)"),
            (dict(bridge_running=True, bridge_state=None), "connecting (clipboard: connecting)"),
            (dict(bridge_running=True, bridge_state="outdated"), "outdated (clipboard: outdated)"),
            (dict(bridge_running=True, bridge_state="crashed"), "degraded (clipboard: crashed)"),
        )
        for fixture, expected in cases:
            with self.subTest(expected=expected):
                result = run_link("status", self.make_fixture(**fixture))
                self.assertEqual(result.stdout, f"Diarchy Link: {expected}\n")
                self.assertEqual(result.returncode, 0 if expected.startswith("on ") else 1)


class ReconnectTests(LinkCase):
    def test_reconnect_signals_the_bridge(self) -> None:
        state = self.make_fixture(bridge_running=True)
        result = run_link("reconnect", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state.kills(), [f"-USR1 {BRIDGE_PID}"])

    def test_reconnect_does_nothing_when_the_link_is_off(self) -> None:
        state = self.make_fixture()
        result = run_link("reconnect", state)
        self.assertEqual((result.returncode, state.kills()), (0, []), result.stderr)

    def test_a_reconnect_while_the_bridge_is_still_starting_does_not_kill_it(self) -> None:
        state = self.make_fixture()
        # A bridge that has its pid file and has not installed its signal handler yet.
        Path(state.env["CLIPBOARD_BRIDGE_BIN"]).write_text(
            "#!/bin/sh\n"
            'mkdir -p "$FAKE_BRIDGE_DIR"\n'
            'printf \'%s\\n\' "$$" >"$FAKE_BRIDGE_DIR/pid"\n'
            "exec /bin/sleep 30\n"
        )
        state.env["NOHUP_BIN"] = "/usr/bin/nohup"
        self.assertEqual(run_link("on", state).returncode, 0)
        pid = int((state.bridge_dir / "pid").read_text())
        self.addCleanup(lambda: alive(pid) and os.kill(pid, signal.SIGKILL))
        time.sleep(0.2)
        os.kill(pid, signal.SIGUSR1)
        time.sleep(0.2)
        self.assertTrue(alive(pid))


class LockingTests(LinkCase):
    def start_on(self, state: Fixture) -> subprocess.Popen[str]:
        return subprocess.Popen(
            [str(LINK), "on"], env=state.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )

    def test_concurrent_on_calls_start_the_bridge_once(self) -> None:
        state = self.make_fixture(bridge_start_mode="slow")
        state.env["FAKE_REAL_SLEEP"] = "1"
        first, second = self.start_on(state), self.start_on(state)
        for process in (first, second):
            out, err = process.communicate(timeout=WAIT)
            self.assertEqual(process.returncode, 0, out + err)
        self.assertEqual(len(state.log("bridge.log")), 1)

    def test_a_signal_waits_until_the_action_is_complete(self) -> None:
        state = self.make_fixture(bridge_start_mode="slow")
        state.env["FAKE_REAL_SLEEP"] = "1"
        process = self.start_on(state)
        wait_until(lambda: state.log("bridge.log"), "the bridge was never started")
        process.send_signal(signal.SIGTERM)
        process.communicate(timeout=WAIT)
        self.assertEqual(process.returncode, 128 + signal.SIGTERM)
        self.assertTrue((state.bridge_dir / "pid").exists())
        self.assertFalse((Path(state.env["TMPDIR"]) / f"diarchy-link-action-{os.getuid()}.lock").exists())


class EnvironmentTests(LinkCase):
    def test_debug_mode_passes_the_log_path_to_the_bridge(self) -> None:
        state = self.make_fixture()
        state.env["DIARCHY_CLIPBOARD_DEBUG"] = "1"
        self.assertEqual(run_link("on", state).returncode, 0)
        self.assertIn(
            f"debug:{state.env['TMPDIR']}/diarchy-clipboard-bridge-debug-{os.getuid()}.log", state.log("bridge.log")
        )

    def test_sec33_unset_tmpdir_uses_the_user_cache(self) -> None:
        state = self.make_fixture()
        del state.env["TMPDIR"]
        cache = Path(state.env["HOME"]) / "Library" / "Caches"
        state.env["FAKE_BRIDGE_DIR"] = str(cache / f"diarchy-clipboard-bridge-{os.getuid()}")
        state.env["DIARCHY_CLIPBOARD_DEBUG"] = "1"
        result = run_link("on", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"debug:{cache}/diarchy-clipboard-bridge-debug-{os.getuid()}.log", state.log("bridge.log"))


class RealProcessTests(BridgeCase):
    """The link with the real bridge, real `ps` and signals, and a fake SSH."""

    def test_on_reconnect_and_off_with_real_processes(self) -> None:
        route = self.root / "diarchy-route.sh"
        shutil.copy2(ROOT / "client" / "diarchy-route.sh", route)
        shutil.copy2(ROOT / "client" / "diarchy-config.sh", self.root / "diarchy-config.sh")
        env = self.env | {
            "CLIPBOARD_BRIDGE_BIN": str(ROOT / "client" / "diarchy-clipboard-bridge"),
            "FILE_PORTAL_APP": str(self.root / "Diarchy File Portal.app"),
            "FILE_PORTAL_RECEIVER_BIN": str(self.root / "diarchy-file-portal-receiver"),
            "HOME": str(self.root),
        }

        def link(command: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run([str(LINK), command], env=env, text=True, capture_output=True, timeout=60)

        self.addCleanup(link, "off")
        started = link("on")
        self.assertEqual(started.returncode, 0, started.stderr)
        wait_until(lambda: link("status").returncode == 0, f"never on: {link('status').stdout}{self.log_text()}")
        self.assertEqual(link("status").stdout, "Diarchy Link: on (clipboard: on)\n")
        attempts = len(self.attempts())
        self.assertEqual(link("reconnect").returncode, 0)
        wait_until(lambda: len(self.attempts()) == attempts + 1, f"no new session: {self.attempts()}")
        wait_until(lambda: link("status").returncode == 0, f"not on again: {link('status').stdout}")
        bridge = int((self.runtime_dir / "pid").read_text().split()[0])
        stopped = link("off")
        self.assertEqual(stopped.stdout, "Diarchy Link: stopped\n", stopped.stderr)
        self.assertEqual(link("status").stdout, "Diarchy Link: off (clipboard: off)\n")
        wait_until(lambda: not alive(bridge), "the bridge outlived off")


if __name__ == "__main__":
    unittest.main()
