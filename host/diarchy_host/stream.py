"""Streaming commands for the Diarchy agent."""
from __future__ import annotations

import base64
import json
import os
import re
import socket
import ssl
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from fractions import Fraction
from urllib.parse import urlsplit
from pathlib import Path

from . import common, gpu, outputs
from .common import AgentError

PIN_RE = re.compile(r"[0-9]{4}")
NAME_RE = re.compile(r"[A-Za-z0-9 ._-]{1,40}")
MODE_RE = re.compile(r"([1-9][0-9]{2,3})x([1-9][0-9]{2,3})@([1-9][0-9]{1,2})")
SCALES = ("1", "1.25", "1.5", "1.6", "2")
DEFAULT_SIZE = (1920, 1080)  # the headless default of `diarchy-display`: what --scale applies to without --mode
CODECS = ("h264", "hevc", "av1")
LOOPBACK = {"localhost", "127.0.0.1", "::1"}


def _parse_pair(args: list[str]) -> tuple[str, str]:
    if len(args) != 5 or args[0] != "pair":
        raise AgentError("usage", "usage: stream pair --pin PIN --name NAME")
    seen: dict[str, str] = {}
    i = 1
    while i < len(args):
        flag = args[i]
        if flag not in ("--pin", "--name") or flag in seen or i + 1 >= len(args):
            raise AgentError("usage", "usage: stream pair --pin PIN --name NAME")
        value = args[i + 1]
        seen[flag] = value
        i += 2
    if set(seen) != {"--pin", "--name"}:
        raise AgentError("usage", "usage: stream pair --pin PIN --name NAME")
    pin, name = seen["--pin"], seen["--name"]
    if PIN_RE.fullmatch(pin) is None or NAME_RE.fullmatch(name) is None:
        raise AgentError("usage", "invalid PIN or name")
    return pin, name


def _credentials() -> tuple[str, str]:
    path = common.resolve_bin("DIARCHY_SUNSHINE_CREDENTIALS", str(common.home() / ".config/sunshine/.diarchy-ui"))
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError as error:
        raise AgentError("not_installed", "Sunshine credentials are not installed") from error
    values: dict[str, str] = {}
    for line in lines:
        key, separator, value = line.partition("=")
        if separator and key in ("username", "password"):
            values[key] = value
    if not values.get("username") or "password" not in values or not values["password"]:
        raise AgentError("not_installed", "Sunshine credentials are not installed")
    return values["username"], values["password"]


def _post_pin(url: str, user: str, password: str, pin: str, name: str, timeout: float) -> tuple[int, object]:
    auth = base64.b64encode(f"{user}:{password}".encode()).decode("ascii")
    request = urllib.request.Request(
        url.rstrip("/") + "/api/pin",
        data=json.dumps({"pin": pin, "name": name}, separators=(",", ":")).encode(),
        headers={"Content-Type": "application/json", "Authorization": f"Basic {auth}"},
        method="POST",
    )
    context = None
    parsed = urlsplit(url)
    if parsed.scheme == "https" and parsed.hostname in LOOPBACK:
        context = ssl._create_unverified_context()
    try:
        with urllib.request.urlopen(request, timeout=timeout, context=context) as response:
            try:
                payload = json.loads(response.read().decode())
            except (UnicodeDecodeError, ValueError) as error:
                raise AgentError("pair_failed", "Sunshine returned an invalid pairing response") from error
            if not isinstance(payload, dict):
                raise AgentError("pair_failed", "Sunshine returned an invalid pairing response")
            return response.status, payload
    except urllib.error.HTTPError as error:
        if error.code in (401, 403):
            error.close()
            raise AgentError("pair_failed", "Sunshine rejected credentials") from error
        try:
            payload = json.loads(error.read().decode())
        except (ValueError, OSError):
            payload = None
        finally:
            error.close()
        return error.code, payload
    except (urllib.error.URLError, TimeoutError, OSError) as error:
        raise AgentError("sunshine_unreachable", "Sunshine is unreachable") from error


def pair(args: list[str]) -> dict:
    pin, name = _parse_pair(args)
    user, password = _credentials()
    url = os.environ.get("DIARCHY_SUNSHINE_URL", "https://localhost:47990")
    try:
        timeout = float(os.environ.get("DIARCHY_STREAM_PAIR_TIMEOUT", "20"))
        interval = float(os.environ.get("DIARCHY_STREAM_PAIR_INTERVAL", "1"))
    except ValueError as error:
        raise AgentError("usage", "invalid pair timing configuration") from error
    deadline = time.monotonic() + max(0.0, timeout)
    last_error = "pair_failed"
    while True:
        try:
            status, payload = _post_pin(url, user, password, pin, name, max(0.01, min(5.0, deadline - time.monotonic())))
            if status == 200 and isinstance(payload, dict):
                state = payload.get("status")
                if state is True or state == "true":
                    return {"paired": True}
                if state is False or state == "false":
                    last_error = "pair_failed"
                else:
                    raise AgentError("pair_failed", "Sunshine returned an invalid pairing status")
            else:
                raise AgentError("pair_failed", "Sunshine pairing failed")
        except AgentError as error:
            if error.code not in ("sunshine_unreachable",):
                raise
            last_error = error.code
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise AgentError(last_error, "Sunshine pairing timed out")
        time.sleep(min(max(0.0, interval), remaining))



DEFAULT_PROBE_ADDR = "127.0.0.1:47984"
DEFAULT_READY_TIMEOUT = "8"
DEFAULT_CHECK_TIMEOUT = "3"  # how long the log of a fresh Sunshine may take to satisfy the check


def _readiness_config() -> tuple[str, int, float, float]:
    address = os.environ.get("DIARCHY_SUNSHINE_PROBE_ADDR") or DEFAULT_PROBE_ADDR
    host, _, port = address.rpartition(":")
    try:
        timeout = float(os.environ.get("DIARCHY_SUNSHINE_READY_TIMEOUT") or DEFAULT_READY_TIMEOUT)
        check_timeout = float(os.environ.get("DIARCHY_SUNSHINE_CHECK_TIMEOUT") or DEFAULT_CHECK_TIMEOUT)
        if not host:
            raise ValueError(address)
        return host, int(port), max(0.0, timeout), max(0.0, check_timeout)
    except ValueError as error:
        raise AgentError("usage", "invalid Sunshine readiness configuration") from error


def _wait_listening(host: str, port: int, timeout: float) -> None:
    """`active` only means Sunshine's process forked; wait until it accepts TCP so the client's route probe succeeds."""
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        try:
            socket.create_connection((host, port), timeout=max(0.05, min(1.0, remaining))).close()
            return
        except OSError:
            pass
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise AgentError("service_failed", "Sunshine did not start listening")
        time.sleep(min(0.2, remaining))


def _service_failed(action: str, unit: str, result) -> AgentError:
    detail = (result.stderr or result.stdout or "").strip()
    return AgentError("service_failed", f"systemctl --user {action} {unit} failed" + (f": {detail}" if detail else ""))


def _stop_units(*units: str) -> None:
    """Stop every unit, then fail unless all of them are really down."""
    failure: AgentError | None = None
    for unit in units:
        result = common.systemctl_user("stop", unit)
        if result.returncode != 0 and failure is None:
            failure = _service_failed("stop", unit, result)
    if failure is not None:
        raise failure
    for unit in units:
        if common.unit_running(unit):
            raise AgentError("service_failed", f"{unit} is still active after stop")


def _display_output(action: str) -> str | None:
    """The output `diarchy-display reconcile|status` names (its first line), or `None`."""
    display = common.resolve_bin("DIARCHY_DISPLAY_BIN", str(common.home() / ".local/bin/diarchy-display"))
    try:
        result = common.run([display, action])
    except AgentError:
        return None
    lines = result.stdout.splitlines()
    return lines[0].strip() or None if result.returncode == 0 and lines else None


def _pin_conf(output: str | None, audio: bool) -> tuple[gpu.CaptureGpu | None, bool]:
    """Sunshine reads its conf at start: encode on the GPU that renders `output` (see `gpu`) and capture the host's
    audio or not. Returns the GPU and whether the conf changed."""
    conf = common.home() / ".config/sunshine/sunshine.conf"
    sysfs = Path(os.environ.get("DIARCHY_SYSFS_ROOT") or "/sys")
    found = gpu.resolve_capture_gpu(output, sysfs)
    try:
        changed = gpu.apply_to_conf(conf, found, "enabled" if audio else "disabled")
    except OSError as error:
        raise AgentError("config_write_failed", f"cannot write {conf}: {error.strerror or error}") from error
    return found, changed


USAGE = ("usage: stream {start|configure} [--output auto|virtual|NAME] [--mode WxH@R] [--scale 1|1.25|1.5|1.6|2]"
         " [--audio on|off] | stop | status | pair")


@dataclass(frozen=True)
class Options:
    """What `start` and `configure` were asked for."""
    output: str
    mode: str | None
    scale: str | None
    audio: bool


def _parse_options(args: list[str]) -> Options:
    values: dict[str, str] = {}
    for index in range(0, len(args), 2):
        flag = args[index]
        if flag not in ("--output", "--mode", "--scale", "--audio") or flag in values or index + 1 == len(args):
            raise AgentError("usage", USAGE)
        values[flag] = args[index + 1]
    output = values.get("--output", "auto")
    if output != "auto":
        outputs.resolve_output(output, None)  # a bad name is a usage error
    audio = values.get("--audio", "on")
    if audio not in ("on", "off"):
        raise AgentError("usage", "--audio is on or off")
    mode, scale = values.get("--mode"), values.get("--scale")
    width, height = DEFAULT_SIZE
    if mode is not None:
        match = MODE_RE.fullmatch(mode)
        width, height, rate = (int(part) for part in match.groups()) if match else (0, 0, 0)
        if not (640 <= width <= 7680 and 480 <= height <= 4320 and 24 <= rate <= 240):
            raise AgentError("usage", "--mode is WxH@R: width 640-7680, height 480-4320, rate 24-240")
    if scale is not None:
        if scale not in SCALES:
            raise AgentError("usage", f"--scale is one of {', '.join(SCALES)}")
        if any((size / Fraction(scale)).denominator != 1 for size in (width, height)):
            raise AgentError("usage", f"--scale {scale} does not divide {width}x{height} into whole pixels")
    return Options(output, mode, scale, audio == "on")


def _display_env_path() -> Path:
    override = os.environ.get("DIARCHY_DISPLAY_ENV")
    return Path(override) if override else common.config_home() / "diarchy/display.env"


def _save_display(options: Options) -> bool:
    """Save the requested display where every `diarchy-display` caller (the display service, Sunshine's ExecStartPre,
    the installer) reads it. `auto` is resolved again on every pass. Returns whether the saved value changed."""
    path = _display_env_path()
    text = f"PHYSICAL_OUTPUT={options.output}\n"
    if options.mode:
        text += f"HEADLESS_MODE={options.mode}\n"
    if options.scale:
        text += f"HEADLESS_SCALE={options.scale}\n"
    try:
        previous = path.read_text(encoding="utf-8")
    except OSError:
        previous = None
    if previous == text:
        return False
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    except OSError as error:
        raise AgentError("config_write_failed", f"cannot write {path}: {error.strerror or error}") from error
    return True


def _configure(options: Options) -> dict:
    """The pin alone, without starting anything or touching the monitors: the installer runs it so the encoder it
    validates is the one `start` will use."""
    _save_display(options)
    found, _ = _pin_conf(_display_output("status"), options.audio)
    return {"adapter_name": found.render_node if found else None, "encoder": found.encoder if found else None}


def _start(options: Options) -> dict:
    sunshine = common.home() / ".local/bin/sunshine"
    if not sunshine.is_file() or not os.access(sunshine, os.X_OK):
        raise AgentError("not_installed", "Sunshine is not installed")
    host, port, timeout, check_timeout = _readiness_config()
    common.require_hyprland_session()
    kvm_was_running = common.unit_running(common.UNIT_KVM)
    if kvm_was_running:
        _stop_units(common.UNIT_KVM)
    try:
        display_changed = _save_display(options)
        output = _display_output("reconcile")
        _, conf_changed = _pin_conf(output, options.audio)
        # `start` would not make running units read the new display or conf.
        if (display_changed or conf_changed) and common.unit_running(common.UNIT_STREAM_DISPLAY):
            _start_units("restart", common.UNIT_STREAM_DISPLAY, common.UNIT_STREAM_SUNSHINE)
        _start_units("start", common.UNIT_STREAM_DISPLAY, common.UNIT_STREAM_SUNSHINE)
        if not common.unit_active(common.UNIT_STREAM_DISPLAY) or not common.unit_active(common.UNIT_STREAM_SUNSHINE):
            raise AgentError("service_failed", "streaming service failed to start")
        _wait_listening(host, port, timeout)
    except BaseException:  # also an interrupted start must not leave windows on the headless output
        _roll_back_start(kvm_was_running)
        raise
    encoder, codecs, warning = _logged_capabilities(check_timeout)
    return {"service_active": True, "encoder": encoder, "codecs": codecs, "output": output, "warning": warning}


def _start_units(action: str, *units: str) -> None:
    result = common.systemctl_user(action, *units)
    if result.returncode != 0:
        raise _service_failed(action, " ".join(units), result)


def _roll_back_start(kvm_was_running: bool) -> None:
    """Best effort after a failed start: stop half-started stream units, give the workspaces back to a physical
    monitor, and start KVM again if it ran before. The original error stays the reported one."""
    for unit in (common.UNIT_STREAM_SUNSHINE, common.UNIT_STREAM_DISPLAY):
        common.systemctl_user("stop", unit)
    _try_restore_display()
    if kvm_was_running:
        common.systemctl_user("start", common.UNIT_KVM)


def _try_restore_display() -> None:
    """`restore_display` on a failure path: the original error stays the reported one."""
    try:
        outputs.restore_display()
    except AgentError:
        pass


def _stop() -> dict:
    try:
        _stop_units(common.UNIT_STREAM_SUNSHINE, common.UNIT_STREAM_DISPLAY)
    except AgentError:
        _try_restore_display()
        raise
    if common.hyprland_session_present():
        outputs.restore_display()
    return {"service_active": False, "encoder": None}

def _capabilities() -> tuple[str, list[str], str | None]:
    """The hardware encoder and codecs in the log of Sunshine's current invocation, and why the check of that log
    failed (`None` when it passed)."""
    checker = common.resolve_bin("DIARCHY_SUNSHINE_CHECK_BIN",
                                 str(common.home() / ".local/bin/diarchy-check-sunshine-service"))
    try:
        result = common.run([checker, "--capabilities"])
    except AgentError as error:
        return "unknown", [], error.message
    words = result.stdout.split()
    if result.returncode == 0 and words and words[0] in ("nvenc", "vaapi"):
        return words[0], [codec for codec in words[1:] if codec in CODECS], None
    lines = [line.strip() for line in result.stderr.splitlines() if line.strip()]
    failed = [line.removeprefix("[fail] ") for line in lines if line.startswith("[fail] ")]
    return "unknown", [], (failed or lines or ["Sunshine's capture and encoder check failed"])[-1]


def _logged_capabilities(timeout: float) -> tuple[str, list[str], str | None]:
    """`_capabilities` of a fresh start: journald may still be writing the lines, so a failure is asked again."""
    deadline = time.monotonic() + timeout
    while True:
        found = _capabilities()
        if found[2] is None or time.monotonic() >= deadline:
            return found
        time.sleep(0.2)


def _status() -> dict:
    active = common.unit_active(common.UNIT_STREAM_DISPLAY) and common.unit_active(common.UNIT_STREAM_SUNSHINE)
    return {"service_active": active, "encoder": _capabilities()[0] if active else None}


def handle(args: list[str]) -> dict:
    if not args:
        raise AgentError("usage", USAGE)
    if args[0] == "start":
        return _start(_parse_options(args[1:]))
    if args[0] == "stop" and len(args) == 1:
        return _stop()
    if args[0] == "status" and len(args) == 1:
        return _status()
    if args[0] == "configure":
        return _configure(_parse_options(args[1:]))
    if args[0] == "pair":
        return pair(args)
    raise AgentError("usage", USAGE)
