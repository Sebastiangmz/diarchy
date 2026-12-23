"""Where each taken window was, on disk before it moves, and the lock that makes one process its owner."""
from __future__ import annotations

import asyncio
import fcntl
import json
import os
import signal
from pathlib import Path

_POLL, _PATIENCE = 0.05, 60  # 3 s for the owner to leave


def directory(runtime: Path) -> Path:
    return runtime / "diarchy"


class Journal:
    """`address -> where the window was`, in `windows.json`. Every change is written atomically before it returns.
    A file of another Hyprland is ignored: its windows are gone."""

    def __init__(self, runtime: Path, instance: str) -> None:
        self.path = directory(runtime) / "windows.json"
        self.instance = instance
        self.windows: dict[str, dict] = {}

    def load(self) -> None:
        try:
            content = json.loads(self.path.read_text())
        except FileNotFoundError:
            return
        except (OSError, ValueError):
            content = None
        if isinstance(content, dict) and content.get("instance") == self.instance:
            self.windows = {address: entry for address, entry in content.get("windows", {}).items()
                            if isinstance(entry, dict)}

    def put(self, address: str, entry: dict) -> None:
        self.windows[address] = entry
        self._write()

    def remove(self, address: str) -> None:
        if self.windows.pop(address, None) is not None:
            self._write()

    def _write(self) -> None:
        if not self.windows:
            self.path.unlink(missing_ok=True)
            return
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        temporary = self.path.with_suffix(".tmp")
        temporary.write_text(json.dumps({"instance": self.instance, "windows": self.windows}))
        os.replace(temporary, self.path)


async def own(runtime: Path, signal_to_owner: signal.Signals) -> int:
    """Take the lock of the journal, ending who holds it with `signal_to_owner`. The lock lasts as long as the
    returned file descriptor is open."""
    path = directory(runtime) / "windows.lock"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)
    signaled = False
    for attempt in range(2 * _PATIENCE):
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            pid = os.pread(descriptor, 20, 0).decode(errors="replace").strip()
            # An owner that does not leave hangs; the lock proves that the pid is still its own.
            if pid.isdigit() and (not signaled or attempt == _PATIENCE):
                _signal(int(pid), signal.SIGKILL if signaled else signal_to_owner)
                signaled = True
            await asyncio.sleep(_POLL)
    else:
        os.close(descriptor)
        raise TimeoutError("another diarchy-windows holds the windows and does not end")
    os.ftruncate(descriptor, 0)
    os.pwrite(descriptor, str(os.getpid()).encode(), 0)
    return descriptor


def _signal(pid: int, which: signal.Signals) -> None:
    try:
        os.kill(pid, which)
    except ProcessLookupError:
        pass
