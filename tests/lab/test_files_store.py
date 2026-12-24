"""names.c, store.c, mount.c and reader.c of host/files, without Wayland: tests/lab/files_store.c drives them.

Needs Linux with a C compiler, fuse3 and `fusermount3`; no lab. On the host:

    python3 tests/lab/test_files_store.py

The behaviour tests run a build with the address and undefined-behaviour sanitizers.
"""
import os
import queue
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "host" / "files"
PARTS = ("names",)
SANITIZE = ("-fsanitize=address,undefined", "-fno-sanitize-recover=all")
HEADER = struct.Struct(">IBI")
RECORD = struct.Struct(">IIBBQqH")


def build(output: Path, flags: tuple) -> None:
    subprocess.run(
        ["cc", "-std=gnu17", "-D_GNU_SOURCE", "-O1", "-g", "-Wall", "-Wextra", "-Werror", *flags, f"-I{SOURCES}",
         "-o", str(output), str(ROOT / "tests" / "lab" / "files_store.c"),
         *[str(SOURCES / f"{part}.c") for part in PARTS], "-lpthread"],
        check=True)


def record(number: int, folder: int, name: bytes, size: int = 0, is_folder: bool = False, executable: bool = False,
           modified: int = 0, kind: int = None) -> bytes:
    kind = int(is_folder) if kind is None else kind
    return RECORD.pack(number, folder, kind, int(executable), size, modified, len(name)) + name


class Harness:
    def __init__(self, binary: Path, home: Path) -> None:
        self.process = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        env={**os.environ, "HOME": str(home)})
        self.replies = queue.Queue()
        self.frames = []
        self.arrived = threading.Condition()
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        assert self.reply() == "ready"

    def _read(self) -> None:
        stream = self.process.stdout
        while header := stream.read(HEADER.size):
            size, kind, number = HEADER.unpack(header)
            payload = stream.read(size)
            if chr(kind) == "=":
                self.replies.put(payload.decode("utf-8", "surrogateescape"))
            else:
                with self.arrived:
                    self.frames.append((chr(kind), number, payload))
                    self.arrived.notify_all()

    def send(self, kind: str, stream: int = 0, payload: bytes = b"") -> None:
        self.process.stdin.write(HEADER.pack(len(payload), ord(kind), stream) + payload)
        self.process.stdin.flush()

    def reply(self, timeout: float = 20) -> str:
        return self.replies.get(timeout=timeout)

    def ask(self, command: str, data: bytes = b"", stream: int = 0) -> str:
        self.send("?", stream, command.encode() + b"\0" + data)
        return self.reply()

    def close(self) -> None:
        self.process.stdin.close()
        status = self.process.wait(timeout=20)
        self.reader.join(timeout=20)
        self.process.stdout.close()
        assert status == 0, f"the harness ended with status {status}"


@unittest.skipUnless(sys.platform == "linux" and shutil.which("fusermount3"), "needs Linux and FUSE")
class HarnessTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.work = Path(tempfile.mkdtemp(prefix="files-store-", dir=ROOT))
        cls.addClassCleanup(shutil.rmtree, cls.work)
        cls.binary = cls.work / "harness"
        build(cls.binary, SANITIZE)

    def setUp(self) -> None:
        self.home = Path(tempfile.mkdtemp(prefix="home-", dir=self.work))
        self.harness = Harness(self.binary, self.home)
        self.addCleanup(self.harness.close)


class NamesTest(HarnessTest):
    def parse(self, data: bytes) -> tuple:
        lines = self.harness.ask("entries", data).split("\n")
        return lines[:-1], int(lines[-1])

    def test_a_record_cut_off_anywhere_is_refused_and_a_whole_one_comes_back(self) -> None:
        whole = record(7, 3, "Año #1.txt".encode(), size=5_000_000_000, executable=True, modified=-12345)
        self.assertEqual(self.parse(whole), (["7 3 0 1 5000000000 -12345 Año #1.txt"], len(whole)))
        for length in range(1, len(whole)):
            self.assertEqual(self.parse(whole[:length]), ([], 0), f"cut at {length}")
        longest = record(1, 0, b"x" * 255, is_folder=True)
        self.assertEqual(self.parse(longest + whole[:-1]), (["1 0 1 0 0 0 " + "x" * 255], len(longest)))

    def test_names_that_are_not_names_are_refused(self) -> None:
        bad = [b"", b".", b"..", b"a/b", b"/", b"a\0b", b"x" * 256, b"\xff", b"caf\xe9", b"\xc0\xaf", b"\xed\xa0\x80",
               b"\xf4\x90\x80\x80", b"\xe2\x82"]
        for name in bad:
            self.assertEqual(self.parse(record(1, 0, name)), ([], 0), name)
        self.assertEqual(self.parse(record(1, 0, b"a", kind=2)), ([], 0))
        for name in ("...", "..a", "-n", "é", "e\u0301", "\U0001f4c4"):
            self.assertEqual(len(self.parse(record(1, 0, name.encode()))[0]), 1, name)

    def test_addresses_go_there_and_back(self) -> None:
        names = ["plain.txt", "Año nuevo.txt", "An\u0303o.txt", "#1 100% sure?.txt", "-rf", "a;b=c&d[e].txt",
                 "new\nline", "\U0001f4c4.pdf", "n" * 255]
        for name in names:
            path = "/tmp/dir with space/" + name
            uri = self.harness.ask("uri", path.encode())
            self.assertRegex(uri, r"^file:///[A-Za-z0-9._~/%-]+$")
            self.assertEqual(self.harness.ask("path", uri.encode()), "=" + path)

    def test_only_local_file_addresses_have_a_path(self) -> None:
        self.assertEqual(self.harness.ask("path", b"file://localhost/tmp/a%20b"), "=/tmp/a b")
        self.assertEqual(self.harness.ask("path", f"file://{os.uname().nodename}/tmp/a".encode()), "=/tmp/a")
        self.assertEqual(self.harness.ask("path", b"file:///tmp/a%c3%b1"), "=/tmp/añ")
        for uri in ("", "file://", "file://localhost", "file:/tmp/a", "http://localhost/a", "/tmp/a",
                    "file://elsewhere.example.org/tmp/a", "file:///tmp/a%", "file:///tmp/a%2", "file:///tmp/a%zz",
                    "file:///tmp/a%00b", "file:///tmp/a%2Fb"):
            self.assertEqual(self.harness.ask("path", uri.encode()), "NULL", uri)

    def test_a_free_name_keeps_the_extension(self) -> None:
        taken = self.work / "taken"
        taken.mkdir()
        self.addCleanup(shutil.rmtree, taken)

        def free(name: str) -> str:
            return self.harness.ask("free", str(taken).encode() + b"\0" + name.encode())

        cases = {"a.txt": "a 2.txt", ".hidden": ".hidden 2", ".hidden.txt": ".hidden 2.txt",
                 "archive.tar.gz": "archive 2.tar.gz", "v 1.5 notes": "v 1.5 notes 2", "folder": "folder 2",
                 "trailing.": "trailing. 2"}
        for name, second in cases.items():
            self.assertEqual(free(name), name)
            (taken / name).touch()
            self.assertEqual(free(name), second)
        (taken / "a 2.txt").symlink_to("nowhere")
        self.assertEqual(free("a.txt"), "a 3.txt")

        longest = "ñ" * 125 + "x.txt"
        self.assertEqual(len(longest.encode()), 255)
        (taken / longest).touch()
        second = free(longest)
        self.assertEqual(second, "ñ" * 124 + " 2.txt")
        (taken / second).touch()
        all_extension = "a." + "b" * 253
        (taken / all_extension).touch()
        self.assertEqual(free(all_extension), "a." + "b" * 251 + " 2")


if __name__ == "__main__":
    unittest.main()
