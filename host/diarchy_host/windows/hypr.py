"""Hyprland over its own two sockets, without a `hyprctl` process for each call.

Hyprland takes Lua or the older hyprlang syntax, depending on its configuration. Every action is written in both, and the
one that fits the running Hyprland is sent.
"""
from __future__ import annotations

import json
import os
import socket
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from diarchy_host import common
from diarchy_host.windows import toplevels

REQUEST_TIMEOUT = 2.0
SHORTCUT_EVENT = "diarchy-send"
SHORTCUT_DESCRIPTION = "Diarchy: send window to the Mac"
# Super + Shift, and the key H by its name or its X11 code.
_SHORTCUT_MODS, _SHORTCUT_KEY, _SHORTCUT_CODE = 64 | 1, "h", 43


class HyprError(Exception):
    """Hyprland did not answer, or refused."""


@dataclass(frozen=True)
class Instance:
    signature: str
    wl_socket: str
    pid: int
    runtime: Path

    @property
    def directory(self) -> Path:
        return self.runtime / "hypr" / self.signature


def find_instance() -> Instance | None:
    found = common.hyprland_instance()
    if found is None:
        return None
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}")
    return Instance(found["instance"], found["wl_socket"], found["pid"], runtime)


def lua_text(value: str) -> str:
    """`value` as a Lua string literal."""
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r")
    return f'"{escaped}"'


def _window(address: str) -> str:
    return f"window = {lua_text('address:' + address)}"


class Hyprland:
    def __init__(self, instance: Instance) -> None:
        self.instance = instance
        self._lua: bool | None = None
        self._captured: dict[str, bool] = {}  # by `stableId` of an X11 window: whether it can be captured


    def request(self, command: str) -> str:
        path = self.instance.directory / ".socket.sock"
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                connection.settimeout(REQUEST_TIMEOUT)
                connection.connect(str(path))
                connection.sendall(command.encode())
                reply = bytearray()
                while chunk := connection.recv(65536):
                    reply += chunk
        except OSError as error:
            raise HyprError(f"Hyprland does not answer: {error.strerror or error}") from error
        return reply.decode(errors="replace")

    def query(self, what: str) -> Any:
        reply = self.request(f"j/{what}")
        try:
            return json.loads(reply)
        except ValueError as error:
            raise HyprError(f"Hyprland did not answer {what} with JSON") from error

    def event_socket(self) -> socket.socket:
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            connection.connect(str(self.instance.directory / ".socket2.sock"))
        except OSError:
            connection.close()
            raise
        connection.setblocking(False)
        return connection

    def clients(self) -> list[dict]:
        """The windows, without the X11 menus and tooltips, which only work on the Host's screen."""
        found = [client for client in self.query("clients") if client.get("mapped", True)]
        unknown = [client["stableId"] for client in found
                   if client.get("xwayland") and client["stableId"] not in self._captured]
        if unknown:
            try:
                listed = toplevels.identifiers(self.instance.runtime / self.instance.wl_socket, REQUEST_TIMEOUT)
            except OSError as error:
                raise HyprError(f"Hyprland does not list its windows: {error}") from error
            self._captured.update((identifier, identifier in listed) for identifier in unknown)
        return [client for client in found if not client.get("xwayland") or self._captured[client["stableId"]]]

    def client(self, address: str) -> dict | None:
        return next((client for client in self.clients() if client["address"] == address), None)

    def monitors(self) -> list[dict]:
        return self.query("monitors")

    def workspaces(self) -> list[dict]:
        return self.query("workspaces")

    def active_address(self) -> str | None:
        return self.query("activewindow").get("address")

    def cursor(self) -> tuple[int, int]:
        position = self.query("cursorpos")
        return position["x"], position["y"]

    def locked(self) -> bool:
        return bool(self.query("locked").get("locked"))


    @property
    def lua(self) -> bool:
        if self._lua is None:
            self._lua = self.request("eval local probe = true").strip() == "ok"
        return self._lua

    def _expect_ok(self, command: str) -> None:
        reply = self.request(command).strip()
        if reply != "ok":
            raise HyprError(f"Hyprland refused: {reply}")

    def _dispatch(self, lua: list[str], legacy: list[str]) -> None:
        """Lua calls go together in one request; the older dispatchers one by one."""
        if self.lua:
            self._expect_ok("eval " + " ".join(f"hl.dispatch(hl.dsp.{call})" for call in lua))
        else:
            for command in legacy:
                self._expect_ok(f"dispatch {command}")

    def set_floating(self, address: str, floating: bool) -> None:
        action = "on" if floating else "off"
        self._dispatch([f'window.float({{ action = "{action}", {_window(address)} }})'],
                       [f"{'setfloating' if floating else 'settiled'} address:{address}"])

    def set_props(self, address: str, props: dict[str, str]) -> None:
        self._dispatch(
            [f"window.set_prop({{ prop = {lua_text(prop)}, value = {lua_text(value)}, {_window(address)} }})"
             for prop, value in props.items()],
            [f"setprop address:{address} {prop} {value}" for prop, value in props.items()])

    def move_to_workspace(self, address: str, workspace: str) -> None:
        """Without following it: what the user sees does not change."""
        self._dispatch(
            [f"window.move({{ workspace = {lua_text(workspace)}, follow = false, {_window(address)} }})"],
            [f"movetoworkspacesilent {workspace},address:{address}"])

    def resize(self, address: str, width: int, height: int) -> None:
        self._dispatch([f"window.resize({{ x = {width}, y = {height}, {_window(address)} }})"],
                       [f"resizewindowpixel exact {width} {height},address:{address}"])

    def move(self, address: str, x: int, y: int) -> None:
        self._dispatch([f"window.move({{ x = {x}, y = {y}, {_window(address)} }})"],
                       [f"movewindowpixel exact {x} {y},address:{address}"])

    def center(self, address: str) -> None:
        self._dispatch([f"window.center({{ {_window(address)} }})"], [f"centerwindow address:{address}"])

    def focus(self, address: str) -> None:
        self._dispatch([f"focus({{ {_window(address)} }})"], [f"focuswindow address:{address}"])

    def raise_window(self, address: str) -> None:
        self._dispatch([f'window.alter_zorder({{ mode = "top", {_window(address)} }})'],
                       [f"alterzorder top,address:{address}"])

    def focus_monitor(self, name: str) -> None:
        self._dispatch([f"focus({{ monitor = {lua_text(name)} }})"], [f"focusmonitor {name}"])

    def move_cursor(self, x: int, y: int) -> None:
        self._dispatch([f"cursor.move({{ x = {x}, y = {y} }})"], [f"movecursor {x} {y}"])

    def move_workspace(self, workspace: str, monitor: str) -> None:
        self._dispatch(
            [f"workspace.move({{ workspace = {lua_text(workspace)}, monitor = {lua_text(monitor)} }})"],
            [f"moveworkspacetomonitor {workspace} {monitor}"])

    def set_fullscreen(self, address: str, internal: int, client: int) -> None:
        """`internal` is what Hyprland draws, `client` what the application is told. 2 is fullscreen, 1 maximized."""
        state = f'internal = {internal}, client = {client}, action = "set"'
        self._dispatch([f"window.fullscreen_state({{ {state}, {_window(address)} }})"],
                       [f"focuswindow address:{address}", f"fullscreenstate {internal} {client}"])

    def set_pinned(self, address: str, pinned: bool) -> None:
        """The older dispatcher toggles, so call it only when the window is not yet as wanted."""
        self._dispatch([f'window.pin({{ action = "{"on" if pinned else "off"}", {_window(address)} }})'],
                       [f"pin address:{address}"])

    def leave_group(self, address: str) -> None:
        if self.lua:
            # Through the group object: `out_of_group` would also move the focus and the pointer.
            self._expect_ok(f"eval local w = hl.get_window({lua_text('address:' + address)}) "
                            "if w and w.group then w.group:remove(w) end")
        else:
            self._expect_ok(f"dispatch moveoutofgroup address:{address}")

    def join_group(self, address: str, member: str) -> None:
        """Back into the group of `member`. The older syntax has no call that names a group."""
        if self.lua:
            self._expect_ok(f"eval local w = hl.get_window({lua_text('address:' + address)}) "
                            f"local m = hl.get_window({lua_text('address:' + member)}) "
                            "if w and m and m.group then m.group:add(w) end")


    def monitor_rule(self, name: str, mode: str, x: int, y: int, scale: int) -> None:
        if self.lua:
            self._expect_ok(f"eval hl.monitor({{ output = {lua_text(name)}, mode = {lua_text(mode)}, "
                            f'position = "{x}x{y}", scale = {scale} }})')
        else:
            self._expect_ok(f"keyword monitor {name},{mode},{x}x{y},{scale}")

    def create_output(self, name: str) -> None:
        self._expect_ok(f"output create headless {name}")

    def remove_output(self, name: str) -> None:
        self._expect_ok(f"output remove {name}")


    def _shortcut_binds(self) -> list[dict]:
        return [bind for bind in self.query("binds")
                if bind.get("modmask") == _SHORTCUT_MODS and not bind.get("submap")
                and (str(bind.get("key", "")).lower() == _SHORTCUT_KEY or bind.get("keycode") == _SHORTCUT_CODE)]

    def release_keys_on_close(self, keyboard: str) -> None:
        """Keys that the virtual keyboard `keyboard` still holds are released when it goes, as when its program is
        killed. Without this an application repeats such a key until it loses the focus. A reload drops it."""
        option = "release_pressed_on_close"
        if self.lua:
            self._expect_ok(f"eval hl.device({{ name = {lua_text(keyboard)}, {option} = true }})")
        else:
            self._expect_ok(f"keyword device[{keyboard}]:{option} 1")

    def bind_shortcut(self) -> None:
        """Super + Shift + H, only while nothing else has it. No configuration file changes."""
        found = self._shortcut_binds()
        if any(bind.get("description") != SHORTCUT_DESCRIPTION for bind in found):
            return
        if found:  # left behind by a channel that was killed
            self.unbind_shortcut()
        if self.lua:
            self._expect_ok(f'eval hl.bind("SUPER + SHIFT + H", hl.dsp.event({lua_text(SHORTCUT_EVENT)}), '
                            f"{{ description = {lua_text(SHORTCUT_DESCRIPTION)} }})")
        else:
            self._expect_ok(f"keyword bindd SUPER SHIFT,H,{SHORTCUT_DESCRIPTION},event,{SHORTCUT_EVENT}")

    def unbind_shortcut(self) -> None:
        """Only our own: unbinding takes every bind of the combination, so another one there keeps both."""
        found = self._shortcut_binds()
        if not found or any(bind.get("description") != SHORTCUT_DESCRIPTION for bind in found):
            return
        if self.lua:
            self._expect_ok('eval hl.unbind("SUPER + SHIFT + H")')
        else:
            self._expect_ok("keyword unbind SUPER SHIFT,H")
