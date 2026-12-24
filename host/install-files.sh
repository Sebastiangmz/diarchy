#!/usr/bin/env bash
# Dragging files between both computers, the host side: builds diarchy-files and runs it as a user service. The agent
# package is already there (install-host.sh). A missing library or a failed build never fails the rest of the
# installation: it is reported here and by `diarchy-host probe`, which names the packages to install.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SOURCE_DIR=$SCRIPT_DIR/files
BIN_DIR=$HOME/.local/bin
STATE_DIR=$HOME/.local/share/diarchy
UNIT=diarchy-files.service
UNIT_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
PROGRAM=$BIN_DIR/diarchy-files
STAMP=$STATE_DIR/files.stamp
FAILED=$STATE_DIR/files.failed
SYSTEMCTL_BIN=${SYSTEMCTL_BIN:-systemctl}

# What the program was built from. Libraries that changed are seen by ldd, not here.
sources_stamp() {
  cat "$SCRIPT_DIR/VERSION"
  (cd "$SOURCE_DIR" && find . -type f ! -name '._*' -exec cksum {} + | LC_ALL=C sort -k 3)
}

program_is_current() {
  [[ -x $PROGRAM && -f $STAMP && $(<"$STAMP") == "$1" ]] || return 1
  # An upgrade of the system can take away a library version that the program was linked against.
  [[ $(ldd "$PROGRAM" 2>/dev/null) != *"not found"* ]]
}

install -d -m 700 "$BIN_DIR" "$STATE_DIR"

changed=0
stamp=$(sources_stamp)
if program_is_current "$stamp"; then
  rm -f "$FAILED"
else
  printf 'Building the file service...\n'
  log=$(mktemp "${TMPDIR:-/tmp}/diarchy-files-log.XXXXXX")
  trap 'rm -f -- "$log"' EXIT
  if "$SOURCE_DIR/build" "$PROGRAM" "$(<"$SCRIPT_DIR/VERSION")" >"$log" 2>&1; then
    chmod 755 "$PROGRAM"
    printf '%s\n' "$stamp" >"$STAMP"
    rm -f "$FAILED"
    changed=1
  else
    rm -f "$STAMP"
    tail -n 20 "$log" >"$FAILED"
    cat "$FAILED" >&2
    printf '[warn] install-files.sh: the file service did not build, so files cannot be dragged between the computers.\n' >&2
    printf '[warn] Run "diarchy-host probe" for the packages to install, then install on the host again.\n' >&2
  fi
fi
# Without a program there is nothing to run. An older one keeps running when the new one does not build.
[[ -x $PROGRAM ]] || exit 0

mkdir -p "$UNIT_DIR"
if ! cmp -s "$SCRIPT_DIR/systemd/$UNIT" "$UNIT_DIR/$UNIT"; then
  install -m 644 "$SCRIPT_DIR/systemd/$UNIT" "$UNIT_DIR/$UNIT"
  "$SYSTEMCTL_BIN" --user daemon-reload
  changed=1
fi
"$SYSTEMCTL_BIN" --user enable "$UNIT"
# A restart ends the transfers that are under way, so only for something new; `start` leaves a running service alone.
verb=start
(( ! changed )) || verb=restart
if ! "$SYSTEMCTL_BIN" --user "$verb" "$UNIT"; then
  printf '[warn] install-files.sh: the file service did not start; run: journalctl --user -u %s -n 50\n' "$UNIT" >&2
  exit 0
fi
(( ! changed )) || printf '[ok] File service installed\n'
