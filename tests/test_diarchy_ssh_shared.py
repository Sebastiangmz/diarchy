"""The shared ssh connection of client/diarchy-ssh, against a fake ssh that multiplexes like the real one."""
from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIARCHY_SSH = ROOT / "client" / "diarchy-ssh"
LAN = "192.0.2.10"
TAILSCALE = "100.64.0.10"
ALIAS = "lab-host-key"
KEY = "AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

# `-M -f` daemonizes a master on the control socket. Like a careless ssh it keeps whatever stdout and stderr it was
# given: only the caller's redirection keeps a reader of those pipes from waiting for it. `-O check|exit` talk to the
# socket; any other call "runs" the command, through the socket when a live master is there.
FAKE_SSH = r'''#!/usr/bin/env python3
import json, os, signal, socket, sys, time

args = sys.argv[1:]
options = {}
for index, arg in enumerate(args[:-1]):
    if arg == '-o':
        name, _, value = args[index + 1].partition('=')
        options.setdefault(name, value)
path = options.get('ControlPath', 'none')
path = path[1:-1] if path.startswith('"') else path
path = path.replace('%%', '%')

def ask(word):
    if path == 'none':
        return False
    client = socket.socket(socket.AF_UNIX)
    client.settimeout(5)
    try:
        client.connect(path)
        client.sendall(word.encode())
        return client.recv(8) == b'ok'
    except OSError:
        return False

def record(kind, **extra):
    with open(os.environ['FAKE_CALLS'], 'a') as calls:
        calls.write(json.dumps({'kind': kind, 'args': args, **extra}) + '\n')

if '-O' in args:
    operation = args[args.index('-O') + 1]
    record(operation)
    sys.exit(0 if ask(operation) else 255)

if '-M' in args:
    record('master')
    time.sleep(float(os.environ.get('FAKE_MASTER_DELAY', '0')))
    if os.environ.get('FAKE_MASTER_FAILS'):
        sys.exit(255)
    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen()
    if os.fork():
        sys.exit(0)
    os.setsid()
    with open(os.environ['FAKE_PIDS'], 'a') as pids:
        pids.write(f'{os.getpid()}\n')
    server.settimeout(60)
    while True:
        connection, _ = server.accept()
        word = connection.recv(16)
        connection.sendall(b'ok')
        connection.close()
        if word == b'exit':
            os.unlink(path)
            os._exit(0)

record('command', shared=ask('session'), host=options.get('HostName'), stdin=sys.stdin.read())
sys.stdout.write('remote output\n')
sys.exit(int(os.environ.get('FAKE_SSH_EXIT', '0')))
'''
FAKE_NC = """#!/bin/sh
echo "$6" >>"$FAKE_PROBES"
case " $FAKE_UP " in *" $6 "*) exit 0 ;; esac
exit 1
"""
FAKE_ROUTE = "#!/bin/sh\ncase \"$3\" in 100.*) echo '  interface: utun4' ;; *) echo '  interface: en0' ;; esac\n"
FAKE_KEYSCAN = f"""#!/bin/sh
for host; do :; done
echo "$host" >>"$FAKE_PROBES"
case " $FAKE_UP " in *" $host "*) echo "$host ssh-ed25519 {KEY}" ;; *) exit 1 ;; esac
"""


class SharedConnectionCase(unittest.TestCase):
    config_dir_name = "c"

    def setUp(self) -> None:
        # A short root: the control socket path has a hard limit.
        self.temp = Path(tempfile.mkdtemp(prefix="dssh", dir="/tmp"))
        self.addCleanup(shutil.rmtree, self.temp, True)
        self.addCleanup(self.kill_masters)
        for name, body in (("ssh", FAKE_SSH), ("nc", FAKE_NC), ("route", FAKE_ROUTE), 
                           ("keyscan", FAKE_KEYSCAN)):
            (self.temp / name).write_text(body.replace("/usr/bin/env python3", sys.executable, 1))
            (self.temp / name).chmod(0o755)
        self.config_dir = self.temp / self.config_dir_name
        self.config_dir.mkdir()
        self.configure()
        (self.config_dir / "known_hosts").write_text(f"{ALIAS} ssh-ed25519 {KEY}\n")
        self.run_dir = self.config_dir / "run"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("DIARCHY_")}
        self.env.update(
            HOME=str(self.temp), TMPDIR=str(self.temp), DIARCHY_CONFIG=str(self.config_dir / "diarchy.conf"),
            SSH_BIN=str(self.temp / "ssh"), CONNECT_BIN=str(self.temp / "nc"), ROUTE_BIN=str(self.temp / "route"),
            SSH_KEYSCAN_BIN=str(self.temp / "keyscan"),
            FAKE_CALLS=str(self.temp / "calls"), FAKE_PIDS=str(self.temp / "pids"),
            FAKE_PROBES=str(self.temp / "probes"), FAKE_UP=f"{LAN} {TAILSCALE}",
        )

    def configure(self, user: str = "labuser") -> None:
        (self.config_dir / "diarchy.conf").write_text(
            f"# Managed by Diarchy\nDIARCHY_SSH_USER={user}\nDIARCHY_LAN_HOST={LAN}\n"
            f"DIARCHY_TAILSCALE_HOST={TAILSCALE}\nDIARCHY_HOST_KEY_ALIAS={ALIAS}\n"
        )

    def kill_masters(self) -> None:
        for pid in self.master_pids():
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def master_pids(self) -> list[int]:
        pids = self.temp / "pids"
        return [int(line) for line in pids.read_text().split()] if pids.exists() else []

    def alive_masters(self) -> list[int]:
        deadline = time.monotonic() + 5
        while True:
            alive = []
            for pid in self.master_pids():
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    continue
                alive.append(pid)
            # An exiting master needs a moment to be reaped.
            if len(alive) <= 1 or time.monotonic() > deadline:
                return alive
            time.sleep(0.05)

    def ssh(self, *args: str, stdin: str = "", **env: str) -> subprocess.CompletedProcess[str]:
        # capture_output reads both pipes to EOF: a master holding them would make this time out.
        return subprocess.run(
            [str(DIARCHY_SSH), *args], env=self.env | env, input=stdin, text=True, capture_output=True,
            check=False, timeout=30,
        )

    def run_true(self, *route: str, **env: str) -> subprocess.CompletedProcess[str]:
        result = self.ssh(*route, "--", "true", **env)
        self.assertEqual((result.returncode, result.stdout), (0, "remote output\n"), result.stderr)
        return result

    def calls(self, kind: str) -> list[dict]:
        log = self.temp / "calls"
        lines = log.read_text().splitlines() if log.exists() else []
        return [call for call in map(json.loads, lines) if call["kind"] == kind]

    def probes(self) -> list[str]:
        log = self.temp / "probes"
        return log.read_text().split() if log.exists() else []


class SharedConnectionTests(SharedConnectionCase):
    def test_first_call_starts_one_background_connection_and_runs_through_it(self) -> None:
        result = self.ssh("--", "cat", stdin="payload")
        self.assertEqual((result.returncode, result.stdout), (0, "remote output\n"), result.stderr)
        (master,) = self.calls("master")
        for flag in ("-M", "-N", "-f", "ControlPersist=300", "ServerAliveInterval=5", "ServerAliveCountMax=3",
                     "StrictHostKeyChecking=yes", f"HostName={LAN}"):
            self.assertIn(flag, master["args"])
        (command,) = self.calls("command")
        self.assertTrue(command["shared"])
        self.assertEqual(command["stdin"], "payload")
        self.assertEqual(command["args"][-3:], ["diarchy", "--", "cat"])
        self.assertEqual(len(self.alive_masters()), 1)
        self.assertEqual(self.run_dir.stat().st_mode & 0o777, 0o700)

    def test_a_live_connection_is_reused_without_choosing_a_route(self) -> None:
        self.run_true()
        probed = self.probes()
        self.run_true(FAKE_UP="")
        self.assertEqual(self.probes(), probed)
        self.assertEqual(len(self.calls("master")), 1)
        self.assertEqual([call["shared"] for call in self.calls("command")], [True, True])

    def test_print_route_answers_for_the_live_connection_without_probing(self) -> None:
        self.run_true(FAKE_UP=TAILSCALE)
        probed = self.probes()
        result = self.ssh("--print-route")
        self.assertEqual((result.returncode, result.stdout), (0, "route=tailscale\n"), result.stderr)
        self.assertEqual(self.probes(), probed)

    def test_print_route_without_a_connection_does_not_open_one(self) -> None:
        result = self.ssh("--print-route")
        self.assertEqual(result.stdout, "route=lan\n", result.stderr)
        self.assertEqual(self.calls("master"), [])

    def test_a_forced_route_never_uses_the_connection_of_the_other_route(self) -> None:
        self.run_true(FAKE_UP=TAILSCALE)
        self.run_true("--route", "lan")
        forced = self.calls("command")[-1]
        self.assertEqual((forced["shared"], forced["host"]), (False, LAN))
        self.assertEqual(self.ssh("--route", "lan", "--print-route").stdout, "route=lan\n")
        # The Tailscale connection is still there for the next caller.
        self.run_true("--route", "tailscale")
        self.assertTrue(self.calls("command")[-1]["shared"])
        self.assertEqual(len(self.calls("master")), 1)

    def test_a_socket_left_by_a_crash_is_replaced(self) -> None:
        self.run_true()
        self.kill_masters()
        self.run_true()
        self.assertEqual(len(self.calls("master")), 2)
        self.assertTrue(self.calls("command")[-1]["shared"])

    def test_a_changed_configuration_replaces_the_connection(self) -> None:
        self.run_true()
        self.configure(user="otheruser")
        self.run_true()
        self.assertEqual(len(self.calls("master")), 2)
        self.assertIn("User=otheruser", self.calls("master")[-1]["args"])
        self.assertEqual(len(self.alive_masters()), 1)

    def test_an_unpinned_host_key_stops_a_live_connection_from_being_used(self) -> None:
        self.run_true()
        (self.config_dir / "known_hosts").write_text("")
        result = self.ssh("--", "true")
        self.assertEqual(result.returncode, 255)
        self.assertIn("host key not confirmed", result.stderr)
        self.assertEqual(len(self.calls("command")), 1)

    def test_reset_closes_the_connection_and_removes_its_files(self) -> None:
        self.run_true()
        result = self.ssh("--reset")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))
        self.assertEqual(len(self.calls("exit")), 1)
        self.assertEqual(list(self.run_dir.iterdir()), [])
        self.run_true()
        self.assertEqual(len(self.calls("master")), 2)

    def test_reset_without_a_connection_succeeds(self) -> None:
        for _ in range(2):
            result = self.ssh("--reset")
            self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertEqual(self.calls("exit"), [])

    def test_when_the_connection_cannot_start_the_command_runs_directly(self) -> None:
        result = self.ssh("--", "false", FAKE_MASTER_FAILS="1", FAKE_SSH_EXIT="7")
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertEqual([call["shared"] for call in self.calls("command")], [False])
        self.run_true()
        self.assertTrue(self.calls("command")[-1]["shared"])

    def test_two_first_calls_at_the_same_time_both_succeed(self) -> None:
        env = self.env | {"FAKE_MASTER_DELAY": "3"}
        callers = [
            subprocess.Popen([str(DIARCHY_SSH), "--", "true"], env=env, text=True, stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            for _ in range(2)
        ]
        results = [caller.communicate(timeout=30) for caller in callers]
        self.assertEqual([caller.returncode for caller in callers], [0, 0], results)
        self.assertEqual([stdout for stdout, _ in results], ["remote output\n"] * 2)
        self.assertEqual(len(self.calls("master")), 1)
        self.assertEqual(len(self.alive_masters()), 1)

    def test_a_connect_lock_left_by_a_dead_process_is_taken_over(self) -> None:
        dead = subprocess.Popen(["/usr/bin/true"])
        dead.wait()
        self.run_dir.mkdir()
        (self.run_dir / "lock").symlink_to(str(dead.pid))
        self.run_true()
        self.assertEqual(len(self.calls("master")), 1)
        self.assertTrue(self.calls("command")[-1]["shared"])


    def test_own_connection_takes_the_route_and_options_but_not_the_shared_connection(self) -> None:
        result = self.ssh("--own", "--", "diarchy-windows", "media", stdin="frames", FAKE_UP=TAILSCALE)
        self.assertEqual((result.returncode, result.stdout), (0, "remote output\n"), result.stderr)
        self.assertEqual(self.calls("master"), [])
        (command,) = self.calls("command")
        self.assertEqual((command["shared"], command["host"], command["stdin"]), (False, TAILSCALE, "frames"))
        for option in ("ControlMaster=no", "ControlPath=none", "StrictHostKeyChecking=yes", "ServerAliveInterval=5"):
            self.assertIn(option, command["args"])
        self.assertEqual(command["args"][-4:], ["diarchy", "--", "diarchy-windows", "media"])

    def test_own_connection_goes_beside_a_live_shared_one_without_probing_again(self) -> None:
        self.run_true(FAKE_UP=TAILSCALE)
        probed = self.probes()
        self.run_true("--own", FAKE_UP="")
        own = self.calls("command")[-1]
        self.assertEqual((own["shared"], own["host"]), (False, TAILSCALE))
        self.assertEqual(self.probes(), probed)
        self.assertEqual(len(self.calls("master")), 1)

    def test_own_connection_needs_the_pinned_host_key(self) -> None:
        (self.config_dir / "known_hosts").write_text("")
        result = self.ssh("--own", "--", "true")
        self.assertEqual(result.returncode, 255)
        self.assertIn("host key not confirmed", result.stderr)
        self.assertEqual(self.calls("command"), [])

    def test_own_connection_is_only_for_a_command(self) -> None:
        for arguments in (("--own", "--print-route"), ("--own", "--reset"), ("--reset", "--own"), ("--own",)):
            with self.subTest(arguments=arguments):
                self.assertEqual(self.ssh(*arguments).returncode, 64)
        self.assertEqual(self.calls("command") + self.calls("master"), [])


class LongConfigPathTests(SharedConnectionCase):
    config_dir_name = "a-configuration-folder-name-far-too-long-for-a-unix-control-socket-path"

    def test_commands_run_without_a_shared_connection(self) -> None:
        self.run_true()
        self.run_true()
        self.assertEqual(self.calls("master"), [])
        self.assertEqual([call["shared"] for call in self.calls("command")], [False, False])


class SpacedConfigPathTests(SharedConnectionCase):
    config_dir_name = "c d%h"

    @unittest.skipUnless(os.access("/usr/bin/ssh", os.X_OK), "/usr/bin/ssh is unavailable")
    def test_real_ssh_reads_the_control_path_as_written(self) -> None:
        self.run_true()
        self.run_true()
        self.assertTrue(self.calls("command")[-1]["shared"])

        def parsed(kind: str) -> str:
            arguments = self.calls(kind)[-1]["args"]
            options = arguments[:arguments.index("diarchy")]
            result = subprocess.run(
                ["/usr/bin/ssh", "-G", "-F", "/dev/null", *options, "diarchy"], text=True, capture_output=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout

        for kind, expected in (("command", "controlmaster false\n"), ("master", "controlmaster true\n")):
            self.assertIn(f"controlpath {self.run_dir}/s\n", parsed(kind))
            self.assertIn(expected, parsed(kind))
        self.assertIn("controlpersist 300\n", parsed("master"))


if __name__ == "__main__":
    unittest.main()
