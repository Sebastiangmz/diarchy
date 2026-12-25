"""names.c, store.c, mount.c and reader.c of host/files, without Wayland: tests/lab/files_store.c drives them.

Needs Linux with a C compiler, fuse3 and `fusermount3`; no lab. On the host:

    python3 tests/lab/test_files_store.py

The behaviour tests run a build with the address and undefined-behaviour sanitizers.
"""
import collections
import errno
import os
import queue
import socket
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "host" / "files"
PARTS = ("names", "store", "mount", "reader")
SANITIZE = ("-fsanitize=address,undefined", "-fno-sanitize-recover=all")
HEADER = struct.Struct(">IBI")
RECORD = struct.Struct(">IIBBQqH")


def build(output: Path, flags: tuple) -> None:
    libraries = subprocess.run(["pkg-config", "--cflags", "--libs", "fuse3"], capture_output=True, text=True,
                               check=True).stdout.split()
    subprocess.run(
        ["cc", "-std=gnu17", "-D_GNU_SOURCE", "-g", "-Wall", "-Wextra", "-Werror", *flags, f"-I{SOURCES}",
         "-o", str(output), str(ROOT / "tests" / "lab" / "files_store.c"),
         *[str(SOURCES / f"{part}.c") for part in PARTS], *libraries, "-lpthread"],
        check=True)


def record(number: int, folder: int, name: bytes, size: int = 0, is_folder: bool = False, executable: bool = False,
           modified: int = 0, kind: int = None) -> bytes:
    kind = int(is_folder) if kind is None else kind
    return RECORD.pack(number, folder, kind, int(executable), size, modified, len(name)) + name


def abort_mounts(home: Path) -> None:
    """Ends every call that hangs on a FUSE mount below `home`, the harness's own too."""
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        fields = line.split()
        if fields[4].startswith(f"{home}/"):
            Path(f"/sys/fs/fuse/connections/{fields[2].split(':')[1]}/abort").write_text("1")


class Harness:
    def __init__(self, binary: Path, home: Path) -> None:
        # libfuse keeps names in memory that it maps itself, where the leak sanitizer does not look.
        ignored = binary.with_name("leaks-ignored")
        ignored.write_text("leak:libfuse3.so\n")
        options = f"suppressions={ignored}:print_suppressions=0"
        self.process = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        env={**os.environ, "HOME": str(home), "LSAN_OPTIONS": options})
        self.home = home
        self.replies = collections.defaultdict(queue.Queue)  # of each stream
        self.frames = queue.Queue()  # what `wire_send` got
        self.sending = threading.Lock()
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        assert self.reply() == "ready"

    def _read(self) -> None:
        stream = self.process.stdout
        while header := stream.read(HEADER.size):
            size, kind, number = HEADER.unpack(header)
            payload = stream.read(size)
            if chr(kind) == "=":
                self.replies[number].put(payload.decode("utf-8", "surrogateescape"))
            else:
                self.frames.put((chr(kind), number, payload))

    def send(self, kind: str, stream: int = 0, payload: bytes = b"") -> None:
        with self.sending:
            self.process.stdin.write(HEADER.pack(len(payload), ord(kind), stream) + payload)
            self.process.stdin.flush()

    def reply(self, stream: int = 0, timeout: float = 20) -> str:
        try:
            return self.replies[stream].get(timeout=timeout)
        except queue.Empty:
            abort_mounts(self.home)
            raise AssertionError("the harness hangs") from None

    def ask(self, command: str, data: bytes = b"", stream: int = 0) -> str:
        self.send("?", stream, command.encode() + b"\0" + data)
        return self.reply(stream)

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
        build(cls.binary, ("-O1", *SANITIZE))

    def setUp(self) -> None:
        self.home = Path(tempfile.mkdtemp(prefix="home-", dir=self.work))
        self.harness = Harness(self.binary, self.home)
        self.addCleanup(lambda: self.harness.close())

    def spawn(self, *command: str) -> subprocess.Popen:
        process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.reap, process)
        return process

    def reap(self, process: subprocess.Popen) -> None:
        process.kill()
        try:
            process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            abort_mounts(self.home)
            process.communicate()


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


def offer(items: bytes, mode: int = 0) -> bytes:
    return bytes([mode]) + items


class Transfer:
    """One transfer from the Mac, on a stream of the harness."""

    def __init__(self, harness: Harness, items: list, mode: int = 0, stream: int = 1) -> None:
        self.harness, self.stream = harness, stream
        self.answer = self.message("O", offer(b"".join(items), mode))

    def message(self, kind: str, payload: bytes) -> str:
        self.harness.send(kind, self.stream, payload)
        return self.harness.reply(self.stream)

    def entries(self, *records: bytes) -> str:
        return self.message("E", b"".join(records))

    def listed(self, left_out: int = 0, entries: int = 0, total: int = 0) -> str:
        return self.message("Y", struct.pack(">IQI", entries, total, left_out))

    def data(self, entry: int, offset: int, content: bytes) -> str:
        return self.message("D", struct.pack(">IQ", entry, offset) + content)

    def end(self, entry: int, complete: int = 1) -> str:
        return self.message("F", struct.pack(">IB", entry, complete))

    def file(self, entry: int, content: bytes) -> None:
        for offset in range(0, len(content), 65536):
            self.expect(self.data(entry, offset, content[offset:offset + 65536]))
        self.expect(self.end(entry))

    def ask(self, command: str) -> str:
        return self.harness.ask(command, stream=self.stream)

    def expect(self, answer: str) -> None:
        assert answer == "ok", answer

    def paths(self) -> list:
        """Where the items are in the mount, from the addresses that a drag gets."""
        uris = self.ask("uris")
        assert uris.endswith("\r\n"), uris
        return [Path(self.harness.ask("path", uri.encode())[1:]) for uri in uris[:-2].split("\r\n")]


def pattern(size: int, seed: int = 0) -> bytes:
    return bytes((seed + i * 31 + (i >> 9)) & 0xff for i in range(size))


class Reading(threading.Thread):
    """Reads a whole file in a thread, as a program that got its address does."""

    def __init__(self, path: Path) -> None:
        super().__init__(daemon=True)
        self.path, self.content, self.error, self.ended = path, b"", None, None
        self.start()

    def run(self) -> None:
        try:
            with open(self.path, "rb", buffering=0) as file:
                while part := file.read(1 << 16):
                    self.content += part
        except OSError as error:
            self.error = error.errno
        self.ended = time.monotonic()

    def waits(self, seconds: float = 0.3) -> bool:
        self.join(seconds)
        return self.is_alive()


def waits(process: subprocess.Popen, seconds: float = 0.3) -> bool:
    try:
        process.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        return True
    return False


MODIFIED = 1_600_000_000_123_456_789


class MountTest(HarnessTest):
    def setUp(self) -> None:
        super().setUp()
        self.mount = self.home / ".cache" / "diarchy" / "files"

    def test_a_read_waits_for_the_bytes_and_gets_all_of_them(self) -> None:
        content = pattern(3 * 65536 - 100)
        transfer = Transfer(self.harness, [record(1, 0, b"film.bin", size=len(content), modified=MODIFIED)])
        transfer.expect(transfer.answer)
        [path] = transfer.paths()
        self.assertEqual(path.parent.parent, self.mount)
        status = path.stat()
        self.assertEqual((status.st_size, status.st_mode & 0o7777, status.st_mtime_ns), (len(content), 0o644, MODIFIED))
        reading = Reading(path)
        for offset in range(0, len(content), 65536):
            self.assertTrue(reading.waits(0.1))
            transfer.expect(transfer.data(1, offset, content[offset:offset + 65536]))
        transfer.expect(transfer.end(1))
        transfer.expect(transfer.listed())
        reading.join(5)
        self.assertEqual((reading.error, reading.content), (None, content))
        self.assertEqual(transfer.ask("state"), f"{len(content)} 1 0")

    def test_a_folder_is_listed_once_the_list_is_complete(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"tree", is_folder=True), record(2, 0, b"a", size=1)])
        [tree, a] = transfer.paths()
        self.assertEqual(sorted(os.listdir(tree.parent)), ["a", "tree"])
        self.assertFalse((tree.parent / "absent").exists())
        listing = self.spawn("ls", "-A", str(tree))
        looking = self.spawn("stat", str(tree / "absent"))
        transfer.expect(transfer.entries(record(3, 1, b"first", size=3)))
        self.assertEqual((tree / "first").stat().st_size, 3, "a name that is known is there at once")
        self.assertTrue(waits(listing))
        self.assertTrue(waits(looking))
        transfer.expect(transfer.entries(record(4, 1, b"second", is_folder=True)))
        transfer.expect(transfer.listed(left_out=2))
        self.assertEqual(listing.communicate(timeout=5)[0], b"first\nsecond\n")
        self.assertIn(b"No such file", looking.communicate(timeout=5)[1])
        self.assertEqual(os.listdir(tree / "second"), [])
        self.assertEqual(transfer.ask("state"), "0 0 2")

    def test_a_copy_of_a_tree_that_is_arriving_is_the_tree(self) -> None:
        big = pattern(150_000, 3)
        files = {"run.sh": (b"#!/bin/sh\n", True), "empty": (b"", False), "Año #1 100%.txt": (b"a\n", False),
                 "-dash": (pattern(65536, 5), False), "sub/deep/big.bin": (big, False),
                 "e\u0301 " + "n" * 250: (b"long", False)}
        transfer = Transfer(self.harness, [record(1, 0, b"tree", is_folder=True, modified=MODIFIED)])
        [tree] = transfer.paths()
        copy = self.spawn("cp", "-a", str(tree), str(self.home / "copy"))
        folders = [record(2, 1, b"sub", is_folder=True, modified=MODIFIED),
                   record(3, 2, b"deep", is_folder=True, modified=MODIFIED),
                   record(4, 1, b"nothing", is_folder=True, modified=MODIFIED)]
        numbers = {}
        records = []
        for number, (name, (content, executable)) in enumerate(files.items(), start=5):
            numbers[name] = number
            records.append(record(number, 3 if "/" in name else 1, name.split("/")[-1].encode(), len(content),
                                  executable=executable, modified=MODIFIED + number))
        transfer.expect(transfer.entries(*folders, *records))
        self.assertTrue(waits(copy))
        transfer.expect(transfer.listed())
        for name, (content, _) in files.items():
            time.sleep(0.02)
            transfer.file(numbers[name], content)
        errors = copy.communicate(timeout=20)[1]
        self.assertEqual((copy.returncode, errors), (0, b""))
        for root in (tree, self.home / "copy"):
            found = sorted(str(path.relative_to(root)) for path in root.rglob("*"))
            self.assertEqual(found, sorted([*files, "sub", "sub/deep", "nothing"]))
            for name, (content, executable) in files.items():
                status = (root / name).stat()
                self.assertEqual((root / name).read_bytes(), content, name)
                self.assertEqual(status.st_mode & 0o7777, 0o755 if executable else 0o644, name)
                self.assertEqual(status.st_mtime_ns, MODIFIED + numbers[name], name)
            for name in ("", "sub", "sub/deep", "nothing"):
                status = (root / name).stat()
                self.assertEqual((status.st_mode & 0o7777, status.st_mtime_ns), (0o755, MODIFIED), name)

    def test_nothing_can_be_written_or_removed(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"a", size=1)])
        transfer.file(1, b"x")
        [path] = transfer.paths()
        for change in (lambda: path.unlink(), lambda: path.write_bytes(b"y"), lambda: path.rename(path.parent / "b"),
                       lambda: (path.parent / "new").mkdir(), lambda: path.chmod(0o600)):
            with self.assertRaises(OSError) as raised:
                change()
            self.assertEqual(raised.exception.errno, errno.EROFS)
        self.assertEqual(path.read_bytes(), b"x")

    def test_a_failure_ends_what_waits_and_leaves_what_is_complete(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"done", size=4), record(2, 0, b"half", size=200_000),
                                           record(3, 0, b"folder", is_folder=True)])
        done, half, folder = transfer.paths()
        transfer.file(1, b"done")
        transfer.expect(transfer.data(2, 0, bytes(65536)))
        reading = Reading(half)
        listing = self.spawn("ls", str(folder))
        self.assertTrue(reading.waits())
        self.assertTrue(waits(listing))
        started = time.monotonic()
        transfer.expect(transfer.ask("fail"))
        reading.join(5)
        self.assertEqual(reading.error, errno.EIO)
        self.assertLess(reading.ended - started, 0.1)
        self.assertEqual(reading.content, bytes(65536))
        self.assertIn(b"Input/output error", listing.communicate(timeout=5)[1])
        self.assertEqual(done.read_bytes(), b"done")

    def test_a_discard_ends_what_waits_and_takes_the_transfer_away(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"half", size=200_000), record(2, 0, b"f", is_folder=True)])
        half, folder = transfer.paths()
        reading = Reading(half)
        looking = self.spawn("stat", str(folder / "x"))
        self.assertTrue(reading.waits())
        started = time.monotonic()
        transfer.expect(transfer.ask("discard"))
        reading.join(5)
        self.assertEqual(reading.error, errno.EIO)
        self.assertLess(reading.ended - started, 0.1)
        looking.wait(timeout=5)
        self.assertEqual(os.listdir(self.mount), [])
        self.assertEqual(list((self.home / ".cache" / "diarchy" / "files.data").iterdir()), [])

    def test_many_waiting_reads_leave_the_mount_answering_and_can_be_stopped(self) -> None:
        # Large enough that the kernel reads ahead, which it does only so many times at once.
        size = 1 << 20
        transfer = Transfer(self.harness, [record(number, 0, f"f{number}".encode(), size=size) for number in range(1, 41)])
        paths = transfer.paths()
        readers = [self.spawn("cat", str(path)) for path in paths[1:]]
        self.assertTrue(waits(readers[-1], 1))
        transfer.file(1, pattern(size))
        reading = Reading(paths[0])
        self.assertFalse(reading.waits(3), "a complete file is held up by the unfinished ones")
        self.assertEqual(reading.content, pattern(size))
        started = time.monotonic()
        for reader in readers:
            reader.kill()
        for reader in readers:
            reader.wait(timeout=5)
        self.assertLess(time.monotonic() - started, 1)

    def test_a_killed_program_is_not_held_by_what_it_waits_for(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"folder", is_folder=True)])
        [folder] = transfer.paths()
        looking = self.spawn("stat", str(folder / "x"))
        listing = self.spawn("ls", str(folder))
        self.assertTrue(waits(looking))
        self.assertTrue(waits(listing))
        for process in (looking, listing):
            process.kill()
            process.wait(timeout=1)
        transfer.expect(transfer.entries(record(2, 1, b"x", size=0)))

    def test_thousands_of_small_files(self) -> None:
        count = 20_000
        transfer = Transfer(self.harness, [record(1, 0, b"many", is_folder=True)])
        [many] = transfer.paths()
        started = time.monotonic()
        for first in range(0, count, 1000):
            transfer.expect(transfer.entries(*[record(2 + i, 1, f"file {i:05d}.txt".encode(), size=100)
                                               for i in range(first, first + 1000)]))
        transfer.expect(transfer.listed())
        listed = time.monotonic()
        copy = self.spawn("cp", "-r", str(many), str(self.home / "copy"))
        for i in range(count):
            transfer.file(2 + i, pattern(100, i))
        arrived = time.monotonic()
        self.assertEqual(copy.wait(timeout=120), 0, copy.stderr.read())
        copied = time.monotonic()
        self.assertEqual(len(os.listdir(self.home / "copy")), count)
        for i in (0, 7, 9999, count - 1):
            self.assertEqual((self.home / "copy" / f"file {i:05d}.txt").read_bytes(), pattern(100, i))
        transfer.expect(transfer.ask("discard"))
        print(f"\n  20 000 files: listed {listed - started:.2f} s, data {arrived - listed:.2f} s, "
              f"cp done {copied - listed:.2f} s, discard {time.monotonic() - copied:.2f} s", file=sys.stderr)

    def test_items_with_the_same_name_arrive_side_by_side(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"a.txt", size=1), record(2, 0, b"a.txt", size=1),
                                           record(3, 0, b"d", is_folder=True)])
        transfer.expect(transfer.entries(record(4, 3, b"x", size=1), record(5, 3, b"x", size=1)))
        transfer.expect(transfer.listed())
        for number, content in ((1, b"1"), (2, b"2"), (4, b"4"), (5, b"5")):
            transfer.file(number, content)
        first, second, folder = transfer.paths()
        self.assertEqual((first.name, second.name), ("a.txt", "a 2.txt"))
        self.assertEqual((first.read_bytes(), second.read_bytes()), (b"1", b"2"))
        self.assertEqual({path.name: path.read_bytes() for path in folder.iterdir()}, {"x": b"4", "x 2": b"5"})

    def test_a_broken_peer_is_refused(self) -> None:
        item = record(1, 0, b"f", size=10)
        folder = record(2, 0, b"d", is_folder=True)
        cases = {
            "data for no entry": lambda t: t.data(9, 0, b"x"),
            "data for a folder": lambda t: t.data(2, 0, b"x"),
            "data out of order": lambda t: t.data(1, 5, b"x"),
            "data past the end": lambda t: t.data(1, 0, bytes(11)),
            "an end too early": lambda t: t.end(1),
            "a file the Mac could not read": lambda t: t.end(1, 0),
            "an entry in no folder": lambda t: t.entries(record(3, 9, b"x")),
            "an entry in a file": lambda t: t.entries(record(3, 1, b"x")),
            "an item among the entries": lambda t: t.entries(record(3, 0, b"x")),
            "a number twice": lambda t: t.entries(record(1, 2, b"x")),
            "a bad name": lambda t: t.entries(record(3, 2, b"..")),
            "a cut record": lambda t: t.entries(record(3, 2, b"x")[:-1]),
            "a cut list": lambda t: t.message("Y", bytes(15)),
            "data after it failed": lambda t: (t.ask("fail"), t.data(1, 0, b"x"))[1],
        }
        for what, broken in cases.items():
            with self.subTest(what):
                transfer = Transfer(self.harness, [item, folder])
                transfer.expect(transfer.answer)
                self.assertRegex(broken(transfer), "^err .+")
                transfer.expect(transfer.ask("discard"))
        for what, items in {"a bad name": [record(1, 0, b"a/b")], "no items": [], "number 0": [record(0, 0, b"a")],
                            "an item in a folder": [record(1, 5, b"a")], "a number twice": [item, item],
                            "too many": [record(i, 0, f"{i}".encode()) for i in range(1, 1002)],
                            "too big": [record(1, 0, b"a", size=1 << 62)],
                            "too big together": [record(i, 0, f"{i}".encode(), size=(1 << 64) - 1) for i in (1, 2)]
                            }.items():
            with self.subTest(what):
                self.assertRegex(Transfer(self.harness, items).answer, "^err .+")
                self.assertEqual(os.listdir(self.mount), [])
                self.assertEqual(list((self.home / ".cache" / "diarchy" / "files.data").iterdir()), [])

    def test_the_list_cannot_pass_the_limit_or_the_disk(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"d", is_folder=True)])
        self.assertRegex(transfer.entries(record(2, 1, b"huge", size=1 << 62)), "^err .*512 MB")
        transfer.ask("discard")
        transfer = Transfer(self.harness, [record(1, 0, b"d", is_folder=True)])
        for first in range(2, 100_000, 3000):
            transfer.expect(transfer.entries(*[record(i, 1, str(i).encode(), is_folder=True)
                                               for i in range(first, min(first + 3000, 100_001))]))
        self.assertRegex(transfer.entries(record(100_001, 1, b"one more", is_folder=True)), "^err .*100000")
        transfer.ask("discard")

    def test_a_kept_transfer_goes_after_a_day_once_it_is_over(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"a", size=1)])
        transfer.expect(transfer.ask("keep"))
        [delay] = transfer.ask("timers").split()
        self.assertAlmostEqual(int(delay), 24 * 3600 * 1000, delta=60_000)
        [path] = transfer.paths()
        self.assertTrue(path.exists(), "a transfer that is still arriving stays")
        transfer.file(1, b"x")
        transfer.expect(transfer.listed())
        self.assertEqual(path.read_bytes(), b"x")
        self.assertNotEqual(transfer.ask("timers"), "")
        self.assertEqual(os.listdir(self.mount), [])
        self.assertEqual(transfer.ask("timers"), "")

    def test_what_a_killed_run_left_is_taken_away(self) -> None:
        transfer = Transfer(self.harness, [record(1, 0, b"a", size=1)])
        Transfer(self.harness, [record(1, 0, b"b", size=1)], mode=1, stream=3)
        drop = self.home / "Drop" / "from-mac"
        (drop / "mine").write_text("mine")
        self.assertEqual(len(os.listdir(drop)), 2)
        self.harness.process.kill()
        self.harness.process.wait()
        with self.assertRaises(OSError):
            self.mount.stat()
        self.harness.reader.join()
        self.harness.process.stdin.close()
        self.harness.process.stdout.close()
        self.harness = Harness(self.binary, self.home)
        self.assertEqual(os.listdir(self.mount), [])
        self.assertEqual(os.listdir(self.home / ".cache" / "diarchy" / "files.data"), [])
        self.assertEqual(os.listdir(drop), ["mine"])


class DropTest(HarnessTest):
    def setUp(self) -> None:
        super().setUp()
        self.drop = self.home / "Drop" / "from-mac"
        self.mount = self.home / ".cache" / "diarchy" / "files"

    def shown(self) -> list:
        return sorted(name for name in os.listdir(self.drop) if not name.startswith("."))

    def arrive(self, mode: int, switch: str) -> None:
        """A tree into Drop, from the start (`mode` 1) or turned there `before`, `during` or `after` its arrival."""
        self.drop.mkdir(parents=True, exist_ok=True)
        (self.drop / "a.txt").write_text("old")
        transfer = Transfer(self.harness, [record(1, 0, b"a.txt", size=5, modified=MODIFIED),
                                           record(2, 0, b"tree", is_folder=True, modified=MODIFIED)], mode=mode)
        transfer.expect(transfer.answer)
        if switch == "before":
            transfer.expect(transfer.ask("to_drop"))
        transfer.expect(transfer.entries(record(3, 2, b"sub", is_folder=True, modified=MODIFIED),
                                         record(4, 3, b"big", size=100_000, executable=True, modified=MODIFIED)))
        content = pattern(100_000)
        transfer.expect(transfer.data(4, 0, content[:65536]))
        if switch == "during":
            transfer.expect(transfer.ask("to_drop"))
        transfer.expect(transfer.data(4, 65536, content[65536:]))
        transfer.expect(transfer.end(4))
        transfer.file(1, b"new a")
        self.assertEqual(self.shown(), ["a.txt"], "nothing half done is visible")
        transfer.expect(transfer.listed())
        if switch == "after":
            self.assertEqual(self.shown(), ["a.txt"])
            transfer.expect(transfer.ask("to_drop"))
        self.assertEqual(sorted(os.listdir(self.drop)), ["a 2.txt", "a.txt", "tree"])
        self.assertEqual(os.listdir(self.mount), [])
        self.assertEqual(transfer.ask("state"), "100005 1 0")
        self.assertEqual((self.drop / "a.txt").read_text(), "old")
        self.assertEqual((self.drop / "a 2.txt").read_bytes(), b"new a")
        self.assertEqual((self.drop / "tree" / "sub" / "big").read_bytes(), content)
        for name, mode_wanted in (("a 2.txt", 0o644), ("tree", 0o755), ("tree/sub", 0o755), ("tree/sub/big", 0o755)):
            status = (self.drop / name).stat()
            self.assertEqual((status.st_mode & 0o7777, status.st_mtime_ns), (mode_wanted, MODIFIED), name)
        transfer.expect(transfer.ask("discard"))
        self.assertEqual(sorted(os.listdir(self.drop)), ["a 2.txt", "a.txt", "tree"], "what arrived stays")
        self.assertEqual(os.listdir(self.home / ".cache" / "diarchy" / "files.data"), [])

    def test_into_drop_from_the_start(self) -> None:
        self.arrive(1, "")

    def test_turned_to_drop_before_the_data(self) -> None:
        self.arrive(0, "before")

    def test_turned_to_drop_during_the_data(self) -> None:
        self.arrive(0, "during")

    def test_turned_to_drop_after_the_data(self) -> None:
        self.arrive(0, "after")

    def test_drop_on_another_file_system(self) -> None:
        elsewhere = Path(tempfile.mkdtemp(prefix="diarchy-files-", dir="/dev/shm"))
        self.addCleanup(shutil.rmtree, elsewhere)
        self.assertNotEqual(elsewhere.stat().st_dev, self.home.stat().st_dev)
        (self.home / "Drop").mkdir()
        self.drop.symlink_to(elsewhere)
        for switch in ("during", "after"):
            with self.subTest(switch):
                self.arrive(0, switch)
                for name in os.listdir(elsewhere):
                    path = elsewhere / name
                    shutil.rmtree(path) if path.is_dir() else path.unlink()

    def test_a_transfer_that_fails_leaves_nothing_in_drop(self) -> None:
        for mode in (1, 0):
            with self.subTest(mode=mode):
                transfer = Transfer(self.harness, [record(1, 0, b"a", size=1), record(2, 0, b"b", size=1)], mode=mode)
                transfer.file(1, b"x")
                if mode == 0:
                    transfer.expect(transfer.ask("to_drop"))
                transfer.expect(transfer.ask("fail"))
                self.assertEqual(os.listdir(self.drop), [])
                self.assertRegex(transfer.ask("to_drop"), "^err .+")
                transfer.expect(transfer.ask("discard"))


def records(payload: bytes) -> list:
    found = []
    while payload:
        number, folder, kind, flags, size, modified, length = RECORD.unpack_from(payload)
        name = payload[RECORD.size:RECORD.size + length]
        found.append((number, folder, kind == 1, flags == 1, size, modified, name))
        payload = payload[RECORD.size + length:]
    return found


class Sent:
    """One transfer to the Mac, as the Mac takes it. Without `keep` the bytes are counted and thrown away."""

    def __init__(self, harness: Harness, uris: list, carry: bool = True, stream: int = 2, keep: bool = True) -> None:
        self.harness, self.stream, self.keep = harness, stream, keep
        self.list = "".join(f"{uri}\r\n" for uri in uris).encode()
        self.answer = harness.ask("send", bytes([carry]) + self.list, stream)
        self.entries, self.paths, self.data, self.sizes, self.ends = {}, {}, {}, {}, {}
        self.listed, self.taken, self.confirmed = None, 0, 0

    def add(self, found: list) -> None:
        for number, folder, is_folder, executable, size, modified, name in found:
            assert number == len(self.entries) + 1 and (not folder or self.entries[folder][0]), "a folder comes first"
            self.entries[number] = (is_folder, executable, size, modified)
            self.paths[number] = self.paths[folder] + "/" + name.decode() if folder else name.decode()
            self.data[number], self.sizes[number] = bytearray(), 0

    def next(self, timeout: float = 20) -> str:
        """Takes the next message in, and returns its type."""
        kind, stream, payload = self.harness.frames.get(timeout=timeout)
        assert stream == self.stream
        if kind == "O":
            self.mode = payload[0]
            self.add(records(payload[1:]))
        elif kind == "E":
            assert self.listed is None
            self.add(records(payload))
        elif kind == "Y":
            self.listed = struct.unpack(">IQI", payload)
        elif kind == "D":
            number, offset = struct.unpack_from(">IQ", payload)
            assert offset == self.sizes[number] and number not in self.ends and len(payload) - 12 <= 65536
            self.sizes[number] += len(payload) - 12
            if self.keep:
                self.data[number] += payload[12:]
            self.taken += len(payload) - 12
        else:
            number, complete = struct.unpack(">IB", payload)
            assert kind == "F" and number not in self.ends
            self.ends[number] = complete
        return kind

    def arrived(self, bytes_taken: int = None) -> bool:
        self.confirmed = self.taken if bytes_taken is None else bytes_taken
        self.harness.send("A", self.stream, struct.pack(">Q", self.confirmed))
        return self.harness.reply(self.stream) == "1"

    def complete(self) -> bool:
        return self.listed is not None and all(number in self.ends for number, entry in self.entries.items() if not entry[0])

    def receive(self) -> None:
        """Takes everything, confirming as the Mac does."""
        while not self.complete():
            self.next()
            if self.taken - self.confirmed >= 256 << 10:
                self.arrived()

    def files(self) -> dict:
        return {self.paths[n]: bytes(self.data[n]) for n, entry in self.entries.items() if not entry[0]}


class SendingTest(HarnessTest):
    def setUp(self) -> None:
        super().setUp()
        self.source = self.home / "source"
        self.source.mkdir()

    def write(self, name: str, content: bytes, mode: int = 0o644) -> Path:
        path = self.source / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        path.chmod(mode)
        os.utime(path, ns=(MODIFIED, MODIFIED))
        return path

    def uri(self, path: Path) -> str:
        return self.harness.ask("uri", os.fsencode(path))

    def nothing_more(self, seconds: float = 0.3) -> None:
        with self.assertRaises(queue.Empty):
            self.harness.frames.get(timeout=seconds)

    def test_a_drag_out_of_the_mount_does_not_wait_for_what_only_the_caller_brings(self) -> None:
        arriving = Transfer(self.harness, [record(1, 0, b"folder", is_folder=True)])
        [folder] = arriving.paths()
        arriving.expect(arriving.entries(record(2, 1, b"known", size=3)))
        (self.home / "shortcut").symlink_to(folder)
        absent = [self.uri(folder / "absent"), self.uri(self.home / "shortcut" / "other")]
        # Other programs wait in the same folder, one of them for the very same name.
        self.assertTrue(waits(self.spawn("stat", str(folder / "absent"))))
        self.assertTrue(waits(self.spawn("ls", str(folder))))
        self.assertEqual(self.spawn("stat", str(folder / "known")).wait(timeout=2), 0, "a listing holds nobody up")

        started = time.monotonic()
        self.assertRegex(Sent(self.harness, absent).answer, "^err .+")
        sent = Sent(self.harness, [self.uri(folder / "known"), *absent], stream=4)
        self.assertEqual(sent.answer, "ok")
        self.assertLess(time.monotonic() - started, 0.5)
        arriving.file(2, b"now")
        sent.receive()
        self.assertEqual((sent.files(), sent.listed), ({"known": b"now"}, (1, 3, 2)))

        arriving.expect(arriving.listed())
        again = Sent(self.harness, [self.uri(folder), self.uri(self.home / "shortcut" / "known")], stream=6)
        again.receive()
        self.assertEqual(again.files(), {"folder/known": b"now", "known": b"now"})

    def test_a_tree_arrives_as_it_is(self) -> None:
        names = ["Año #1 100%.txt", "An\u0303o.txt", "-dash", "n" * 255, "sub/deep/big.bin", "sub/empty"]
        contents = {name: pattern(150_000 if "big" in name else 0 if "empty" in name else 40, i)
                    for i, name in enumerate(names)}
        for name, content in contents.items():
            self.write("tree/" + name, content)
        self.write("tree/run.sh", b"#!/bin/sh\n", 0o700)
        contents["run.sh"] = b"#!/bin/sh\n"
        (self.source / "tree" / "nothing").mkdir()
        lone = self.write(" lone file ", b"alone")
        sent = Sent(self.harness, [self.uri(self.source / "tree") + "/", self.uri(lone)], carry=False)
        self.assertEqual(sent.answer, "ok")
        sent.receive()
        self.assertEqual(sent.mode, 1)
        self.assertEqual(sent.files(), {" lone file ": b"alone", **{"tree/" + n: c for n, c in contents.items()}})
        folders = {sent.paths[n] for n, entry in sent.entries.items() if entry[0]}
        self.assertEqual(folders, {"tree", "tree/sub", "tree/sub/deep", "tree/nothing"})
        for number, (is_folder, executable, size, modified) in sent.entries.items():
            path = sent.paths[number]
            if not is_folder:
                content = sent.files()[path]
                self.assertEqual((sent.ends[number], size, modified), (1, len(content), MODIFIED), path)
                self.assertEqual(executable, path == "tree/run.sh", path)
        self.assertEqual(sent.listed, (len(sent.entries), sum(map(len, sent.files().values())), 0))
        self.assertTrue(sent.arrived())
        self.assertEqual(self.harness.ask("originals", stream=2).encode(), sent.list)

    def test_links_and_what_is_not_a_file_are_left_out(self) -> None:
        self.write("folder/kept", b"k")
        folder = self.source / "folder"
        (folder / "link").symlink_to(self.write("outside", b"o"))
        (folder / "folder link").symlink_to(self.source)
        os.mkfifo(folder / "fifo")
        with socket.socket(socket.AF_UNIX) as server:
            os.chdir(folder)  # a socket's path is short
            try:
                server.bind("socket")
            finally:
                os.chdir(ROOT)
        Path(os.fsdecode(os.fsencode(folder) + b"/not \xff text")).write_bytes(b"")
        (self.source / "item link").symlink_to(folder)
        items = [self.uri(folder), self.uri(self.source / "item link"), self.uri(self.source / "gone"),
                 "sftp://example.org/a", "file:///dev/null", "file:///"]
        sent = Sent(self.harness, ["# a comment", *items])
        sent.receive()
        self.assertEqual(sent.files(), {"folder/kept": b"k"})
        self.assertEqual(len(sent.entries), 2)
        self.assertEqual(sent.listed, (2, 1, 5 + 5))
        only_links = Sent(self.harness, items[1:], stream=3)
        self.assertRegex(only_links.answer, "^err .+")
        self.nothing_more()

    def test_the_offer_is_there_at_once(self) -> None:
        uris = [self.uri(self.write(f"f{i}", b"x")) for i in range(100)]
        started = time.monotonic()
        sent = Sent(self.harness, uris)
        self.assertEqual(sent.next(), "O")
        self.assertLess(time.monotonic() - started, 0.05)
        sent.receive()
        self.assertEqual(len(sent.files()), 100)

    def test_no_more_than_the_window_is_on_the_way(self) -> None:
        content = pattern(5 << 20, 2)
        sent = Sent(self.harness, [self.uri(self.write("big", content)), self.uri(self.write("after", b"z"))])
        while sent.taken < 2 << 20:
            sent.next()
        self.nothing_more()
        self.assertEqual(sent.taken, 2 << 20)
        self.assertFalse(sent.arrived(1 << 20))
        while sent.taken < 3 << 20:
            sent.next()
        self.nothing_more()
        self.assertFalse(sent.arrived())
        sent.receive()
        self.assertEqual(sent.files(), {"big": content, "after": b"z"})
        self.assertFalse(sent.arrived(sent.taken - 1))
        self.assertTrue(sent.arrived())
        self.assertTrue(sent.arrived(), "it stays until it is freed")
        self.assertEqual(self.harness.ask("originals", stream=2).encode(), sent.list)

    def test_the_end_is_known_only_once_everything_is_queued(self) -> None:
        (self.source / "empty folder").mkdir()
        folders = Sent(self.harness, [self.uri(self.source / "empty folder")])
        while folders.listed is None:
            folders.next()
        self.assertTrue(folders.arrived(0))

        big = Sent(self.harness, [self.uri(self.write("big", bytes(3 << 20)))], stream=3)
        while big.taken < 2 << 20:
            big.next()
        self.assertFalse(big.arrived(), "all that was sent is there, but not all of the file")
        big.receive()
        self.assertTrue(big.arrived())

    def test_a_file_that_changes_is_not_complete(self) -> None:
        content = bytes(3 << 20)
        for change in ("grows", "shrinks"):
            with self.subTest(change):
                first, second = self.write("first", content), self.write("second", b"later")
                sent = Sent(self.harness, [self.uri(first), self.uri(second)], stream=2 if change == "grows" else 4)
                while sent.taken < 2 << 20:
                    sent.next()
                if change == "grows":
                    with open(first, "ab") as file:
                        file.write(b"more")
                else:
                    os.truncate(first, 1 << 20)
                second.write_bytes(b"other")
                sent.arrived()
                sent.receive()
                self.assertEqual(sent.ends, {1: 0, 2: 0})
                self.assertEqual(sent.data[2], b"", "a file that changed before its turn is not read")
                self.assertEqual(sent.taken, 3 << 20 if change == "grows" else 2 << 20)
                self.assertGreater(sent.listed[1], 0)
                self.assertTrue(sent.arrived(), "what was sent is what counts")

    def test_a_free_does_not_wait_for_a_read(self) -> None:
        arriving = Transfer(self.harness, [record(1, 0, b"slow", size=100_000)])
        [path] = arriving.paths()
        sent = Sent(self.harness, [self.uri(path)])  # reading it waits for bytes that are not there
        while sent.listed is None:
            sent.next()
        self.nothing_more()
        self.assertLess(int(self.harness.ask("unsend", stream=2)), 100)
        arriving.file(1, bytes(100_000))
        self.nothing_more()

    def test_too_much_is_refused(self) -> None:
        uri = self.uri(self.write("a", b"a"))
        self.assertRegex(Sent(self.harness, [uri] * 1001).answer, "^err .*1000")
        many = self.source / "many"
        many.mkdir()
        for i in range(100_001):
            os.close(os.open(many / str(i), os.O_CREAT, 0o644))
        sent = Sent(self.harness, [self.uri(many)])
        while len(sent.entries) <= 100_000:
            sent.next()
        self.assertEqual(len(sent.entries), 100_001)
        self.nothing_more()
        self.assertFalse(sent.arrived())


class BothDirectionsTest(unittest.TestCase):
    """2 GB to the host and 2 GB to the Mac at once, in a build without sanitizers, which take memory of their own."""

    SIZE = 2 << 30

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("fusermount3"), "needs Linux and FUSE")
    def test_two_gigabytes_each_way_in_less_than_50_megabytes(self) -> None:
        work = Path(tempfile.mkdtemp(prefix="files-store-", dir=ROOT))
        self.addCleanup(shutil.rmtree, work)
        build(work / "harness", ("-O2",))
        harness = Harness(work / "harness", work)
        self.addCleanup(harness.close)
        outgoing = work / "outgoing"
        with open(outgoing, "wb") as file:
            file.truncate(self.SIZE)

        started = time.monotonic()
        arriving = Transfer(harness, [record(1, 0, b"incoming", size=self.SIZE)])
        arriving.expect(arriving.listed())
        [path] = arriving.paths()
        reading = subprocess.Popen(["cmp", "-n", str(self.SIZE), str(path), "/dev/zero"])
        self.addCleanup(reading.kill)
        piece = bytes(65536)

        def push() -> None:
            for offset in range(0, self.SIZE, len(piece)):
                arriving.expect(arriving.data(1, offset, piece))
            arriving.expect(arriving.end(1))

        pushing = threading.Thread(target=push, daemon=True)
        pushing.start()
        sent = Sent(harness, [harness.ask("uri", os.fsencode(outgoing))], keep=False)
        sent.receive()
        self.assertEqual((sent.ends, sent.taken), ({1: 1}, self.SIZE))
        self.assertTrue(sent.arrived())
        pushing.join(120)
        self.assertEqual(reading.wait(timeout=120), 0)
        status = Path(f"/proc/{harness.process.pid}/status").read_text()
        [peak] = [int(line.split()[1]) for line in status.splitlines() if line.startswith("VmHWM:")]
        print(f"\n  2 GB each way in {time.monotonic() - started:.1f} s, peak resident memory {peak / 1024:.1f} MB",
              file=sys.stderr)
        self.assertLess(peak, 50 * 1024)


if __name__ == "__main__":
    unittest.main()
