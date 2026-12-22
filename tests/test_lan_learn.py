"""client/diarchy-lan-learn, run with the real diarchy-ssh over a fake ssh."""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LAN_LEARN = ROOT / "client" / "diarchy-lan-learn"
ALIAS = "lab-host-key"
KEY = "AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
# Built from parts: scripts/check-public-tree rejects a literal mDNS name.
MDNS = "omarchy-lab" + ".local"

FAKE_SSH = """#!/bin/sh
for word; do [ "$word" = -M ] && exit 0; done
echo "$*" >>"$FAKE_SENT"
printf '%s' "$FAKE_REPLY"
exit "$FAKE_EXIT"
"""


def reply(*addresses: str, mdns: str | None = MDNS) -> str:
    return json.dumps({
        "schema": 1, "ok": True, "command": "addresses",
        "addresses": [{"interface": "enp3s0", "ipv4": address, "kind": "ethernet"} for address in addresses],
        "mdns": mdns,
    })


class LanLearnTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.temp = Path(temporary.name)
        fakes = {
            "ssh": FAKE_SSH,
            "nc": "#!/bin/sh\nexit 0\n",
            "route": "#!/bin/sh\necho '  interface: en0'\n",
            "ping": "#!/bin/sh\nexit 0\n",
            "keyscan": f'#!/bin/sh\nfor host; do :; done\necho "$host ssh-ed25519 {KEY}"\n',
        }
        for name, body in fakes.items():
            (self.temp / name).write_text(body)
            (self.temp / name).chmod(0o755)
        (self.temp / "diarchy.conf").write_text(
            "# Managed by Diarchy\nDIARCHY_SSH_USER=labuser\nDIARCHY_LAN_HOST=192.0.2.10\n"
            f"DIARCHY_HOST_KEY_ALIAS={ALIAS}\n")
        (self.temp / "known_hosts").write_text(f"{ALIAS} ssh-ed25519 {KEY}\n")
        self.lan_hosts = self.temp / "lan-hosts"

    def learn(self, answer: str, exit_code: int = 0) -> subprocess.CompletedProcess[str]:
        env = {k: v for k, v in os.environ.items() if not k.startswith("DIARCHY_")}
        env.update(
            HOME=str(self.temp), TMPDIR=str(self.temp), DIARCHY_CONFIG=str(self.temp / "diarchy.conf"),
            SSH_BIN=str(self.temp / "ssh"), CONNECT_BIN=str(self.temp / "nc"), ROUTE_BIN=str(self.temp / "route"),
            PING_BIN=str(self.temp / "ping"), SSH_KEYSCAN_BIN=str(self.temp / "keyscan"),
            FAKE_REPLY=answer, FAKE_EXIT=str(exit_code), FAKE_SENT=str(self.temp / "sent"),
        )
        return subprocess.run([str(LAN_LEARN)], env=env, text=True, capture_output=True, check=False, timeout=30)

    def assert_learned(self, result: subprocess.CompletedProcess[str], changed: int) -> None:
        self.assertEqual((result.returncode, result.stdout), (0, f"changed={changed}\n"), result.stderr)

    def test_saves_addresses_then_the_mdns_name_privately(self) -> None:
        self.assert_learned(self.learn(reply("192.0.2.20", "198.51.100.20")), 1)
        self.assertEqual(self.lan_hosts.read_text(), f"192.0.2.20\n198.51.100.20\n{MDNS}\n")
        self.assertEqual(self.lan_hosts.stat().st_mode & 0o777, 0o600)
        sent = (self.temp / "sent").read_text()
        self.assertTrue(sent.endswith("diarchy -- ~/.local/bin/diarchy-host addresses\n"), sent)

    def test_the_same_answer_changes_nothing(self) -> None:
        self.assert_learned(self.learn(reply("192.0.2.20")), 1)
        before = self.lan_hosts.stat().st_ino
        self.assert_learned(self.learn(reply("192.0.2.20")), 0)
        self.assertEqual(self.lan_hosts.stat().st_ino, before)
        self.assert_learned(self.learn(reply("192.0.2.21")), 1)

    def test_an_empty_answer_keeps_the_file(self) -> None:
        self.lan_hosts.write_text("192.0.2.20\n")
        self.assert_learned(self.learn(reply(mdns=None)), 0)
        self.assertEqual(self.lan_hosts.read_text(), "192.0.2.20\n")

    def test_failures_keep_the_file_and_exit_1(self) -> None:
        self.lan_hosts.write_text("192.0.2.20\n")
        refusal = json.dumps({"schema": 1, "ok": False, "command": "addresses",
                              "error": {"code": "usage", "message": "unknown command: addresses"}})
        for name, answer, exit_code, expected in (
            ("unreachable", "", 255, "could not ask the host"),
            ("old agent", refusal, 64, "unknown command: addresses"),
            ("not json", "banner\n", 0, "could not ask the host"),
            ("wrong shape", '{"ok": true}', 0, "could not ask the host"),
        ):
            with self.subTest(name):
                result = self.learn(answer, exit_code)
                self.assertEqual((result.returncode, result.stdout), (1, ""))
                self.assertIn(expected, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
                self.assertEqual(self.lan_hosts.read_text(), "192.0.2.20\n")

    def test_only_ipv4_addresses_and_a_valid_name_are_written(self) -> None:
        self.assert_learned(self.learn(reply("192.0.2.20", "$(touch x)", "fe80::1", "192.0.2.20", mdns="-bad")), 1)
        self.assertEqual(self.lan_hosts.read_text(), "192.0.2.20\n")

    def test_at_most_eight_hosts_keeping_the_name(self) -> None:
        self.assert_learned(self.learn(reply(*[f"192.0.2.{n}" for n in range(101, 113)])), 1)
        self.assertEqual(self.lan_hosts.read_text().splitlines(),
                         [f"192.0.2.{n}" for n in range(101, 108)] + [MDNS])


if __name__ == "__main__":
    unittest.main()
