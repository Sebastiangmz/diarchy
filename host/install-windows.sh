#!/usr/bin/env bash
# Windows of both computers, the host side: installs diarchy-windows and builds the window engine. The agent package is
# already there (install-host.sh). A missing library or a failed build never fails the rest of the installation: it is
# reported here and by `diarchy-host probe`, which names the packages to install.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SOURCE_DIR=$SCRIPT_DIR/window-engine
BIN_DIR=$HOME/.local/bin
STATE_DIR=$HOME/.local/share/diarchy
ENGINE=$BIN_DIR/diarchy-window-engine
STAMP=$STATE_DIR/window-engine.stamp
FAILED=$STATE_DIR/window-engine.failed

# What the engine was built from. Libraries that changed are seen by ldd, not here.
sources_stamp() {
  cat "$SCRIPT_DIR/VERSION"
  (cd "$SOURCE_DIR" && find . -type f ! -name '._*' -exec cksum {} + | LC_ALL=C sort -k 3)
}

engine_is_current() {
  [[ -x $ENGINE && -f $STAMP && $(<"$STAMP") == "$1" ]] || return 1
  # An upgrade of the system can take away a library version that the engine was linked against.
  [[ $(ldd "$ENGINE" 2>/dev/null) != *"not found"* ]]
}

install -d -m 700 "$BIN_DIR" "$STATE_DIR"
install -m 755 "$SCRIPT_DIR/diarchy-windows" "$BIN_DIR/diarchy-windows"

stamp=$(sources_stamp)
if engine_is_current "$stamp"; then
  rm -f "$FAILED"
  exit 0
fi

printf 'Building the window engine...\n'
log=$(mktemp "${TMPDIR:-/tmp}/diarchy-window-engine-log.XXXXXX")
trap 'rm -f -- "$log"' EXIT
if "$SOURCE_DIR/build" "$ENGINE" "$(<"$SCRIPT_DIR/VERSION")" >"$log" 2>&1; then
  printf '%s\n' "$stamp" >"$STAMP"
  rm -f "$FAILED"
  printf '[ok] Window engine installed\n'
else
  rm -f "$STAMP"
  tail -n 20 "$log" >"$FAILED"
  cat "$FAILED" >&2
  printf '[warn] install-windows.sh: the window engine did not build, so windows cannot be shown between the computers.\n' >&2
  printf '[warn] Run "diarchy-host probe" for the packages to install, then install on the host again.\n' >&2
fi
