"""The engine's viewer (`S` streams) in a lab: what it shows, and what goes back to the Mac.

Run it in a lab that has Omarchy's parts, with the engine built next to `tests/`:

    host/window-engine/build ~/.cache/diarchy-win/NAME/engine
    tests/lab/lab up NAME omarchy
    tests/lab/lab run NAME python3 tests/lab/test_viewer.py

It needs ffmpeg with libx265, grim and libxkbcommon. Its keyboard and pointer are virtual devices of the lab's Hyprland.
"""
import json
import os
import struct
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from engine import Devices, Engine, LabTest, eventually, focus, lua, query, require_lab

CLASS = "diarchy-mac-window"

KEY_Q, KEY_A, KEY_X, KEY_C = 16, 30, 45, 46
KEY_LEFTCTRL, KEY_LEFTSHIFT, KEY_CAPSLOCK, KEY_RIGHTALT, KEY_LEFTMETA = 29, 42, 58, 100, 125
BTN_LEFT, BTN_RIGHT = 272, 273

RED, GREEN, BLUE, WHITE = (200, 40, 40), (40, 180, 60), (40, 60, 200), (230, 230, 230)
YELLOW, CYAN, MAGENTA, GREY = (220, 210, 40), (40, 200, 210), (200, 40, 200), (100, 100, 100)
FIRST, SECOND, THIRD = (RED, GREEN, BLUE, WHITE), (YELLOW, CYAN, MAGENTA, GREY), (BLUE, RED, WHITE, GREEN)


# ---------------------------------------------------------------- pictures

def encode(width: int, height: int, colors, work: Path, count: int = 1) -> list:
    """Access units of HEVC in Annex B form, as the Mac makes them: BT.709 limited, no reordering, the first one a key
    frame. Each picture shows `colors` in its four quadrants."""
    half_w, half_h = width // 2, height // 2
    top = bytes(colors[0]) * half_w + bytes(colors[1]) * (width - half_w)
    bottom = bytes(colors[2]) * half_w + bytes(colors[3]) * (width - half_w)
    frame = top * half_h + bottom * (height - half_h)
    path = work / "pictures.h265"
    subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s",
         f"{width}x{height}", "-r", "60", "-i", "-", "-vf", "scale=out_color_matrix=bt709:out_range=limited,format=yuv420p",
         "-c:v", "libx265", "-x265-params", "bframes=0:keyint=1000:repeat-headers=1:log-level=error", "-f", "hevc",
         str(path)],
        input=frame * count, check=True)
    packets = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "packet=pos,size", "-of", "csv=p=0", str(path)],
        capture_output=True, text=True, check=True).stdout.split()
    stream = path.read_bytes()
    units = []
    for line in packets:
        size, position = (int(field) for field in line.split(",")[:2])
        units.append(stream[position:position + size])
    assert len(units) == count
    return units


# ---------------------------------------------------------------- what comes back


def point(payload: bytes) -> tuple:
    x, y = struct.unpack(">ii", payload)
    return x / 256, y / 256


def wheel(payload: bytes) -> tuple:
    dx, dy, steps_x, steps_y, source = struct.unpack(">iihhB", payload)
    return dx / 256, dy / 256, steps_x, steps_y, source


def key(payload: bytes) -> tuple:
    return struct.unpack(">HB", payload)


# ---------------------------------------------------------------- Hyprland and the screen


def viewers() -> list:
    return [client for client in query("clients") if client["class"] == CLASS]


def window_titled(title: str):
    return next((client for client in viewers() if client["title"] == title), None)


class Screen:
    def __init__(self, cursor: bool = False) -> None:
        data = subprocess.run(["grim", *(["-c"] if cursor else []), "-t", "ppm", "-"], capture_output=True, check=True).stdout
        _, size, _, self.pixels = data.split(b"\n", 3)
        self.width, self.height = (int(field) for field in size.split())

    def at(self, x: float, y: float) -> tuple:
        start = (int(y) * self.width + int(x)) * 3
        return tuple(self.pixels[start:start + 3])


def near(color: tuple, expected: tuple, tolerance: int = 8) -> bool:
    return all(abs(a - b) <= tolerance for a, b in zip(color, expected))


def picture_rect(client: dict, width: int, height: int) -> tuple:
    """Where a picture of that size is, in the logical pixels of the screen: kept in proportion, in the window's middle."""
    window_w, window_h = client["size"]
    fit = min(window_w / width, window_h / height)
    shown_w, shown_h = round(width * fit), round(height * fit)
    return (client["at"][0] + (window_w - shown_w) // 2, client["at"][1] + (window_h - shown_h) // 2, shown_w, shown_h)


def quadrants_shown(client: dict, width: int, height: int, colors, scale: float = 1) -> bool:
    x, y, w, h = (value * scale for value in picture_rect(client, width, height))
    screen = Screen()
    centers = [(x + w * fx, y + h * fy) for fx, fy in ((0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75))]
    return all(near(screen.at(*center), color) for center, color in zip(centers, colors))


class ViewerTest(LabTest):
    @classmethod
    def setUpClass(cls) -> None:
        if "DIARCHY_LAB" not in os.environ:
            raise unittest.SkipTest("runs in a lab: tests/lab/lab run NAME ...")
        cls.work = tempfile.TemporaryDirectory()
        work = Path(cls.work.name)
        cls.first = encode(800, 600, FIRST, work, count=3)
        cls.second = encode(800, 600, SECOND, work, count=2)
        cls.third = encode(800, 600, THIRD, work)
        cls.tall = encode(500, 700, SECOND, work)
        cls.small = encode(400, 300, FIRST, work)
        cls.devices = Devices()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.devices.close()
        cls.work.cleanup()

    def setUp(self) -> None:
        engine = Engine()
        self.addCleanup(self._close, engine)
        self.engine = engine
        self.addCleanup(self.devices.release_everything)

    def lua_until_reload(self, code: str) -> None:
        lua(code)
        self.addCleanup(subprocess.run, ["hyprctl", "reload"], capture_output=True, check=True)

    def open(self, stream: int = 1, title: str = "A Mac window", width: int = 800, height: int = 600, **options) -> dict:
        """A viewer with the first picture on the screen. Its client of Hyprland."""
        self.engine.show(stream, width, height, title, **options)
        self.engine.video(stream, 0, self.first[0], 800, 600, True)
        client = eventually(lambda: window_titled(title), what="the window")
        # Hyprland moves the window into its place with the first frames.
        eventually(lambda: quadrants_shown(window_titled(title), 800, 600, FIRST), what="the picture")
        return window_titled(client["title"])

    def test_window_appears_with_the_first_picture(self) -> None:
        self.engine.show(1, 800, 600, "Late picture")
        size = struct.unpack(">HH", self.engine.next("Z", 1))
        self.assertTrue(size[0] > 0 and size[1] > 0)
        time.sleep(0.3)
        self.assertEqual(viewers(), [])
        self.engine.video(1, 0, self.first[0], 800, 600, True)
        client = eventually(lambda: window_titled("Late picture"), what="the window")
        eventually(lambda: quadrants_shown(window_titled("Late picture"), 800, 600, FIRST), what="the picture")
        self.assertEqual(client["class"], CLASS)
        self.assertEqual(client["tags"], [])
        # The last size reported is the one of the window.
        sizes = [struct.unpack(">HH", p) for _, p in self.engine.taken(1, "Z")]
        self.assertEqual((sizes or [size])[-1], tuple(window_titled("Late picture")["size"]))

    def test_floating_window_has_the_size_of_the_mac_window(self) -> None:
        self.lua_until_reload(f'hl.window_rule({{ match = {{ class = "{CLASS}" }}, float = true }})')
        self.engine.show(1, 640, 480, "Floating")
        self.engine.video(1, 0, self.small[0], 400, 300, True)
        client = eventually(lambda: window_titled("Floating"), what="the window")
        self.assertEqual(client["size"], [640, 480])

    def test_black_around_a_picture_of_another_shape_and_a_new_size(self) -> None:
        self.open()
        self.engine.video(1, 1, self.tall[0], 500, 700, True)
        eventually(lambda: quadrants_shown(window_titled("A Mac window"), 500, 700, SECOND), what="the taller picture")
        client = window_titled("A Mac window")
        x, y, w, h = picture_rect(client, 500, 700)
        screen = Screen()
        self.assertGreater(x - client["at"][0], 20)
        for bar in ((client["at"][0] + 10, y + h // 2), (x + w + 10, y + h // 2)):
            self.assertEqual(screen.at(*bar), (0, 0, 0))
        self.engine.video(1, 2, self.first[0], 800, 600, True)
        eventually(lambda: quadrants_shown(window_titled("A Mac window"), 800, 600, FIRST), what="the first size again")

    def test_hidden_window_shows_the_newest_picture_when_it_is_back(self) -> None:
        client = self.open()
        lua('hl.dispatch(hl.dsp.focus({ workspace = "2" }))')
        self.addCleanup(lua, 'hl.dispatch(hl.dsp.focus({ workspace = "1" }))')
        time.sleep(0.3)
        # Each picture is acknowledged although the compositor draws none of them.
        for sequence, unit in enumerate((self.first[1], self.second[0], self.second[1], self.third[0]), start=1):
            self.engine.video(1, sequence, unit, 800, 600, unit in (self.second[0], self.third[0]))
        lua('hl.dispatch(hl.dsp.focus({ workspace = "1" }))')
        focus(client["address"])
        eventually(lambda: quadrants_shown(window_titled("A Mac window"), 800, 600, THIRD), what="the newest picture")

    def test_a_window_nobody_sees_stops_the_mac_from_sending(self) -> None:
        client = self.open()
        lua('hl.dispatch(hl.dsp.focus({ workspace = "2" }))')
        self.addCleanup(lua, 'hl.dispatch(hl.dsp.focus({ workspace = "1" }))')
        time.sleep(0.3)
        self.engine.video(1, 1, self.first[1], 800, 600, False)
        time.sleep(0.8)
        # Two pictures may be on the way: with neither acknowledged the Mac waits.
        self.engine.video(1, 2, self.second[0], 800, 600, True, acknowledged=False)
        self.engine.video(1, 3, self.second[1], 800, 600, False, acknowledged=False)
        time.sleep(0.5)
        self.assertEqual(self.engine.taken(1, "A"), [])
        lua('hl.dispatch(hl.dsp.focus({ workspace = "1" }))')
        focus(client["address"])
        for sequence in (2, 3):
            self.engine.next("A", 1, where=lambda p: struct.unpack(">I", p)[0] == sequence)
        eventually(lambda: quadrants_shown(window_titled("A Mac window"), 800, 600, SECOND), what="the newest picture")

    def test_pings_fast_while_a_key_is_down(self) -> None:
        client = self.open()
        focus(client["address"])
        self.engine.next("F", 1, where=lambda p: p == b"\x01")
        self.devices.key(KEY_A, True)
        mark = self.engine.mark()
        time.sleep(1.6)
        self.assertGreaterEqual(len(self.engine.received("P", 0, mark)), 4)
        self.devices.key(KEY_A, False)
        time.sleep(0.4)
        mark = self.engine.mark()
        time.sleep(1.6)
        self.assertLessEqual(len(self.engine.received("P", 0, mark)), 1)

    def test_pictures_at_sixty_a_second_keep_coming_through(self) -> None:
        work = Path(self.work.name)
        groups = [encode(800, 600, colors, work, count=30) for colors in (FIRST, SECOND)]
        self.open()
        start = time.monotonic()
        for sequence in range(1, 301):
            group, place = divmod(sequence - 1, 30)  # every half second the colours change
            self.engine.video(1, sequence, groups[group % 2][place], 800, 600, place == 0)
            time.sleep(max(0.0, start + sequence / 60 - time.monotonic()))
        self.engine.video(1, 301, self.third[0], 800, 600, True)
        eventually(lambda: quadrants_shown(window_titled("A Mac window"), 800, 600, THIRD), what="the last picture")
        self.assertEqual(self.engine.taken(1, "X", "I"), [])

    def test_broken_picture_asks_for_a_key_frame_and_waits_for_it(self) -> None:
        self.open()
        self.engine.video(1, 1, b"\x00\x00\x00\x01\x02\x01" + os.urandom(4) * 50, 800, 600, False)
        self.engine.next("I", 1)
        # The pictures on the way are acknowledged and not shown, and ask for nothing more.
        self.engine.video(1, 2, self.first[1], 800, 600, False)
        self.engine.video(1, 3, self.second[1], 800, 600, False)
        time.sleep(0.3)
        self.assertEqual(self.engine.taken(1, "I"), [])
        self.assertTrue(quadrants_shown(window_titled("A Mac window"), 800, 600, FIRST))
        self.engine.video(1, 4, self.second[0], 800, 600, True)
        eventually(lambda: quadrants_shown(window_titled("A Mac window"), 800, 600, SECOND), what="the key frame")

    def test_a_first_picture_that_is_no_key_frame_is_answered_with_a_request(self) -> None:
        self.engine.show(1, 800, 600)
        self.engine.video(1, 0, self.first[1], 800, 600, False)
        self.engine.next("I", 1)
        self.assertEqual(viewers(), [])

    def test_view_size_follows_the_window_and_the_scale_of_the_screen(self) -> None:
        client = self.open()
        self.engine.taken(1, "Z")
        address = client["address"]
        lua(f'hl.dispatch(hl.dsp.window.float({{ action = "on", window = "address:{address}" }}))')
        lua(f'hl.dispatch(hl.dsp.window.resize({{ x = 500, y = 420, window = "address:{address}" }}))')
        self.engine.next("Z", 1, where=lambda p: struct.unpack(">HH", p) == (500, 420))
        monitor = query("monitors")[0]
        self.lua_until_reload(f'hl.monitor({{ output = "{monitor["name"]}", mode = "{monitor["width"]}x{monitor["height"]}", '
                              'position = "0x0", scale = 1.6 })')
        self.engine.next("Z", 1, where=lambda p: struct.unpack(">HH", p) == (800, 672))
        eventually(lambda: quadrants_shown(window_titled("A Mac window"), 800, 600, FIRST, 1.6), what="the picture at 1.6")

    def test_title_follows(self) -> None:
        self.open()
        self.engine.send("T", 1, "Ñandú – second title".encode())
        eventually(lambda: window_titled("Ñandú – second title"), what="the new title")

    def test_closing_on_the_host_ends_the_stream(self) -> None:
        client = self.open()
        lua(f'hl.dispatch(hl.dsp.window.close({{ window = "address:{client["address"]}" }}))')
        self.assertEqual(json.loads(self.engine.next("X", 1)), {"reason": "closed"})
        eventually(lambda: not viewers(), what="the window to go")

    def test_the_end_of_the_stream_and_of_the_channel_close_the_window(self) -> None:
        self.open()
        self.open(2, "Second")
        self.engine.send("X", 1, b'{"reason":"closed"}')
        eventually(lambda: [c["title"] for c in viewers()] == ["Second"], what="the first window to go")
        self.engine.close_input()
        eventually(lambda: not viewers(), what="the second window to go")
        self.assertEqual(self.engine.process.wait(5), 0)

    def test_a_request_without_a_size_is_refused(self) -> None:
        self.engine.send("S", 1, b'{"title":"x","width":0,"height":10,"scale":1}')
        self.assertEqual(json.loads(self.engine.next("X", 1)), {"reason": "usage"})

    def test_pointer_in_the_points_of_the_mac_window(self) -> None:
        client = self.open()
        x, y, w, h = picture_rect(client, 800, 600)
        self.devices.move(x + w * 0.25, y + h * 0.75)
        moved = point(self.engine.next("M", 1, where=lambda p: abs(point(p)[0] - 200) < 2))
        self.assertAlmostEqual(moved[1], 450, delta=2)
        self.devices.button(BTN_LEFT, True)
        self.devices.button(BTN_LEFT, False)
        self.assertEqual(key(self.engine.next("B", 1)), (BTN_LEFT, 1))
        self.assertEqual(key(self.engine.next("B", 1)), (BTN_LEFT, 0))

        # On the black beside the picture: the pointer has left, and a press there is no click.
        self.engine.taken(1, "M")
        self.devices.move(x - 5, y + h / 2)
        self.engine.next("L", 1)
        self.devices.button(BTN_RIGHT, True)
        self.devices.button(BTN_RIGHT, False)
        time.sleep(0.2)
        self.assertEqual(self.engine.taken(1, "B", "M"), [])

        # A drag keeps the pointer: beyond the picture it stays at the edge.
        self.devices.move(x + w / 2, y + h / 2)
        self.devices.button(BTN_LEFT, True)
        self.devices.move(x - 5, y + h / 2)
        self.engine.next("M", 1, where=lambda p: point(p)[0] == 0)
        self.devices.button(BTN_LEFT, False)
        self.assertEqual([key(self.engine.next("B", 1)) for _ in range(2)], [(BTN_LEFT, 1), (BTN_LEFT, 0)])
        self.engine.next("L", 1)

    def test_pointer_when_the_picture_is_smaller_than_the_mac_window(self) -> None:
        self.lua_until_reload(f'hl.window_rule({{ match = {{ class = "{CLASS}" }}, float = true, size = "400 300" }})')
        self.engine.show(1, 800, 600, "Small")
        # The Mac made the picture fit our view; positions are still those of its window.
        self.engine.video(1, 0, self.small[0], 400, 300, True)
        client = eventually(lambda: window_titled("Small"), what="the window")
        self.assertEqual(client["size"], [400, 300])
        eventually(lambda: quadrants_shown(window_titled("Small"), 400, 300, FIRST), what="the picture")
        client = window_titled("Small")
        self.devices.move(client["at"][0] + 200, client["at"][1] + 150)
        self.assertEqual(point(self.engine.next("M", 1)), (400, 300))
        # The window on the Mac changed its size.
        self.engine.send("G", 1, b'{"width":1000,"height":750,"scale":1}')
        self.engine.video(1, 1, self.small[0], 400, 300, True)  # its acknowledgement says that `G` was read
        self.devices.move(client["at"][0] + 100, client["at"][1] + 150)
        self.engine.next("M", 1, where=lambda p: point(p) == (250, 375))

    def test_wheel_and_fingers(self) -> None:
        client = self.open()
        x, y, w, h = picture_rect(client, 800, 600)
        self.devices.move(x + w / 2, y + h / 2)
        self.engine.next("M", 1)
        self.devices.notch(1)
        dx, dy, steps_x, steps_y, source = wheel(self.engine.next("W", 1))
        self.assertEqual((dx, dy > 0, steps_x, steps_y, source), (0, True, 0, 120, 0))
        self.devices.finger(-4.5, 10)
        self.assertEqual(wheel(self.engine.next("W", 1)), (-4.5, 10, 0, 0, 1))
        self.devices.finger_lifted()
        self.assertEqual(wheel(self.engine.next("W", 1)), (0, 0, 0, 0, 2))

    def keys(self, stream: int, count: int) -> list:
        return [key(self.engine.next("K", stream)) for _ in range(count)]

    def test_keys_locks_and_focus(self) -> None:
        client = self.open()
        focus(client["address"])
        self.engine.next("F", 1, where=lambda p: p == b"\x01")
        self.devices.tap(KEY_A)
        self.assertEqual(self.keys(1, 2), [(KEY_A, 1), (KEY_A, 0)])
        self.devices.key(KEY_LEFTSHIFT, True)
        self.devices.tap(KEY_A)
        self.devices.key(KEY_LEFTSHIFT, False)
        self.assertEqual(self.keys(1, 4), [(KEY_LEFTSHIFT, 1), (KEY_A, 1), (KEY_A, 0), (KEY_LEFTSHIFT, 0)])
        # AltGr of the Latin American layout.
        self.devices.key(KEY_RIGHTALT, True)
        self.devices.tap(KEY_Q)
        self.devices.key(KEY_RIGHTALT, False)
        self.assertEqual(self.keys(1, 4), [(KEY_RIGHTALT, 1), (KEY_Q, 1), (KEY_Q, 0), (KEY_RIGHTALT, 0)])
        self.engine.taken(1, "N")
        self.devices.tap(KEY_CAPSLOCK)
        self.engine.next("N", 1, where=lambda p: p == b"\x01")
        self.devices.tap(KEY_CAPSLOCK)
        self.engine.next("N", 1, where=lambda p: p == b"\x00")
        self.assertEqual(self.keys(1, 4), [(KEY_CAPSLOCK, 1), (KEY_CAPSLOCK, 0)] * 2)
        # Another window takes the keyboard.
        self.open(2, "Other")
        self.engine.next("F", 1, where=lambda p: p == b"\x00")
        self.engine.next("F", 2, where=lambda p: p == b"\x01")
        self.devices.tap(KEY_X)
        self.assertEqual(self.keys(2, 2), [(KEY_X, 1), (KEY_X, 0)])
        self.assertEqual(self.engine.taken(1, "K"), [])

    def test_modifiers_held_when_the_window_gets_the_keyboard(self) -> None:
        client = self.open()
        other = self.open(2, "Other")
        focus(other["address"])
        self.devices.key(KEY_LEFTSHIFT, True)
        self.engine.taken(1, "K", "F")
        focus(client["address"])
        self.engine.next("F", 1, where=lambda p: p == b"\x01")
        self.assertEqual(self.keys(1, 1), [(KEY_LEFTSHIFT, 1)])
        self.devices.tap(KEY_A)
        self.devices.key(KEY_LEFTSHIFT, False)
        self.assertEqual(self.keys(1, 3), [(KEY_A, 1), (KEY_A, 0), (KEY_LEFTSHIFT, 0)])

    def test_modifiers_without_their_keys(self) -> None:
        client = self.open()
        focus(client["address"])
        self.engine.next("F", 1)
        self.devices.modifiers(depressed=4)  # Control, as a shortcut of the Host sends it
        self.devices.bare_key(KEY_C, True)
        self.devices.bare_key(KEY_C, False)
        self.devices.modifiers(depressed=0)
        self.assertEqual(self.keys(1, 4), [(KEY_LEFTCTRL, 1), (KEY_C, 1), (KEY_C, 0), (KEY_LEFTCTRL, 0)])

    def test_combinations_of_the_host_stay_on_the_host(self) -> None:
        client = self.open()
        focus(client["address"])
        self.engine.next("F", 1)
        self.lua_until_reload('hl.bind("SUPER + X", function() end)')
        self.devices.key(KEY_LEFTMETA, True)
        self.devices.tap(KEY_X)
        self.devices.key(KEY_LEFTMETA, False)
        self.devices.tap(KEY_A)
        self.engine.next("K", 1, where=lambda p: key(p) == (KEY_A, 0))
        self.assertNotIn(KEY_X, [key(p)[0] for _, p in self.engine.taken(1, "K")])

    def test_copy_of_omarchy_reaches_terminals_with_control_and_shift(self) -> None:
        plain = self.open(1, "An editor")
        terminal = self.open(2, "A terminal", terminal=True)
        eventually(lambda: window_titled("A terminal")["tags"] == ["terminal"], what="the tag")
        self.assertEqual(window_titled("An editor")["tags"], [])
        omarchy = os.environ.get("OMARCHY_PATH", "/usr/share/omarchy")
        self.lua_until_reload(f'dofile("{omarchy}/default/hypr/bindings/clipboard.lua")')
        for stream, client, expected in ((2, terminal, {KEY_LEFTCTRL, KEY_LEFTSHIFT}), (1, plain, {KEY_LEFTCTRL})):
            focus(client["address"])
            self.engine.next("F", stream, where=lambda p: p == b"\x01")
            self.engine.taken(stream, "K")
            self.devices.key(KEY_LEFTMETA, True)
            self.devices.tap(KEY_C)
            time.sleep(0.3)  # Omarchy releases the key after 50 ms.
            self.devices.key(KEY_LEFTMETA, False)
            time.sleep(0.2)
            held: set = set()
            at_the_c = []
            for _, payload in self.engine.taken(stream, "K"):
                code, pressed = key(payload)
                if code == KEY_C and pressed:
                    at_the_c.append(set(held))
                (held.add if pressed else held.discard)(code)
            self.assertEqual(at_the_c, [expected])
            self.assertEqual(held, set())

    def cursor_color(self, x: int, y: int) -> tuple:
        return Screen(cursor=True).at(x, y)

    def test_pointer_shape(self) -> None:
        client = self.open()
        x, y, w, h = picture_rect(client, 800, 600)
        spot = int(x + w / 4), int(y + h / 4)
        self.devices.move(*spot)
        # 32x32 pixels of one opaque colour at scale 1, with the hotspot at the top left corner.
        magenta = bytes((200, 40, 200, 255)) * (32 * 32)
        self.engine.send("U", 1, struct.pack(">BhhHHB", 2, 0, 0, 32, 32, 1) + magenta)
        eventually(lambda: near(self.cursor_color(spot[0] + 20, spot[1] + 20), MAGENTA), what="the picture as pointer")
        self.engine.send("U", 1, b"\x00")
        eventually(lambda: near(self.cursor_color(spot[0] + 20, spot[1] + 20), RED), what="no pointer")
        self.assertTrue(near(self.cursor_color(spot[0] + 3, spot[1] + 6), RED))
        self.engine.send("U", 1, b"\x01")
        eventually(lambda: not near(self.cursor_color(spot[0] + 3, spot[1] + 6), RED), what="the arrow")

    def test_many_streams_leave_nothing_behind(self) -> None:
        def resources() -> tuple:
            status = Path(f"/proc/{self.engine.process.pid}/status").read_text()
            memory = int(status.split("VmRSS:")[1].split()[0])
            return len(os.listdir(f"/proc/{self.engine.process.pid}/fd")), memory

        def cycle(stream: int) -> None:
            self.engine.show(stream, 800, 600, f"cycle {stream}", terminal=stream % 2 == 0)
            self.engine.video(stream, 0, self.first[0], 800, 600, True)
            self.engine.video(stream, 1, self.tall[0], 500, 700, True)
            eventually(lambda: window_titled(f"cycle {stream}"), what="the window")
            self.engine.send("U", stream, struct.pack(">BhhHHB", 2, 0, 0, 8, 8, 2) + bytes(8 * 8 * 4))
            self.engine.send("X", stream, b'{"reason":"closed"}')
            eventually(lambda: not viewers(), what="the window to go")
            self.engine.taken(stream, "Z", "F", "N", "K", "M", "L")

        for stream in range(1, 11):
            cycle(stream)
        files, memory = resources()
        for stream in range(11, 111):
            cycle(stream)
        files_after, memory_after = resources()
        print(f"\n100 streams: file descriptors {files} -> {files_after}, resident memory {memory} -> {memory_after} kB")
        self.assertEqual(files_after, files)
        if "DIARCHY_SANITIZED" not in os.environ:  # the sanitizer's own memory grows
            self.assertLess(memory_after - memory, 8000)


if __name__ == "__main__":
    require_lab()
    unittest.main()
