from __future__ import annotations

import hashlib
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import uuid
from pathlib import Path

from tests.clipboard_fakes import WAIT, frame, wait_until
from tests.test_clipboard_bridge import BridgeCase

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "client" / "diarchy-pasteboard.swift"
SWIFTC = "/usr/bin/swiftc"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

# Writes and reads a named pasteboard, as another application would. It never touches the general pasteboard.
TOOL_SOURCE = textwrap.dedent(
    """\
    import AppKit

    let arguments = Array(CommandLine.arguments.dropFirst())
    let pasteboard = NSPasteboard(name: NSPasteboard.Name(arguments[0]))
    switch arguments[1] {
    case "write":
        pasteboard.clearContents()
        for pair in arguments.dropFirst(2) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let data = Data(base64Encoded: String(decoding: try! Data(contentsOf: URL(fileURLWithPath: parts[1])), as: UTF8.self))!
            pasteboard.setData(data, forType: NSPasteboard.PasteboardType(parts[0]))
        }
    case "read":
        guard let data = pasteboard.data(forType: NSPasteboard.PasteboardType(arguments[2])) else { exit(1) }
        FileHandle.standardOutput.write(data)
    case "image":
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let type: NSBitmapImageRep.FileType = arguments[2] == "tiff" ? .tiff : .png
        FileHandle.standardOutput.write(image.representation(using: type, properties: [:])!)
    case "release":
        pasteboard.releaseGlobally()
    default:
        exit(64)
    }
    """
)


class Helper:
    """A running helper; `frames` receives every (mime, payload) it writes."""

    def __init__(self, binary: Path, name: str, *arguments: str) -> None:
        self.process = subprocess.Popen(
            [str(binary), "--pasteboard", name, *arguments],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.frames: queue.Queue[tuple[str, bytes]] = queue.Queue()
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self) -> None:
        stream = self.process.stdout
        while True:
            header = stream.readline()
            if not header:
                return
            _, mime, digest, length = header.decode().split()
            payload = stream.read(int(length))
            assert hashlib.sha256(payload).hexdigest() == digest
            self.frames.put((mime, payload))

    def send(self, data: bytes) -> None:
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def next_frame(self, timeout: float = WAIT) -> tuple[str, bytes]:
        return self.frames.get(timeout=timeout)

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.reader.join(5)
        for stream in (self.process.stdin, self.process.stdout, self.process.stderr):
            stream.close()


@unittest.skipUnless(sys.platform == "darwin" and os.access(SWIFTC, os.X_OK), "needs macOS with swiftc")
class PasteboardHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.build = Path(tempfile.mkdtemp(prefix="diarchy-pasteboard-test."))
        cls.helper = cls.build / "diarchy-pasteboard"
        cls.tool = cls.build / "pbtool"
        (cls.build / "pbtool.swift").write_text(TOOL_SOURCE)
        for source, output in ((HELPER, cls.helper), (cls.build / "pbtool.swift", cls.tool)):
            subprocess.run([SWIFTC, "-framework", "AppKit", str(source), "-o", str(output)], check=True)

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.build, ignore_errors=True)

    def setUp(self) -> None:
        self.name = f"dev.diarchy.test.{uuid.uuid4().hex}"
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.temp = Path(temporary.name)
        self.addCleanup(self.tool_run, "release")

    def tool_run(self, *arguments: str) -> bytes:
        return subprocess.run(
            [str(self.tool), self.name, *arguments], check=True, stdout=subprocess.PIPE
        ).stdout

    def write(self, *items: tuple[str, bytes]) -> None:
        """Replace the named pasteboard with one item that offers these (type, data) pairs."""
        import base64

        pairs = []
        for index, (kind, data) in enumerate(items):
            path = self.temp / f"item{index}"
            path.write_bytes(base64.b64encode(data))
            pairs.append(f"{kind}={path}")
        self.tool_run("write", *pairs)

    def write_text(self, text: bytes, *marks: str) -> None:
        self.write(("public.utf8-plain-text", text), *[(mark, b"1") for mark in marks])

    def start(self, *arguments: str) -> Helper:
        helper = Helper(self.helper, self.name, *arguments)
        self.addCleanup(helper.close)
        return helper

    def start_watching(self) -> Helper:
        """A helper that is known to watch: it has reported one probe change. It reports nothing on start."""
        helper = self.start()
        deadline = 0
        while True:
            self.write_text(f"probe {deadline}".encode())
            try:
                helper.next_frame(timeout=1.0)
                break
            except queue.Empty:
                deadline += 1
                self.assertLess(deadline, 10, "the helper never reported a change")
        while not helper.frames.empty():
            helper.frames.get()
        return helper

    def test_a_text_copied_by_another_app_becomes_one_text_frame(self) -> None:
        helper = self.start_watching()
        self.write_text(b"line one\nline two \xc3\xbc")
        self.assertEqual(helper.next_frame(), ("text/plain", b"line one\nline two \xc3\xbc"))
        self.write_text(b"next")
        self.assertEqual(helper.next_frame(), ("text/plain", b"next"))

    def test_what_is_already_on_the_pasteboard_at_start_is_not_sent(self) -> None:
        self.write_text(b"old content")
        helper = self.start_watching()
        self.write_text(b"new content")
        self.assertEqual(helper.next_frame(), ("text/plain", b"new content"))

    def test_private_transient_and_generated_items_are_never_sent(self) -> None:
        helper = self.start_watching()
        for mark in (
            "org.nspasteboard.ConcealedType",
            "org.nspasteboard.TransientType",
            "org.nspasteboard.AutoGeneratedType",
        ):
            with self.subTest(mark=mark):
                self.write_text(b"hunter2", mark)
                # Nothing for the marked item; the next frame is the next normal copy.
                with self.assertRaises(queue.Empty):
                    helper.next_frame(timeout=0.8)
                self.write_text(f"after {mark}".encode())
                self.assertEqual(helper.next_frame(), ("text/plain", f"after {mark}".encode()))

    def test_text_wins_over_an_image_on_the_same_item(self) -> None:
        helper = self.start_watching()
        png = self.tool_run("image", "png")
        self.write(("public.png", png), ("public.utf8-plain-text", b"caption"))
        self.assertEqual(helper.next_frame(), ("text/plain", b"caption"))

    def test_a_png_is_sent_unchanged(self) -> None:
        helper = self.start_watching()
        png = self.tool_run("image", "png")
        self.write(("public.png", png))
        self.assertEqual(helper.next_frame(), ("image/png", png))

    def test_a_tiff_is_sent_as_png(self) -> None:
        helper = self.start_watching()
        self.write(("public.tiff", self.tool_run("image", "tiff")))
        mime, payload = helper.next_frame()
        self.assertEqual(mime, "image/png")
        self.assertTrue(payload.startswith(PNG_SIGNATURE))

    def test_text_over_one_mebibyte_is_not_sent(self) -> None:
        helper = self.start_watching()
        self.write_text(b"x" * (1024 * 1024 + 1))
        with self.assertRaises(queue.Empty):
            helper.next_frame(timeout=0.8)
        self.write_text(b"y" * (1024 * 1024))
        self.assertEqual(helper.next_frame(), ("text/plain", b"y" * (1024 * 1024)))

    def test_received_text_and_image_are_applied_and_not_sent_back(self) -> None:
        helper = self.start_watching()
        png = self.tool_run("image", "png")
        for mime, pasteboard_type, payload in (
            ("text/plain", "public.utf8-plain-text", b"from the host\n\xc3\xbc"),
            ("image/png", "public.png", png),
        ):
            with self.subTest(mime=mime):
                helper.send(frame(mime, payload))
                with self.assertRaises(queue.Empty):
                    helper.next_frame(timeout=0.8)
                self.assertEqual(self.tool_run("read", pasteboard_type), payload)
        self.write_text(b"local again")
        self.assertEqual(helper.next_frame(), ("text/plain", b"local again"))

    def test_an_unread_local_copy_is_sent_and_not_overwritten(self) -> None:
        # The timer is out of the way, so the incoming frame arrives before the helper has seen the local copy.
        helper = self.start("--interval-ms", "600000")
        helper.send(frame("text/plain", b"first"))
        for _ in range(100):
            if subprocess.run([str(self.tool), self.name, "read", "public.utf8-plain-text"],
                              stdout=subprocess.PIPE).stdout == b"first":
                break
        self.write_text(b"copied just now")
        helper.send(frame("text/plain", b"older remote text"))
        self.assertEqual(helper.next_frame(), ("text/plain", b"copied just now"))
        helper.send(frame("text/plain", b"older remote text 2"))
        for _ in range(100):
            current = self.tool_run("read", "public.utf8-plain-text")
            if current != b"copied just now":
                break
        self.assertEqual(current, b"older remote text 2")

    def test_the_helper_exits_when_its_input_closes(self) -> None:
        helper = self.start_watching()
        helper.process.stdin.close()
        self.assertEqual(helper.process.wait(timeout=WAIT), 0)


@unittest.skipUnless(sys.platform == "darwin" and os.access(SWIFTC, os.X_OK), "needs macOS with swiftc")
class LinkWithTheHelperTests(BridgeCase):
    """The real helper, bridge and host end, with a named pasteboard and a fake SSH and Wayland."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.build = Path(tempfile.mkdtemp(prefix="diarchy-link-test."))
        cls.helper = cls.build / "diarchy-pasteboard"
        cls.tool_binary = cls.build / "pbtool"
        (cls.build / "pbtool.swift").write_text(TOOL_SOURCE)
        for source, output in ((HELPER, cls.helper), (cls.build / "pbtool.swift", cls.tool_binary)):
            subprocess.run([SWIFTC, "-framework", "AppKit", str(source), "-o", str(output)], check=True)

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.build, ignore_errors=True)

    def setUp(self) -> None:
        super().setUp()
        self.name = f"dev.diarchy.test.{uuid.uuid4().hex}"
        self.addCleanup(subprocess.run, [str(self.tool_binary), self.name, "release"])
        wrapper = f"#!/bin/sh\necho $$ >'{self.root}/helper.pid'\nexec '{self.helper}' --pasteboard {self.name}\n"
        self.env["PASTEBOARD_BIN"] = str(self.tool("real-helper", wrapper))

    def mac_text(self) -> bytes | None:
        result = subprocess.run(
            [str(self.tool_binary), self.name, "read", "public.utf8-plain-text"], stdout=subprocess.PIPE
        )
        return result.stdout if result.returncode == 0 else None

    def mac_writes(self, *items: tuple[str, bytes]) -> None:
        import base64

        pairs = []
        for index, (kind, data) in enumerate(items):
            path = self.root / f"item{index}"
            path.write_bytes(base64.b64encode(data))
            pairs.append(f"{kind}={path}")
        subprocess.run([str(self.tool_binary), self.name, "write", *pairs], check=True)

    def test_copies_cross_and_password_items_stay_on_their_machine_also_after_a_reconnect(self) -> None:
        process = self.connected()
        for round_number in (1, 2):
            with self.subTest(round=round_number):
                mac = f"mac {round_number}".encode()
                host = f"host {round_number}".encode()
                self.mac_writes(("public.utf8-plain-text", mac))
                self.wait_host_text(mac)
                self.session.copy_text(host)
                wait_until(lambda: self.mac_text() == host, "the Mac did not get the host text")

                self.mac_writes(("public.utf8-plain-text", b"mac secret"), ("org.nspasteboard.ConcealedType", b"1"))
                self.session.copy_text(b"host secret", **{"x-kde-passwordManagerHint": b"secret"})
                time.sleep(1.0)
                self.assertEqual(self.mac_text(), b"mac secret")
                self.assertEqual(self.session.selection()["text/plain;charset=utf-8"], b"host secret")

                process.send_signal(signal.SIGUSR1)
                wait_until(lambda: len(self.session.watchers()) == round_number + 1, "no new session")
                self.wait_state("on")


if __name__ == "__main__":
    unittest.main()
