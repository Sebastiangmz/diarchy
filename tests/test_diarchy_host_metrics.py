from __future__ import annotations

import json
import os
import sys
import time
import unittest
from pathlib import Path
from unittest import mock

from tests.test_diarchy_host_gpu import FakeSysfs
from tests.test_diarchy_host_support import AgentCase, HOST

sys.path.insert(0, str(HOST))
from diarchy_host import metrics  # noqa: E402

GIB = 1024 ** 3
NVIDIA_PCI = "0000:01:00.0"

_FAKE_NVIDIA_SMI = """\
import os, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(" ".join(["nvidia-smi", *sys.argv[1:]]) + "\\n")
sys.stdout.write({output!r})
"""

_FAKE_SYSTEMCTL = """\
import os, sys
argv = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(" ".join(["systemctl", *argv]) + "\\n")
scope = "user" if "--user" in argv else "system"
words = [word for word in argv if not word.startswith("-")]
if words[0] == "list-units":
    for unit in {failed!r}[scope]:
        print(unit, "loaded failed failed Some description")
    sys.exit(0)
if words[0] == "is-active":
    states = {states!r}
    for unit in words[1:]:
        print(states.get(unit, "inactive"))
    sys.exit(0 if any(states.get(unit) == "active" for unit in words[1:]) else 3)
sys.exit(1)
"""

_HANG = "import time\ntime.sleep(30)\n"


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text + "\n")


class MetricsCase(AgentCase):
    """A hybrid laptop: Intel iGPU on card0, NVIDIA on card1, `coretemp`, `BAT1` and `ADP1`."""

    def setUp(self) -> None:
        super().setUp()
        self.proc = self.root / "proc"
        self.sys = self.root / "sys"
        self.env |= {"DIARCHY_PROC_ROOT": str(self.proc), "DIARCHY_SYSFS_ROOT": str(self.sys)}

    def laptop(self, nvidia_status: str = "active") -> None:
        write(self.proc / "uptime", "532800.42 1000.00")
        write(self.proc / "stat", "cpu  100 0 100 800 0 0 0 0 0 0")
        write(self.proc / "meminfo", "MemTotal:       16000000 kB\nMemFree: 1 kB\nMemAvailable:    6000000 kB")
        write(self.proc / "acpi/button/lid/LID0/state", "state:      closed")
        fake = FakeSysfs(self.sys)
        fake.gpu("card0", "i915", "renderD128", vendor="0x8086", pci="0000:00:02.0", connectors=("eDP-1",))
        fake.gpu("card1", "nvidia", "renderD129", vendor="0x10de", pci=NVIDIA_PCI)
        write(self.sys / "class/drm/card0/device/power/runtime_status", "active")
        write(self.sys / "class/drm/card1/device/power/runtime_status", nvidia_status)
        self.supply("BAT1", type="Battery", capacity="71", status="Charging")
        self.supply("ADP1", type="Mains", online="1")
        self.hwmon("hwmon0", "acpitz", temp1_input="99000")
        self.hwmon("hwmon1", "coretemp", temp1_label="Package id 0", temp1_input="54000",
                   temp2_label="Core 0", temp2_input="71000")

    def supply(self, name: str, **attributes: str) -> None:
        for key, value in attributes.items():
            write(self.sys / "class/power_supply" / name / key, value)

    def hwmon(self, directory: str, name: str, **attributes: str) -> None:
        for key, value in {"name": name, **attributes}.items():
            write(self.sys / "class/hwmon" / directory / key, value)

    def nvidia_smi(self, output: str = "00000000:01:00.0, 12, 45, 1024, 8188\n") -> None:
        self.tool("nvidia-smi", _FAKE_NVIDIA_SMI.format(output=output), "NVIDIA_SMI_BIN")

    def systemctl(self, user_failed: tuple[str, ...] = (), system_failed: tuple[str, ...] = (),
                  states: dict[str, str] | None = None) -> None:
        body = _FAKE_SYSTEMCTL.format(failed={"user": list(user_failed), "system": list(system_failed)},
                                      states=states or {})
        self.tool("systemctl", body, "SYSTEMCTL_BIN")

    def user_unit(self, name: str) -> None:
        write(self.home / ".config/systemd/user" / name, "[Service]\nExecStart=/bin/true")

    def metrics(self) -> dict:
        # The fakes are whole interpreters, slow to start on a loaded machine: only `DeadlineTests` keeps the clock.
        with mock.patch.dict(os.environ, self.env, clear=True), \
                mock.patch.object(metrics, "COMMAND_DEADLINE_SECONDS", 30):
            return metrics.collect()

    def command(self) -> dict:
        result, body = self.agent("metrics")
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual((body["ok"], body["command"]), (True, "metrics"))
        return body


class SystemFactTests(MetricsCase):
    def test_uptime_lid_battery_memory_disk_and_cpu_temperature(self) -> None:
        self.laptop()
        body = self.command()
        self.assertEqual(body["uptime_s"], 532800)
        self.assertIs(body["lid_closed"], True)
        self.assertEqual(body["battery"], {"percent": 71, "state": "charging", "ac": True})
        self.assertEqual(body["memory"], {"used_bytes": 10_000_000 * 1024, "total_bytes": 16_000_000 * 1024})
        self.assertEqual(body["cpu"]["temp_c"], 54)  # the package sensor, not the hottest core or another chip
        self.assertGreater(body["disk"]["total_bytes"], 0)
        self.assertLessEqual(body["disk"]["used_bytes"], body["disk"]["total_bytes"])

    def test_cpu_load_is_the_busy_share_of_the_sampled_interval(self) -> None:
        self.laptop()

        def advance(_: float) -> None:  # 300 busy of 400 jiffies pass, 50 of them waiting for I/O
            write(self.proc / "stat", "cpu  300 0 200 850 50 0 0 0 0 0")

        with mock.patch.dict(os.environ, self.env, clear=True):
            self.assertEqual(metrics.collect(sleep=advance)["cpu"]["load_pct"], 75)

    def test_battery_states_and_a_peripheral_battery_is_ignored(self) -> None:
        self.laptop()
        self.supply("hidpp_battery_0", type="Battery", scope="Device", capacity="3", status="Discharging")
        self.supply("ADP1", online="0")
        for status, state in (("Discharging", "discharging"), ("Full", "full"), ("Not charging", "idle"),
                              ("Unknown", None)):
            with self.subTest(status=status):
                self.supply("BAT1", status=status)
                self.assertEqual(self.metrics()["battery"], {"percent": 71, "state": state, "ac": False})

    def test_unreadable_sources_are_null_and_a_desktop_has_no_battery(self) -> None:
        self.proc.mkdir()
        (self.sys / "class").mkdir(parents=True)
        self.env["HOME"] = str(self.root / "missing")
        body = self.metrics()
        self.assertEqual(
            {key: body[key] for key in ("uptime_s", "lid_closed", "battery", "cpu", "memory", "disk", "gpus",
                                        "services")},
            {"uptime_s": None, "lid_closed": None, "battery": None, "cpu": {"load_pct": None, "temp_c": None},
             "memory": {"used_bytes": None, "total_bytes": None},
             "disk": {"used_bytes": None, "total_bytes": None}, "gpus": [], "services": None})

    def test_arguments_are_refused(self) -> None:
        result, body = self.agent("metrics", "--verbose")
        self.assertEqual(result.returncode, 64)
        self.assertEqual(body["error"]["code"], "usage")


class GpuTests(MetricsCase):
    def test_an_awake_nvidia_gpu_reports_what_nvidia_smi_says(self) -> None:
        self.laptop()
        self.nvidia_smi()
        intel, nvidia = self.metrics()["gpus"]
        self.assertEqual(intel, {"name": "Intel GPU", "driver": "i915", "asleep": False, "util_pct": None,
                                 "temp_c": None, "mem_used_bytes": None, "mem_total_bytes": None})
        self.assertEqual(nvidia, {"name": "NVIDIA GPU", "driver": "nvidia", "asleep": False, "util_pct": 12,
                                  "temp_c": 45, "mem_used_bytes": 1024 ** 3, "mem_total_bytes": 8188 * 1024 ** 2})
        self.assertIn(f"-i {NVIDIA_PCI} ", " ".join(self.calls()) + " ")

    def test_a_suspended_nvidia_gpu_is_reported_asleep_and_never_queried(self) -> None:
        self.laptop(nvidia_status="suspended")
        self.nvidia_smi()
        nvidia = self.metrics()["gpus"][1]
        self.assertEqual((nvidia["asleep"], nvidia["util_pct"], nvidia["temp_c"], nvidia["mem_used_bytes"]),
                         (True, None, None, None))
        self.assertEqual([line for line in self.calls() if line.startswith("nvidia-smi")], [])

    def test_unsupported_and_missing_values_are_null(self) -> None:
        self.laptop()
        self.nvidia_smi("00000000:01:00.0, [N/A], 45, [Not Supported], [N/A]\n")
        nvidia = self.metrics()["gpus"][1]
        self.assertEqual((nvidia["util_pct"], nvidia["temp_c"], nvidia["mem_used_bytes"]), (None, 45, None))
        self.env["NVIDIA_SMI_BIN"] = str(self.root / "absent")
        nvidia = self.metrics()["gpus"][1]
        self.assertEqual((nvidia["asleep"], nvidia["util_pct"], nvidia["temp_c"]), (False, None, None))

    def test_amd_values_come_from_sysfs(self) -> None:
        fake = FakeSysfs(self.sys)
        fake.gpu("card0", "amdgpu", "renderD128", vendor="0x1002")
        device = self.sys / "class/drm/card0/device"
        write(device / "gpu_busy_percent", "7")
        write(device / "mem_info_vram_used", str(GIB))
        write(device / "mem_info_vram_total", str(4 * GIB))
        write(device / "hwmon/hwmon3/temp1_input", "48000")
        self.assertEqual(self.metrics()["gpus"], [
            {"name": "AMD GPU", "driver": "amdgpu", "asleep": False, "util_pct": 7, "temp_c": 48,
             "mem_used_bytes": GIB, "mem_total_bytes": 4 * GIB}])


class ServiceTests(MetricsCase):
    def test_every_failed_unit_and_the_users_own_services(self) -> None:
        for name in ("sync.service", "backup.service", "diarchy-kvm.service", "worker@.service"):
            self.user_unit(name)
        os.symlink("/dev/null", self.home / ".config/systemd/user/masked.service")
        self.systemctl(user_failed=("backup.service", "diarchy-sunshine.service"),
                       system_failed=("bluetooth.service",), states={"sync.service": "active",
                                                                     "backup.service": "failed"})
        self.assertEqual(self.metrics()["services"], [
            {"name": "bluetooth.service", "scope": "system", "state": "failed"},
            {"name": "backup.service", "scope": "user", "state": "failed"},
            {"name": "diarchy-sunshine.service", "scope": "user", "state": "failed"},
            {"name": "sync.service", "scope": "user", "state": "active"},
        ])

    def test_a_stopped_service_is_inactive_and_nothing_failed_is_an_empty_list(self) -> None:
        self.systemctl()
        self.assertEqual(self.metrics()["services"], [])
        self.user_unit("sync.service")
        self.assertEqual(self.metrics()["services"], [{"name": "sync.service", "scope": "user", "state": "inactive"}])


class DeadlineTests(MetricsCase):
    def test_hung_tools_do_not_hold_the_answer_back(self) -> None:
        self.laptop()
        self.tool("nvidia-smi", _HANG, "NVIDIA_SMI_BIN")
        self.tool("systemctl", _HANG, "SYSTEMCTL_BIN")
        started = time.monotonic()
        body = self.command()
        self.assertLess(time.monotonic() - started, 10)  # the tools sleep 30 s
        self.assertIsNone(body["services"])
        self.assertIsNone(body["gpus"][1]["util_pct"])
        self.assertEqual(body["uptime_s"], 532800)


if __name__ == "__main__":
    unittest.main()
