"""Fakes shared by the clipboard link tests: CLIP2 frames, a process that speaks them, and a Wayland session."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import queue
import socket
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
from pathlib import Path

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
# Generous: the test machine can be very busy. A passing test never waits this long.
WAIT = 30.0


def frame(mime: str, payload: bytes) -> bytes:
    return f"CLIP2 {mime} {hashlib.sha256(payload).hexdigest()} {len(payload)}\n".encode() + payload


def wait_until(predicate, message: str, timeout: float = WAIT):
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value:
            return value
        if time.monotonic() > deadline:
            raise AssertionError(message)
        time.sleep(0.01)


class Peer:
    """The other end of a process that speaks CLIP2 on stdin/stdout. With `read=False` nothing is read until
    `start_reading`, which models a slow route."""

    def __init__(self, argv: list[str], env: dict[str, str], read: bool = True) -> None:
        self.process = subprocess.Popen(
            argv, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        self.frames: queue.Queue[tuple[str, bytes]] = queue.Queue()
        self.hello: queue.Queue[bytes] = queue.Queue()
        self.stderr = bytearray()
        self.threads = [threading.Thread(target=self._drain_stderr, daemon=True)]
        self.threads[0].start()
        if read:
            self.start_reading()

    def _drain_stderr(self) -> None:
        for line in self.process.stderr:
            self.stderr += line

    def start_reading(self) -> None:
        self.threads.append(threading.Thread(target=self._read, daemon=True))
        self.threads[-1].start()

    def _read(self) -> None:
        stream = self.process.stdout
        self.hello.put(stream.readline())
        while header := stream.readline():
            marker, mime, digest, length = header.decode().split()
            payload = stream.read(int(length))
            assert marker == "CLIP2" and hashlib.sha256(payload).hexdigest() == digest, header
            self.frames.put((mime, payload))

    def send(self, data: bytes) -> None:
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def next_frame(self, timeout: float = WAIT) -> tuple[str, bytes]:
        return self.frames.get(timeout=timeout)

    def close(self) -> None:
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        for thread in self.threads:
            thread.join(5)
        for stream in (self.process.stdin, self.process.stdout, self.process.stderr):
            try:
                stream.close()
            except OSError:
                pass


FAKE_WL_PASTE = """\
import base64, json, os, subprocess, sys, time
from pathlib import Path

root = Path(os.environ["FAKE_WL_DIR"])


def selection():
    try:
        return json.loads((root / "selection.json").read_text())
    except FileNotFoundError:
        return None


args = sys.argv[1:]
if args[0] == "--watch":
    (root / f"watcher-{os.getpid()}").write_text(os.environ.get("WAYLAND_DISPLAY", ""))
    compositor = root / os.environ.get("WAYLAND_DISPLAY", "")
    seen = None
    while True:
        if not compositor.exists() or os.getppid() == 1:
            sys.exit(1)
        current = selection()
        if current is not None and current["generation"] != seen:
            seen = current["generation"]
            first = next(iter(current["items"].values()), "")
            subprocess.run(args[1:], input=base64.b64decode(first), check=False)
        time.sleep(0.01)
current = selection()
if current is None:
    sys.exit(1)
if args == ["--list-types"]:
    print("\\n".join(current["items"]))
    sys.exit(0)
assert args[0] == "--no-newline" and args[1] == "--type", args
# A test can copy a password at the moment the text is read.
swap = root / "swap-on-read.json"
if swap.exists():
    os.replace(swap, root / "selection.json")
    current = selection()
data = current["items"].get(args[2])
if data is None:
    sys.exit(1)
sys.stdout.buffer.write(base64.b64decode(data))
"""

FAKE_WL_COPY = """\
import base64, json, os, sys, time
from pathlib import Path

root = Path(os.environ["FAKE_WL_DIR"])
args = sys.argv[1:]
assert args[:2] == ["--foreground", "--type"] and len(args) == 3, args
data = sys.stdin.buffer.read()
generation = time.time_ns()
temporary = root / f".copy-{os.getpid()}"
temporary.write_text(json.dumps({"generation": generation, "items": {args[2]: base64.b64encode(data).decode()}}))
os.replace(temporary, root / "selection.json")
with open(root / "wl-copy.log", "a") as log:
    log.write(f"{os.environ.get('WAYLAND_DISPLAY', '')} {args[2]}\\n")
with open(root / "wl-copy.pids", "a") as log:
    log.write(f"{os.getpid()}\\n")
# Serve until another selection replaces this one.
while (root / "selection.json").exists():
    if json.loads((root / "selection.json").read_text())["generation"] != generation:
        break
    time.sleep(0.02)
"""


class WaylandSession:
    """A fake compositor: a listening socket, fake `wl-paste`, `wl-copy` and `hyprctl`, and the current selection."""

    def __init__(self, socket_name: str = "wayland-1", up: bool = True) -> None:
        # A unix socket path is limited to about 100 bytes, so keep the directory short.
        self.temp = tempfile.TemporaryDirectory(prefix="wl.", dir="/tmp")
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.servers: dict[str, socket.socket] = {}
        self.generation = 0
        for name, body in (("wl-paste", FAKE_WL_PASTE), ("wl-copy", FAKE_WL_COPY)):
            self.tool(name, body)
        self.env = os.environ | {
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_WL_DIR": str(self.root),
            "XDG_RUNTIME_DIR": str(self.root),
            "WAYLAND_DISPLAY": socket_name,
        }
        self.hyprland(socket_name)
        if up:
            self.listen(socket_name)

    def tool(self, name: str, body: str) -> Path:
        path = self.bin / name
        path.write_text(f"#!{sys.executable}\n" + textwrap.dedent(body))
        path.chmod(0o755)
        return path

    def hyprland(self, socket_name: str) -> None:
        """`hyprctl instances -j` reports this socket."""
        instances = json.dumps([{"instance": "sig", "pid": 4242, "wl_socket": socket_name, "time": 1}])
        self.tool("hyprctl", f"print({instances!r})\n")

    def listen(self, socket_name: str) -> None:
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(self.root / socket_name))
        server.listen(16)
        self.servers[socket_name] = server

        def accept() -> None:
            while True:
                try:
                    server.accept()[0].close()
                except OSError:
                    return

        threading.Thread(target=accept, daemon=True).start()

    def stop_compositor(self, socket_name: str) -> None:
        self.servers.pop(socket_name).close()
        (self.root / socket_name).unlink()

    def selection_file(self, items: dict[str, bytes], name: str) -> None:
        self.generation += 1
        temporary = self.root / f".{name}"
        temporary.write_text(json.dumps({
            "generation": self.generation,
            "items": {kind: base64.b64encode(data).decode() for kind, data in items.items()},
        }))
        os.replace(temporary, self.root / name)

    def copy(self, items: dict[str, bytes]) -> None:
        """An application on the host takes the selection, offering these (type, data) pairs."""
        self.selection_file(items, "selection.json")

    def copy_text(self, text: bytes, **extra: bytes) -> None:
        self.copy({"text/plain;charset=utf-8": text, **extra})

    def selection(self) -> dict[str, bytes]:
        try:
            data = json.loads((self.root / "selection.json").read_text())
        except FileNotFoundError:
            return {}
        return {kind: base64.b64decode(value) for kind, value in data["items"].items()}

    def watchers(self) -> list[Path]:
        return sorted(self.root.glob("watcher-*"))

    def pids(self, name: str) -> list[int]:
        path = self.root / name
        return [int(line) for line in path.read_text().split()] if path.exists() else []

    def close(self) -> None:
        for server in self.servers.values():
            server.close()
        # Without its socket a fake watcher exits; wait for it, so nothing writes while the directory goes.
        for socket_path in self.root.glob("wayland-*"):
            socket_path.unlink()
        watchers = [int(path.name.split("-")[1]) for path in self.watchers()]
        wait_until(lambda: not any(alive(pid) for pid in watchers), "a fake watcher stayed")
        for pid in self.pids("wl-copy.pids"):
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass
            wait_until(lambda: not alive(pid), "a fake wl-copy stayed", timeout=10)
        self.temp.cleanup()


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True
