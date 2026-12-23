"""The window engine's capture side, against a real Hyprland in a lab. See tests/lab/engine.py for how to run it."""
import os
import pathlib
import signal
import subprocess
import tempfile
import time
import unittest

from engine import LabTest, canvas, clients, eventually, focus, lua, require_lab

BACKGROUND = (0x20, 0x30, 0x40)  # of window.py
# NAL unit types of HEVC.
VPS, SPS, PPS, IDR = 32, 33, 34, (19, 20)
# Evdev codes.
KEY_A = 30

BARE = """
import sys, gi
gi.require_version("Gtk", "4.0")
from gi.repository import Gtk
class Bare(Gtk.Application):
    def do_activate(self):
        width, height = map(int, sys.argv[3].split("x"))
        window = Gtk.Window(application=self, title=sys.argv[2], decorated=False, default_width=width, default_height=height)
        window.set_child(Gtk.Box())
        window.present()
Bare(application_id=None).run([])
"""

CORNER = """
import sys, gi
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, Gtk
class Corner(Gtk.Application):
    def do_activate(self):
        style = Gtk.CssProvider()
        style.load_from_string("window { background: #203040; } .mark { background: #ff0000; }")
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), style, 800)
        window = Gtk.Window(application=self, title=sys.argv[2], decorated=False, default_width=500, default_height=350)
        mark = Gtk.Box(width_request=40, height_request=40, halign=Gtk.Align.END, valign=Gtk.Align.END,
                       hexpand=True, vexpand=True)
        mark.add_css_class("mark")
        window.set_child(mark)
        window.present()
Corner(application_id=None).run([])
"""

TITLED = """
import sys, gi
gi.require_version("Gtk", "4.0")
from gi.repository import GLib, Gtk
class Titled(Gtk.Application):
    def do_activate(self):
        window = Gtk.ApplicationWindow(application=self, title=sys.argv[2])
        GLib.timeout_add(2500, lambda: window.set_title("second titel \\u00e9\\u00e8 \\u2603") and False)
        window.present()
Titled(application_id=None).run([])
"""


def nal_types(data: bytes) -> list[int]:
    return [(part[0] >> 1) & 0x3F for part in data.split(b"\x00\x00\x01")[1:] if part]


def decode(pictures: list) -> tuple[int, int, bytes]:
    """The last of `pictures`, which start with a key frame, as (width, height, RGB)."""
    with tempfile.NamedTemporaryFile(suffix=".hevc") as stream:
        stream.write(b"".join(p.data for p in pictures))
        stream.flush()
        probe = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "stream=width,height", "-of", "csv=p=0", stream.name],
            capture_output=True, text=True, check=True)
        width, height = map(int, probe.stdout.strip().strip(",").split(",")[:2])
        decoded = subprocess.run(
            ["ffmpeg", "-v", "error", "-xerror", "-i", stream.name, "-fps_mode", "passthrough",
             "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], capture_output=True, check=True).stdout
    frame = width * height * 3
    assert len(decoded) == frame * len(pictures), f"{len(decoded) / frame} pictures of {len(pictures)} decoded"
    return width, height, decoded[-frame:]


def pixel(picture: tuple, x: int, y: int) -> tuple:
    width, _, rgb = picture
    return tuple(rgb[(y * width + x) * 3:(y * width + x) * 3 + 3])


def white_share(picture: tuple) -> float:
    _, _, rgb = picture
    return sum(1 for i in range(0, len(rgb), 3) if min(rgb[i:i + 3]) > 235) / (len(rgb) / 3)


class CaptureTest(LabTest):
    def assertColour(self, got: tuple, wanted: tuple) -> None:
        self.assertTrue(all(abs(a - b) <= 6 for a, b in zip(got, wanted)), f"{got} is not {wanted}")

    def shown(self, window, engine, stream: int, since: int = 0) -> tuple:
        """The pictures of a stream from its last key frame on, decoded."""
        pictures = engine.received("V", stream, since)
        last_key = max(i for i, p in enumerate(pictures) if p.key)
        return decode(pictures[last_key:])

    def check_first_picture(self, scale: int) -> None:
        window = self.window("first")
        window.place(scale, 500, 350)
        window.ready()
        engine = self.engine()
        stream = engine.capture(window.placement)
        first = engine.wait("V", stream)
        self.assertEqual(first.size, (500 * scale, 350 * scale))
        self.assertTrue(first.key)
        self.assertEqual(first.sequence, 0)
        kinds = nal_types(first.data)
        self.assertEqual([k for k in kinds if k in (VPS, SPS, PPS)], [VPS, SPS, PPS])
        self.assertTrue(set(kinds) & set(IDR), kinds)
        self.assertLess(abs(first.captured_us / 1e6 - first.wall), 1)
        picture = decode([first])
        self.assertEqual(picture[:2], (500 * scale, 350 * scale))
        self.assertColour(pixel(picture, 10 * scale, 340 * scale), BACKGROUND)
        self.assertEqual(engine.wait("T", stream).payload.decode(), "first")

    def test_the_first_picture_is_a_key_frame_that_shows_the_window(self) -> None:
        self.check_first_picture(1)

    def test_a_window_of_scale_2_is_captured_in_pixels(self) -> None:
        self.check_first_picture(2)

    def test_two_windows_of_a_canvas_are_captured_at_once_although_they_overlap(self) -> None:
        low, high = self.window("low", "animate"), self.window("high", "animate")
        low.place(1, 500, 350)
        high.place(1, 640, 480)
        engine = self.engine()
        first, second = engine.capture(low.placement), engine.capture(high.placement)
        engine.wait("V", first)
        engine.wait("V", second)
        mark = engine.mark()
        time.sleep(1)
        for stream, window in ((first, low), (second, high)):
            pictures = engine.received("V", stream, mark)
            self.assertGreater(len(pictures), 20)
            self.assertEqual(pictures[-1].size, (window.placement["width"], window.placement["height"]))
            sequences = [p.sequence for p in engine.received("V", stream)]
            self.assertEqual(sequences, list(range(len(sequences))))

    def test_a_new_size_gives_a_key_frame_of_that_size(self) -> None:
        window = self.window("resized")
        window.place(1, 500, 350)
        window.ready()
        engine = self.engine()
        stream = engine.capture(window.placement)
        engine.wait("V", stream)
        for width, height in ((732, 456), (640, 400)):
            mark = engine.mark()
            placement = window.resize(1, width, height)
            self.assertEqual((placement["width"], placement["height"]), (width, height))
            engine.geometry(stream, placement)
            picture = engine.wait("V", stream, mark, where=lambda p: p.size == (width, height))
            self.assertTrue(picture.key)
            shown = decode([picture])
            self.assertEqual(shown[:2], (width, height), "the decoded picture has the announced size")
            self.assertColour(pixel(shown, 6, height - 6), BACKGROUND)
        mark = engine.mark()
        engine.geometry(stream, window.place(2, 640, 400))
        picture = engine.wait("V", stream, mark, where=lambda p: p.size == (1280, 800))
        self.assertTrue(picture.key)

    def test_a_still_window_covered_by_another_shows_its_new_size_at_once(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            script = pathlib.Path(directory) / "corner.py"
            script.write_text(CORNER)
            below = self.window("below", script=str(script))
        above = self.window("above")
        below.place(1, 500, 350)
        above.place(1, 900, 700)
        lua('hl.dispatch(hl.dsp.focus({ monitor = "WAYLAND-1" }))')
        above.ready()
        engine = self.engine()
        stream = engine.capture(below.placement)
        engine.wait("V", stream)
        # The first size change comes without a word from the Mac, the second with its `G`.
        for width, height, announced in ((600, 420, False), (760, 560, True), (520, 360, True)):
            time.sleep(1.5)  # nothing draws any more
            mark = engine.mark()
            placement = below.resize(1, width, height)
            asked = time.monotonic()
            if announced:
                engine.geometry(stream, placement)
            picture = engine.wait("V", stream, mark, where=lambda p: p.size == (width, height))
            self.assertTrue(picture.key)
            self.assertLess(picture.at - asked, 0.5)
            time.sleep(0.5)
            shown = self.shown(below, engine, stream, mark)
            self.assertColour(pixel(shown, width - 20, height - 20), (255, 0, 0))
            self.assertColour(pixel(shown, width - 60, height - 60), BACKGROUND)

    def test_a_new_size_is_sent_even_when_the_application_draws_nothing(self) -> None:
        below, above = self.window("frozen"), self.window("above")
        below.place(1, 500, 350)
        above.place(1, 900, 700)
        lua('hl.dispatch(hl.dsp.focus({ monitor = "WAYLAND-1" }))')
        above.ready()
        engine = self.engine()
        stream = engine.capture(below.placement)
        engine.wait("V", stream)
        self.addCleanup(below.process.send_signal, signal.SIGCONT)
        below.process.send_signal(signal.SIGSTOP)
        self.addCleanup(engine.process.send_signal, signal.SIGCONT)
        # One size right after another, as while somebody drags a corner: Hyprland draws on its own only for a capture
        # that has been idle for half a second.
        for width, height in ((640, 440), (520, 360), (700, 500), (480, 320)):
            time.sleep(0.05)
            mark = engine.mark()
            # The engine hears of the new size only after the last picture of it was drawn, as when it is busy.
            engine.process.send_signal(signal.SIGSTOP)
            placement = below.resize(1, width, height)
            time.sleep(0.05)
            engine.process.send_signal(signal.SIGCONT)
            asked = time.monotonic()
            engine.geometry(stream, placement)
            picture = engine.wait("V", stream, mark, where=lambda p: p.size == (width, height))
            self.assertTrue(picture.key)
            self.assertLess(picture.at - asked, 0.5)

    def bare_window(self, title: str, width: int, height: int):
        """A window without content that floats at the size it asks for."""
        with tempfile.TemporaryDirectory() as directory:
            script = pathlib.Path(directory) / "bare.py"
            script.write_text(BARE)
            lua(f'hl.window_rule({{ match = {{ title = "^{title}$" }}, float = true }})')
            window = self.window(title, f"{width}x{height}", script=str(script))
        window.settled_size()
        output = canvas(1)
        lua(f'hl.dispatch(hl.dsp.window.move({{ workspace = "{output["activeWorkspace"]["id"]}", follow = false, '
            f'window = "address:{window.address}" }}))')
        lua(f'hl.dispatch(hl.dsp.window.move({{ x = -900, y = -9500, window = "address:{window.address}" }}))')
        width, height = window.settled_size()
        x, y = window.client()["at"]
        window.placement = {"address": window.address, "toplevel": window.toplevel, "output": output["name"],
                            "x": x, "y": y, "width": width, "height": height, "scale": 1}
        return window

    def test_odd_and_small_windows_are_encoded_in_a_size_the_picture_really_has(self) -> None:
        engine = self.engine()
        # title, asked for, what is encoded: even numbers only, and nothing below the encoder's 128.
        for title, asked, encoded in (("odd", (401, 301), (400, 300)), ("low", (200, 120), (214, 128)),
                                      ("tiny", (90, 70), (166, 128))):
            window = self.bare_window(title, *asked)
            self.assertEqual((window.placement["width"], window.placement["height"]), asked)
            picture = engine.wait("V", engine.capture(window.placement))
            self.assertEqual(picture.size, encoded, title)
            self.assertEqual(decode([picture])[:2], encoded, title)

    def test_a_key_frame_comes_when_asked_although_nothing_moves(self) -> None:
        window = self.window("still")
        window.place(1, 500, 350)
        # A focused entry blinks; nothing here may move.
        lua('hl.dispatch(hl.dsp.focus({ monitor = "WAYLAND-1" }))')
        window.ready()
        engine = self.engine()
        stream = engine.capture(window.placement)
        engine.wait("V", stream)
        time.sleep(1.5)
        mark = engine.mark()
        time.sleep(0.5)
        self.assertEqual(engine.received("V", stream, mark), [], "a still window alone sends nothing")
        asked = time.monotonic()
        engine.key_frame(stream)
        picture = engine.wait("V", stream, mark)
        self.assertLess(picture.at - asked, 0.2)
        self.assertTrue(picture.key)
        self.assertColour(pixel(decode([picture]), 10, 340), BACKGROUND)

    def test_no_more_than_two_pictures_are_on_the_way_and_the_next_is_the_newest(self) -> None:
        window = self.window("flow", "animate")
        window.place(1, 500, 350)
        engine = self.engine(acknowledge=False)
        stream = engine.capture(window.placement)
        engine.wait("V", stream, where=lambda p: p.sequence == 1)
        time.sleep(1)
        self.assertEqual([p.sequence for p in engine.received("V", stream)], [0, 1])
        acknowledged = time.time()
        engine.send("A", stream, b"\x00\x00\x00\x00")
        third = engine.wait("V", stream, where=lambda p: p.sequence == 2)
        self.assertLess(acknowledged - third.captured_us / 1e6, 0.1, "an old picture was queued")
        time.sleep(0.5)
        self.assertEqual(len(engine.received("V", stream)), 3)
        engine.send("A", stream, b"\x00\x00\x00\x01")
        engine.send("A", stream, b"\x00\x00\x00\x02")
        engine.wait("V", stream, where=lambda p: p.sequence == 4)

    def still_and_busy(self) -> tuple:
        still, busy = self.window("still"), self.window("busy", "animate")
        still.place(1, 500, 350)
        busy.place(1, 640, 480)
        still.ready()
        engine = self.engine()
        first, second = engine.capture(still.placement), engine.capture(busy.placement)
        engine.wait("V", first)
        engine.wait("V", second)
        return still, busy, engine, first, second

    def test_a_still_window_next_to_a_busy_one_is_sent_rarely(self) -> None:
        _, _, engine, still_stream, busy_stream = self.still_and_busy()
        time.sleep(2)
        mark = engine.mark()
        time.sleep(3)
        still, busy = engine.received("V", still_stream, mark), engine.received("V", busy_stream, mark)
        self.assertLessEqual(len(still), 36, f"sizes: {[len(p.data) for p in still]}")
        self.assertGreater(len(busy), 90)

    def test_a_key_press_ends_the_waiting(self) -> None:
        still, _, engine, stream, _ = self.still_and_busy()
        time.sleep(2)
        delays = []
        for attempt in range(8):
            time.sleep(0.7 + attempt * 0.013)  # at another moment of the pause each time
            mark = engine.mark()
            pressed = time.monotonic()
            engine.tap(stream, KEY_A)
            # The box flips between white and dark: far more than the 38 bytes of an unchanged picture.
            changed = engine.wait("V", stream, mark, where=lambda p: len(p.data) >= 70)
            delays.append(round((changed.at - pressed) * 1000))
        self.assertEqual(len(still.events("key")), 8)
        self.assertLess(max(delays), 70, f"ms from key to picture: {delays}")

    def test_a_change_made_during_the_waiting_is_not_lost(self) -> None:
        still, busy, engine, stream, _ = self.still_and_busy()
        for attempt in range(3):
            if attempt:
                busy = self.window(f"busy{attempt}", "animate")
                busy.place(1, 640, 480)
            focus(still.address)
            time.sleep(1.5)
            keys = len(still.events("key"))
            # Not through the engine, so that nothing ends the waiting; then nothing else draws any more.
            subprocess.run(["wtype", "a"], check=True)
            eventually(lambda: len(still.events("key")) > keys, what="the key")
            time.sleep(0.02)
            busy.process.kill()
            time.sleep(0.8)
            picture = self.shown(still, engine, stream)
            white = attempt % 2 == 0  # every key press flips the box
            self.assertEqual(white_share(picture) > 0.2, white, f"attempt {attempt}: the last change did not arrive")

    def test_a_new_title_is_sent(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            script = pathlib.Path(directory) / "titled.py"
            script.write_text(TITLED)
            window = self.window("first titel", script=str(script))
        window.place(1, 500, 350)
        engine = self.engine()
        stream = engine.capture(window.placement)
        self.assertEqual(engine.wait("T", stream).payload.decode(), "first titel")
        second = engine.wait("T", stream, where=lambda m: m.payload.decode() != "first titel", timeout=8)
        self.assertEqual(second.payload.decode(), "second titel \u00e9\u00e8 \u2603")

    def test_a_closed_window_closes_its_stream(self) -> None:
        window = self.window("closing")
        window.place(1, 500, 350)
        engine = self.engine()
        stream = engine.capture(window.placement)
        engine.wait("V", stream)
        window.process.kill()
        self.assertEqual(engine.wait("X", stream).json(), {"reason": "closed"})

    def test_a_window_that_is_not_there_or_no_window_at_all(self) -> None:
        engine = self.engine()
        gone = engine.capture({"address": "0x1", "toplevel": "ffffffff", "output": "DIARCHY-W1",
                               "x": 0, "y": 0, "width": 10, "height": 10, "scale": 1})
        self.assertEqual(engine.wait("X", gone).json(), {"reason": "closed"})
        nothing = engine.capture({"address": "0x1"})
        self.assertEqual(engine.wait("X", nothing).json(), {"reason": "usage"})
        # The address goes into a command for Hyprland.
        hostile = engine.capture({"address": '"}))os.exit()--', "toplevel": "ffffffff", "output": "DIARCHY-W1",
                                  "x": 0, "y": 0, "width": 10, "height": 10, "scale": 1})
        self.assertEqual(engine.wait("X", hostile).json(), {"reason": "usage"})

    def test_200_streams_leave_neither_memory_nor_files_behind(self) -> None:
        window = self.window("repeated")
        window.place(1, 500, 350)
        engine = self.engine()
        process = pathlib.Path(f"/proc/{engine.process.pid}")

        def usage() -> tuple[int, int]:
            status = dict(line.split(":", 1) for line in (process / "status").read_text().splitlines())
            return int(status["VmRSS"].split()[0]), len(os.listdir(process / "fd"))

        def once() -> None:
            stream = engine.capture(window.placement)
            engine.wait("V", stream)
            engine.tap(stream, KEY_A)
            engine.stop(stream)

        for _ in range(20):
            once()
        time.sleep(0.5)
        memory, files = usage()
        for _ in range(180):
            once()
        time.sleep(0.5)
        later_memory, later_files = usage()
        print(f"\n  RSS {memory} -> {later_memory} KiB, open files {files} -> {later_files}")
        self.assertLessEqual(later_files, files + 1)
        if "DIARCHY_SANITIZED" not in os.environ:  # the sanitizer's own memory grows
            self.assertLess(later_memory - memory, 8 * 1024)
        self.assertEqual([c["title"] for c in clients()], ["repeated"])


if __name__ == "__main__":
    require_lab()
    unittest.main(verbosity=2)
