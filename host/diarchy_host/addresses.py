"""`diarchy-host addresses`: where the Mac can reach this host on the local network."""
from __future__ import annotations

import json
import os
import re
from pathlib import Path

from .common import AgentError, resolve_bin, run, unit_active_system

USAGE = "usage: diarchy-host addresses"
_LABEL_RE = re.compile(r"[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?")


def _net_root() -> Path:
    return Path(os.environ.get("DIARCHY_SYSFS_ROOT") or "/sys") / "class" / "net"


def _kind(interface: str) -> str | None:
    """`wifi` or `ethernet` for a physical interface; None for loopback, Tailscale, bridges, veth and tunnels."""
    device = _net_root() / interface
    if interface.startswith("tailscale") or not device.exists() or "/devices/virtual/" in str(device.resolve()):
        return None
    return "wifi" if (device / "wireless").exists() else "ethernet"


def _addresses() -> list[dict]:
    result = run([resolve_bin("IP_BIN", "ip"), "-j", "-4", "addr", "show"], timeout=5.0)
    if result.returncode != 0:
        raise AgentError("internal", f"ip addr show failed with exit {result.returncode}")
    try:
        links = json.loads(result.stdout)
    except ValueError as error:
        raise AgentError("internal", "ip addr show did not print JSON") from error
    found = []
    for link in links:
        interface = link.get("ifname", "")
        kind = _kind(interface)
        if kind is None:
            continue
        found += [
            {"interface": interface, "ipv4": address["local"], "kind": kind}
            for address in link.get("addr_info", [])
            if address.get("scope") == "global" and address.get("local")
        ]
    # Wired first: the Mac tries LAN candidates in this order.
    return sorted(found, key=lambda entry: (entry["kind"] != "ethernet", entry["interface"]))


def _mdns_name() -> str | None:
    if not unit_active_system("avahi-daemon.service"):
        return None
    proc = Path(os.environ.get("DIARCHY_PROC_ROOT") or "/proc")
    try:
        label = (proc / "sys" / "kernel" / "hostname").read_text().strip().split(".")[0]
    except OSError:
        return None
    return f"{label}.local" if _LABEL_RE.fullmatch(label) else None


def handle(args: list[str]) -> dict:
    if args:
        raise AgentError("usage", f"addresses takes no arguments\n{USAGE}")
    return {"addresses": _addresses(), "mdns": _mdns_name()}
