"""`diarchy-windows media`: the session and the GPU for the engine, which then takes over this process."""
from __future__ import annotations

import os
import re
from pathlib import Path

from diarchy_host import gpu, power
from diarchy_host.common import home, resolve_bin
from diarchy_host.windows.hypr import Hyprland, Instance

_XKB = ("rules", "model", "layout", "variant", "options")
_CARD_RE = re.compile(r"card\d+")


def engine_path() -> Path:
    return Path(resolve_bin("DIARCHY_WINDOW_ENGINE", str(home() / ".local/bin/diarchy-window-engine")))


def _session_devices(pid: int) -> str | None:
    """`AQ_DRM_DEVICES` of the running Hyprland: the card it was told to render on comes first."""
    try:
        environment = (power.proc_root() / str(pid) / "environ").read_bytes()
    except OSError:
        return None
    for entry in environment.split(b"\0"):
        name, _, value = entry.partition(b"=")
        if name == b"AQ_DRM_DEVICES":
            return value.decode(errors="replace").split(":")[0] or None
    return None


def render_node(pid: int) -> str | None:
    """The render node of the card that renders the session: the one named for Hyprland, else the boot card."""
    sysfs = power.sysfs_root()
    wanted = _session_devices(pid)
    if wanted:
        card = os.path.basename(os.path.realpath(wanted))
        if _CARD_RE.fullmatch(card):
            nodes = sorted((sysfs / "class/drm" / card / "device/drm").glob("renderD*"))
            if nodes:
                return f"/dev/dri/{nodes[0].name}"
        elif card.startswith("renderD"):
            return f"/dev/dri/{card}"
    found = gpu.resolve_capture_gpu(None, sysfs)
    return found.render_node if found else None


def keyboard_layout(hypr: Hyprland) -> dict[str, str]:
    """The layout of the Host's keyboard as `XKB_DEFAULT_*`, which the engine's virtual keyboard is built from."""
    main = next((keyboard for keyboard in hypr.keyboards() if keyboard.get("main")), None)
    values = main if main else {name: hypr.option(f"input:kb_{name}") for name in _XKB}
    return {f"XKB_DEFAULT_{name.upper()}": values[name] for name in _XKB if values.get(name)}


def environment(instance: Instance) -> dict[str, str]:
    values = dict(os.environ)
    values.update(keyboard_layout(Hyprland(instance)))
    values.update(HYPRLAND_INSTANCE_SIGNATURE=instance.signature, WAYLAND_DISPLAY=instance.wl_socket,
                  XDG_RUNTIME_DIR=str(instance.runtime))
    node = render_node(instance.pid)
    if node:
        values["DIARCHY_RENDER_NODE"] = node
    return values


def run(instance: Instance) -> None:
    """Replaces this process with the engine. Raises `OSError` when it cannot be started."""
    path = engine_path()
    os.execve(path, [str(path)], environment(instance))
