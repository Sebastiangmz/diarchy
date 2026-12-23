"""version_proxy.py UPSTREAM LISTEN: a Wayland proxy that lowers the version of each bind to what UPSTREAM offers.

Hyprland's nested backend binds a newer xdg_wm_base than a wlroots compositor has, which the parent answers by closing
the connection. Both names are sockets in XDG_RUNTIME_DIR.
"""
import os
import socket
import struct
import sys
import threading


def inspect(message: bytearray, offered: dict, from_client: bool) -> None:
    """Remember wl_registry.global events, clamp wl_registry.bind requests. Both are opcode 0: name, interface, version."""
    if struct.unpack_from("=I", message, 4)[0] & 0xFFFF or len(message) < 20:
        return
    name, length = struct.unpack_from("=II", message, 8)
    end = 16 + (length + 3 & ~3)
    if not 1 < length <= 128 or end + 4 > len(message) or message[16 + length - 1]:
        return
    try:
        interface = message[16:16 + length - 1].decode("ascii")
    except UnicodeDecodeError:
        return
    version = struct.unpack_from("=I", message, end)[0]
    if from_client:
        limit = offered.get((name, interface))
        if limit is not None and version > limit:
            struct.pack_into("=I", message, end, limit)
    elif len(message) == end + 4 and interface.replace("_", "").isalnum():
        offered[(name, interface)] = version


def pump(source: socket.socket, target: socket.socket, offered: dict, from_client: bool) -> None:
    buffer, held = b"", []
    while True:
        try:
            data, fds, _, _ = socket.recv_fds(source, 65536, 64)
        except OSError:
            break
        if not data:
            break
        held += fds
        buffer += data
        out, position = bytearray(), 0
        while len(buffer) - position >= 8:
            size = struct.unpack_from("=I", buffer, position + 4)[0] >> 16
            if size < 8 or len(buffer) - position < size:
                break
            message = bytearray(buffer[position:position + size])
            position += size
            inspect(message, offered, from_client)
            out += message
        buffer = buffer[position:]
        if out:
            try:
                socket.send_fds(target, [bytes(out)], held)
            except OSError:
                break
            for fd in held:
                os.close(fd)
            held = []
    for end in (source, target):
        try:
            end.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def main(upstream_name: str, listen_name: str) -> None:
    runtime = os.environ["XDG_RUNTIME_DIR"]
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(os.path.join(runtime, listen_name))
    listener.listen(8)
    while True:
        client, _ = listener.accept()
        upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        upstream.connect(os.path.join(runtime, upstream_name))
        offered: dict = {}
        threading.Thread(target=pump, args=(client, upstream, offered, True), daemon=True).start()
        threading.Thread(target=pump, args=(upstream, client, offered, False), daemon=True).start()


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
