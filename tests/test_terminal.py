"""client/diarchy-terminal: what ssh is asked to do, and what the remote command does on the host."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TERMINAL = ROOT / "client" / "diarchy-terminal"
ALIAS = "lab-host-key"
KEY = "AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
# One argument per line; the remote command is the last one and holds no newline.
FAKE_SSH = '#!/bin/sh\nprintf \'%s\\n\' "$@" >"$FAKE_ARGV"\n'
RECORD = '#!/bin/sh\necho "{name} TERM=$TERM $*" >>"$FAKE_REMOTE"\n'


class TerminalTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.temp = Path(temporary.name)
        for name, body in (
            ("ssh", FAKE_SSH),
            ("nc", "#!/bin/sh\nexit 0\n"),
            ("route", "#!/bin/sh\necho '  interface: en0'\n"),
            ("ping", "#!/bin/sh\nexit 0\n"),
            ("keyscan", f'#!/bin/sh\nfor host; do :; done\necho "$host ssh-ed25519 {KEY}"\n'),
        ):
            self.tool(self.temp, name, body)
        (self.temp / "diarchy.conf").write_text(
            "# Managed by Diarchy\nDIARCHY_SSH_USER=labuser\nDIARCHY_LAN_HOST=192.0.2.10\n"
            f"DIARCHY_HOST_KEY_ALIAS={ALIAS}\n")
        (self.temp / "known_hosts").write_text(f"{ALIAS} ssh-ed25519 {KEY}\n")

    def tool(self, directory: Path, name: str, body: str) -> None:
        directory.mkdir(exist_ok=True)
        (directory / name).write_text(body)
        (directory / name).chmod(0o755)

    def run_terminal(self, *args: str, up: bool = True) -> subprocess.CompletedProcess[str]:
        if not up:
            for name in ("nc", "keyscan"):
                self.tool(self.temp, name, "#!/bin/sh\nexit 1\n")
        env = {k: v for k, v in os.environ.items() if not k.startswith("DIARCHY_")}
        env.update(
            HOME=str(self.temp), TMPDIR=str(self.temp), DIARCHY_CONFIG=str(self.temp / "diarchy.conf"),
            SSH_BIN=str(self.temp / "ssh"), CONNECT_BIN=str(self.temp / "nc"), ROUTE_BIN=str(self.temp / "route"),
            PING_BIN=str(self.temp / "ping"), SSH_KEYSCAN_BIN=str(self.temp / "keyscan"),
            FAKE_ARGV=str(self.temp / "argv"),
        )
        return subprocess.run(
            [str(TERMINAL), *args], env=env, text=True, capture_output=True, check=False, timeout=30)

    def argv(self) -> list[str]:
        return (self.temp / "argv").read_text().splitlines()

    def test_opens_an_interactive_ssh_session_on_the_selected_route(self) -> None:
        result = self.run_terminal()
        self.assertEqual(result.returncode, 0, result.stderr)
        argv = self.argv()
        self.assertEqual(argv[0], "-t")
        for option in ("HostName=192.0.2.10", f"HostKeyAlias={ALIAS}", "StrictHostKeyChecking=yes", "User=labuser"):
            self.assertIn(option, argv)
        self.assertEqual(argv[-3:-1], ["diarchy", "--"])
        self.assertEqual(result.stderr, "")

    def remote(self, *commands: str, term: str = "xterm-256color") -> list[str]:
        """Run the remote command line as the host's login shell would, with only `commands` on the PATH."""
        self.assertEqual(self.run_terminal().returncode, 0)
        host = self.temp / "host"
        for name in commands:
            # infocmp knows every terminal type but this one.
            verdict = '[ "$1" != xterm-unknown ]\n' if name == "infocmp" else ""
            self.tool(host, name, RECORD.format(name=name) + verdict)
        host.mkdir(exist_ok=True)
        os.symlink("/bin/sh", host / "sh")
        self.tool(self.temp, "login-shell", RECORD.format(name="login-shell"))
        log = self.temp / "remote"
        result = subprocess.run(
            ["/bin/sh", "-c", self.argv()[-1]], text=True, capture_output=True, check=False,
            env={"PATH": str(host), "SHELL": str(self.temp / "login-shell"), "TERM": term,
                 "FAKE_REMOTE": str(log)},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return log.read_text().splitlines()

    def test_attaches_the_diarchy_tmux_session(self) -> None:
        self.assertEqual(self.remote("tmux", "infocmp")[-1], "tmux TERM=xterm-256color new-session -A -s diarchy")

    def test_opens_the_login_shell_without_tmux(self) -> None:
        self.assertEqual(self.remote("infocmp"), ["infocmp TERM=xterm-256color xterm-256color",
                                                  "login-shell TERM=xterm-256color -l"])

    def test_a_terminal_type_unknown_to_the_host_is_replaced(self) -> None:
        # tmux would refuse to start with a type the host has no entry for.
        self.assertEqual(self.remote("tmux", "infocmp", term="xterm-unknown")[-1],
                         "tmux TERM=xterm-256color new-session -A -s diarchy")

    def test_an_unreachable_host_is_reported_and_ssh_does_not_start(self) -> None:
        result = self.run_terminal(up=False)
        self.assertEqual(result.returncode, 255)
        self.assertIn("Host is unreachable", result.stderr)
        self.assertFalse((self.temp / "argv").exists())

    def test_an_unconfirmed_host_key_stops_before_ssh(self) -> None:
        (self.temp / "known_hosts").write_text("")
        result = self.run_terminal()
        self.assertEqual(result.returncode, 255)
        self.assertIn("host key not confirmed", result.stderr)
        self.assertFalse((self.temp / "argv").exists())

    def test_arguments_are_refused(self) -> None:
        result = self.run_terminal("ls")
        self.assertEqual(result.returncode, 64)
        self.assertFalse((self.temp / "argv").exists())


if __name__ == "__main__":
    unittest.main()
