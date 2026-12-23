"""`diarchy-windows control | media | restore`."""
from __future__ import annotations

import asyncio
import json
import os
import signal
import sys

from diarchy_host.windows import control, media
from diarchy_host.windows.hypr import HyprError, Hyprland, Instance, find_instance
from diarchy_host.windows.journal import Journal, own

USAGE = "usage: diarchy-windows control | media | restore"
NO_SESSION = "Nobody is logged in to Hyprland on the host."


def _fail(message: str) -> int:
    print(f"diarchy-windows: {message}", file=sys.stderr)
    return 1


def _control_without_session() -> int:
    """The first request learns why the channel ends."""
    try:
        request = json.loads(sys.stdin.readline())
    except ValueError:
        request = None
    if isinstance(request, dict) and type(request.get("id")) is int:
        error = {"code": "no_session", "message": NO_SESSION}
        print(json.dumps({"id": request["id"], "ok": False, "error": error}), flush=True)
    return _fail(NO_SESSION)


async def _restore(instance: Instance) -> None:
    # A running channel gives its windows back itself when it ends.
    descriptor = await own(instance.runtime, signal.SIGTERM)
    try:
        journal = Journal(instance.runtime, instance.signature)
        journal.load()
        control.Control(Hyprland(instance), journal, sys.stderr.fileno()).restore()
    finally:
        os.close(descriptor)


def main(argv: list[str]) -> int:
    if len(argv) != 1 or argv[0] not in ("control", "media", "restore"):
        print(USAGE, file=sys.stderr)
        return 64
    os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    instance = find_instance()
    if instance is None:
        return _control_without_session() if argv[0] == "control" else _fail(NO_SESSION)
    try:
        if argv[0] == "media":
            media.run(instance)
        elif argv[0] == "restore":
            asyncio.run(_restore(instance))
        else:
            asyncio.run(control.run(Hyprland(instance)))
    except FileNotFoundError as error:
        if argv[0] == "media":
            return _fail("The window engine is not installed. Install on the host again.")
        return _fail(str(error))
    except (HyprError, OSError, TimeoutError) as error:
        return _fail(str(error))
    return 0
