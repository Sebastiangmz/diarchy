"""The agent against a real Hyprland with Omarchy's workspaces. Run it in a lab of its own, on the Host:

    tests/lab/lab up NAME omarchy && tests/lab/lab run NAME /usr/bin/python3 tests/lab/test_agent.py

`test_agent.py --window TITLE` is the window it moves around: SIGUSR1 opens a dialog on it, SIGUSR2 toggles fullscreen.
"""
from __future__ import annotations

import base64
import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

import engine  # beside this file: the engine's media channel and the window that logs its input

ROOT = Path(__file__).resolve().parents[2]
WINDOWS = ROOT / "host/diarchy-windows"
CANVAS = "DIARCHY-W2"
# The lab's screen is 1920x1080; the Mac here has two screens.
SCREENS = [{"width": 1470, "height": 956, "scale": 2}, {"width": 1920, "height": 1080, "scale": 1}]
RUNTIME = Path(os.environ.get("XDG_RUNTIME_DIR", ""))


def test_window(title: str) -> None:
    import gi

    gi.require_version("Gtk", "4.0")
    from gi.repository import GLib, Gtk

    GLib.set_prgname(f"lab-{title}")

    def activate(application):
        window = Gtk.ApplicationWindow(application=application, title=title, default_width=520, default_height=380)
        window.set_child(Gtk.Label(label=title))
        window.present()

        def dialog():
            child = Gtk.Window(transient_for=window, modal=True, title=f"{title} dialog", default_width=300,
                               default_height=200, application=application)
            child.present()
            return True

        def fullscreen():
            window.unfullscreen() if window.is_fullscreen() else window.fullscreen()
            return True

        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR1, dialog)
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR2, fullscreen)

    application = Gtk.Application()
    application.connect("activate", activate)
    application.run([])


def hyprctl(*args: str) -> str:
    return subprocess.run(["hyprctl", *args], capture_output=True, text=True, check=True).stdout.strip()


def query(what: str):
    return json.loads(hyprctl("-j", what))


def lua(code: str) -> None:
    reply = hyprctl("eval", code)
    if reply != "ok":
        raise AssertionError(f"{code}: {reply}")


def client(address: str) -> dict | None:
    return next((entry for entry in query("clients") if entry["address"] == address), None)


def monitor(name: str) -> dict | None:
    return next((entry for entry in query("monitors") if entry["name"] == name), None)


def physical_layout() -> list[tuple]:
    """What the user sees: which workspaces each real screen has, and the one it shows."""
    screens = {entry["name"]: entry["activeWorkspace"]["id"] for entry in query("monitors")
               if not entry["name"].startswith("DIARCHY-W")}
    spaces = sorted((space["monitor"], space["id"]) for space in query("workspaces")
                    if space["monitor"] in screens and space["windows"])
    return [tuple(sorted(screens.items())), tuple(spaces)]


def wait_for(condition, timeout: float = 5.0, message: str = "condition"):
    end = time.monotonic() + timeout
    while True:
        value = condition()
        if value:
            return value
        if time.monotonic() > end:
            raise AssertionError(f"timed out waiting for {message}")
        time.sleep(0.05)


class Window:
    def __init__(self, case: unittest.TestCase, title: str) -> None:
        self.title = title
        self.process = subprocess.Popen(["/usr/bin/python3", __file__, "--window", title],
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        case.addCleanup(self.close)
        found = wait_for(lambda: next((entry for entry in query("clients") if entry["title"] == title), None),
                         message=f"window {title}")
        self.address = found["address"]

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        wait_for(lambda: client(self.address) is None, message=f"{self.title} gone")


class Channel:
    """`diarchy-windows control` as the Mac drives it."""

    def __init__(self, case: unittest.TestCase, env: dict[str, str] | None = None) -> None:
        self.errors = tempfile.TemporaryFile()
        self.process = subprocess.Popen(
            ["/usr/bin/python3", str(WINDOWS), "control"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=self.errors, env=os.environ | {"DIARCHY_AGENT_DIR": str(ROOT / "host")} | (env or {}))
        self.lines: queue.Queue = queue.Queue()
        self.events: list[dict] = []
        self.number = 0
        threading.Thread(target=self._read, daemon=True).start()
        self.pinger = threading.Event()
        threading.Thread(target=self._ping, daemon=True).start()
        case.addCleanup(self.close)

    def _read(self) -> None:
        for line in self.process.stdout:
            self.lines.put(json.loads(line))

    def _ping(self) -> None:
        while not self.pinger.wait(3):
            try:
                self.send({"id": 0, "do": "ping"})
            except (OSError, ValueError):
                return

    def send(self, message: dict) -> None:
        self.process.stdin.write(json.dumps(message).encode() + b"\n")
        self.process.stdin.flush()

    def ask(self, do: str, **fields) -> dict:
        self.number += 1
        self.send({"id": self.number, "do": do, **fields})
        end = time.monotonic() + 10
        while True:
            message = self.lines.get(timeout=max(0.01, end - time.monotonic()))
            if message.get("id") == self.number:
                return message
            if "event" in message:
                self.events.append(message)

    def request(self, do: str, **fields) -> dict:
        answer = self.ask(do, **fields)
        if not answer["ok"]:
            raise AssertionError(f"{do} failed: {answer['error']}\n{self.stderr()}")
        return answer

    def event(self, name: str, matches=lambda event: True, timeout: float = 5.0) -> dict:
        end = time.monotonic() + timeout
        while True:
            for index, event in enumerate(self.events):
                if event["event"] == name and matches(event):
                    del self.events[:index + 1]
                    return event
            try:
                message = self.lines.get(timeout=max(0.01, end - time.monotonic()))
            except queue.Empty:
                raise AssertionError(f"no `{name}` event\n{self.stderr()}") from None
            if "event" in message:
                self.events.append(message)

    def hello(self) -> dict:
        return self.request("hello", protocol=1, screens=SCREENS)

    def take(self, window: Window, width: int = 700, height: int = 500, scale: int = 2) -> dict:
        return self.request("take", address=window.address, width=width, height=height, scale=scale)["placement"]

    def stderr(self) -> str:
        self.errors.seek(0)
        return self.errors.read().decode(errors="replace")

    def close(self) -> None:
        self.pinger.set()
        try:
            self.process.stdin.close()
        except BrokenPipeError:  # the channel ended first
            pass
        try:
            self.process.wait(5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        errors = self.stderr()
        self.process.stdout.close()
        self.errors.close()
        # A crash also gives every window back, so a test can pass over it.
        if "Traceback" in errors:
            raise AssertionError(errors)


class AgentLabTest(unittest.TestCase):
    def setUp(self) -> None:
        lua('hl.dispatch(hl.dsp.focus({ workspace = "1" }))')
        self.addCleanup(self.assert_clean)

    def assert_clean(self) -> None:
        wait_for(lambda: not monitor("DIARCHY-W1") and not monitor(CANVAS), 8, "no canvas left")
        self.assertFalse((RUNTIME / "diarchy/windows.json").exists(), "the journal is left")

    def assert_in_corner(self, placement: dict, size: tuple[int, int] | None = None) -> None:
        window, screen = client(placement["address"]), monitor(placement["output"])
        left, top, right, bottom = screen["reserved"]
        self.assertEqual(window["monitor"], screen["id"])
        self.assertEqual(window["workspace"]["id"], screen["activeWorkspace"]["id"])
        self.assertEqual(window["at"], [placement["x"], placement["y"]])
        self.assertEqual(window["size"], [placement["width"], placement["height"]])
        self.assertEqual(placement["x"] + placement["width"],
                         screen["x"] + screen["width"] / screen["scale"] - right - 4)
        self.assertEqual(placement["y"] + placement["height"],
                         screen["y"] + screen["height"] / screen["scale"] - bottom - 4)
        if size:  # a GTK window on a screen of scale 2 can round its own size by a pixel
            self.assertAlmostEqual(placement["width"], size[0], delta=1)
            self.assertAlmostEqual(placement["height"], size[1], delta=1)

    def test_take_resize_and_give_leave_the_host_as_it_was(self) -> None:
        first, second = Window(self, "one"), Window(self, "two")
        third = Window(self, "three")
        lua(f'hl.dispatch(hl.dsp.window.float({{ action = "on", window = "address:{third.address}" }}))')
        lua(f'hl.dispatch(hl.dsp.window.move({{ x = 100, y = 120, window = "address:{third.address}" }}))')
        lua(f'hl.dispatch(hl.dsp.focus({{ window = "address:{second.address}" }}))')
        time.sleep(0.3)
        layout, cursor = physical_layout(), hyprctl("cursorpos")
        before = client(third.address)

        channel = Channel(self)
        self.assertEqual(channel.hello()["protocol"], 1)
        listed = channel.event("windows")["windows"]
        self.assertEqual({entry["address"] for entry in listed}, {first.address, second.address, third.address})
        self.assertFalse(any(entry["taken"] for entry in listed))

        started = time.monotonic()
        placement = channel.take(first)
        print(f"\ntake with a new canvas: {(time.monotonic() - started) * 1000:.0f} ms")
        screen = monitor(CANVAS)
        self.assertEqual((screen["width"], screen["height"], screen["scale"], screen["x"], screen["y"]),
                         (2940, 1912, 2, -1480, -20000))
        self.assertEqual(screen["refreshRate"], 120)
        self.assertEqual((placement["output"], placement["scale"]), (CANVAS, 2))
        self.assertEqual(placement["toplevel"], client(first.address)["stableId"])
        self.assert_in_corner(placement, (700, 500))
        self.assertEqual(query("activewindow")["address"], second.address)
        self.assertEqual(hyprctl("cursorpos"), cursor)

        started = time.monotonic()
        floating = channel.take(third, 640, 420)
        print(f"take: {(time.monotonic() - started) * 1000:.0f} ms")
        self.assert_in_corner(floating, (640, 420))
        channel.event("windows", lambda event: {entry["address"] for entry in event["windows"] if entry["taken"]}
                      == {first.address, third.address})

        resized = channel.request("resize", address=first.address, width=900, height=640, scale=2)["placement"]
        self.assert_in_corner(resized, (900, 640))
        # Larger than the canvas: what fits.
        large = channel.request("resize", address=first.address, width=4000, height=3000, scale=2)["placement"]
        self.assert_in_corner(large, (1466, 952))
        # Smaller than the application allows: what the window really has.
        small = channel.request("resize", address=first.address, width=10, height=10, scale=2)["placement"]
        self.assert_in_corner(small)
        self.assertGreater(small["width"], 10)

        holders = subprocess.run(["systemd-inhibit", "--list", "--no-pager"], capture_output=True, text=True).stdout
        self.assertIn("Diarchy", holders)

        channel.request("give", address=first.address)
        channel.request("give", address=third.address)
        channel.request("give", address=third.address)  # not away any more: still fine
        returned = client(third.address)
        self.assertEqual((returned["at"], returned["size"], returned["floating"], returned["workspace"]["id"]),
                         (before["at"], before["size"], True, before["workspace"]["id"]))
        self.assertFalse(client(first.address)["floating"])
        self.assertEqual(client(first.address)["workspace"]["id"], 1)
        self.assertEqual(physical_layout(), layout)
        self.assertEqual(query("activewindow")["address"], second.address)
        wait_for(lambda: "Diarchy" not in subprocess.run(
            ["systemd-inhibit", "--list", "--no-pager"], capture_output=True, text=True).stdout, message="no inhibit")
        started = time.monotonic()
        wait_for(lambda: monitor(CANVAS) is None, 8, "the canvas to go")
        self.assertGreater(time.monotonic() - started, 3, "the canvas lingers for a window that comes back")

    def test_dialogs_fullscreen_and_windows_that_leave(self) -> None:
        parent, other = Window(self, "parent"), Window(self, "other")
        channel = Channel(self)
        channel.hello()
        taken = channel.take(parent)
        # As the engine does before the first key: focus and raise it.
        lua(f'hl.dispatch(hl.dsp.focus({{ window = "address:{parent.address}" }}))')

        parent.process.send_signal(signal.SIGUSR1)
        opened = channel.event("opened")
        self.assertEqual(opened["parent"], parent.address)
        self.assertEqual(opened["window"]["title"], "parent dialog")
        self.assertTrue(opened["window"]["taken"])
        self.assert_in_corner(opened["placement"])
        self.assertEqual(query("activewindow")["address"], opened["placement"]["address"])
        lua(f'hl.dispatch(hl.dsp.window.close({{ window = "address:{opened["placement"]["address"]}" }}))')
        channel.event("gone", lambda event: event == {
            "event": "gone", "address": opened["placement"]["address"], "reason": "closed"})

        parent.process.send_signal(signal.SIGUSR2)
        wait_for(lambda: client(parent.address)["fullscreenClient"] == 2 and client(parent.address)["fullscreen"] == 0,
                 message="told that it is fullscreen, not drawn so")
        wait_for(lambda: client(parent.address)["size"] == [taken["width"], taken["height"]], message="its size")
        self.assert_in_corner(taken)
        parent.process.send_signal(signal.SIGUSR2)
        wait_for(lambda: client(parent.address)["fullscreenClient"] == 0, message="not fullscreen any more")
        self.assert_in_corner(taken)

        lua(f'hl.dispatch(hl.dsp.window.move({{ workspace = "1", follow = false, window = "address:{parent.address}" }}))')
        channel.event("gone", lambda event: event["address"] == parent.address and event["reason"] == "moved")
        wait_for(lambda: not client(parent.address)["floating"], message="tiled again")
        channel.take(other)
        other.close()
        channel.event("gone", lambda event: event["address"] == other.address and event["reason"] == "closed")

    def test_a_group_and_a_fullscreen_window_come_back_as_they_were(self) -> None:
        first, second = Window(self, "grouped"), Window(self, "partner")
        lua(f'hl.dispatch(hl.dsp.focus({{ window = "address:{first.address}" }}))')
        lua("hl.dispatch(hl.dsp.group.toggle())")
        lua(f'local g = hl.get_window("address:{first.address}").group g:add(hl.get_window("address:{second.address}"))')
        self.assertEqual(len(client(first.address)["grouped"]), 2)
        channel = Channel(self)
        channel.hello()
        self.assert_in_corner(channel.take(second), (700, 500))
        self.assertEqual(client(second.address)["grouped"], [])
        self.assertEqual(client(first.address)["workspace"]["id"], 1)
        channel.request("give", address=second.address)
        self.assertEqual(sorted(client(first.address)["grouped"]), sorted([first.address, second.address]))

        lua("hl.dispatch(hl.dsp.group.toggle())")
        lua(f'hl.dispatch(hl.dsp.window.fullscreen_state({{ internal = 2, client = 2, action = "set", '
            f'window = "address:{first.address}" }}))')
        self.assert_in_corner(channel.take(first), (700, 500))
        channel.request("give", address=first.address)
        self.assertEqual((client(first.address)["fullscreen"], client(first.address)["fullscreenClient"]), (2, 2))

    def test_every_end_of_the_channel_gives_everything_back(self) -> None:
        window = Window(self, "ending")
        for ending in ("input", signal.SIGTERM, signal.SIGHUP):
            with self.subTest(ending=ending):
                channel = Channel(self)
                channel.hello()
                channel.take(window)
                if ending == "input":
                    channel.process.stdin.close()
                else:
                    channel.process.send_signal(ending)
                channel.process.wait(4)
                self.assertEqual(client(window.address)["workspace"]["id"], 1, channel.stderr())
                self.assertFalse(client(window.address)["floating"])
                self.assertIsNone(monitor(CANVAS))
                self.assertFalse([bind for bind in query("binds") if "Diarchy" in bind["description"]])

    def test_a_silent_mac_gets_its_windows_taken_back(self) -> None:
        window = Window(self, "silent")
        channel = Channel(self)
        channel.pinger.set()
        channel.hello()
        channel.take(window)
        started = time.monotonic()
        channel.process.wait(15)
        self.assertGreater(time.monotonic() - started, 10)
        self.assertEqual(client(window.address)["workspace"]["id"], 1)

    def test_a_new_channel_takes_over_and_returns_what_is_not_taken_again(self) -> None:
        kept, left = Window(self, "kept"), Window(self, "left")
        old = Channel(self)
        old.hello()
        old.take(kept)
        old.take(left, 600, 400)
        new = Channel(self)
        new.hello()
        old.process.wait(5)
        self.assertEqual(client(kept.address)["monitor"], monitor(CANVAS)["id"], "the windows stay where they are")
        listed = new.event("windows")["windows"]
        self.assertEqual({entry["address"] for entry in listed if entry["taken"]}, {kept.address, left.address})
        placement = new.take(kept)
        new.event("windows", lambda event: [entry["address"] for entry in event["windows"] if entry["taken"]]
                  == [kept.address], timeout=13)
        self.assertEqual(client(left.address)["workspace"]["id"], 1)
        self.assertFalse(client(left.address)["floating"])
        self.assert_in_corner(placement, (700, 500))
        new.request("give", address=kept.address)

    def test_restore_after_a_channel_that_was_killed(self) -> None:
        window = Window(self, "killed")
        channel = Channel(self)
        channel.hello()
        channel.take(window)
        channel.process.kill()
        channel.process.wait()
        self.assertEqual(client(window.address)["monitor"], monitor(CANVAS)["id"])
        subprocess.run(["/usr/bin/python3", str(WINDOWS), "restore"], check=True, timeout=10,
                       env=os.environ | {"DIARCHY_AGENT_DIR": str(ROOT / "host")})
        self.assertEqual(client(window.address)["workspace"]["id"], 1)
        self.assertFalse(client(window.address)["floating"])
        self.assertIsNone(monitor(CANVAS))
        self.assertFalse([bind for bind in query("binds") if "Diarchy" in bind["description"]])

    def test_a_reload_puts_the_canvas_and_the_shortcut_back(self) -> None:
        window = Window(self, "reload")
        channel = Channel(self)
        channel.hello()
        placement = channel.take(window)
        hyprctl("reload")
        wait_for(lambda: (screen := monitor(CANVAS)) and (screen["x"], screen["scale"]) == (-1480, 2), message="canvas")
        wait_for(lambda: client(window.address)["at"] == [placement["x"], placement["y"]], message="window")
        wait_for(lambda: [bind for bind in query("binds") if "Diarchy" in bind["description"]], message="shortcut")
        self.assert_in_corner(placement)
        channel.request("give", address=window.address)

    def test_shortcut_of_the_host_and_jump(self) -> None:
        first, second = Window(self, "send-me"), Window(self, "jump-to-me")
        lua(f'hl.dispatch(hl.dsp.window.move({{ workspace = "3", follow = false, window = "address:{second.address}" }}))')
        lua(f'hl.dispatch(hl.dsp.focus({{ window = "address:{first.address}" }}))')
        channel = Channel(self)
        channel.hello()
        channel.event("windows")
        # wtype makes up its own key codes, so the binds have to go by what a key types.
        lua("hl.config({ input = { resolve_binds_by_sym = true } })")
        self.addCleanup(lua, "hl.config({ input = { resolve_binds_by_sym = false } })")
        subprocess.run(["wtype", "-s", "300", "-M", "logo", "-M", "shift", "-s", "100", "-k", "h", "-s", "100",
                        "-m", "shift", "-m", "logo"], check=True)
        self.assertEqual(channel.event("send")["address"], first.address)
        channel.request("jump", address=second.address)
        self.assertEqual(query("activewindow")["address"], second.address)
        self.assertEqual(query("activeworkspace")["id"], 3)
        self.assertEqual(channel.ask("jump", address="0xdead")["error"]["code"], "not_found")
        channel.process.stdin.close()
        channel.process.wait(4)
        self.assertFalse([bind for bind in query("binds") if "Diarchy" in bind["description"]])

    def test_thumbnails_of_twelve_windows_in_less_than_a_second(self) -> None:
        windows = [Window(self, f"tile{number}") for number in range(12)]
        channel = Channel(self)
        channel.hello()
        channel.take(windows[0])
        channel.events.clear()
        started = time.monotonic()
        channel.request("thumbnails", width=320)
        elapsed = time.monotonic() - started
        pictures = {event["address"]: event for event in channel.events if event["event"] == "thumbnail"}
        print(f"\n12 thumbnails: {elapsed * 1000:.0f} ms")
        self.assertEqual(set(pictures), {window.address for window in windows})
        self.assertLess(elapsed, 1.0)
        for picture in pictures.values():
            data = base64.b64decode(picture["jpeg"])
            self.assertEqual(data[:2], b"\xff\xd8")
            self.assertLessEqual(picture["width"], 320)
        self.assertEqual(pictures[windows[0].address]["width"], 320)
        channel.events.clear()
        channel.request("thumbnails", width=200, addresses=[windows[1].address])
        self.assertEqual([event["address"] for event in channel.events if event["event"] == "thumbnail"],
                         [windows[1].address])

    def test_icon_of_an_installed_application(self) -> None:
        channel = Channel(self)
        channel.hello()
        for application_class in ("Alacritty", "foot"):
            picture = base64.b64decode(channel.request("icon", **{"class": application_class}, size=64)["png"])
            self.assertEqual(picture[:8], b"\x89PNG\r\n\x1a\n")
        self.assertEqual(channel.ask("icon", **{"class": "no.such.application"}, size=64)["error"]["code"], "not_found")

    def test_the_idle_service_of_omarchy_is_inhibited(self) -> None:
        """Omarchy's own service for `org.freedesktop.ScreenSaver`, on a bus of the lab."""
        service = Path("/usr/share/omarchy/shell/plugins/services/idle/screensaver.py")
        if not service.exists() or not shutil.which("dbus-daemon"):
            self.skipTest("no Omarchy idle service here")
        bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--print-address"], stdout=subprocess.PIPE,
                               text=True)
        self.addCleanup(bus.wait)
        self.addCleanup(bus.kill)
        address = bus.stdout.readline().strip()
        env = os.environ | {"DBUS_SESSION_BUS_ADDRESS": address}
        screensaver = subprocess.Popen(["/usr/bin/python3", str(service)], stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE, env=env, text=True)
        self.addCleanup(screensaver.wait)
        self.addCleanup(screensaver.kill)
        self.addCleanup(screensaver.stdout.close)
        self.addCleanup(screensaver.stdin.close)
        self.addCleanup(bus.stdout.close)
        self.assertEqual(json.loads(screensaver.stdout.readline()), {"inhibitors": []})
        window = Window(self, "awake")
        channel = Channel(self, {"DBUS_SESSION_BUS_ADDRESS": address})
        channel.hello()
        channel.take(window)
        self.assertEqual([entry["app"] for entry in json.loads(screensaver.stdout.readline())["inhibitors"]],
                         ["Diarchy"])
        channel.request("give", address=window.address)
        self.assertEqual(json.loads(screensaver.stdout.readline()), {"inhibitors": []})

    def test_resize_and_give_of_the_window_that_has_the_keyboard(self) -> None:
        typed, _beside = Window(self, "typed"), Window(self, "beside")
        channel = Channel(self)
        channel.hello()
        channel.take(typed)
        # As the engine does before input: the focus takes the pointer into the window.
        lua(f'hl.dispatch(hl.dsp.focus({{ window = "address:{typed.address}" }}))')
        cursor = hyprctl("cursorpos")

        channel.request("resize", address=typed.address, width=600, height=400, scale=2)
        self.assertEqual(query("activewindow")["address"], typed.address)
        self.assertEqual(hyprctl("cursorpos"), cursor)

        channel.request("give", address=typed.address)
        position, canvas_top = query("cursorpos"), monitor(CANVAS)["y"]
        self.assertGreater(position["y"], canvas_top + 2000, "the pointer is on a real screen")
        self.assertFalse(monitor(CANVAS)["focused"])

    def test_without_a_screen_nothing_is_touched_and_the_end_waits_for_one(self) -> None:
        taken, elsewhere = Window(self, "away"), Window(self, "elsewhere")
        lua(f'hl.dispatch(hl.dsp.window.move({{ workspace = "2", follow = false, window = "address:{elsewhere.address}" }}))')
        time.sleep(0.3)
        screen = query("monitors")[0]["name"]
        back = f'hl.monitor({{ output = "{screen}", disabled = false, mode = "1920x1080@60", position = "0x0", scale = 1 }})'
        layout = physical_layout()
        channel = Channel(self)
        channel.hello()
        channel.take(taken)

        self.addCleanup(lua, back)
        lua(f'hl.monitor({{ output = "{screen}", disabled = true }})')
        wait_for(lambda: monitor(screen) is None, message="no screen")
        time.sleep(2)
        # Omarchy renumbers the workspaces that lost their screen into the canvas's block, and back later.
        kept = client(elsewhere.address)
        self.assertFalse(kept["floating"], "not placed as a new window")
        self.assertNotEqual(kept["workspace"]["id"], monitor(CANVAS)["activeWorkspace"]["id"])
        self.assertEqual([event for event in channel.events if event["event"] in ("opened", "gone")], [])

        channel.process.stdin.close()
        with self.assertRaises(subprocess.TimeoutExpired):
            channel.process.wait(3)
        lua(back)
        channel.process.wait(10)
        self.assertEqual((client(taken.address)["workspace"]["id"], client(elsewhere.address)["workspace"]["id"]), (1, 2))
        self.assertEqual(physical_layout(), layout)

    def test_a_key_held_by_a_killed_engine_is_released(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            built = Path(directory) / "diarchy-window-engine"
            subprocess.run([str(ROOT / "host/window-engine/build"), str(built)], check=True, timeout=300)
            channel = Channel(self)
            channel.hello()  # which tells Hyprland what to do with the keys of this engine
            window = engine.Window("held")
            self.addCleanup(window.close)
            window.ready()
            placement = channel.request("take", address=window.address, width=600, height=400, scale=1)["placement"]
            os.environ["DIARCHY_ENGINE"] = str(built)
            self.addCleanup(os.environ.pop, "DIARCHY_ENGINE")
            media = engine.Engine()
            self.addCleanup(media.close)
            stream = media.capture(placement)
            media.wait("V", stream)
            media.focus(stream, True)
            media.key(stream, 30, True)
            wait_for(lambda: len(window.text()) > 3, message="the key to repeat")
            media.quiet.set()
            media.process.kill()
            media.process.wait()
            time.sleep(0.5)
            length = len(window.text())
            time.sleep(1)
            self.assertEqual(len(window.text()), length, "it still repeats")
            channel.request("give", address=window.address)

    def test_media_becomes_the_engine_on_the_card_of_the_session(self) -> None:
        env = os.environ | {"DIARCHY_AGENT_DIR": str(ROOT / "host"), "DIARCHY_WINDOW_ENGINE": "/usr/bin/env"}
        printed = subprocess.run(["/usr/bin/python3", str(WINDOWS), "media"], capture_output=True, text=True, env=env,
                                 check=True, timeout=10).stdout.splitlines()
        values = dict(line.split("=", 1) for line in printed if "=" in line)
        self.assertEqual(values["HYPRLAND_INSTANCE_SIGNATURE"], os.environ["HYPRLAND_INSTANCE_SIGNATURE"])
        self.assertEqual(values["WAYLAND_DISPLAY"], os.environ["WAYLAND_DISPLAY"])
        driver = Path(f"/sys/class/drm/{Path(values['DIARCHY_RENDER_NODE']).name}/device/driver").resolve().name
        self.assertNotEqual(driver, "nvidia")
        with tempfile.TemporaryDirectory() as directory:
            engine = Path(directory) / "diarchy-window-engine"
            subprocess.run([str(ROOT / "host/window-engine/build"), str(engine)], check=True, timeout=300)
            env["DIARCHY_WINDOW_ENGINE"] = str(engine)
            running = subprocess.Popen(["/usr/bin/python3", str(WINDOWS), "media"], stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE, env=env)
            self.addCleanup(running.stdout.close)
            self.assertEqual(running.stdout.read(9)[4:], b"H\0\0\0\0")
            running.stdin.close()
            self.assertEqual(running.wait(10), 0)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--window"]:
        test_window(sys.argv[2])
    else:
        unittest.main(verbosity=2)
