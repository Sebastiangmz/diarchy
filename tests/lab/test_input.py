"""Input into taken windows, against a real Hyprland in a lab. See tests/lab/engine.py for how to run it."""
import os
import re
import signal
import subprocess
import time
import unittest
from unittest import mock

from engine import (PYTHON, Devices, LabTest, active_address, clients, cursor, eventually, focus, lua, move_cursor, query,
                    require_lab)

# Evdev codes: positions on the keyboard. What they type is the layout's business.
KEY_Q, KEY_E, KEY_LEFTBRACE, KEY_A, KEY_S, KEY_D = 16, 18, 26, 30, 31, 32
KEY_F, KEY_LEFTSHIFT, KEY_X, KEY_KP1, KEY_RIGHTALT = 33, 42, 45, 79, 100
BTN_LEFT, BTN_RIGHT = 272, 273
HOST_MONITOR = "WAYLAND-1"
LOCKER = """
import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Gtk4SessionLock", "1.0")
from gi.repository import Gdk, GLib, Gtk, Gtk4SessionLock
Gtk.init()
lock = Gtk4SessionLock.Instance.new()
lock.lock()
monitors = Gdk.Display.get_default().get_monitors()
for number in range(monitors.get_n_items()):
    lock.assign_window_to_monitor(Gtk.Window(), monitors.get_item(number))
GLib.MainLoop().run()
"""


class InputTest(LabTest):
    def configured(self, setting: str, undo: str) -> None:
        """Sets an option of the lab's Hyprland for this test."""
        lua(f"hl.config({{ {setting} }})")
        self.addCleanup(lua, f"hl.config({{ {undo} }})")

    def taken(self, title: str, *options: str, scale: int = 1, size: tuple = (500, 350), **keywords):
        window = self.window(title, *options, **keywords)
        window.place(scale, *size)
        window.ready()
        return window

    def host_window(self, title: str, x: int = 100, y: int = 100, **options):
        """A window of the person at the host, on the screen they look at."""
        lua(f'hl.dispatch(hl.dsp.focus({{ monitor = "{HOST_MONITOR}" }}))')
        window = self.window(title, **options)
        target = f'window = "address:{window.address}"'
        lua(f'hl.dispatch(hl.dsp.window.float({{ action = "on", {target} }}))')
        lua(f"hl.dispatch(hl.dsp.window.resize({{ x = 500, y = 350, {target} }}))")
        lua(f"hl.dispatch(hl.dsp.window.move({{ x = {x}, y = {y}, {target} }}))")
        window.ready()
        return window

    def open_stream(self, window, **options) -> tuple:
        engine = self.engine(**options)
        stream = engine.capture(window.placement)
        engine.wait("V", stream)
        return engine, stream

    def devices(self) -> Devices:
        """The keyboard and mouse of the person at the host, or Lan Mouse."""
        devices = Devices()
        self.addCleanup(devices.close)
        return devices

    def assert_home(self, window, at: tuple, within: float = 5.0) -> None:
        eventually(lambda: (active_address(), cursor()) == (window.address, at), timeout=within,
                   what=f"focus {active_address()} and pointer {cursor()}, not {window.address} and {at}")

    def pointed(self, window, engine, stream: int, x: float, y: float) -> list:
        """Moves there and gives back where the window saw the pointer, in its own coordinates."""
        seen = len(window.events())
        engine.pointer(stream, x, y)
        event = eventually(lambda: next((e for e in window.events()[seen:] if "move" in e or "enter" in e), None),
                           what=f"the pointer at {x}, {y}")
        return event.get("move", event.get("enter"))

    def assertNear(self, got: list, wanted: tuple, by: float = 1.0) -> None:
        self.assertTrue(all(abs(a - b) <= by for a, b in zip(got, wanted)), f"{got} is not {wanted}")

    def click(self, engine, stream: int, x: float, y: float, code: int = BTN_LEFT) -> None:
        engine.pointer(stream, x, y)
        engine.button(stream, True, code)
        engine.button(stream, False, code)

    def test_a_click_lands_where_the_mac_pointed_at_scale_1_and_2(self) -> None:
        for scale in (1, 2):
            window = self.taken(f"clicked{scale}", scale=scale)
            engine, stream = self.open_stream(window)
            # The window's bare background and its wide box: no menu opens there.
            for button, at in ((BTN_LEFT, (120.0, 280.0)), (BTN_RIGHT, (301.5, 100.25))):
                seen = len(window.events("press"))
                self.click(engine, stream, *at, button)
                press = eventually(lambda: window.events("press")[seen:], what="a press")[0]
                self.assertEqual(press["press"], 1 if button == BTN_LEFT else 3)
                self.assertNear(press["at"], at)
                eventually(lambda: len(window.events("release")) == len(window.events("press")), what="a release")
            window.close()

    def test_the_pointer_stays_inside_the_window(self) -> None:
        window = self.taken("edges")
        engine, stream = self.open_stream(window)
        self.pointed(window, engine, stream, 200, 200)
        self.assertNear(self.pointed(window, engine, stream, -40, -40), (1, 1), 0.5)
        self.assertNear(self.pointed(window, engine, stream, 4000, 4000), (499, 349), 0.5)
        self.assertEqual(window.events("leave"), [])

    def test_the_pointer_leaves_and_the_keys_stay(self) -> None:
        window = self.taken("left")
        engine, stream = self.open_stream(window)
        engine.focus(stream, True)
        self.pointed(window, engine, stream, 200, 200)
        engine.leave(stream)
        eventually(lambda: window.events("leave"), what="the pointer left")
        self.assertEqual(active_address(), window.address)
        engine.tap(stream, KEY_A)
        eventually(lambda: window.text() == "a", what="the key")

    def test_a_click_reaches_the_window_that_another_one_covers(self) -> None:
        low, high = self.taken("under"), self.taken("over", size=(640, 480))
        engine = self.engine()
        first, second = engine.capture(low.placement), engine.capture(high.placement)
        engine.wait("V", first)
        engine.wait("V", second)
        for window, stream in ((low, first), (high, second), (low, first)):
            seen = len(window.events("press"))
            self.click(engine, stream, 100, 250)
            eventually(lambda: len(window.events("press")) == seen + 1, what=f"a press in {window.address}")
        self.assertEqual(len(low.events("press")), 2)
        self.assertEqual(len(high.events("press")), 1)

    def test_clicks_land_while_the_user_changes_between_windows_without_a_pause(self) -> None:
        windows = [self.taken("bottom"), self.taken("middle", size=(640, 480)), self.taken("top", size=(560, 400))]
        engine = self.engine()
        streams = [engine.capture(window.placement) for window in windows]
        for stream in streams:
            engine.wait("V", stream)
        wanted = [[] for _ in windows]
        for turn in range(36):
            which = (turn * 2) % 3 if turn < 18 else turn % 3
            at = (40.0 + 9 * (turn % 18), 250.0 + 2 * (turn % 30))
            self.click(engine, streams[which], *at)
            wanted[which].append(at)
        eventually(lambda: [len(w.events("release")) for w in windows] == [len(a) for a in wanted], timeout=10,
                   what=f"every click, got {[len(w.events('press')) for w in windows]}")
        for window, places in zip(windows, wanted):
            for press, at in zip(window.events("press"), places, strict=True):
                self.assertNear(press["at"], at)

    def test_a_drag_in_a_window_that_was_below_moves_and_ends_there(self) -> None:
        low, _ = self.taken("low"), self.taken("high", size=(640, 480))
        engine = self.engine()
        stream = engine.capture(low.placement)
        engine.wait("V", stream)
        engine.pointer(stream, 60, 260)
        engine.button(stream, True)
        for x in (80, 120, 200):
            engine.pointer(stream, x, 300)
        engine.button(stream, False)
        eventually(lambda: low.events("release"), what="the end of the drag")
        self.assertNear(low.events("press")[0]["at"], (60, 260))
        self.assertNear(low.events("move")[-1]["move"], (200, 300))

    def test_wheel_notches_and_finger_scrolling(self) -> None:
        self.configured("input = { touchpad = { scroll_factor = 0.5 } }", "input = { touchpad = { scroll_factor = 1.0 } }")
        window = self.taken("scrolled", trace=True)
        engine, stream = self.open_stream(window)

        def scrolled(send) -> str:
            before = len(window.trace())
            send()
            time.sleep(0.3)
            return "\n".join(line for line in window.trace()[before:].splitlines() if ".axis" in line)

        engine.pointer(stream, 100, 250)
        notch = scrolled(lambda: engine.wheel(stream, dy=15, steps_y=120))
        self.assertIn("axis_source(0)", notch)
        self.assertRegex(notch, r"axis_value120\(0, 120\)")
        self.assertRegex(notch, r"\.axis\(\d+, 0, 15\.0+\)")
        part = scrolled(lambda: engine.wheel(stream, dx=-4, steps_x=-30))
        self.assertRegex(part, r"axis_value120\(1, -30\)")
        finger = scrolled(lambda: engine.wheel(stream, dx=3, dy=-7.5, source=1))
        self.assertIn("axis_source(1)", finger)
        # The distance the Mac asked for, although the host's own touchpad is set to half speed.
        self.assertRegex(finger, r"\.axis\(\d+, 0, -7\.50*\)")
        self.assertRegex(finger, r"\.axis\(\d+, 1, 3\.0+\)")
        lifted = scrolled(lambda: engine.wheel(stream, source=2))
        self.assertIn("axis_source(1)", lifted)
        self.assertRegex(lifted, r"axis_stop\(\d+, 0\)")
        self.assertRegex(lifted, r"axis_stop\(\d+, 1\)")
        self.assertNotRegex(lifted, r"\.axis\(\d+, [01], -?0*[1-9]|\.axis\(\d+, [01], -?\d*\.\d*[1-9]")

    def test_the_layout_of_the_host_decides_with_dead_keys_and_altgr(self) -> None:
        self.configured('input = { kb_layout = "latam", kb_options = "compose:caps" }',
                        'input = { kb_layout = "us", kb_options = "" }')
        # A lab has no input method, and GTK leaves dead keys to one on Wayland unless told to compose itself.
        with mock.patch.dict(os.environ, GTK_IM_MODULE="simple"):
            window = self.taken("latam")
        engine, stream = self.open_stream(window)
        engine.tap(stream, KEY_LEFTBRACE)  # dead acute
        engine.tap(stream, KEY_A)
        engine.tap(stream, KEY_LEFTBRACE)
        engine.tap(stream, KEY_LEFTSHIFT, KEY_E)
        engine.tap(stream, KEY_RIGHTALT, KEY_Q)
        eventually(lambda: window.text() == "\u00e1\u00c9@", what=f"accents and AltGr, got {window.text()!r}")

    def test_caps_lock_and_num_lock_come_from_the_mac(self) -> None:
        window = self.taken("locks")
        engine, stream = self.open_stream(window)
        engine.locks(stream, caps=True, num=False)
        engine.tap(stream, KEY_A)
        engine.tap(stream, KEY_KP1)
        engine.locks(stream, caps=False, num=True)
        engine.tap(stream, KEY_A)
        engine.tap(stream, KEY_KP1)
        eventually(lambda: window.text() == "Aa1", what=f"locks, got {window.text()!r}")
        names = [event["key"] for event in window.events("key")]
        self.assertEqual(names, ["A", "KP_End", "a", "KP_1"])

    def test_keys_typed_right_after_a_click_in_another_window_all_arrive_there(self) -> None:
        one, two = self.taken("one"), self.taken("two", size=(640, 480))
        engine = self.engine()
        first, second = engine.capture(one.placement), engine.capture(two.placement)
        engine.wait("V", first)
        engine.wait("V", second)
        typed = {first: "", second: ""}
        # Without a pause anywhere: a click in the other window and the keys right behind it.
        for _ in range(15):
            for stream, codes, letters in ((first, (KEY_A, KEY_S), "as"), (second, (KEY_D, KEY_F), "df")):
                self.click(engine, stream, 100, 250)
                for code in codes:
                    engine.tap(stream, code)
                typed[stream] += letters
        eventually(lambda: one.text() == typed[first] and two.text() == typed[second], timeout=10,
                   what=f"got {one.text()!r} and {two.text()!r}")

    def test_keys_go_to_the_window_although_the_host_has_focused_another(self) -> None:
        host = self.host_window("meanwhile")
        window = self.taken("typed")
        engine, stream = self.open_stream(window)
        engine.tap(stream, KEY_A)
        eventually(lambda: window.text() == "a", what="the first key")
        focus(host.address)
        engine.tap(stream, KEY_S)
        eventually(lambda: window.text() == "as", what="the second key")
        self.assertEqual(host.text(), "")

    def borrowed(self, engine, stream: int, window) -> None:
        engine.focus(stream, True)
        self.click(engine, stream, 100, 250)
        eventually(lambda: active_address() == window.address, what="the canvas window has the focus")

    def check_focus_returns(self, host_cursor: tuple) -> None:
        host = self.host_window("working")
        self.host_window("beside", 900, 500)
        window = self.taken("borrowed")
        engine, stream = self.open_stream(window)
        focus(host.address)
        move_cursor(*host_cursor)
        eventually(lambda: active_address() == host.address, what="the host window has the focus")
        for _ in range(2):
            self.borrowed(engine, stream, window)
            self.assertNotEqual(cursor(), host_cursor)
            engine.focus(stream, False)
            eventually(lambda: (active_address(), cursor()) == (host.address, host_cursor),
                       what=f"focus {active_address()} and pointer {cursor()} of the host")

    def test_the_host_gets_its_focus_and_pointer_back(self) -> None:
        self.check_focus_returns((222, 333))

    def test_the_host_gets_them_back_with_the_pointer_beside_its_window(self) -> None:
        self.check_focus_returns((1500, 200))

    def test_the_focus_stays_where_the_person_at_the_host_has_moved_since(self) -> None:
        first, second = self.host_window("was"), self.host_window("is", 900, 500)
        window = self.taken("borrowed")
        engine, stream = self.open_stream(window)
        focus(first.address)
        self.borrowed(engine, stream, window)
        focus(second.address)
        where = cursor()
        engine.focus(stream, False)
        time.sleep(0.5)
        self.assertEqual((active_address(), cursor()), (second.address, where))

    def test_hovering_borrows_the_focus_only_while_the_pointer_is_there(self) -> None:
        host = self.host_window("working")
        window = self.taken("hovered")
        engine, stream = self.open_stream(window)
        focus(host.address)
        move_cursor(222, 333)
        engine.pointer(stream, 100, 250)
        eventually(lambda: active_address() == window.address, what="the canvas window has the focus")
        engine.leave(stream)
        eventually(lambda: (active_address(), cursor()) == (host.address, (222, 333)),
                   what=f"focus {active_address()} and pointer {cursor()} of the host")

    def test_the_focus_returns_although_the_pointer_was_last_over_another_window(self) -> None:
        host = self.host_window("working")
        typed, hovered = self.taken("typed"), self.taken("hovered", size=(640, 480))
        engine = self.engine()
        first, second = engine.capture(typed.placement), engine.capture(hovered.placement)
        engine.wait("V", first)
        engine.wait("V", second)
        focus(host.address)
        engine.focus(first, True)
        engine.pointer(second, 100, 250)
        eventually(lambda: active_address() == hovered.address, what="the hovered window has the focus")
        engine.focus(first, False)
        eventually(lambda: active_address() == host.address, what="the host window has the focus again")

    def test_the_focus_returns_when_the_window_is_given_back(self) -> None:
        host = self.host_window("working")
        window = self.taken("closed")
        engine, stream = self.open_stream(window)
        focus(host.address)
        self.borrowed(engine, stream, window)
        window.process.kill()
        engine.wait("X", stream)
        eventually(lambda: active_address() == host.address, what="the host window has the focus again")

    def test_a_host_window_that_closed_meanwhile_does_not_leave_the_focus_on_the_canvas(self) -> None:
        host = self.host_window("short lived")
        window = self.taken("borrowed")
        engine, stream = self.open_stream(window)
        focus(host.address)
        self.borrowed(engine, stream, window)
        host.process.kill()
        eventually(lambda: all(c["address"] != host.address for c in clients()), what="the host window is gone")
        engine.focus(stream, False)
        eventually(lambda: active_address() != window.address, what="the canvas window lost the focus")

    def held(self, **options) -> tuple:
        window = self.taken("held")
        engine, stream = self.open_stream(window, **options)
        engine.focus(stream, True)
        engine.pointer(stream, 100, 250)
        engine.button(stream, True)
        engine.key(stream, KEY_LEFTSHIFT, True)
        engine.key(stream, KEY_A, True)
        eventually(lambda: window.events("press") and window.events("key"), what="both down")
        self.assertEqual(window.events("release") + window.events("up"), [])
        return window, engine, stream

    def assert_released(self, window, timeout: float = 5.0) -> None:
        eventually(lambda: window.events("release") and len(window.events("up")) == 2, timeout=timeout,
                   what=f"releases, got {window.events('up')} {window.events('release')}")
        self.assertEqual({event["code"] for event in window.events("up")}, {KEY_A + 8, KEY_LEFTSHIFT + 8})

    def test_something_else_moving_the_pointer_takes_it_home(self) -> None:
        devices = self.devices()
        host = self.host_window("working")
        window = self.taken("borrowed")
        engine, stream = self.open_stream(window)
        focus(host.address)
        move_cursor(222, 333)
        self.borrowed(engine, stream, window)
        engine.key(stream, KEY_LEFTSHIFT, True)
        eventually(lambda: window.events("key"), what="a key down on the canvas")
        time.sleep(0.3)
        self.assertEqual(active_address(), window.address, "the engine's own actions are not somebody else's")

        moved = time.monotonic()
        devices.nudge(30, 10)
        self.assert_home(host, (222, 333))
        self.assertLess(time.monotonic() - moved, 0.25)
        eventually(lambda: window.events("up"), what="the key is released")
        devices.nudge(30, 10)
        eventually(lambda: cursor() == (252, 343), what=f"the pointer goes on from there, not {cursor()}")
        devices.tap(KEY_X)
        eventually(lambda: host.text() == "x", what="a key typed at the host arrives there")

        # Nothing of this asks for the pointer or the keyboard.
        engine.leave(stream)
        engine.locks(stream, num=True)
        engine.key(stream, KEY_LEFTSHIFT, False)
        engine.button(stream, False)
        engine.wheel(stream, source=2)
        time.sleep(0.3)
        self.assertEqual((active_address(), cursor()), (host.address, (252, 343)))

        engine.tap(stream, KEY_A)  # no `F` 1: the Mac does not know that the host had the pointer
        eventually(lambda: window.text().endswith("a") and active_address() == window.address, what="borrowed again")
        time.sleep(0.2)
        devices.nudge(-10, 0)
        self.assert_home(host, (252, 343))
        engine.pointer(stream, 100, 250)
        eventually(lambda: active_address() == window.address, what="the pointer borrows it again")
        engine.focus(stream, False)
        self.assert_home(host, (252, 343))

    def test_a_pointer_that_was_not_taken_stays_where_its_user_has_it(self) -> None:
        self.configured("cursor = { no_warps = true }", "cursor = { no_warps = false }")
        devices = self.devices()
        host = self.host_window("working")
        window = self.taken("borrowed")
        engine, stream = self.open_stream(window)
        focus(host.address)
        move_cursor(1500, 200)  # over no window
        engine.tap(stream, KEY_A)
        eventually(lambda: window.text() == "a", what="the key")
        self.assertEqual(cursor(), (1500, 200))
        time.sleep(0.2)
        devices.nudge(30, 10)
        eventually(lambda: active_address() == host.address, what="the focus is back")
        time.sleep(0.2)
        self.assertEqual(cursor(), (1530, 210))

    def test_scrolling_a_window_without_the_keyboard_borrows_for_half_a_second(self) -> None:
        host = self.host_window("working")
        window = self.taken("scrolled")
        engine, stream = self.open_stream(window)
        focus(host.address)
        move_cursor(222, 333)
        engine.pointer(stream, 100, 250)
        for _ in range(6):
            engine.wheel(stream, dy=15, steps_y=120)
            time.sleep(0.2)
            self.assertEqual(active_address(), window.address, "it goes home while the user still scrolls")
        last = time.monotonic()
        self.assert_home(host, (222, 333))
        self.assertGreater(time.monotonic() - last, 0.2)

    def test_the_caps_lock_of_the_mac_does_not_stay_on_for_the_host(self) -> None:
        host = self.host_window("working", trace=True)
        window = self.taken("locked")
        engine, stream = self.open_stream(window)
        focus(host.address)
        engine.focus(stream, True)
        engine.locks(stream, caps=True)
        engine.tap(stream, KEY_A)
        eventually(lambda: window.text() == "A", what="caps lock on the canvas")
        before = len(host.trace())
        engine.focus(stream, False)
        eventually(lambda: active_address() == host.address, what="home")
        # What the window is told as it gets the keyboard; a letter of a real keyboard comes without a new word about it.
        told = eventually(lambda: re.search(r"wl_keyboard#\d+\.modifiers\(([^)]*)\)", host.trace()[before:]),
                          what="the modifiers at the host")
        self.assertEqual(told.group(1).split(", ")[3], "0", f"locked modifiers at the host: {told.group(1)}")
        engine.tap(stream, KEY_A)  # the Mac has said nothing new: it is still on there
        eventually(lambda: window.text() == "AA", what=f"caps lock again, got {window.text()!r}")

    def test_released_when_the_stream_is_closed(self) -> None:
        window, engine, stream = self.held()
        engine.stop(stream)
        self.assert_released(window)

    def test_released_when_the_keyboard_leaves(self) -> None:
        window, engine, stream = self.held()
        engine.focus(stream, False)
        self.assert_released(window)

    def test_released_when_the_channel_closes(self) -> None:
        window, engine, _ = self.held()
        engine.process.stdin.close()
        self.assert_released(window)
        self.assertEqual(engine.process.wait(5), 0)

    def test_released_on_sigterm(self) -> None:
        window, engine, _ = self.held()
        engine.process.send_signal(signal.SIGTERM)
        self.assert_released(window, timeout=1.5)
        self.assertEqual(engine.process.wait(5), 0)

    def test_a_silent_mac_keeps_no_key_repeating_and_after_10_seconds_nothing(self) -> None:
        window, engine, stream = self.held(ping=False, acknowledge=False)
        started = time.monotonic()
        eventually(lambda: window.events("up"), timeout=3, what="the letter is released")
        self.assertGreater(time.monotonic() - started, 0.7)
        time.sleep(1)
        # What repeats by itself is up; a modifier and a button do no harm.
        self.assertEqual([event["code"] for event in window.events("up")], [KEY_A + 8])
        self.assertEqual(window.events("release"), [])
        engine.key(stream, KEY_A, False)  # the release that was stuck in the network
        self.assert_released(window, timeout=15)
        self.assertGreater(time.monotonic() - started, 8)
        self.assertEqual(engine.process.wait(5), 1)

    def test_a_key_stays_down_while_the_mac_is_heard_from(self) -> None:
        window, _, _ = self.held()
        time.sleep(2.5)
        self.assertEqual(window.events("up"), [])

    # Last by name: a lab cannot be unlocked again.
    def test_zz_nothing_is_typed_while_the_host_is_locked(self) -> None:
        window = self.taken("secret")
        engine, stream = self.open_stream(window)
        engine.tap(stream, KEY_A)
        eventually(lambda: window.text() == "a", what="the first key")
        lock = subprocess.Popen([PYTHON, "-c", LOCKER], env=dict(os.environ, LD_PRELOAD="libgtk4-layer-shell.so"),
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(lock.wait)
        self.addCleanup(lock.kill)
        eventually(lambda: query("locked")["locked"], what="the lab is locked")
        keys = len(window.events("key"))
        engine.tap(stream, KEY_S)
        self.click(engine, stream, 100, 250)
        time.sleep(0.5)
        self.assertEqual((len(window.events("key")), window.events("press")), (keys, []))


if __name__ == "__main__":
    require_lab()
    unittest.main(verbosity=2)
