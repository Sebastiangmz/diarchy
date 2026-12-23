from __future__ import annotations

import json
import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "host" / "diarchy-display"


def lua_move(workspace: int, output: str) -> list[str]:
    return [
        "dispatch",
        f'hl.dsp.workspace.move({{ workspace = "{workspace}", monitor = "{output}" }})',
    ]


def lua_focus_monitor(output: str) -> list[str]:
    return ["dispatch", f'hl.dsp.focus({{ monitor = "{output}" }})']


def lua_focus(workspace: int) -> list[str]:
    return ["dispatch", f'hl.dsp.focus({{ workspace = "{workspace}" }})']


LUA_RULE = [
    "eval",
    'hl.monitor({ output = "DIARCHY", mode = "1920x1080@75", position = "0x0", scale = 1 })',
]


class DisplayCommandTests(unittest.TestCase):
    def run_display(
        self,
        action: str,
        *,
        monitors: list[dict[str, object]],
        workspaces: list[dict[str, object]] | None = None,
        active_workspace: int = 1,
        instances: list[dict[str, object]] | None = None,
        raw_instances: str | None = None,
        inherited_instance: tuple[str, str] | None = None,
        required_instance: tuple[str, str] | None = None,
        fail_monitor_query: bool = False,
        watch_event: str | None = None,
        socat_exit: int = 0,
        socat_sequence: list[dict[str, object]] | None = None,
        systemctl_exit: int = 0,
        physical: str | None = "eDP-1",
        lid: str | None = None,
        env_file: str | None = None,
        mode: str = "lua",
        remove_reply: str | None = None,
        headless_mode: str | None = "1920x1080@75",
        create_reply: str | None = None,
        output_already_gone: bool = False,
        journal: list[dict[str, object]] | None = None,
        timeout: float = 30,  # a bound for hangs: each case spawns many processes on a shared machine
    ) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
        self.assertTrue(SCRIPT.exists(), "host/diarchy-display must exist")

        with tempfile.TemporaryDirectory() as temp_dir:
            temp = Path(temp_dir)
            state_path = temp / "state.json"
            log_path = temp / "commands.jsonl"
            fake_hyprctl = temp / "hyprctl"
            fake_socat = temp / "socat"
            fake_systemctl = temp / "systemctl"
            state_path.write_text(
                json.dumps(
                    {
                        "monitors": monitors,
                        "workspaces": workspaces or [],
                        "active_workspace": active_workspace,
                        "fail_monitors": fail_monitor_query,
                    }
                )
            )
            fake_hyprctl.write_text(
                textwrap.dedent(
                    """\
                    #!/usr/bin/env python3
                    import json
                    import os
                    import re
                    import sys
                    from pathlib import Path

                    args = sys.argv[1:]
                    state = json.loads(Path(os.environ["FAKE_HYPR_STATE"]).read_text())
                    if args != ["instances", "-j"] and "FAKE_REQUIRED_SIGNATURE" in os.environ:
                        if (
                            os.environ.get("HYPRLAND_INSTANCE_SIGNATURE")
                            != os.environ["FAKE_REQUIRED_SIGNATURE"]
                            or os.environ.get("WAYLAND_DISPLAY")
                            != os.environ["FAKE_REQUIRED_WAYLAND"]
                        ):
                            print("Hyprland instance pair is inconsistent!", file=sys.stderr)
                            raise SystemExit(55)
                    if args == ["-j", "monitors", "all"]:
                        if state.get("fail_monitors", False):
                            raise SystemExit(42)
                        print(json.dumps(state["monitors"]))
                    elif args == ["-j", "workspaces"]:
                        print(json.dumps(state["workspaces"]))
                    elif args == ["-j", "activeworkspace"]:
                        print(json.dumps({"id": state["active_workspace"]}))
                    elif args == ["instances", "-j"]:
                        print(os.environ["FAKE_HYPR_INSTANCES"])
                    else:
                        mode = os.environ.get("FAKE_HYPR_MODE", "lua")
                        verb = args[0]
                        is_lua = len(args) > 1 and args[1].startswith("hl.dsp.")
                        move = re.search(r'move\\(\\{ workspace = "(\\d+)", monitor = "([^"]+)"', args[-1])

                        def save():
                            Path(os.environ["FAKE_HYPR_STATE"]).write_text(json.dumps(state))

                        def drop(name):
                            state["monitors"] = [m for m in state["monitors"] if m["name"] != name]
                            arrange()

                        def width(m):
                            side = m.get("height" if m.get("transform", 0) % 2 else "width", 0)
                            return side / m.get("scale", 1)

                        def arrange():
                            # explicit positions first, then every `auto` monitor right of all placed ones
                            placed = [m for m in state["monitors"] if not m.get("auto") and not m.get("disabled")]
                            for m in state["monitors"]:
                                if m.get("auto") and not m.get("disabled"):
                                    m["x"] = int(max([0] + [p.get("x", 0) + width(p) for p in placed]))
                                    m["y"] = 0
                                    placed.append(m)
                            save()

                        def rule(name, mode, position, scale):
                            size, rate = mode.split("@")
                            for m in state["monitors"]:
                                if m["name"] == name:
                                    x, y = position.split("x")
                                    m.update(width=int(size.split("x")[0]), height=int(size.split("x")[1]),
                                             refreshRate=float(rate), x=int(x), y=int(y), scale=float(scale),
                                             disabled=False, auto=False)
                            arrange()

                        def focus(monitor):
                            for m in state["monitors"]:
                                m["focused"] = m["name"] == monitor
                            save()

                        def move_workspace(number, to):
                            for workspace in state["workspaces"]:
                                if workspace["id"] == number:
                                    for m in state["monitors"]:
                                        if m["name"] != to and m.get("activeWorkspace", {}).get("id") == number:
                                            m["activeWorkspace"] = {"id": 90 + number}  # Hyprland makes an empty one
                                    workspace["monitor"] = to
                            save()

                        def apply(args):
                            text = args[-1]
                            if args[0] == "eval":
                                found = re.search(r'output = "([^"]+)", mode = "([^"]+)", position = "([^"]+)", '
                                                  r'scale = ([0-9.]+)', text)
                                rule(*found.groups())
                            elif args[0] == "keyword":
                                rule(*args[2].split(","))
                            elif found := re.search(r'focus\(\{ monitor = "([^"]+)"', text):
                                focus(found[1])
                            elif found := re.search(r'focus\(\{ workspace = "(\d+)"', text):
                                for workspace in state["workspaces"]:
                                    if workspace["id"] == int(found[1]):
                                        for m in state["monitors"]:
                                            if m["name"] == workspace["monitor"]:
                                                m["activeWorkspace"] = {"id": workspace["id"]}
                                                focus(m["name"])

                        if verb == "output":
                            if args[1] == "create" and not any(m["name"] == args[3] for m in state["monitors"]) \
                                    and "FAKE_CREATE_REPLY" not in os.environ:
                                state["monitors"].append(
                                    {"name": args[3], "auto": True, "width": 1920, "height": 1080, "scale": 1,
                                     "activeWorkspace": {"id": 80}})
                                arrange()
                            if args[1] == "create" and "FAKE_CREATE_REPLY" in os.environ:
                                state["monitors"].append({"name": args[3]})
                                save()
                                print(os.environ["FAKE_CREATE_REPLY"])
                            elif args[1] == "remove" and "FAKE_REMOVE_REPLY" in os.environ:
                                if os.environ.get("FAKE_OUTPUT_GONE"):
                                    drop(args[2])
                                print(os.environ["FAKE_REMOVE_REPLY"])
                            else:
                                if args[1] == "remove":
                                    drop(args[2])
                                print("ok")
                        elif mode == "broken":
                            print("error: boom")
                        elif mode == "lua":
                            if verb == "eval" or (verb == "dispatch" and is_lua):
                                if move:
                                    move_workspace(int(move[1]), move[2])
                                else:
                                    apply(args)
                                print("ok")
                            elif verb == "keyword":
                                print("keyword can't work with non-legacy parsers. Use eval.")
                            else:
                                print("error: ... ')' expected near '1'")
                        else:
                            if verb == "eval":
                                print("eval is only supported with the lua config manager")
                            elif verb == "dispatch" and is_lua:
                                print("Invalid dispatcher")
                            else:
                                if verb == "keyword":
                                    apply(args)
                                print("ok")
                        # last: a test that waits for this line then changes the state must not be overwritten
                        with Path(os.environ["FAKE_HYPR_LOG"]).open("a") as log:
                            log.write(json.dumps(args) + "\\n")
                    """
                )
            )
            fake_hyprctl.chmod(0o755)
            fake_socat.write_text(
                textwrap.dedent(
                    """\
                    #!/usr/bin/env python3
                    import json
                    import os
                    from pathlib import Path

                    attempt_path = Path(os.environ["FAKE_SOCAT_ATTEMPT"])
                    attempt = int(attempt_path.read_text()) if attempt_path.exists() else 0
                    sequence = json.loads(os.environ["FAKE_SOCAT_SEQUENCE"])
                    entry = sequence[min(attempt, len(sequence) - 1)]
                    attempt_path.write_text(str(attempt + 1))
                    with Path(os.environ["FAKE_HYPR_LOG"]).open("a") as log:
                        log.write(json.dumps(["socat"]) + "\\n")
                    import time
                    deadline = time.monotonic() + 10
                    log_path = Path(os.environ["FAKE_HYPR_LOG"])
                    while entry.get("until") and log_path.read_text().count(entry["until"]) < entry.get("times", 1):
                        if time.monotonic() > deadline:
                            raise SystemExit(99)
                        time.sleep(0.02)
                    event = entry.get("event")
                    if event:
                        state_path = Path(os.environ["FAKE_HYPR_STATE"])
                        state = json.loads(state_path.read_text())
                        if event.startswith("monitorremoved"):
                            for monitor in state["monitors"]:
                                if monitor["name"] == "eDP-1":
                                    monitor["disabled"] = True
                        if entry.get("fail_monitor_after_event"):
                            state["fail_monitors"] = True
                        state_path.write_text(json.dumps(state))
                        print(event, flush=True)
                    raise SystemExit(int(entry["exit"]))
                    """
                )
            )
            fake_socat.chmod(0o755)
            fake_journalctl = temp / "journalctl"
            fake_journalctl.write_text(
                textwrap.dedent(
                    """\
                    #!/usr/bin/env python3
                    import json
                    import os
                    import sys
                    import time
                    from pathlib import Path

                    with Path(os.environ["FAKE_JOURNAL_LOG"]).open("a") as log:
                        log.write(" ".join(sys.argv[1:]) + "\\n")
                    commands = Path(os.environ["FAKE_HYPR_LOG"])
                    # `{"exit": N}` ends one run of journalctl; the next run continues after it.
                    runs = Path(os.environ["FAKE_JOURNAL_LOG"]).read_text().count("\\n")
                    steps = json.loads(os.environ["FAKE_JOURNAL"])
                    for _ in range(runs - 1):
                        ends = [index for index, step in enumerate(steps) if "exit" in step]
                        steps = steps[ends[0] + 1:] if ends else []
                    for step in steps:
                        if "exit" in step:
                            raise SystemExit(step["exit"])
                        deadline = time.monotonic() + 10
                        while "wait" in step and not (
                            commands.exists() and commands.read_text().count(step["wait"]) >= step.get("times", 1)
                        ):
                            if time.monotonic() > deadline:
                                raise SystemExit(1)
                            time.sleep(0.02)
                        if "workspaces" in step or "focus" in step:
                            path = Path(os.environ["FAKE_HYPR_STATE"])
                            state = json.loads(path.read_text())
                            state["workspaces"] = step.get("workspaces", state["workspaces"])
                            if "focus" in step:  # the pointer moved there
                                for monitor in state["monitors"]:
                                    monitor["focused"] = monitor["name"] == step["focus"]
                            path.write_text(json.dumps(state))
                        if "line" in step:
                            print(step["line"], flush=True)
                    time.sleep(30)
                    """
                )
            )
            fake_journalctl.chmod(0o755)
            fake_systemctl.write_text(
                "#!/usr/bin/env bash\n"
                'printf "%s\\n" "$*" >>"$FAKE_SYSTEMCTL_LOG"\n'
                'exit "$FAKE_SYSTEMCTL_EXIT"\n'
            )
            fake_systemctl.chmod(0o755)

            default_instances = [
                {
                    "instance": "fake-signature",
                    "wl_socket": "wayland-test",
                    "pid": 1,
                    "time": 1,
                }
            ]
            env = os.environ | {
                "HYPRCTL_BIN": str(fake_hyprctl),
                "SOCAT_BIN": str(fake_socat),
                "SYSTEMCTL_BIN": str(fake_systemctl),
                "FAKE_HYPR_STATE": str(state_path),
                "FAKE_HYPR_LOG": str(log_path),
                "FAKE_HYPR_INSTANCES": raw_instances
                if raw_instances is not None
                else json.dumps(instances or default_instances),
                "FAKE_SOCAT_SEQUENCE": json.dumps(
                    socat_sequence
                    or [{"event": watch_event or "", "exit": socat_exit}]
                ),
                "FAKE_SOCAT_ATTEMPT": str(temp / "socat-attempt"),
                "FAKE_SYSTEMCTL_EXIT": str(systemctl_exit),
                "FAKE_SYSTEMCTL_LOG": str(temp / "systemctl.log"),
                "FAKE_HYPR_MODE": mode,
                "DIARCHY_DISPLAY_ENV": str(temp / "display.env"),
                "HEADLESS_OUTPUT": "DIARCHY",
                "JOURNALCTL_BIN": str(fake_journalctl),
                "FAKE_JOURNAL": json.dumps(journal or []),
                "FAKE_JOURNAL_LOG": str(temp / "journal.log"),
            }
            env.pop("HEADLESS_SCALE", None)
            if headless_mode is None:
                env.pop("HEADLESS_MODE", None)
            else:
                env["HEADLESS_MODE"] = headless_mode
            if create_reply is not None:
                env["FAKE_CREATE_REPLY"] = create_reply
            if output_already_gone:
                env["FAKE_OUTPUT_GONE"] = "1"
            if remove_reply is not None:
                env["FAKE_REMOVE_REPLY"] = remove_reply
            if physical is None:
                env.pop("PHYSICAL_OUTPUT", None)
            else:
                env["PHYSICAL_OUTPUT"] = physical
            if lid is not None:
                lid_dir = temp / "proc/acpi/button/lid/LID0"
                lid_dir.mkdir(parents=True)
                (lid_dir / "state").write_text(f"state:      {lid}\n")
            if env_file is not None:
                (temp / "display.env").write_text(env_file)
            if inherited_instance is None:
                env.pop("HYPRLAND_INSTANCE_SIGNATURE", None)
                env.pop("WAYLAND_DISPLAY", None)
            else:
                env["HYPRLAND_INSTANCE_SIGNATURE"] = inherited_instance[0]
                env["WAYLAND_DISPLAY"] = inherited_instance[1]
            if required_instance is not None:
                env["FAKE_REQUIRED_SIGNATURE"] = required_instance[0]
                env["FAKE_REQUIRED_WAYLAND"] = required_instance[1]
            result = subprocess.run(
                [str(SCRIPT), action],
                env=env,
                text=True,
                capture_output=True,
                check=False,
                timeout=timeout,
            )
            self.monitors_after = json.loads(state_path.read_text())["monitors"]
            self.journal_calls = (
                (temp / "journal.log").read_text().splitlines() if (temp / "journal.log").exists() else []
            )
            commands = []
            if log_path.exists():
                commands = [json.loads(line) for line in log_path.read_text().splitlines()]
            return result, commands

    def test_creates_headless_output_when_physical_output_is_absent(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[],
            workspaces=[{"id": 1, "monitor": "eDP-1"}],
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            commands,
            [
                ["output", "create", "headless", "DIARCHY"],
                LUA_RULE,
                lua_move(1, "DIARCHY"),
                lua_focus_monitor("DIARCHY"),
                lua_focus(1),
            ],
        )
        self.assertEqual(result.stdout.strip(), "DIARCHY")

    def test_existing_headless_output_is_idempotent(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[
                {
                    "name": "DIARCHY",
                    "disabled": False,
                    "width": 1920,
                    "height": 1080,
                    "refreshRate": 75.0,
                    "x": 0,
                    "y": 0,
                    "scale": 1.0,
                }
            ],
            workspaces=[{"id": 1, "monitor": "DIARCHY"}],
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, [])
        self.assertEqual(result.stdout.strip(), "DIARCHY")

    def test_repairs_existing_headless_output_with_wrong_mode_without_recreating_it(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[
                {
                    "name": "DIARCHY",
                    "disabled": False,
                    "width": 1280,
                    "height": 720,
                    "refreshRate": 60.0,
                    "x": 20,
                    "y": 10,
                    "scale": 1.5,
                }
            ],
            workspaces=[{"id": 1, "monitor": "DIARCHY"}],
            physical=None,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, [LUA_RULE])
        self.assertEqual(result.stdout.strip(), "DIARCHY")

    def test_disabled_physical_output_is_treated_as_absent(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[{"name": "eDP-1", "disabled": True}],
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands[0], ["output", "create", "headless", "DIARCHY"])

    def test_returns_workspaces_before_removing_owned_headless_output(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[
                {"name": "eDP-1", "disabled": False},
                {"name": "DIARCHY", "disabled": False},
            ],
            workspaces=[
                {"id": 2, "monitor": "DIARCHY"},
                {"id": 5, "monitor": "eDP-1"},
                {"id": 7, "monitor": "DIARCHY"},
            ],
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            commands,
            [lua_move(2, "eDP-1"), lua_move(7, "eDP-1"), ["output", "remove", "DIARCHY"]],
        )
        self.assertEqual(result.stdout.strip(), "eDP-1")

    def test_status_reports_selected_output_without_mutation(self) -> None:
        result, commands = self.run_display(
            "status",
            monitors=[{"name": "eDP-1", "disabled": False}],
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, [])
        self.assertEqual(result.stdout.strip(), "eDP-1")

    def test_status_with_the_lid_closed_selects_the_enabled_internal_panel(self) -> None:
        result, commands = self.run_display(
            "status", monitors=[{"name": "eDP-1", "disabled": False}], lid="closed", physical=None
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, [])
        self.assertEqual(result.stdout.strip(), "eDP-1")

    def test_status_without_a_physical_monitor_reports_when_the_headless_output_is_pending(self) -> None:
        result, commands = self.run_display(
            "status", monitors=[{"name": "eDP-1", "disabled": True}], physical=None
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, [])
        self.assertEqual(result.stdout.splitlines()[0], "DIARCHY")
        self.assertIn("created at stream start", result.stdout)

    def test_status_with_an_existing_headless_output_does_not_say_it_is_pending(self) -> None:
        result, _ = self.run_display(
            "status",
            monitors=[{"name": "eDP-1", "disabled": True}, {"name": "DIARCHY", "disabled": False}],
            physical=None,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "DIARCHY")

    def test_status_fails_when_hyprctl_fails_or_returns_no_array(self) -> None:
        result, _ = self.run_display(
            "status", monitors=[{"name": "eDP-1", "disabled": False}], fail_monitor_query=True
        )
        self.assertNotEqual(result.returncode, 0)
        result, _ = self.run_display("status", monitors={"error": "x"}, lid="closed")  # type: ignore[arg-type]
        self.assertNotEqual(result.returncode, 0)

    def test_discovers_running_instance_from_non_graphical_shell(self) -> None:
        result, commands = self.run_display(
            "status",
            monitors=[{"name": "eDP-1", "disabled": False}],
            required_instance=("fake-signature", "wayland-test"),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "eDP-1")
        self.assertEqual(commands, [])

    def test_physical_external_output_is_captured_and_not_hardcoded(self) -> None:
        for name in ("DP-1", "HDMI-A-1"):
            with self.subTest(name=name):
                result, commands = self.run_display(
                    "reconcile",
                    monitors=[{"name": name, "disabled": False}],
                    physical=name,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), name)
                self.assertEqual(commands, [])

    def test_physical_output_is_read_from_the_env_file_and_the_variable_wins(self) -> None:
        monitors = [{"name": "DP-1", "disabled": False}, {"name": "HDMI-A-1", "disabled": False}]
        result, _ = self.run_display(
            "status", monitors=monitors, physical=None, env_file="PHYSICAL_OUTPUT=HDMI-A-1\n"
        )
        self.assertEqual(result.stdout.strip(), "HDMI-A-1")
        result, _ = self.run_display(
            "status", monitors=monitors, physical="DP-1", env_file="PHYSICAL_OUTPUT=HDMI-A-1\n"
        )
        self.assertEqual(result.stdout.strip(), "DP-1")

    def test_env_file_with_headless_name_falls_back_to_the_auto_rule(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[{"name": "DP-1", "disabled": False}],
            physical=None,
            env_file="PHYSICAL_OUTPUT=DIARCHY\n",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "DP-1")
        self.assertEqual(commands, [])

    def test_without_configuration_the_auto_rule_applies(self) -> None:
        cases = {
            "laptop": ([("eDP-1", False, False), ("DP-2", False, True)], "eDP-1"),
            "desktop focus": ([("DP-1", False, False), ("HDMI-A-1", False, True)], "HDMI-A-1"),
            "desktop first": ([("DP-1", True, False), ("HDMI-A-1", False, False)], "HDMI-A-1"),
            "lvds": ([("HDMI-A-1", False, True), ("LVDS-1", False, False)], "LVDS-1"),
            "dsi": ([("DSI-1", False, False)], "DSI-1"),
        }
        for label, (rows, expected) in cases.items():
            with self.subTest(label=label):
                result, _ = self.run_display(
                    "status",
                    monitors=[{"name": n, "disabled": d, "focused": f} for n, d, f in rows],
                    physical=None,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)

    def test_without_configuration_and_no_enabled_monitor_the_headless_output_is_used(self) -> None:
        result, commands = self.run_display(
            "reconcile", monitors=[{"name": "DP-1", "disabled": True}], physical=None
        )
        self.assertEqual(result.stdout.strip(), "DIARCHY")
        self.assertEqual(commands[0], ["output", "create", "headless", "DIARCHY"])

    def test_closed_lid_with_the_internal_panel_enabled_selects_the_panel(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[{"name": "eDP-1", "disabled": False}],
            workspaces=[{"id": 1, "monitor": "eDP-1"}],
            lid="closed",
            physical=None,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "eDP-1")
        self.assertEqual(commands, [])

    def test_restore_moves_stale_headless_workspaces_then_removes_the_output(self) -> None:
        for mode in ("lua", "legacy"):
            with self.subTest(mode=mode):
                result, commands = self.run_display(
                    "restore",
                    monitors=[
                        {"name": "eDP-1", "disabled": False},
                        {"name": "DIARCHY", "disabled": False},
                    ],
                    workspaces=[
                        {"id": 2, "monitor": "DIARCHY"},
                        {"id": 5, "monitor": "eDP-1"},
                        {"id": 7, "monitor": "DIARCHY"},
                    ],
                    mode=mode,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), "eDP-1")
                self.assertEqual(commands[-1], ["output", "remove", "DIARCHY"])
                self.assertNotIn(["output", "create", "headless", "DIARCHY"], commands)
                if mode == "lua":
                    self.assertEqual(
                        commands,
                        [lua_move(2, "eDP-1"), lua_move(7, "eDP-1"), ["output", "remove", "DIARCHY"]],
                    )
                else:
                    self.assertEqual(
                        commands,
                        [
                            lua_move(2, "eDP-1"),
                            ["dispatch", "moveworkspacetomonitor", "2", "eDP-1"],
                            ["dispatch", "moveworkspacetomonitor", "7", "eDP-1"],
                            ["output", "remove", "DIARCHY"],
                        ],
                    )

    def test_restore_without_a_physical_monitor_removes_the_headless_output(self) -> None:
        # Hyprland keeps the workspaces of its last output and gives them to the next monitor that appears, so
        # nothing has to wait for the panel.
        result, commands = self.run_display(
            "restore",
            monitors=[{"name": "eDP-1", "disabled": True}, {"name": "DIARCHY", "disabled": False}],
            workspaces=[{"id": 2, "monitor": "DIARCHY"}],
            physical=None,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, [["output", "remove", "DIARCHY"]])

    def test_hyprlands_fallback_output_is_not_a_physical_monitor(self) -> None:
        monitors = [{"name": "FALLBACK", "disabled": False, "focused": True, "x": 0, "y": 0,
                     "width": 1920, "height": 1080, "scale": 1}]
        result, _ = self.run_display("status", monitors=monitors, physical=None)
        self.assertEqual(result.stdout.splitlines()[0], "DIARCHY")
        result, commands = self.run_display("reconcile", monitors=monitors, physical=None)
        self.assertEqual(result.stdout.strip(), "DIARCHY")
        self.assertEqual(commands[:2], [["output", "create", "headless", "DIARCHY"], LUA_RULE])

    def test_restore_never_creates_the_headless_output(self) -> None:
        for monitors, expected in (
            ([{"name": "eDP-1", "disabled": True}], "DIARCHY"),
            ([{"name": "eDP-1", "disabled": False}], "eDP-1"),
        ):
            with self.subTest(expected=expected):
                result, commands = self.run_display("restore", monitors=monitors, physical=None)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)
                self.assertEqual(commands, [])

    def test_both_syntaxes_pass_reconcile_and_detection_sends_the_lua_form_once(self) -> None:
        for mode in ("lua", "legacy"):
            with self.subTest(mode=mode):
                result, commands = self.run_display(
                    "reconcile",
                    monitors=[],
                    workspaces=[{"id": 1, "monitor": "eDP-1"}, {"id": 3, "monitor": "eDP-1"}],
                    mode=mode,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip().splitlines()[-1], "DIARCHY")
                lua_dispatches = [
                    c for c in commands if c[0] == "dispatch" and c[1].startswith("hl.dsp.")
                ]
                if mode == "lua":
                    self.assertEqual(
                        commands,
                        [
                            ["output", "create", "headless", "DIARCHY"],
                            LUA_RULE,
                            lua_move(1, "DIARCHY"),
                            lua_move(3, "DIARCHY"),
                            lua_focus_monitor("DIARCHY"),
                            lua_focus(1),
                        ],
                    )
                else:
                    self.assertEqual(
                        commands,
                        [
                            ["output", "create", "headless", "DIARCHY"],
                            LUA_RULE,
                            ["keyword", "monitor", "DIARCHY,1920x1080@75,0x0,1"],
                            ["dispatch", "moveworkspacetomonitor", "1", "DIARCHY"],
                            ["dispatch", "moveworkspacetomonitor", "3", "DIARCHY"],
                            ["dispatch", "focusmonitor", "DIARCHY"],
                            ["dispatch", "workspace", "1"],
                        ],
                    )
                    self.assertEqual(len(lua_dispatches), 0)  # the eval already detected legacy

    def test_a_dispatch_that_fails_in_both_forms_exits_with_an_error(self) -> None:
        result, _ = self.run_display(
            "reconcile",
            monitors=[],
            workspaces=[{"id": 1, "monitor": "eDP-1"}],
            mode="broken",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("diarchy-display: hyprctl", result.stderr)
        self.assertIn("lua: error: boom legacy: error: boom", result.stderr)

    def test_output_remove_reply_that_is_not_ok_exits_with_an_error(self) -> None:
        result, _ = self.run_display(
            "restore",
            monitors=[
                {"name": "eDP-1", "disabled": False},
                {"name": "DIARCHY", "disabled": False},
            ],
            remove_reply="error: no such output",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("diarchy-display: hyprctl", result.stderr)
        self.assertIn("no such output", result.stderr)

    def test_auto_in_the_env_file_uses_the_auto_rule(self) -> None:
        result, _ = self.run_display(
            "status",
            monitors=[{"name": "DP-1", "disabled": False}, {"name": "eDP-1", "disabled": False}],
            physical=None,
            env_file="PHYSICAL_OUTPUT=auto\n",
        )
        self.assertEqual(result.stdout.strip(), "eDP-1")

    def test_a_disabled_named_output_falls_back_to_the_auto_rule(self) -> None:
        result, _ = self.run_display(
            "status",
            monitors=[{"name": "DP-9", "disabled": True}, {"name": "eDP-1", "disabled": False}],
            physical="DP-9",
        )
        self.assertEqual(result.stdout.strip(), "eDP-1")

    def test_closed_lid_does_not_affect_an_external_output(self) -> None:
        result, commands = self.run_display(
            "reconcile",
            monitors=[{"name": "DP-1", "disabled": False}],
            physical="DP-1",
            lid="closed",
        )
        self.assertEqual(result.stdout.strip(), "DP-1")
        self.assertEqual(commands, [])

    def test_invalid_action_returns_usage_error(self) -> None:
        result, commands = self.run_display("invalid", monitors=[])

        self.assertEqual(result.returncode, 64)
        self.assertIn("reconcile|restore|watch|status", result.stderr)
        self.assertEqual(commands, [])

    def test_watch_propagates_initial_monitor_query_failure(self) -> None:
        result, _ = self.run_display(
            "watch",
            monitors=[],
            fail_monitor_query=True,
        )

        self.assertEqual(result.returncode, 42, result.stderr)

    def test_watch_does_not_reconnect_after_event_socket_failure(self) -> None:
        result, commands = self.run_display(
            "watch",
            monitors=[{"name": "eDP-1", "disabled": False}],
            socat_exit=23,
        )

        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(commands.count(["socat"]), 1)
        self.assertNotIn(["socat"], commands[1:])

    def test_watch_reconnects_only_after_clean_event_socket_closure(self) -> None:
        result, commands = self.run_display(
            "watch",
            monitors=[{"name": "eDP-1", "disabled": False}],
            socat_sequence=[
                {"event": "", "exit": 0},
                {"event": "", "exit": 23},
            ],
        )

        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(commands.count(["socat"]), 2)

    def test_watch_propagates_monitor_query_failure_after_event(self) -> None:
        result, commands = self.run_display(
            "watch",
            monitors=[{"name": "eDP-1", "disabled": False}],
            socat_sequence=[
                {
                    "event": "monitoradded>>HDMI-A-1",
                    "exit": 0,
                    "fail_monitor_after_event": True,
                }
            ],
        )

        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(commands.count(["socat"]), 1)

    def test_watch_propagates_sunshine_restart_failure(self) -> None:
        result, _ = self.run_display(
            "watch",
            monitors=[{"name": "eDP-1", "disabled": False}],
            workspaces=[{"id": 1, "monitor": "eDP-1"}],
            watch_event="monitorremoved>>eDP-1",
            systemctl_exit=33,
        )

        self.assertEqual(result.returncode, 33, result.stderr)

    def test_selects_latest_complete_live_instance_as_one_pair(self) -> None:
        result, commands = self.run_display(
            "status",
            monitors=[{"name": "eDP-1", "disabled": False}],
            instances=[
                {
                    "instance": "stale-signature",
                    "wl_socket": "wayland-stale",
                    "pid": 0,
                    "time": 99,
                },
                {
                    "instance": "old-signature",
                    "wl_socket": "wayland-old",
                    "pid": 100,
                    "time": 10,
                },
                {
                    "instance": "new-signature",
                    "wl_socket": "wayland-new",
                    "pid": 200,
                    "time": 20,
                },
                {
                    "instance": "incomplete-signature",
                    "pid": 300,
                    "time": 30,
                },
            ],
            inherited_instance=("wrong-signature", "wayland-new"),
            required_instance=("new-signature", "wayland-new"),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "eDP-1")
        self.assertEqual(commands, [])

    def test_without_a_usable_hyprland_instance_every_action_exits_with_one_clear_line(self) -> None:
        # After an Omarchy logout only SDDM's greeter Hyprland is left; hyprctl as the user lists nothing usable.
        unusable = {
            "empty list": "[]",
            "not JSON": "not json at all",
            "only a dead pid": '[{"instance": "a", "wl_socket": "wayland-1", "pid": 0}]',
            "no wl_socket": '[{"instance": "a", "pid": 5}]',
        }
        for action in ("reconcile", "status", "watch"):
            for name, raw in unusable.items():
                with self.subTest(action=action, instances=name):
                    result, commands = self.run_display(
                        action, monitors=[{"name": "eDP-1", "disabled": False}], raw_instances=raw
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(
                        result.stderr.strip(),
                        "diarchy-display: no Hyprland session is running for this user",
                    )
                    self.assertEqual(result.stdout, "")
                    self.assertEqual(commands, [])

    # --- the virtual display ------------------------------------------------------------------------------------

    VIRTUAL_ENV = "PHYSICAL_OUTPUT=virtual\nHEADLESS_MODE=2560x1664@60\nHEADLESS_SCALE=1.6\n"
    PANEL = {"name": "eDP-1", "disabled": False, "width": 1920, "height": 1080, "x": 0, "y": 0, "scale": 1.25,
             "activeWorkspace": {"id": 1}}
    VIRTUAL = {"name": "DIARCHY", "disabled": False, "width": 2560, "height": 1664, "refreshRate": 60.0,
               "x": 1536, "y": 0, "scale": 1.6, "activeWorkspace": {"id": 2}}
    AUTO_PANEL = PANEL | {"auto": True}

    @staticmethod
    def rule(position: str, mode: str = "2560x1664@60", scale: str = "1.6") -> list[str]:
        return ["eval", f'hl.monitor({{ output = "DIARCHY", mode = "{mode}", position = "{position}", '
                        f'scale = {scale} }})']

    def virtual(self, action: str = "reconcile", **kwargs: object):
        kwargs.setdefault("env_file", self.VIRTUAL_ENV)
        return self.run_display(action, physical=None, headless_mode=None, **kwargs)  # type: ignore[arg-type]

    def test_virtual_captures_the_headless_output_next_to_the_enabled_panel(self) -> None:
        result, commands = self.virtual(
            monitors=[self.AUTO_PANEL],
            workspaces=[{"id": 1, "monitor": "eDP-1", "windows": 0}, {"id": 2, "monitor": "eDP-1", "windows": 3}],
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "DIARCHY")
        self.assertEqual(commands, [
            ["output", "create", "headless", "DIARCHY"], self.rule("0x0"),
            lua_move(1, "DIARCHY"), lua_move(2, "DIARCHY"), lua_focus_monitor("DIARCHY"), lua_focus(2),
        ])

    def test_virtual_is_placed_right_of_monitors_with_a_fixed_position(self) -> None:
        monitors = [
            self.PANEL,
            {"name": "DP-1", "width": 2560, "height": 1440, "x": 1536, "y": 0, "scale": 1.0, "transform": 1},
            {"name": "DP-2", "width": 3840, "height": 2160, "x": 9000, "y": 0, "scale": 2.0, "disabled": True},
        ]
        after, later = self.passes(monitors)
        self.assertEqual(self.positions(after), {"eDP-1": 0, "DP-1": 1536, "DP-2": 9000, "DIARCHY": 2976})
        self.assertEqual(later, [])

    def test_virtual_rule_uses_legacy_syntax_on_a_legacy_config(self) -> None:
        result, commands = self.virtual(monitors=[self.PANEL], mode="legacy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["keyword", "monitor", "DIARCHY,2560x1664@60,1536x0,1.6"], commands)

    def test_repeating_virtual_changes_nothing_and_leaves_the_panels_new_workspace(self) -> None:
        result, commands = self.virtual(
            monitors=[self.PANEL, self.VIRTUAL],
            workspaces=[{"id": 1, "monitor": "eDP-1", "windows": 0}, {"id": 2, "monitor": "DIARCHY", "windows": 3}],
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(commands, [])

    def test_virtual_output_with_an_old_scale_or_position_is_repaired_in_place(self) -> None:
        for change in ({"scale": 1.0}, {"x": 0}, {"x": -1600}, {"width": 1920}):
            with self.subTest(change=change):
                result, commands = self.virtual(monitors=[self.PANEL, self.VIRTUAL | change])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(commands, [self.rule("0x0"), self.rule("1536x0")])

    def test_invalid_headless_settings_in_the_env_file_fall_back_to_the_defaults(self) -> None:
        result, commands = self.virtual(
            monitors=[self.PANEL],
            env_file='PHYSICAL_OUTPUT=virtual\nHEADLESS_MODE=1x1@1"; os.exit()\nHEADLESS_SCALE=3\n',
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(self.rule("1536x0", "1920x1080@75", "1"), commands)

    def test_status_with_virtual_names_the_headless_output_although_the_panel_is_enabled(self) -> None:
        result, commands = self.virtual("status", monitors=[self.PANEL])
        self.assertEqual(result.stdout.splitlines()[0], "DIARCHY")
        self.assertIn("created at stream start", result.stdout)
        self.assertEqual(commands, [])

    def test_restore_gives_the_virtual_workspaces_back_and_shows_the_one_in_use(self) -> None:
        result, commands = self.virtual(
            "restore",
            monitors=[self.PANEL, self.VIRTUAL],
            workspaces=[{"id": 4, "monitor": "DIARCHY", "windows": 1}, {"id": 2, "monitor": "DIARCHY", "windows": 3}],
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "eDP-1")
        self.assertEqual(commands, [
            lua_move(4, "eDP-1"), lua_move(2, "eDP-1"), lua_focus_monitor("eDP-1"), lua_focus(2),
            ["output", "remove", "DIARCHY"],
        ])

    def test_leaving_virtual_for_auto_repairs_stranded_windows(self) -> None:
        result, commands = self.virtual(
            monitors=[self.PANEL, self.VIRTUAL], workspaces=[{"id": 2, "monitor": "DIARCHY", "windows": 1}],
            env_file="PHYSICAL_OUTPUT=auto\n",
        )
        self.assertEqual(result.stdout.strip(), "eDP-1")
        self.assertEqual(commands, [lua_move(2, "eDP-1"), lua_focus_monitor("eDP-1"), lua_focus(2),
                                    ["output", "remove", "DIARCHY"]])

    def test_an_output_created_by_another_reconcile_is_used(self) -> None:
        result, commands = self.virtual(monitors=[self.PANEL], create_reply="error: name taken")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(self.rule("1536x0"), commands)

    def test_an_output_removed_by_another_restore_is_not_an_error(self) -> None:
        result, _ = self.virtual(
            "restore", monitors=[self.PANEL, self.VIRTUAL],
            remove_reply="error: no such output", output_already_gone=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    # --- the layout starts at 0,0, where the client's pointer works, and stays put although Hyprland re-places
    #     `auto` monitors after every change -----------------------------------------------------------------------

    def passes(self, monitors: list[dict], count: int = 3, **kwargs: object) -> tuple[list[dict], list[list[str]]]:
        """Runs `reconcile` `count` times on the same Hyprland. Returns the monitors and the commands after the
        first pass."""
        later: list[list[str]] = []
        for index in range(count):
            result, commands = self.virtual(monitors=monitors, **kwargs)
            self.assertEqual(result.returncode, 0, result.stderr)
            monitors = self.monitors_after
            if index:
                later += commands
        return monitors, later

    @staticmethod
    def positions(monitors: list[dict]) -> dict[str, int]:
        return {m["name"]: m["x"] for m in monitors}

    def test_repeated_passes_do_not_walk_an_auto_panel_away(self) -> None:
        monitors, later = self.passes([self.AUTO_PANEL])
        self.assertEqual(self.positions(monitors), {"eDP-1": 1600, "DIARCHY": 0})
        self.assertEqual(later, [])

    def test_a_mode_change_keeps_an_auto_panel_beside_the_virtual_display(self) -> None:
        monitors, _ = self.passes([self.AUTO_PANEL], count=1)
        other = "PHYSICAL_OUTPUT=virtual\nHEADLESS_MODE=1920x1080@60\nHEADLESS_SCALE=1\n"
        monitors, later = self.passes(monitors, env_file=other)
        self.assertEqual(self.positions(monitors), {"eDP-1": 1920, "DIARCHY": 0})
        self.assertEqual(later, [])

    def test_a_layout_that_does_not_start_at_the_origin_is_repaired_once(self) -> None:
        for panel, virtual in ((8768, 7168), (0, -1600)):
            with self.subTest(virtual=virtual):
                broken = [self.AUTO_PANEL | {"x": panel}, self.VIRTUAL | {"x": virtual}]
                monitors, later = self.passes(broken)
                self.assertEqual(self.positions(monitors), {"eDP-1": 1600, "DIARCHY": 0})
                self.assertEqual(later, [])

    # --- the focus follows the client, and the user's own choice stays --------------------------------------------

    STREAMING = [{"id": 2, "monitor": "DIARCHY", "windows": 3}, {"id": 3, "monitor": "DIARCHY", "windows": 1},
                 {"id": 9, "monitor": "eDP-1", "windows": 0}]

    def monitors(self, focused: str, panel: int = 9, virtual: int = 2) -> list[dict]:
        return [self.PANEL | {"focused": focused == "eDP-1", "activeWorkspace": {"id": panel}},
                self.VIRTUAL | {"focused": focused == "DIARCHY", "activeWorkspace": {"id": virtual}}]

    def test_the_virtual_display_opens_on_the_workspace_the_user_had_active(self) -> None:
        for active, windows in ((5, 2), (7, 0)):
            with self.subTest(active=active, windows=windows):
                result, commands = self.virtual(
                    monitors=[self.PANEL | {"focused": True, "activeWorkspace": {"id": active}}],
                    workspaces=[{"id": 2, "monitor": "eDP-1", "windows": 4},
                                {"id": active, "monitor": "eDP-1", "windows": windows}],
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(commands[-2:], [lua_focus_monitor("DIARCHY"), lua_focus(active)])

    def test_a_connecting_client_gets_the_focus_that_stayed_on_the_panel(self) -> None:
        commands = self.watch(
            [{"line": self.sunshine("CLIENT CONNECTED")}], until=lua_focus(2),
            monitors=self.monitors("eDP-1"), workspaces=self.STREAMING,
        )
        self.assertEqual(commands, [lua_focus_monitor("DIARCHY"), lua_focus(2)])

    def test_a_connecting_client_leaves_a_focused_virtual_display_alone(self) -> None:
        commands = self.watch(
            [{"line": self.sunshine("CLIENT CONNECTED")},
             {"line": self.sunshine("CLIENT DISCONNECTED")}],
            until=lua_focus(3), monitors=self.monitors("DIARCHY", virtual=3), workspaces=self.STREAMING,
        )
        self.assertEqual(commands, [lua_move(2, "eDP-1"), lua_move(3, "eDP-1"), lua_focus_monitor("eDP-1"),
                                    lua_focus(3)])

    def test_a_later_pass_does_not_take_the_focus_back(self) -> None:
        for windows, moves in ((0, []), (1, [lua_move(9, "DIARCHY")])):
            with self.subTest(windows=windows):
                workspaces = [dict(w, windows=windows) if w["id"] == 9 else w for w in self.STREAMING]
                result, commands = self.virtual(monitors=self.monitors("eDP-1"), workspaces=workspaces)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(commands, moves)

    def test_the_active_workspace_returns_to_the_panel_also_when_it_is_empty(self) -> None:
        workspaces = [{"id": 7, "monitor": "DIARCHY", "windows": 0}]
        commands = self.watch(
            [{"line": self.sunshine("CLIENT DISCONNECTED")}], until=lua_focus(7),
            monitors=self.monitors("DIARCHY", virtual=7), workspaces=workspaces,
        )
        self.assertEqual(commands[-2:], [lua_focus_monitor("eDP-1"), lua_focus(7)])

    def test_disconnecting_from_an_empty_workspace_shows_the_windows(self) -> None:
        workspaces = [{"id": 2, "monitor": "DIARCHY", "windows": 3}, {"id": 7, "monitor": "DIARCHY", "windows": 0}]
        commands = self.watch(
            [{"line": self.sunshine("CLIENT DISCONNECTED")}], until=lua_focus(2),
            monitors=self.monitors("DIARCHY", virtual=7), workspaces=workspaces,
        )
        self.assertEqual(commands[-2:], [lua_focus_monitor("eDP-1"), lua_focus(2)])

    # The pointer is on the virtual display, or Moonlight moves it there, before `CLIENT CONNECTED` is handled.

    def test_a_client_that_arrives_on_an_empty_workspace_is_shown_the_windows(self) -> None:
        for where, moves in (("eDP-1", [lua_move(2, "DIARCHY")]), ("DIARCHY", [])):
            with self.subTest(windows_on=where):
                result, commands = self.virtual_take(
                    monitors=self.monitors("DIARCHY", panel=2 if moves else 9, virtual=5),
                    workspaces=[{"id": 2, "monitor": where, "windows": 3}, {"id": 5, "monitor": "DIARCHY"}],
                )
                self.assertEqual(result.returncode, 23, result.stderr)
                self.assertEqual(commands, moves + [lua_focus(2)])

    def test_the_workspace_the_panel_showed_is_preferred_over_a_hidden_one(self) -> None:
        workspaces = [{"id": 1, "monitor": "DIARCHY", "windows": 1}, {"id": 2, "monitor": "eDP-1", "windows": 3}]
        result, commands = self.virtual_take(
            monitors=self.monitors("DIARCHY", panel=2, virtual=5), workspaces=workspaces)
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(commands[-1], lua_focus(2))

    def test_a_client_that_arrives_on_windows_changes_nothing_on_screen(self) -> None:
        workspaces = [{"id": 3, "monitor": "DIARCHY", "windows": 1}, {"id": 4, "monitor": "eDP-1", "windows": 2}]
        result, commands = self.virtual_take(
            monitors=self.monitors("DIARCHY", panel=4, virtual=3), workspaces=workspaces,
            until=lua_move(4, "DIARCHY"))
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(commands, [lua_move(4, "DIARCHY")])

    def virtual_take(self, *, monitors: list[dict], workspaces: list[dict], until: list[str] | None = None):
        """`watch` where the pointer reaches the virtual display after the first pass, then the client connects.
        The workspaces are set at that moment: the first pass must not have moved them already."""
        result, commands = self.virtual(
            "watch", monitors=monitors, workspaces=[],
            journal=[{"workspaces": workspaces, "focus": "DIARCHY", "line": self.sunshine("CLIENT CONNECTED")}],
            socat_sequence=[{"until": json.dumps(until or lua_focus(2)), "exit": 23}],
        )
        return result, [command for command in commands if command != ["socat"]]

    def test_quick_reconnects_keep_showing_the_windows(self) -> None:
        result, commands = self.virtual(
            "watch", monitors=self.monitors("eDP-1", panel=2, virtual=5),
            workspaces=[{"id": 2, "monitor": "eDP-1", "windows": 3}],
            journal=[
                {"line": self.sunshine("CLIENT CONNECTED")},
                {"wait": json.dumps(lua_focus(2)), "line": self.sunshine("CLIENT DISCONNECTED")},
                {"wait": json.dumps(lua_focus(2)), "times": 2, "focus": "DIARCHY",
                 "line": self.sunshine("CLIENT CONNECTED")},
            ],
            socat_sequence=[{"until": json.dumps(lua_focus(2)), "times": 3, "exit": 23}],
        )
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual([command for command in commands if command != ["socat"]], [
            lua_move(2, "DIARCHY"), lua_focus_monitor("DIARCHY"), lua_focus(2),
            lua_move(2, "eDP-1"), lua_focus_monitor("eDP-1"), lua_focus(2),
            lua_move(2, "DIARCHY"), lua_focus(2),
        ])
        shown = {m["name"]: (m.get("focused", False), m["activeWorkspace"]["id"]) for m in self.monitors_after}
        self.assertEqual(shown["DIARCHY"], (True, 2))

    def test_disconnecting_does_not_take_the_focus_from_a_user_working_on_the_panel(self) -> None:
        workspaces = [{"id": 2, "monitor": "DIARCHY", "windows": 3}, {"id": 4, "monitor": "eDP-1", "windows": 0}]
        opened = [workspaces[0], workspaces[1] | {"windows": 1}]  # the user opens a window there during the stream
        commands = self.watch(
            [{"workspaces": opened, "line": self.sunshine("CLIENT DISCONNECTED")}], until=lua_move(2, "eDP-1"),
            monitors=self.monitors("eDP-1", panel=4), workspaces=workspaces,
        )
        self.assertEqual(commands, [lua_move(2, "eDP-1")])

    # --- the virtual display while streaming: windows follow the client -------------------------------------------

    AT_STREAM = [{"id": 2, "monitor": "DIARCHY", "windows": 3}]
    RELEASE = [lua_move(2, "eDP-1"), lua_focus_monitor("eDP-1"), lua_focus(2)]
    CAPTURE = [lua_move(2, "DIARCHY"), lua_focus_monitor("DIARCHY"), lua_focus(2)]

    @staticmethod
    def sunshine(message: str) -> str:
        return f"[2026-12-22 14:46:33.881]: Info: {message}"

    def watch(self, journal: list[dict[str, object]], *, until: list[str], times: int = 1,
              event: str = "", **kwargs: object):
        """Runs `watch` with a scripted Sunshine journal. The Hyprland event stream ends (exit 23) after `event`,
        which is sent once the command `until` was logged."""
        kwargs.setdefault("monitors", [self.PANEL, self.VIRTUAL])
        kwargs.setdefault("workspaces", self.AT_STREAM)
        marker = json.dumps(until)
        result, commands = self.virtual(
            "watch", journal=journal,
            socat_sequence=[{"until": marker, "event": event, "exit": 23}], **kwargs,
        )
        self.assertEqual(result.returncode, 23, result.stderr)
        return [command for command in commands if command != ["socat"]]

    def test_a_vanished_client_gets_the_windows_back_to_the_laptop_and_keeps_the_output(self) -> None:
        for message in ("CLIENT DISCONNECTED", "198.51.100.7: Ping Timeout"):
            with self.subTest(message=message):
                commands = self.watch([{"line": self.sunshine(message)}], until=self.RELEASE[-1])
                self.assertEqual(commands, self.RELEASE)
        self.assertEqual(self.journal_calls, ["--user -u diarchy-sunshine.service -f -n 0 -o cat"])

    def test_a_returning_client_gets_the_windows_again(self) -> None:
        commands = self.watch(
            [{"line": self.sunshine("CLIENT DISCONNECTED")},
             {"wait": json.dumps(self.RELEASE[-1]), "line": self.sunshine("CLIENT CONNECTED")}],
            until=self.CAPTURE[0],
        )
        self.assertEqual(commands, self.RELEASE + self.CAPTURE)

    def test_a_sunshine_crash_returns_the_windows_also_after_its_restart(self) -> None:
        release = json.dumps(self.RELEASE[-1])
        result, commands = self.virtual(
            "watch", monitors=[self.PANEL, self.VIRTUAL], workspaces=self.AT_STREAM,
            journal=[
                {"line": "diarchy-sunshine.service: Main process exited, code=dumped, status=11/SEGV"},
                {"wait": release, "workspaces": self.AT_STREAM,  # ExecStartPre of the restart captures again
                 "line": self.sunshine("Sunshine version: 2026.914.233613")},
            ],
            socat_sequence=[{"until": release, "times": 2, "exit": 23}],
        )
        self.assertEqual(result.returncode, 23, result.stderr)
        again = [lua_move(2, "eDP-1"), lua_focus(2)]  # the panel still has the focus
        self.assertEqual([c for c in commands if c != ["socat"]], self.RELEASE + again)

    def test_an_ended_journal_reader_is_started_again(self) -> None:
        for code in (0, 1):
            with self.subTest(exit=code):
                commands = self.watch(
                    [{"exit": code}, {"line": self.sunshine("CLIENT DISCONNECTED")}], until=self.RELEASE[-1])
                self.assertEqual(commands, self.RELEASE)
                self.assertEqual(len(self.journal_calls), 2)

    def test_the_first_start_of_sunshine_moves_nothing(self) -> None:
        commands = self.watch(
            [{"line": self.sunshine("Sunshine version: 2026.914.233613")},
             {"line": self.sunshine("CLIENT DISCONNECTED")}],
            until=self.RELEASE[-1],
        )
        self.assertEqual(commands, self.RELEASE)

    def test_a_monitor_change_does_not_take_the_windows_away_while_the_client_is_gone(self) -> None:
        release = json.dumps(self.RELEASE[-1])
        result, commands = self.virtual(
            "watch", monitors=[self.PANEL, self.VIRTUAL], workspaces=self.AT_STREAM,
            journal=[{"line": self.sunshine("CLIENT DISCONNECTED")}],
            socat_sequence=[{"until": release, "event": "monitoradded>>HDMI-A-1", "exit": 23}],
        )
        self.assertEqual(result.returncode, 23, result.stderr)
        moves = [command for command in commands if "workspace.move" in command[-1]]
        self.assertEqual(moves[-1], lua_move(2, "eDP-1"))

    def test_watch_ignores_events_about_its_own_output(self) -> None:
        for event in ("monitorremoved>>DIARCHY", "monitorremovedv2>>1,DIARCHY,", "monitoradded>>DIARCHY"):
            with self.subTest(event=event):
                result, commands = self.virtual(
                    "watch", monitors=[self.PANEL, self.VIRTUAL],
                    socat_sequence=[{"event": event, "exit": 23}],
                )
                self.assertEqual(result.returncode, 23, result.stderr)
                self.assertEqual([c for c in commands if c != ["socat"]], [])

    def test_watch_of_a_physical_output_does_not_follow_sunshine(self) -> None:
        result, _ = self.run_display("watch", monitors=[{"name": "eDP-1", "disabled": False}], socat_exit=23)
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(self.journal_calls, [])


if __name__ == "__main__":
    unittest.main()
