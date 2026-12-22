"""Learned LAN addresses, the parallel route probe and the SSH identity check (client/diarchy-route.sh)."""
from __future__ import annotations

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROUTE = ROOT / "client" / "diarchy-route.sh"
LAN = "192.0.2.10"
LEARNED = "192.0.2.20"
TAILSCALE = "100.64.0.10"
ALIAS = "lab-host-key"
HOST_KEY = "AAAAC3NzaC1lZDI1NTE5AAAAIHOSTHOSTHOSTHOSTHOSTHOSTHOSTHOSTHOSTHOSTHOS"
OTHER_KEY = "AAAAC3NzaC1lZDI1NTE5AAAAIOTHEROTHEROTHEROTHEROTHEROTHEROTHEROTHEROTHER"

# The network tools are shell scripts: the timing tests must not pay an interpreter start-up per probe.
# nc (-z -G 1 -w 1 HOST PORT) answers for the hosts in FAKE_UP; a dead host takes the whole connect limit.
FAKE_NC = """#!/bin/sh
echo "nc $6" >>"$FAKE_LOG"
case " $FAKE_UP " in *" $6 "*) exit 0 ;; esac
sleep "${FAKE_DEAD_SECONDS:-$3}"
exit 1
"""
# route -n get HOST; a host in FAKE_STUCK never gets through name lookup.
FAKE_ROUTE = """#!/bin/sh
case " $FAKE_STUCK " in *" $3 "*) exec sleep 30 ;; esac
case "$3" in 100.*) echo '  interface: utun4' ;; *) echo '  interface: en0' ;; esac
"""
FAKE_PING = """#!/bin/sh
echo '1 packets transmitted, 1 packets received, 0.0% packet loss'
"""
# FAKE_KEYS is "host=key host=key"; a host without an entry gives no key.
FAKE_KEYSCAN = """#!/usr/bin/env python3
import os, sys
host = sys.argv[-1]
open(os.environ['FAKE_LOG'], 'a').write('keyscan ' + ' '.join(sys.argv[1:]) + '\\n')
keys = dict(pair.split('=', 1) for pair in os.environ.get('FAKE_KEYS', '').split())
if host not in keys:
    raise SystemExit(1)
print(f'# {host}:22 SSH-2.0-OpenSSH', file=sys.stderr)
print(f'{host} ssh-ed25519 {keys[host]}')
"""


class RouteCase(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.temp = Path(temporary.name)
        for name, body in (("nc", FAKE_NC), ("route", FAKE_ROUTE), ("ping", FAKE_PING), ("keyscan", FAKE_KEYSCAN)):
            (self.temp / name).write_text(body)
            (self.temp / name).chmod(0o755)
        self.log = self.temp / "calls.log"
        self.log.write_text("")
        self.config()

    def config(self, lan: str = LAN, tailscale: str = TAILSCALE) -> None:
        (self.temp / "diarchy.conf").write_text(
            "# Managed by Diarchy\nDIARCHY_SSH_USER=labuser\n"
            f"DIARCHY_LAN_HOST={lan}\nDIARCHY_TAILSCALE_HOST={tailscale}\nDIARCHY_HOST_KEY_ALIAS={ALIAS}\n"
        )

    def learned(self, *lines: str) -> None:
        (self.temp / "lan-hosts").write_text("".join(f"{line}\n" for line in lines))

    def pin(self, key: str = HOST_KEY) -> None:
        (self.temp / "known_hosts").write_text(f"{ALIAS} ssh-ed25519 {key}\n")

    def bash(self, script: str, up: str = "", keys: str = "", stuck: str = "",
             **extra: str) -> subprocess.CompletedProcess[str]:
        env = {k: v for k, v in os.environ.items() if not k.startswith("DIARCHY_")}
        env.update(
            HOME=str(self.temp), DIARCHY_CONFIG=str(self.temp / "diarchy.conf"),
            CONNECT_BIN=str(self.temp / "nc"), ROUTE_BIN=str(self.temp / "route"), PING_BIN=str(self.temp / "ping"),
            SSH_KEYSCAN_BIN=str(self.temp / "keyscan"), FAKE_LOG=str(self.log),
            FAKE_UP=up, FAKE_KEYS=keys, FAKE_STUCK=stuck, **extra,
        )
        return subprocess.run(
            ["/bin/bash", "-c", f"set -euo pipefail; source {ROUTE}; {script}"],
            env=env, text=True, capture_output=True, check=False, timeout=30,
        )

    def select(self, mode: str = "auto", **kwargs: str) -> subprocess.CompletedProcess[str]:
        return self.bash(
            f'select_diarchy_route {mode}; printf "%s %s\\n" "$DIARCHY_ROUTE_NAME" "$DIARCHY_ROUTE_HOST"', **kwargs)

    def chosen(self, mode: str = "auto", **kwargs: str) -> str:
        result = self.select(mode, **kwargs)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def connections(self) -> list[str]:
        """The connections made to the ssh port, as "tool host". None of them ever authenticates."""
        return sorted(f"{line.split()[0]} {line.split()[-1]}" for line in self.log.read_text().splitlines())


class CandidateTests(RouteCase):
    def candidates(self) -> list[str]:
        result = self.bash("diarchy_route_load_config; diarchy_lan_candidates")
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.splitlines()

    def test_configured_host_first_then_learned_hosts_without_repeats(self) -> None:
        self.learned(LEARNED, LAN, LEARNED, "host.example.com")
        self.assertEqual(self.candidates(), [LAN, LEARNED, "host.example.com"])

    def test_invalid_lines_are_ignored(self) -> None:
        self.learned("-bad", "a b", "$(touch x)", "", "trailing ", LEARNED)
        self.assertEqual(self.candidates(), [LAN, LEARNED])

    def test_at_most_eight_learned_hosts(self) -> None:
        self.learned(*[f"192.0.2.{n}" for n in range(101, 113)])
        self.assertEqual(self.candidates(), [LAN] + [f"192.0.2.{n}" for n in range(101, 109)])

    def test_without_a_configured_host_or_file_there_are_none(self) -> None:
        self.config(lan="")
        self.assertEqual(self.candidates(), [])
        self.learned(LEARNED)
        self.assertEqual(self.candidates(), [LEARNED])


class SelectionTests(RouteCase):
    def test_a_learned_host_is_used_when_the_configured_one_is_gone(self) -> None:
        self.learned(LEARNED)
        self.assertEqual(self.chosen(up=f"{LEARNED} {TAILSCALE}"), f"lan {LEARNED}")

    def test_the_first_candidate_wins_when_several_answer(self) -> None:
        self.learned(LEARNED)
        self.assertEqual(self.chosen(up=f"{LAN} {LEARNED} {TAILSCALE}"), f"lan {LAN}")

    def test_another_device_on_the_old_address_is_skipped(self) -> None:
        self.pin()
        self.learned(LEARNED)
        keys = f"{LAN}={OTHER_KEY} {LEARNED}={HOST_KEY}"
        self.assertEqual(self.chosen(up=f"{LAN} {LEARNED} {TAILSCALE}", keys=keys), f"lan {LEARNED}")
        self.learned()
        self.assertEqual(self.chosen(up=f"{LAN} {TAILSCALE}", keys=keys), f"tailscale {TAILSCALE}")

    def test_only_another_device_answering_says_the_key_differs(self) -> None:
        self.pin()
        self.config(tailscale="")
        result = self.select(up=LAN, keys=f"{LAN}={OTHER_KEY}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Host is unreachable on LAN and Tailscale", result.stderr)
        self.assertIn(f"Host key verification failed for {LAN}", result.stderr)

    def test_another_device_on_a_learned_address_is_not_reported(self) -> None:
        self.pin()
        self.learned(LEARNED)
        result = self.select(up=LEARNED, keys=f"{LEARNED}={OTHER_KEY}")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Host key verification failed", result.stderr)

    def test_a_host_that_gives_no_key_is_not_chosen(self) -> None:
        self.pin()
        self.assertEqual(self.chosen(up=f"{LAN} {TAILSCALE}"), f"tailscale {TAILSCALE}")

    def test_without_a_pinned_key_the_first_answering_host_is_chosen_without_a_scan(self) -> None:
        self.assertEqual(self.chosen(up=f"{LAN} {TAILSCALE}"), f"lan {LAN}")
        self.assertNotIn("keyscan", self.log.read_text())

    def test_identity_scan_is_limited_to_one_second_on_the_ssh_port(self) -> None:
        self.pin()
        self.chosen(up=LAN, keys=f"{LAN}={HOST_KEY}")
        self.assertIn(f"keyscan -T 1 -t ed25519 -p 22 {LAN}\n", self.log.read_text())

    def test_with_a_pinned_key_a_lan_host_gets_one_connection(self) -> None:
        # sshd penalises each connection that never authenticates. The scan alone shows the host answers: nc is
        # down for the LAN address here.
        self.pin()
        self.assertEqual(self.chosen(up=TAILSCALE, keys=f"{LAN}={HOST_KEY}"), f"lan {LAN}")
        self.assertEqual(self.connections(), [f"keyscan {LAN}", f"nc {TAILSCALE}"])

    def test_a_lan_host_behind_a_tunnel_is_not_scanned(self) -> None:
        # The fake route sends 100.* through a tunnel.
        self.pin()
        self.config(lan="100.64.0.20")
        self.assertEqual(self.chosen(up=TAILSCALE, keys=f"100.64.0.20={HOST_KEY}"), f"tailscale {TAILSCALE}")
        self.assertEqual(self.connections(), [f"nc {TAILSCALE}"])

    def test_a_name_is_not_probed_while_an_address_is_usable(self) -> None:
        self.pin()
        self.config(lan="host.example.com")
        self.learned(LAN, LEARNED, "lab.example.com")
        keys = f"host.example.com={HOST_KEY} {LAN}={HOST_KEY} {LEARNED}={HOST_KEY} lab.example.com={HOST_KEY}"
        self.assertEqual(self.chosen(up=TAILSCALE, keys=keys), f"lan {LAN}")
        self.assertEqual(self.connections(), [f"keyscan {LAN}", f"keyscan {LEARNED}", f"nc {TAILSCALE}"])

    def test_a_name_is_probed_when_no_address_is_usable(self) -> None:
        self.pin()
        self.learned("lab.example.com")
        keys = f"{LAN}={OTHER_KEY} lab.example.com={HOST_KEY}"
        self.assertEqual(self.chosen(up=TAILSCALE, keys=keys), "lan lab.example.com")
        self.assertEqual(self.connections(), [f"keyscan {LAN}", "keyscan lab.example.com", f"nc {TAILSCALE}"])

    def test_forced_lan_considers_learned_hosts(self) -> None:
        self.config(lan="")
        self.learned(LEARNED)
        self.assertEqual(self.chosen("lan", up=LEARNED), f"lan {LEARNED}")

    def test_three_dead_lan_hosts_are_probed_at_the_same_time(self) -> None:
        self.learned("192.0.2.21", "192.0.2.22")
        started = time.monotonic()
        self.assertEqual(self.chosen(up=TAILSCALE), f"tailscale {TAILSCALE}")
        # One after another they would take at least 3 s of connect limits alone.
        self.assertLess(time.monotonic() - started, 3.0)

    def test_probes_still_running_do_not_hold_the_callers_pipes(self) -> None:
        # diarchy-ssh redirects the selection's stderr; reading its caller's pipes to the end must not wait for a
        # candidate that lost.
        self.learned("192.0.2.21")
        started = time.monotonic()
        result = self.bash(
            f'select_diarchy_route auto 2>"{self.temp}/diag"; echo chosen', up=LAN, FAKE_DEAD_SECONDS="20")
        self.assertEqual(result.stdout, "chosen\n", result.stderr)
        self.assertLess(time.monotonic() - started, 10)

    def test_a_name_that_never_resolves_cannot_stall_the_choice(self) -> None:
        self.learned("gone.example.com")
        started = time.monotonic()
        self.assertEqual(self.chosen(up=TAILSCALE, stuck="gone.example.com"), f"tailscale {TAILSCALE}")
        self.assertLess(time.monotonic() - started, 15)


class VerifyIdentityTests(RouteCase):
    def verify(self, keys: str) -> int:
        result = self.bash(
            f"diarchy_route_load_config; if diarchy_route_verify_identity {LAN}; then echo 0; else echo $?; fi",
            keys=keys)
        self.assertEqual(result.returncode, 0, result.stderr)
        return int(result.stdout)

    def test_exit_status_follows_the_pinned_key(self) -> None:
        self.assertEqual(self.verify(""), 0)
        self.pin()
        self.assertEqual(self.verify(f"{LAN}={HOST_KEY}"), 0)
        self.assertEqual(self.verify(f"{LAN}={OTHER_KEY}"), 1)
        self.assertEqual(self.verify(""), 1)


if __name__ == "__main__":
    unittest.main()
