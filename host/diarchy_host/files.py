"""What dragging files between both computers needs on the Host, for `diarchy-host probe`."""
from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

from diarchy_host.common import AgentError, home, unit_active
from diarchy_host.platform import missing_build_packages

UNIT = "diarchy-files.service"
DEFAULT_FUSE_DEVICE = "/dev/fuse"
# Arch packages by the command they bring, and by the pkg-config module that `files/build` links.
_COMMANDS = {"cc": "gcc", "wayland-scanner": "wayland", "fusermount3": "fuse3"}
_MODULES = {"wayland-client": "wayland", "fuse3": "fuse3"}


def build_failure_path() -> Path:
    """Where `install-files.sh` leaves the end of a build that failed."""
    return home() / ".local/share/diarchy/files.failed"


@dataclass
class Check:
    installed: bool
    service_active: bool
    missing: list[str] = field(default_factory=list)
    fuse_problem: str | None = None
    build_failed: bool = False
    failure: str | None = None

    def component(self) -> dict:
        """`components.files` of the probe: whether files can be dragged across, and why not."""
        reasons = []
        if not self.installed:
            reasons.append("The file service is not installed.")
        elif not self.service_active:
            reasons.append("The file service is not running.")
        if self.missing:
            reasons.append("These packages are missing: " + ", ".join(self.missing) + ".")
        if self.build_failed:
            reasons.append(f"The file service did not build: see {build_failure_path()}.")
        reasons += [reason for reason in (self.fuse_problem, self.failure) if reason]
        return {"installed": self.installed, "service_active": self.service_active, "available": not reasons,
                "reasons": reasons}


def check() -> Check:
    program = home() / ".local/bin/diarchy-files"
    unit = home() / ".config/systemd/user" / UNIT
    found = Check(installed=False, service_active=unit_active(UNIT))
    try:
        found.installed = os.access(program, os.X_OK) and unit.exists()
        found.missing = missing_build_packages(_COMMANDS, _MODULES)
        device = os.environ.get("DIARCHY_FUSE_PATH") or DEFAULT_FUSE_DEVICE
        if not os.access(device, os.W_OK):
            found.fuse_problem = f"{device} is missing or cannot be opened, which the file service needs."
        found.build_failed = build_failure_path().exists()
    except (AgentError, OSError) as error:
        found.failure = f"The host could not be checked: {error}"
    return found
