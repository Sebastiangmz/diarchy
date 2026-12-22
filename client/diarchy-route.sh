#!/usr/bin/env bash

DIARCHY_SSH_ALIAS=${DIARCHY_SSH_ALIAS:-diarchy}
_DIARCHY_ROUTE_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PING_BIN=${PING_BIN:-/sbin/ping}
ROUTE_BIN=${ROUTE_BIN:-/sbin/route}
CONNECT_BIN=${CONNECT_BIN:-/usr/bin/nc}
# Seconds a probe of a host NAME may take: name lookup has no limit of its own (an mDNS name of an absent host).
_DIARCHY_NAME_LIMIT=2
# Set by diarchy-host-key alone: select a LAN host whatever key it has, so that a changed key can be confirmed.
_DIARCHY_ROUTE_ANY_KEY=

DIARCHY_ROUTE_NAME=${DIARCHY_ROUTE_NAME:-}
DIARCHY_ROUTE_HOST=${DIARCHY_ROUTE_HOST:-}
diarchy_ssh_options=()
DIARCHY_ROUTE_INTERFACE=${DIARCHY_ROUTE_INTERFACE:-}
DIARCHY_ROUTE_LOSS_PCT=${DIARCHY_ROUTE_LOSS_PCT:-}
DIARCHY_ROUTE_MEDIAN_MS=${DIARCHY_ROUTE_MEDIAN_MS:-}

_diarchy_route_fail() {
  printf 'diarchy-route: %s\n' "$*" >&2
  return 1
}

# Everything Diarchy keeps on the Mac lives next to the configuration file.
diarchy_config_dir() {
  dirname -- "${DIARCHY_CONFIG:-${HOME:-}/.config/diarchy/diarchy.conf}"
}

# Pinned host keys.
diarchy_known_hosts_path() {
  printf '%s/known_hosts\n' "$(diarchy_config_dir)"
}

# LAN addresses of the host learned from the host itself (diarchy-lan-learn).
diarchy_lan_hosts_path() {
  printf '%s/lan-hosts\n' "$(diarchy_config_dir)"
}

# Succeed when the pinned file has a key for the alias in the first field.
diarchy_host_key_pinned() {
  local alias=$1 file
  file=$(diarchy_known_hosts_path)
  [[ -r "$file" ]] || return 1
  awk -v alias="$alias" '
    /^[[:space:]]*(#|$)/ { next }
    NF >= 3 {
      count = split($1, names, ",")
      for (i = 1; i <= count; i++) {
        if (names[i] == alias) { found = 1; exit }
      }
    }
    END { exit found ? 0 : 1 }
  ' "$file"
}

# The ed25519 keys pinned for DIARCHY_HOST_KEY_ALIAS, one per line.
diarchy_pinned_ed25519_keys() {
  local file
  file=$(diarchy_known_hosts_path)
  [[ -r "$file" ]] || return 0
  awk -v alias="$DIARCHY_HOST_KEY_ALIAS" '
    /^[[:space:]]*(#|$)/ { next }
    NF >= 3 && $2 == "ssh-ed25519" {
      count = split($1, names, ",")
      for (i = 1; i <= count; i++) {
        if (names[i] == alias) { print $3; break }
      }
    }
  ' "$file"
}

# The configured LAN host, then the learned ones (at most 8, invalid lines ignored), each once.
diarchy_lan_candidates() {
  local file line learned=0 seen=' '
  local host_re='^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$'
  if [[ -n "${DIARCHY_LAN_HOST:-}" ]]; then
    printf '%s\n' "$DIARCHY_LAN_HOST"
    seen+="$DIARCHY_LAN_HOST "
  fi
  file=$(diarchy_lan_hosts_path)
  [[ -r "$file" ]] || return 0
  while [[ $learned -lt 8 ]] && { IFS= read -r line || [[ -n "$line" ]]; }; do
    [[ "$line" =~ $host_re ]] || continue
    learned=$((learned + 1))
    case "$seen" in *" $line "*) continue ;; esac
    seen+="$line "
    printf '%s\n' "$line"
  done <"$file"
}

# The host's IPv4 addresses for Lan Mouse as "lan|tailscale ADDRESS" lines, LAN first, each once. Lan Mouse reads only
# IP addresses (one name and it ignores its whole file), so a learned name is left out (its addresses are learned
# too) and a configured name is resolved.
diarchy_peer_addresses() {
  local entry route_name host address seen=' '
  for entry in $(diarchy_lan_candidates | sed 's/^/lan=/') "tailscale=$DIARCHY_TAILSCALE_HOST"; do
    route_name=${entry%%=*}
    host=${entry#*=}
    [[ -n "$host" ]] || continue
    if [[ ! "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      [[ "$host" == "$DIARCHY_LAN_HOST" || "$host" == "$DIARCHY_TAILSCALE_HOST" ]] || continue
      host=$("${DSCACHEUTIL_BIN:-/usr/bin/dscacheutil}" -q host -a name "$host" 2>/dev/null \
        | awk '$1 == "ip_address:" { print $2 }') || continue
    fi
    for address in $host; do
      case "$seen" in *" $address "*) continue ;; esac
      seen+="$address "
      printf '%s %s\n' "$route_name" "$address"
    done
  done
}

# 0: HOST offers the pinned key, or none is pinned yet. 1: HOST gave no key. 2: HOST has another key.
_diarchy_route_identity() {
  local host=$1 offered key
  diarchy_host_key_pinned "$DIARCHY_HOST_KEY_ALIAS" || return 0
  offered=$("${SSH_KEYSCAN_BIN:-/usr/bin/ssh-keyscan}" -T 1 -t ed25519 -p "$DIARCHY_SSH_PORT" "$host" 2>/dev/null \
    | awk '$1 !~ /^#/ && $2 == "ssh-ed25519" { print $3 }') || true
  [[ -n "$offered" ]] || return 1
  for key in $(diarchy_pinned_ed25519_keys); do
    case $'\n'"$offered"$'\n' in *$'\n'"$key"$'\n'*) return 0 ;; esac
  done
  return 2
}

# Succeed when HOST is the pinned host, or no host key is pinned yet. Needs a loaded configuration.
diarchy_route_verify_identity() {
  _diarchy_route_identity "$1" || return 1
}

_diarchy_route_is_address() {
  [[ "$1" =~ ^[0-9.]+$ ]]
}

# Route lookup, then one connection of at most 1 s. A LAN host must not be reached through a tunnel; with a pinned
# key its identity scan is that connection. 1: unreachable. 2: a LAN host where another key answers.
# sshd penalises an address by 1 s for every connection that leaves without authenticating and refuses it above
# 15 s, so a selection makes no connection it does not need.
_diarchy_route_check() {
  local route_name=$1 host=$2 route_output interface
  route_output=$("$ROUTE_BIN" -n get "$host" 2>&1) || return 1
  interface=$(printf '%s\n' "$route_output" | awk '$1 == "interface:" { print $2; exit }')
  [[ -n "$interface" ]] || return 1
  if [[ "$route_name" == lan ]]; then
    case "$interface" in
      utun*|tun*|tap*|tailscale*|ipsec*|ppp*) return 1 ;;
    esac
    if [[ -z "$_DIARCHY_ROUTE_ANY_KEY" ]] && diarchy_host_key_pinned "$DIARCHY_HOST_KEY_ALIAS"; then
      _diarchy_route_identity "$host"
      return
    fi
  fi
  "$CONNECT_BIN" -z -G 1 -w 1 "$host" "$DIARCHY_SSH_PORT" >/dev/null 2>&1 || return 1
}

# One candidate, run in the background, with the status of _diarchy_route_check; any other status is unreachable.
_diarchy_route_probe() {
  local route_name=$1 host=$2 check watchdog status=0
  if _diarchy_route_is_address "$host"; then
    _diarchy_route_check "$route_name" "$host"
    return
  fi
  _diarchy_route_check "$route_name" "$host" &
  check=$!
  { sleep "$_DIARCHY_NAME_LIMIT"; kill "$check"; } &
  watchdog=$!
  wait "$check" || status=$?
  kill "$watchdog" 2>/dev/null || true
  return "$status"
}

# Make HOST the route: fills DIARCHY_ROUTE_NAME, DIARCHY_ROUTE_HOST and diarchy_ssh_options.
diarchy_route_use() {
  DIARCHY_ROUTE_NAME=$1
  DIARCHY_ROUTE_HOST=$2
  export DIARCHY_ROUTE_NAME DIARCHY_ROUTE_HOST
  local known_hosts
  known_hosts=$(diarchy_ssh_value "$(diarchy_known_hosts_path)")
  diarchy_ssh_options=(
    -o "ControlMaster=no"
    -o "ControlPath=none"
    -o "PermitLocalCommand=no"
    -o "ClearAllForwardings=yes"
    -o "User=$DIARCHY_SSH_USER"
    -o "HostKeyAlias=$DIARCHY_HOST_KEY_ALIAS"
    -o "HostName=$DIARCHY_ROUTE_HOST"
    -o "Port=$DIARCHY_SSH_PORT"
    -o "UserKnownHostsFile=$known_hosts"
    -o "StrictHostKeyChecking=yes"
    -o "BatchMode=yes"
    -o "ServerAliveInterval=5"
    -o "ServerAliveCountMax=3"
  )
  if [[ -n "${DIARCHY_SSH_IDENTITY_FILE:-}" ]]; then
    diarchy_ssh_options+=(
      -o "IdentityFile=$(diarchy_ssh_value "$DIARCHY_SSH_IDENTITY_FILE")"
      -o "IdentitiesOnly=yes"
    )
  fi
}

# ssh splits an unquoted -o value on whitespace. Callers' values never hold `"`.
diarchy_ssh_value() {
  case $1 in
    *[[:space:]]*) printf '"%s"\n' "$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# One ping of the chosen host, only for the diagnostic line.
_diarchy_route_measure() {
  local host=$1 ping_output loss median
  DIARCHY_ROUTE_INTERFACE=$("$ROUTE_BIN" -n get "$host" 2>/dev/null | awk '$1 == "interface:" { print $2; exit }') || true
  ping_output=$("$PING_BIN" -n -c 1 -W 500 "$host" 2>&1) || true
  loss=$(printf '%s\n' "$ping_output" | awk '
    /packet loss/ {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /%$/) {
          gsub(/%/, "", $i)
          print $i
          exit
        }
      }
    }
  ')
  median=$(printf '%s\n' "$ping_output" \
    | sed -nE 's/.*time[=<]([0-9.]+) ms.*/\1/p' \
    | sort -n | awk '
      { values[NR] = $1 }
      END {
        if (NR % 2 == 1) {
          printf "%.3f", values[(NR + 1) / 2]
        } else if (NR > 0) {
          printf "%.3f", (values[NR / 2] + values[NR / 2 + 1]) / 2
        }
      }
    ')
  DIARCHY_ROUTE_LOSS_PCT=${loss:-100}
  DIARCHY_ROUTE_MEDIAN_MS=${median:-unavailable}
  export DIARCHY_ROUTE_INTERFACE DIARCHY_ROUTE_LOSS_PCT DIARCHY_ROUTE_MEDIAN_MS
}

_diarchy_route_start() {
  # A caller that redirects the selection's stderr leaves bash's saved copy of its own on descriptor 10 and up; a
  # probe still running after the choice must not hold that pipe open.
  _diarchy_route_probe "$1" "$2" </dev/null >/dev/null 2>&1 10>&- 11>&- 12>&- &
}

# Arguments are route/host pairs in order of preference, LAN addresses before LAN names. All but the LAN names are
# probed at once; the names too, once every LAN address has failed. The first usable pair in that order is selected,
# so a preferred host that answers does not wait for the others.
_diarchy_route_first() {
  local -a names hosts probes
  local count=0 index other status
  while [[ $# -ge 2 ]]; do
    if [[ -n "$2" ]]; then
      names[count]=$1
      hosts[count]=$2
      probes[count]=
      if [[ $1 != lan ]] || _diarchy_route_is_address "$2"; then
        _diarchy_route_start "$1" "$2"
        probes[count]=$!
      fi
      count=$((count + 1))
    fi
    shift 2
  done
  _DIARCHY_ROUTE_KEY_MISMATCH=
  for ((index = 0; index < count; index++)); do
    if [[ -z "${probes[index]}" ]]; then
      for ((other = index; other < count; other++)); do
        if [[ -z "${probes[other]}" ]]; then
          _diarchy_route_start "${names[other]}" "${hosts[other]}"
          probes[other]=$!
        fi
      done
    fi
    status=0
    wait "${probes[index]}" || status=$?
    if [[ $status -eq 0 ]]; then
      diarchy_route_use "${names[index]}" "${hosts[index]}"
      _diarchy_route_measure "${hosts[index]}"
      printf 'route=%s host=%s interface=%s loss_pct=%s median_ms=%s\n' \
        "$DIARCHY_ROUTE_NAME" "$DIARCHY_ROUTE_HOST" "$DIARCHY_ROUTE_INTERFACE" \
        "$DIARCHY_ROUTE_LOSS_PCT" "$DIARCHY_ROUTE_MEDIAN_MS" >&2
      return 0
    fi
    # Only the configured host is worth a warning: a learned address is expected to move to other devices.
    if [[ $status -eq 2 && "${hosts[index]}" == "${DIARCHY_LAN_HOST:-}" ]]; then
      _DIARCHY_ROUTE_KEY_MISMATCH=${hosts[index]}
    fi
  done
  return 1
}

diarchy_route_load_config() {
  local config_loader=${DIARCHY_CONFIG_SH:-$_DIARCHY_ROUTE_DIR/diarchy-config.sh}

  if [[ ! -r "$config_loader" ]]; then
    _diarchy_route_fail "cannot read config loader: $config_loader"
    return 1
  fi
  # shellcheck source=diarchy-config.sh
  source "$config_loader"
  diarchy_config_load
}

# select_diarchy_route for a configuration that is already loaded.
diarchy_route_choose() {
  local mode=${1:-auto} host failure candidates
  local -a pairs
  pairs=()
  case "$mode" in
    auto|lan)
      candidates=$(diarchy_lan_candidates)
      for host in $candidates; do
        if _diarchy_route_is_address "$host"; then pairs+=(lan "$host"); fi
      done
      for host in $candidates; do
        if ! _diarchy_route_is_address "$host"; then pairs+=(lan "$host"); fi
      done
      ;;
  esac
  case "$mode" in
    auto)
      pairs+=(tailscale "$DIARCHY_TAILSCALE_HOST")
      failure="Host is unreachable on LAN and Tailscale"
      ;;
    lan)
      if [[ ${#pairs[@]} -eq 0 ]]; then
        _diarchy_route_fail "forced LAN route is not configured"
        return 1
      fi
      failure="forced LAN route is unreachable"
      ;;
    tailscale)
      if [[ -z "$DIARCHY_TAILSCALE_HOST" ]]; then
        _diarchy_route_fail "forced Tailscale route is not configured"
        return 1
      fi
      pairs=(tailscale "$DIARCHY_TAILSCALE_HOST")
      failure="forced Tailscale route is unreachable"
      ;;
    *)
      _diarchy_route_fail "unknown route selection: $mode"
      return 1
      ;;
  esac
  _diarchy_route_first "${pairs[@]}" && return 0
  _diarchy_route_fail "$failure" || true
  if [[ -n "$_DIARCHY_ROUTE_KEY_MISMATCH" ]]; then
    # The app recognises the first words as a changed host key.
    _diarchy_route_fail "Host key verification failed for $_DIARCHY_ROUTE_KEY_MISMATCH: it answers SSH with another key." || true
  fi
  return 1
}

select_diarchy_route() {
  diarchy_route_load_config || return 1
  diarchy_route_choose "${1:-auto}"
}
