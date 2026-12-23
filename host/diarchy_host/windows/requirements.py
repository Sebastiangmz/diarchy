"""What showing windows needs on the Host, for `diarchy-host probe`."""
from __future__ import annotations

import os
import shutil
from dataclasses import dataclass, field
from pathlib import Path

from diarchy_host import gpu, power
from diarchy_host.common import AgentError, home, hyprland_instance, resolve_bin, run
from diarchy_host.windows import media

# Arch packages by the command they bring, and by the pkg-config module that `window-engine/build` links.
_COMMANDS = {"cc": "gcc", "wayland-scanner": "wayland", "grim": "grim"}
_MODULES = {
    "wayland-client": "wayland", "wayland-protocols": "wayland-protocols", "libavcodec": "ffmpeg",
    "libavfilter": "ffmpeg", "libavutil": "ffmpeg", "libva": "libva", "libdrm": "libdrm", "xkbcommon": "libxkbcommon",
}


def build_failure_path() -> Path:
    """Where `install-windows.sh` leaves the end of a build that failed."""
    return home() / ".local/share/diarchy/window-engine.failed"


def missing_packages() -> list[str]:
    missing = [package for command, package in _COMMANDS.items() if shutil.which(command) is None]
    pkg_config = shutil.which(resolve_bin("PKG_CONFIG_BIN", "pkg-config"))
    if pkg_config is None:
        missing.append("pkgconf")
    else:
        missing += [package for module, package in _MODULES.items()
                    if run([pkg_config, "--exists", module]).returncode != 0]
    return list(dict.fromkeys(missing))


def card_problem() -> str | None:
    """Why the card that renders the session cannot encode windows, or `None`."""
    instance = hyprland_instance()
    node = media.render_node(instance["pid"]) if instance else None
    if node is None:
        found = gpu.resolve_capture_gpu(None, power.sysfs_root())
        node = found.render_node if found else None
    if node is None:
        return "No GPU with a render node was found."
    name = node.rsplit("/", 1)[1]
    drivers = {row["render"]: row["driver"] for row in gpu.snapshot(power.sysfs_root())}
    if drivers.get(name) in ("nvidia", "nouveau"):
        return "The session renders on an NVIDIA card, which cannot encode windows (no VAAPI encoder)."
    return None


@dataclass
class Check:
    installed: bool
    missing: list[str] = field(default_factory=list)
    card_problem: str | None = None
    failure: str | None = None

    def component(self) -> dict:
        """`components.windows` of the probe: whether windows can be shown, and why not."""
        reasons = [] if self.installed else ["The window engine is not installed."]
        if self.missing:
            reasons.append("These packages are missing: " + ", ".join(self.missing) + ".")
        reasons += [reason for reason in (self.card_problem, self.failure) if reason]
        return {"installed": self.installed, "available": not reasons, "reasons": reasons}


def check() -> Check:
    programs = home() / ".local/bin"
    found = Check(all(os.access(programs / name, os.X_OK)
                      for name in ("diarchy-windows", "diarchy-window-engine")))
    try:
        found.missing = missing_packages()
        found.card_problem = card_problem()
    except (AgentError, OSError) as error:
        found.failure = f"The host could not be checked: {error}"
    return found
