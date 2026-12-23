"""Small pictures of windows with `grim`, which captures one window whether or not a screen shows it."""
from __future__ import annotations

import asyncio
import os

from diarchy_host.common import resolve_bin

_TIMEOUT = 3.0
_QUALITY = "80"
# Start-of-frame markers of a JPEG: they carry the size.
_SOF = frozenset(range(0xC0, 0xD0)) - {0xC4, 0xC8, 0xCC}


def jpeg_size(data: bytes) -> tuple[int, int] | None:
    position = 2
    while position + 9 <= len(data) and data[position] == 0xFF:
        marker = data[position + 1]
        if marker in _SOF:
            height = int.from_bytes(data[position + 5:position + 7])
            width = int.from_bytes(data[position + 7:position + 9])
            return width, height
        position += 2 + int.from_bytes(data[position + 2:position + 4])
    return None


async def capture(identifier: str, factor: float, wayland: str) -> bytes | None:
    """A JPEG of the window `identifier`, `factor` times its size in pixels; `None` when there is none to be had."""
    try:
        process = await asyncio.create_subprocess_exec(
            resolve_bin("GRIM_BIN", "grim"), "-T", identifier, "-s", f"{factor:.6f}", "-t", "jpeg", "-q", _QUALITY, "-",
            stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            env=os.environ | {"WAYLAND_DISPLAY": wayland})
    except OSError:
        return None
    try:
        picture, _ = await asyncio.wait_for(process.communicate(), _TIMEOUT)
    except TimeoutError:
        return None
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
    return picture if process.returncode == 0 and picture else None
