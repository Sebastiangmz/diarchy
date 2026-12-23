"""A Hyprland for the tests of `diarchy-windows`: its two real sockets and its Wayland socket, scripted state and the
few actions the agent uses, in Lua and in the older syntax. And the Mac's end of the control channel."""
from __future__ import annotations

import json
import os
import queue
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WINDOWS = ROOT / "host/diarchy-windows"
SIGNATURE = "fake"
SCREENS = [{"width": 1470, "height": 956, "scale": 2}]
_CALL = re.compile(r"hl\.dispatch\(hl\.dsp\.([a-z_.]+)\(\{(.*?)\}\)\)")
_FIELD = re.compile(r'(\w+) = (?:"((?:[^"\\]|\\.)*)"|(-?\d+)|(true|false))')
_ADDRESS = re.compile(r'hl\.get_window\("address:(0x[0-9a-f]+)"\)')


def fields(text: str) -> dict:
    return {name: quoted if quoted or not (number or word) else (int(number) if number else word == "true")
            for name, quoted, number, word in _FIELD.findall(text)}


class FakeHyprland:
    """One laptop panel of 1920x1080 with a bar of 26 pixels on top, showing workspace 1."""

    def __init__(self, runtime: Path, journal: Path) -> None:
        self.directory = runtime / "hypr" / SIGNATURE
        self.directory.mkdir(parents=True)
        self.journal = journal
        self.lua = True
        self.locked = False
        self.clients: dict[str, dict] = {}
        self.monitors = [self._monitor(0, "eDP-1", 1920, 1080, 0, 0, 1, 1, reserved=[0, 26, 0, 0], focused=True)]
        self.workspaces = {1: "eDP-1"}
        self.active: str | None = None
        self.cursor = [960, 540]
        self.rules: dict[str, tuple] = {}
        self.binds: list[dict] = []
        self.commands: list[str] = []
        self.requests: list[str] = []  # queries too
        self.refusing: list[str] = []  # a command that holds one of these is refused
        self.closing: tuple[str, str] | None = None  # after a command that holds the first, the second is closed
        self.unlisted: set[str] = set()  # X11 menus and tooltips: no capture sees them
        self.unplugged: tuple | None = None
        self.journal_at_first_move: dict | None = None
        self.broken: str | None = None  # this query answers nonsense once
        self.lock = threading.RLock()
        self._events: list[socket.socket] = []
        self._servers = [self._listen(self.directory / ".socket.sock", self._answer),
                         self._listen(self.directory / ".socket2.sock", self._follow),
                         self._listen(runtime / "wayland-9", self._wayland)]

    # The sockets

    def _listen(self, path: Path, serve) -> socket.socket:
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(path))
        server.listen(16)

        def accept() -> None:
            while True:
                try:
                    connection, _ = server.accept()
                except OSError:
                    return
                serve(connection)

        threading.Thread(target=accept, daemon=True).start()
        return server

    def _answer(self, connection: socket.socket) -> None:
        with connection:
            command = connection.recv(65536).decode()
            with self.lock:
                self.requests.append(command)
                if not command.startswith("j/"):
                    self.commands.append(command)
                if any(part in command for part in self.refusing) and not command.startswith("j/"):
                    reply = "error: refused"
                else:
                    reply = self._reply(command)
                if self.closing and self.closing[0] in command:
                    self.close_window(self.closing[1])
                    self.closing = None
            try:
                connection.sendall(reply.encode())
            except OSError:
                pass

    def _follow(self, connection: socket.socket) -> None:
        with self.lock:
            self._events.append(connection)

    def _wayland(self, connection: socket.socket) -> None:
        """Enough of the protocol to list the windows that can be captured."""
        def send(target: int, opcode: int, body: bytes) -> None:
            connection.sendall(struct.pack("=II", target, (8 + len(body)) << 16 | opcode) + body)

        def string(value: str) -> bytes:
            data = value.encode() + b"\0"
            return struct.pack("=I", len(data)) + data + bytes(-len(data) % 4)

        registry = None
        with connection, connection.makefile("rb") as stream:
            while header := stream.read(8):
                target, word = struct.unpack("=II", header)
                body = stream.read((word >> 16) - 8)
                if target == 1 and word & 0xFFFF == 1:
                    registry = struct.unpack("=I", body)[0]
                    for name, interface in enumerate(("wl_seat", "ext_foreign_toplevel_list_v1"), start=1):
                        send(registry, 0, struct.pack("=I", name) + string(interface) + struct.pack("=I", 1))
                elif target == 1:
                    send(struct.unpack("=I", body)[0], 0, struct.pack("=I", 0))
                elif target == registry:
                    listing = struct.unpack("=I", body[-4:])[0]
                    with self.lock:
                        listed = [c["stableId"] for a, c in self.clients.items() if a not in self.unlisted]
                    for number, identifier in enumerate(listed):
                        send(listing, 0, struct.pack("=I", 0xff000000 + number))
                        send(0xff000000 + number, 4, string(identifier))

    def emit(self, event: str, data: str = "") -> None:
        with self.lock:
            for connection in self._events:
                try:
                    connection.sendall(f"{event}>>{data}\n".encode())
                except OSError:
                    pass

    def close(self) -> None:
        for server in [*self._servers, *self._events]:
            server.close()

    # The state

    def _monitor(self, number, name, width, height, x, y, scale, workspace, reserved=(0, 0, 0, 0), focused=False):
        return {"id": number, "name": name, "width": width, "height": height, "x": x, "y": y, "scale": scale,
                "activeWorkspace": {"id": workspace, "name": str(workspace)}, "reserved": list(reserved),
                "focused": focused}

    def monitor(self, name: str) -> dict | None:
        return next((monitor for monitor in self.monitors if monitor["name"] == name), None)

    def add(self, address: str, workspace: int = 1, **values) -> dict:
        """A window, tiled unless `floating`, as it opens on a workspace."""
        with self.lock:
            number = int(address, 16)
            monitor = self.monitor(self.workspaces.setdefault(workspace, "eDP-1"))
            client = {"address": address, "stableId": f"{number:x}", "class": "foot", "title": f"window {address}",
                      "workspace": {"id": workspace, "name": str(workspace)}, "monitor": monitor["id"],
                      "at": [20, 40], "size": [900, 1000], "floating": False, "fullscreen": 0, "fullscreenClient": 0,
                      "pinned": False, "grouped": [], "tags": [], "pid": number, "mapped": True, "min": [1, 1],
                      "xwayland": False,
                      "asked": [500, 350], "props": {}}
            client.update(values)
            self.clients[address] = client
            return client

    def focus(self, address: str | None) -> None:
        with self.lock:
            self.active = address
            if address:
                client = self.clients[address]
                self._focus_monitor(self._monitor_of(client)["name"])
                self.cursor = [client["at"][0] + client["size"][0] // 2, client["at"][1] + client["size"][1] // 2]

    def close_window(self, address: str) -> None:
        with self.lock:
            self.clients.pop(address)
            if self.active == address:
                self.active = None
        self.emit("closewindow", address[2:])

    def _focus_monitor(self, name: str) -> None:
        for monitor in self.monitors:
            monitor["focused"] = monitor["name"] == name

    def _monitor_of(self, client: dict) -> dict:
        return next(monitor for monitor in self.monitors if monitor["id"] == client["monitor"])

    def _to_workspace(self, address: str, workspace: str) -> None:
        number = int(workspace)
        if number not in self.workspaces:  # as Hyprland: on the focused monitor
            self.workspaces[number] = next(monitor["name"] for monitor in self.monitors if monitor["focused"])
        client = self.clients[address]
        old = client["workspace"]["id"]
        client["workspace"] = {"id": number, "name": workspace}
        client["monitor"] = self.monitor(self.workspaces[number])["id"]
        if self.active == address and old != number:
            self.active = next((other for other, known in self.clients.items()
                                if known["workspace"]["id"] == old), None)

    def _fullscreen(self, address: str, internal: int, client_state: int) -> None:
        client = self.clients[address]
        monitor = self._monitor_of(client)
        if internal and not client["fullscreen"]:
            client["before"] = (client["at"], client["size"])
            client["at"] = [monitor["x"], monitor["y"]]
            client["size"] = [round(monitor["width"] / monitor["scale"]), round(monitor["height"] / monitor["scale"])]
        elif not internal and client["fullscreen"] and "before" in client:
            client["at"], client["size"] = client.pop("before")
        client["fullscreen"], client["fullscreenClient"] = internal, client_state

    def _resize(self, address: str, width: int, height: int) -> None:
        client = self.clients[address]
        client["size"] = [max(width, client["min"][0]), max(height, client["min"][1])]

    def _float(self, address: str, floating: bool) -> None:
        client = self.clients[address]
        if floating and not client["floating"]:
            client["size"] = list(client["asked"])
        client["floating"] = floating

    def _move(self, address: str, x: int, y: int) -> None:
        self.clients[address]["at"] = [x, y]

    def _move_workspace(self, workspace: str, monitor: str) -> None:
        self.workspaces[int(workspace)] = monitor
        for client in self.clients.values():
            if client["workspace"]["id"] == int(workspace):
                client["monitor"] = self.monitor(monitor)["id"]

    def _pin(self, address: str, pinned: bool) -> None:
        self.clients[address]["pinned"] = pinned

    def _group(self, address: str, member: str | None) -> None:
        client = self.clients[address]
        for other in client["grouped"]:
            if other != address:
                self.clients[other]["grouped"] = [a for a in self.clients[other]["grouped"] if a != address]
        client["grouped"] = []
        if member:
            group = [*self.clients[member]["grouped"], address]
            for other in group:
                self.clients[other]["grouped"] = group

    def rule(self, output: str, mode: str, position: str, scale: int) -> None:
        width, height = mode.split("@")[0].split("x")
        x, y = position.split("x")
        self.rules[output] = (int(width), int(height), int(x), int(y), int(scale))
        if monitor := self.monitor(output):
            dx, dy = int(x) - monitor["x"], int(y) - monitor["y"]
            monitor.update(width=int(width), height=int(height), x=int(x), y=int(y), scale=int(scale))
            for client in self.clients.values():
                if client["monitor"] == monitor["id"]:
                    client["at"] = [client["at"][0] + dx, client["at"][1] + dy]

    def create_output(self, name: str) -> None:
        number = max(monitor["id"] for monitor in self.monitors) + 1
        workspace = 10 * number + 1
        width, height, x, y, scale = self.rules[name]
        self.workspaces[workspace] = name
        self.monitors.append(self._monitor(number, name, width, height, x, y, scale, workspace))

    def remove_output(self, name: str) -> None:
        self.monitors.remove(self.monitor(name))
        for workspace in [number for number, monitor in self.workspaces.items() if monitor == name]:
            del self.workspaces[workspace]

    def unplug(self) -> None:
        """The panel goes: every workspace moves to the first other output, if there is one."""
        with self.lock:
            panel = self.monitor("eDP-1")
            self.monitors.remove(panel)
            moved = [number for number, name in self.workspaces.items() if name == "eDP-1"]
            self.unplugged = (panel, moved)
            if self.monitors:
                for number in moved:
                    self._move_workspace(str(number), self.monitors[0]["name"])
        self.emit("monitorremoved", "eDP-1")

    def plug(self) -> None:
        with self.lock:
            panel, moved = self.unplugged
            self.monitors.insert(0, panel)
            for number in moved:
                self._move_workspace(str(number), "eDP-1")
        self.emit("monitoradded", "eDP-1")

    def reload(self) -> None:
        """Rules and binds of the run are gone: the outputs jump next to the panel."""
        with self.lock:
            self.binds = []
            for monitor in self.monitors[1:]:
                self.rule(monitor["name"], f"{monitor['width']}x{monitor['height']}@60", "1920x0", 1)
        self.emit("configreloaded")

    # The commands

    def _reply(self, command: str) -> str:
        if command.startswith("j/"):
            return self._query(command[2:])
        if command.startswith("output create headless "):
            self.create_output(command.split()[-1])
        elif command.startswith("output remove "):
            self.remove_output(command.split()[-1])
        elif command.startswith("eval "):
            if not self.lua:
                return "eval is only supported with the lua config manager"
            return self._lua(command[5:])
        elif command.startswith("dispatch "):
            if self.lua:
                return "error: Invalid dispatcher"
            return self._legacy(command[9:])
        elif command.startswith("keyword device[") and not self.lua:
            return "ok"
        elif command.startswith("keyword ") and not self.lua:
            self._keyword(command[8:])
        else:
            return "unknown request"
        return "ok"

    def _query(self, what: str) -> str:
        if what == self.broken:
            self.broken = None
            return json.dumps([{"mapped": True}])
        focused = self.clients.get(self.active)
        replies = {
            "clients": list(self.clients.values()), "monitors": self.monitors,
            "workspaces": [{"id": number, "name": str(number), "monitor": monitor}
                           for number, monitor in self.workspaces.items()],
            "activewindow": focused or {}, "cursorpos": {"x": self.cursor[0], "y": self.cursor[1]},
            "locked": {"locked": self.locked}, "binds": self.binds,
        }
        return json.dumps(replies[what])

    def _need(self, address: str) -> str:
        if address not in self.clients:
            raise KeyError(address)
        return address

    def _note_first_move(self) -> None:
        if self.journal_at_first_move is None:
            self.journal_at_first_move = json.loads(self.journal.read_text()) if self.journal.exists() else {}

    def _lua(self, code: str) -> str:
        if code == "local probe = true":
            return "ok"
        if code.startswith("hl.device("):
            return "ok"
        if code.startswith("hl.monitor("):
            values = fields(code)
            self.rule(values["output"], values["mode"], values["position"], values["scale"])
        elif code.startswith("hl.bind("):
            self.binds.append({"modmask": 65, "key": "H", "keycode": 0, "submap": "",
                               "description": fields(code)["description"]})
        elif code.startswith("hl.unbind("):
            self.binds = [bind for bind in self.binds if bind["modmask"] != 65]
        elif code.startswith("local w = "):
            addresses = _ADDRESS.findall(code)
            if addresses[0] in self.clients:
                self._group(addresses[0], addresses[1] if len(addresses) > 1 else None)
        else:
            for name, body in _CALL.findall(code):
                values = fields(body)
                try:
                    self._call(name, values)
                except KeyError:
                    return "warning: hl.dispatch: window not found"
        return "ok"

    def _call(self, name: str, values: dict) -> None:
        address = self._need(values["window"].removeprefix("address:")) if "window" in values else None
        if name == "window.float":
            self._float(address, values["action"] == "on")
        elif name == "window.set_prop":
            self.clients[address]["props"][values["prop"]] = values["value"]
        elif name == "window.move" and "workspace" in values:
            self._note_first_move()
            self._to_workspace(address, values["workspace"])
        elif name == "window.move":
            self._move(address, values["x"], values["y"])
        elif name == "window.resize":
            self._resize(address, values["x"], values["y"])
        elif name == "window.center":
            self._move(address, 500, 300)
        elif name == "window.alter_zorder":
            pass
        elif name == "window.pin":
            self._pin(address, values["action"] == "on")
        elif name == "window.fullscreen_state":
            self._fullscreen(address, values["internal"], values["client"])
        elif name == "focus" and "monitor" in values:
            self._focus_monitor(values["monitor"])
            self.active = None
            screen = self.monitor(values["monitor"])
            self.cursor = [screen["x"] + screen["width"] // screen["scale"] // 2,
                           screen["y"] + screen["height"] // screen["scale"] // 2]
        elif name == "focus":
            self.focus(address)
        elif name == "cursor.move":
            self.cursor = [values["x"], values["y"]]
        elif name == "workspace.move":
            self._move_workspace(values["workspace"], values["monitor"])
        else:
            raise AssertionError(f"the fake knows no `{name}`")

    def _legacy(self, command: str) -> str:
        name, _, argument = command.partition(" ")
        head, separator, address = argument.rpartition(",address:")
        if separator and address not in self.clients:
            return "Window not found"
        if name in ("setfloating", "settiled"):
            self._float(argument.removeprefix("address:"), name == "setfloating")
        elif name == "setprop":
            window, prop, value = argument.split()
            self.clients[window.removeprefix("address:")]["props"][prop] = value
        elif name == "movetoworkspacesilent":
            self._note_first_move()
            self._to_workspace(address, head)
        elif name == "resizewindowpixel":
            self._resize(address, *map(int, head.split()[1:]))
        elif name == "movewindowpixel":
            self._move(address, *map(int, head.split()[1:]))
        elif name == "centerwindow":
            self._move(argument.removeprefix("address:"), 500, 300)
        elif name == "focuswindow":
            self.focus(argument.removeprefix("address:"))
        elif name == "alterzorder":
            pass
        elif name == "focusmonitor":
            self._focus_monitor(argument)
        elif name == "movecursor":
            self.cursor = list(map(int, argument.split()))
        elif name == "moveworkspacetomonitor":
            self._move_workspace(*argument.split())
        elif name == "fullscreenstate":
            self._fullscreen(self.active, *map(int, argument.split()))
        elif name == "pin":
            window = argument.removeprefix("address:")
            self._pin(window, not self.clients[window]["pinned"])
        elif name == "moveoutofgroup":
            self._group(argument.removeprefix("address:"), None)
        else:
            return "Invalid dispatcher"
        return "ok"

    def _keyword(self, command: str) -> None:
        name, _, argument = command.partition(" ")
        if name == "monitor":
            output, mode, position, scale = argument.split(",")
            self.rule(output, mode, position, int(scale))
        elif name == "bindd":
            self.binds.append({"modmask": 65, "key": "H", "keycode": 0, "submap": "",
                               "description": argument.split(",")[2]})
        elif name == "unbind":
            self.binds = [bind for bind in self.binds if bind["modmask"] != 65]


def jpeg(width: int, height: int) -> bytes:
    """The header of a JPEG of this size, which is all the agent reads."""
    return b"\xff\xd8\xff\xc0\x00\x11\x08" + height.to_bytes(2) + width.to_bytes(2) + b"\x03" * 10 + b"\xff\xd9"


class Channel:
    """The Mac's end of `diarchy-windows control`."""

    def __init__(self, case: WindowsCase, timings: dict[str, float] | None = None, command: str = "control",
                 cut_stderr: bool = False) -> None:
        """`cut_stderr`: the connection for stderr is gone, so every write to it fails."""
        patch = "".join(f"control.{name} = {value!r}\n" for name, value in (timings or {}).items())
        program = (f"import runpy, sys\nsys.path.insert(0, {str(ROOT / 'host')!r})\n"
                   f"from diarchy_host.windows import control\n{patch}"
                   f"sys.argv = [{str(WINDOWS)!r}, {command!r}]\nrunpy.run_path(sys.argv[0], run_name='__main__')\n")
        self.errors = tempfile.TemporaryFile()
        errors = self.errors
        if cut_stderr:
            read, errors = os.pipe()
            os.close(read)
        self.process = subprocess.Popen([sys.executable, "-c", program], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=errors, env=case.env)
        if cut_stderr:
            os.close(errors)
        self.lines: queue.Queue = queue.Queue()
        self.events: list[dict] = []
        self.number = 0
        self.crash_expected = False
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        case.addCleanup(self.close)

    def _read(self) -> None:
        for line in self.process.stdout:
            self.lines.put(json.loads(line))

    def post(self, do: str, **values) -> int:
        self.number += 1
        self.process.stdin.write(json.dumps({"id": self.number, "do": do, **values}).encode() + b"\n")
        self.process.stdin.flush()
        return self.number

    def answer(self, number: int) -> dict:
        end = time.monotonic() + 10
        while True:
            message = self._next(end, f"an answer to {number}")
            if message.get("id") == number:
                return message
            self.events.append(message)

    def _next(self, end: float, what: str) -> dict:
        try:
            return self.lines.get(timeout=max(0.01, end - time.monotonic()))
        except queue.Empty:
            raise AssertionError(f"no {what}; stderr: {self.stderr()}") from None

    def ask(self, do: str, **values) -> dict:
        return self.answer(self.post(do, **values))

    def request(self, do: str, **values) -> dict:
        reply = self.ask(do, **values)
        if not reply["ok"]:
            raise AssertionError(f"{do}: {reply['error']}; stderr: {self.stderr()}")
        return reply

    def refused(self, do: str, **values) -> str:
        reply = self.ask(do, **values)
        if reply["ok"]:
            raise AssertionError(f"{do} was not refused: {reply}")
        return reply["error"]["code"]

    def hello(self, screens: list[dict] = SCREENS) -> dict:
        return self.request("hello", protocol=1, screens=screens)

    def take(self, address: str, width: int = 700, height: int = 500, scale: int = 2) -> dict:
        return self.request("take", address=address, width=width, height=height, scale=scale)["placement"]

    def event(self, name: str, matches=lambda event: True, timeout: float = 5.0) -> dict:
        end = time.monotonic() + timeout
        while True:
            for index, event in enumerate(self.events):
                if event.get("event") == name and matches(event):
                    del self.events[:index + 1]
                    return event
            self.events.append(self._next(end, f"`{name}` event"))

    def end(self) -> float:
        """Close the input as the Mac does; how long the program took to leave."""
        started = time.monotonic()
        self.process.stdin.close()
        self.process.wait(10)
        return time.monotonic() - started

    def stderr(self) -> str:
        self.errors.seek(0)
        return self.errors.read().decode(errors="replace")

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.reader.join(5)
        errors = self.stderr()
        for stream in (self.process.stdin, self.process.stdout, self.errors):
            try:
                stream.close()
            except BrokenPipeError:
                pass
        # A crash also gives every window back, so a test can pass over it.
        if "Traceback" in errors and not self.crash_expected:
            raise AssertionError(errors)


class WindowsCase(unittest.TestCase):
    """A temporary home and runtime directory, the fake Hyprland and fakes of the few programs the agent runs."""

    def setUp(self) -> None:
        # Short: the path of a unix socket has about 100 bytes.
        self.root = Path(tempfile.mkdtemp(prefix="dw", dir="/tmp"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.runtime = self.root / "run"
        self.tools = self.root / "tools"
        self.home = self.root / "home"
        for directory in (self.runtime, self.tools, self.home):
            directory.mkdir()
        self.journal = self.runtime / "diarchy/windows.json"
        self.hypr = FakeHyprland(self.runtime, self.journal)
        self.addCleanup(self.hypr.close)
        self.streaming = self.root / "streaming"
        self.env = {
            "HOME": str(self.home), "PATH": f"{self.tools}:/usr/bin:/bin", "XDG_RUNTIME_DIR": str(self.runtime),
            "PYTHONDONTWRITEBYTECODE": "1", "DIARCHY_AGENT_DIR": str(ROOT / "host"), "PYTHON_BIN": sys.executable,
            "XDG_DATA_HOME": str(self.root / "data"), "XDG_DATA_DIRS": str(self.root / "system-data"),
        }
        instances = json.dumps([{"instance": SIGNATURE, "wl_socket": "wayland-9", "pid": os.getpid(), "time": 1}])
        self.tool("hyprctl", f"print({instances!r})", "HYPRCTL_BIN")
        # Empty: both units of Streaming run. Else only the one it names.
        self.tool("systemctl", f"import pathlib, sys\nrunning = pathlib.Path({str(self.streaming)!r})\n"
                  "print('active' if running.exists() and running.read_text() in ('', sys.argv[-1]) "
                  "else 'inactive')", "SYSTEMCTL_BIN")
        self.tool("systemd-inhibit", "import os, subprocess, sys\n"
                  f"with open({str(self.root / 'inhibits')!r}, 'a') as log:\n"
                  "    log.write(' '.join(sys.argv[1:4]) + '\\n')\n"
                  "subprocess.run([a for a in sys.argv[1:] if not a.startswith('--')])\n"
                  f"with open({str(self.root / 'inhibits')!r}, 'a') as log:\n"
                  "    log.write('released\\n')", "SYSTEMD_INHIBIT_BIN")
        self.tool("gsettings", "print(\"'Fake'\")", "GSETTINGS_BIN")

    def tool(self, name: str, body: str, variable: str) -> None:
        path = self.tools / name
        path.write_text(f"#!{sys.executable}\n{body}\n")
        path.chmod(0o755)
        self.env[variable] = str(path)

    def inhibits(self) -> list[str]:
        log = self.root / "inhibits"
        return log.read_text().splitlines() if log.exists() else []

    def channel(self, hello: bool = True, **timings: float) -> Channel:
        channel = Channel(self, timings)
        if hello:
            channel.hello()
        return channel

    def wait_for(self, condition, message: str, timeout: float = 5.0) -> None:
        end = time.monotonic() + timeout
        while not condition():
            if time.monotonic() > end:
                raise AssertionError(f"timed out waiting for {message}")
            time.sleep(0.02)

    def canvases(self) -> list[str]:
        return [monitor["name"] for monitor in self.hypr.monitors if monitor["name"].startswith("DIARCHY-W")]

    def state(self, address: str) -> tuple:
        """Where a window is and how it looks, as the user would see it."""
        client = self.hypr.clients[address]
        return (client["workspace"]["id"], client["floating"], client["pinned"], client["fullscreen"],
                client["fullscreenClient"], sorted(client["grouped"]),
                (client["at"], client["size"]) if client["floating"] else None)
