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
RECEIVER_PID = 52520
APP_PID = 52521

EVENT = (
    "event() { "
    "local n=0; "
    "[[ -f \"$FAKE_EVENT_COUNTER\" ]] && n=$(cat \"$FAKE_EVENT_COUNTER\"); "
    "n=$((n + 1)); "
    "printf '%s' \"$n\" >\"$FAKE_EVENT_COUNTER\"; "
    "printf '%04d:%s\\n' \"$n\" \"$1\" >>\"$FAKE_EVENT_LOG\"; "
    "}\n"
)

FAKE_PGREP = """\
[[ $* == "-f -x $FAKE_APP_PATTERN" ]] || exit 2
[[ -f $FAKE_APP_STATE ]] || exit 1
echo "$FAKE_APP_PID"
"""

FAKE_OPEN = """\
[[ $* == "-g $FAKE_APP" ]] || exit 2
event "portal-open"
[[ $FAKE_APP_START_MODE == fail ]] || touch "$FAKE_APP_STATE"
"""

FAKE_PS = """\
[[ $1 == -p && $3 == -o && $4 == command= ]] || exit 1
file_has() { [[ -f $1 && $(head -n 1 "$1") == "$2" ]]; }
if file_has "$FAKE_BRIDGE_DIR/pid" "$2"; then
  event "bridge-ps"
  [[ -n $FAKE_BRIDGE_COMMAND ]] && printf '%s\\n' "$FAKE_BRIDGE_COMMAND"
elif file_has "$FAKE_PORTAL_DIR/receiver.pid" "$2" || [[ $2 == "$FAKE_RECEIVER_PID" ]]; then
  [[ $FAKE_RECEIVER_START_MODE != fail && -n $FAKE_RECEIVER_COMMAND ]] && printf '%s\\n' "$FAKE_RECEIVER_COMMAND"
elif file_has "$FAKE_PORTAL_DIR/app.pid" "$2"; then
  [[ -n $FAKE_APP_COMMAND ]] && printf '%s\\n' "$FAKE_APP_COMMAND"
else
  exit 1
fi
"""

FAKE_KILL = """\
printf '%s %s\\n' "$1" "$2" >>"$FAKE_KILL_LOG"
[[ $1 == -USR1 ]] && exit 0
if [[ $2 == "$FAKE_BRIDGE_PID" ]]; then
  event "bridge-kill:$1"
  case "$FAKE_KILL_MODE:$1" in
    term_exits:-TERM|needs_kill:-KILL) rm -rf "$FAKE_BRIDGE_DIR" ;;
  esac
elif [[ -f $FAKE_PORTAL_DIR/receiver.pid && $(cat "$FAKE_PORTAL_DIR/receiver.pid") == "$2" ]]; then
  event "receiver-kill:$1"
  rm -f "$FAKE_PORTAL_DIR/receiver.pid"
elif [[ -f $FAKE_PORTAL_DIR/app.pid && $(cat "$FAKE_PORTAL_DIR/app.pid") == "$2" ]]; then
  event "app-kill:$1"
  rm -f "$FAKE_PORTAL_DIR/app.pid" "$FAKE_APP_STATE"
fi
"""

FAKE_NOHUP = """\
if [[ $1 == "$FAKE_BRIDGE_BIN" ]]; then
  printf 'start:%s\\n' "$*" >>"$FAKE_BRIDGE_LOG"
  [[ -z ${DIARCHY_CLIPBOARD_DEBUG_LOG:-} ]] || printf 'debug:%s\\n' "$DIARCHY_CLIPBOARD_DEBUG_LOG" >>"$FAKE_BRIDGE_LOG"
  event "bridge-start"
  [[ $FAKE_BRIDGE_START_MODE == fail ]] && exit 1
  mkdir -p "$FAKE_BRIDGE_DIR"
  printf '%s\\n%s\\n' "$FAKE_BRIDGE_PID" diarchy-clipboard-bridge-runtime-v1 >"$FAKE_BRIDGE_DIR/pid"
elif [[ $1 == "$FAKE_RECEIVER_BIN" ]]; then
  printf 'receiver-start:%s\\n' "$*" >>"$FAKE_PORTAL_LOG"
  event "receiver-start"
fi
"""

FAKE_SLEEP = """\
[[ ${FAKE_REAL_SLEEP:-0} == 1 ]] && /bin/sleep "$1"
exit 0
"""


def ere_escape(text: str) -> str:
    """The escape that client/diarchy-link applies before it gives a path to pgrep as a pattern."""
    return "".join("\\" + ch if ch in "[]\\.*+?(){}|^$" else ch for ch in text)


@dataclass
class Fixture:
    root: Path
    env: dict[str, str]
    bridge_dir: Path
    portal_dir: Path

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
        receiver_running: bool = False,
        receiver_ready: bool = True,
        app_running: bool = False,
        bridge_command: str | None = None,
        receiver_command: str | None = None,
        app_command: str | None = None,
        bridge_start_mode: str = "success",
        receiver_start_mode: str = "success",
        app_start_mode: str = "success",
        kill_mode: str = "term_exits",
    ) -> Fixture:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        bin_dir = root / "bin"
        tmp = root / "tmp"
        bin_dir.mkdir()
        tmp.mkdir()

        def tool(path: Path, body: str) -> Path:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("#!/usr/bin/env bash\n" + EVENT + body)
            path.chmod(0o755)
            return path

        portal_app = root / "Diarchy File Portal.app"
        app_executable = portal_app / "Contents" / "MacOS" / "diarchy-file-portal"
        bridge = bin_dir / "diarchy-clipboard-bridge"
        helper = bin_dir / "diarchy-pasteboard"
        receiver = bin_dir / "diarchy-file-portal-receiver"
        sender = bin_dir / "diarchy-file-portal-send"
        if installed:
            for path in (app_executable, bridge, helper, receiver, sender):
                tool(path, "exit 0\n")

        bridge_dir = tmp / f"diarchy-clipboard-bridge-{os.getuid()}"
        portal_dir = tmp / f"diarchy-file-portal-{os.getuid()}"
        if bridge_running:
            bridge_dir.mkdir()
            (bridge_dir / "pid").write_text(f"{BRIDGE_PID}\n{BRIDGE_IDENTITY}\n")
            if bridge_state:
                (bridge_dir / "state").write_text(f"{bridge_state}\n")
        if receiver_running or app_running:
            portal_dir.mkdir()
        if receiver_running:
            (portal_dir / "receiver.pid").write_text(f"{RECEIVER_PID}\n")
            if receiver_ready:
                (portal_dir / "receiver.ready").write_text("ready\n")
        app_state = root / "app-running"
        if app_running:
            (portal_dir / "app.pid").write_text(f"{APP_PID}\n")
            app_state.touch()

        env = os.environ | {
            "TMPDIR": str(tmp),
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "FILE_PORTAL_APP": str(portal_app),
            "FILE_PORTAL_RECEIVER_BIN": str(receiver),
            "FILE_PORTAL_SENDER_BIN": str(sender),
            "FILE_PORTAL_RUNTIME_DIR": str(portal_dir),
            "CLIPBOARD_BRIDGE_BIN": str(bridge),
            "PASTEBOARD_BIN": str(helper),
            "PGREP_BIN": str(tool(root / "pgrep", FAKE_PGREP)),
            "OPEN_BIN": str(tool(root / "open", FAKE_OPEN)),
            "PS_BIN": str(tool(root / "ps", FAKE_PS)),
            "KILL_BIN": str(tool(root / "kill", FAKE_KILL)),
            "SLEEP_BIN": str(tool(root / "sleep", FAKE_SLEEP)),
            "NOHUP_BIN": str(tool(root / "nohup", FAKE_NOHUP)),
            "FAKE_EVENT_LOG": str(root / "events.log"),
            "FAKE_EVENT_COUNTER": str(root / "events.seq"),
            "FAKE_BRIDGE_LOG": str(root / "bridge.log"),
            "FAKE_PORTAL_LOG": str(root / "portal.log"),
            "FAKE_KILL_LOG": str(root / "kill.log"),
            "FAKE_BRIDGE_DIR": str(bridge_dir),
            "FAKE_PORTAL_DIR": str(portal_dir),
            "FAKE_BRIDGE_BIN": str(bridge),
            "FAKE_RECEIVER_BIN": str(receiver),
            "FAKE_BRIDGE_PID": str(BRIDGE_PID),
            "FAKE_RECEIVER_PID": str(RECEIVER_PID),
            "FAKE_APP_PID": str(APP_PID),
            "FAKE_APP": str(portal_app),
            "FAKE_APP_PATTERN": ere_escape(str(app_executable)),
            "FAKE_APP_STATE": str(app_state),
            "FAKE_BRIDGE_START_MODE": bridge_start_mode,
            "FAKE_RECEIVER_START_MODE": receiver_start_mode,
            "FAKE_APP_START_MODE": app_start_mode,
            "FAKE_KILL_MODE": kill_mode,
            "FAKE_BRIDGE_COMMAND": bridge_command
            if bridge_command is not None
            else f"python3 -c payload --{BRIDGE_IDENTITY}",
            "FAKE_RECEIVER_COMMAND": receiver_command if receiver_command is not None else str(receiver),
            "FAKE_APP_COMMAND": app_command if app_command is not None else str(app_executable),
        }
        # The receiver started by the link gets whatever PID the shell gives it.
        return Fixture(root, env, bridge_dir, portal_dir)

    def all_running(self, **kwargs: object) -> Fixture:
        return self.make_fixture(bridge_running=True, receiver_running=True, app_running=True, **kwargs)


class OnOffTests(LinkCase):
    def test_on_starts_the_three_processes_and_returns_without_a_connection(self) -> None:
        state = self.make_fixture()
        result = run_link("on", state)
        self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: started\n"), result.stderr)
        self.assertEqual(state.log("bridge.log"), [f"start:{state.env['CLIPBOARD_BRIDGE_BIN']}"])
        self.assertEqual(state.log("portal.log"), [f"receiver-start:{state.env['FILE_PORTAL_RECEIVER_BIN']}"])
        self.assertIn("portal-open", state.events())
        status = run_link("status", state)
        self.assertEqual(status.returncode, 1)
        self.assertEqual(status.stdout, "Diarchy Link: connecting (clipboard: connecting, files: connecting)\n")

    def test_on_twice_starts_nothing(self) -> None:
        state = self.all_running(bridge_state="connecting", receiver_ready=False)
        result = run_link("on", state)
        self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: already running\n"), result.stderr)
        self.assertEqual(state.log("bridge.log") + state.log("portal.log") + state.kills(), [])
        self.assertNotIn("portal-open", state.events())

    def test_on_leaves_a_bridge_that_is_restarting_its_helper_alone(self) -> None:
        state = self.all_running(bridge_state="crashed")
        result = run_link("on", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state.log("bridge.log") + state.kills(), [])

    def test_on_needs_every_part(self) -> None:
        for part, message in (
            ("diarchy-clipboard-bridge", "clipboard bridge is not installed"),
            ("diarchy-pasteboard", "clipboard bridge is not installed"),
            ("diarchy-file-portal-send", "file portals are not installed"),
        ):
            with self.subTest(part=part):
                state = self.make_fixture()
                (state.root / "bin" / part).unlink()
                result = run_link("on", state)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertEqual(state.events(), [])

    def test_a_part_that_does_not_start_stops_the_parts_that_did(self) -> None:
        for mode, message in (
            ({"bridge_start_mode": "fail"}, "clipboard bridge did not start"),
            ({"receiver_start_mode": "fail"}, "file portal receiver did not start"),
            ({"app_start_mode": "fail"}, "file portal app did not start"),
        ):
            with self.subTest(mode=mode):
                state = self.make_fixture(**mode)
                result = run_link("on", state)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                status = run_link("status", state)
                self.assertEqual(status.stdout, "Diarchy Link: off (clipboard: off, files: off)\n")

    def test_off_stops_receiver_app_and_bridge(self) -> None:
        state = self.all_running()
        result = run_link("off", state)
        self.assertEqual((result.returncode, result.stdout), (0, "Diarchy Link: stopped\n"), result.stderr)
        self.assertEqual(
            [event for event in state.events() if "kill" in event],
            ["receiver-kill:-TERM", "app-kill:-TERM", "bridge-kill:-TERM"],
        )
        self.assertFalse(state.bridge_dir.exists())
        self.assertFalse((state.portal_dir / "receiver.pid").exists())
        self.assertEqual(run_link("off", state).stdout, "Diarchy Link: already stopped\n")

    def test_off_stops_verified_processes_after_the_installed_files_are_gone(self) -> None:
        state = self.all_running()
        shutil.rmtree(state.root / "bin")
        shutil.rmtree(state.root / "Diarchy File Portal.app")
        result = run_link("off", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            [event for event in state.events() if "kill" in event],
            ["receiver-kill:-TERM", "app-kill:-TERM", "bridge-kill:-TERM"],
        )

    def test_off_never_signals_an_unrelated_process(self) -> None:
        for command in ("/usr/bin/python3 unrelated", f"python3 --x{BRIDGE_IDENTITY}x"):
            with self.subTest(command=command):
                state = self.all_running(
                    bridge_command=command, receiver_command=command, app_command=command
                )
                status = run_link("status", state)
                self.assertEqual(status.stdout, "Diarchy Link: degraded (clipboard: crashed, files: crashed)\n")
                result = run_link("off", state)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(state.kills(), [])
                self.assertFalse(state.bridge_dir.exists())
                self.assertFalse((state.portal_dir / "app.pid").exists())

    def test_a_broken_pid_file_is_crashed_and_off_cleans_it_without_a_signal(self) -> None:
        state = self.make_fixture()
        state.bridge_dir.mkdir()
        (state.bridge_dir / "pid").write_text("not-a-pid\n")
        status = run_link("status", state)
        self.assertEqual(status.stdout, "Diarchy Link: degraded (clipboard: crashed, files: off)\n")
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
        self.assertEqual(
            run_link("status", state).stdout, "Diarchy Link: degraded (clipboard: crashed, files: off)\n"
        )
        refused = run_link("on", state)
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(state.log("bridge.log"), [])
        state.env["FAKE_KILL_MODE"] = "needs_kill"
        self.assertEqual(run_link("off", state).returncode, 0)
        self.assertFalse(state.bridge_dir.exists())


class StatusTests(LinkCase):
    def test_status_lines_and_exit_codes(self) -> None:
        cases = (
            (dict(installed=False), "absent (clipboard: absent, files: absent)"),
            (dict(), "off (clipboard: off, files: off)"),
            (dict(bridge_running=True, receiver_running=True, app_running=True), "on (clipboard: on, files: on)"),
            (
                dict(bridge_running=True, bridge_state="connecting", receiver_running=True, app_running=True),
                "connecting (clipboard: connecting, files: on)",
            ),
            (
                dict(bridge_running=True, receiver_running=True, receiver_ready=False, app_running=True),
                "connecting (clipboard: on, files: connecting)",
            ),
            (
                dict(bridge_running=True, bridge_state=None, receiver_running=True, app_running=True),
                "connecting (clipboard: connecting, files: on)",
            ),
            (
                dict(bridge_running=True, bridge_state="outdated", receiver_running=True, app_running=True),
                "outdated (clipboard: outdated, files: on)",
            ),
            (
                dict(bridge_running=True, bridge_state="crashed", receiver_running=True, app_running=True),
                "degraded (clipboard: crashed, files: on)",
            ),
            (dict(bridge_running=True), "degraded (clipboard: on, files: off)"),
            (dict(receiver_running=True, app_running=True), "degraded (clipboard: off, files: on)"),
            (dict(bridge_running=True, receiver_running=True), "degraded (clipboard: on, files: crashed)"),
        )
        for fixture, expected in cases:
            with self.subTest(expected=expected):
                result = run_link("status", self.make_fixture(**fixture))
                self.assertEqual(result.stdout, f"Diarchy Link: {expected}\n")
                self.assertEqual(result.returncode, 0 if expected.startswith("on ") else 1)

    def test_receiver_identity_accepts_the_interpreter_and_rejects_an_embedded_path(self) -> None:
        state = self.all_running()
        receiver = state.env["FILE_PORTAL_RECEIVER_BIN"]
        state.env["FAKE_RECEIVER_COMMAND"] = f"/usr/bin/python3 unrelated --note {receiver}"
        self.assertIn("files: crashed", run_link("status", state).stdout)
        state.env["FAKE_RECEIVER_COMMAND"] = (
            "/opt/homebrew/Cellar/python@3.14/3.14.5/Frameworks/Python.framework/Versions/3.14/"
            f"Resources/Python.app/Contents/MacOS/Python {receiver}"
        )
        self.assertEqual(run_link("status", state).returncode, 0)


class ReconnectTests(LinkCase):
    def test_reconnect_signals_the_bridge_and_the_receiver(self) -> None:
        state = self.all_running()
        result = run_link("reconnect", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state.kills(), [f"-USR1 {BRIDGE_PID}", f"-USR1 {RECEIVER_PID}"])

    def test_reconnect_does_nothing_when_the_link_is_off(self) -> None:
        state = self.make_fixture()
        result = run_link("reconnect", state)
        self.assertEqual((result.returncode, state.kills()), (0, []), result.stderr)

    def test_a_reconnect_while_a_process_is_still_starting_does_not_kill_it(self) -> None:
        state = self.make_fixture(bridge_running=True, app_running=True)
        receiver = Path(state.env["FILE_PORTAL_RECEIVER_BIN"])
        # A receiver that has not installed its signal handler yet.
        receiver.write_text("#!/bin/sh\nexec /bin/sleep 30\n")
        state.env["NOHUP_BIN"] = "/usr/bin/nohup"
        process = self.start_link_on(state)
        pid_file = state.portal_dir / "receiver.pid"
        pid = int(wait_until(lambda: pid_file.exists() and pid_file.read_text(), "no receiver"))
        self.addCleanup(lambda: alive(pid) and os.kill(pid, signal.SIGKILL))
        time.sleep(0.5)
        os.kill(pid, signal.SIGUSR1)
        time.sleep(0.2)
        self.assertTrue(alive(pid))
        process.communicate(timeout=WAIT)

    def start_link_on(self, state: Fixture) -> subprocess.Popen[str]:
        return subprocess.Popen(
            [str(LINK), "on"], env=state.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )


class LockingTests(LinkCase):
    def start_on(self, state: Fixture) -> subprocess.Popen[str]:
        process = subprocess.Popen(
            [str(LINK), "on"], env=state.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        return process

    def test_concurrent_on_calls_start_each_process_once(self) -> None:
        state = self.make_fixture()
        state.env["FAKE_REAL_SLEEP"] = "1"
        first, second = self.start_on(state), self.start_on(state)
        for process in (first, second):
            out, err = process.communicate(timeout=WAIT)
            self.assertEqual(process.returncode, 0, out + err)
        self.assertEqual(len(state.log("portal.log")), 1)
        self.assertEqual(len(state.log("bridge.log")), 1)

    def test_a_signal_waits_until_the_action_is_complete(self) -> None:
        state = self.make_fixture(receiver_start_mode="fail")
        state.env["FAKE_REAL_SLEEP"] = "1"
        process = self.start_on(state)
        wait_until(lambda: state.log("portal.log"), "the receiver was never started")
        process.send_signal(signal.SIGTERM)
        process.communicate(timeout=WAIT)
        self.assertNotEqual(process.returncode, -signal.SIGTERM)
        self.assertFalse(state.bridge_dir.exists())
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
        home = Path(state.env["TMPDIR"]) / "home"
        home.mkdir()
        del state.env["TMPDIR"]
        state.env["HOME"] = str(home)
        cache = home / "Library" / "Caches"
        state.env["FAKE_BRIDGE_DIR"] = str(cache / f"diarchy-clipboard-bridge-{os.getuid()}")
        state.env["DIARCHY_CLIPBOARD_DEBUG"] = "1"
        result = run_link("on", state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"debug:{cache}/diarchy-clipboard-bridge-debug-{os.getuid()}.log", state.log("bridge.log"))

    def test_sec33_a_symlinked_runtime_directory_is_refused(self) -> None:
        state = self.make_fixture()
        elsewhere = Path(state.env["TMPDIR"]) / "elsewhere"
        elsewhere.mkdir()
        state.portal_dir.symlink_to(elsewhere)
        result = run_link("on", state)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(elsewhere.iterdir()), [])


# The fake ssh of the bridge tests also answers as the file portal remote, with the session greeting.
PORTAL_REMOTE = """\
import json, os, struct, sys
payload = json.dumps({"type": "session", "status": "ready"}).encode()
os.write(1, struct.pack("!I", len(payload)) + payload)
while os.read(0, 4096):
    pass
"""


class RealProcessTests(BridgeCase):
    """The link with the real bridge and receiver, real `ps` and signals, and a fake SSH."""

    def test_on_reconnect_and_off_with_real_processes(self) -> None:
        app = self.root / "Diarchy File Portal.app"
        executable = app / "Contents" / "MacOS" / "diarchy-file-portal"
        executable.parent.mkdir(parents=True)
        executable.write_text("#!/bin/sh\n")
        executable.chmod(0o755)
        os.mkfifo(self.root / "app.fifo")
        opener = self.tool(
            "open",
            f"#!/bin/bash\n( exec -a '{executable}' /bin/cat 0<>'{self.root}/app.fifo' >/dev/null 2>&1 ) &\n",
        )
        (self.root / "portal-remote.py").write_text(PORTAL_REMOTE)
        ssh = Path(self.env["SSH_BIN"])
        ssh.write_text(
            ssh.read_text().replace(
                "case $(cat",
                'if [[ ${!#} == *diarchy-file-portal-remote ]]; then\n'
                f'  exec "$FAKE_PYTHON" "{self.root}/portal-remote.py"\n'
                "fi\ncase $(cat",
            )
        )
        route = self.root / "diarchy-route.sh"
        shutil.copy2(ROOT / "client" / "diarchy-route.sh", route)
        shutil.copy2(ROOT / "client" / "diarchy-config.sh", self.root / "diarchy-config.sh")
        env = self.env | {
            "CLIPBOARD_BRIDGE_BIN": str(ROOT / "client" / "diarchy-clipboard-bridge"),
            "FILE_PORTAL_APP": str(app),
            "FILE_PORTAL_RECEIVER_BIN": str(ROOT / "client" / "diarchy-file-portal-receiver"),
            "FILE_PORTAL_SENDER_BIN": str(ROOT / "client" / "diarchy-file-portal-send"),
            "DIARCHY_FILE_ROUTE_SH": str(route),
            "OPEN_BIN": str(opener),
            "HOME": str(self.root),
        }

        def link(command: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run([str(LINK), command], env=env, text=True, capture_output=True, timeout=60)

        self.addCleanup(link, "off")
        started = link("on")
        self.assertEqual(started.returncode, 0, started.stderr)
        wait_until(lambda: link("status").returncode == 0, f"never on: {link('status').stdout}{self.log_text()}")
        self.assertEqual(link("status").stdout, "Diarchy Link: on (clipboard: on, files: on)\n")
        attempts = len(self.attempts())
        self.assertEqual(link("reconnect").returncode, 0)
        wait_until(lambda: len(self.attempts()) == attempts + 2, f"no new sessions: {self.attempts()}")
        wait_until(lambda: link("status").returncode == 0, f"not on again: {link('status').stdout}")
        bridge = int((self.runtime_dir / "pid").read_text().split()[0])
        receiver = int(
            (self.root / f"diarchy-file-portal-{os.getuid()}" / "receiver.pid").read_text()
        )
        stopped = link("off")
        self.assertEqual(stopped.stdout, "Diarchy Link: stopped\n", stopped.stderr)
        self.assertEqual(link("status").stdout, "Diarchy Link: off (clipboard: off, files: off)\n")
        wait_until(lambda: not alive(bridge) and not alive(receiver), "a process outlived off")


if __name__ == "__main__":
    unittest.main()
