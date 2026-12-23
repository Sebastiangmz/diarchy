"""`diarchy-windows control` against a fake Hyprland: placement, the journal and every way the channel ends."""
from __future__ import annotations

import json
import signal
import subprocess
import sys
import time
import unittest

from tests.test_windows_support import ROOT, SCREENS, SIGNATURE, WINDOWS, Channel, WindowsCase, jpeg

VERSION = (ROOT / "host/VERSION").read_text().strip()


class HelloTests(WindowsCase):
    def test_every_hello_is_answered_and_followed_by_the_windows_even_without_any(self) -> None:
        channel = self.channel(hello=False)
        for screens in (SCREENS, [{"width": 2560, "height": 1440, "scale": 2}]):
            reply = channel.hello(screens)
            self.assertEqual((reply["protocol"], reply["agent_version"], reply["locked"], reply["streaming"]),
                             (1, VERSION, False, False))
            self.assertEqual(channel.event("windows", timeout=1)["windows"], [])
        # The new screens size the next canvas.
        self.hypr.add("0xa")
        channel.take("0xa")
        self.assertEqual((self.hypr.monitor("DIARCHY-W2")["width"], self.hypr.monitor("DIARCHY-W2")["height"]),
                         (5120, 2880))

    def test_nothing_but_hello_and_ping_before_hello(self) -> None:
        channel = self.channel(hello=False)
        self.assertEqual(channel.refused("give", address="0xa"), "usage")
        channel.request("ping")

    def test_bad_requests_are_refused_and_the_channel_goes_on(self) -> None:
        channel = self.channel()
        self.hypr.add("0xa")
        self.assertEqual(channel.refused("take", address="0xa; rm", width=1, height=1, scale=1), "usage")
        self.assertEqual(channel.refused("take", address="0xa", width="700", height=500, scale=2), "usage")
        self.assertEqual(channel.refused("take", address="0xa", width=700, height=500, scale=3), "usage")
        self.assertEqual(channel.refused("take", address="0xbeef", width=700, height=500, scale=2), "not_found")
        self.assertEqual(channel.refused("resize", address="0xa", width=700, height=500, scale=2), "not_found")
        self.assertEqual(channel.refused("fly"), "usage")
        channel.process.stdin.write(b"not json\n[1]\n")
        channel.request("ping")

    def test_the_windows_event_follows_changes_and_leaves_out_mac_windows(self) -> None:
        self.hypr.add("0xa", title="editor", tags=["terminal*"])
        self.hypr.add("0xb", **{"class": "diarchy-mac-window"})
        self.hypr.focus("0xa")
        channel = self.channel()
        [window] = channel.event("windows")["windows"]
        self.assertEqual(window, {
            "address": "0xa", "toplevel": "a", "class": "foot", "title": "editor", "workspace": "1",
            "monitor": "eDP-1", "width": 900, "height": 1000, "focused": True, "terminal": True, "taken": False})
        self.hypr.clients["0xa"]["title"] = "renamed"
        self.hypr.emit("windowtitlev2", "a,renamed")
        channel.event("windows", lambda event: event["windows"][0]["title"] == "renamed")
        self.hypr.locked = True  # no event tells that
        channel.event("windows", lambda event: event["locked"], timeout=8)

    def test_while_nothing_is_away_hyprland_is_left_alone(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        channel.event("windows")
        time.sleep(0.5)
        asked = len(self.hypr.requests)
        time.sleep(2)
        self.assertLess(len(self.hypr.requests) - asked, 10)
        channel.take("0xa")  # and is watched again as soon as a window is away
        self.hypr.locked = True
        channel.event("windows", lambda event: event["locked"], timeout=2)

    def test_a_title_that_keeps_changing_is_sent_once_a_second_and_the_rest_at_once(self) -> None:
        self.hypr.add("0xa", title="0")
        channel = self.channel()
        channel.event("windows")
        started, sent = time.monotonic(), []
        for number in range(1, 26):
            self.hypr.clients["0xa"]["title"] = str(number)
            self.hypr.emit("windowtitlev2", f"a,{number}")
            time.sleep(0.1)
        while not sent or sent[-1] != "25":
            sent.append(channel.event("windows")["windows"][0]["title"])
        self.assertLessEqual(len(sent), time.monotonic() - started + 1)
        self.hypr.add("0xb")
        self.hypr.emit("openwindow", "b,1,foot,window")
        before = time.monotonic()
        channel.event("windows", lambda event: len(event["windows"]) == 2)
        self.assertLess(time.monotonic() - before, 0.7)

    def test_x11_menus_and_tooltips_stay_on_the_host(self) -> None:
        self.hypr.add("0xa", xwayland=True, pid=70)
        channel = self.channel()
        channel.take("0xa")
        workspace = self.hypr.monitor("DIARCHY-W2")["activeWorkspace"]["id"]
        with self.hypr.lock:
            self.hypr.add("0xd", workspace=workspace, pid=70, xwayland=True, floating=True, size=[102, 89], at=[5, 5])
            self.hypr.unlisted.add("0xd")
        self.hypr.add("0xe", workspace=workspace, pid=70, xwayland=True, floating=True, size=[300, 200])
        self.hypr.emit("openwindow", f"e,{workspace},app,dialog")
        self.assertEqual(channel.event("opened")["window"]["address"], "0xe")
        listed = channel.event("windows", lambda event: any(w["address"] == "0xe" for w in event["windows"]))
        self.assertEqual(sorted(window["address"] for window in listed["windows"]), ["0xa", "0xe"])
        self.assertEqual(self.hypr.clients["0xd"]["at"], [5, 5], "not placed")
        self.assertEqual(channel.refused("take", address="0xd", width=100, height=90, scale=2), "not_found")

    def test_every_hello_and_reload_tells_hyprland_to_release_the_keys_of_a_dead_engine(self) -> None:
        channel = self.channel()
        option = ('eval hl.device({ name = "hl-virtual-keyboard-diarchy-window-engine", '
                  "release_pressed_on_close = true })")
        self.wait_for(lambda: self.hypr.commands.count(option) == 1, "the option")
        self.hypr.reload()
        self.wait_for(lambda: self.hypr.commands.count(option) == 2, "the option again")
        channel.request("ping")

    def test_a_refusal_after_a_reload_does_not_end_the_channel(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        channel.take("0xa")
        self.hypr.refusing = ["set_prop"]
        self.hypr.reload()
        self.wait_for(lambda: any("set_prop" in command for command in self.hypr.commands[-5:]), "the refused call")
        time.sleep(0.3)
        channel.request("ping")
        self.assertNotEqual(self.hypr.clients["0xa"]["monitor"], 0, "it stayed on the canvas")


class PlacementTests(WindowsCase):
    def test_a_taken_window_is_placed_in_the_corner_of_the_canvas(self) -> None:
        self.hypr.add("0xa", asked=[800, 600])
        self.hypr.add("0xb")
        self.hypr.focus("0xb")
        cursor = list(self.hypr.cursor)
        channel = self.channel()
        placement = channel.take("0xa")
        canvas = self.hypr.monitor("DIARCHY-W2")
        self.assertEqual((canvas["width"], canvas["height"], canvas["x"], canvas["y"], canvas["scale"]),
                         (2940, 1912, -1480, -20000, 2))
        self.assertEqual(placement, {
            "address": "0xa", "toplevel": "a", "output": "DIARCHY-W2", "x": -10 - 4 - 700, "y": -20000 + 956 - 4 - 500,
            "width": 700, "height": 500, "scale": 2})
        client = self.hypr.clients["0xa"]
        self.assertEqual((client["monitor"], client["floating"], client["props"]["no_anim"]), (canvas["id"], True, "1"))
        self.assertEqual((self.hypr.active, self.hypr.cursor), ("0xb", cursor))
        saved = self.hypr.journal_at_first_move["windows"]["0xa"]
        self.assertEqual((saved["workspace"], saved["floating"], saved["monitor"]), ("1", False, "eDP-1"))
        self.assertEqual(self.hypr.journal_at_first_move["instance"], SIGNATURE)

    def test_the_answer_has_the_size_the_window_really_has(self) -> None:
        self.hypr.add("0xa", min=[400, 300])
        channel = self.channel()
        small = channel.take("0xa", 100, 100)
        self.assertEqual((small["width"], small["height"]), (400, 300))
        self.assertEqual((small["x"] + small["width"], small["y"] + small["height"]), (-14, -20000 + 952))
        large = channel.request("resize", address="0xa", width=9000, height=9000, scale=2)["placement"]
        self.assertEqual((large["width"], large["height"]), (1466, 952))

    def test_a_window_that_moves_to_the_other_canvas_leaves_the_first_one_to_go(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel(_CANVAS_LINGERS=0.3)
        channel.take("0xa", scale=2)
        placement = channel.request("resize", address="0xa", width=700, height=500, scale=1)["placement"]
        self.assertEqual(placement["output"], "DIARCHY-W1")
        self.wait_for(lambda: self.canvases() == ["DIARCHY-W1"], "the empty canvas to go")
        channel.request("give", address="0xa")
        self.wait_for(lambda: not self.canvases(), "the last canvas to go")

    def test_give_puts_every_window_back_as_it_was(self) -> None:
        self.hypr.add("0x1")
        self.hypr.add("0x2", floating=True, at=[300, 200], size=[640, 480], pinned=True)
        self.hypr.add("0x3", floating=True, at=[50, 60], size=[500, 400])
        self.hypr.add("0x4", grouped=["0x4", "0x5"])
        self.hypr.add("0x5", grouped=["0x4", "0x5"])
        self.hypr.add("0x6", workspace=3, fullscreen=2, fullscreenClient=2)
        self.hypr.focus("0x1")
        addresses = ["0x2", "0x3", "0x4", "0x6"]
        before = {address: self.state(address) for address in addresses}
        channel = self.channel()
        for address in addresses:
            channel.take(address)
            client = self.hypr.clients[address]
            self.assertEqual((client["pinned"], client["grouped"], client["fullscreen"], client["fullscreenClient"]),
                             (False, [], 0, 0))
        self.assertEqual(self.hypr.active, "0x1")
        for address in [*addresses, "0x2"]:  # a second give of one window is fine
            channel.request("give", address=address)
        self.assertEqual({address: self.state(address) for address in addresses}, before)
        self.assertEqual(set(self.hypr.clients["0x2"]["props"].values()), {"unset"})
        self.assertEqual(self.hypr.active, "0x1")
        self.assertFalse(self.journal.exists())

    def test_a_workspace_that_went_comes_back_on_its_screen_not_on_the_canvas(self) -> None:
        self.hypr.add("0xa", workspace=4)
        channel = self.channel()
        channel.take("0xa")
        del self.hypr.workspaces[4]
        self.hypr.add("0xb")
        channel.take("0xb")
        self.hypr.focus("0xb")  # as the engine does: the canvas has the focus
        channel.request("give", address="0xa")
        self.assertEqual(self.hypr.workspaces[4], "eDP-1")
        self.assertEqual(self.hypr.clients["0xa"]["monitor"], 0)

    def test_resizing_leaves_the_focus_and_the_pointer_on_the_window(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        channel.take("0xa")
        self.hypr.focus("0xa")  # as the engine does before input
        cursor = list(self.hypr.cursor)
        channel.request("resize", address="0xa", width=600, height=400, scale=2)
        self.assertEqual((self.hypr.active, self.hypr.cursor), ("0xa", cursor))
        self.assertTrue(self.hypr.monitor("DIARCHY-W2")["focused"])

    def test_giving_back_the_focused_window_leaves_no_pointer_on_a_canvas(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        channel.take("0xa")
        self.hypr.focus("0xa")
        channel.request("give", address="0xa")
        self.assertEqual(self.hypr.cursor, [960, 540], "the middle of the screen")
        self.assertTrue(self.hypr.monitor("eDP-1")["focused"])

    def test_the_pointer_stays_with_the_window_the_mac_types_in(self) -> None:
        self.hypr.add("0xa")
        self.hypr.add("0xb")
        channel = self.channel()
        channel.take("0xa")
        channel.take("0xb")
        self.hypr.focus("0xb")
        cursor = list(self.hypr.cursor)
        channel.request("give", address="0xa")
        self.assertEqual((self.hypr.active, self.hypr.cursor), ("0xb", cursor))

    def test_without_a_screen_nothing_is_touched(self) -> None:
        self.hypr.add("0xa", pid=70)
        self.hypr.add("0xb", workspace=2, pid=70)
        self.hypr.add("0xc", workspace=3)
        channel = self.channel()
        channel.take("0xa")
        self.hypr.unplug()
        time.sleep(1.5)
        self.assertEqual([self.hypr.clients[a]["workspace"]["id"] for a in ("0xb", "0xc")], [2, 3])
        self.assertFalse(self.hypr.clients["0xb"]["floating"])
        self.assertEqual([event for event in channel.events if event.get("event") in ("opened", "gone")], [])
        self.hypr.plug()
        channel.request("give", address="0xa")
        self.assertEqual({a: c["monitor"] for a, c in self.hypr.clients.items()}, {"0xa": 0, "0xb": 0, "0xc": 0})

    def test_a_window_that_hyprland_will_not_move_back_is_tried_again(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        channel.take("0xa")
        self.hypr.refusing = ["follow = false"]
        self.assertEqual(channel.refused("give", address="0xa"), "hyprland")
        self.hypr.refusing = []
        self.wait_for(lambda: self.hypr.clients["0xa"]["monitor"] == 0, "the second try")
        self.wait_for(lambda: not self.journal.exists(), "nothing owed")

    def test_a_floating_window_keeps_its_place_on_a_screen_that_moved(self) -> None:
        self.hypr.add("0xa", floating=True, at=[100, 200], size=[300, 300])
        channel = self.channel()
        channel.take("0xa")
        with self.hypr.lock:
            self.hypr.monitor("eDP-1")["x"] = 2000
        channel.request("give", address="0xa")
        self.assertEqual(self.hypr.clients["0xa"]["at"], [2100, 200])

    def test_a_floating_window_of_a_screen_that_is_gone_is_centred(self) -> None:
        self.hypr.add("0xa", floating=True, at=[3000, 500], size=[300, 300])
        channel = self.channel()
        channel.take("0xa")
        journal = json.loads(self.journal.read_text())
        journal["windows"]["0xa"]["monitor"] = "DP-9"
        channel.process.kill()
        channel.process.wait()
        self.journal.write_text(json.dumps(journal))
        subprocess.run([sys.executable, str(WINDOWS), "restore"], env=self.env, check=True, timeout=10)
        self.assertEqual(self.hypr.clients["0xa"]["at"], [500, 300], "where the fake centres")

    def test_a_locked_host_or_streaming_refuses(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        self.hypr.locked = True
        take = {"address": "0xa", "width": 700, "height": 500, "scale": 2}
        self.assertEqual(channel.refused("take", **take), "locked")
        self.assertEqual(channel.refused("thumbnails", width=300), "locked")
        self.hypr.locked = False
        self.streaming.write_text("diarchy-display.service")  # it starts first; no look has seen it yet
        self.assertEqual(channel.refused("take", **take), "streaming")
        self.assertEqual(self.canvases(), [])

    def test_streaming_that_starts_sends_every_window_home(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        channel.take("0xa")
        self.streaming.touch()
        self.assertEqual(channel.event("gone", timeout=5), {"event": "gone", "address": "0xa", "reason": "moved"})
        self.assertEqual(self.hypr.clients["0xa"]["workspace"]["id"], 1)
        self.wait_for(lambda: not self.canvases(), "the canvas to go at once", 1)

    def test_a_window_that_closes_while_it_is_taken(self) -> None:
        channel = self.channel()
        for step in ("window.move({ workspace", "window.resize("):
            with self.subTest(step=step):
                self.hypr.add("0xa")
                self.hypr.closing = (step, "0xa")
                self.assertEqual(channel.refused("take", address="0xa", width=700, height=500, scale=2), "not_found")
                self.assertIsNone(self.hypr.closing, "it was closed at this step")
                channel.request("ping")
                self.assertFalse(self.journal.exists())

    def test_windows_that_leave_and_windows_that_appear(self) -> None:
        self.hypr.add("0xa", pid=70)
        self.hypr.add("0xb")
        channel = self.channel()
        channel.take("0xa")
        channel.take("0xb")
        canvas = self.hypr.monitor("DIARCHY-W2")
        workspace = canvas["activeWorkspace"]["id"]

        dialog = self.hypr.add("0xd", workspace=workspace, pid=70, floating=True, size=[300, 200])
        self.hypr.add("0xe", workspace=workspace, **{"class": "diarchy-mac-window"})
        self.hypr.focus("0xd")
        self.hypr.emit("openwindow", f"d,{workspace},foot,dialog")
        opened = channel.event("opened")
        self.assertEqual((opened["parent"], opened["window"]["address"], opened["window"]["taken"]),
                         ("0xa", "0xd", True))
        self.assertEqual((opened["placement"]["width"], opened["placement"]["height"]), (300, 200))
        self.assertEqual(dialog["at"], [opened["placement"]["x"], opened["placement"]["y"]])
        self.assertEqual(self.hypr.active, "0xd")
        self.assertEqual(self.hypr.clients["0xe"]["monitor"], 0, "a Mac window does not belong on a canvas")

        self.hypr.close_window("0xd")
        self.assertEqual(channel.event("gone"), {"event": "gone", "address": "0xd", "reason": "closed"})
        with self.hypr.lock:  # the user moves it away
            self.hypr._to_workspace("0xb", "1")
        self.hypr.emit("movewindowv2", "b,1,1")
        self.assertEqual(channel.event("gone"), {"event": "gone", "address": "0xb", "reason": "moved"})
        self.assertFalse(self.hypr.clients["0xb"]["floating"], "tiled as it was")
        self.assertEqual(list(json.loads(self.journal.read_text())["windows"]), ["0xa"])

    def test_fullscreen_on_the_canvas_keeps_the_size_and_tells_the_application(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        placement = channel.take("0xa")
        with self.hypr.lock:
            self.hypr._fullscreen("0xa", 2, 2)
        self.hypr.emit("fullscreen", "1")
        client = self.hypr.clients["0xa"]
        self.wait_for(lambda: client["fullscreen"] == 0, "no fullscreen drawn")
        self.assertEqual(client["fullscreenClient"], 2)
        self.assertEqual((client["at"], client["size"]), ([placement["x"], placement["y"]], [700, 500]))

    def test_a_reload_puts_the_canvas_and_the_shortcut_back(self) -> None:
        self.hypr.add("0xa")
        channel = self.channel()
        placement = channel.take("0xa")
        self.hypr.reload()
        canvas = self.hypr.monitor("DIARCHY-W2")
        self.wait_for(lambda: (canvas["x"], canvas["y"], canvas["scale"]) == (-1480, -20000, 2), "the canvas")
        self.wait_for(lambda: self.hypr.clients["0xa"]["at"] == [placement["x"], placement["y"]], "the window")
        self.wait_for(lambda: self.hypr.binds, "the shortcut")

    def test_the_older_syntax_does_the_same(self) -> None:
        self.hypr.lua = False
        self.hypr.add("0xa", floating=True, at=[10, 30], size=[600, 400], pinned=True)
        before = self.state("0xa")
        channel = self.channel()
        placement = channel.take("0xa")
        self.assertEqual((placement["width"], placement["height"], placement["x"]), (700, 500, -714))
        self.assertEqual(self.hypr.clients["0xa"]["props"]["border_size"], "0")
        self.assertEqual([bind["description"] for bind in self.hypr.binds], ["Diarchy: send window to the Mac"])
        channel.end()
        self.assertEqual(self.state("0xa"), before)
        self.assertEqual((self.canvases(), self.hypr.binds), ([], []))


class ShortcutTests(WindowsCase):
    def test_the_shortcut_sends_the_focused_window(self) -> None:
        self.hypr.add("0xa")
        self.hypr.add("0xb")
        channel = self.channel()
        self.wait_for(lambda: self.hypr.binds, "the bind")
        self.hypr.focus("0xa")
        self.hypr.emit("custom", "diarchy-send")
        self.assertEqual(channel.event("send"), {"event": "send", "address": "0xa"})
        channel.take("0xb")
        self.hypr.focus("0xb")
        self.hypr.emit("custom", "diarchy-send")  # it is on the Mac already
        self.hypr.focus("0xa")
        self.hypr.emit("custom", "diarchy-send")
        self.assertEqual(channel.event("send")["address"], "0xa")
        channel.end()
        self.assertEqual(self.hypr.binds, [])

    def test_a_combination_in_use_stays_with_its_owner(self) -> None:
        theirs = {"modmask": 65, "key": "h", "keycode": 0, "submap": "", "description": "theirs"}
        self.hypr.binds = [theirs]
        channel = self.channel()
        channel.request("ping")
        channel.end()
        self.assertEqual(self.hypr.binds, [theirs])


class EndingTests(WindowsCase):
    def taken(self, **timings: float) -> Channel:
        self.hypr.add("0xa")
        self.hypr.add("0xb", floating=True, at=[100, 100], size=[300, 300])
        self.before = {address: self.state(address) for address in self.hypr.clients}
        channel = self.channel(**timings)
        channel.take("0xa")
        channel.take("0xb")
        self.wait_for(lambda: self.inhibits(), "the inhibit")
        return channel

    def assert_all_home(self) -> None:
        self.assertEqual({address: self.state(address) for address in self.hypr.clients}, self.before)
        self.assertEqual(self.canvases(), [])
        self.assertFalse(self.journal.exists())
        self.assertEqual(self.hypr.binds, [])
        self.assertEqual(self.inhibits(), ["--what=idle --who=Diarchy --why=Windows are shown on the Mac", "released"])

    def test_the_end_of_the_input_in_the_middle_of_a_take(self) -> None:
        self.hypr.add("0xa")
        before = self.state("0xa")
        channel = self.channel()
        channel.post("take", address="0xa", width=700, height=500, scale=2)
        self.wait_for(lambda: self.hypr.journal_at_first_move is not None, "the move")
        channel.end()
        self.assertEqual(self.state("0xa"), before)
        self.assertEqual(self.canvases(), [])
        self.assertFalse(self.journal.exists())

    def test_the_end_of_the_input(self) -> None:
        channel = self.taken()
        self.assertLess(channel.end(), 3, "the Mac waits 4 s")
        self.assertEqual(channel.process.returncode, 0, channel.stderr())
        self.assert_all_home()

    def test_a_slow_picture_does_not_keep_the_program(self) -> None:
        self.tool("grim", "import time\ntime.sleep(30)", "GRIM_BIN")
        channel = self.taken()
        channel.post("thumbnails", width=300)
        channel.request("ping")
        self.assertLess(channel.end(), 3)
        self.assert_all_home()

    def test_signals(self) -> None:
        for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            with self.subTest(signal=number):
                self.hypr.clients.clear()
                (self.root / "inhibits").unlink(missing_ok=True)
                channel = self.taken()
                channel.process.send_signal(number)
                channel.process.wait(5)
                self.assert_all_home()

    def test_silence(self) -> None:
        channel = self.taken(_SILENCE_LIMIT=1.5)
        channel.process.wait(5)
        self.assert_all_home()

    def test_an_exception(self) -> None:
        channel = self.taken()
        channel.crash_expected = True
        self.hypr.broken = "clients"
        channel.process.wait(5)
        self.assertIn("KeyError", channel.stderr())
        self.assert_all_home()

    def test_one_refused_window_keeps_no_other_away_when_stderr_is_cut(self) -> None:
        for address in ("0xa", "0xb", "0xc"):
            self.hypr.add(address)
        channel = Channel(self, cut_stderr=True)
        channel.hello()
        for address in ("0xa", "0xb", "0xc"):
            channel.take(address)
        self.hypr.refusing = ['follow = false, window = "address:0xa"']
        channel.process.stdin.close()
        self.wait_for(lambda: all(self.hypr.clients[a]["monitor"] == 0 for a in ("0xb", "0xc")), "the others")
        self.hypr.refusing = []
        channel.process.wait(10)
        self.assertEqual(channel.process.returncode, 0)
        self.assertEqual(self.canvases(), [])
        self.assertFalse(self.journal.exists())

    def test_the_end_without_a_screen_waits_for_one(self) -> None:
        channel = self.taken()
        self.hypr.unplug()
        channel.process.stdin.close()
        with self.assertRaises(subprocess.TimeoutExpired):
            channel.process.wait(2)
        self.assertEqual(sorted(json.loads(self.journal.read_text())["windows"]), ["0xa", "0xb"])
        self.hypr.plug()
        channel.process.wait(5)
        self.assert_all_home()

    def test_a_new_channel_ends_the_wait_for_a_screen(self) -> None:
        old = self.taken()
        self.hypr.unplug()
        old.process.stdin.close()
        time.sleep(0.5)
        new = self.channel()
        old.process.wait(5)
        self.hypr.plug()
        new.take("0xa")
        new.end()
        self.assertEqual({address: self.state(address) for address in self.hypr.clients}, self.before)

    def test_restore_after_a_kill(self) -> None:
        channel = self.taken()
        channel.process.kill()
        channel.process.wait()
        self.assertEqual(sorted(json.loads(self.journal.read_text())["windows"]), ["0xa", "0xb"])
        restored = subprocess.run([sys.executable, str(WINDOWS), "restore"], env=self.env, capture_output=True,
                                  text=True, timeout=10)
        self.assertEqual((restored.returncode, restored.stdout), (0, ""), restored.stderr)
        self.wait_for(lambda: self.inhibits()[-1] == "released", "the holder to end with its pipe")
        self.assert_all_home()

    def test_restore_ends_a_running_channel(self) -> None:
        channel = self.taken()
        subprocess.run([sys.executable, str(WINDOWS), "restore"], env=self.env, check=True, timeout=10)
        channel.process.wait(5)
        self.assert_all_home()

    def test_a_new_channel_takes_over(self) -> None:
        old = self.taken()
        new = Channel(self, {"_UNCLAIMED_AFTER": 1.5})
        new.hello()
        old.process.wait(5)
        listed = new.event("windows")["windows"]
        self.assertEqual([window["taken"] for window in listed], [True, True], "nothing moved yet")
        new.take("0xa")
        self.wait_for(lambda: self.state("0xb") == self.before["0xb"], "the window that was not taken again")
        self.assertNotEqual(self.hypr.clients["0xa"]["monitor"], 0)
        new.end()
        self.assertEqual({address: self.state(address) for address in self.hypr.clients}, self.before)
        self.assertEqual(self.canvases(), [])

    def test_a_journal_of_another_hyprland_is_ignored(self) -> None:
        self.hypr.add("0xa", workspace=2)
        self.journal.parent.mkdir()
        self.journal.write_text(json.dumps({"instance": "before", "windows": {"0xa": {"toplevel": "a"}}}))
        channel = self.channel()
        self.assertFalse(channel.event("windows")["windows"][0]["taken"])
        channel.end()
        self.assertEqual(self.hypr.clients["0xa"]["workspace"]["id"], 2)


class PictureTests(WindowsCase):
    def grim(self, delay: float = 0) -> None:
        self.tool("grim", "import sys, time\nsys.path.insert(0, %r)\nfrom tests.test_windows_support import jpeg\n"
                  "time.sleep(%r)\nfactor = float(sys.argv[sys.argv.index('-s') + 1])\n"
                  "sys.stdout.buffer.write(jpeg(int(900 * factor), int(1000 * factor)))" % (str(ROOT), delay),
                  "GRIM_BIN")

    def test_one_picture_per_window_then_the_answer(self) -> None:
        self.grim()
        self.hypr.add("0xa")
        self.hypr.add("0xb")
        channel = self.channel()
        channel.request("thumbnails", width=300)
        pictures = [event for event in channel.events if event["event"] == "thumbnail"]
        self.assertEqual(sorted((event["address"], event["width"], event["height"]) for event in pictures),
                         [("0xa", 300, 333), ("0xb", 300, 333)])
        channel.events.clear()
        channel.request("thumbnails", width=4000, addresses=["0xb"])
        [picture] = [event for event in channel.events if event["event"] == "thumbnail"]
        self.assertEqual((picture["address"], picture["width"]), ("0xb", 900), "never enlarged")

    def test_slow_pictures_do_not_delay_a_take(self) -> None:
        self.grim(delay=2)
        self.hypr.add("0xa")
        channel = self.channel()
        pictures = channel.post("thumbnails", width=300)
        take = channel.post("take", address="0xa", width=700, height=500, scale=2)
        first = channel.answer(take)
        self.assertTrue(first["ok"])
        self.assertNotIn(pictures, [message.get("id") for message in channel.events])
        self.assertTrue(channel.answer(pictures)["ok"])

    def test_the_header_of_a_jpeg_gives_its_size(self) -> None:
        sys.path.insert(0, str(ROOT / "host"))
        self.addCleanup(sys.path.remove, str(ROOT / "host"))
        from diarchy_host.windows.thumbnails import jpeg_size

        self.assertEqual(jpeg_size(jpeg(640, 480)), (640, 480))
        self.assertIsNone(jpeg_size(b"\x89PNG\r\n\x1a\n0000000000"))


class IconTests(WindowsCase):
    PNG = b"\x89PNG\r\n\x1a\n"

    def setUp(self) -> None:
        super().setUp()
        data = self.root / "system-data"
        applications = data / "applications"
        applications.mkdir(parents=True)
        for name, body in {"org.example.Editor": "Icon=editor\nName=Editor\n",
                           "browser": "Icon=web\nStartupWMClass=Brave-browser\n"}.items():
            (applications / f"{name}.desktop").write_text(f"[Desktop Entry]\n{body}[Desktop Action x]\nIcon=no\n")
        theme = data / "icons/Fake"
        base = data / "icons/hicolor"
        for directory, name, content in ((theme / "48x48/apps", "editor", self.PNG + b"48"),
                                         (theme / "128x128/apps", "editor", self.PNG + b"128"),
                                         (base / "scalable/apps", "web", b"<svg/>")):
            directory.mkdir(parents=True)
            (directory / f"{name}.{'svg' if content.startswith(b'<') else 'png'}").write_bytes(content)
        self.tool("rsvg-convert", f"import sys\nsys.stdout.buffer.write({self.PNG!r} + sys.argv[2].encode())",
                  "RSVG_BIN")

    def icon(self, channel: Channel, application_class: str, size: int) -> bytes:
        import base64

        return base64.b64decode(channel.request("icon", size=size, **{"class": application_class})["png"])

    def test_the_icon_of_the_desktop_entry_in_the_best_size(self) -> None:
        channel = self.channel()
        self.assertEqual(self.icon(channel, "editor", 64), self.PNG + b"128")
        self.assertEqual(self.icon(channel, "editor", 32), self.PNG + b"48")
        self.assertEqual(self.icon(channel, "brave-browser", 64), self.PNG + b"64", "drawn from the SVG")
        self.assertEqual(channel.refused("icon", size=64, **{"class": "nothing"}), "not_found")


class MediaTests(WindowsCase):
    def setUp(self) -> None:
        super().setUp()
        self.tool("engine", "import os, sys\nfor key in sorted(os.environ):\n    print(f'{key}={os.environ[key]}')",
                  "DIARCHY_WINDOW_ENGINE")
        sysfs = self.root / "sys/class/drm"
        for number, (driver, boot) in enumerate((("nvidia", "0"), ("i915", "1"))):
            device = sysfs / f"card{number}/device"
            (device / f"drm/renderD{128 + number}").mkdir(parents=True)
            (device / "boot_vga").write_text(boot)
            (device / "driver").symlink_to(f"/sys/bus/pci/drivers/{driver}")
        self.proc = self.root / "proc"
        self.env.update(DIARCHY_SYSFS_ROOT=str(self.root / "sys"), DIARCHY_PROC_ROOT=str(self.proc))

    def media(self) -> dict[str, str]:
        result = subprocess.run([sys.executable, str(WINDOWS), "media"], env=self.env, capture_output=True, text=True,
                                timeout=10, check=True)
        return dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)

    def test_the_engine_gets_the_session_and_the_card(self) -> None:
        values = self.media()
        self.assertEqual((values["HYPRLAND_INSTANCE_SIGNATURE"], values["WAYLAND_DISPLAY"]), (SIGNATURE, "wayland-9"))
        self.assertEqual(values["DIARCHY_RENDER_NODE"], "/dev/dri/renderD129", "the boot card")

    def test_the_card_named_for_hyprland_wins(self) -> None:
        import os

        (self.proc / str(os.getpid())).mkdir(parents=True)
        (self.proc / str(os.getpid()) / "environ").write_bytes(b"A=1\0AQ_DRM_DEVICES=/dev/dri/card0:/dev/dri/card1\0")
        self.assertEqual(self.media()["DIARCHY_RENDER_NODE"], "/dev/dri/renderD128")

    def test_without_a_session_both_channels_say_so(self) -> None:
        self.tool("hyprctl", "print('[]')", "HYPRCTL_BIN")
        media = subprocess.run([sys.executable, str(WINDOWS), "media"], env=self.env, capture_output=True, text=True,
                               timeout=10)
        self.assertEqual((media.returncode, media.stdout), (1, ""))
        self.assertIn("Nobody is logged in", media.stderr)
        control = subprocess.run([sys.executable, str(WINDOWS), "control"], env=self.env, capture_output=True,
                                 text=True, timeout=10, input='{"id":1,"do":"hello","protocol":1,"screens":[]}\n')
        self.assertEqual(control.returncode, 1)
        self.assertEqual(json.loads(control.stdout)["error"]["code"], "no_session")

    def test_a_missing_engine_is_reported(self) -> None:
        self.env["DIARCHY_WINDOW_ENGINE"] = str(self.root / "nothing")
        result = subprocess.run([sys.executable, str(WINDOWS), "media"], env=self.env, capture_output=True, text=True,
                                timeout=10)
        self.assertEqual(result.returncode, 1)
        self.assertIn("The window engine is not installed", result.stderr)


if __name__ == "__main__":
    unittest.main()
