from __future__ import annotations

import json
import runpy
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REMOTE = ROOT / "host" / "diarchy-clipboard-remote"


class WaylandRediscoveryTests(unittest.TestCase):
    """B-06: the host end finds the Wayland socket again after a Hyprland restart."""

    def setUp(self) -> None:
        self.discover = runpy.run_path(str(REMOTE))["discover_wayland_environment"]

    def test_discovery_can_ignore_a_stale_wayland_display(self) -> None:
        instances = json.dumps([{"instance": "sig", "pid": 4242, "wl_socket": "wayland-2", "time": 1}]).encode()
        fake = lambda *args, **kwargs: instances  # noqa: E731
        self.assertEqual(self.discover({"WAYLAND_DISPLAY": "wayland-1"}, fake)["WAYLAND_DISPLAY"], "wayland-1")
        self.assertEqual(
            self.discover({"WAYLAND_DISPLAY": "wayland-1"}, fake, refresh=True)["WAYLAND_DISPLAY"], "wayland-2"
        )

    def test_discovery_picks_the_newest_instance_when_ssh_omits_the_display(self) -> None:
        instances = json.dumps(
            [
                {"pid": 12, "instance": "old", "wl_socket": "wayland-0", "time": 1},
                {"pid": 34, "instance": "current", "wl_socket": "wayland-1", "time": 2},
            ]
        ).encode()
        calls: list[list[str]] = []

        def check_output(argv: list[str], **kwargs: object) -> bytes:
            calls.append(argv)
            return instances

        env = self.discover({"XDG_RUNTIME_DIR": "/run/user/1000"}, check_output=check_output)

        self.assertEqual(calls, [["hyprctl", "instances", "-j"]])
        self.assertEqual((env["XDG_RUNTIME_DIR"], env["WAYLAND_DISPLAY"]), ("/run/user/1000", "wayland-1"))

    def test_failed_rediscovery_keeps_the_known_socket(self) -> None:
        def broken(*args, **kwargs):
            raise FileNotFoundError("hyprctl")

        discovered = self.discover({"WAYLAND_DISPLAY": "wayland-1"}, broken, refresh=True)
        self.assertEqual(discovered["WAYLAND_DISPLAY"], "wayland-1")


if __name__ == "__main__":
    unittest.main()
