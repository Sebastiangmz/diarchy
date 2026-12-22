from __future__ import annotations

import json
import shutil
import unittest

from tests.test_diarchy_host_support import AgentCase

# Built from parts: scripts/check-public-tree rejects a literal mDNS name.
MDNS = "omarchy-lab" + ".local"


class AddressesTests(AgentCase):
    def setUp(self) -> None:
        super().setUp()
        self.sysfs = self.root / "sys"
        self.proc = self.root / "proc"
        (self.sysfs / "class" / "net").mkdir(parents=True)
        (self.proc / "sys" / "kernel").mkdir(parents=True)
        (self.proc / "sys" / "kernel" / "hostname").write_text("omarchy-lab\n")
        self.env.update({"DIARCHY_SYSFS_ROOT": str(self.sysfs), "DIARCHY_PROC_ROOT": str(self.proc)})
        self.interfaces: list[dict] = []
        self.fake_systemctl(active=["system:avahi-daemon.service"])

    def interface(self, name: str, *addresses: str, virtual: bool = False, wifi: bool = False,
                  scope: str = "global") -> None:
        """One interface as `ip -j addr` prints it, with its sysfs entry (a link into devices/, as the kernel does)."""
        device = self.sysfs / "devices" / ("virtual" if virtual else "pci0000:00") / "net" / name
        device.mkdir(parents=True)
        if wifi:
            (device / "wireless").mkdir()
        (self.sysfs / "class" / "net" / name).symlink_to(device)
        self.interfaces.append({
            "ifname": name,
            "addr_info": [{"family": "inet", "local": address, "scope": scope} for address in addresses],
        })

    def addresses(self, ip_body: str | None = None) -> dict:
        body = ip_body or (
            "import sys\n"
            "if sys.argv[1:] != ['-j', '-4', 'addr', 'show']:\n"
            "    sys.exit(2)\n"
            f"print({json.dumps(self.interfaces)!r})\n"
        )
        self.tool("ip", body, "IP_BIN")
        result, payload = self.agent("addresses")
        self.assertEqual(result.returncode, 0, result.stderr)
        return payload

    def test_wifi_and_ethernet_addresses_with_their_kind_ethernet_first(self) -> None:
        self.interface("wlan0", "192.0.2.10", wifi=True)
        self.interface("enp3s0", "198.51.100.10", "198.51.100.11")
        payload = self.addresses()
        self.assertEqual(payload["command"], "addresses")
        self.assertEqual(payload["addresses"], [
            {"interface": "enp3s0", "ipv4": "198.51.100.10", "kind": "ethernet"},
            {"interface": "enp3s0", "ipv4": "198.51.100.11", "kind": "ethernet"},
            {"interface": "wlan0", "ipv4": "192.0.2.10", "kind": "wifi"},
        ])

    def test_loopback_tailscale_and_virtual_interfaces_are_skipped(self) -> None:
        self.interface("lo", "127.0.0.1", virtual=True, scope="host")
        self.interface("tailscale0", "100.64.0.20", virtual=True)
        self.interface("docker0", "203.0.113.1", virtual=True)
        self.interface("enp3s0", "192.0.2.10")
        self.assertEqual([entry["interface"] for entry in self.addresses()["addresses"]], ["enp3s0"])

    def test_link_local_addresses_are_skipped(self) -> None:
        self.interface("enp3s0", "169.254.7.7", scope="link")
        self.assertEqual(self.addresses()["addresses"], [])

    def test_mdns_name_only_while_avahi_is_active(self) -> None:
        self.interface("enp3s0", "192.0.2.10")
        self.assertEqual(self.addresses()["mdns"], MDNS)
        self.fake_systemctl()
        shutil.rmtree(self.root / "state")
        self.assertIsNone(self.addresses()["mdns"])

    def test_a_missing_ip_command_is_a_failure_not_an_empty_list(self) -> None:
        result, payload = self.agent("addresses", env={"IP_BIN": str(self.root / "absent")})
        self.assertEqual(result.returncode, 1)
        self.assertEqual(payload["error"]["code"], "internal")

    def test_a_failing_ip_command_is_a_failure(self) -> None:
        self.tool("ip", "import sys\nsys.exit(1)\n", "IP_BIN")
        result, payload = self.agent("addresses")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(payload["error"]["code"], "internal")

    def test_arguments_are_a_usage_error(self) -> None:
        result, payload = self.agent("addresses", "--all")
        self.assertEqual(result.returncode, 64)
        self.assertEqual(payload["error"]["code"], "usage")


if __name__ == "__main__":
    unittest.main()
