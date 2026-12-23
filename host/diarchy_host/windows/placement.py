"""Moving windows to the canvas and back. Spec section 7.2.

`Desk` holds what the Mac has taken. Every method leaves the Host's workspaces and focus as the user had them. The caller
runs one change at a time.
"""
from __future__ import annotations

import asyncio
from contextlib import contextmanager
from typing import Iterator

from diarchy_host.windows import canvas, log
from diarchy_host.windows.hypr import HyprError, Hyprland
from diarchy_host.windows.journal import Journal

# The windows that the engine opens to show Mac windows. They are the Mac's, never the Host's.
VIEWER_CLASS = "diarchy-mac-window"
# So that size and position apply at once, and nothing is drawn around the window on the canvas.
_PROPS = {"no_anim": "1", "rounding": "0", "border_size": "0", "no_shadow": "1", "no_blur": "1"}
_TERMINALS = frozenset({
    "alacritty", "com.mitchellh.ghostty", "com.system76.cosmicterm", "foot", "footclient", "kitty", "org.gnome.console",
    "org.gnome.ptyxis", "org.gnome.terminal", "org.kde.konsole", "org.omarchy.terminal", "org.wezfurlong.wezterm",
    "st-256color", "tmux", "xterm",
})
_SETTLE_STEP, _SETTLE_TRIES, _SETTLE_STEADY = 0.03, 20, 3


class Refused(Exception):
    """A request that cannot be done; `code` is one of section 5."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def _gone() -> Refused:
    return Refused("not_found", "That window is not on the host any more.")


def is_terminal(client: dict) -> bool:
    tags = {tag.rstrip("*") for tag in client.get("tags", [])}
    return "terminal" in tags or client.get("class", "").lower() in _TERMINALS


def describe(client: dict, monitors: dict[int, str], active: str | None, taken: bool) -> dict:
    """A `window` object of the protocol."""
    width, height = client["size"]
    return {
        "address": client["address"], "toplevel": client["stableId"], "class": client["class"],
        "title": client["title"], "workspace": client["workspace"]["name"],
        "monitor": monitors.get(client["monitor"], ""), "width": width, "height": height,
        "focused": client["address"] == active, "terminal": is_terminal(client), "taken": taken,
    }


def listed(client: dict) -> bool:
    return client.get("class") != VIEWER_CLASS and min(client["size"]) > 0


def _selector(workspace: dict) -> str:
    number = workspace.get("id")
    if isinstance(number, int) and number > 0:
        return str(number)
    name = workspace["name"]
    return name if name.startswith("special") else f"name:{name}"


class Desk:
    def __init__(self, hypr: Hyprland, journal: Journal) -> None:
        self.hypr = hypr
        self.journal = journal
        self.canvases = canvas.Canvases(hypr)
        self.screens: list[dict] = []
        # What the Mac shows, by address. `None`: left by an earlier channel and not taken again yet.
        self.held: dict[str, dict | None] = {address: None for address in journal.windows}
        self.owed: set[str] = set()  # windows that Hyprland did not give back yet

    def _client(self, address: str) -> dict | None:
        return self.hypr.client(address)

    def _same(self, client: dict | None, entry: dict | None) -> bool:
        """Addresses are reused; the identifier of the capture is not."""
        return client is not None and entry is not None and client["stableId"] == entry["toplevel"]

    def _outputs(self) -> dict[int, dict]:
        return {monitor["id"]: monitor for monitor in self.hypr.monitors()}

    def _canvas_of(self, client: dict, outputs: dict[int, dict]) -> dict | None:
        monitor = outputs.get(client["monitor"])
        return monitor if monitor and canvas.scale_of(monitor["name"]) else None

    def _real_monitors(self) -> list[dict]:
        return [monitor for monitor in self.hypr.monitors()
                if not canvas.scale_of(monitor["name"]) and monitor["name"] != "FALLBACK"]

    def has_screen(self) -> bool:
        return bool(self._real_monitors())

    def _main_monitor(self) -> dict:
        """The screen the user works on: the focused one, else the laptop panel, else the first."""
        real = self._real_monitors()
        if not real:
            raise HyprError("the host has no screen")
        focused = next((monitor for monitor in real if monitor.get("focused")), None)
        internal = next((monitor for monitor in real if monitor["name"].startswith(("eDP", "LVDS", "DSI"))), None)
        return focused or internal or real[0]

    def _saved(self, client: dict, outputs: dict[int, dict]) -> dict:
        monitor = outputs.get(client["monitor"])
        return {
            "toplevel": client["stableId"], "workspace": _selector(client["workspace"]),
            "monitor": monitor["name"] if monitor else None, "floating": client["floating"],
            # Within its screen: screens can move in the layout while the window is away.
            "at": [client["at"][0] - monitor["x"], client["at"][1] - monitor["y"]] if monitor else None,
            "size": client["size"], "fullscreen": client["fullscreen"],
            "fullscreen_client": client.get("fullscreenClient", 0), "pinned": client["pinned"],
            "group": client.get("grouped", []),
        }

    def _covers(self, fullscreen: str | None, address: str) -> bool:
        """Whether focusing `address` would end the fullscreen of the window `fullscreen`."""
        window, other = self._client(fullscreen) if fullscreen else None, self._client(address)
        return other is None or (window is not None and window["fullscreen"] > 0
                                 and window["workspace"]["id"] == other["workspace"]["id"])

    def _on_canvas(self, point: tuple[int, int]) -> bool:
        return any(canvas.scale_of(monitor["name"]) and canvas.box(monitor).contains(*point)
                   for monitor in self.hypr.monitors())

    @contextmanager
    def _keeping_focus(self, leaving: str | None = None) -> Iterator[None]:
        """Give the focus and the pointer back to where they were. `leaving` is a window that this change takes to
        another screen: the focus does not follow it, and neither focus nor pointer stay on a canvas because of it.
        Nor is the focus given back when that would end the fullscreen that `leaving` gets back."""
        before, cursor = self.hypr.active_address(), self.hypr.cursor()
        yield
        stranded = before is None or before == leaving
        if not stranded and self.hypr.active_address() != before and not self._covers(leaving, before):
            self.hypr.focus(before)
        if stranded:
            focused = next((monitor for monitor in self.hypr.monitors() if monitor.get("focused")), None)
            if focused and canvas.scale_of(focused["name"]):
                self.hypr.focus_monitor(self._main_monitor()["name"])
        now = self.hypr.cursor()
        if self._on_canvas(cursor):
            if not self._on_canvas(now):
                return  # the engine or the user brought it home meanwhile
            if stranded:
                cursor = canvas.box(self._main_monitor()).middle
        if now != cursor:
            self.hypr.move_cursor(*cursor)

    async def _canvas(self, scale: int, request: tuple[int, int]) -> dict:
        monitor = self.canvases.monitor(scale)
        occupied = [placement for placement in self.held.values() if placement and placement["scale"] == scale]
        size = self.canvases.wanted_size(scale, self.screens, request, bool(occupied))
        if monitor is None:
            with self._keeping_focus():
                return await self.canvases.create(scale, size)
        if self.canvases.sizes.get(scale) != size:
            self.canvases.resize(scale, size)
            for placement in occupied:
                self.hypr.move(placement["address"], placement["x"], placement["y"])
            return self.canvases.monitor(scale)
        return monitor

    async def _settled_size(self, address: str) -> tuple[int, int]:
        """The size once the application answered; it can keep a larger one than was asked for."""
        last, steady = None, 0
        for _ in range(_SETTLE_TRIES):
            await asyncio.sleep(_SETTLE_STEP)
            client = self._client(address)
            if client is None:
                raise _gone()
            size = tuple(client["size"])
            steady = steady + 1 if size == last else 0
            last = size
            if steady >= _SETTLE_STEADY:
                break
        return last

    async def _settle(self, address: str, monitor: dict, width: int, height: int) -> dict:
        """Size the window on `monitor`, put it in the corner and return its placement."""
        area = canvas.usable_area(monitor)
        room_width, room_height = area.room
        self.hypr.resize(address, max(1, min(width, room_width)), max(1, min(height, room_height)))
        self.hypr.move(address, *area.corner(*await self._settled_size(address)))
        client = self._client(address)
        if client is None:
            raise _gone()
        return {"address": address, "toplevel": client["stableId"], "output": monitor["name"],
                "x": client["at"][0], "y": client["at"][1], "width": client["size"][0], "height": client["size"][1],
                "scale": canvas.scale_of(monitor["name"])}

    def _to_canvas(self, client: dict, monitor: dict) -> None:
        address = client["address"]
        if client["pinned"]:
            self.hypr.set_pinned(address, False)
        if client.get("grouped"):
            self.hypr.leave_group(address)
        if client["fullscreen"] or client.get("fullscreenClient"):
            self.hypr.set_fullscreen(address, 0, 0)
        self.hypr.set_props(address, _PROPS)
        self.hypr.set_floating(address, True)
        self.hypr.move_to_workspace(address, str(monitor["activeWorkspace"]["id"]))

    async def take(self, address: str, width: int, height: int, scale: int) -> dict:
        """Put the window on the canvas of `scale`, or size it anew when it is there already."""
        client = self._client(address)
        if client is None or client.get("class") == VIEWER_CLASS:
            raise _gone()
        new = address not in self.held
        self.owed.discard(address)  # the Mac wants it again
        try:
            monitor = await self._canvas(scale, (width, height))
            if not self._same(client, self.journal.windows.get(address)):
                self.journal.put(address, self._saved(client, self._outputs()))
            self.held.setdefault(address, None)
            moves = client["monitor"] != monitor["id"]
            with self._keeping_focus(leaving=address if moves else None):
                if moves:
                    self._to_canvas(client, monitor)
                elif client["fullscreen"]:
                    self.hypr.set_fullscreen(address, 0, client.get("fullscreenClient") or 2)
                self.held[address] = await self._settle(address, monitor, width, height)
        except Refused:
            self.forget(address)
            raise
        except HyprError:
            if self._client(address) is None:
                self.forget(address)
                raise _gone() from None
            if new:  # one that the Mac shows already stays where it is: the Mac keeps showing it
                self.give(address)
            raise
        return self.held[address]

    def forget(self, address: str) -> None:
        self.held.pop(address, None)
        self.owed.discard(address)
        self.journal.remove(address)

    def _restore(self, client: dict, entry: dict) -> None:
        address = client["address"]
        # Before anything changes: without a screen this fails, and the window stays whole on its canvas.
        monitors = {monitor["name"] for monitor in self._real_monitors()}
        home = entry["monitor"] if entry["monitor"] in monitors else self._main_monitor()["name"]
        if client["fullscreen"] or client.get("fullscreenClient"):
            self.hypr.set_fullscreen(address, 0, 0)
        self.hypr.set_props(address, {prop: "unset" for prop in _PROPS})
        workspace = entry["workspace"]
        existed = any(_selector(known) == workspace for known in self.hypr.workspaces())
        self.hypr.move_to_workspace(address, workspace)
        if not existed:  # Hyprland makes it on the focused monitor, which can be a canvas
            self.hypr.move_workspace(workspace, home)
        if entry["floating"]:
            self.hypr.set_floating(address, True)
            if entry["size"]:
                self.hypr.resize(address, *entry["size"])
            moved = self._client(address)
            screen = self._outputs().get(moved["monitor"]) if moved else None
            if entry["at"] and screen and screen["name"] == entry["monitor"]:
                self.hypr.move(address, screen["x"] + entry["at"][0], screen["y"] + entry["at"][1])
            else:  # its screen is gone: the old place may be on none
                self.hypr.center(address)
        else:
            self.hypr.set_floating(address, False)
        if entry["pinned"] and entry["floating"]:
            self.hypr.set_pinned(address, True)
        if entry["fullscreen"] or entry["fullscreen_client"]:
            self.hypr.set_fullscreen(address, entry["fullscreen"], entry["fullscreen_client"])
        member = next((other for other in entry["group"] if other != address
                       and (self._client(other) or {}).get("grouped")), None)
        if member:
            self.hypr.join_group(address, member)

    def give(self, address: str) -> None:
        """Back where it was. A window that is not away stays as it is. One that Hyprland does not move is owed."""
        try:
            entry = self.journal.windows.get(address)
            client = self._client(address)
            if client is not None:
                same = self._same(client, entry)
                if same or self._canvas_of(client, self._outputs()):
                    with self._keeping_focus(leaving=address):
                        if same:
                            self._restore(client, entry)
                        else:
                            self._evict(client)
        except HyprError:
            self.owed.add(address)
            raise
        # Only now: a window that Hyprland did not move is still away.
        self.forget(address)

    def try_give(self, address: str) -> bool:
        """`give` for when nobody asked. It is tried again later; only the first failure is reported."""
        known = address in self.owed
        try:
            self.give(address)
        except HyprError as error:
            if not known:
                log(f"a window did not go back: {error}")
            return False
        return True

    def _evict(self, client: dict) -> None:
        """A window that does not belong on a canvas goes to the screen the user works on."""
        workspace = self._main_monitor()["activeWorkspace"]
        self.hypr.move_to_workspace(client["address"], _selector(workspace))

    def give_all(self) -> None:
        """Every window back, also the ones only the journal knows. One that fails does not keep the others."""
        for address in list({*self.held, *self.journal.windows}):
            try:
                self.try_give(address)
            except Exception as error:  # noqa: BLE001 - also a bug must not keep the other windows away
                log("a window did not go back", error)

    def release_canvases(self) -> None:
        """Before the canvases go: whatever is still on one moves to a real screen."""
        outputs = self._outputs()
        for client in self.hypr.clients():
            monitor = self._canvas_of(client, outputs)
            # Other workspaces that are there for lack of a screen keep their windows; Hyprland moves them along.
            if monitor and client["workspace"].get("id") == self.canvases.own_workspace(monitor):
                with self._keeping_focus(leaving=client["address"]):
                    self._evict(client)
        for scale in self.canvases.empty():
            self.canvases.remove(scale)

    def apply_props(self) -> None:
        """After a configuration reload, which drops what was set on a window."""
        for address, placement in self.held.items():
            if placement and self._client(address):
                self.hypr.set_props(address, _PROPS)

    async def reconcile(self) -> list[dict]:
        """Bring the canvases back in order and report what the Mac has to know: `opened` and `gone` events."""
        events: list[dict] = []
        # Hyprland has put every workspace on the canvas then. Nothing there is new, and nothing can go anywhere.
        if not self.has_screen():
            return events
        for monitor in self.hypr.monitors():
            if canvas.scale_of(monitor["name"]) and not self.canvases.is_in_place(monitor):
                self.canvases.restore_place(monitor)
        outputs = self._outputs()
        clients = {client["address"]: client for client in self.hypr.clients()}
        for address, placement in list(self.held.items()):
            client, entry = clients.get(address), self.journal.windows.get(address)
            if not self._same(client, entry):
                self.forget(address)
                events.append({"event": "gone", "address": address, "reason": "closed"})
            elif not self._canvas_of(client, outputs):
                self._let_go(client, entry)
                events.append({"event": "gone", "address": address, "reason": "moved"})
            elif placement is not None:
                self._keep(client, placement, outputs[client["monitor"]])
        for address, client in clients.items():
            monitor = self._canvas_of(client, outputs)
            if monitor is None or address in self.held:
                continue
            if client["workspace"].get("id") != self.canvases.own_workspace(monitor):
                continue
            if client.get("class") == VIEWER_CLASS or not self.held:
                with self._keeping_focus(leaving=address):
                    self._evict(client)
            elif event := await self._adopt(client, monitor):
                events.append(event)
        return events

    def _let_go(self, client: dict, entry: dict) -> None:
        """The user moved it off the canvas: it stays where they put it, as it looked before."""
        self.hypr.set_props(client["address"], {prop: "unset" for prop in _PROPS})
        if not entry["floating"]:
            self.hypr.set_floating(client["address"], False)
        self.forget(client["address"])

    def _keep(self, client: dict, placement: dict, monitor: dict) -> None:
        """A taken window stays visible to the capture, at the place the Mac knows."""
        address = client["address"]
        shown = monitor["activeWorkspace"]["id"]
        if client["workspace"].get("id") != shown:
            self.hypr.move_to_workspace(address, str(shown))
        if client["fullscreen"]:  # it keeps its size and is told that it is fullscreen
            with self._keeping_focus():
                self.hypr.set_fullscreen(address, 0, client.get("fullscreenClient") or 2)
        elif client["at"] != [placement["x"], placement["y"]]:
            self.hypr.move(address, placement["x"], placement["y"])
        else:
            placement["width"], placement["height"] = client["size"]

    async def _adopt(self, client: dict, monitor: dict) -> dict | None:
        """A dialog or a second window that opened on the canvas: placed like the others and reported."""
        address = client["address"]
        kin = [other for other, placement in self.held.items()
               if placement and (self._client(other) or {}).get("pid") == client["pid"]]
        active = self.hypr.active_address()
        parent = active if active in kin else kin[0] if kin else None
        if parent:
            home, workspace = self.journal.windows[parent]["monitor"], self.journal.windows[parent]["workspace"]
        else:
            main = self._main_monitor()
            home, workspace = main["name"], _selector(main["activeWorkspace"])
        entry = {**self._saved(client, {}), "monitor": home, "workspace": workspace, "at": None,
                 "size": None, "fullscreen": 0, "fullscreen_client": 0, "pinned": False, "group": []}
        self.journal.put(address, entry)
        self.held[address] = None
        try:
            with self._keeping_focus():
                self.hypr.set_props(address, _PROPS)
                if not client["floating"]:
                    self.hypr.set_floating(address, True)  # takes the size the application asked for
                width, height = await self._settled_size(address)
                placement = await self._settle(address, monitor, width, height)
        except (Refused, HyprError):
            if self._client(address) is None:
                self.forget(address)
                return None
            raise
        self.held[address] = placement
        opened = self._client(address)
        names = {output["id"]: output["name"] for output in self.hypr.monitors()}
        return {"event": "opened", "placement": placement, "parent": parent,
                "window": describe(opened, names, self.hypr.active_address(), True)}
