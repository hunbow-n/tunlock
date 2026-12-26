#!/bin/bash
# Install tunlock: root guard (LaunchDaemon) + per-user SSH keeper (LaunchAgent).
# Usage: sudo ./install.sh [--sudoers] [--confirm-off] [--end-held] [--user NAME] [--config FILE] [--outbound FILE | --update-outbound ...] [--verify]
#   --sudoers      let the user switch modes and run the leak test without a password
#                  (without it, an existing passwordless entry is removed)
#   --confirm-off  turning protection off always asks for the Mac password, even
#                  with --sudoers: an agent or script cannot do it on its own
#                  (without it, the setting is cleared)
#   --user     account that owns the SSH key (default: the one that ran sudo)
#   --config   validate a proposed config before replacing the installed one
#   --outbound validate and install the root-only managed proxy outbound (mode 600)
#   --update-outbound  update non-secret fields (host, port, type, tls) of the
#                      existing managed proxy outbound without reading credentials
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
  (( $3 )) || cmds+=", $2 direct, $2 direct --end-held, $2 off, $2 off --end-held"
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
verify_or_roll_back() { # cli conf last-good [managed-outbound last-good-outbound]
  local info fallback=0 failed=${TUNLOCK_ROLLBACK_INFO:-}
  local ob=${4:-} last_ob=${5:-}
  if [[ -z $failed && -s $3 ]]; then
    if ! cmp -s "$3" "$2"; then
      fallback=1
    elif [[ -n $ob && -s $last_ob ]] && ! cmp -s "$last_ob" "$ob"; then
      fallback=1
    fi
  fi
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
  local -a extra=()
  if [[ -s /var/db/tunlock/last-good-outbound.json ]] \
    && grep -Eq "^SINGBOX_OUTBOUND=[\"']?${MANAGED_OUTBOUND}[\"']?([[:space:]]|$)" "$1"; then
    extra=(--outbound /var/db/tunlock/last-good-outbound.json)
  fi
  TUNLOCK_ROLLBACK_INFO=$2 exec /bin/bash "$SRC/install.sh" "${ROLLBACK_ARGS[@]}" --config "$1" "${extra[@]}"
}

# Updates only non-secret fields on a staged copy of the managed outbound JSON
# so credentials stay inside the mode-600 file and never enter shell args (#76).
update_outbound_fields() { # file host port type tls sni
  local file=$1 host=$2 port=$3 type=$4 tls=$5 sni=$6
  plutil -replace server -string "$host" -r "$file" || die "could not update outbound server"
  plutil -replace server_port -integer "$port" -r "$file" || die "could not update outbound server_port"
  if [[ -n $type ]]; then
    plutil -replace type -string "$type" -r "$file" || die "could not update outbound type"
    if [[ $type == socks ]]; then
      plutil -replace version -string "5" -r "$file" || die "could not update outbound version"
      plutil -remove tls -r "$file" 2>/dev/null || true
    else
      plutil -remove version -r "$file" 2>/dev/null || true
      if [[ $tls == 1 ]]; then
        local tls_json='{"enabled":true,"insecure":false}'
        [[ -z $sni ]] || tls_json="{\"enabled\":true,\"insecure\":false,\"server_name\":\"$sni\"}"
        plutil -replace tls -json "$tls_json" -r "$file" || die "could not update outbound tls"
      else
        plutil -remove tls -r "$file" 2>/dev/null || true
      fi
    fi
  fi
}

# Non-secret summary of the installed managed outbound for the UI (mode 644):
# never includes username or password, only whether auth is configured.
write_outbound_meta() { # outbound_file meta_file
  local ob=$1 meta=$2 type tls sni auth=0 tmp
  if [[ ! -s $ob ]]; then
    rm -f "$meta"
    return 0
  fi
  type=$(plutil -extract type raw -o - "$ob" 2>/dev/null) || type=''
  tls=$(plutil -extract tls.enabled raw -o - "$ob" 2>/dev/null) || tls=''
  [[ $tls == true ]] && tls=1 || tls=0
  sni=$(plutil -extract tls.server_name raw -o - "$ob" 2>/dev/null) || sni=''
  if plutil -extract username raw -o /dev/null "$ob" 2>/dev/null \
    || plutil -extract password raw -o /dev/null "$ob" 2>/dev/null; then
    auth=1
  fi
  tmp=$(mktemp "${meta}.XXXXXX")
  printf 'type=%s\ntls=%s\nserver_name=%s\nauth=%s\n' "$type" "$tls" "$sni" "$auth" > "$tmp"
  chown root:wheel "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$meta"
}

[[ $EUID == 0 ]] || die "run with sudo"
USER_NAME=${SUDO_USER:-}
CONFIG_SOURCE=''
OUTBOUND_SOURCE=''
UPDATE_OUTBOUND=0
OUTBOUND_TYPE=''
OUTBOUND_TLS=''
OUTBOUND_SNI=''
SUDOERS=0
CONFIRM_OFF=0
VERIFY=0
END_HELD=0
while (( $# )); do
  case $1 in
    --sudoers) SUDOERS=1 ;;
    --confirm-off) CONFIRM_OFF=1 ;;
    --verify) VERIFY=1 ;;
    --end-held) END_HELD=1 ;;
    --user) USER_NAME=${2:-}; shift ;;
    --config) CONFIG_SOURCE=${2:?--config needs a file}; shift ;;
    --outbound) OUTBOUND_SOURCE=${2:?--outbound needs a file}; shift ;;
    --update-outbound) UPDATE_OUTBOUND=1 ;;
    --outbound-type) OUTBOUND_TYPE=${2:?--outbound-type needs socks or http}; shift ;;
    --outbound-tls) OUTBOUND_TLS=${2:?--outbound-tls needs 0 or 1}; shift ;;
    --outbound-sni) OUTBOUND_SNI=${2:-}; shift ;;
    *) die "unknown option $1" ;;
  esac
  shift
done
[[ -z $OUTBOUND_SOURCE || $UPDATE_OUTBOUND == 0 ]] || die "use either --outbound or --update-outbound, not both"
[[ -z $OUTBOUND_TYPE || $OUTBOUND_TYPE == socks || $OUTBOUND_TYPE == http ]] || die "--outbound-type must be socks or http"
[[ -z $OUTBOUND_TLS || $OUTBOUND_TLS == 0 || $OUTBOUND_TLS == 1 ]] || die "--outbound-tls must be 0 or 1"
[[ -z $OUTBOUND_SNI || $OUTBOUND_SNI =~ ^[A-Za-z0-9._-]+$ ]] || die "--outbound-sni must be a plain hostname"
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
MANAGED_OUTBOUND=$PREFIX/etc/tunlock-proxy.json
OUTBOUND_META=/var/db/tunlock/outbound-meta
staged_conf=''
staged_outbound=''
check_conf=''
check_singbox=''
cleanup_staged() {
  local f
  for f in "$staged_conf" "$staged_outbound" "$check_conf" "$check_singbox"; do
    [[ -z $f ]] || rm -f "$f"
  done
}
trap cleanup_staged EXIT
config_to_check=$CONF
config_label=$CONF
if [[ -n $CONFIG_SOURCE ]]; then
  # Validate and publish the same root-owned copy, even if the source changes.
  staged_conf=$(mktemp "$PREFIX/etc/.tunlock.conf.XXXXXX")
  cat "$CONFIG_SOURCE" > "$staged_conf"
  config_to_check=$staged_conf
  config_label='the proposed config'
fi
if [[ -n $OUTBOUND_SOURCE ]]; then
  [[ -r $OUTBOUND_SOURCE ]] || die "cannot read --outbound file"
  staged_outbound=$(umask 077; mktemp "$PREFIX/etc/.tunlock-proxy.json.XXXXXX")
  ( umask 077; cat "$OUTBOUND_SOURCE" > "$staged_outbound" )
  chmod 600 "$staged_outbound"
elif (( UPDATE_OUTBOUND )); then
  [[ -s $MANAGED_OUTBOUND ]] || die "no saved proxy outbound to update; enter the proxy settings again"
  staged_outbound=$(umask 077; mktemp "$PREFIX/etc/.tunlock-proxy.json.XXXXXX")
  ( umask 077; cp "$MANAGED_OUTBOUND" "$staged_outbound" )
  chmod 600 "$staged_outbound"
fi
if [[ -e $config_to_check ]]; then
  cli=$SRC/bin/tunlock
  TUNLOCK_CONF=$config_to_check "$cli" render-rules block >/dev/null || die "fix $config_label first"
  # The built-in TUN's outbound is root-only and must be checked before saving.
  cfg_out=$(TUNLOCK_CONF=$config_to_check "$cli" config)
  engine=$(sed -n 's/^TUN_ENGINE=//p' <<< "$cfg_out")
  if (( UPDATE_OUTBOUND )); then
    phost=$(sed -n 's/^PROXY_HOST=//p' <<< "$cfg_out")
    pport=$(sed -n 's/^PROXY_PORT=//p' <<< "$cfg_out")
    [[ -n $phost && -n $pport ]] || die "--update-outbound requires UPSTREAM=proxy with PROXY_HOST and PROXY_PORT"
    update_outbound_fields "$staged_outbound" "$phost" "$pport" "$OUTBOUND_TYPE" "$OUTBOUND_TLS" "$OUTBOUND_SNI"
  fi
  if [[ $engine == sing-box ]]; then
    validate_conf=$config_to_check
    cfg_ob=$(sed -n 's/^SINGBOX_OUTBOUND=//p' <<< "$cfg_out")
    if [[ -n $staged_outbound && $cfg_ob == "$MANAGED_OUTBOUND" ]]; then
      check_conf=$(mktemp "$PREFIX/etc/.tunlock.check.XXXXXX")
      awk -v ob="$staged_outbound" '
        /^SINGBOX_OUTBOUND=/ { print "SINGBOX_OUTBOUND=\"" ob "\""; next }
        { print }
      ' "$config_to_check" > "$check_conf"
      validate_conf=$check_conf
    fi
    check_singbox=$(umask 077; mktemp "$PREFIX/etc/.tunlock-singbox.check.XXXXXX")
    ( umask 077; TUNLOCK_CONF=$validate_conf "$cli" render-singbox > "$check_singbox" ) \
      || die "fix $config_label or its SINGBOX_OUTBOUND first"
    sb_bin=$SRC/bin/sing-box
    [[ -x $sb_bin ]] || sb_bin=$PREFIX/libexec/tunlock/sing-box
    if [[ -x $sb_bin ]]; then
      "$sb_bin" check -c "$check_singbox" >/dev/null || die "sing-box rejected the proxy outbound configuration"
    fi
  fi
  if grep -Eq '^VPS_IP=(192\.0\.2|198\.51\.100|203\.0\.113)\.' "$config_to_check"; then
    die "$config_label still has the example VPS_IP"
  fi
  # Refuse applying a different config while held sessions from an older config
  # are alive, unless --end-held explicitly terminates them first (#151).
  new_conf_hash=$(shasum -a 256 < "$config_to_check" | awk '{ print $1 }')
  outbound_changed=0
  if [[ -n $staged_outbound ]]; then
    if [[ ! -e $MANAGED_OUTBOUND ]] || ! cmp -s "$staged_outbound" "$MANAGED_OUTBOUND"; then
      outbound_changed=1
    fi
  fi
  held_filter=()
  (( outbound_changed )) || held_filter=(--config-hash "$new_conf_hash")
  held_n=$("$cli" _held-check ${held_filter[@]+"${held_filter[@]}"} 2>/dev/null || true)
  if [[ $held_n =~ ^[0-9]+$ ]] && (( held_n > 0 )); then
    if (( ! END_HELD )); then
      (( ! VERIFY )) || echo "tunlock-apply: result=held_runs held=$held_n"
      die "held_runs: $held_n held session(s) from another configuration are still running; re-run with --end-held to terminate them first"
    fi
    echo "install: ending $held_n held session(s) before applying new configuration"
    if ! "$cli" _held-end ${held_filter[@]+"${held_filter[@]}"}; then
      held_left=$("$cli" _held-check ${held_filter[@]+"${held_filter[@]}"} 2>/dev/null || echo "$held_n")
      (( ! VERIFY )) || echo "tunlock-apply: result=held_runs held=$held_left"
      die "held_runs: held sessions did not exit; configuration and pf rules left unchanged"
    fi
  fi
fi

install -d -o root -g wheel -m 755 "$PREFIX/libexec/tunlock/codex-zsh"
install -o root -g wheel -m 644 "$SRC/bin/codex-zsh/.zshenv" "$PREFIX/libexec/tunlock/codex-zsh/.zshenv"
install -o root -g wheel -m 755 "$SRC/bin/tunlock" "$PREFIX/libexec/tunlock/tunlock"
# Optional sleep helper (built by build-app.sh): closes the tunnel before sleep.
if [[ -x $SRC/bin/tunlock-sleepwatch ]]; then
  install -o root -g wheel -m 755 "$SRC/bin/tunlock-sleepwatch" "$PREFIX/libexec/tunlock/tunlock-sleepwatch"
fi
# Optional update verifier (built by build-app.sh): checks signed backend manifests.
if [[ -x $SRC/bin/tunlock-verify ]]; then
  install -o root -g wheel -m 755 "$SRC/bin/tunlock-verify" "$PREFIX/libexec/tunlock/tunlock-verify"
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
if [[ -n $staged_outbound ]]; then
  chown root:wheel "$staged_outbound"
  chmod 600 "$staged_outbound"
  mv -f "$staged_outbound" "$MANAGED_OUTBOUND"
  staged_outbound=''
fi
if [[ -n $staged_conf ]]; then
  mv -f "$staged_conf" "$CONF"
  staged_conf=''
fi

# Root guard: owns pf. Mode starts as direct unless one was chosen before.
install -d -o root -g wheel -m 755 /var/db/tunlock
write_outbound_meta "$MANAGED_OUTBOUND" "$OUTBOUND_META"
[[ -e /var/db/tunlock/mode ]] || echo direct > /var/db/tunlock/mode

# Record install options for background auto-updates (#103).
install_env_tmp=$(umask 077; mktemp /var/db/tunlock/.install.env.XXXXXX)
(
  umask 077
  printf 'USER_NAME=%s\nSUDOERS=%s\nCONFIRM_OFF=%s\n' "$USER_NAME" "$SUDOERS" "$CONFIRM_OFF" > "$install_env_tmp"
)
chown root:wheel "$install_env_tmp"
chmod 600 "$install_env_tmp"
mv -f "$install_env_tmp" /var/db/tunlock/install.env

# Update sudoers and confirm-off before reloading launchd jobs so a reload
# error cannot leave privilege settings out of sync.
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
if launchctl print "gui/$USER_UID" >/dev/null 2>&1; then
  reload_job "gui/$USER_UID" tunlock.ssh "$AGENT"
else
  echo "install: gui/$USER_UID is not active; tunlock.ssh.plist updated for next login" >&2
fi

if (( VERIFY )); then
  ROLLBACK_ARGS=(--user "$USER_NAME" --verify)
  (( ! SUDOERS )) || ROLLBACK_ARGS+=(--sudoers)
  (( ! CONFIRM_OFF )) || ROLLBACK_ARGS+=(--confirm-off)
  trap 'cleanup_staged; rm -f "$APPLY_FILE"' EXIT  # not run on the exec that restores
  verify_or_roll_back "$PREFIX/libexec/tunlock/tunlock" "$CONF" /var/db/tunlock/last-good.conf \
    "$MANAGED_OUTBOUND" /var/db/tunlock/last-good-outbound.json
  echo "Installed and protected: the exit is verified."
  exit 0
fi

echo "Installed. Mode: $(cat /var/db/tunlock/mode). Next:"
echo "  tunlock doctor     check SSH, TUN and pf"
echo "  tunlock protect    turn the kill switch on"
