"""The ports Sunshine binds (base port 47989), and their reservation against the host's own connections.

A program that connects somewhere gets its own port from `ip_local_port_range`, and Sunshine's ports lie inside the
default range. Such a socket, also a closed one in TIME-WAIT, keeps Sunshine from binding that port.
"""
from __future__ import annotations

from pathlib import Path

TCP_PORTS = (47984, 47989, 47990, 48010)  # HTTPS, HTTP, web UI, RTSP
UDP_PORTS = (47998, 47999, 48000)  # video, control, audio
SYSCTL_FILE = "/etc/sysctl.d/99-diarchy-reserved-ports.conf"


def _parse(text: str) -> set[int]:
    """The kernel's port list, e.g. `8080,9148-9150`."""
    ports: set[int] = set()
    for item in filter(None, text.strip().split(",")):
        first, _, last = item.partition("-")
        ports.update(range(int(first), int(last or first) + 1))
    return ports


def _format(ports: set[int]) -> str:
    runs: list[list[int]] = []
    for port in sorted(ports):
        if runs and port == runs[-1][1] + 1:
            runs[-1][1] = port
        else:
            runs.append([port, port])
    return ",".join(str(first) if first == last else f"{first}-{last}" for first, last in runs)


def reservation_command(proc_root: Path) -> str | None:
    """The root command that reserves Sunshine's ports now and after a reboot, keeping what is reserved already.
    `None` when no other program can take one of them, or when the settings cannot be read."""
    ipv4 = proc_root / "sys/net/ipv4"
    try:
        reserved = _parse((ipv4 / "ip_local_reserved_ports").read_text())
        low, high = (int(value) for value in (ipv4 / "ip_local_port_range").read_text().split())
    except (OSError, ValueError):
        return None
    wanted = TCP_PORTS + UDP_PORTS
    if not any(low <= port <= high and port not in reserved for port in wanted):
        return None
    value = _format(reserved.union(wanted))
    return (f"printf 'net.ipv4.ip_local_reserved_ports = %s\\n' {value} | sudo tee {SYSCTL_FILE}"
            f" && sudo sysctl -p {SYSCTL_FILE}")
