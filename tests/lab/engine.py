"""A client of the window engine's media channel, and the windows and canvases its tests need, in a lab of tests/lab/lab.

Run the tests on the host:  tests/lab/lab run NAME /usr/bin/python3 tests/lab/test_capture.py
The engine is taken from DIARCHY_ENGINE, or from ~/.cache/diarchy-win/NAME/engine.
"""
import array
import ctypes
import json
import os
import pathlib
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest

HERE = pathlib.Path(__file__).resolve().parent
PYTHON = "/usr/bin/python3"  # the one with GTK
CANVASES = {1: ("DIARCHY-W1", "1920x1200@120", "-1930x-10000"), 2: ("DIARCHY-W2", "2940x1912@120", "-1480x-20000")}
HEADER = struct.Struct(">IBI")


def require_lab() -> None:
    """The tests create outputs, move windows and type: never in the session of a person."""
    if not os.environ.get("DIARCHY_LAB") or "/dl-" not in os.environ.get("XDG_RUNTIME_DIR", ""):
        raise SystemExit("these tests run in a lab only: tests/lab/lab run NAME " + PYTHON + " tests/lab/...")


def render_node() -> str:
    for node in sorted(pathlib.Path("/sys/class/drm").glob("renderD*")):
        if (node / "device/driver").resolve().name != "nvidia":
            return f"/dev/dri/{node.name}"
    raise SystemExit("no render node with a video encoder")


def engine_path() -> str:
    default = pathlib.Path.home() / ".cache/diarchy-win" / os.environ["DIARCHY_LAB"] / "engine"
    return os.environ.get("DIARCHY_ENGINE", str(default))


def eventually(check, timeout: float = 5.0, what: str = "condition"):
    """The first true value of `check`, asked until `timeout` seconds have passed."""
    end = time.monotonic() + timeout
    while True:
        value = check()
        if value:
            return value
        if time.monotonic() > end:
            raise AssertionError(f"not in {timeout} s: {what}")
        time.sleep(0.02)


def hyprctl(*arguments: str) -> str:
    return subprocess.run(["hyprctl", *arguments], capture_output=True, text=True, check=True).stdout


def query(what: str):
    return json.loads(hyprctl("-j", what))


def lua(code: str) -> None:
    reply = hyprctl("eval", code).strip()
    if reply != "ok":
        raise AssertionError(f"hyprctl eval {code!r}: {reply}")


def clients() -> list[dict]:
    return query("clients")


def active_address() -> str:
    return query("activewindow").get("address", "")


def cursor() -> tuple[int, int]:
    position = query("cursorpos")
    return position["x"], position["y"]


def move_cursor(x: int, y: int) -> None:
    lua(f"hl.dispatch(hl.dsp.cursor.move({{ x = {x}, y = {y} }}))")


def focus(address: str) -> None:
    lua(f'hl.dispatch(hl.dsp.focus({{ window = "address:{address}" }}))')


def monitor(name: str) -> dict | None:
    return next((each for each in query("monitors") if each["name"] == name), None)


def canvas(scale: int) -> dict:
    """The canvas of that scale, created when it is not there."""
    name, mode, position = CANVASES[scale]
    if not monitor(name):
        lua(f'hl.monitor({{ output = "{name}", mode = "{mode}", position = "{position}", scale = {scale} }})')
        hyprctl("output", "create", "headless", name)
    return eventually(lambda: monitor(name), what=name)


class Window:
    """A window of tests/lab/window.py, or of another script with the same arguments."""

    def __init__(self, title: str, *options: str, script: str | None = None, trace: bool = False) -> None:
        self.directory = pathlib.Path(tempfile.mkdtemp(prefix="dw-window-"))
        self.log_path, self.trace_path = self.directory / "log", self.directory / "trace"
        environment = dict(os.environ, GDK_BACKEND="wayland")
        if trace:
            environment["WAYLAND_DEBUG"] = "client"
        with open(self.trace_path, "w") as errors:
            self.process = subprocess.Popen(
                [PYTHON, script or str(HERE / "window.py"), str(self.log_path), title, *options],
                env=environment, stdout=errors, stderr=errors)
        client = eventually(lambda: next((c for c in clients() if c["pid"] == self.process.pid and c["mapped"]), None),
                            timeout=10, what=f"window {title}")
        self.address, self.toplevel = client["address"], client["stableId"]
        self.placement: dict = {}

    def client(self) -> dict:
        return next(c for c in clients() if c["address"] == self.address)

    def place(self, scale: int = 1, width: int = 500, height: int = 350) -> dict:
        """Onto the canvas, its bottom right corner 4 pixels from the canvas's, as the agent does."""
        output = canvas(scale)
        window = f'window = "address:{self.address}"'
        lua(f'hl.dispatch(hl.dsp.window.float({{ action = "on", {window} }}))')
        lua(f'hl.dispatch(hl.dsp.window.move({{ workspace = "{output["activeWorkspace"]["id"]}", follow = false, {window} }}))')
        return self.resize(scale, width, height)

    def settled_size(self) -> list[int]:
        def unchanged():
            before = self.client()["size"]
            time.sleep(0.1)
            return before if self.client()["size"] == before else None
        return eventually(unchanged, what="a size that stays")

    def resize(self, scale: int, width: int, height: int) -> dict:
        """As near to `width` x `height` as the application takes; the placement says what it became."""
        output = canvas(scale)
        window = f'window = "address:{self.address}"'
        lua(f"hl.dispatch(hl.dsp.window.resize({{ x = {width}, y = {height}, {window} }}))")
        width, height = self.settled_size()
        x = output["x"] + output["width"] // scale - width - 4
        y = output["y"] + output["height"] // scale - height - 4
        lua(f"hl.dispatch(hl.dsp.window.move({{ x = {x}, y = {y}, {window} }}))")
        eventually(lambda: abs(self.client()["at"][0] - x) <= 1 and abs(self.client()["at"][1] - y) <= 1, what="place")
        x, y = self.client()["at"]
        self.placement = {"address": self.address, "toplevel": self.toplevel, "output": output["name"],
                          "x": x, "y": y, "width": width, "height": height, "scale": scale}
        return self.placement

    def events(self, key: str | None = None) -> list[dict]:
        lines = self.log_path.read_text().split("\n")[:-1] if self.log_path.exists() else []
        events = [json.loads(line) for line in lines]
        return [event for event in events if key is None or key in event]

    def text(self) -> str:
        entered = self.events("text")
        return entered[-1]["text"] if entered else ""

    def trace(self) -> str:
        return self.trace_path.read_text()

    def ready(self) -> None:
        """It has drawn and reported itself: what happens from now on reaches it."""
        eventually(lambda: self.events("frames"), timeout=10, what="the window's first report")

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        eventually(lambda: all(c["address"] != self.address for c in clients()), what="the window is gone")
        shutil.rmtree(self.directory, ignore_errors=True)


class Devices:
    """A minimal Wayland client with a virtual keyboard in the layout `latam` and a virtual pointer: the keyboard and
    mouse of the Host's user, or Lan Mouse's."""

    def __init__(self) -> None:
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.connect(os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ["WAYLAND_DISPLAY"]))
        self.buffer = b""
        self.last_id = 1
        registry = self.new_id()
        self.request(1, 1, struct.pack("=I", registry))
        self.globals: dict = {}
        self.roundtrip(registry)
        seat = self.bind(registry, "wl_seat", 5)
        keyboards = self.bind(registry, "zwp_virtual_keyboard_manager_v1", 1)
        pointers = self.bind(registry, "zwlr_virtual_pointer_manager_v1", 2)
        self.keyboard = self.new_id()
        self.request(keyboards, 0, struct.pack("=II", seat, self.keyboard))
        self.load_keymap()
        self.pointer = self.new_id()
        self.request(pointers, 0, struct.pack("=II", seat, self.pointer))
        self.roundtrip()
        monitor = query("monitors")[0]
        self.extent = monitor["width"], monitor["height"]

    def new_id(self) -> int:
        self.last_id += 1
        return self.last_id

    def request(self, target: int, opcode: int, body: bytes = b"", fds=()) -> None:
        message = struct.pack("=II", target, (8 + len(body)) << 16 | opcode) + body
        ancillary = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", fds))] if fds else []
        self.socket.sendmsg([message], ancillary)

    def roundtrip(self, registry: int = 0) -> None:
        callback = self.new_id()
        self.request(1, 0, struct.pack("=I", callback))
        while True:
            while len(self.buffer) < 8 or len(self.buffer) < struct.unpack_from("=I", self.buffer, 4)[0] >> 16:
                data = self.socket.recv(65536)
                assert data, "the compositor closed the test devices"
                self.buffer += data
            target, word = struct.unpack_from("=II", self.buffer)
            size, opcode = word >> 16, word & 0xFFFF
            body, self.buffer = self.buffer[8:size], self.buffer[size:]
            assert not (target == 1 and opcode == 0), f"protocol error: {body!r}"
            if target == callback:
                return
            if target == registry and opcode == 0:
                name, length = struct.unpack_from("=II", body)
                self.globals[body[8:8 + length - 1].decode()] = name

    def bind(self, registry: int, interface: str, version: int) -> int:
        object_id = self.new_id()
        text = interface.encode() + b"\0"
        padded = text + b"\0" * (-len(text) % 4)
        self.request(registry, 0, struct.pack("=II", self.globals[interface], len(text)) + padded +
                     struct.pack("=II", version, object_id))
        return object_id

    def load_keymap(self) -> None:
        class Names(ctypes.Structure):
            _fields_ = [(name, ctypes.c_char_p) for name in ("rules", "model", "layout", "variant", "options")]

        xkb = ctypes.CDLL("libxkbcommon.so.0")
        for name in ("xkb_context_new", "xkb_keymap_new_from_names", "xkb_keymap_get_as_string", "xkb_state_new"):
            getattr(xkb, name).restype = ctypes.c_void_p
        xkb.xkb_keymap_new_from_names.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int]
        xkb.xkb_keymap_get_as_string.argtypes = [ctypes.c_void_p, ctypes.c_int]
        xkb.xkb_state_new.argtypes = [ctypes.c_void_p]
        xkb.xkb_state_update_key.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int]
        xkb.xkb_state_serialize_mods.argtypes = [ctypes.c_void_p, ctypes.c_int]
        context = xkb.xkb_context_new(0)
        keymap = xkb.xkb_keymap_new_from_names(context, ctypes.byref(Names(layout=b"latam")), 0)
        text = ctypes.string_at(xkb.xkb_keymap_get_as_string(keymap, 1)) + b"\0"
        self.xkb, self.state = xkb, xkb.xkb_state_new(keymap)
        fd = os.memfd_create("keymap")
        os.write(fd, text)
        self.request(self.keyboard, 0, struct.pack("=II", 1, len(text)), [fd])
        os.close(fd)

    @staticmethod
    def now() -> int:
        return int(time.monotonic() * 1000) & 0xFFFFFFFF

    def modifiers(self, depressed=None) -> None:
        values = [self.xkb.xkb_state_serialize_mods(self.state, component) for component in (1, 2, 4)]
        if depressed is not None:
            values[0] = depressed
        self.request(self.keyboard, 2, struct.pack("=IIII", *values, 0))

    def key(self, code: int, pressed: bool) -> None:
        self.request(self.keyboard, 1, struct.pack("=III", self.now(), code, pressed))
        self.xkb.xkb_state_update_key(self.state, code + 8, 1 if pressed else 0)
        self.modifiers()
        self.roundtrip()

    def tap(self, code: int) -> None:
        self.key(code, True)
        self.key(code, False)

    def bare_key(self, code: int, pressed: bool) -> None:
        """A key without a change of the modifiers."""
        self.request(self.keyboard, 1, struct.pack("=III", self.now(), code, pressed))
        self.roundtrip()

    def move(self, x: float, y: float) -> None:
        self.request(self.pointer, 1, struct.pack("=IIIII", self.now(), int(x), int(y), *self.extent))
        self.request(self.pointer, 4)
        self.roundtrip()

    def nudge(self, dx: float, dy: float) -> None:
        """A relative motion, as a mouse or Lan Mouse makes it."""
        self.request(self.pointer, 0, struct.pack("=Iii", self.now(), round(dx * 256), round(dy * 256)))
        self.request(self.pointer, 4)
        self.roundtrip()

    def button(self, code: int, pressed: bool) -> None:
        self.request(self.pointer, 2, struct.pack("=III", self.now(), code, pressed))
        self.request(self.pointer, 4)
        self.roundtrip()

    # Hyprland takes `axis_source` for the last axis named, and each axis request forgets the source: it comes after.
    def notch(self, down: int) -> None:
        self.request(self.pointer, 7, struct.pack("=IIii", self.now(), 0, 15 * 256 * down, down))
        self.request(self.pointer, 5, struct.pack("=I", 0))
        self.request(self.pointer, 4)
        self.roundtrip()

    def finger(self, dx: float, dy: float) -> None:
        for axis, value in ((1, dx), (0, dy)):
            if value:
                self.request(self.pointer, 3, struct.pack("=IIi", self.now(), axis, int(value * 256)))
                self.request(self.pointer, 5, struct.pack("=I", 1))
        self.request(self.pointer, 4)
        self.roundtrip()

    def finger_lifted(self) -> None:
        self.request(self.pointer, 6, struct.pack("=II", self.now(), 0))
        self.request(self.pointer, 5, struct.pack("=I", 1))
        self.request(self.pointer, 4)
        self.roundtrip()

    def release_everything(self) -> None:
        for code in (125, 29, 42, 100, 30, 46, 45):  # Super, Control, Shift, AltGr, A, C, X
            self.key(code, False)
        for code in (272, 273):
            self.button(code, False)

    def close(self) -> None:
        self.socket.close()


class Message:
    def __init__(self, kind: str, stream: int, payload: bytes) -> None:
        self.kind, self.stream, self.payload = kind, stream, payload
        self.at, self.wall = time.monotonic(), time.time()

    def json(self) -> dict:
        return json.loads(self.payload)

    # Fields of a `V`.
    sequence = property(lambda self: struct.unpack_from(">I", self.payload)[0])
    captured_us = property(lambda self: struct.unpack_from(">Q", self.payload, 4)[0])
    size = property(lambda self: struct.unpack_from(">HH", self.payload, 12))
    key = property(lambda self: bool(self.payload[16] & 1))
    data = property(lambda self: self.payload[17:])


class Engine:
    def __init__(self, acknowledge: bool = True, ping: bool = True, environment: dict | None = None) -> None:
        env = dict(os.environ, DIARCHY_RENDER_NODE=render_node(), **(environment or {}))
        self.process = subprocess.Popen([engine_path()], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE)
        self.acknowledge = acknowledge
        self.messages: list[Message] = []
        self.arrived = threading.Condition()
        self.writing = threading.Lock()
        self.errors: list[str] = []
        self.down: set[tuple[int, int]] = set()  # the keys that are down, by stream
        self.threads = [threading.Thread(target=self._read, daemon=True),
                        threading.Thread(target=self._read_errors, daemon=True)]
        self.quiet = threading.Event()
        if ping:
            self.threads.append(threading.Thread(target=self._ping, daemon=True))
        for thread in self.threads:
            thread.start()
        self.streams = 0
        self.wait("H")

    def _read(self) -> None:
        source = self.process.stdout
        while True:
            header = source.read(HEADER.size)
            if len(header) < HEADER.size:
                break
            size, kind, stream = HEADER.unpack(header)
            message = Message(chr(kind), stream, source.read(size))
            if message.kind == "V" and self.acknowledge:
                self.send("A", stream, struct.pack(">I", message.sequence))
            with self.arrived:
                self.messages.append(message)
                self.arrived.notify_all()

    def _read_errors(self) -> None:
        for line in self.process.stderr:
            self.errors.append(line.decode(errors="replace").rstrip())

    def _ping(self) -> None:
        """As the Mac does: every 2 s, and much more often while a key is down."""
        sent = time.monotonic()
        while not self.quiet.wait(0.05):
            if time.monotonic() - sent >= (0.3 if self.down else 2):
                sent = time.monotonic()
                self.send("P", 0, struct.pack(">Q", 1))

    def send(self, kind: str, stream: int = 0, payload: bytes = b"") -> None:
        with self.writing:
            try:
                self.process.stdin.write(HEADER.pack(len(payload), ord(kind), stream) + payload)
                self.process.stdin.flush()
            except (BrokenPipeError, ValueError):
                pass  # it has ended; the test sees that

    def next(self, kind: str, stream: int, timeout: float = 5.0, where=None) -> bytes:
        """The payload of the first such message, which is taken out of the list: the next call gives the one after it."""
        found = self.wait(kind, stream, timeout=timeout, where=None if where is None else lambda m: where(m.payload))
        with self.arrived:
            self.messages.remove(found)
        return found.payload

    def taken(self, stream: int, *kinds: str) -> list[tuple[str, bytes]]:
        """What arrived on the stream until now, of those kinds, in order; taken out of the list."""
        with self.arrived:
            found = [m for m in self.messages if m.stream == stream and m.kind in kinds]
            self.messages = [m for m in self.messages if m not in found]
        return [(m.kind, m.payload) for m in found]

    def mark(self) -> int:
        """The place in the messages from which to wait for what follows."""
        with self.arrived:
            return len(self.messages)

    def received(self, kind: str, stream: int | None = None, since: int = 0) -> list[Message]:
        with self.arrived:
            found = self.messages[since:]
        return [m for m in found if m.kind == kind and (stream is None or m.stream == stream)]

    def wait(self, kind: str, stream: int | None = None, since: int = 0, timeout: float = 5.0, where=None) -> Message:
        end = time.monotonic() + timeout
        with self.arrived:
            while True:
                for message in self.messages[since:]:
                    if message.kind == kind and stream in (None, message.stream) and (where is None or where(message)):
                        return message
                since = len(self.messages)
                if not self.arrived.wait(end - time.monotonic()) and time.monotonic() >= end:
                    raise AssertionError(f"no {kind} on stream {stream} in {timeout} s; stderr: {self.errors[-5:]}")

    def capture(self, placement: dict) -> int:
        self.streams += 1
        self.send("C", self.streams, json.dumps(placement).encode())
        return self.streams

    def geometry(self, stream: int, placement: dict) -> None:
        self.send("G", stream, json.dumps(placement).encode())

    def stop(self, stream: int) -> None:
        self.down = {each for each in self.down if each[0] != stream}
        self.send("X", stream, b'{"reason":"done"}')

    def show(self, stream: int, width: int, height: int, title: str = "A Mac window", terminal: bool = False,
             scale: int = 1) -> None:
        self.send("S", stream, json.dumps({
            "title": title, "app": "Test", "app_id": "test.app", "width": width, "height": height, "scale": scale,
            "terminal": terminal}).encode())

    def video(self, stream: int, sequence: int, unit: bytes, width: int, height: int, key: bool,
              acknowledged: bool = True) -> None:
        head = struct.pack(">IQHHB", sequence, int(time.time() * 1e6), width, height, key)
        self.send("V", stream, head + unit)
        if acknowledged:
            self.next("A", stream, where=lambda payload: struct.unpack(">I", payload)[0] == sequence)

    def key_frame(self, stream: int) -> None:
        self.send("I", stream)

    def pointer(self, stream: int, x: float, y: float) -> None:
        self.send("M", stream, struct.pack(">ii", round(x * 256), round(y * 256)))

    def leave(self, stream: int) -> None:
        self.send("L", stream)

    def button(self, stream: int, pressed: bool, code: int = 272) -> None:
        self.send("B", stream, struct.pack(">HB", code, pressed))

    def wheel(self, stream: int, dx: float = 0, dy: float = 0, steps_x: int = 0, steps_y: int = 0, source: int = 0) -> None:
        self.send("W", stream, struct.pack(">iihhB", round(dx * 256), round(dy * 256), steps_x, steps_y, source))

    def key(self, stream: int, code: int, pressed: bool) -> None:
        (self.down.add if pressed else self.down.discard)((stream, code))
        self.send("K", stream, struct.pack(">HB", code, pressed))

    def tap(self, stream: int, *codes: int) -> None:
        """Press the codes in order and release them in the opposite one."""
        for code in codes:
            self.key(stream, code, True)
        for code in reversed(codes):
            self.key(stream, code, False)

    def locks(self, stream: int, caps: bool = False, num: bool = False) -> None:
        self.send("N", stream, bytes([caps | num << 1]))

    def focus(self, stream: int, has_keyboard: bool) -> None:
        if not has_keyboard:
            self.down = {each for each in self.down if each[0] != stream}
        self.send("F", stream, bytes([has_keyboard]))

    def close_input(self) -> None:
        self.quiet.set()
        with self.writing:
            self.process.stdin.close()

    def close(self) -> int:
        self.quiet.set()
        if self.process.poll() is None:
            self.close_input()
        try:
            status = self.process.wait(10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            status = self.process.wait()
        for thread in self.threads:
            thread.join(3)
        for pipe in (self.process.stdin, self.process.stdout, self.process.stderr):
            if not pipe.closed:
                pipe.close()
        return status


class LabTest(unittest.TestCase):
    """Closes what a test opened, and fails it when the engine said something about memory or ended badly."""

    def engine(self, **options) -> Engine:
        engine = Engine(**options)
        self.addCleanup(self._close, engine)
        return engine

    def window(self, title: str, *options: str, **keywords) -> Window:
        window = Window(title, *options, **keywords)
        self.addCleanup(window.close)
        return window

    def _close(self, engine: Engine) -> None:
        engine.close()
        bad = [line for line in engine.errors if "Sanitizer" in line or "runtime error:" in line]
        self.assertEqual(bad, [], "\n".join(engine.errors[-60:]))
