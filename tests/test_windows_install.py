"""`host/install-windows.sh`: the programs, and an engine that is built again only when it has to be."""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HOST = Path(__file__).resolve().parents[1] / "host"
# Stands for `window-engine/build OUTPUT VERSION`: fails while a file `broken` lies next to it.
FAKE_BUILD = """\
#!/bin/sh
echo "build $2" >>"$FAKE_LOG"
if [ -e "$(dirname -- "$0")/broken" ]; then echo "main.c: error: nothing works" >&2; exit 1; fi
printf '#!/bin/sh\\n' >"$1"
chmod 755 "$1"
"""


class InstallWindowsTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.host = self.root / "host"
        self.source = self.host / "window-engine"
        self.source.mkdir(parents=True)
        for name in ("install-windows.sh", "diarchy-windows", "VERSION"):
            shutil.copy2(HOST / name, self.host / name)
        (self.source / "build").write_text(FAKE_BUILD)
        (self.source / "build").chmod(0o755)
        (self.source / "main.c").write_text("int main(void) { return 0; }\n")
        tools = self.root / "tools"
        tools.mkdir()
        # `ldd` says what the file next to it says.
        (tools / "ldd").write_text(f"#!/bin/sh\ncat {self.root}/libraries 2>/dev/null\n")
        (tools / "ldd").chmod(0o755)
        self.home = self.root / "home"
        self.env = {"HOME": str(self.home), "PATH": f"{tools}:{Path(sys.executable).parent}:/usr/bin:/bin",
                    "FAKE_LOG": str(self.root / "calls"), "TMPDIR": str(self.root)}
        self.engine = self.home / ".local/bin/diarchy-window-engine"
        self.failed = self.home / ".local/share/diarchy/window-engine.failed"

    def install(self) -> subprocess.CompletedProcess[str]:
        result = subprocess.run(["/bin/bash", str(self.host / "install-windows.sh")], env=self.env,
                                capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def builds(self) -> int:
        calls = self.root / "calls"
        return len(calls.read_text().splitlines()) if calls.exists() else 0

    def test_installs_both_programs_and_builds_only_when_something_changed(self) -> None:
        self.assertIn("[ok] Window engine installed", self.install().stdout)
        launcher = self.home / ".local/bin/diarchy-windows"
        self.assertTrue(os.access(launcher, os.X_OK) and os.access(self.engine, os.X_OK))
        self.assertEqual((self.root / "calls").read_text(), f"build {(HOST / 'VERSION').read_text()}")
        self.assertEqual(self.install().stdout, "")
        self.assertEqual(self.builds(), 1)

        (self.source / "main.c").write_text("int main(void) { return 1; }\n")
        self.install()
        self.assertEqual(self.builds(), 2)
        (self.host / "VERSION").write_text("9.9.9\n")
        self.install()
        self.assertEqual(self.builds(), 3)
        (self.root / "libraries").write_text("\tlibavcodec.so.61 => not found\n")
        self.install()
        self.assertEqual(self.builds(), 4)
        (self.root / "libraries").unlink()
        self.engine.unlink()
        self.install()
        self.assertEqual(self.builds(), 5)

    def test_a_failed_build_is_reported_and_tried_again(self) -> None:
        (self.source / "broken").touch()
        result = self.install()
        self.assertIn("nothing works", result.stderr)
        self.assertIn("[warn] install-windows.sh:", result.stderr)
        self.assertIn("nothing works", self.failed.read_text())
        self.assertTrue((self.home / ".local/bin/diarchy-windows").exists())
        self.install()
        self.assertEqual(self.builds(), 2)

        (self.source / "broken").unlink()
        self.install()
        self.assertTrue(self.engine.exists())
        self.assertFalse(self.failed.exists())


if __name__ == "__main__":
    unittest.main()
