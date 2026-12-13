#!/bin/bash
# Install tunlock: root guard (LaunchDaemon) + per-user SSH keeper (LaunchAgent).
# Usage: sudo ./install.sh [--sudoers] [--confirm-off] [--user NAME] [--config FILE] [--verify]
#   --sudoers      let the user switch modes and run the leak test without a password
#                  (without it, an existing passwordless entry is removed)
#   --confirm-off  turning protection off always asks for the Mac password, even
#                  with --sudoers: an agent or script cannot do it on its own
#                  (without it, the setting is cleared)
#   --user     account that owns the SSH key (default: the one that ran sudo)
#   --config   validate a proposed config before replacing the installed one
#   --verify   turn protection on and keep the config only once its exit is
#              verified; otherwise restore the last verified config and verify
#              it again. The internet stays closed until an exit is verified.
#              A missing TUN interface gets up to APPLY_TUN_WAIT seconds first
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
PREFIX=/usr/local
SRC=$(cd "$(dirname "$0")" && pwd -P)
die() { echo "install: $*" >&2; exit 1; }
# The passwordless entry. With --confirm-off it leaves out direct and off, so
# sudo asks for the password there and sudo -n fails.
sudoers_entry() { # user cli confirm_off
  local cmds="$2 protect, $2 on, $2 test"
  (( $3 )) || cmds+=", $2 direct, $2 off"
  echo "$1 ALL=(root) NOPASSWD: $cmds"
}
# Reload a launchd job. bootout returns before launchd has dropped the job, and
# a bootstrap in that window fails with "Bootstrap failed: 5" (#37): wait it out.
reload_job() { # domain, label, plist, [guard state file]
  local n=0 state=${4:-}
  launchctl bootout "$1/$2" 2>/dev/null || true
  while launchctl print "$1/$2" >/dev/null 2>&1 && (( n++ < 50 )); do sleep 0.1; done
  if [[ -n $state ]]; then
    (( n <= 50 )) || die "$2 did not stop; the config is saved, run the installer again"
    # The old guard could have updated its snapshot during this install.
    # Once it has stopped, only a new guard should publish state.
    rm -f -- "$state"
  fi
  launchctl bootstrap "$1" "$3" || die "$2 did not start; the config is saved, run the installer again"
}
# --verify (#22): the app shows the steps from APPLY_FILE and the guard's state,
# and reads the outcome from the "tunlock-apply:" line.
APPLY_FILE=/var/run/tunlock/apply
APPLY_TUN_WAIT=120  # seconds in all while only the TUN interface is missing
apply_progress() { # phase seconds fallback(0|1)
  local now
  now=$(date +%s)
  mkdir -p "${APPLY_FILE%/*}"
  printf 'phase=%s\nsince=%s\ndeadline=%s\nfallback=%s\n' "$1" "$now" "$((now + $2))" "$3" > "$APPLY_FILE.tmp"
  chmod 644 "$APPLY_FILE.tmp"
  mv -f "$APPLY_FILE.tmp" "$APPLY_FILE"
}
# Turns protection on and waits as tunlock on does. While only the TUN
# interface is missing it waits up to $2 seconds in all: an external TUN app
# may still be switching over. When the exit is not verified, prints the
# guard's view as key=value words.
verify_exit() { # cli seconds
  local out reason k deadline=$((SECONDS + $2))
  "$1" protect >/dev/null 2>&1 || true
  while :; do
    out=$("$1" status --porcelain 2>/dev/null) || true
    grep -qx 'verdict=protected' <<< "$out" && return 0
    reason=$(sed -n 's/^reason=//p' <<< "$out")
    [[ $reason == no_tun || $reason == exit_pending ]] && (( SECONDS < deadline )) || break
    sleep 2
  done
  printf 'reason=%s' "${reason:-unknown}"
  for k in entry upstream ssh egress_ip egress_country; do
    printf ' %s=%s' "$k" "$(sed -n "s/^$k=//p" <<< "$out")"
  done
  echo
  return 1
}
reason_of() { local r=${1%% *}; echo "${r#reason=}"; }
# Keeps the installed config only once its exit is verified; otherwise
# reinstalls the last config the guard verified. Protected mode is never left,
# so pf keeps everything closed until an exit is verified.
# TUNLOCK_ROLLBACK_INFO marks the run that restores, so it never loops.
verify_or_roll_back() { # cli conf last-good
  local info fallback=0 failed=${TUNLOCK_ROLLBACK_INFO:-}
  [[ -n $failed || ! -s $3 ]] || cmp -s "$3" "$2" || fallback=1
  apply_progress "$([[ -n $failed ]] && echo restoring || echo verifying)" "$APPLY_TUN_WAIT" "$fallback"
  if info=$(verify_exit "$1" "$APPLY_TUN_WAIT"); then
    if [[ -z $failed ]]; then echo "tunlock-apply: result=applied"; return 0; fi
    echo "tunlock-apply: result=rolled_back $failed"
    die "rolled back: the new config's exit was not verified ($(reason_of "$failed")); restored the last verified config, its exit is verified"
  fi
  if [[ -n $failed ]]; then
    echo "tunlock-apply: result=rollback_failed $failed restore_reason=$(reason_of "$info")"
    die "the new config's exit was not verified ($(reason_of "$failed")); restored the last verified config, but its exit was not verified either ($(reason_of "$info")). The internet stays closed"
  fi
  if [[ ! -s $3 ]]; then
    echo "tunlock-apply: result=not_verified $info fallback=none"
    die "the exit was not verified ($(reason_of "$info")) and there is no earlier verified config to restore. The internet stays closed"
  fi
  if (( ! fallback )); then
    echo "tunlock-apply: result=not_verified $info fallback=same"
    die "the exit was not verified ($(reason_of "$info")); this config is already the last verified one. The internet stays closed"
  fi
  roll_back "$3" "$info"
}
roll_back() { # last-good info
  echo "install: the exit was not verified ($(reason_of "$2")); restoring the last verified config" >&2
  apply_progress restoring "$APPLY_TUN_WAIT" 0
  TUNLOCK_ROLLBACK_INFO=$2 exec /bin/bash "$SRC/install.sh" "${ROLLBACK_ARGS[@]}" --config "$1"
}

[[ $EUID == 0 ]] || die "run with sudo"
USER_NAME=${SUDO_USER:-}
CONFIG_SOURCE=''
SUDOERS=0
CONFIRM_OFF=0
VERIFY=0
while (( $# )); do
  case $1 in
    --sudoers) SUDOERS=1 ;;
    --confirm-off) CONFIRM_OFF=1 ;;
    --verify) VERIFY=1 ;;
    --user) USER_NAME=${2:-}; shift ;;
    --config) CONFIG_SOURCE=${2:?--config needs a file}; shift ;;
    *) die "unknown option $1" ;;
  esac
  shift
done
[[ $USER_NAME =~ ^[A-Za-z_][A-Za-z0-9._-]*$ && $USER_NAME != root ]] || die "run with sudo from your own account, or pass --user"
USER_UID=$(id -u "$USER_NAME") || die "no such user $USER_NAME"
USER_HOME=$(dscl . -read "/Users/$USER_NAME" NFSHomeDirectory | awk '{ print $2 }')

# The guard runs as root, so its code and config must not be replaceable by
# a user process. On Intel Macs Homebrew often owns /usr/local/*: refuse.
root_only_path() {
  local p=$1
  while [[ -n $p && $p != / ]]; do
    if [[ -e $p ]]; then
      [[ $(stat -f %u "$p") == 0 ]] || die "$p is not owned by root; install would let user processes replace root code"
      [[ $(( 0$(stat -f %Lp "$p") & 022 )) == 0 ]] || die "$p is group/world writable"
    fi
    p=$(dirname "$p")
  done
}
root_only_path "$PREFIX/libexec/tunlock"
root_only_path "$PREFIX/libexec/tunlock/codex-zsh/.zshenv"
root_only_path "$PREFIX/etc"

install -d -o root -g wheel -m 755 "$PREFIX/libexec/tunlock" "$PREFIX/etc" "$PREFIX/bin"

CONF=$PREFIX/etc/tunlock.conf
staged_conf=''
config_to_check=$CONF
config_label=$CONF
if [[ -n $CONFIG_SOURCE ]]; then
  # Validate and publish the same root-owned copy, even if the source changes.
  staged_conf=$(mktemp "$PREFIX/etc/.tunlock.conf.XXXXXX")
  trap 'rm -f "$staged_conf"' EXIT
  cat "$CONFIG_SOURCE" > "$staged_conf"
  config_to_check=$staged_conf
  config_label='the proposed config'
fi
if [[ -e $config_to_check ]]; then
  cli=$SRC/bin/tunlock
  TUNLOCK_CONF=$config_to_check "$cli" render-rules block >/dev/null || die "fix $config_label first"
  # The built-in TUN's outbound is root-only and must be checked before saving.
  engine=$(TUNLOCK_CONF=$config_to_check "$cli" config | sed -n 's/^TUN_ENGINE=//p')
  if [[ $engine == sing-box ]]; then
    TUNLOCK_CONF=$config_to_check "$cli" render-singbox >/dev/null || die "fix $config_label or its SINGBOX_OUTBOUND first"
  fi
  if grep -Eq '^VPS_IP=(192\.0\.2|198\.51\.100|203\.0\.113)\.' "$config_to_check"; then
    die "$config_label still has the example VPS_IP"
  fi
fi

install -d -o root -g wheel -m 755 "$PREFIX/libexec/tunlock/codex-zsh"
install -o root -g wheel -m 644 "$SRC/bin/codex-zsh/.zshenv" "$PREFIX/libexec/tunlock/codex-zsh/.zshenv"
install -o root -g wheel -m 755 "$SRC/bin/tunlock" "$PREFIX/libexec/tunlock/tunlock"
# Optional sleep helper (built by build-app.sh): closes the tunnel before sleep.
if [[ -x $SRC/bin/tunlock-sleepwatch ]]; then
  install -o root -g wheel -m 755 "$SRC/bin/tunlock-sleepwatch" "$PREFIX/libexec/tunlock/tunlock-sleepwatch"
fi
# The built-in TUN (TUN_ENGINE=sing-box): sing-box ships with the app
# (build-app.sh), unmodified, with its GPLv3 license and source link.
if [[ -x $SRC/bin/sing-box ]]; then
  install -o root -g wheel -m 755 "$SRC/bin/sing-box" "$PREFIX/libexec/tunlock/sing-box"
  # Registers the utun's DNS with macOS for as long as sing-box runs.
  [[ -x $SRC/bin/tunlock-tun-dns ]] || die "tunlock-tun-dns is missing next to sing-box: build the app with build-app.sh"
  install -o root -g wheel -m 755 "$SRC/bin/tunlock-tun-dns" "$PREFIX/libexec/tunlock/tunlock-tun-dns"
  install -o root -g wheel -m 644 "$SRC/bin/sing-box.LICENSE" "$SRC/bin/sing-box.NOTICE" "$PREFIX/libexec/tunlock/"
fi
ln -sfn "$PREFIX/libexec/tunlock/tunlock" "$PREFIX/bin/tunlock"

if [[ ! -e $config_to_check ]]; then
  install -o root -g wheel -m 644 "$SRC/tunlock.conf.example" "$CONF"
  echo "Created $CONF. Edit it (sudo), then run this installer again."
  exit 0
fi
chown root:wheel "$config_to_check"
chmod 644 "$config_to_check"
if [[ -n $staged_conf ]]; then
  mv -f "$staged_conf" "$CONF"
fi

# Root guard: owns pf. Mode starts as direct unless one was chosen before.
install -d -o root -g wheel -m 755 /var/db/tunlock
[[ -e /var/db/tunlock/mode ]] || echo direct > /var/db/tunlock/mode
# The built-in TUN job loads before the guard restarts: a fresh guard then
# sees no tunnel and starts it once pf rules are confirmed. launchd may run it
# once on load; tun-run then exits at once unless TUN_ENGINE=sing-box and
# protection is on, and pf keeps everything closed until the exit is verified.
if [[ -x $PREFIX/libexec/tunlock/sing-box ]]; then
  sed "s|@PREFIX@|$PREFIX|g" "$SRC/launchd/tunlock.tun.plist" > /Library/LaunchDaemons/tunlock.tun.plist
  chown root:wheel /Library/LaunchDaemons/tunlock.tun.plist
  chmod 644 /Library/LaunchDaemons/tunlock.tun.plist
  reload_job system tunlock.tun /Library/LaunchDaemons/tunlock.tun.plist
  # Older helpers could leave sing-box behind, reparented to launchd (#86).
  pkill -P 1 -f "^$PREFIX/libexec/tunlock/sing-box " 2>/dev/null || true
fi
sed "s|@PREFIX@|$PREFIX|g" "$SRC/launchd/tunlock.guard.plist" > /Library/LaunchDaemons/tunlock.guard.plist
chown root:wheel /Library/LaunchDaemons/tunlock.guard.plist
chmod 644 /Library/LaunchDaemons/tunlock.guard.plist
reload_job system tunlock.guard /Library/LaunchDaemons/tunlock.guard.plist /var/run/tunlock/state

# SSH keeper runs as the user, with the user's keys and known_hosts.
AGENT=$USER_HOME/Library/LaunchAgents/tunlock.ssh.plist
# Everything under the user's home is written as that user, never as root:
# a planted symlink there can then only reach files the user already owns.
as_user() { sudo -u "$USER_NAME" -- "$@"; }
as_user /bin/mkdir -p "$USER_HOME/Library/LaunchAgents" "$USER_HOME/Library/Logs"
# shellcheck disable=SC2016  # $1 expands in the user shell
sed -e "s|@PREFIX@|$PREFIX|g" -e "s|@HOME@|$USER_HOME|g" "$SRC/launchd/tunlock.ssh.plist" \
  | as_user /bin/sh -c 'umask 022; cat > "$1.tmp" && mv -f "$1.tmp" "$1"' sh "$AGENT"
reload_job "gui/$USER_UID" tunlock.ssh "$AGENT"

if (( SUDOERS )); then
  tmp=$(mktemp)
  cli=$PREFIX/libexec/tunlock/tunlock
  sudoers_entry "$USER_NAME" "$cli" "$CONFIRM_OFF" > "$tmp"
  visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "sudoers entry rejected"; }
  install -o root -g wheel -m 440 "$tmp" /etc/sudoers.d/tunlock
  rm -f "$tmp"
else
  rm -f /etc/sudoers.d/tunlock
fi
# A password typed for sudo in the last minutes would otherwise let any later
# sudo in that terminal, an agent's included, run off without asking.
if (( CONFIRM_OFF )); then
  tmp=$(mktemp)
  echo "Defaults!$PREFIX/libexec/tunlock/tunlock timestamp_timeout=0" > "$tmp"
  visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "sudoers entry rejected"; }
  install -o root -g wheel -m 440 "$tmp" /etc/sudoers.d/tunlock-confirm-off
  rm -f "$tmp"
  # Marks the setting for the app, written only after sudoers matches it.
  install -o root -g wheel -m 644 /dev/null /var/db/tunlock/confirm-off
else
  rm -f /etc/sudoers.d/tunlock-confirm-off /var/db/tunlock/confirm-off
fi

if (( VERIFY )); then
  ROLLBACK_ARGS=(--user "$USER_NAME" --verify)
  (( ! SUDOERS )) || ROLLBACK_ARGS+=(--sudoers)
  (( ! CONFIRM_OFF )) || ROLLBACK_ARGS+=(--confirm-off)
  trap 'rm -f "$APPLY_FILE"' EXIT  # not run on the exec that restores
  verify_or_roll_back "$PREFIX/libexec/tunlock/tunlock" "$CONF" /var/db/tunlock/last-good.conf
  echo "Installed and protected: the exit is verified."
  exit 0
fi

echo "Installed. Mode: $(cat /var/db/tunlock/mode). Next:"
echo "  tunlock doctor     check SSH, TUN and pf"
echo "  tunlock protect    turn the kill switch on"
