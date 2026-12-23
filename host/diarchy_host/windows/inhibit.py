"""Keeping the Host awake while a window is on the Mac, with one process that dies with its pipe.

`systemd-inhibit` holds logind's idle lock, which hypridle honours. Omarchy's own idle service does not ask logind; it
serves `org.freedesktop.ScreenSaver`, and an inhibit there lasts as long as the caller stays on the bus. So the program
that `systemd-inhibit` runs takes that inhibit and then waits for the end of its input.
"""
from __future__ import annotations

import subprocess

from diarchy_host.common import resolve_bin

_REASON = "Windows are shown on the Mac"
_HOLDER = f"""\
import sys
try:
    from gi.repository import Gio, GLib
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)
    bus.call_sync("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver", "org.freedesktop.ScreenSaver",
                  "Inhibit", GLib.Variant("(ss)", ("Diarchy", {_REASON!r})), None, Gio.DBusCallFlags.NONE, 2000, None)
except Exception:
    pass  # no such service here: logind's lock is what counts then
sys.stdin.read()
"""


class Inhibitor:
    def __init__(self) -> None:
        self.process: subprocess.Popen | None = None
        self.guarded = True

    def hold(self, wanted: bool) -> None:
        if not wanted:
            if self.process is not None:
                self._stop()
        elif self.process is None:
            self._start()
        elif self.process.poll() is not None:
            # The program ends by itself only when logind refused the lock; the other inhibit still counts.
            self.guarded = False
            self._stop()
            self._start()

    def _start(self) -> None:
        # The system's Python: it is the one that has PyGObject, which Diarchy requires.
        holder = [resolve_bin("PYTHON_BIN", "/usr/bin/python3"), "-c", _HOLDER]
        guarded = [resolve_bin("SYSTEMD_INHIBIT_BIN", "systemd-inhibit"), "--what=idle", "--who=Diarchy",
                   f"--why={_REASON}", "--mode=block", *holder]
        for command in (guarded, holder) if self.guarded else (holder,):
            try:
                self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                                stderr=subprocess.DEVNULL)
                return
            except OSError:
                self.process = None

    def _stop(self) -> None:
        process, self.process = self.process, None
        try:
            process.stdin.close()
        except BrokenPipeError:
            pass
        try:
            process.wait(1)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
