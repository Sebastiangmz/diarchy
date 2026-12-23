"""Windows of both computers, the Host's side: `diarchy-windows`. Spec: sections 5 and 7."""
from __future__ import annotations

import os
import sys
import traceback

# The names Hyprland knows the engine by: its virtual keyboard is called after its program.
ENGINE = "diarchy-window-engine"


def log(message: str, error: BaseException | None = None) -> None:
    """To stderr, which is a closed pipe once the connection was cut. That must never stop what is being done."""
    if error is not None:
        message += "\n" + "".join(traceback.format_exception(error))
    try:
        print(f"diarchy-windows: {message}", file=sys.stderr, flush=True)
    except OSError:
        with open(os.devnull, "w") as nowhere:  # what is still buffered must not fail at the exit
            os.dup2(nowhere.fileno(), sys.stderr.fileno())
