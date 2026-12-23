from __future__ import annotations

import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLIENT = ROOT / "client"
LAUNCHER = CLIENT / "diarchy-stream"
LAN_HOST = "198.51.100.10"
TAILSCALE_HOST = "100.64.0.10"
INSTALLER = CLIENT / "install.sh"
DOCTOR = CLIENT / "diarchy-client-doctor"
MOONLIGHT_BUNDLE_ID = "com.moonlight-stream.Moonlight"
LEARNED_HOST = "198.51.100.11"
# `ping -n -q -k CLASS … HOST`: FAKE_PING_<CLASS> holds "host=answered" of 5. No entry: every echo request is lost.
FAKE_PING = """#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_PING_LOG"
class=none
while [ $# -gt 1 ]; do
  [ "$1" = -k ] && class=$2
  shift
done
eval "table=\\$FAKE_PING_$class"
answered=0
for entry in $table; do
  case $entry in "$1="*) answered=${entry#*=} ;; esac
done
echo "5 packets transmitted, $answered packets received, 0.0% packet loss"
[ "$answered" -gt 0 ]
"""
# `nc -z … HOST PORT`: the hosts in FAKE_SILENT do not answer, those in FAKE_SLOW never finish.
FAKE_NC = """#!/bin/sh
eval "host=\\${$(($# - 1))}"
case " $FAKE_SLOW " in *" $host "*) exec sleep 30 ;; esac
case " $FAKE_SILENT " in *" $host "*) exit 1 ;; esac
exit 0
"""
# `curl … http://HOST:PORT/`: one TCP connect. Line N of FAKE_CONNECTS/HOST is "lookup_s connect_s" of the Nth one.
FAKE_CURL = """#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_CURL_LOG"
for url; do :; done
host=${url#http://}
host=${host%:*}
taken=1
until mkdir "$FAKE_CONNECTS/$host.$taken" 2>/dev/null; do taken=$((taken + 1)); done
line=$(sed -n "${taken}p" "$FAKE_CONNECTS/$host" 2>/dev/null)
printf '%s\\n' "${line:-0.000000 0.000000}"
"""
CONNECTS = 5


def connect_lines(lost: int, samples: tuple[float, ...], lookup: float) -> str:
    """`lost` of the connects get no answer; the others take the sampled milliseconds in turn, after the lookup."""
    answered = [samples[index % len(samples)] / 1000 for index in range(CONNECTS - lost)]
    return "".join(["0.000000 0.000000\n"] * lost + [f"{lookup:.6f} {lookup + taken:.6f}\n" for taken in answered])


def measured_hosts(calls: list[list[str]]) -> list[str]:
    return list(dict.fromkeys(call[-1].removeprefix("http://").rpartition(":")[0] for call in calls))


# The two route functions the launcher takes from diarchy-route.sh.
ROUTE_STUB = """\
diarchy_lan_candidates() {
  local host
  for host in $DIARCHY_LAN_HOST ${FAKE_LEARNED:-}; do printf '%s\\n' "$host"; done
}
diarchy_route_verify_identity() {
  [[ " ${FAKE_OTHER_DEVICES:-} " != *" $1 "* ]]
}
"""
LAUNCHER_BUNDLE_ID = "dev.sebastiangmz.diarchy"


class ClientLauncherTests(unittest.TestCase):
    def run_client(
        self,
        *,
        lan: tuple[int, tuple[float, ...]] | None,
        remote: tuple[int, tuple[float, ...]] | None,
        args: tuple[str, ...] = (),
        route_failure: str | None = None,
        service_failure: str | None = None,
        lan_interface: str = "en0",
        lan_host: str = LAN_HOST,
        remote_host: str = TAILSCALE_HOST,
        extra_env: dict[str, str] | None = None,
        probes_by_host: dict[str, tuple[int, tuple[float, ...]]] | None = None,
        other_devices: str = "",
        learned: str = "",
        silent: str = "",
        slow: str = "",
        lookup: float = 0.0,
        echoes: dict[str, tuple[int, int]] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], list[list[str]], list[list[str]], list[list[str]]]:
        self.assertTrue(LAUNCHER.exists(), "client/diarchy-stream must exist")
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = Path(temp_dir)
            ping = temp / "ping"
            route = temp / "route"
            connect = temp / "nc"
            moonlight = temp / "moonlight"
            curl = temp / "curl"
            curl_log = temp / "curl.log"
            ping_log = temp / "ping.log"
            connects = temp / "connects"
            connects.mkdir()
            route_log = temp / "route.jsonl"
            moonlight_log = temp / "moonlight.jsonl"

            ping.write_text(FAKE_PING)
            curl.write_text(FAKE_CURL)
            connect.write_text(FAKE_NC)
            route.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, sys\n"
                "host = sys.argv[-1]\n"
                "with open(os.environ['FAKE_ROUTE_LOG'], 'a') as f:\n"
                "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "if host == os.environ.get('FAKE_ROUTE_FAILURE'):\n"
                "    raise SystemExit(1)\n"
                "interface = 'utun4' if host == os.environ['DIARCHY_TAILSCALE_HOST'] else os.environ['FAKE_LAN_INTERFACE']\n"
                "print(f'   route to: {host}')\n"
                "print(f'  interface: {interface}')\n"
            )
            moonlight.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, sys\n"
                "with open(os.environ['FAKE_MOONLIGHT_LOG'], 'a') as f:\n"
                "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n"
            )
            for executable in (ping, curl, route, connect, moonlight):
                executable.chmod(0o755)
            route_lib = temp / "diarchy-route.sh"
            route_lib.write_text(ROUTE_STUB)

            probes = {host: probe for host, probe in ((lan_host, lan), (remote_host, remote))
                      if host and probe is not None} | (probes_by_host or {})
            for host, (lost, samples) in probes.items():
                (connects / host).write_text(connect_lines(lost, samples, lookup))
            # A host with no probe at all does not answer the port.
            silent = " ".join(filter(None, (service_failure, silent, *(
                host for host in (lan_host, remote_host) if host and host not in probes))))
            result = subprocess.run(
                [str(LAUNCHER), *args],
                env=os.environ
                | {
                    "DIARCHY_CONFIG": str(temp / "missing.conf"),
                    "DIARCHY_SSH_USER": "tester",
                    "DIARCHY_LAN_HOST": lan_host,
                    "DIARCHY_TAILSCALE_HOST": remote_host,
                    "MOONLIGHT_BIN": str(moonlight),
                    "PING_BIN": str(ping),
                    "ROUTE_BIN": str(route),
                    "CONNECT_BIN": str(connect),
                    "CURL_BIN": str(curl),
                    "FAKE_CONNECTS": str(connects),
                    "FAKE_CURL_LOG": str(curl_log),
                    "FAKE_PING_LOG": str(ping_log),
                    "FAKE_PING_VO": " ".join(f"{host}={vo}" for host, (vo, _) in (echoes or {}).items()),
                    "FAKE_PING_BE": " ".join(f"{host}={be}" for host, (_, be) in (echoes or {}).items()),
                    "FAKE_ROUTE_FAILURE": route_failure or "",
                    "FAKE_SILENT": silent,
                    "FAKE_SLOW": slow,
                    "DIARCHY_ROUTE_SH": str(route_lib),
                    "FAKE_LEARNED": learned,
                    "FAKE_OTHER_DEVICES": other_devices,
                    "DIARCHY_STREAM_DISPLAY": "fullscreen",
                    "DIARCHY_STREAM_AUDIO": "1",
                    "DIARCHY_STREAM_CODEC": "auto",
                    "FAKE_LAN_INTERFACE": lan_interface,
                    "FAKE_ROUTE_LOG": str(route_log),
                    "FAKE_MOONLIGHT_LOG": str(moonlight_log),
                }
                | (extra_env or {}),
                text=True,
                capture_output=True,
                check=False,
            )

            def read_log(path: Path) -> list[list[str]]:
                return (
                    [json.loads(line) for line in path.read_text().splitlines()]
                    if path.exists()
                    else []
                )

            # Never an echo request of the default class: on macOS that is the voice class.
            self.pings = [line.split() for line in ping_log.read_text().splitlines()] if ping_log.exists() else []
            self.assertTrue(all(call[call.index("-k") + 1] in ("VO", "BE") for call in self.pings), self.pings)
            connect_calls = [line.split() for line in curl_log.read_text().splitlines()] if curl_log.exists() else []
            return result, connect_calls, read_log(route_log), read_log(moonlight_log)

    def test_healthy_local_path_uses_config_resolution_and_fps(self) -> None:
        result, connects, route_calls, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)), remote=(0, (18.0, 20.0, 22.0, 24.0))
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("route=lan", result.stdout)
        self.assertIn("profile=lan", result.stdout)
        self.assertIn("loss_pct=0.0 median_ms=4.000", result.stdout)
        self.assertEqual(measured_hosts(connects), [LAN_HOST])
        self.assertEqual({call[-1] for call in connects}, {f"http://{LAN_HOST}:47989/"})
        self.assertEqual(len(connects), 5)
        self.assertEqual(route_calls, [["-n", "get", LAN_HOST]])
        self.assertEqual(len(moonlight_calls), 1)
        command = moonlight_calls[0]
        self.assertEqual(command[:3], ["stream", LAN_HOST, "Desktop"])
        self.assertEqual(command[command.index("--resolution") + 1], "1920x1080")
        self.assertEqual(command[command.index("--fps") + 1], "60")
        self.assertEqual(command[command.index("--bitrate") + 1], "25000")
        self.assertEqual(command[command.index("--video-codec") + 1], "HEVC")
        self.assertEqual(command[command.index("--video-decoder") + 1], "hardware")
        self.assertNotIn("--performance-overlay", command)
        self.assertIn("--no-audio-on-host", command)
        self.assertIn("--absolute-mouse", command)

    HEALTHY = (0, (3.0, 3.0, 3.0, 3.0))

    def moonlight_args(self, lan=HEALTHY, remote=None, **env: str) -> list[str]:
        result, _, _, launches = self.run_client(lan=lan, remote=remote, extra_env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(launches), 1)
        return launches[0]

    @staticmethod
    def option(argv: list[str], name: str) -> str:
        return argv[argv.index(name) + 1]

    def test_display_mode_comes_from_the_config(self) -> None:
        for mode in ("fullscreen", "borderless", "windowed"):
            with self.subTest(mode=mode):
                argv = self.moonlight_args(DIARCHY_STREAM_DISPLAY=mode)
                self.assertEqual(self.option(argv, "--display-mode"), mode)

    def test_audio_off_leaves_the_sound_on_the_host(self) -> None:
        on = self.moonlight_args(DIARCHY_STREAM_AUDIO="1")
        off = self.moonlight_args(DIARCHY_STREAM_AUDIO="0")
        self.assertIn("--no-audio-on-host", on)
        self.assertNotIn("--audio-on-host", on)
        self.assertIn("--audio-on-host", off)
        self.assertNotIn("--no-audio-on-host", off)

    def test_codec_comes_from_the_config_and_auto_means_hevc(self) -> None:
        for configured, passed in (("auto", "HEVC"), ("HEVC", "HEVC"), ("H264", "H.264"), ("AV1", "AV1")):
            with self.subTest(configured=configured):
                argv = self.moonlight_args(DIARCHY_STREAM_CODEC=configured)
                self.assertEqual(self.option(argv, "--video-codec"), passed)
        degraded = self.moonlight_args(lan=(1, (40.0,) * 4), DIARCHY_STREAM_CODEC="AV1")
        self.assertEqual(self.option(degraded, "--video-codec"), "H.264")

    def test_auto_resolution_means_1080p(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            loader = Path(temp) / "config.sh"  # the environment is the whole configuration here
            loader.write_text("diarchy_config_load() { :; }\n")
            argv = self.moonlight_args(
                DIARCHY_CONFIG_SH=str(loader), DIARCHY_STREAM_RESOLUTION="auto", DIARCHY_STREAM_FPS="60",
                DIARCHY_STREAM_OVERLAY="0")
        self.assertEqual(self.option(argv, "--resolution"), "1920x1080")
        self.assertEqual(self.option(argv, "--bitrate"), "25000")

    def test_bitrate_follows_resolution_and_frame_rate(self) -> None:
        for resolution, fps, lan_rate, tailscale_rate in (
            ("1280x720", "60", "10000", "6000"),
            ("1920x1080", "30", "25000", "15000"),
            ("1920x1080", "60", "25000", "15000"),
            ("1920x1080", "90", "37500", "22500"),
            ("2560x1440", "60", "40000", "24000"),
            ("2560x1664", "60", "40000", "24000"),
            ("3840x2160", "60", "60000", "36000"),
            ("2560x1440", "120", "60000", "36000"),
        ):
            with self.subTest(resolution=resolution, fps=fps):
                env = {"DIARCHY_STREAM_RESOLUTION": resolution, "DIARCHY_STREAM_FPS": fps}
                self.assertEqual(self.option(self.moonlight_args(**env), "--bitrate"), lan_rate)
                away = self.moonlight_args(lan=None, remote=(0, (30.0,) * 4), **env)
                self.assertEqual(self.option(away, "--bitrate"), tailscale_rate)

    def test_a_learned_lan_address_is_used_when_the_configured_one_is_silent(self) -> None:
        result, connects, _, launches = self.run_client(
            lan=None, remote=None, learned=LEARNED_HOST, silent=LAN_HOST,
            probes_by_host={LEARNED_HOST: self.HEALTHY},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(launches[0][:2], ["stream", LEARNED_HOST])
        self.assertEqual(measured_hosts(connects), [LEARNED_HOST])

    def test_a_dead_address_after_the_answering_one_costs_no_time(self) -> None:
        started = time.monotonic()
        result, _, _, launches = self.run_client(lan=self.HEALTHY, remote=None, learned=LEARNED_HOST,
                                                 slow=LEARNED_HOST)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(launches[0][:2], ["stream", LAN_HOST])
        self.assertLess(time.monotonic() - started, 20)

    def test_a_port_that_answers_is_enough_when_no_sample_connects(self) -> None:
        result, _, _, _ = self.run_client(lan=(5, (3.0,)), remote=self.HEALTHY, args=("--dry-run",))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"route=lan host={LAN_HOST} profile=degraded loss_pct=100.0 median_ms=unavailable",
                      result.stdout)

    def test_the_name_lookup_is_not_part_of_the_latency(self) -> None:
        result, _, _, _ = self.run_client(lan=self.HEALTHY, remote=None, lookup=2.0, args=("--dry-run",))
        self.assertIn("profile=lan loss_pct=0.0 median_ms=3.000", result.stdout)

    def test_the_configured_address_is_preferred_over_learned_ones(self) -> None:
        launches = self.run_client(
            lan=self.HEALTHY, remote=None, learned=LEARNED_HOST, probes_by_host={LEARNED_HOST: self.HEALTHY},
        )[3]
        self.assertEqual(launches[0][:2], ["stream", LAN_HOST])

    def test_another_device_on_an_old_lan_address_is_never_chosen(self) -> None:
        remote = (0, (20.0,) * 4)
        launches = self.run_client(lan=self.HEALTHY, remote=remote, other_devices=LAN_HOST)[3]
        self.assertEqual(launches[0][:2], ["stream", TAILSCALE_HOST])
        result, _, _, launches = self.run_client(
            lan=self.HEALTHY, remote=remote, other_devices=LAN_HOST, args=("--force-lan",))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(launches, [])

    # --- the voice class: Moonlight's audio uses it, and some Wi-Fi networks lose it -----------------------------

    AWAY = (0, (20.0,) * 4)

    def echo_run(self, voice: int, best: int, *args: str, remote=AWAY):
        return self.run_client(lan=self.HEALTHY, remote=remote, echoes={LAN_HOST: (voice, best)}, args=args)

    def test_a_lan_that_loses_the_voice_class_is_not_used_when_tailscale_works(self) -> None:
        for voice, best in ((0, 5), (2, 5), (0, 1)):
            with self.subTest(voice=voice, best=best):
                result, _, _, launches = self.echo_run(voice, best)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(launches[0][:2], ["stream", TAILSCALE_HOST])
                self.assertIn("route=remote", result.stdout)
                lines = [line for line in result.stderr.splitlines() if line.startswith("diarchy-stream: ")]
                self.assertEqual(len(lines), 1, result.stderr)
                self.assertIn(f"{LAN_HOST} loses voice-class packets", lines[0])
                self.assertIn("Wi-Fi power saving on the host", lines[0])
                self.assertIn("setup checklist", lines[0])
                self.assertIn("using Tailscale", lines[0])

    def test_a_lan_that_carries_the_voice_class_is_used(self) -> None:
        # also when ICMP is blocked altogether: it says nothing then
        for voice, best in ((5, 5), (3, 5), (0, 0), (4, 0)):
            with self.subTest(voice=voice, best=best):
                result, _, _, launches = self.echo_run(voice, best)
                self.assertEqual(launches[0][:2], ["stream", LAN_HOST], result.stderr)
                self.assertNotIn("voice", result.stderr)

    def test_both_classes_are_asked_only_of_the_lan_host(self) -> None:
        self.echo_run(0, 5)
        self.assertEqual(sorted((call[call.index("-k") + 1], call[-1]) for call in self.pings),
                         [("BE", LAN_HOST), ("VO", LAN_HOST)])

    def test_without_tailscale_a_voice_lossy_lan_is_used_with_a_warning(self) -> None:
        for args, remote in (((), None), (("--force-lan",), self.AWAY)):
            with self.subTest(args=args):
                result, _, _, launches = self.echo_run(0, 5, *args, remote=remote)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(launches[0][:2], ["stream", LAN_HOST])
                self.assertIn("warning:", result.stderr)
                self.assertIn("loses voice-class packets", result.stderr)
                self.assertIn("Wi-Fi power saving on the host", result.stderr)

    def test_diagnose_gives_the_reason(self) -> None:
        result, _, _, launches = self.echo_run(0, 5, "--diagnose")
        self.assertEqual(launches, [])
        candidates = dict(line.split(" ", 1) for line in result.stdout.splitlines() if line.startswith("candidate="))
        self.assertIn("reachable=true", candidates["candidate=lan"])
        self.assertTrue(candidates["candidate=lan"].endswith(" reason=voice-class-lost"), result.stdout)
        self.assertNotIn("reason=", candidates["candidate=remote"])
        self.assertIn(f"route=remote host={TAILSCALE_HOST}", result.stdout)

    def test_overlay_flag_only_when_enabled(self) -> None:
        on = self.run_client(lan=(0, (3.0, 3.0, 3.0, 3.0)), remote=None,
                             extra_env={"DIARCHY_STREAM_OVERLAY": "1"})
        off = self.run_client(lan=(0, (3.0, 3.0, 3.0, 3.0)), remote=None,
                              extra_env={"DIARCHY_STREAM_OVERLAY": "0"})
        self.assertIn("--performance-overlay", on[3][0])
        self.assertNotIn("--performance-overlay", off[3][0])

    def test_config_resolution_and_fps_apply_to_lan_and_remote_but_degraded_clamps(self) -> None:
        extra = {"DIARCHY_STREAM_RESOLUTION": "2560x1440", "DIARCHY_STREAM_FPS": "144"}
        lan = self.run_client(lan=(0, (3.0,) * 4), remote=None, extra_env=extra)[3][0]
        remote = self.run_client(lan=None, remote=(0, (30.0,) * 4), extra_env=extra)[3][0]
        degraded = self.run_client(lan=(1, (40.0,) * 4), remote=None, extra_env=extra)[3][0]
        for argv, res, fps in ((lan, "2560x1440", "144"), (remote, "2560x1440", "144"),
                               (degraded, "1280x720", "60")):
            self.assertEqual(argv[argv.index("--resolution") + 1], res)
            self.assertEqual(argv[argv.index("--fps") + 1], fps)
        self.assertEqual(degraded[degraded.index("--video-codec") + 1], "H.264")
        self.assertEqual(degraded[degraded.index("--bitrate") + 1], "8000")

    def test_degraded_keeps_lower_configured_fps(self) -> None:
        argv = self.run_client(lan=(1, (40.0,) * 4), remote=None,
                               extra_env={"DIARCHY_STREAM_FPS": "30"})[3][0]
        self.assertEqual(argv[argv.index("--fps") + 1], "30")

    def test_empty_lan_host_is_never_probed(self) -> None:
        result, connects, routes, launches = self.run_client(
            lan=None, remote=(0, (30.0, 30.0, 30.0, 30.0)), lan_host=""
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(measured_hosts(connects), [TAILSCALE_HOST])
        self.assertEqual(len(launches), 1)

    def test_diagnose_prints_unset_for_missing_host(self) -> None:
        result, *_ = self.run_client(lan=None, remote=(0, (30.0, 30.0, 30.0, 30.0)),
                                     lan_host="", args=("--diagnose",))
        self.assertIn("candidate=lan host=unset reachable=false", result.stdout)

    def test_unconfigured_launcher_fails_with_loader_reason(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = Path(temp_dir)
            result = subprocess.run(
                [str(LAUNCHER)],
                env={"PATH": os.environ["PATH"], "HOME": str(temp),
                     "DIARCHY_CONFIG": str(temp / "missing.conf")},
                text=True, capture_output=True, check=False,
            )
        self.assertEqual(result.returncode, 1)
        self.assertIn("diarchy-stream: configuration could not be loaded", result.stderr)

    def test_lossy_local_path_uses_degraded_profile(self) -> None:
        result, _, _, moonlight_calls = self.run_client(
            lan=(1, (45.0, 50.0, 55.0)), remote=(0, (18.0, 20.0, 22.0, 24.0))
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("route=lan", result.stdout)
        self.assertIn("profile=degraded loss_pct=20.0", result.stdout)
        command = moonlight_calls[0]
        self.assertIn("1280x720", command)
        self.assertIn("60", command)
        self.assertIn("8000", command)
        self.assertIn("H.264", command)

    def test_high_latency_local_path_uses_degraded_profile(self) -> None:
        result, _, _, _ = self.run_client(
            lan=(0, (20.0, 30.0, 35.0, 40.0, 50.0)), remote=None, args=("--dry-run",)
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("profile=degraded", result.stdout)
        self.assertIn("median_ms=35.000", result.stdout)

    def test_unreachable_lan_falls_back_to_tailscale(self) -> None:
        result, connects, route_calls, moonlight_calls = self.run_client(
            lan=None, remote=(0, (18.0, 20.0, 22.0, 24.0))
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("route=remote", result.stdout)
        self.assertIn("profile=remote", result.stdout)
        self.assertEqual(measured_hosts(connects), [TAILSCALE_HOST])
        self.assertEqual(route_calls, [["-n", "get", TAILSCALE_HOST]])
        self.assertEqual(moonlight_calls[0][:3], ["stream", TAILSCALE_HOST, "Desktop"])

    def test_blocked_lan_service_falls_back_to_tailscale(self) -> None:
        result, connects, route_calls, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)),
            remote=(0, (18.0, 20.0, 22.0, 24.0)),
            service_failure=LAN_HOST,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("route=remote", result.stdout)
        self.assertEqual(measured_hosts(connects), [TAILSCALE_HOST])
        self.assertEqual(route_calls, [["-n", "get", TAILSCALE_HOST]])
        self.assertEqual(moonlight_calls[0][1], TAILSCALE_HOST)

    def test_lan_ip_routed_through_tunnel_falls_back_to_explicit_tailnet_host(self) -> None:
        result, _, _, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)),
            remote=(0, (18.0, 20.0, 22.0, 24.0)),
            lan_interface="utun4",
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("route=remote", result.stdout)
        self.assertEqual(moonlight_calls[0][1], TAILSCALE_HOST)

    def test_route_failure_makes_candidate_unavailable(self) -> None:
        result, _, _, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)),
            remote=None,
            route_failure=LAN_HOST,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unreachable on LAN and Tailscale", result.stderr)
        self.assertEqual(moonlight_calls, [])

    def test_force_remote_skips_lan_probe(self) -> None:
        result, connects, _, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)),
            remote=(0, (18.0, 20.0, 22.0, 24.0)),
            args=("--force-remote",),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(measured_hosts(connects), [TAILSCALE_HOST])
        self.assertIn("route=remote", result.stdout)
        self.assertEqual(moonlight_calls[0][1], TAILSCALE_HOST)

    def test_dry_run_never_launches_moonlight(self) -> None:
        result, connects, _, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)), remote=None, args=("--dry-run",)
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("profile=lan", result.stdout)
        self.assertEqual(moonlight_calls, [])
        # No proxy and no curlrc between the Mac and the host, and each connect is bounded.
        self.assertTrue(all(call[0] == "-q" and "--noproxy" in call and "--connect-timeout" in call
                            for call in connects), connects)

    def test_diagnose_measures_both_routes_without_launching(self) -> None:
        result, connects, _, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)),
            remote=(0, (18.0, 20.0, 22.0, 24.0)),
            args=("--diagnose",),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(measured_hosts(connects), [LAN_HOST, TAILSCALE_HOST])
        self.assertIn(f"candidate=lan host={LAN_HOST} reachable=true", result.stdout)
        self.assertIn(f"candidate=remote host={TAILSCALE_HOST} reachable=true", result.stdout)
        self.assertEqual(moonlight_calls, [])

    def test_both_routes_unreachable_fails_without_launch(self) -> None:
        result, _, _, moonlight_calls = self.run_client(lan=None, remote=None)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unreachable on LAN and Tailscale", result.stderr)
        self.assertEqual(moonlight_calls, [])

    def test_conflicting_force_flags_are_rejected_before_probing(self) -> None:
        result, connects, _, moonlight_calls = self.run_client(
            lan=(0, (3.0, 4.0, 5.0, 6.0)),
            remote=(0, (18.0, 20.0, 22.0, 24.0)),
            args=("--force-lan", "--force-remote"),
        )

        self.assertEqual(result.returncode, 64)
        self.assertIn("mutually exclusive", result.stderr)
        self.assertEqual(connects, [])
        self.assertEqual(moonlight_calls, [])


class ClientInstallerTests(unittest.TestCase):
    def make_install_environment(
        self, *, existing_bundle_id: str | None = None
    ) -> tuple[Path, dict[str, str]]:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        home = root / "home"
        tools = root / "tools"
        home.mkdir()
        tools.mkdir()

        fake_curl = tools / "curl"
        fake_sha256 = tools / "shasum"
        fake_hdiutil = tools / "hdiutil"
        fake_codesign = tools / "codesign"
        fake_spctl = tools / "spctl"
        fake_curl.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, sys\n"
            "output = pathlib.Path(sys.argv[sys.argv.index('-o') + 1])\n"
            "output.write_bytes(b'fake pinned dmg')\n"
        )
        fake_sha256.write_text(
            "#!/usr/bin/env bash\n"
            "printf '%s  %s\\n' "
            "'43617e5210d53968fcfb4a46526d1625a9056c6fe97e731673c31193dae776fc' "
            "\"${@: -1}\"\n"
        )
        fake_hdiutil.write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, plistlib, sys\n"
            "if sys.argv[1] == 'detach':\n"
            "    raise SystemExit(0)\n"
            "mount = pathlib.Path(sys.argv[sys.argv.index('-mountpoint') + 1])\n"
            "app = mount / 'Moonlight.app'\n"
            "binary = app / 'Contents' / 'MacOS' / 'Moonlight'\n"
            "binary.parent.mkdir(parents=True)\n"
            "binary.write_text('#!/usr/bin/env bash\\nexit 0\\n')\n"
            "binary.chmod(0o755)\n"
            "with (app / 'Contents' / 'Info.plist').open('wb') as handle:\n"
            "    plistlib.dump({\n"
            "        'CFBundleIdentifier': 'com.moonlight-stream.Moonlight',\n"
            "        'CFBundleExecutable': 'Moonlight',\n"
            "        'CFBundleName': 'Moonlight',\n"
            "    }, handle)\n"
        )
        fake_codesign.write_text("#!/usr/bin/env bash\nexit 0\n")
        fake_spctl.write_text("#!/usr/bin/env bash\nexit 0\n")
        for executable in (
            fake_curl,
            fake_sha256,
            fake_hdiutil,
            fake_codesign,
            fake_spctl,
        ):
            executable.chmod(0o755)

        if existing_bundle_id:
            existing = home / "Applications" / "Moonlight.app" / "Contents"
            existing.mkdir(parents=True)
            import plistlib

            with (existing / "Info.plist").open("wb") as handle:
                plistlib.dump({"CFBundleIdentifier": existing_bundle_id}, handle)

        return home, os.environ | {
            "HOME": str(home),
            "CURL_BIN": str(fake_curl),
            "SHA256_BIN": str(fake_sha256),
            "HDIUTIL_BIN": str(fake_hdiutil),
            "CODESIGN_BIN": str(fake_codesign),
            "SPCTL_BIN": str(fake_spctl),
        }

    def test_installer_dry_run_is_rootless_and_pinned(self) -> None:
        self.assertTrue(INSTALLER.exists(), "client/install.sh must exist")
        home, environment = self.make_install_environment()

        result = subprocess.run(
            [str(INSTALLER), "--dry-run"],
            env=environment,
            text=True,
            capture_output=True,
            check=False,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Moonlight 6.2.0", result.stdout)
        self.assertIn(
            "43617e5210d53968fcfb4a46526d1625a9056c6fe97e731673c31193dae776fc",
            result.stdout,
        )
        self.assertIn(str(home / "Applications" / "Moonlight.app"), result.stdout)
        self.assertNotIn("Launcher destination", result.stdout)
        self.assertNotIn("osacompile", result.stdout)
        self.assertNotIn("sudo", result.stdout.lower())
        self.assertFalse((home / "Applications").exists())
        self.assertFalse((home / ".local").exists())

    def test_installer_rejects_foreign_existing_moonlight_bundle(self) -> None:
        self.assertTrue(INSTALLER.exists(), "client/install.sh must exist")
        home, environment = self.make_install_environment(
            existing_bundle_id="example.foreign.app"
        )

        result = subprocess.run(
            [str(INSTALLER)],
            env=environment,
            text=True,
            capture_output=True,
            check=False,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to replace", result.stderr)
        info = home / "Applications" / "Moonlight.app" / "Contents" / "Info.plist"
        self.assertTrue(info.exists())

    def test_installer_is_idempotent_and_installs_owned_bundles(self) -> None:
        self.assertTrue(INSTALLER.exists(), "client/install.sh must exist")
        home, environment = self.make_install_environment()

        first = subprocess.run(
            [str(INSTALLER)],
            env=environment,
            text=True,
            capture_output=True,
            check=False,
        )
        second = subprocess.run(
            [str(INSTALLER)],
            env=environment,
            text=True,
            capture_output=True,
            check=False,
        )

        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(second.returncode, 0, second.stderr)
        moonlight = home / "Applications" / "Moonlight.app"
        launcher = home / "Applications" / "Diarchy.app"
        self.assertTrue((moonlight / "Contents" / "MacOS" / "Moonlight").exists())
        self.assertFalse(launcher.exists())
        self.assertTrue((home / ".local" / "bin" / "diarchy-stream").exists())
        self.assertTrue(
            (home / ".local" / "bin" / "diarchy-client-doctor").exists()
        )
        self.assertTrue((home / ".local" / "bin" / "diarchy-config.sh").exists())
        self.assertTrue((home / ".local" / "bin" / "diarchy-route.sh").exists())
        self.assertEqual(
            (home / ".local" / "bin" / "diarchy-config.sh").read_bytes(),
            (CLIENT / "diarchy-config.sh").read_bytes(),
        )
        self.assertEqual(
            (home / ".local" / "bin" / "diarchy-config.sh").stat().st_mode & 0o777,
            0o755,
        )

    def test_installer_never_touches_an_existing_launcher_bundle(self) -> None:
        home, environment = self.make_install_environment()
        marker = home / "Applications" / "Diarchy.app" / "Contents" / "marker"
        marker.parent.mkdir(parents=True)
        marker.write_text("keep")
        result = subprocess.run([str(INSTALLER)], env=environment, text=True,
                                capture_output=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(marker.read_text(), "keep")

    def make_doctor_environment(
        self, bundle_id: str
    ) -> tuple[Path, dict[str, str]]:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        home = root / "home"
        tools = root / "tools"
        home.mkdir()
        tools.mkdir()
        app = home / "Applications" / "Diarchy.app" / "Contents"
        app.mkdir(parents=True)
        (app / "Info.plist").write_text(bundle_id)
        moonlight = home / "Applications" / "Moonlight.app" / "Contents"
        (moonlight / "MacOS").mkdir(parents=True)
        (moonlight / "MacOS" / "Moonlight").write_text("#!/usr/bin/env bash\nexit 0\n")
        (moonlight / "MacOS" / "Moonlight").chmod(0o755)
        (moonlight / "Info.plist").write_text(MOONLIGHT_BUNDLE_ID)
        launcher = home / ".local" / "bin" / "diarchy-stream"
        launcher.parent.mkdir(parents=True)
        launcher.write_text("#!/usr/bin/env bash\nexit 0\n")
        launcher.chmod(0o755)
        for name in ("codesign", "spctl"):
            tool = tools / name
            tool.write_text("#!/usr/bin/env bash\nexit 0\n")
            tool.chmod(0o755)
        plistbuddy = tools / "PlistBuddy"
        plistbuddy.write_text(
            "#!/usr/bin/env python3\n"
            "import pathlib, sys\n"
            "print(pathlib.Path(sys.argv[-1]).read_text())\n"
        )
        plistbuddy.chmod(0o755)
        return home, os.environ | {
            "HOME": str(home),
            "CODESIGN_BIN": str(tools / "codesign"),
            "SPCTL_BIN": str(tools / "spctl"),
            "PLIST_BUDDY_BIN": str(plistbuddy),
            "DIARCHY_CONFIG_SH": str(CLIENT / "diarchy-config.sh"),
            "DIARCHY_CONFIG": str(root / "missing.conf"),
            "DIARCHY_SSH_USER": "tester",
            "DIARCHY_LAN_HOST": LAN_HOST,
            "DIARCHY_TAILSCALE_HOST": TAILSCALE_HOST,
        }

    def test_doctor_accepts_owned_launcher_bundle(self) -> None:
        home, environment = self.make_doctor_environment(LAUNCHER_BUNDLE_ID)
        result = subprocess.run([str(DOCTOR)], env=environment, text=True,
                                capture_output=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("[ok] Diarchy launcher", result.stdout)

    def test_doctor_rejects_foreign_launcher_bundle(self) -> None:
        home, environment = self.make_doctor_environment("example.foreign.app")
        result = subprocess.run([str(DOCTOR)], env=environment, text=True,
                                capture_output=True, check=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("[fail] Diarchy launcher", result.stderr)
    def test_doctor_reports_configuration_failure(self) -> None:
        home, environment = self.make_doctor_environment(LAUNCHER_BUNDLE_ID)
        environment["DIARCHY_CONFIG_SH"] = str(home / "missing-loader.sh")
        result = subprocess.run([str(DOCTOR)], env=environment, text=True,
                                capture_output=True, check=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("[fail] Diarchy configuration loads", result.stderr)

if __name__ == "__main__":
    unittest.main()
