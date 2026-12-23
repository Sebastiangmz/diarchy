"""The canvases: headless outputs that no screen shows, where the taken windows live. Spec section 7.2."""
from __future__ import annotations

import asyncio
from dataclasses import dataclass

from diarchy_host.windows.hypr import HyprError, Hyprland

NAMES = {1: "DIARCHY-W1", 2: "DIARCHY-W2"}
_TOPS = {1: -10000, 2: -20000}
# Left of everything: Hyprland never places an `auto` monitor left of 0, so a canvas moves none.
_RIGHT_EDGE = -10
_REFRESH = 120
# Between a window and the bottom right corner of its canvas, where menus still unfold inside the picture.
MARGIN = 4
_APPEAR_TRIES, _APPEAR_STEP = 100, 0.02


def scale_of(name: str) -> int | None:
    """The scale of the canvas `name`, or `None` for any other output."""
    return next((scale for scale, canvas in NAMES.items() if canvas == name), None)


@dataclass(frozen=True)
class Area:
    """Logical pixels of an output without its bars and docks."""
    x: int
    y: int
    width: int
    height: int

    @property
    def room(self) -> tuple[int, int]:
        """The largest window that fits."""
        return max(1, self.width - MARGIN), max(1, self.height - MARGIN)

    def corner(self, width: int, height: int) -> tuple[int, int]:
        """Where a window of this size goes: its bottom right corner `MARGIN` pixels from the area's."""
        return self.x + self.width - MARGIN - width, self.y + self.height - MARGIN - height


def usable_area(monitor: dict) -> Area:
    left, top, right, bottom = monitor.get("reserved") or (0, 0, 0, 0)
    scale = monitor.get("scale") or 1
    return Area(monitor["x"] + left, monitor["y"] + top,
                round(monitor["width"] / scale) - left - right, round(monitor["height"] / scale) - top - bottom)


class Canvases:
    def __init__(self, hypr: Hyprland) -> None:
        self.hypr = hypr
        # Logical size of each canvas that this process set up, by scale.
        self.sizes: dict[int, tuple[int, int]] = {}

    def monitor(self, scale: int) -> dict | None:
        return next((monitor for monitor in self.hypr.monitors() if monitor["name"] == NAMES[scale]), None)

    def wanted_size(self, scale: int, screens: list[dict], request: tuple[int, int], occupied: bool) -> tuple[int, int]:
        """The largest Mac screen of this scale; without one, what holds the request. A canvas with windows never
        shrinks: they would end up outside of it."""
        fitting = [screen for screen in screens if screen["scale"] == scale]
        if fitting:
            width = max(screen["width"] for screen in fitting)
            height = max(screen["height"] for screen in fitting)
        else:
            width, height = request[0] + MARGIN, request[1] + MARGIN
        if occupied and scale in self.sizes:
            width, height = max(width, self.sizes[scale][0]), max(height, self.sizes[scale][1])
        return width, height

    def _rule(self, scale: int) -> None:
        width, height = self.sizes[scale]
        mode = f"{width * scale}x{height * scale}@{_REFRESH}"
        self.hypr.monitor_rule(NAMES[scale], mode, _RIGHT_EDGE - width, _TOPS[scale], scale)

    def is_in_place(self, monitor: dict) -> bool:
        scale = scale_of(monitor["name"])
        if scale not in self.sizes:
            return True
        width, height = self.sizes[scale]
        return (monitor["width"], monitor["height"], monitor["x"], monitor["y"], monitor["scale"]) == (
            width * scale, height * scale, _RIGHT_EDGE - width, _TOPS[scale], scale)

    def restore_place(self, monitor: dict) -> None:
        """A configuration reload drops the rule, and the canvas jumps next to the real screens."""
        self._rule(scale_of(monitor["name"]))

    def resize(self, scale: int, size: tuple[int, int]) -> None:
        self.sizes[scale] = size
        self._rule(scale)

    async def create(self, scale: int, size: tuple[int, int]) -> dict:
        # The rule first: the output is born with the right mode and place.
        self.resize(scale, size)
        self.hypr.create_output(NAMES[scale])
        for _ in range(_APPEAR_TRIES):
            monitor = self.monitor(scale)
            if monitor is not None and monitor.get("activeWorkspace", {}).get("id", 0) > 0:
                return monitor
            await asyncio.sleep(_APPEAR_STEP)
        raise HyprError(f"the output {NAMES[scale]} did not appear")

    def empty(self) -> list[int]:
        """The scales of the canvases that no window is on."""
        occupied = {client["monitor"] for client in self.hypr.clients()}
        return [scale for monitor in self.hypr.monitors()
                if (scale := scale_of(monitor["name"])) is not None and monitor["id"] not in occupied]

    def remove(self, scale: int) -> None:
        self.hypr.remove_output(NAMES[scale])
        self.sizes.pop(scale, None)
