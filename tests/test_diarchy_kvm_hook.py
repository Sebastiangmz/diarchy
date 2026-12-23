from __future__ import annotations

import os
import signal
import subprocess
import tempfile
import unittest
from dataclasses import dataclass
from pathlib import Path

from tests.clipboard_fakes import WAIT, wait_until

ROOT = Path(__file__).resolve().parents[1]
KVM = ROOT / "client" / "diarchy-kvm"

FAKE_PGREP = """\
[[ $* == "-f -x $FAKE_PATTERN" || $* == "-f -x $FAKE_PATTERN daemon" ]] || exit 2
[[ -f $FAKE_LAN_STATE ]] || exit 1
echo 10101
"""

FAKE_OPEN = """\
[[ $* == "-gj $FAKE_APP --args daemon" ]] || exit 2
printf 'open\\n' >>"$FAKE_LOG"
[[ $FAKE_OPEN_MODE == slow ]] || touch "$FAKE_LAN_STATE"
"""

FAKE_PKILL = """\
printf 'pkill %s\\n' "$1" >>"$FAKE_LOG"
if [[ $FAKE_KILL_MODE == term_exits || $1 == -KILL ]]; then rm -f "$FAKE_LAN_STATE"; fi
"""

FAKE_SLEEP = """\
if [[ $FAKE_OPEN_MODE == slow ]]; then
  /bin/sleep "$1"
  [[ ! -f $FAKE_RELEASE ]] || touch "$FAKE_LAN_STATE"
fi
"""


def ere_escape(text: str) -> str:
    """The escape that client/diarchy-kvm applies before it gives a path to pgrep/pkill as a pattern."""
    return "".join("\\" + ch if ch in "[]\\.*+?(){}|^$" else ch for ch in text)


@dataclass
class Fixture:
    root: Path
    env: dict[str, str]

    @property
    def running(self) -> bool:
        return (self.root / "lan-running").exists()

    def log(self) -> list[str]:
        path = self.root / "tools.log"
        return path.read_text().splitlines() if path.exists() else []


def run_kvm(command: str, state: Fixture) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(KVM), command], env=state.env, text=True, capture_output=True, check=False, timeout=60
    )


class DiarchyKvmTests(unittest.TestCase):
    def make_fixture(self, *, running: bool = False, installed: bool = True, kill_mode: str = "term_exits",
                     open_mode: str = "success") -> Fixture:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        app = root / "Lan Mouse.app"
        executable = app / "Contents" / "MacOS" / "lan-mouse"
        if installed:
            executable.parent.mkdir(parents=True)
            executable.write_text("#!/bin/sh\n")
            executable.chmod(0o755)
        tools = {}
        for name, body in (("pgrep", FAKE_PGREP), ("open", FAKE_OPEN), ("pkill", FAKE_PKILL), ("sleep", FAKE_SLEEP)):
            path = root / name
            path.write_text("#!/usr/bin/env bash\n" + body)
            path.chmod(0o755)
            tools[f"{name.upper()}_BIN"] = str(path)
        if running:
            (root / "lan-running").touch()
        (root / "tmp").mkdir()
        env = os.environ | tools | {
            "TMPDIR": str(root / "tmp"),
            "LAN_MOUSE_APP": str(app),
            "FAKE_APP": str(app),
            "FAKE_PATTERN": ere_escape(str(executable)),
            "FAKE_LAN_STATE": str(root / "lan-running"),
            "FAKE_LOG": str(root / "tools.log"),
            "FAKE_KILL_MODE": kill_mode,
            "FAKE_OPEN_MODE": open_mode,
            "FAKE_RELEASE": str(root / "release"),
        }
        return Fixture(root, env)

    def test_on_opens_lan_mouse_once(self) -> None:
        state = self.make_fixture()
        first, second = run_kvm("on", state), run_kvm("on", state)
        self.assertEqual((first.returncode, first.stdout), (0, "Diarchy KVM: enabled\n"), first.stderr)
        self.assertEqual((second.returncode, second.stdout), (0, "Diarchy KVM: already enabled\n"), second.stderr)
        self.assertEqual(state.log(), ["open"])

    def test_status_reports_lan_mouse_only(self) -> None:
        for running, code, line in ((True, 0, "Diarchy KVM: enabled\n"), (False, 1, "Diarchy KVM: disabled\n")):
            with self.subTest(running=running):
                result = run_kvm("status", self.make_fixture(running=running))
                self.assertEqual((result.returncode, result.stdout), (code, line))

    def test_off_quits_lan_mouse_and_escalates_when_it_stays(self) -> None:
        for kill_mode, signals in (("term_exits", ["-TERM", "-TERM"]), ("needs_kill", ["-TERM", "-TERM", "-KILL", "-KILL"])):
            with self.subTest(kill_mode=kill_mode):
                state = self.make_fixture(running=True, kill_mode=kill_mode)
                result = run_kvm("off", state)
                self.assertEqual((result.returncode, result.stdout), (0, "Diarchy KVM: disabled\n"), result.stderr)
                self.assertEqual(state.log(), [f"pkill {name}" for name in signals])
                self.assertFalse(state.running)
                self.assertEqual(run_kvm("off", state).stdout, "Diarchy KVM: already disabled\n")

    def test_toggle_switches_both_ways(self) -> None:
        state = self.make_fixture()
        self.assertEqual(run_kvm("toggle", state).stdout, "Diarchy KVM: enabled\n")
        self.assertEqual(run_kvm("toggle", state).stdout, "Diarchy KVM: disabled\n")

    def test_on_requires_lan_mouse(self) -> None:
        state = self.make_fixture(installed=False)
        result = run_kvm("on", state)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Lan Mouse is not installed", result.stderr)

    def test_kvm_leaves_the_link_alone(self) -> None:
        state = self.make_fixture()
        bridge = state.root / "tmp" / f"diarchy-clipboard-bridge-{os.getuid()}"
        portals = state.root / "tmp" / f"diarchy-file-portal-{os.getuid()}"
        process = subprocess.Popen(["/bin/sleep", "60"])
        self.addCleanup(lambda: (process.kill(), process.wait()))
        for path in (bridge / "pid", portals / "receiver.pid", portals / "app.pid"):
            path.parent.mkdir(exist_ok=True)
            path.write_text(f"{process.pid}\n")
        for command in ("on", "status", "off"):
            result = run_kvm(command, state)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(run_kvm("status", state).stdout, "Diarchy KVM: disabled\n")
        self.assertIsNone(process.poll())
        self.assertTrue((bridge / "pid").exists() and (portals / "app.pid").exists())

    def test_a_signal_and_a_second_call_wait_for_the_running_action(self) -> None:
        state = self.make_fixture(open_mode="slow")
        first = subprocess.Popen(
            [str(KVM), "on"], env=state.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        wait_until(lambda: state.log(), "Lan Mouse was never opened")
        first.send_signal(signal.SIGTERM)
        second = subprocess.Popen(
            [str(KVM), "on"], env=state.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        (state.root / "release").touch()
        first_out, first_err = first.communicate(timeout=WAIT)
        second_out, second_err = second.communicate(timeout=WAIT)
        self.assertEqual(first.returncode, 143, first_out + first_err)
        self.assertEqual(second.returncode, 0, second_out + second_err)
        self.assertEqual(state.log(), ["open"])
        self.assertFalse(list((state.root / "tmp").glob("diarchy-kvm-action-*")))


if __name__ == "__main__":
    unittest.main()
