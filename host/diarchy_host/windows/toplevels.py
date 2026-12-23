"""The windows that can be captured: `ext_foreign_toplevel_list_v1`, asked over Hyprland's Wayland socket.

Hyprland leaves X11 override-redirect windows (menus, tooltips) out of this list, `hyprctl clients` does not mark them,
and neither the window engine nor grim can show one.
"""
from __future__ import annotations

import socket
import struct
from pathlib import Path

_INTERFACE = b"ext_foreign_toplevel_list_v1"
# The objects that this side creates, in the order it creates them. 1 is `wl_display`.
_DISPLAY, _REGISTRY, _FOUND, _LIST, _LISTED = 1, 2, 3, 4, 5
_IDENTIFIER = 4  # the event of a handle


def _words(*values: int) -> bytes:
    return struct.pack(f"={len(values)}I", *values)


def _string(value: bytes) -> bytes:
    return _words(len(value) + 1) + value + bytes(4 - len(value) % 4)


def _send(connection: socket.socket, target: int, opcode: int, arguments: bytes) -> None:
    connection.sendall(_words(target, (8 + len(arguments)) << 16 | opcode) + arguments)


def _until(stream, callback: int):
    """The events up to the answer of the `sync` that `callback` stands for."""
    while True:
        header = stream.read(8)
        if len(header) < 8:
            raise ConnectionError("the compositor closed the connection")
        target, word = struct.unpack("=II", header)
        body = stream.read((word >> 16) - 8)
        if target == callback:
            return
        if target == _DISPLAY and word & 0xFFFF == 0:
            raise ConnectionError("the compositor refused a request")
        yield target, word & 0xFFFF, body


def identifiers(path: Path, timeout: float) -> set[str]:
    """The `stableId` of every window that can be captured. Raises `OSError`."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection, connection.makefile("rb") as stream:
        connection.settimeout(timeout)
        connection.connect(str(path))
        _send(connection, _DISPLAY, 1, _words(_REGISTRY))  # get_registry
        _send(connection, _DISPLAY, 0, _words(_FOUND))  # sync
        name = None
        for target, opcode, body in _until(stream, _FOUND):
            if target == _REGISTRY and opcode == 0 and body[8:8 + len(_INTERFACE) + 1] == _INTERFACE + b"\0":
                name = struct.unpack_from("=I", body)[0]
        if name is None:
            raise ConnectionError("the compositor cannot list its windows")
        _send(connection, _REGISTRY, 0, _words(name) + _string(_INTERFACE) + _words(1, _LIST))  # bind
        _send(connection, _DISPLAY, 0, _words(_LISTED))
        found = set()
        for target, opcode, body in _until(stream, _LISTED):
            if target != _LIST and opcode == _IDENTIFIER:
                length = struct.unpack_from("=I", body)[0]
                found.add(body[4:4 + length - 1].decode())
        return found
