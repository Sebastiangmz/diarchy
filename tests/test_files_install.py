"""`host/install-files.sh`: the file service, built again and restarted only when it has to be."""
from __future__ import annotations

import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HOST = Path(__file__).resolve().parents[1] / "host"
# Stands for `files/build OUTPUT VERSION`: fails while a file `broken` lies next to it.
FAKE_BUILD = """\
#!/bin/sh
echo "build $2" >>"$FAKE_LOG"
if [ -e "$(dirname -- "$0")/broken" ]; then echo "main.c: error: nothing works" >&2; exit 1; fi
printf '#!/bin/sh\\n' >"$1"
chmod 700 "$1"
"""
# Logs what it is asked; `FAKE_REFUSES` names a verb that fails.
FAKE_SYSTEMCTL = """\
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
[ "$2" != "$FAKE_REFUSES" ]
"""
UNIT = "diarchy-files.service"


class InstallFilesTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.host = self.root / "host"
        self.source = self.host / "files"
        self.source.mkdir(parents=True)
        (self.host / "systemd").mkdir()
        for name in ("install-files.sh", "VERSION", f"systemd/{UNIT}"):
            shutil.copy2(HOST / name, self.host / name)
        (self.source / "build").write_text(FAKE_BUILD)
        (self.source / "build").chmod(0o755)
        (self.source / "main.c").write_text("int main(void) { return 0; }\n")
        tools = self.root / "tools"
        tools.mkdir()
        # `ldd` says what the file next to it says.
        (tools / "ldd").write_text(f"#!/bin/sh\ncat {self.root}/libraries 2>/dev/null\n")
        (tools / "systemctl").write_text(FAKE_SYSTEMCTL)
        for tool in tools.iterdir():
            tool.chmod(0o755)
        self.home = self.root / "home"
        self.env = {"HOME": str(self.home), "PATH": f"{tools}:{Path(sys.executable).parent}:/usr/bin:/bin",
                    "FAKE_LOG": str(self.root / "calls"), "FAKE_REFUSES": "", "TMPDIR": str(self.root)}
        self.program = self.home / ".local/bin/diarchy-files"
        self.unit = self.home / ".config/systemd/user" / UNIT
        self.failed = self.home / ".local/share/diarchy/files.failed"

    def install(self) -> tuple[subprocess.CompletedProcess[str], list[str]]:
        """Runs the installer; returns it and what it asked of the build and of systemd."""
        calls = self.root / "calls"
        calls.unlink(missing_ok=True)
        result = subprocess.run(["/bin/bash", str(self.host / "install-files.sh")], env=self.env,
                                capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result, calls.read_text().splitlines() if calls.exists() else []

    def test_installs_the_program_and_its_unit_and_starts_the_service(self) -> None:
        result, calls = self.install()
        self.assertIn("[ok] File service installed", result.stdout)
        self.assertEqual(calls, [f"build {(HOST / 'VERSION').read_text().strip()}", "--user daemon-reload",
                                 f"--user enable {UNIT}", f"--user restart {UNIT}"])
        self.assertEqual(stat.S_IMODE(self.program.stat().st_mode), 0o755)
        self.assertEqual(stat.S_IMODE(self.unit.stat().st_mode), 0o644)

    def test_the_unit_keeps_what_the_fuse_mount_needs(self) -> None:
        self.install()
        unit = self.unit.read_text()
        self.assertIn("\nExecStart=%h/.local/bin/diarchy-files daemon\n", unit)
        self.assertIn("\nPartOf=graphical-session.target\n", unit)
        self.assertIn("\nRestart=on-failure\n", unit)
        # Each of these takes `fusermount3` its privilege or hides the mount from the programs that read it.
        self.assertNotRegex(unit, r"(?m)^(NoNewPrivileges|PrivateTmp|PrivateMounts|ProtectHome|ProtectSystem)=")

    def test_the_service_restarts_only_for_a_new_program_or_unit(self) -> None:
        self.install()
        result, calls = self.install()
        self.assertEqual((result.stdout, calls), ("", [f"--user enable {UNIT}", f"--user start {UNIT}"]))

        for change in ("source", "version", "library", "program", "unit"):
            with self.subTest(change=change):
                if change == "source":
                    (self.source / "main.c").write_text("int main(void) { return 1; }\n")
                elif change == "version":
                    (self.host / "VERSION").write_text("9.9.9\n")
                elif change == "library":
                    (self.root / "libraries").write_text("\tlibfuse3.so.3 => not found\n")
                elif change == "program":
                    self.program.unlink()
                else:
                    self.unit.write_text("[Service]\n")
                _, calls = self.install()
                (self.root / "libraries").unlink(missing_ok=True)
                self.assertEqual(calls[-1], f"--user restart {UNIT}")
                self.assertEqual(any(call.startswith("build ") for call in calls), change != "unit", calls)

    def test_a_failed_build_is_reported_installs_nothing_and_is_tried_again(self) -> None:
        (self.source / "broken").touch()
        for _ in range(2):
            result, calls = self.install()
            self.assertIn("nothing works", result.stderr)
            self.assertIn("[warn] install-files.sh:", result.stderr)
            self.assertIn("nothing works", self.failed.read_text())
            self.assertEqual([call.split()[0] for call in calls], ["build"])
        self.assertFalse(self.unit.exists())

        (self.source / "broken").unlink()
        self.install()
        self.assertTrue(self.program.exists() and self.unit.exists())
        self.assertFalse(self.failed.exists())

    def test_an_older_service_keeps_running_when_the_new_one_does_not_build(self) -> None:
        self.install()
        (self.source / "main.c").write_text("int main(void) { return 1; }\n")
        (self.source / "broken").touch()
        _, calls = self.install()
        self.assertTrue(self.program.exists())
        self.assertTrue(self.failed.exists())
        self.assertEqual(calls[-1], f"--user start {UNIT}")

    def test_a_service_that_does_not_start_does_not_fail_the_installation(self) -> None:
        self.env["FAKE_REFUSES"] = "restart"
        result, _ = self.install()
        self.assertIn("did not start", result.stderr)
        self.assertNotIn("[ok]", result.stdout)


if __name__ == "__main__":
    unittest.main()
