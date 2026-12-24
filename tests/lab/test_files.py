"""diarchy-files against a real Hyprland in a lab: a fake Mac on `diarchy-files channel`, a GTK window that takes and
gives files, and a virtual pointer for the hand.

Build the program on the host, then run the tests there:
    host/files/build ~/.cache/diarchy-files/NAME/diarchy-files
    tests/lab/lab run NAME /usr/bin/python3 tests/lab/test_files.py
The program is taken from DIARCHY_FILES, or from ~/.cache/diarchy-files/NAME/diarchy-files. `--window` turns this file
into the GTK window.
"""
import json
import os
import pathlib
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.parse import unquote

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))


def window_main() -> None:
    """test_files.py LOG TITLE --window [--slow] [PATH...]: takes dropped files, and gives PATHs to who drags from it.
    With `--slow` it takes a second to say what it gives."""
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("Gdk", "3.0")
    from gi.repository import Gdk, GLib, Gtk

    log_path, title, paths = sys.argv[1], sys.argv[2], [each for each in sys.argv[4:] if each != "--slow"]
    slow = "--slow" in sys.argv
    log = open(log_path, "w", buffering=1)

    def note(**values) -> None:
        log.write(json.dumps(values) + "\n")

    window = Gtk.Window(title=title)
    window.add(Gtk.Label(label=title))
    targets = [Gtk.TargetEntry.new("text/uri-list", 0, 0)]
    window.drag_dest_set(Gtk.DestDefaults.ALL, targets, Gdk.DragAction.COPY)
    window.connect("drag-data-received", lambda w, c, x, y, data, i, t: note(got=data.get_uris()))
    if paths:
        window.drag_source_set(Gdk.ModifierType.BUTTON1_MASK, targets, Gdk.DragAction.COPY)
        uris = [GLib.filename_to_uri(path) for path in paths]
        window.connect("drag-data-get", lambda w, c, data, i, t: (slow and time.sleep(1), data.set_uris(uris)))
        window.connect("drag-begin", lambda w, c: note(begin=True))
    window.connect("draw", lambda *a: note(frames=1))
    window.show_all()
    Gtk.main()


if "--window" in sys.argv:
    window_main()
    sys.exit()

from engine import (PYTHON, Devices, Window, eventually, hyprctl, lua, query, require_lab)  # noqa: E402

PROGRAM = os.environ.get("DIARCHY_FILES", str(
    pathlib.Path.home() / ".cache/diarchy-files" / os.environ.get("DIARCHY_LAB", "") / "diarchy-files"))
HEADER = struct.Struct(">IBI")
BUTTON = 272
EDGE_LEFT, EDGE_RIGHT = 0, 1
DROPPED, CANCELLED, TO_DROP, FAILED = range(4)
AT_EDGE = (1, 540)  # where the pointer is when it has just crossed
EMPTY = (1400, 900)  # no window there
# Where the windows of the tests are: their middles.
TAKER, GIVER = (1100, 450), (350, 450)
LOCKER = """
import signal
import gi
gi.require_version("Gdk", "4.0")
gi.require_version("GLibUnix", "2.0")
gi.require_version("Gtk", "4.0")
gi.require_version("Gtk4SessionLock", "1.0")
from gi.repository import Gdk, GLib, GLibUnix, Gtk, Gtk4SessionLock
Gtk.init()
loop = GLib.MainLoop()
lock = Gtk4SessionLock.Instance.new()
lock.connect("locked", lambda *_: print(flush=True))  # only from here on can it unlock
lock.lock()
monitors = Gdk.Display.get_default().get_monitors()
for number in range(monitors.get_n_items()):
    lock.assign_window_to_monitor(Gtk.Window(), monitors.get_item(number))
def unlock():
    lock.unlock()
    Gdk.Display.get_default().sync()
    loop.quit()
GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, unlock)
loop.run()
"""


def record(number: int, folder: int, name: str, content: bytes | None, modified: int = 1_700_000_000) -> bytes:
    """An entry record; `content` None for a folder."""
    text = name.encode()
    size = 0 if content is None else len(content)
    return struct.pack(">IIBBQqH", number, folder, content is None, 0, size, modified * 10**9, len(text)) + text


def records(payload: bytes) -> list[tuple[int, int, bool, int, str]]:
    found, at = [], 0
    while at < len(payload):
        number, folder, is_folder, _, size, _, length = struct.unpack_from(">IIBBQqH", payload, at)
        found.append((number, folder, bool(is_folder), size, payload[at + 28:at + 28 + length].decode()))
        at += 28 + length
    return found


class Files:
    """What the Mac sends: `tree` maps a name to its content, or to a dict for a folder."""

    def __init__(self, tree: dict) -> None:
        self.items, self.inside, self.content, number = b"", b"", {}, 0
        pending = [(0, name, value) for name, value in tree.items()]
        while pending:
            folder, name, value = pending.pop(0)
            number += 1
            content = None if isinstance(value, dict) else value
            each = record(number, folder, name, content)
            if folder:
                self.inside += each
            else:
                self.items += each
            if content is None:
                pending += [(number, child, below) for child, below in value.items()]
            else:
                self.content[number] = content
        self.count, self.size = number, sum(map(len, self.content.values()))


class Mac:
    """The helper's end of the files channel."""

    def __init__(self) -> None:
        self.process = subprocess.Popen([PROGRAM, "channel"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE)
        self.messages: list[tuple[str, int, bytes, float]] = []
        self.arrived = threading.Condition()
        self.writing = threading.Lock()
        self.reading = threading.Event()
        self.reading.set()
        self.taken: dict[int, int] = {}
        self.files: dict[int, set[int]] = {}  # of a stream, those whose end is still to come
        self.listed: set[int] = set()
        self.complete: set[int] = set()  # what got its last `A`
        self.quiet = threading.Event()
        self.threads = [threading.Thread(target=self._read, daemon=True),
                        threading.Thread(target=self._ping, daemon=True)]
        for thread in self.threads:
            thread.start()
        self.send("H", 0, struct.pack(">H", 1) + b"test")

    def _read(self) -> None:
        while True:
            self.reading.wait()
            header = self.process.stdout.read(HEADER.size)
            if len(header) < HEADER.size:
                break
            size, kind, stream = HEADER.unpack(header)
            payload = self.process.stdout.read(size)
            self._confirm(chr(kind), stream, payload)
            with self.arrived:
                self.messages.append((chr(kind), stream, payload, time.monotonic()))
                self.arrived.notify_all()

    def _confirm(self, kind: str, stream: int, payload: bytes) -> None:
        """As a sink: an `A` for data, and one more when everything is there."""
        if kind in "OE":
            listed = records(payload[1:] if kind == "O" else payload)
            self.files.setdefault(stream, set()).update(each[0] for each in listed if not each[2])
        elif kind == "Y":
            self.listed.add(stream)
        elif kind == "F":
            self.files[stream].discard(struct.unpack_from(">I", payload)[0])
        elif kind == "D":
            self.taken[stream] = self.taken.get(stream, 0) + len(payload) - 12
            self.send("A", stream, struct.pack(">Q", self.taken[stream]))
        if stream in self.listed and not self.files.get(stream) and stream not in self.complete:
            self.complete.add(stream)
            self.send("A", stream, struct.pack(">Q", self.taken.get(stream, 0)))

    def _ping(self) -> None:
        while not self.quiet.wait(2):
            self.send("P", 0, struct.pack(">Q", 1))

    def send(self, kind: str, stream: int = 0, payload: bytes = b"") -> None:
        with self.writing:
            try:
                self.process.stdin.write(HEADER.pack(len(payload), ord(kind), stream) + payload)
                self.process.stdin.flush()
            except (BrokenPipeError, ValueError):
                pass  # it has ended; the test sees that

    def settings(self, edge: int = EDGE_LEFT, carry: bool = True) -> None:
        self.send("K", 0, bytes([edge, carry]))

    def hand(self, down: bool) -> None:
        self.send("B", 0, bytes([down]))

    def offer(self, stream: int, files: Files, mode: int = 0) -> None:
        self.send("O", stream, bytes([mode]) + files.items)

    def listing(self, stream: int, files: Files) -> None:
        if files.inside:
            self.send("E", stream, files.inside)
        self.send("Y", stream, struct.pack(">IQI", files.count, files.size, 0))

    def data(self, stream: int, files: Files, start: int = 0, end: int | None = None) -> None:
        """The bytes of all files, or of the part from `start` to `end` of them taken together."""
        at_all = 0
        for number, content in files.content.items():
            for at in range(0, max(len(content), 1), 1 << 16):
                piece = content[at:at + (1 << 16)]
                if start <= at_all and (end is None or at_all < end):
                    if piece:
                        self.send("D", stream, struct.pack(">IQ", number, at) + piece)
                    if at + len(piece) >= len(content):
                        self.send("F", stream, struct.pack(">IB", number, 1))
                at_all += len(piece)

    def give(self, stream: int, files: Files, mode: int = 0) -> None:
        """Everything of a transfer at once."""
        self.offer(stream, files, mode)
        self.listing(stream, files)
        self.data(stream, files)

    def received(self, kind: str, stream: int | None = None) -> list[tuple[str, int, bytes, float]]:
        with self.arrived:
            return [m for m in self.messages if m[0] == kind and stream in (None, m[1])]

    def wait(self, kind: str, stream: int | None = None, timeout: float = 5.0) -> tuple[str, int, bytes, float]:
        end = time.monotonic() + timeout
        with self.arrived:
            while True:
                found = [m for m in self.messages if m[0] == kind and stream in (None, m[1])]
                if found:
                    return found[0]
                if not self.arrived.wait(end - time.monotonic()) and time.monotonic() >= end:
                    seen = [(m[0], m[1], m[2][:40]) for m in self.messages if m[0] not in "Pp"]
                    raise AssertionError(f"no {kind} on stream {stream} in {timeout} s; got {seen}")

    def result(self, stream: int, timeout: float = 5.0) -> tuple[int, str]:
        payload = self.wait("R", stream, timeout)[2]
        return payload[0], payload[1:].decode()

    def content(self, stream: int) -> dict[str, bytes]:
        """The files that arrived on a stream, by name, once each has its `F`."""
        items = records(self.wait("O", stream)[2][1:])
        files = [item for item in items if not item[2]]
        eventually(lambda: len(self.received("F", stream)) == len(files), what="every file's end")
        found = {}
        for number, _, _, _, name in files:
            pieces = [m[2] for m in self.received("D", stream) if struct.unpack_from(">I", m[2])[0] == number]
            found[name] = b"".join(piece[12:] for piece in pieces)
        return found

    def cut(self) -> None:
        self.quiet.set()
        self.reading.set()
        with self.writing:
            try:
                self.process.stdin.close()
            except BrokenPipeError:
                pass

    def close(self) -> None:
        self.cut()
        try:
            self.process.wait(5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        for thread in self.threads:
            thread.join(3)
        self.process.stdout.close()
        self.process.stderr.close()


class Service:
    """diarchy-files daemon with a home of its own, and what it would have told the user."""

    def __init__(self) -> None:
        self.home = pathlib.Path(tempfile.mkdtemp(prefix="df-home-"))
        (self.home / "bin").mkdir()
        self.notices = self.home / "notices"
        fake = self.home / "bin/notify-send"
        fake.write_text(f"#!/bin/sh\nshift 4\nprintf '%s\\n' \"$*\" >>'{self.notices}'\n")
        fake.chmod(0o755)
        self.errors = self.home / "errors"
        environment = dict(os.environ, HOME=str(self.home), PATH=f"{self.home / 'bin'}:{os.environ['PATH']}")
        environment.pop("XDG_CACHE_HOME", None)
        self.socket = pathlib.Path(os.environ["XDG_RUNTIME_DIR"]) / "diarchy/files.sock"
        self.socket.unlink(missing_ok=True)
        with open(self.errors, "w") as errors:
            self.process = subprocess.Popen([PROGRAM, "daemon"], env=environment, stderr=errors)
        eventually(lambda: self.socket.exists() or self.process.poll() is not None, what="the service")
        if self.process.poll() is not None:
            said = self.errors.read_text()
            shutil.rmtree(self.home, ignore_errors=True)
            raise AssertionError(f"the service did not start: {said}")

    def told(self) -> str:
        return self.notices.read_text() if self.notices.exists() else ""

    def mounted(self) -> list[str]:
        """Every file that the mount holds."""
        root = self.home / ".cache/diarchy/files"
        return sorted(str(path.relative_to(root)) for path in root.rglob("*") if path.is_file())

    def dropped(self) -> pathlib.Path:
        return self.home / "Drop/from-mac"

    def close(self) -> int:
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
        try:
            status = self.process.wait(10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            status = self.process.wait()
        subprocess.run(["fusermount3", "-uz", str(self.home / ".cache/diarchy/files")], capture_output=True)
        return status


def path_of(uri: str) -> pathlib.Path:
    assert uri.startswith("file://"), uri
    return pathlib.Path(unquote(uri[len("file://"):]))


class FilesTest(unittest.TestCase):
    def setUp(self) -> None:
        # The pointer starts away from every window.
        self.devices = Devices()
        self.addCleanup(self.devices.close)
        self.addCleanup(self.devices.button, BUTTON, False)
        self.at = EMPTY
        self.devices.move(*EMPTY)
        self.service = Service()
        self.addCleanup(self.finish)

    def finish(self) -> None:
        status = self.service.close()
        errors = self.service.errors.read_text()
        shutil.rmtree(self.service.home, ignore_errors=True)
        self.assertNotIn("Sanitizer", errors)
        self.assertNotIn("runtime error:", errors)
        self.assertEqual(status, 0, errors)

    def mac(self, edge: int = EDGE_LEFT, carry: bool = True) -> Mac:
        mac = Mac()
        self.addCleanup(mac.close)
        mac.wait("H")
        mac.settings(edge, carry)
        return mac

    def window(self, title: str, middle: tuple, *give: pathlib.Path | str) -> Window:
        window = Window(title, "--window", *map(str, give), script=__file__)
        self.addCleanup(window.close)
        target = f'window = "address:{window.address}"'
        lua(f'hl.dispatch(hl.dsp.window.float({{ action = "on", {target} }}))')
        lua(f"hl.dispatch(hl.dsp.window.resize({{ x = 400, y = 300, {target} }}))")
        lua(f"hl.dispatch(hl.dsp.window.move({{ x = {middle[0] - 200}, y = {middle[1] - 150}, {target} }}))")
        window.ready()
        time.sleep(0.2)
        return window

    def originals(self, **files: bytes) -> list[pathlib.Path]:
        folder = self.service.home / "originals"
        folder.mkdir(exist_ok=True)
        paths = []
        for name, content in files.items():
            paths.append(folder / name)
            paths[-1].write_bytes(content)
        return paths

    def move(self, x: int, y: int, steps: int = 8) -> None:
        """As a hand does: through the places in between."""
        start = self.at
        for step in range(1, steps + 1):
            self.devices.move(start[0] + (x - start[0]) * step / steps, start[1] + (y - start[1]) * step / steps)
            time.sleep(0.02)
        self.at = (x, y)
        time.sleep(0.15)

    def release(self) -> None:
        self.devices.button(BUTTON, False)
        time.sleep(0.1)

    def edges(self) -> list[tuple[int, int, int, int]]:
        """The places of the surfaces on the edge."""
        found = []
        for output in query("layers").values():
            for level in output["levels"].values():
                found += [(each["x"], each["y"], each["w"], each["h"]) for each in level
                          if each["namespace"] == "diarchy-files"]
        return found

    def carry(self, mac: Mac, stream: int, files: Files, data: bool = True) -> None:
        """A drag of the Mac's arrives: the hand has crossed and holds the button on the Host."""
        self.devices.move(*AT_EDGE)
        self.at = AT_EDGE
        mac.hand(True)
        mac.offer(stream, files)
        mac.listing(stream, files)
        if data:
            mac.data(stream, files)
        time.sleep(0.3)

    def drag_out(self, mac: Mac, to: tuple = (0, 540)) -> None:
        """The hand takes what the giving window has and drags it to the edge."""
        self.move(*GIVER)
        self.devices.button(BUTTON, True)
        mac.hand(True)
        time.sleep(0.2)
        self.move(*to, steps=16)

    def dropped_on(self, window: Window) -> list[str]:
        return eventually(lambda: window.events("got"), what="the drop")[-1]["got"]

    # ------------------------------------------------------------ Mac to Host

    def test_a_carry_is_dropped_into_a_window(self) -> None:
        mac, taker = self.mac(), self.window("taker", TAKER)
        files = Files({"né #1.txt": b"twelve bytes", "-d": {"in side %": b"x" * 200_000, "empty": {}}, "none": b""})
        self.devices.move(*AT_EDGE)
        self.at = AT_EDGE
        mac.hand(True)
        mac.offer(1, files)
        red = bytes([0, 0, 255, 255]) * (64 * 64)
        mac.send("I", 1, struct.pack(">HHB", 64, 64, 1) + red)
        mac.listing(1, files)
        mac.data(1, files)
        time.sleep(0.3)
        self.move(*TAKER)
        # The picture hangs on the pointer, its middle there.
        shot = subprocess.run(["grim", "-g", f"{TAKER[0] + 20},{TAKER[1] + 20} 1x1", "-t", "ppm", "-"],
                              capture_output=True, check=True).stdout
        self.assertEqual(shot[-3:], bytes([255, 0, 0]))
        self.release()
        mac.hand(False)
        self.assertEqual(mac.result(1)[0], DROPPED)
        paths = {path.name: path for path in map(path_of, self.dropped_on(taker))}
        self.assertEqual(sorted(paths), ["-d", "none", "né #1.txt"])
        self.assertEqual(paths["né #1.txt"].read_bytes(), b"twelve bytes")
        self.assertEqual(paths["none"].read_bytes(), b"")
        self.assertEqual((paths["-d"] / "in side %").read_bytes(), b"x" * 200_000)
        self.assertEqual(list((paths["-d"] / "empty").iterdir()), [])
        eventually(lambda: mac.received("A", 1) and struct.unpack(">Q", mac.received("A", 1)[-1][2])[0] == files.size,
                   what="all of it confirmed")
        time.sleep(0.6)
        self.assertEqual(len(mac.received("R", 1)), 1)
        self.assertEqual(self.service.told(), "")

    def test_the_end_of_a_transfer_is_confirmed(self) -> None:
        mac = self.mac(carry=False)
        confirmed = lambda stream: [struct.unpack(">Q", m[2])[0] for m in mac.received("A", stream)]
        # Nothing to count, and exactly the 256 KiB at which it confirms anyway: the end is confirmed all the same.
        mac.give(1, Files({"empty": b"", "folder": {}}), mode=1)
        eventually(lambda: confirmed(1) == [0], what="the end of 0 bytes")
        mac.give(3, Files({"full": bytes(256 << 10)}), mode=1)
        eventually(lambda: confirmed(3) == [256 << 10] * 2, what="the mark and the end")

    def test_nothing_takes_it_and_nothing_stays(self) -> None:
        mac = self.mac()
        self.carry(mac, 1, Files({"a": b"abc"}))
        self.move(*EMPTY)
        time.sleep(1)  # sooner, it counts as let go at the edge
        self.release()
        mac.hand(False)
        self.assertEqual(mac.result(1)[0], CANCELLED)
        eventually(lambda: self.service.mounted() == [], what="nothing in the mount")
        self.assertFalse(self.service.dropped().exists() and list(self.service.dropped().iterdir()))

    def test_let_go_before_the_offer_goes_to_drop(self) -> None:
        mac, taker = self.mac(), self.window("taker", TAKER)
        self.devices.move(*AT_EDGE)
        self.at = AT_EDGE
        mac.hand(True)
        mac.hand(False)
        mac.give(1, Files({"a.txt": b"abc", "folder": {"b": b"defg"}}))
        self.assertEqual(mac.result(1)[0], TO_DROP)
        eventually(lambda: (self.service.dropped() / "folder/b").exists(), what="the files in Drop")
        self.assertEqual((self.service.dropped() / "a.txt").read_bytes(), b"abc")
        eventually(lambda: "2 items from the Mac are in Drop/from-mac." in self.service.told(), what="the notice")
        # No drag hangs on the pointer.
        self.move(*TAKER)
        self.release()
        time.sleep(0.3)
        self.assertEqual(taker.events("got"), [])

    def test_let_go_just_after_the_offer_goes_to_drop(self) -> None:
        for release_arrives, held in ((True, 0.02), (False, 0.02), (True, 0.6)):
            with self.subTest(release_arrives=release_arrives, held=held):
                mac = self.mac()
                self.devices.move(*AT_EDGE)
                self.at = AT_EDGE
                mac.hand(True)
                name = f"late-{release_arrives}-{held}"
                mac.give(1, Files({name: b"abc"}))
                time.sleep(held)
                if release_arrives:
                    self.devices.button(BUTTON, False)
                mac.hand(False)
                self.assertEqual(mac.result(1)[0], TO_DROP)
                eventually(lambda: (self.service.dropped() / name).exists(), what="the file in Drop")
                time.sleep(0.5)
                self.assertEqual(len(mac.received("R", 1)), 1)

    def test_a_drag_that_is_never_released_ends(self) -> None:
        mac, taker = self.mac(), self.window("taker", TAKER)
        self.carry(mac, 1, Files({"a": b"abc"}))
        self.move(*EMPTY)
        time.sleep(1)
        self.assertEqual(mac.received("R"), [])
        sent = time.monotonic()
        mac.hand(False)
        self.assertEqual(mac.result(1)[0], CANCELLED)
        self.assertTrue(0.35 <= mac.wait("R", 1)[3] - sent < 1.5, mac.wait("R", 1)[3] - sent)
        self.move(*TAKER)
        self.release()
        time.sleep(0.3)
        self.assertEqual(taker.events("got"), [])

    def test_two_drags_one_after_the_other_both_arrive(self) -> None:
        mac, taker = self.mac(), self.window("taker", TAKER)
        first = Files({"first": os.urandom(1 << 20)})
        second = Files({"second": b"2nd"})
        self.carry(mac, 1, first, data=False)
        mac.data(1, first, end=1 << 19)
        self.move(*TAKER)
        self.release()
        mac.hand(False)
        self.assertEqual(mac.result(1)[0], DROPPED)
        one = path_of(self.dropped_on(taker)[0])
        self.move(*EMPTY)
        self.carry(mac, 3, second)
        self.move(*TAKER)
        self.release()
        mac.hand(False)
        self.assertEqual(mac.result(3)[0], DROPPED)
        eventually(lambda: len(taker.events("got")) == 2, what="the second drop")
        two = path_of(taker.events("got")[1]["got"][0])
        mac.data(1, first, start=1 << 19)
        eventually(lambda: mac.received("A", 1)
                   and struct.unpack(">Q", mac.received("A", 1)[-1][2])[0] == first.size, what="the first, whole")
        self.assertEqual(one.read_bytes(), first.content[1])
        self.assertEqual(two.read_bytes(), b"2nd")

    def test_a_locked_host_takes_no_carry(self) -> None:
        mac = self.mac()
        locker = subprocess.Popen([PYTHON, "-c", LOCKER], env=dict(os.environ, LD_PRELOAD="libgtk4-layer-shell.so"),
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

        def unlock() -> None:
            locker.terminate()
            locker.wait(5)
            locker.stdout.close()
            eventually(lambda: not query("locked")["locked"], what="unlocked")

        self.addCleanup(unlock)
        locker.stdout.readline()
        eventually(lambda: query("locked")["locked"], what="locked")
        mac.hand(True)
        mac.give(1, Files({"a": b"abc"}))
        self.assertEqual(mac.result(1), (FAILED, "Unlock the host first"))
        self.assertEqual(self.service.mounted(), [])

    # ------------------------------------------------------------ Host to Mac

    def test_a_drag_of_the_host_goes_to_the_mac(self) -> None:
        a, b = self.originals(**{"año.txt": b"abc" * 100_000, "b": b""})
        mac = self.mac()
        giver = self.window("giver", GIVER, a, b)
        self.drag_out(mac)
        self.assertEqual(giver.events("begin"), [{"begin": True}])
        offer = mac.wait("O", 2)[2]
        self.assertEqual(offer[0], 0)
        self.assertEqual(mac.content(2), {"año.txt": b"abc" * 100_000, "b": b""})
        self.assertEqual(mac.received("T"), [])
        # The Mac lets go: Lan Mouse hands that on, and the drag ends on the edge.
        self.release()
        mac.wait("T", 2)
        eventually(lambda: self.edges() == [], what="the edge out of the way")
        mac.send("R", 2, bytes([DROPPED]))
        self.assertEqual(mac.received("X"), [])
        self.assertEqual(a.read_bytes(), b"abc" * 100_000)

    def test_let_go_before_the_list_is_there(self) -> None:
        a, = self.originals(a=b"abc")
        mac = self.mac()
        self.window("giver", GIVER, "--slow", a)
        self.drag_out(mac)
        self.release()
        self.assertEqual(mac.received("O"), [])
        mac.wait("T", 2)
        self.assertEqual(mac.content(2), {"a": b"abc"})

    def test_a_drag_with_nothing_to_send_is_refused(self) -> None:
        link = self.service.home / "link"
        link.symlink_to("nowhere")
        mac = self.mac()
        self.window("giver", GIVER, link)
        self.drag_out(mac)
        eventually(lambda: "Not sent to the Mac" in self.service.told(), what="the notice")
        self.devices.move(1, 600)
        time.sleep(0.2)
        self.release()
        self.assertEqual(mac.received("O") + mac.received("T"), [])
        self.assertEqual(self.service.told().count("Not sent"), 1)

    def test_a_drag_that_leaves_the_edge_is_stopped(self) -> None:
        a, = self.originals(a=b"abc")
        mac = self.mac()
        self.window("giver", GIVER, a)
        self.drag_out(mac)
        mac.wait("O", 2)
        self.move(300, 700)
        mac.wait("X", 2)
        self.release()
        time.sleep(0.3)
        self.assertEqual(mac.received("T"), [])

    def test_a_small_file_has_arrived_and_can_still_come_back(self) -> None:
        a, = self.originals(a=b"abc")
        mac, taker = self.mac(), self.window("taker", TAKER)
        self.window("giver", GIVER, a)
        self.drag_out(mac)
        eventually(lambda: 2 in mac.complete, what="all of it on the Mac, long before the drop")
        time.sleep(0.2)
        self.release()
        mac.wait("T", 2)
        mac.send("V", 2)
        time.sleep(0.3)
        # It begins on the edge and does not count as coming there again.
        self.devices.move(1, 541)
        self.devices.move(0, 539)
        time.sleep(0.3)
        self.assertEqual(len(mac.received("O")), 1)
        self.at = (0, 539)
        self.move(*TAKER, steps=16)
        self.release()
        self.assertEqual(path_of(self.dropped_on(taker)[0]), a)

    def test_a_dropped_transfer_is_over_once_all_of_it_arrived(self) -> None:
        for answer_first in (True, False):
            with self.subTest(answer_first=answer_first):
                a, = self.originals(a=os.urandom(1 << 20))
                mac = self.mac()
                taker, giver = self.window("taker", TAKER), self.window("giver", GIVER, a)
                if answer_first:
                    mac.reading.clear()  # nothing is confirmed yet when the answer goes out
                self.drag_out(mac)
                if not answer_first:
                    eventually(lambda: 2 in mac.complete, what="all of it on the Mac")
                self.release()
                mac.send("R", 2, bytes([DROPPED]))
                mac.reading.set()
                eventually(lambda: 2 in mac.complete, what="all of it on the Mac")
                time.sleep(0.3)
                # It is forgotten: there is nothing left to give back.
                mac.send("V", 2)
                time.sleep(0.3)
                self.move(*TAKER)
                self.release()
                time.sleep(0.3)
                self.assertEqual(taker.events("got"), [])
                mac.close()
                taker.close()
                giver.close()
                self.move(*EMPTY)
                self.assertEqual(self.service.told(), "")

    def test_a_cut_channel_is_news_only_for_what_had_not_arrived(self) -> None:
        for arrived in (True, False):
            with self.subTest(arrived=arrived):
                a, = self.originals(a=os.urandom(8 << 20))
                mac = self.mac()
                giver = self.window("giver", GIVER, a)
                if not arrived:
                    mac.reading.clear()
                self.drag_out(mac)
                if arrived:
                    eventually(lambda: 2 in mac.complete, timeout=20, what="all of it on the Mac")
                    time.sleep(0.2)
                else:
                    time.sleep(0.5)
                mac.cut()
                eventually(lambda: self.edges() == [], what="the channel over")
                self.release()
                time.sleep(0.5)
                self.assertEqual("on their way" in self.service.told(), not arrived, self.service.told())
                giver.close()
                self.move(*EMPTY)

    def test_files_that_came_back_cross_again(self) -> None:
        a, = self.originals(a=b"abc")
        mac = self.mac()
        self.window("giver", GIVER, a)
        self.drag_out(mac)
        mac.wait("O", 2)
        self.release()
        mac.wait("T", 2)
        mac.send("V", 2)
        time.sleep(0.3)
        self.move(300, 800)
        self.move(0, 540)
        self.assertEqual(mac.content(4), {"a": b"abc"})
        self.release()
        mac.wait("T", 4)

    def test_without_kvm_the_middle_of_the_edge_takes_files_for_drop(self) -> None:
        a, = self.originals(a=b"abc")
        mac = self.mac(carry=False)
        self.window("giver", GIVER, a)
        eventually(lambda: self.edges() == [(0, 420, 2, 240)], what="the middle of the left edge")
        for place in ((0, 100), (0, 1000)):
            self.move(*GIVER)
            self.devices.button(BUTTON, True)
            self.move(*place)
            self.release()
        self.move(*GIVER)
        self.devices.button(BUTTON, True)
        self.move(0, 540)
        self.move(300, 800)  # over it and away again
        self.release()
        time.sleep(0.3)
        self.assertEqual(mac.received("O"), [])
        self.move(*GIVER)
        self.devices.button(BUTTON, True)
        self.move(0, 540)
        self.assertEqual(mac.received("O"), [])
        self.release()
        self.assertEqual(mac.wait("O", 2)[2][0], 1)
        self.assertEqual(mac.content(2), {"a": b"abc"})
        self.assertEqual(mac.received("T"), [])

    # ------------------------------------------------------------ the edge

    def test_the_edge_is_there_only_while_the_hand_holds(self) -> None:
        mac = self.mac()
        time.sleep(0.3)
        self.assertEqual(self.edges(), [])
        mac.hand(True)
        eventually(lambda: self.edges() == [(0, 0, 2, 1080)], what="the left edge")
        mac.hand(False)
        eventually(lambda: self.edges() == [], what="no edge")
        mac.settings(EDGE_RIGHT)
        mac.hand(True)
        eventually(lambda: self.edges() == [(1918, 0, 2, 1080)], what="the right edge")
        mac.close()
        eventually(lambda: self.edges() == [], what="no edge without a Mac")

    def test_a_carry_comes_back_only_after_it_has_left_the_edge(self) -> None:
        mac, taker = self.mac(), self.window("taker", TAKER)
        self.carry(mac, 1, Files({"a": b"abc"}))
        # It began on the edge, and the hand stirs there.
        for x, y in ((0, 541), (1, 560), (0, 500), (1, 540)):
            self.devices.move(x, y)
            time.sleep(0.05)
        time.sleep(0.4)
        self.assertEqual(mac.received("V"), [])
        self.move(400, 540)
        self.assertEqual(mac.received("V"), [])
        self.move(*AT_EDGE)
        mac.wait("V", 1)
        eventually(lambda: self.edges() == [], what="the edge out of the way")
        eventually(lambda: self.service.mounted() == [], what="the copy thrown away")
        self.move(*TAKER)
        self.release()
        mac.hand(False)
        time.sleep(0.6)
        self.assertEqual(taker.events("got"), [])
        self.assertEqual(mac.received("R"), [])

    # ------------------------------------------------------------ the channel

    def test_a_cut_channel_ends_what_is_not_complete(self) -> None:
        for dropped in (True, False):
            with self.subTest(dropped=dropped):
                mac = self.mac()
                taker = self.window("taker", TAKER)
                files = Files({"big": bytes(1 << 20)})
                kept = self.service.mounted()
                self.carry(mac, 1, files, data=False)
                mac.data(1, files, end=1 << 19)
                if dropped:
                    self.move(*TAKER)
                    self.release()
                    mac.hand(False)
                    self.assertEqual(mac.result(1)[0], DROPPED)
                before = self.service.told().count("The connection to the Mac was lost")
                mac.cut()
                eventually(lambda: self.service.told().count("The connection to the Mac was lost") == before + 1,
                           what="the notice")
                eventually(lambda: self.edges() == [], what="no edge")
                if not dropped:
                    # The drag ended with the channel.
                    eventually(lambda: self.service.mounted() == kept, what="nothing new in the mount")
                    self.move(*TAKER)
                    self.release()
                    time.sleep(0.3)
                    self.assertEqual(taker.events("got"), [])
                taker.close()
                self.move(*EMPTY)

    def test_a_second_channel_ends_the_first(self) -> None:
        first = self.mac()
        second = self.mac()
        eventually(lambda: first.process.poll() == 0, what="the first one's end")
        second.hand(True)
        eventually(lambda: self.edges() != [], what="the second one is heard")

    def test_the_socket_is_only_for_the_user(self) -> None:
        self.assertEqual(self.service.socket.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.service.socket.parent.stat().st_mode & 0o777, 0o700)
        self.service.close()
        ended = subprocess.run([PROGRAM, "channel"], capture_output=True, text=True, timeout=5)
        self.assertEqual((ended.returncode, ended.stderr), (69, "The file service is not running on the host.\n"))

    def test_messages_overtake_data_and_the_end_of_a_file_does_not(self) -> None:
        content = os.urandom(8 << 20)
        a, = self.originals(big=content)
        mac = self.mac()
        self.window("giver", GIVER, a)
        mac.reading.clear()
        self.drag_out(mac)
        time.sleep(3.5)  # a `P` of the service falls in here, long after the data was queued
        mac.reading.set()
        mac.wait("F", 2, timeout=20)
        # What had arrived when the end of the file did: all of it.
        self.assertEqual(mac.content(2), {"big": content})
        kinds = [m[0] for m in mac.messages]
        kinds = kinds[kinds.index("O"):]
        self.assertLess(kinds.index("P"), len(kinds) - 1 - kinds[::-1].index("D"), "a `P` waited behind the data")
        self.release()

    def test_a_stop_throws_away_the_data_that_waits(self) -> None:
        a, = self.originals(big=os.urandom(8 << 20))
        mac = self.mac()
        self.window("giver", GIVER, a)
        mac.reading.clear()
        self.drag_out(mac)
        time.sleep(0.5)
        mac.settings(carry=False)  # ends what hangs on the edge with an `X`
        time.sleep(0.5)
        mac.reading.set()
        mac.wait("X", 2, timeout=10)
        time.sleep(0.5)
        kinds = [m[0] for m in mac.messages if m[1] == 2]
        self.assertEqual([kind for kind in kinds[kinds.index("X"):] if kind in "DF"], [])
        self.assertLess(sum(len(m[2]) - 12 for m in mac.received("D", 2)), 8 << 20)
        self.release()

    def test_a_carry_ends_when_kvm_is_switched_off_or_the_mac_stops_it(self) -> None:
        for by in ("kvm", "stop"):
            with self.subTest(by=by):
                mac = self.mac()
                taker = self.window("taker", TAKER)
                self.carry(mac, 1, Files({"a": b"abc"}))
                self.move(*EMPTY)
                if by == "kvm":
                    mac.settings(carry=False)
                    self.assertEqual(mac.result(1)[0], CANCELLED)
                else:
                    mac.send("X", 1, b"The pointer did not cross")
                eventually(lambda: self.service.mounted() == [], what="nothing in the mount")
                self.move(*TAKER)
                self.release()
                mac.hand(False)
                time.sleep(0.6)
                self.assertEqual(taker.events("got"), [])
                self.assertEqual(len(mac.received("R")), 1 if by == "kvm" else 0)
                self.assertEqual(self.service.told(), "")
                taker.close()
                self.move(*EMPTY)

    def test_a_file_that_the_mac_could_not_read_fails_the_transfer(self) -> None:
        mac = self.mac()
        files = Files({"a": b"abc"})
        self.carry(mac, 1, files, data=False)
        mac.send("F", 1, struct.pack(">IB", 1, 0))
        self.assertEqual(mac.result(1)[0], FAILED)
        eventually(lambda: "The files from the Mac did not arrive" in self.service.told(), what="the notice")
        eventually(lambda: self.service.mounted() == [], what="nothing in the mount")

if __name__ == "__main__":
    require_lab()
    hyprctl("eval", 'hl.config({ cursor = { no_warps = true } })')
    unittest.main(verbosity=2)
