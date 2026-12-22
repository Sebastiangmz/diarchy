"""`diarchy-host metrics`: what the Mac's host panel shows while its menu is open.

Every source is optional: what cannot be read is `None`. The answer must come quickly, so the external commands run
side by side under one deadline. A suspended GPU is reported as such and left alone, because any query would wake it.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import time
from collections.abc import Callable
from pathlib import Path

from diarchy_host import gpu, power
from diarchy_host.common import AgentError, config_home, home, resolve_bin

CPU_SAMPLE_SECONDS = 0.1
# Together with the CPU sample and the interpreter start this keeps the command under 0.6 s.
COMMAND_DEADLINE_SECONDS = 0.35
MIB = 1024 * 1024
CPU_SENSORS = ("coretemp", "k10temp", "zenpower")
CPU_PACKAGE_LABELS = ("Package id 0", "Tdie", "Tctl")
ASLEEP_STATES = ("suspended", "suspending")
BATTERY_STATES = {"Charging": "charging", "Discharging": "discharging", "Full": "full", "Not charging": "idle"}
GPU_NAMES = {"intel": "Intel GPU", "nvidia": "NVIDIA GPU", "amd": "AMD GPU"}
NVIDIA_QUERY = "pci.bus_id,utilization.gpu,temperature.gpu,memory.used,memory.total"


def _read(path: Path) -> str | None:
    try:
        return path.read_text(errors="replace").strip()
    except OSError:
        return None


def _number(text: str | None) -> int | None:
    try:
        return int(text)
    except (TypeError, ValueError):
        return None


def _millidegrees(text: str | None) -> int | None:
    value = _number(text)
    return None if value is None else round(value / 1000)


def _run_all(commands: dict[str, list[str]]) -> dict[str, tuple[int, str] | None]:
    """Run every command at once; `(exit code, stdout)` each, `None` when it cannot start or misses the deadline.

    A command that misses it is killed and not waited for: a tool stuck in the kernel would hold the answer back.
    """
    deadline = time.monotonic() + COMMAND_DEADLINE_SECONDS
    processes: dict[str, subprocess.Popen[str] | None] = {}
    for key, argv in commands.items():
        try:
            processes[key] = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                              stderr=subprocess.DEVNULL, text=True, errors="replace")
        except OSError:
            processes[key] = None
    results: dict[str, tuple[int, str] | None] = {}
    for key, process in processes.items():
        if process is None:
            results[key] = None
            continue
        try:
            stdout, _ = process.communicate(timeout=max(deadline - time.monotonic(), 0))
        except subprocess.TimeoutExpired:
            process.kill()
            results[key] = None
            continue
        results[key] = (process.returncode, stdout)
    return results


def _uptime(proc: Path) -> int | None:
    try:
        return int(float((_read(proc / "uptime") or "").split()[0]))
    except (IndexError, ValueError):
        return None


def _cpu_times(proc: Path) -> tuple[int, int] | None:
    """`(total, idle)` jiffies of all processors; waiting for I/O counts as idle."""
    fields = (_read(proc / "stat") or "").split("\n", 1)[0].split()
    if len(fields) < 6 or fields[0] != "cpu":
        return None
    values = [_number(field) or 0 for field in fields[1:9]]  # user..steal; guest time is already in user
    return sum(values), values[3] + values[4]


def _cpu_load(proc: Path, sleep: Callable[[float], None]) -> int | None:
    before = _cpu_times(proc)
    if before is None:
        return None
    sleep(CPU_SAMPLE_SECONDS)
    after = _cpu_times(proc)
    if after is None or after[0] <= before[0]:
        return None
    total, idle = after[0] - before[0], after[1] - before[1]
    return max(0, min(100, round(100 * (total - idle) / total)))


def _cpu_temperature(sysfs: Path) -> int | None:
    """The package sensor of the processor's own hwmon chip, else its hottest reading."""
    for chip in sorted((sysfs / "class/hwmon").glob("hwmon*")):
        if _read(chip / "name") not in CPU_SENSORS:
            continue
        readings = {}
        for path in sorted(chip.glob("temp*_input")):
            value = _millidegrees(_read(path))
            if value is not None:
                readings[_read(path.with_name(path.name.replace("_input", "_label"))) or path.name] = value
        for label in CPU_PACKAGE_LABELS:
            if label in readings:
                return readings[label]
        if readings:
            return max(readings.values())
    return None


def _memory(proc: Path) -> dict:
    values = {}
    for line in (_read(proc / "meminfo") or "").splitlines():
        key, _, rest = line.partition(":")
        if key in ("MemTotal", "MemAvailable"):
            values[key] = _number(rest.split()[0] if rest.split() else None)
    total, available = values.get("MemTotal"), values.get("MemAvailable")
    used = None if total is None or available is None else (total - available) * 1024
    return {"used_bytes": used, "total_bytes": None if total is None else total * 1024}


def _disk() -> dict:
    try:
        usage = shutil.disk_usage(home())
    except (OSError, KeyError):
        return {"used_bytes": None, "total_bytes": None}
    return {"used_bytes": usage.total - usage.free, "total_bytes": usage.total}


def _battery(sysfs: Path) -> dict | None:
    """The first system battery (peripherals report `scope: Device`) and whether any mains adapter is online."""
    batteries, mains = [], []
    for supply in sorted((sysfs / "class/power_supply").glob("*")):
        kind = _read(supply / "type")
        if kind == "Battery" and _read(supply / "scope") != "Device":
            batteries.append(supply)
        elif kind == "Mains":
            online = _read(supply / "online")
            if online is not None:
                mains.append(online == "1")
    if not batteries:
        return None
    return {
        "percent": _number(_read(batteries[0] / "capacity")),
        "state": BATTERY_STATES.get(_read(batteries[0] / "status")),
        "ac": any(mains) if mains else None,
    }


def _gpus(sysfs: Path) -> tuple[list[dict], dict[str, dict]]:
    """One row per GPU with a render node, filled from sysfs; second, the awake NVIDIA rows by PCI address, which
    only `nvidia-smi` can fill."""
    rows: list[dict] = []
    nvidia: dict[str, dict] = {}
    for card in gpu.snapshot(sysfs):
        if card["render"] is None:
            continue
        device = sysfs / "class/drm" / card["card"] / "device"
        row = {
            "name": GPU_NAMES.get(gpu.VENDORS.get(card["vendor"]), "GPU"), "driver": card["driver"] or None,
            "asleep": _read(device / "power/runtime_status") in ASLEEP_STATES,
            "util_pct": None, "temp_c": None, "mem_used_bytes": None, "mem_total_bytes": None,
        }
        rows.append(row)
        if row["asleep"]:
            continue
        if card["driver"] == "nvidia":
            nvidia[card["pci"].lower()] = row
            continue
        sensors = sorted(device.glob("hwmon/hwmon*/temp1_input"))
        row["temp_c"] = _millidegrees(_read(sensors[0])) if sensors else None
        row["util_pct"] = _number(_read(device / "gpu_busy_percent"))
        row["mem_used_bytes"] = _number(_read(device / "mem_info_vram_used"))
        row["mem_total_bytes"] = _number(_read(device / "mem_info_vram_total"))
    return rows, nvidia


def _fill_nvidia(rows: dict[str, dict], output: str) -> None:
    for line in output.splitlines():
        fields = [field.strip() for field in line.split(",")]
        if len(fields) != 5:
            continue
        row = rows.get(fields[0].lower()[-12:])  # nvidia-smi pads the PCI domain to eight digits
        if row is None:
            continue
        used, total = _number(fields[3]), _number(fields[4])
        row["util_pct"] = _number(fields[1])
        row["temp_c"] = _number(fields[2])
        row["mem_used_bytes"] = None if used is None else used * MIB
        row["mem_total_bytes"] = None if total is None else total * MIB


def _user_service_names() -> list[str]:
    """Services whose unit file the user keeps in `~/.config/systemd/user`, without Diarchy's own, templates and
    masked units."""
    try:
        paths = sorted((config_home() / "systemd/user").glob("*.service"))
    except (OSError, KeyError):
        return []
    return [path.name for path in paths
            if not path.name.startswith("diarchy-") and not path.name.endswith("@.service")
            and os.path.realpath(path) != os.devnull]


def _failed_units(output: str) -> list[str]:
    return [words[0] for words in (line.split() for line in output.splitlines()) if words]


def _services(results: dict[str, tuple[int, str] | None], own: list[str]) -> list[dict] | None:
    """Every failed unit plus the user's own services; `None` when systemd could not be asked, so that an unknown
    state never reads as "nothing failed"."""
    states: dict[tuple[str, str], str] = {}
    if own:
        answer = results["states"]
        if answer is None or len(lines := answer[1].split()) != len(own):
            return None
        for name, state in zip(own, lines):
            states["user", name] = {"active": "active", "reloading": "active", "failed": "failed"}.get(state, "inactive")
    for scope in ("system", "user"):
        answer = results[f"failed-{scope}"]
        if answer is None or answer[0] != 0:
            return None
        for name in _failed_units(answer[1]):
            states[scope, name] = "failed"
    return [{"name": name, "scope": scope, "state": state} for (scope, name), state in sorted(states.items())]


def collect(sleep: Callable[[float], None] = time.sleep) -> dict:
    proc, sysfs = power.proc_root(), power.sysfs_root()
    load = _cpu_load(proc, sleep)  # sampled before the commands below add their own load
    gpus, nvidia = _gpus(sysfs)
    own = _user_service_names()
    systemctl = resolve_bin("SYSTEMCTL_BIN", "systemctl")
    listing = ["list-units", "--all", "--state=failed", "--plain", "--no-legend", "--no-pager"]
    commands = {"failed-system": [systemctl, *listing], "failed-user": [systemctl, "--user", *listing]}
    if own:
        commands["states"] = [systemctl, "--user", "is-active", *own]
    if nvidia:
        commands["nvidia"] = [resolve_bin("NVIDIA_SMI_BIN", "nvidia-smi"), "-i", ",".join(nvidia),
                              f"--query-gpu={NVIDIA_QUERY}", "--format=csv,noheader,nounits"]
    results = _run_all(commands)
    answer = results.get("nvidia")
    if answer is not None and answer[0] == 0:
        _fill_nvidia(nvidia, answer[1])
    return {
        "uptime_s": _uptime(proc),
        "lid_closed": power.lid_closed(),
        "battery": _battery(sysfs),
        "cpu": {"load_pct": load, "temp_c": _cpu_temperature(sysfs)},
        "memory": _memory(proc),
        "disk": _disk(),
        "gpus": gpus,
        "services": _services(results, own),
    }


def handle(args: list[str]) -> dict:
    if args:
        raise AgentError("usage", "metrics takes no arguments")
    return collect()
