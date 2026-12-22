from __future__ import annotations

import hashlib
import queue
import subprocess
import sys
import unittest
from pathlib import Path

from tests.clipboard_fakes import PNG_SIGNATURE, WAIT, Peer, WaylandSession, alive, frame, wait_until

ROOT = Path(__file__).resolve().parents[1]
REMOTE = ROOT / "host" / "diarchy-clipboard-remote"
HINT = "x-kde-passwordManagerHint"


class RemoteCase(unittest.TestCase):
    def setUp(self) -> None:
        self.session = self.make_session()
        self.addCleanup(self.session.close)

    def make_session(self) -> WaylandSession:
        return WaylandSession()

    def start(self, read: bool = True) -> Peer:
        peer = Peer([sys.executable, str(REMOTE), "--protocol", "2"], self.session.env, read=read)
        self.addCleanup(peer.close)
        return peer

    def connect(self) -> Peer:
        peer = self.start()
        self.assertEqual(peer.hello.get(timeout=WAIT), b"HELLO 2\n")
        wait_until(self.session.watchers, "the selection watcher did not start")
        return peer

    def assert_silent(self, peer: Peer) -> None:
        """Nothing is pending: the next frame is the one for a fresh marker copy."""
        self.marker = getattr(self, "marker", 0) + 1
        marker = f"marker {self.marker}".encode()
        self.session.copy_text(marker)
        self.assertEqual(peer.next_frame(), ("text/plain", marker))


class ProtocolTests(RemoteCase):
    def test_hello_comes_first_and_the_selection_at_connect_time_is_not_sent(self) -> None:
        self.session.copy_text(b"already there")
        peer = self.connect()
        self.assert_silent(peer)

    def test_a_new_copy_is_sent_once(self) -> None:
        peer = self.connect()
        self.session.copy_text(b"line one\nline two \xc3\xbc")
        self.assertEqual(peer.next_frame(), ("text/plain", b"line one\nline two \xc3\xbc"))
        self.assert_silent(peer)
        # The log holds sizes only: a digest would let a reader confirm a guess of a short secret.
        self.assertNotIn(hashlib.sha256(b"line one\nline two \xc3\xbc").hexdigest()[:8].encode(), bytes(peer.stderr))

    def test_copying_again_what_was_selected_at_connect_time_sends_it(self) -> None:
        self.session.copy_text(b"already there")
        peer = self.connect()
        self.assert_silent(peer)
        self.session.copy_text(b"already there")
        self.assertEqual(peer.next_frame(), ("text/plain", b"already there"))

    def test_a_password_manager_item_never_crosses(self) -> None:
        peer = self.connect()
        self.session.copy_text(b"hunter2", **{HINT: b"secret"})
        self.assert_silent(peer)
        self.session.copy({"image/png": PNG_SIGNATURE + b"secret", HINT: b"secret"})
        self.assert_silent(peer)
        self.assertNotIn(b"hunter2", bytes(peer.stderr))

    def test_a_password_copied_while_the_selection_is_read_never_crosses(self) -> None:
        peer = self.connect()
        self.session.selection_file({"text/plain;charset=utf-8": b"hunter2", HINT: b"secret"}, "swap-on-read.json")
        self.session.copy_text(b"harmless")
        wait_until(lambda: not (self.session.root / "swap-on-read.json").exists(), "the text was never read")
        with self.assertRaises(queue.Empty):
            peer.next_frame(timeout=1.0)
        self.session.copy_text(b"next")
        self.assertEqual(peer.next_frame(), ("text/plain", b"next"))

    def test_an_image_is_sent_as_png_and_text_wins_over_it(self) -> None:
        peer = self.connect()
        png = PNG_SIGNATURE + bytes(range(256))
        self.session.copy({"text/html": b"<img>", "image/png": png})
        self.assertEqual(peer.next_frame(), ("image/png", png))
        self.session.copy({"image/png": png, "UTF8_STRING": b"caption"})
        self.assertEqual(peer.next_frame(), ("text/plain", b"caption"))

    def test_oversized_text_bad_png_and_other_types_are_not_sent(self) -> None:
        peer = self.connect()
        for items in (
            {"text/plain": b"x" * (1024 * 1024 + 1)},
            {"image/png": b"GIF89a not a png"},
            {"text/plain": b"\xff\xfe"},
            {"text/uri-list": b"file:///tmp/a"},
        ):
            with self.subTest(kind=next(iter(items))):
                self.session.copy(items)
                self.assert_silent(peer)
        self.session.copy({"text/plain": b"y" * (1024 * 1024)})
        self.assertEqual(peer.next_frame(), ("text/plain", b"y" * (1024 * 1024)))

    def test_received_frames_are_copied_with_their_type_and_not_sent_back(self) -> None:
        peer = self.connect()
        png = PNG_SIGNATURE + b"pixels"
        for mime, payload in (("text/plain", b"from the Mac\n"), ("image/png", png)):
            with self.subTest(mime=mime):
                peer.send(frame(mime, payload))
                wait_until(lambda: self.session.selection() == {mime: payload}, f"{mime} was not copied")
                self.assert_silent(peer)

    def test_frames_received_in_a_row_are_not_echoed(self) -> None:
        peer = self.connect()
        peer.send(b"".join(frame("text/plain", f"remote {number}".encode()) for number in range(5)))
        wait_until(lambda: self.session.selection().get("text/plain") == b"remote 4", "the last frame was not copied")
        self.assert_silent(peer)

    def test_replaced_wl_copy_processes_do_not_pile_up(self) -> None:
        peer = self.connect()
        for number in range(4):
            text = f"copy {number}".encode()
            peer.send(frame("text/plain", text))
            wait_until(lambda: self.session.selection().get("text/plain") == text, f"{text} was not copied")
        wait_until(lambda: len([pid for pid in self.session.pids("wl-copy.pids") if alive(pid)]) <= 1, "stale wl-copy")

    def test_a_big_image_on_a_slow_route_does_not_block_the_other_direction(self) -> None:
        peer = self.start(read=False)
        wait_until(self.session.watchers, "the selection watcher did not start")
        big = PNG_SIGNATURE + b"\0" * (8 * 1024 * 1024)
        self.session.copy({"image/png": big})
        peer.send(frame("text/plain", b"text from the Mac"))
        wait_until(
            lambda: self.session.selection().get("text/plain") == b"text from the Mac",
            "the incoming text waited for the outgoing image",
        )
        peer.start_reading()
        self.assertEqual(peer.hello.get(timeout=WAIT), b"HELLO 2\n")

    def test_closing_the_connection_ends_the_watcher_and_keeps_the_copied_text(self) -> None:
        peer = self.connect()
        peer.send(frame("text/plain", b"stays on the host"))
        wait_until(lambda: self.session.selection().get("text/plain") == b"stays on the host", "not copied")
        watcher = int(self.session.watchers()[0].name.split("-")[1])
        peer.process.stdin.close()
        self.assertEqual(peer.process.wait(timeout=WAIT), 0)
        wait_until(lambda: not alive(watcher), "wl-paste --watch outlived the connection")
        self.assertTrue(alive(self.session.pids("wl-copy.pids")[-1]), "the host clipboard was wiped")

    def test_a_bridge_of_the_first_protocol_is_refused(self) -> None:
        result = subprocess.run(
            [sys.executable, str(REMOTE), "--poll-ms", "200"],
            env=self.session.env, input=b"", capture_output=True, timeout=WAIT,
        )
        self.assertEqual(result.returncode, 2)
        self.assertEqual(result.stdout, b"")


class WaylandSessionTests(RemoteCase):
    def make_session(self) -> WaylandSession:
        return WaylandSession(up=False)

    def test_hello_waits_for_the_wayland_session_and_finds_its_socket(self) -> None:
        peer = self.start()
        with self.assertRaises(queue.Empty):
            peer.hello.get(timeout=0.5)
        self.session.hyprland("wayland-2")
        self.session.listen("wayland-2")
        self.assertEqual(peer.hello.get(timeout=WAIT), b"HELLO 2\n")
        peer.send(frame("text/plain", b"hello"))
        wait_until(lambda: self.session.selection().get("text/plain") == b"hello", "not copied")
        self.assertEqual((self.session.root / "wl-copy.log").read_text().split()[0], "wayland-2")
        self.assertIn(b"host clipboard unavailable", bytes(peer.stderr))

    def test_a_compositor_that_goes_away_ends_the_session(self) -> None:
        self.session.listen("wayland-1")
        peer = self.connect()
        self.session.stop_compositor("wayland-1")
        self.assertNotEqual(peer.process.wait(timeout=WAIT), 0)

    def test_a_restarted_compositor_is_watched_again(self) -> None:
        self.session.listen("wayland-1")
        peer = self.connect()
        self.session.hyprland("wayland-2")
        self.session.listen("wayland-2")
        self.session.stop_compositor("wayland-1")
        # The watcher of the old socket ends; the next one must find the new socket.
        wait_until(
            lambda: any(path.read_text() == "wayland-2" for path in self.session.watchers()),
            f"no watcher for the new Wayland socket: {bytes(peer.stderr)}",
        )
        self.session.copy_text(b"after the restart")
        self.assertEqual(peer.next_frame(), ("text/plain", b"after the restart"))


if __name__ == "__main__":
    unittest.main()
