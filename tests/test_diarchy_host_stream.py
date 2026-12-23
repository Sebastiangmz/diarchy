from __future__ import annotations

import base64
import json
import os
import socket
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock
from tests.test_diarchy_host_support import AgentCase

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "host"))
from diarchy_host import stream  # noqa: E402


class _Sunshine(BaseHTTPRequestHandler):
    replies: list[dict] = []
    requests: list[tuple[str, dict, bytes]] = []
    status_code: int = 200
    raw_body: bytes | None = None
    sleep_seconds: float = 0.0

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        self.__class__.requests.append((self.path, dict(self.headers), body))
        reply = self.__class__.replies.pop(0) if self.__class__.replies else {"status": "false"}
        if self.__class__.sleep_seconds:
            time.sleep(self.__class__.sleep_seconds)
        self.send_response(self.__class__.status_code)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(self.__class__.raw_body if self.__class__.raw_body is not None else json.dumps(reply).encode())

    def log_message(self, *_args: object) -> None:
        pass

    def handle_error(self, request: object, client_address: object) -> None:
        pass


def _free_ports(count: int) -> list[int]:
    probes = [socket.socket() for _ in range(count)]
    for probe in probes:
        probe.bind(("127.0.0.1", 0))
    ports = [probe.getsockname()[1] for probe in probes]
    for probe in probes:
        probe.close()
    return ports


class _Listeners:
    """Stands for Sunshine's four TCP servers, with the socket option its listeners set."""

    def __init__(self, ports: list[int]) -> None:
        self.ports = ports
        self.sockets: list[socket.socket] = []

    def up(self, ports: list[int] | None = None) -> None:
        for port in self.ports if ports is None else ports:
            listener = socket.socket()
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(("127.0.0.1", port))
            listener.listen(128)
            self.sockets.append(listener)

    def down(self) -> None:
        for listener in self.sockets:
            listener.close()
        self.sockets.clear()


class StreamTests(unittest.TestCase):
    def setUp(self) -> None:
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _Sunshine)
        _Sunshine.status_code = 200
        _Sunshine.requests, _Sunshine.replies = [], [{"status": "true"}]
        _Sunshine.raw_body = None
        _Sunshine.sleep_seconds = 0.0
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.temp = tempfile.TemporaryDirectory()
        self.home = Path(self.temp.name)
        credentials = self.home / ".config/sunshine"
        credentials.mkdir(parents=True)
        (credentials / ".diarchy-ui").write_text("username=alice\npassword=secret\n")
        hyprctl = self.home / "fake-bin" / "hyprctl"  # a live Hyprland session, as `stream start` requires one
        hyprctl.parent.mkdir()
        hyprctl.write_text("#!/bin/sh\necho '[{\"pid\": 4242, \"instance\": \"abc\", \"wl_socket\": \"wayland-1\"}]'\n")
        hyprctl.chmod(0o755)
        self.env = {"HOME": str(self.home), "HYPRCTL_BIN": str(hyprctl), "DIARCHY_SUNSHINE_URL": f"http://127.0.0.1:{self.server.server_port}", "DIARCHY_STREAM_PAIR_TIMEOUT": "0.2", "DIARCHY_STREAM_PAIR_INTERVAL": "0.01", "DIARCHY_SUNSHINE_READY_TIMEOUT": "1", "DIARCHY_DISPLAY_ENV": str(self.home / "display.env")}
        self.ports = _free_ports(4)
        self.sunshine = _Listeners(self.ports)
        self.addCleanup(self.sunshine.down)
        # What each start of the fake Sunshine listens on and writes to its journal; the last entry repeats.
        self.starts: list[tuple[list[int], str]] = [(self.ports, "")]
        self.started = 0
        journalctl = self.home / "fake-bin" / "journalctl"
        journalctl.write_text(f"#!{sys.executable}\nimport sys\nfrom pathlib import Path\n"
                              "invocation = next(a for a in sys.argv if a.startswith('_SYSTEMD_INVOCATION_ID='))\n"
                              f"log = Path({str(self.home)!r}) / invocation.split('=')[1]\n"
                              "print(log.read_text() if log.exists() else '')\n")
        journalctl.chmod(0o755)
        self.ss = self.home / "ss-lines"
        ss = self.home / "fake-bin" / "ss"
        ss.write_text(f"#!/bin/sh\ncat {str(self.ss)!r} 2>/dev/null\nexit 0\n")
        ss.chmod(0o755)
        self.proc = self.home / "proc"
        ipv4 = self.proc / "sys/net/ipv4"
        ipv4.mkdir(parents=True)
        (ipv4 / "ip_local_reserved_ports").write_text("\n")
        (ipv4 / "ip_local_port_range").write_text("32768\t60999\n")
        self.env.update({
            "DIARCHY_SUNSHINE_PORTS": ",".join(map(str, self.ports)), "DIARCHY_SUNSHINE_BIND_HOST": "127.0.0.1",
            "DIARCHY_SUNSHINE_PORT_WAIT": "0.3", "DIARCHY_SUNSHINE_START_BUDGET": "10",
            "JOURNALCTL_BIN": str(journalctl), "SS_BIN": str(ss), "DIARCHY_PROC_ROOT": str(self.proc)})
        self.old = dict(__import__("os").environ)
        __import__("os").environ.update(self.env)

    def tearDown(self) -> None:
        __import__("os").environ.clear(); __import__("os").environ.update(self.old)
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=1)
        self.temp.cleanup()

    def test_pair_posts_pin_and_name_with_basic_auth_and_json_content_type(self) -> None:
        self.assertEqual(stream.handle(["pair", "--pin", "1234", "--name", "Diarchy"]), {"paired": True})
        path, headers, body = _Sunshine.requests[0]
        self.assertEqual(path, "/api/pin")
        self.assertEqual(headers["Content-Type"], "application/json")
        self.assertEqual(headers["Authorization"], "Basic " + base64.b64encode(b"alice:secret").decode())
        self.assertEqual(body, b'{"pin":"1234","name":"Diarchy"}')

    def test_pair_retries_until_pending(self) -> None:
        _Sunshine.replies = [{"status": "false"}, {"status": "false"}, {"status": "true"}]
        self.assertEqual(stream.handle(["pair", "--pin", "1234", "--name", "-n"]), {"paired": True})
        self.assertEqual(len(_Sunshine.requests), 3)

    def test_pair_rejects_bad_arguments_without_request(self) -> None:
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["pair", "--pin", "123", "--name", "ok"])
        self.assertEqual(ctx.exception.code, "usage")
        self.assertEqual(_Sunshine.requests, [])

    def test_pair_false_timeout(self) -> None:
        _Sunshine.replies = []
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["pair", "--pin", "1234", "--name", "ok"])
        self.assertEqual(ctx.exception.code, "pair_failed")

    def test_pair_401_is_immediate(self) -> None:
        _Sunshine.status_code = 401
        started = time.monotonic()
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["pair", "--pin", "1234", "--name", "ok"])
        self.assertEqual(ctx.exception.code, "pair_failed")
        self.assertEqual(len(_Sunshine.requests), 1)
        self.assertLess(time.monotonic() - started, 0.15)

    def test_pair_connection_refused(self) -> None:
        self.server.shutdown()
        os.environ["DIARCHY_SUNSHINE_URL"] = "http://127.0.0.1:1"
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["pair", "--pin", "1234", "--name", "ok"])
        self.assertEqual(ctx.exception.code, "sunshine_unreachable")

    def test_bad_argument_matrix(self) -> None:
        bad = [("123", "ok"), ("12345", "ok"), ("12a4", "ok"), ("", "ok"), ("1234\n", "ok"),
               ("1234", ""), ("1234", "a" * 41), ("1234", "x;rm"), ("1234", "é")]
        for pin, name in bad:
            with self.subTest(pin=pin, name=name):
                _Sunshine.requests = []
                with self.assertRaises(stream.AgentError) as ctx:
                    stream.handle(["pair", "--pin", pin, "--name", name])
                self.assertEqual(ctx.exception.code, "usage")
                self.assertEqual(_Sunshine.requests, [])
        for args in (["pair", "--pin", "1234"], ["pair", "--pin", "1234", "--pin", "1234", "--name", "ok"],
                     ["pair", "--bogus", "x", "--name", "ok"], ["pair", "--pin", "1234", "--name", "ok", "extra"]):
            _Sunshine.requests = []
            with self.assertRaises(stream.AgentError) as ctx:
                stream.handle(args)
            self.assertEqual(ctx.exception.code, "usage")
            self.assertEqual(_Sunshine.requests, [])
    def test_pair_rejects_malformed_success_payload(self) -> None:
        for body in (b"not json", b"[]"):
            _Sunshine.raw_body = body
            with self.assertRaises(stream.AgentError) as ctx:
                stream.handle(["pair", "--pin", "1234", "--name", "ok"])
            self.assertEqual(ctx.exception.code, "pair_failed")

    def test_missing_credentials_is_not_installed(self) -> None:
        path = self.home / ".config/sunshine/.diarchy-ui"
        for content in (None, "", "username=alice\n"):
            if content is None:
                path.unlink()
            else:
                path.write_text(content)
            with self.assertRaises(stream.AgentError) as ctx:
                stream.handle(["pair", "--pin", "1234", "--name", "ok"])
            self.assertEqual(ctx.exception.code, "not_installed")
            path.write_text("username=alice\npassword=secret\n")

    def test_start_stop_status_and_installation(self) -> None:
        self._install_sunshine()
        self._fake_display_restore()
        calls = self._fake_units({stream.common.UNIT_KVM})
        self.assertEqual(stream.handle(["start"])["encoder"], "vaapi")
        self.assertEqual(stream.handle(["stop"]), {"service_active": False, "encoder": None})
        self.assertEqual(calls[0], ("stop", stream.common.UNIT_KVM))
        self.assertEqual(calls[1], ("start", stream.common.UNIT_STREAM_DISPLAY, stream.common.UNIT_STREAM_SUNSHINE))
        self.assertEqual(calls[2:], [("stop", stream.common.UNIT_STREAM_SUNSHINE), ("stop", stream.common.UNIT_STREAM_DISPLAY)])

    def test_start_takes_the_windows_of_a_mac_off_their_canvas_first(self) -> None:
        self._install_sunshine()
        calls = self._fake_units(set())
        log = self.home / "order"
        for name, variable in (("diarchy-windows", "DIARCHY_WINDOWS_BIN"), ("diarchy-display", "DIARCHY_DISPLAY_BIN")):
            tool = self.home / "fake-bin" / name
            tool.write_text(f'#!/bin/sh\necho "{name} $*" >>{log}\necho eDP-1\n')
            tool.chmod(0o755)
            os.environ[variable] = str(tool)
        for monitors, expected in ((["eDP-1", "DIARCHY-W2"], ["diarchy-windows restore", "diarchy-display reconcile"]),
                                   (["eDP-1", "DIARCHY"], ["diarchy-display reconcile"])):
            log.unlink(missing_ok=True)
            with self.subTest(monitors=monitors), mock.patch.object(
                    stream.outputs, "list_monitors", return_value=[{"name": name} for name in monitors]):
                calls.clear()
                stream.handle(["start"])
                self.assertEqual(log.read_text().splitlines(), expected)
                # The display unit first, so a Mac that connects again sees a stream before it takes anything.
                self.assertEqual(calls[0] == ("start", stream.common.UNIT_STREAM_DISPLAY), len(expected) == 2)

    def test_start_failures_and_status_encoder_states(self) -> None:
        sunshine = self.home / ".local/bin/sunshine"
        sunshine.parent.mkdir(parents=True)
        sunshine.write_text("#!/bin/sh\n")
        sunshine.chmod(0o755)
        with mock.patch.object(stream.common, "systemctl_user"), mock.patch.object(stream.common, "unit_active", return_value=False):
            with self.assertRaises(stream.AgentError) as ctx:
                stream.handle(["start"])
            self.assertEqual(ctx.exception.code, "service_failed")
        sunshine.chmod(0o644)
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "not_installed")
        for output in ("nvenc\n", "vaapi\n", "junk\n"):
            with self.subTest(output=output), mock.patch.object(stream.common, "unit_active", return_value=True), mock.patch.object(stream.common, "run", return_value=mock.Mock(returncode=0, stdout=output, stderr="")):
                self.assertEqual(stream.handle(["status"])["encoder"], output.strip() if output.strip() in ("nvenc", "vaapi") else "unknown")
        with mock.patch.object(stream.common, "unit_active", return_value=False):
            self.assertEqual(stream.handle(["status"]), {"service_active": False, "encoder": None})
    def test_active_status_and_start_report_unknown_for_checker_failures(self) -> None:
        sunshine = self.home / ".local/bin/sunshine"
        sunshine.parent.mkdir(parents=True)
        sunshine.write_text("#!/bin/sh\n")
        sunshine.chmod(0o755)
        self._fake_units({stream.common.UNIT_STREAM_DISPLAY, stream.common.UNIT_STREAM_SUNSHINE}, fake_check=False)
        self.sunshine.up()
        os.environ["DIARCHY_SUNSHINE_CHECK_TIMEOUT"] = "0"
        for output, code in (("junk\n", 0), ("", 0), ("nvenc\n", 1)):
            checker = self.home / "checker"
            checker.write_text(f"#!{sys.executable}\nimport sys\nsys.stdout.write({output!r})\nsys.exit({code})\n")
            checker.chmod(0o755)
            os.environ["DIARCHY_SUNSHINE_CHECK_BIN"] = str(checker)
            with self.subTest(output=output, code=code):
                self.assertEqual(stream.handle(["status"]), {"service_active": True, "encoder": "unknown"})
                started = stream.handle(["start"])
                self.assertEqual({key: started[key] for key in ("service_active", "encoder", "codecs")},
                                 {"service_active": True, "encoder": "unknown", "codecs": []})
                self.assertTrue(started["warning"])

    def _install_sunshine(self) -> None:
        sunshine = self.home / ".local/bin/sunshine"
        sunshine.parent.mkdir(parents=True)
        sunshine.write_text("#!/bin/sh\n")
        sunshine.chmod(0o755)

    def _fake_units(self, active: set[str], failing_stop: frozenset[str] = frozenset(),
                    stuck: frozenset[str] = frozenset(), fake_check: bool = True) -> list[tuple[str, ...]]:
        """Stateful systemctl fake. failing_stop: `stop` exits 1; stuck: `stop` exits 0 but the unit stays running."""
        calls: list[tuple[str, ...]] = []

        def ctl(*args: str):
            if args[0] == "show":
                return mock.Mock(returncode=0, stdout=f"invocation-{self.started}\n", stderr="")
            calls.append(args)
            if args[0] == "stop":
                if args[1] in failing_stop:
                    return mock.Mock(returncode=1, stdout="", stderr="Access denied")
                if args[1] not in stuck:
                    active.discard(args[1])
                    if args[1] == stream.common.UNIT_STREAM_SUNSHINE:
                        self.sunshine.down()
            if args[0] in ("start", "restart"):
                sunshine = stream.common.UNIT_STREAM_SUNSHINE
                if sunshine in args[1:] and (args[0] == "restart" or sunshine not in active):
                    ports, journal = self.starts[min(self.started, len(self.starts) - 1)]
                    self.started += 1
                    (self.home / f"invocation-{self.started}").write_text(journal)
                    self.sunshine.down()
                    self.sunshine.up(ports)
                active.update(args[1:])
            return mock.Mock(returncode=0, stdout="", stderr="")

        for target, side_effect in (("systemctl_user", ctl),
                                    ("unit_active", lambda unit: unit in active),
                                    ("unit_running", lambda unit: unit in active)):
            patcher = mock.patch.object(stream.common, target, side_effect=side_effect)
            patcher.start()
            self.addCleanup(patcher.stop)
        if fake_check:
            patcher = mock.patch.object(stream, "_capabilities", return_value=("vaapi", ["h264", "hevc"], None))
            patcher.start()
            self.addCleanup(patcher.stop)
        return calls

    def test_start_waits_for_a_listener_that_appears_late(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_READY_TIMEOUT"] = "5"
        self.starts = [([], "")]
        calls = self._fake_units(set())
        late = threading.Timer(0.5, self.sunshine.up)
        late.start()
        self.addCleanup(late.join)
        started = time.monotonic()
        self.assertEqual(stream.handle(["start"])["service_active"], True)
        self.assertGreaterEqual(time.monotonic() - started, 0.4)

    def test_start_fails_when_sunshine_never_listens(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_READY_TIMEOUT"] = "0.3"
        os.environ["DIARCHY_SUNSHINE_START_BUDGET"] = "1"
        self.starts = [([], "")]
        self._fake_units(set())
        started = time.monotonic()
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertIn(f"TCP port {self.ports[0]}", ctx.exception.message)
        self.assertIn("journalctl --user -u diarchy-sunshine.service", ctx.exception.message)
        self.assertLess(time.monotonic() - started, 5.0)

    def test_start_rejects_a_malformed_ready_timeout(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_READY_TIMEOUT"] = "soon"
        self._fake_units(set())
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "usage")

    def test_start_does_not_start_streaming_when_kvm_stop_fails(self) -> None:
        self._install_sunshine()
        calls = self._fake_units({stream.common.UNIT_KVM}, failing_stop=frozenset({stream.common.UNIT_KVM}))
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertFalse([call for call in calls if call[0] == "start"])

    def test_start_does_not_start_streaming_when_kvm_stays_running_after_stop(self) -> None:
        self._install_sunshine()
        calls = self._fake_units({stream.common.UNIT_KVM}, stuck=frozenset({stream.common.UNIT_KVM}))
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertIn("still active", ctx.exception.message)
        self.assertFalse([call for call in calls if call[0] == "start"])

    # --- bughunt B-23: systemctl start results, half-started units and the previous mode ------------------------

    def _failing_start(self, active: set[str], unit_left_up: str | None) -> tuple[list[tuple[str, ...]], list[str]]:
        """`systemctl start` of the stream units exits 1 with stderr. `unit_left_up` stays active (partial start).
        Returns the systemctl calls and the `diarchy-display` arguments seen."""
        self._install_sunshine()
        calls = self._fake_units(active)
        original = stream.common.systemctl_user

        def ctl(*args: str):
            if args[0] == "start" and stream.common.UNIT_STREAM_SUNSHINE in args:
                calls.append(args)
                if unit_left_up:
                    active.add(unit_left_up)
                return mock.Mock(returncode=1, stdout="", stderr="Job for diarchy-sunshine.service failed.")
            return original(*args)

        patcher = mock.patch.object(stream.common, "systemctl_user", side_effect=ctl)
        patcher.start()
        self.addCleanup(patcher.stop)
        seen = self.home / "display-args"
        display = self.home / "display"
        display.write_text(f"#!{sys.executable}\nimport sys\nopen({str(seen)!r}, 'a').write(sys.argv[1] + '\\n')\n"
                           "print('eDP-1')\n")
        display.chmod(0o755)
        os.environ["DIARCHY_DISPLAY_BIN"] = str(display)
        session = mock.patch.object(stream.common, "hyprland_session_present", return_value=True)
        session.start()
        self.addCleanup(session.stop)
        require = mock.patch.object(stream.common, "require_hyprland_session", return_value=None)
        require.start()
        self.addCleanup(require.stop)
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertIn("Job for diarchy-sunshine.service failed.", ctx.exception.message)
        self._active = active
        return calls, seen.read_text().split() if seen.exists() else []

    def test_start_failure_reports_systemctl_stderr_and_stops_half_started_units(self) -> None:
        calls, display_args = self._failing_start(set(), stream.common.UNIT_STREAM_DISPLAY)
        self.assertNotIn(stream.common.UNIT_STREAM_DISPLAY, self._active)
        self.assertNotIn(stream.common.UNIT_STREAM_SUNSHINE, self._active)
        self.assertEqual(display_args[-1], "restore")
        self.assertNotIn(("start", stream.common.UNIT_KVM), calls)

    def test_start_failure_starts_kvm_again_when_kvm_was_running(self) -> None:
        calls, _ = self._failing_start({stream.common.UNIT_KVM}, None)
        kvm_start = calls.index(("start", stream.common.UNIT_KVM))
        self.assertGreater(kvm_start, calls.index(("stop", stream.common.UNIT_KVM)))
        self.assertIn(stream.common.UNIT_KVM, self._active)

    # --- capture GPU: Sunshine encodes on the GPU that renders the captured output --------------------------------

    HEADER = "# Managed by diarchy. Credentials and pairing state live outside this file."

    def _gpu_setup(self, display_output: str | None, *, conf: str | None = None) -> tuple[Path, list[str]]:
        """Hybrid host: Intel (card0, renderD129, eDP-1) + NVIDIA (card1, renderD128, boot_vga). Returns the conf path
        and the list of conf texts seen at each `systemctl start` (the moment Sunshine would read it)."""
        from tests.test_diarchy_host_gpu import FakeSysfs
        sysfs = FakeSysfs(self.home / "sys")
        sysfs.gpu("card0", "i915", "renderD129", boot_vga=False, connectors=("eDP-1",))
        sysfs.gpu("card1", "nvidia", "renderD128", boot_vga=True)
        os.environ["DIARCHY_SYSFS_ROOT"] = str(sysfs.root)
        display = self.home / "display"
        body = f"print({display_output!r})\n" if display_output else "import sys\nsys.exit(1)\n"
        display.write_text(f"#!{sys.executable}\nimport sys\nassert sys.argv[1:] in (['reconcile'], ['status'])\n{body}")
        display.chmod(0o755)
        os.environ["DIARCHY_DISPLAY_BIN"] = str(display)
        conf_path = self.home / ".config/sunshine/sunshine.conf"
        conf_path.write_text(conf if conf is not None else f"{self.HEADER}\nlocale = en\n")
        self._install_sunshine()
        seen: list[str] = []
        started = self._fake_units(set())
        original = stream.common.systemctl_user

        def ctl(*args: str):
            if args[0] == "start":
                seen.append(conf_path.read_text() if conf_path.exists() else "")
            return original(*args)

        patcher = mock.patch.object(stream.common, "systemctl_user", side_effect=ctl)
        patcher.start()
        self.addCleanup(patcher.stop)
        self._started = started
        return conf_path, seen

    def test_start_pins_adapter_and_encoder_to_the_gpu_of_the_selected_output_before_starting_units(self) -> None:
        conf, seen = self._gpu_setup("eDP-1")
        self.assertEqual(stream.handle(["start"])["service_active"], True)
        expected = (f"{self.HEADER}\nlocale = en\nadapter_name = /dev/dri/renderD129\nencoder = vaapi\n"
                    "stream_audio = enabled\n")
        self.assertEqual(seen, [expected])
        self.assertEqual(conf.read_text(), expected)

    def test_start_uses_the_boot_vga_gpu_when_the_headless_output_is_selected(self) -> None:
        conf, seen = self._gpu_setup("DIARCHY")
        stream.handle(["start"])
        self.assertIn("adapter_name = /dev/dri/renderD128\nencoder = nvenc\n", seen[0])

    def _fake_hyprctl_monitors(self, monitors: list[dict]) -> None:
        hyprctl = self.home / "fake-bin" / "hyprctl"
        hyprctl.write_text(
            f"#!{sys.executable}\nimport sys\n"
            "if sys.argv[1:] == ['-j', 'monitors', 'all']:\n"
            f"    print({json.dumps(monitors)!r})\n"
            "else:\n"
            "    print('[{\"pid\": 4242, \"instance\": \"abc\", \"wl_socket\": \"wayland-1\"}]')\n"
        )

    def test_start_saves_the_requested_physical_output_for_the_display_script(self) -> None:
        self._gpu_setup("DP-1")
        for requested in ("DP-1", "HDMI-A-1"):
            with self.subTest(requested=requested):
                stream.handle(["start", "--output", requested])
                self.assertEqual((self.home / "display.env").read_text(), f"PHYSICAL_OUTPUT={requested}\n")

    def test_start_saves_auto_as_auto_without_resolving_the_monitors(self) -> None:
        self._gpu_setup("DP-2")
        self._fake_hyprctl_monitors([{"name": "DP-1", "disabled": False, "focused": False},
                                     {"name": "DP-2", "disabled": False, "focused": True}])
        stream.handle(["start"])
        self.assertEqual((self.home / "display.env").read_text(), "PHYSICAL_OUTPUT=auto\n")
        self._fake_hyprctl_monitors([{"name": "DP-2", "focused": True}, {"name": "eDP-1"}])
        stream.handle(["start", "--output", "auto"])
        self.assertEqual((self.home / "display.env").read_text(), "PHYSICAL_OUTPUT=auto\n")
        stream.handle(["start", "--output", "DP-1"])
        self.assertEqual((self.home / "display.env").read_text(), "PHYSICAL_OUTPUT=DP-1\n")

    def test_start_rejects_bad_output_before_touching_any_unit(self) -> None:
        self._gpu_setup("DP-1")
        for args in (["start", "--output", "DP 1"], ["start", "--output"], ["start", "DP-1"], ["start", "--output", "a", "b"]):
            with self.subTest(args=args):
                with self.assertRaises(stream.AgentError) as ctx:
                    stream.handle(args)
                self.assertEqual(ctx.exception.code, "usage")
        self.assertEqual(self._started, [])
        self.assertFalse((self.home / "display.env").exists())

    def test_changing_the_output_restarts_running_display_and_sunshine(self) -> None:
        self._install_sunshine()
        active = {stream.common.UNIT_STREAM_DISPLAY, stream.common.UNIT_STREAM_SUNSHINE}
        calls = self._fake_units(active)
        stream.handle(["start", "--output", "DP-1"])
        stream.handle(["start", "--output", "DP-1"])
        stream.handle(["start", "--output", "HDMI-A-1"])
        restarts = [c for c in calls if c[0] == "restart"]
        self.assertEqual(restarts, [("restart", stream.common.UNIT_STREAM_DISPLAY, stream.common.UNIT_STREAM_SUNSHINE)] * 2)

    def test_configure_saves_the_output_without_starting_anything(self) -> None:
        self._gpu_setup("DP-1")
        stream.handle(["configure", "--output", "DP-1"])
        self.assertEqual((self.home / "display.env").read_text(), "PHYSICAL_OUTPUT=DP-1\n")
        self.assertEqual(self._started, [])

    def test_start_still_reconciles_the_conf_when_the_display_script_fails(self) -> None:
        conf, seen = self._gpu_setup(None)
        stream.handle(["start"])
        self.assertIn("adapter_name = /dev/dri/renderD128\nencoder = nvenc\n", seen[0])

    def test_start_replaces_a_stale_pin_when_the_output_moves_to_another_gpu(self) -> None:
        stale = f"{self.HEADER}\nadapter_name = /dev/dri/renderD128\nlocale = en\nencoder = nvenc\n"
        conf, seen = self._gpu_setup("eDP-1", conf=stale)
        stream.handle(["start"])
        self.assertEqual(
            conf.read_text(),
            f"{self.HEADER}\nadapter_name = /dev/dri/renderD129\nlocale = en\nencoder = vaapi\nstream_audio = enabled\n")

    def test_start_without_a_sunshine_conf_still_starts(self) -> None:
        conf, seen = self._gpu_setup("eDP-1")
        conf.unlink()
        self.assertEqual(stream.handle(["start"])["service_active"], True)
        self.assertEqual(seen, [""])
        self.assertFalse(conf.exists())

    def test_start_fails_with_config_write_failed_and_starts_nothing_when_the_conf_cannot_be_rewritten(self) -> None:
        conf, seen = self._gpu_setup("eDP-1")
        conf.unlink()
        conf.mkdir()  # reading it as a file fails
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "config_write_failed")
        self.assertEqual(seen, [])
        self.assertFalse([call for call in self._started if call[0] == "start"])

    # `stream configure`: the pin alone, for the installer, so the encoder it validates is the one `start` will use.

    def test_configure_pins_the_conf_without_touching_any_unit(self) -> None:
        conf, seen = self._gpu_setup("eDP-1")
        self.assertEqual(stream.handle(["configure"]), {"adapter_name": "/dev/dri/renderD129", "encoder": "vaapi"})
        self.assertEqual(conf.read_text(),
                         f"{self.HEADER}\nlocale = en\nadapter_name = /dev/dri/renderD129\nencoder = vaapi\n"
                         "stream_audio = enabled\n")
        self.assertEqual(self._started, [])  # no systemctl call at all

    def test_configure_reports_nothing_pinned_when_no_gpu_resolves(self) -> None:
        conf, seen = self._gpu_setup("eDP-1", conf=f"{self.HEADER}\nencoder = nvenc\n")
        os.environ["DIARCHY_SYSFS_ROOT"] = str(self.home / "no-sysfs")
        self.assertEqual(stream.handle(["configure"]), {"adapter_name": None, "encoder": None})
        self.assertEqual(conf.read_text(), f"{self.HEADER}\nstream_audio = enabled\n")

    def test_configure_fails_with_config_write_failed_when_the_conf_cannot_be_rewritten(self) -> None:
        conf, seen = self._gpu_setup("eDP-1")
        conf.unlink()
        conf.mkdir()
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["configure"])
        self.assertEqual(ctx.exception.code, "config_write_failed")

    def test_configure_takes_no_arguments(self) -> None:
        self._gpu_setup("eDP-1")
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["configure", "extra"])
        self.assertEqual(ctx.exception.code, "usage")

    def test_stop_reports_a_failed_stop_after_attempting_both_units(self) -> None:
        sunshine_unit, display_unit = stream.common.UNIT_STREAM_SUNSHINE, stream.common.UNIT_STREAM_DISPLAY
        calls = self._fake_units({sunshine_unit, display_unit}, failing_stop=frozenset({sunshine_unit}))
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["stop"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertEqual([call for call in calls if call[0] == "stop"],
                         [("stop", sunshine_unit), ("stop", display_unit)])

    def test_stop_reports_a_unit_that_stays_running(self) -> None:
        sunshine_unit, display_unit = stream.common.UNIT_STREAM_SUNSHINE, stream.common.UNIT_STREAM_DISPLAY
        self._fake_units({sunshine_unit, display_unit}, stuck=frozenset({display_unit}))
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["stop"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertIn(display_unit, ctx.exception.message)

    def _fake_display_restore(self, *, exit_code: int = 0, stderr: str = "") -> Path:
        log = self.home / "display-calls.log"
        display = self.home / "display-restore"
        display.write_text(f"#!{sys.executable}\nimport sys\n"
                           f"open({str(log)!r}, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
                           f"sys.stderr.write({stderr!r})\nsys.exit({exit_code})\n")
        display.chmod(0o755)
        os.environ["DIARCHY_DISPLAY_BIN"] = str(display)
        return log

    def test_stop_restores_the_display_once_after_both_units_are_down(self) -> None:
        sunshine_unit, display_unit = stream.common.UNIT_STREAM_SUNSHINE, stream.common.UNIT_STREAM_DISPLAY
        active = {sunshine_unit, display_unit}
        log = self._fake_display_restore()
        self._fake_units(active)
        seen: list[set[str]] = []
        real_run = stream.common.run

        def run(argv, *args, **kwargs):
            if argv[0] == os.environ["DIARCHY_DISPLAY_BIN"]:
                seen.append(set(active))
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(stream.common, "run", side_effect=run):
            self.assertEqual(stream.handle(["stop"]), {"service_active": False, "encoder": None})
        self.assertEqual(log.read_text().splitlines(), ["restore"])
        self.assertEqual(seen, [set()])

    def test_stop_with_a_failing_restore_is_service_failed_with_the_stderr_text(self) -> None:
        self._fake_display_restore(exit_code=1, stderr="diarchy-display: hyprctl failed")
        self._fake_units({stream.common.UNIT_STREAM_SUNSHINE, stream.common.UNIT_STREAM_DISPLAY})
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["stop"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertIn("diarchy-display: hyprctl failed", ctx.exception.message)

    def test_stop_without_a_hyprland_session_does_not_restore(self) -> None:
        log = self._fake_display_restore()
        self._fake_units({stream.common.UNIT_STREAM_SUNSHINE, stream.common.UNIT_STREAM_DISPLAY})
        Path(os.environ["HYPRCTL_BIN"]).write_text("#!/bin/sh\necho '[]'\n")
        self.assertEqual(stream.handle(["stop"]), {"service_active": False, "encoder": None})
        self.assertFalse(log.exists())

    # --- the requested display and audio --------------------------------------------------------------------------

    def _logging_display(self, output: str = "DIARCHY") -> Path:
        log = self.home / "display-calls.log"
        display = self.home / "display-logging"
        display.write_text(f"#!{sys.executable}\nimport sys\n"
                           f"open({str(log)!r}, 'a').write(' '.join(sys.argv[1:]) + '\\n')\nprint({output!r})\n")
        display.chmod(0o755)
        os.environ["DIARCHY_DISPLAY_BIN"] = str(display)
        return log

    def _managed_conf(self, extra: str = "") -> Path:
        conf = self.home / ".config/sunshine/sunshine.conf"
        conf.write_text(f"{self.HEADER}\nlocale = en\n{extra}")
        os.environ["DIARCHY_SYSFS_ROOT"] = str(self.home / "no-sysfs")
        return conf

    def test_start_reports_the_codecs_and_the_captured_output(self) -> None:
        self._install_sunshine()
        self._logging_display("DIARCHY")
        self._fake_units(set())
        self.assertEqual(stream.handle(["start", "--output", "virtual"]),
                         {"service_active": True, "encoder": "vaapi", "codecs": ["h264", "hevc"], "output": "DIARCHY",
                          "warning": None})

    def test_start_reads_the_codecs_from_the_checker_of_this_invocation(self) -> None:
        self._install_sunshine()
        self._logging_display("eDP-1")
        self._fake_units(set(), fake_check=False)
        checker = self.home / "checker"
        checker.write_text('#!/bin/sh\n[ "$*" = --capabilities ] || exit 64\necho "nvenc h264 hevc av1"\n')
        checker.chmod(0o755)
        os.environ["DIARCHY_SUNSHINE_CHECK_BIN"] = str(checker)
        self.assertEqual(stream.handle(["start"]),
                         {"service_active": True, "encoder": "nvenc", "codecs": ["h264", "hevc", "av1"],
                          "output": "eDP-1", "warning": None})
        self.assertEqual(stream.handle(["status"]), {"service_active": True, "encoder": "nvenc"})

    def _checker(self, script: str) -> None:
        self._fake_units(set(), fake_check=False)
        checker = self.home / "checker"
        checker.write_text(f"#!/bin/sh\n{script}\n")
        checker.chmod(0o755)
        os.environ["DIARCHY_SUNSHINE_CHECK_BIN"] = str(checker)

    def test_start_warns_with_the_reason_of_a_failed_check(self) -> None:
        self._install_sunshine()
        self._logging_display("eDP-1")
        os.environ["DIARCHY_SUNSHINE_CHECK_TIMEOUT"] = "0.3"
        self._checker('echo "noise" >&2; echo "[fail] Sunshine reported a frame capture failure" >&2; exit 1')
        started = stream.handle(["start"])
        self.assertTrue(started["service_active"])
        self.assertEqual(started["warning"], "Sunshine reported a frame capture failure")

    def test_start_waits_for_a_log_that_is_still_being_written(self) -> None:
        self._install_sunshine()
        self._logging_display("eDP-1")
        os.environ["DIARCHY_SUNSHINE_CHECK_TIMEOUT"] = "20"
        seen = self.home / "checks"
        self._checker(f'echo x >>{seen}\n[ "$(grep -c x {seen})" -ge 3 ] || {{ echo "[fail] no encoder yet" >&2; exit 1; }}\n'
                      'echo "vaapi h264 hevc"')
        started = stream.handle(["start"])
        self.assertEqual((started["encoder"], started["warning"]), ("vaapi", None))

    def test_start_warns_when_the_check_cannot_run(self) -> None:
        self._install_sunshine()
        self._logging_display("eDP-1")
        os.environ["DIARCHY_SUNSHINE_CHECK_TIMEOUT"] = "0"
        self._checker("exit 0")
        os.environ["DIARCHY_SUNSHINE_CHECK_BIN"] = str(self.home / "no-checker")
        self.assertIn("no-checker", stream.handle(["start"])["warning"])

    def test_start_saves_the_display_and_sets_the_audio(self) -> None:
        self._install_sunshine()
        self._logging_display()
        conf = self._managed_conf("stream_audio = enabled\n")
        self._fake_units(set())
        stream.handle(["start", "--output", "virtual", "--mode", "2560x1664@60", "--scale", "1.6", "--audio", "off"])
        self.assertEqual((self.home / "display.env").read_text(),
                         "PHYSICAL_OUTPUT=virtual\nHEADLESS_MODE=2560x1664@60\nHEADLESS_SCALE=1.6\n")
        self.assertEqual(conf.read_text(), f"{self.HEADER}\nlocale = en\nstream_audio = disabled\n")
        stream.handle(["start"])  # audio is on unless it is turned off
        self.assertEqual((self.home / "display.env").read_text(), "PHYSICAL_OUTPUT=auto\n")
        self.assertEqual(conf.read_text(), f"{self.HEADER}\nlocale = en\nstream_audio = enabled\n")

    def test_mode_and_scale_limits(self) -> None:
        self._install_sunshine()
        self._logging_display()
        self._fake_units(set())
        for args in (["--mode", "640x480@24"], ["--mode", "7680x4320@240"], ["--scale", "1.6"],
                     ["--mode", "3024x1964@120", "--scale", "2"], ["--mode", "1920x1080@60", "--scale", "1.25"]):
            with self.subTest(args=args):
                self.assertTrue(stream.handle(["start", *args])["service_active"])

    def test_bad_display_options_are_usage_errors_before_anything_changes(self) -> None:
        self._install_sunshine()
        log = self._logging_display()
        calls = self._fake_units({stream.common.UNIT_KVM})
        bad = [["--mode", "638x480@60"], ["--mode", "7682x4320@60"], ["--mode", "1920x478@60"],
               ["--mode", "1920x4322@60"], ["--mode", "1920x1080@23"], ["--mode", "1920x1080@241"],
               ["--mode", "1920x1080"], ["--mode", "1920x1080@59.94"], ["--mode", "0640x480@60"],
               ["--mode", "1920x1080@60\n"], ["--mode", "1920x1080@60;id"],
               ["--scale", "3"], ["--scale", "1.60"], ["--scale", "0"],
               ["--mode", "1366x768@60", "--scale", "1.5"], ["--mode", "1920x1082@60", "--scale", "1.25"],
               ["--audio", "yes"], ["--audio"], ["--mode", "1920x1080@60", "--mode", "1920x1080@60"],
               ["--bitrate", "5"], ["--output", "DP 1"]]
        for command in ("start", "configure"):
            for args in bad:
                with self.subTest(command=command, args=args):
                    with self.assertRaises(stream.AgentError) as ctx:
                        stream.handle([command, *args])
                    self.assertEqual(ctx.exception.code, "usage")
        self.assertEqual(calls, [])
        self.assertFalse(log.exists())
        self.assertFalse((self.home / "display.env").exists())

    def test_changing_mode_scale_or_audio_restarts_running_streaming(self) -> None:
        self._install_sunshine()
        self._logging_display()
        self._managed_conf()
        calls = self._fake_units({stream.common.UNIT_STREAM_DISPLAY, stream.common.UNIT_STREAM_SUNSHINE})
        base = ["start", "--output", "virtual", "--mode", "2560x1664@60", "--scale", "1.6", "--audio", "on"]
        stream.handle(base)
        for change in ([], ["--mode", "1920x1080@60"], ["--scale", "2"], ["--audio", "off"]):
            args = list(base)
            if change:
                args[args.index(change[0]) + 1] = change[1]
            with self.subTest(change=change):
                stream.handle(base)
                calls.clear()
                stream.handle(args)
                restarted = [call for call in calls if call[0] == "restart"]
                self.assertEqual(len(restarted), 1 if change else 0, calls)

    def test_configure_with_virtual_only_reads_the_display(self) -> None:
        log = self._logging_display()
        self._managed_conf()
        stream.handle(["configure", "--output", "virtual", "--mode", "2560x1664@60"])
        self.assertEqual(log.read_text().splitlines(), ["status"])

    def test_a_start_that_never_listens_gives_the_windows_back(self) -> None:
        self._install_sunshine()
        log = self._logging_display()
        os.environ["DIARCHY_SUNSHINE_READY_TIMEOUT"] = "0.3"
        os.environ["DIARCHY_SUNSHINE_START_BUDGET"] = "1"
        self.starts = [([], "")]
        active = {stream.common.UNIT_KVM}
        self._fake_units(active)
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start", "--output", "virtual"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertEqual(log.read_text().splitlines()[-1], "restore")
        self.assertEqual(active, {stream.common.UNIT_KVM})

    def test_an_interrupted_start_gives_the_windows_back(self) -> None:
        self._install_sunshine()
        log = self._logging_display()
        self._fake_units(set())
        with mock.patch.object(stream, "_await_sunshine", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                stream.handle(["start", "--output", "virtual"])
        self.assertEqual(log.read_text().splitlines()[-1], "restore")

    def test_stop_gives_the_windows_back_even_when_a_unit_will_not_stop(self) -> None:
        log = self._logging_display("eDP-1")
        self._fake_units({stream.common.UNIT_STREAM_SUNSHINE},
                         failing_stop=frozenset({stream.common.UNIT_STREAM_SUNSHINE}))
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["stop"])
        self.assertIn("Access denied", ctx.exception.message)
        self.assertEqual(log.read_text().splitlines(), ["restore"])

    # --- Sunshine's ports: another program's socket can sit on one of them -----------------------------------------

    BIND_ERROR = ("Fatal: Couldn't start Configuration HTTPS server on port [47990]: bind: Address already in use "
                  "[system:98 at reactive_socket_service.hpp:161]")

    def _unit_calls(self, calls: list[tuple[str, ...]]) -> list[tuple[str, ...]]:
        return [call for call in calls if stream.common.UNIT_STREAM_SUNSHINE in call]

    def test_a_server_that_did_not_come_up_restarts_sunshine(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_READY_TIMEOUT"] = "0.3"
        self.starts = [(self.ports[:3], ""), (self.ports, "")]
        calls = self._fake_units(set())
        self.assertTrue(stream.handle(["start"])["service_active"])
        self.assertEqual(self.started, 2)
        self.assertIn(("stop", stream.common.UNIT_STREAM_SUNSHINE), calls)

    def test_a_bind_error_in_this_invocations_journal_restarts_sunshine(self) -> None:
        for line in (self.BIND_ERROR, "Fatal: Couldn't bind RTSP server to port [48010], Address already in use",
                     "Fatal: Couldn't start http server on ports [47984, 47984]: bind: Address already in use"):
            with self.subTest(line=line):
                self.sunshine.down()
                self.started = 0
                self.starts = [(self.ports, line), (self.ports, "")]
                if not (self.home / ".local/bin/sunshine").exists():
                    self._install_sunshine()
                self._fake_units(set())
                self.assertTrue(stream.handle(["start"])["service_active"])
                self.assertEqual(self.started, 2)

    def test_restarts_are_bounded_and_everything_is_given_back(self) -> None:
        self._install_sunshine()
        log = self._logging_display("eDP-1")
        self.starts = [(self.ports, self.BIND_ERROR)]
        active = {stream.common.UNIT_KVM}
        self._fake_units(active)
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertEqual(self.started, 3)
        self.assertEqual(active, {stream.common.UNIT_KVM})
        self.assertEqual(log.read_text().splitlines()[-1], "restore")
        self.assertIn("could not bind", ctx.exception.message)

    def test_the_restarts_stay_inside_the_time_budget(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_READY_TIMEOUT"] = "30"
        os.environ["DIARCHY_SUNSHINE_START_BUDGET"] = "1"
        self.starts = [([], "")]
        self._fake_units(set())
        started = time.monotonic()
        with self.assertRaises(stream.AgentError):
            stream.handle(["start"])
        self.assertLess(time.monotonic() - started, 6.0)

    def _holder(self, port: int, *, listen: bool) -> socket.socket:
        """Another program's socket on `port`. One that does not listen stands for a client connection."""
        other = socket.socket()
        other.bind(("127.0.0.1", port))
        if listen:
            other.listen()
        self.addCleanup(other.close)
        return other

    def test_a_port_another_program_listens_on_is_named_before_anything_changes(self) -> None:
        self._install_sunshine()
        port = self.ports[2]
        self._holder(port, listen=True)
        self.ss.write_text(f'LISTEN 0 128 127.0.0.1:{port} 0.0.0.0:* users:(("other-server",pid=4321,fd=3))\n')
        calls = self._fake_units({stream.common.UNIT_KVM})
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertEqual(ctx.exception.code, "service_failed")
        self.assertIn(f"TCP port {port}", ctx.exception.message)
        self.assertIn("other-server (pid 4321) listens on it", ctx.exception.message)
        self.assertNotIn("sysctl", ctx.exception.message)
        self.assertEqual(calls, [])
        self.assertFalse((self.home / "display.env").exists())

    def test_a_port_taken_by_a_connection_names_the_reservation_command(self) -> None:
        self._install_sunshine()
        self._holder(self.ports[0], listen=False)
        self._fake_units(set())
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertIn(f"TCP port {self.ports[0]}", ctx.exception.message)
        self.assertIn("sudo sysctl -p /etc/sysctl.d/99-diarchy-reserved-ports.conf", ctx.exception.message)
        self.assertEqual(self.started, 0)
        (self.proc / "sys/net/ipv4/ip_local_reserved_ports").write_text("47984,47989-47990,47998-48000,48010\n")
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["start"])
        self.assertIn("Try again in a minute", ctx.exception.message)
        self.assertNotIn("sysctl", ctx.exception.message)

    def test_a_port_that_is_freed_while_waiting_is_used(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_PORT_WAIT"] = "5"
        other = self._holder(self.ports[1], listen=True)
        self._fake_units(set())
        release = threading.Timer(0.4, other.close)
        release.start()
        self.addCleanup(release.join)
        self.assertTrue(stream.handle(["start"])["service_active"])

    def test_sunshines_own_closed_connections_do_not_make_a_port_busy(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_PORT_WAIT"] = "0"
        self.sunshine.up(self.ports[:1])
        client = socket.create_connection(("127.0.0.1", self.ports[0]))
        served = self.sunshine.sockets[0].accept()[0]
        served.close()  # the server closes first: its side stays in TIME-WAIT on the port
        self.assertEqual(client.recv(1), b"")
        client.close()
        self.sunshine.down()
        self._fake_units(set())
        self.assertTrue(stream.handle(["start"])["service_active"])

    def test_a_healthy_running_sunshine_is_not_restarted(self) -> None:
        self._install_sunshine()
        calls = self._fake_units(set())
        stream.handle(["start"])
        calls.clear()
        self.assertTrue(stream.handle(["start"])["service_active"])
        self.assertEqual(self.started, 1)
        self.assertEqual([call for call in self._unit_calls(calls) if call[0] != "start"], [])

    def test_a_running_sunshine_that_lost_a_server_is_restarted(self) -> None:
        self._install_sunshine()
        os.environ["DIARCHY_SUNSHINE_READY_TIMEOUT"] = "0.3"
        self._fake_units(set())
        stream.handle(["start"])
        self.sunshine.sockets.pop().close()
        self.assertTrue(stream.handle(["start"])["service_active"])
        self.assertEqual(self.started, 2)

    def test_pair_hanging_server_is_bounded_by_deadline(self) -> None:
        _Sunshine.sleep_seconds = 1.0
        started = time.monotonic()
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["pair", "--pin", "1234", "--name", "ok"])
        self.assertEqual(ctx.exception.code, "sunshine_unreachable")
        self.assertLess(time.monotonic() - started, 0.5)

    def test_unknown_subcommand_is_usage_error(self) -> None:
        with self.assertRaises(stream.AgentError) as ctx:
            stream.handle(["wat"])
        self.assertEqual(ctx.exception.code, "usage")
class StreamCliTests(AgentCase):
    def setUp(self) -> None:
        super().setUp()
        self.fake_hyprctl()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), _Sunshine)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self._close_server)
        credentials = self.home / ".config/sunshine"
        credentials.mkdir(parents=True)
        (credentials / ".diarchy-ui").write_text("username=alice\npassword=pw-S3cr3t-!x\n")
        _Sunshine.status_code = 200
        _Sunshine.raw_body = None
        _Sunshine.sleep_seconds = 0.0
        _Sunshine.requests = []
        _Sunshine.replies = [{"status": "true"}]
        self.env.update({
            "DIARCHY_SUNSHINE_URL": f"http://127.0.0.1:{self.server.server_port}",
            "DIARCHY_STREAM_PAIR_TIMEOUT": "0.2",
            "DIARCHY_STREAM_PAIR_INTERVAL": "0.01",
            "DIARCHY_SUNSHINE_READY_TIMEOUT": "2",
        })
        sunshine = _Listeners(_free_ports(4))
        sunshine.up()
        self.addCleanup(sunshine.down)
        self.env["DIARCHY_SUNSHINE_PORTS"] = ",".join(map(str, sunshine.ports))

    def _close_server(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=1)

    def test_password_is_absent_from_real_launcher_tools_and_failure_envelopes(self) -> None:
        password = "pw-S3cr3t-!x"
        sunshine = self.home / ".local/bin/sunshine"
        sunshine.parent.mkdir(parents=True)
        sunshine.write_text("#!/bin/sh\n")
        sunshine.chmod(0o755)
        logger = (
            "import json, os, sys\n"
            "entry = {'argv': sys.argv, 'stdin': sys.stdin.read()}\n"
            "with open(os.environ['FAKE_LOG'], 'a') as f: f.write(json.dumps(entry) + '\\n')\n"
        )
        # Sunshine is the running unit that holds the ports of this test.
        running = "if 'ActiveState' in sys.argv and sys.argv[-1] == 'diarchy-sunshine.service': print('active')\n"
        self.tool("systemctl", logger + running + "sys.exit(0)\n", "SYSTEMCTL_BIN")
        self.tool("checker", logger + "print('nvenc')\n", "DIARCHY_SUNSHINE_CHECK_BIN")
        outputs: list[str] = []
        result, envelope = self.agent("stream", "pair", "--pin", "1234", "--name", "Diarchy")
        outputs.append(result.stdout + result.stderr)
        self.assertEqual(result.returncode, 0)
        self.assertTrue(envelope["ok"])
        result, envelope = self.agent("stream", "start")
        outputs.append(result.stdout + result.stderr)
        self.assertEqual(result.returncode, 0)
        self.assertTrue(envelope["ok"])
        result, envelope = self.agent("stream", "status")
        outputs.append(result.stdout + result.stderr)
        self.assertEqual(result.returncode, 0)
        self.assertTrue(envelope["ok"])
        logged = self.log.read_text()
        self.assertNotIn(password, logged)
        self.assertNotIn(password, "".join(outputs))

        for status_code in (401, 403):
            _Sunshine.status_code = status_code
            _Sunshine.requests = []
            _Sunshine.replies = [{"status": "false"}]
            result, envelope = self.agent("stream", "pair", "--pin", "1234", "--name", "Diarchy")
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(envelope["ok"])
            self.assertNotIn(password, result.stdout + result.stderr + repr(envelope))





class StreamKvmExclusivityTests(AgentCase):
    def setUp(self) -> None:
        super().setUp()
        self.fake_hyprctl()

    def test_start_stops_kvm_that_is_activating_or_auto_restarting(self) -> None:
        sunshine = self.home / ".local/bin/sunshine"
        sunshine.parent.mkdir(parents=True)
        sunshine.write_text("#!/bin/sh\n")
        sunshine.chmod(0o755)
        state = self.root / "state.json"
        state.write_text(json.dumps({"diarchy-kvm.service": "activating", "diarchy-sunshine.service": "active"}))
        self.tool("systemctl", (
            "import json, os, sys\n"
            f"state_path = {str(state)!r}\n"
            "state = json.load(open(state_path))\n"
            "args = sys.argv[2:]\n"
            "with open(os.environ['FAKE_LOG'], 'a') as f: f.write(' '.join(args) + '\\n')\n"
            "if args[0] == 'show':\n"
            "    print(state.get(args[-1], 'inactive')); sys.exit(0)\n"
            "if args[0] == 'is-active':\n"
            "    sys.exit(0 if state.get(args[-1]) == 'active' else 3)\n"
            "if args[0] == 'stop':\n"
            "    for unit in args[1:]: state[unit] = 'inactive'\n"
            "if args[0] == 'start':\n"
            "    for unit in args[1:]: state[unit] = 'active'\n"
            "json.dump(state, open(state_path, 'w'))\n"
        ), "SYSTEMCTL_BIN")
        self.tool("checker", "print('vaapi')\n", "DIARCHY_SUNSHINE_CHECK_BIN")
        sunshine_ports = _Listeners(_free_ports(4))
        sunshine_ports.up()
        self.addCleanup(sunshine_ports.down)
        result, envelope = self.agent(
            "stream", "start", env={"DIARCHY_SUNSHINE_PORTS": ",".join(map(str, sunshine_ports.ports))})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        calls = self.calls()
        stop = calls.index("stop diarchy-kvm.service")
        start = calls.index("start diarchy-display.service diarchy-sunshine.service")
        self.assertLess(stop, start)


class StreamNoSessionTests(AgentCase):
    def test_start_without_a_hyprland_session_is_no_session_and_starts_or_stops_nothing(self) -> None:
        sunshine = self.home / ".local/bin/sunshine"
        sunshine.parent.mkdir(parents=True)
        sunshine.write_text("#!/bin/sh\n")
        sunshine.chmod(0o755)
        self.fake_systemctl(active=["diarchy-kvm.service"])
        self.fake_hyprctl("[]")
        result, envelope = self.agent("stream", "start")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(envelope["command"], "stream start")
        self.assertEqual(envelope["error"], {"code": "no_session",
                                             "message": "no Hyprland session is running for this user"})
        self.assertEqual(self.calls(), [], "no unit may be started, stopped or probed")

    def test_start_without_sunshine_is_still_not_installed_when_no_session_is_running(self) -> None:
        self.fake_systemctl()
        self.fake_hyprctl("[]")
        result, envelope = self.agent("stream", "start")
        self.assertEqual(envelope["error"]["code"], "not_installed")



if __name__ == "__main__":
    unittest.main()
