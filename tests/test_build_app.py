"""app/scripts/build-app.sh over a copy of the tree, with a fake swift that "builds" two copies of /usr/bin/true."""
from __future__ import annotations

import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = "Contents/Helpers/Diarchy Windows.app"
FAKE_SWIFT = """#!/bin/sh
case " $* " in
*" --show-bin-path "*) echo "$FAKE_BIN" ;;
*)
  mkdir -p "$FAKE_BIN"
  for name in $FAKE_PRODUCTS; do cp /usr/bin/true "$FAKE_BIN/$name"; done
  ;;
esac
"""


@unittest.skipUnless(sys.platform == "darwin", "needs sips, iconutil and codesign")
class BuildAppTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = Path(tempfile.mkdtemp(prefix="diarchy-build-app-test."))
        self.addCleanup(shutil.rmtree, self.temp, True)
        self.tree = self.temp / "tree"
        for part in ("app/scripts", "app/Resources", "client", "host"):
            shutil.copytree(ROOT / part, self.tree / part, ignore=shutil.ignore_patterns("__pycache__"))
        fake = self.temp / "fakes"
        fake.mkdir()
        (fake / "swift").write_text(FAKE_SWIFT)
        (fake / "swift").chmod(0o755)
        self.env = os.environ | {
            "PATH": f"{fake}:{os.environ['PATH']}", "HOME": str(self.temp), "FAKE_BIN": str(self.temp / "bin"),
            "FAKE_PRODUCTS": "Diarchy DiarchyWindows",
        }
        self.version = (ROOT / "host" / "VERSION").read_text().strip()

    def build(self, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(self.tree / "app/scripts/build-app.sh")], env=self.env | env, text=True, capture_output=True,
            check=False, timeout=120,
        )

    def bundle(self) -> Path:
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        return Path(result.stdout.strip().splitlines()[-1])

    def signed_identifier(self, path: Path) -> str:
        shown = subprocess.run(["codesign", "-dv", str(path)], text=True, capture_output=True, check=True).stderr
        return next(line.split("=", 1)[1] for line in shown.splitlines() if line.startswith("Identifier="))

    def test_the_windows_helper_is_a_signed_bundle_of_its_own_inside_the_app(self) -> None:
        bundle = self.bundle()
        helper = bundle / HELPER
        info = plistlib.loads((helper / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleIdentifier"], "dev.sebastiangmz.diarchy.windows")
        self.assertEqual(info["CFBundleName"], "Diarchy Windows")
        self.assertEqual(info["CFBundleShortVersionString"], self.version)
        self.assertIs(info["LSUIElement"], True)
        # The path the app starts.
        self.assertTrue(os.access(helper / "Contents/MacOS" / info["CFBundleExecutable"], os.X_OK))
        self.assertEqual(info["CFBundleExecutable"], "DiarchyWindows")
        self.assertEqual(
            (helper / "Contents/Resources" / f"{info['CFBundleIconFile']}.icns").read_bytes(),
            (bundle / "Contents/Resources/AppIcon.icns").read_bytes())
        self.assertEqual(self.signed_identifier(helper), "dev.sebastiangmz.diarchy.windows")
        self.assertEqual(self.signed_identifier(bundle), "dev.sebastiangmz.diarchy")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(bundle)], check=True)

    def test_the_payload_carries_the_engine_sources_and_the_host_programs(self) -> None:
        # The programs of the host have no extension: whatever their mode in the tree, they ship executable.
        program = self.tree / "host" / "diarchy-windows"
        program.write_text("#!/usr/bin/env python3\n")
        program.chmod(0o644)
        package = self.tree / "host" / "diarchy_host" / "windows"
        package.mkdir(exist_ok=True)
        (package / "__init__.py").write_text("")
        payload = self.bundle() / "Contents/Resources/payload/host"
        for name in ("window-engine/build", "diarchy-windows"):
            self.assertTrue(os.access(payload / name, os.X_OK), name)
        for source in (ROOT / "host" / "window-engine").rglob("*"):
            if source.is_file():
                self.assertEqual((payload / source.relative_to(ROOT / "host")).read_bytes(), source.read_bytes())
        self.assertTrue((payload / "diarchy_host/windows/__init__.py").is_file())

    def test_a_missing_helper_binary_fails_the_build(self) -> None:
        result = self.build(FAKE_PRODUCTS="Diarchy")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("built binary not found", result.stderr)


if __name__ == "__main__":
    unittest.main()
