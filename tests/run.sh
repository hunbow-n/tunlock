#!/bin/bash
# shellcheck disable=SC2016  # test hooks are written with literal $STUB
# Unit and guard tests: no root, no network, no changes to the system.
# The guard runs against stubs of pfctl, route, curl, nc and netstat.
# With sudo, also asks pfctl to parse (not load) every generated ruleset.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
exec < /dev/null  # nothing here reads input: a stub that tries fails fast instead of hanging
# Never as root: stubs are disabled for root, so the guard tests below would
# drive the real pfctl and route. Syntax checks live in tests/pf-syntax.sh.
if [[ $EUID == 0 ]]; then echo "Do not run tests/run.sh as root. For pf syntax: sudo tests/pf-syntax.sh" >&2; exit 1; fi
T=bin/tunlock
F=tests/fixtures
export TUNLOCK_CONF=$F/good.conf
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ko() { fail=$((fail + 1)); echo "FAIL $1"; [[ -z ${2:-} ]] || printf "     %s\n" "$2"; }
expect_eq() { if [[ $2 == "$3" ]]; then ok "$1"; else ko "$1" "got: $2"$'\n'"want: $3"; fi; }
bad_conf() { # name, line to append or replace
  local tmp
  tmp=$(mktemp)
  grep -v "^${2%%=*}=" "$F/good.conf" > "$tmp"
  echo "$2" >> "$tmp"
  if out=$(TUNLOCK_CONF=$tmp $T render-rules block 2>&1); then ko "rejects $1" "$out"
  else ok "rejects $1: ${out#tunlock: }"; fi
  rm -f "$tmp"
}

if command -v shellcheck >/dev/null; then
  if out=$(shellcheck -s bash bin/tunlock install.sh uninstall.sh tests/run.sh tests/pf-syntax.sh tests/pf-live.sh tests/swift-model.sh tests/mcp.sh tests/stubs/* contrib/swiftbar/*.sh build-app.sh tools/snapshot.sh tools/release-key.sh tools/fetch-sing-box.sh 2>&1); then
    ok shellcheck; else ko shellcheck "$out"; fi
# CI must run every check: a missing tool fails there instead of passing quietly.
elif [[ ${GITHUB_ACTIONS:-} == true ]]; then ko shellcheck "not installed on the CI runner"
else echo "skip shellcheck (not installed)"; fi

expect_eq "open rules match golden file" "$($T render-rules open utun7 en0)" "$(cat $F/rules.open.utun7)"
blk=$($T render-rules block "" en0)
expect_eq "block phase ends with a full block" "$(tail -1 <<< "$blk" | cut -c1-31)" "block drop quick all label \"tun"
grep -q utun <<< "$blk" && ko "block phase has no tunnel pass" "$blk" || ok "block phase has no tunnel pass"
prb=$($T render-rules probe utun7)
expect_eq "probe phase: the probe plus the TUN stack's internal leg" \
  "$(grep -c 'on utun7' <<< "$prb") $(grep -c '1.1.1.1 port 443' <<< "$prb") $(grep -c '10.20.0.0/30 to 10.20.0.0/30' <<< "$prb")" "4 2 2"
for phase in block probe open; do
  r=$($T render-rules $phase utun7)
  grep -E '^pass' <<< "$r" | grep -Ev 'quick' && ko "$phase: every pass is quick" || ok "$phase: every pass is quick"
  grep -qE '^pass.*inet6' <<< "$r" && ko "$phase: no IPv6 pass" || ok "$phase: no IPv6 pass"
  # The AI networks are closed before the first pass that could reach them.
  expect_eq "$phase: AI networks closed before any pass but lo0" \
    "$(grep -vE '^#|on lo0' <<< "$r" | head -2 | awk '{ print $1, $NF }' | paste -sd' ' -)" "block 160.79.104.0/21 block 2607:6bc0::/32"
done
$T render-rules open en0 >/dev/null 2>&1 && ko "refuses non-utun interface" || ok "refuses non-utun interface"

cfg=$($T config)
expect_eq "health check uses the first forward" "$(grep -E '^HEALTH_(HOST|PORT)=' <<< "$cfg" | tr '\n' ' ')" \
  "HEALTH_HOST=127.0.0.1 HEALTH_PORT=10800 "
expect_eq "SSH_HOST and EXPECTED_EGRESS default to VPS_IP" \
  "$(grep -E '^(SSH_HOST|EXPECTED_EGRESS)=' <<< "$cfg" | tr '\n' ' ')" \
  "SSH_HOST=203.0.113.10 EXPECTED_EGRESS=203.0.113.10 "
expect_eq "probe IP read from PROBE_URL" "$(grep '^PROBE_IP=' <<< "$cfg")" "PROBE_IP=1.1.1.1"
expect_eq "finds utun by address and mask" \
  "$(TUNLOCK_TEST_IFCONFIG=$F/ifconfig.txt $T config | grep '^TUN_IFACE=')" "TUN_IFACE=utun7"
tmpc=$(mktemp); sed 's/^TUN_MASK=.*/TUN_MASK=0xffffff00/' "$F/good.conf" > "$tmpc"
expect_eq "wrong mask finds no utun" \
  "$(TUNLOCK_CONF=$tmpc TUNLOCK_TEST_IFCONFIG=$F/ifconfig.txt $T config | grep '^TUN_IFACE=')" "TUN_IFACE="
rm -f "$tmpc"

# Cascade: the entry is the only host reachable outside the tunnel.
tmpj=$(mktemp); cat "$F/good.conf" > "$tmpj"; printf 'JUMP_HOST=198.51.100.7\nJUMP_USER=relay\n' >> "$tmpj"
jr=$(TUNLOCK_CONF=$tmpj $T render-rules open utun7)
expect_eq "cascade: pf allows only the entry host" \
  "$(grep -c '198.51.100.7 port 22' <<< "$jr") $(grep -c '203.0.113.10' <<< "$jr")" "1 0"
expect_eq "cascade: entry and egress stay separate" \
  "$(TUNLOCK_CONF=$tmpj $T config | grep -E '^(ENTRY_HOST|EXPECTED_EGRESS|JUMP_PORT)=' | tr '\n' ' ')" \
  "JUMP_PORT=22 EXPECTED_EGRESS=203.0.113.10 ENTRY_HOST=198.51.100.7 "
rm -f "$tmpj"
bad_conf "a host name for JUMP_HOST" "JUMP_HOST=relay.example.com"
bad_conf "a key path with spaces" "SSH_IDENTITY=~/my keys/id"

# Exceptions: whole networks on any port, plus per-domain DNS.
tmpb=$(mktemp); cat "$F/good.conf" > "$tmpb"
printf 'BYPASS_NETS="192.168.0.0/24 10.10.0.0/16"\nBYPASS_DNS="corp.example=192.168.0.1 lab.example=172.16.5.2"\n' >> "$tmpb"
br=$(TUNLOCK_CONF=$tmpb $T render-rules block "" en0)
expect_eq "exceptions: whole networks pass in the block phase, any port" \
  "$(grep -c -e 'on en0 inet from any to 192.168.0.0/24 keep state (if-bound)$' -e 'on en0 inet from any to 10.10.0.0/16 keep state (if-bound)$' <<< "$br")" "2"
expect_eq "exceptions: DNS servers outside the networks pass on port 53 only" \
  "$(grep -c 'to 172.16.5.2 port 53' <<< "$br")" "1"
expect_eq "exceptions come before the final block" "$(tail -1 <<< "$br" | cut -c1-20)" "block drop quick all"
expect_eq "no exceptions without a physical interface" "$(TUNLOCK_CONF=$tmpb $T render-rules block "" "" | grep -c 192.168.0.0/24)" "0"
l1=$(TUNLOCK_CONF=$tmpb $T render-rules open utun6 en0 | tail -1); l2=$(TUNLOCK_CONF=$tmpb $T render-rules open utun7 en0 | tail -1)
[[ $l1 != "$l2" ]] && ok "rule sets get distinct labels" || ko "rule sets get distinct labels" "$l1"
rd=$(mktemp -d); printf 'nameserver 9.9.9.9\n' > "$rd/lab.example"
out=$(TUNLOCK_TEST_PATH=$PWD/tests/stubs TUNLOCK_CONF=$tmpb TUNLOCK_RESOLVER_DIR=$rd $T _sync-resolvers 2>/dev/null)
expect_eq "dns: writes a managed resolver" "$(tail -1 "$rd/corp.example")" "nameserver 192.168.0.1"
expect_eq "dns: leaves a foreign resolver alone and warns" \
  "$(cat "$rd/lab.example") | ${out##*warning=}" "nameserver 9.9.9.9 | $rd/lab.example exists and is not managed by tunlock"
sed -i '' '/^BYPASS_DNS/d' "$tmpb"
TUNLOCK_TEST_PATH=$PWD/tests/stubs TUNLOCK_CONF=$tmpb TUNLOCK_RESOLVER_DIR=$rd $T _sync-resolvers >/dev/null 2>&1
expect_eq "dns: removes its own resolver when dropped, keeps the foreign one" "$(ls "$rd")" "lab.example"
rm -rf "$tmpb" "$rd"
bad_conf "a network without a prefix" "BYPASS_NETS=192.168.0.0"
bad_conf "a too wide network" "BYPASS_NETS=0.0.0.0/0"
bad_conf "a DNS rule without a server" "BYPASS_DNS=corp.example"
# #145: wireless Continuity Camera needs link-local IPv6 on awdl0, only behind a verified tunnel.
tmpa=$(mktemp); { cat "$F/good.conf"; echo ALLOW_AWDL=yes; } > "$tmpa"
expect_eq "awdl: link-local IPv6 and mDNS pass on awdl0 in the open phase" \
  "$(TUNLOCK_CONF=$tmpa $T render-rules open utun7 en0 | grep -c -e 'pass quick on awdl0 inet6 proto { tcp udp } from fe80::/10 to fe80::/10 no state' -e 'pass quick on awdl0 inet6 proto udp from fe80::/10 to ff02::fb port 5353 no state')" "2"
expect_eq "awdl: nothing passes on awdl0 before the exit is verified" \
  "$(TUNLOCK_CONF=$tmpa $T render-rules probe utun7 en0 | grep -c awdl0) $(TUNLOCK_CONF=$tmpa $T render-rules block "" en0 | grep -c awdl0)" "0 0"
expect_eq "awdl: off by default" "$($T render-rules open utun7 en0 | grep -c awdl0)" "0"
rm -f "$tmpa"
bad_conf "ALLOW_AWDL other than yes or no" "ALLOW_AWDL=maybe"
bad_conf "a DNS rule with a path in the domain" "BYPASS_DNS=../../etc/x=192.168.0.1"

# ---- guard against stubbed pfctl/route/curl/nc (regressions from review)
STUBS=$PWD/tests/stubs
guard_setup() {
  STUB=$(mktemp -d); export STUB
  mkdir -p "$STUB/db" "$STUB/run" "$STUB/resolver"
  echo protected > "$STUB/db/mode"
  touch "$STUB/ssh_up"
  echo 203.0.113.10 > "$STUB/egress"
  echo "en0 192.168.1.1" > "$STUB/kernel_route"
  { cat "$F/good.conf"; echo 'BYPASS_NETS="192.168.0.0/24"'; echo PROBE_INTERVAL=5; } > "$STUB/conf"
  cp "$F/ifconfig.txt" "$STUB/ifconfig.txt"
}
gt() { # ticks [between-hook]
  TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
    TUNLOCK_RESOLVER_DIR=$STUB/resolver TUNLOCK_TEST_IFCONFIG=$STUB/ifconfig.txt TUNLOCK_TEST_BETWEEN=${2:-} TUNLOCK_TUN_LOG=$STUB/tun.log \
    $T _guard-ticks "$1" > "$STUB/guard.log" 2>&1
  local rc=$?
  # A guard that ends early fails a later check, possibly with an older
  # tick's state still in place (#53): show why.
  if [[ ! -s $STUB/run/state || $rc != 0 ]]; then
    echo "     guard ended with exit $rc$([[ -s $STUB/run/state ]] || echo ", no state"); its log:"
    sed 's/^/     | /' "$STUB/guard.log"
  fi
  return "$rc"
}
st() { awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print }' "$STUB/run/state"; }
verdict() { TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T status --porcelain | awk -F= '$1 == "verdict" { print $2 }'; }
hook=$(mktemp); chmod +x "$hook"

guard_setup; gt 2
expect_eq "guard: verified tunnel opens" "$(st phase) $(st egress_ok) $(verdict) [$(st error)]" "open 1 protected []"
expect_eq "guard: egress country comes from the probe" "$(st egress_country)" "NL"
grep -q 'on utun7 inet from 10.20.0.1 to any' "$STUB/anchor" && grep -q 'label "tunlock-' "$STUB/anchor" \
  && ok "guard: open rules with label are in the anchor" || ko "guard: open rules with label are in the anchor" "$(cat "$STUB/anchor")"
expect_eq "guard: connections reset once after rules are in place" "$(wc -l < "$STUB/states.log" | tr -d ' ')" "1"
rm -rf "$STUB"

# ---- last verified config for install.sh --verify (#22)
guard_setup; gt 2
cmp -s "$STUB/db/last-good.conf" "$STUB/conf" && ok "guard: a verified exit saves its config as the last verified" \
  || ko "guard: a verified exit saves its config as the last verified" "$(ls "$STUB/db")"
rm -rf "$STUB"
guard_setup; rm "$STUB/egress"
cat > "$hook" <<'HOOK'
#!/bin/bash
[[ $1 == 0 ]] || exit 0
echo PROBE_INTERVAL=6 >> "$STUB/conf"; echo 203.0.113.10 > "$STUB/egress"
# A pending exit check makes the next tick probe at once.
printf '%s:%s\n' 00000000000000000000000000000086 "$(id -u)" > "$STUB/run/check.take"
HOOK
gt 2 "$hook"
expect_eq "guard: a config replaced after the guard loaded it is not saved as verified" \
  "$(st egress_ok) $([[ -e $STUB/db/last-good.conf ]] && echo saved || echo none)" "1 none"
rm -rf "$STUB"

guard_setup
# Exercise an existing address-only config as the interfaces come and go.
sed -i '' '/^TUN_MASK=/d' "$STUB/conf"
sed -n '/^utun7:/,$p' "$F/ifconfig.txt" | sed 's/^utun7:/utun8:/' > "$STUB/second_utun"
cat > "$hook" <<'HOOK'
#!/bin/bash
case $1 in
  0) cat "$STUB/second_utun" >> "$STUB/ifconfig.txt" ;;
  1) grep -E '^(phase|reason|egress_ok|tun)=' "$STUB/run/state" > "$STUB/conflict"
     cp "$STUB/anchor" "$STUB/conflict_rules"
     cp "$STUB/second_utun" "$STUB/ifconfig.txt"
     rm "$STUB/egress" ;;
  2) grep -E '^(phase|egress_ok|tun)=' "$STUB/run/state" > "$STUB/recovery"
     echo 203.0.113.10 > "$STUB/egress"
     printf '%s:%s\n' 00000000000000000000000000000085 "$(id -u)" > "$STUB/run/check.take" ;;
esac
HOOK
# Feed the final tick a completed request scan so its probe is independent of
# how long the preceding ticks took.
gt 4 "$hook"
expect_eq "guard: a duplicate utun closes an already verified tunnel" \
  "$(paste -sd ' ' "$STUB/conflict")" "phase=block tun= egress_ok=0 reason=tun_ambiguous"
[[ -s $STUB/conflict_rules ]] && ! grep -Eq 'pass.*on utun' "$STUB/conflict_rules" \
  && ok "guard: conflict leaves no tunnel pass rule" || ko "guard: conflict leaves no tunnel pass rule"
expect_eq "guard: the remaining utun stays closed until it is verified" \
  "$(paste -sd ' ' "$STUB/recovery")" "phase=probe tun=utun8 egress_ok=0"
expect_eq "guard: recovery verifies and opens only the remaining utun" \
  "$(st phase) $(st tun) $(awk '{ for (i=1;i<=NF;i++) if ($i=="--interface") print $(i+1) }' "$STUB/probe_calls" | paste -sd ' ' -)" \
  "open utun8 if!utun7 if!utun8 if!utun8"
rm -rf "$STUB"

guard_setup
sed 's/^utun7:/utun8:/' "$F/ifconfig.txt" > "$STUB/probe_ifconfig"
sed -n '/^utun7:/,$p' "$F/ifconfig.txt" >> "$STUB/probe_ifconfig"
gt 1
expect_eq "guard: a matching probe cannot open the tunnel if a collision appears during the request" \
  "$(st phase) $(st reason) $(st egress_ok)" "block tun_ambiguous 0"
expect_eq "config: a conflict identifies no interface" \
  "$(TUNLOCK_CONF=$STUB/conf TUNLOCK_TEST_IFCONFIG=$STUB/ifconfig.txt $T config | grep '^TUN_\(IFACE\|CONFLICT\)=' | paste -sd ' ' -)" \
  "TUN_IFACE= TUN_CONFLICT=1"
rm -rf "$STUB"

guard_setup; : > "$STUB/netstat_slow"; gt 2
expect_eq "guard: survives netstat writing after awk has its line (#45)" "$(st phase) $(st egress_ok)" "open 1"
rm -rf "$STUB"

guard_setup; : > "$STUB/pfctl_slow"; gt 2
expect_eq "guard: a pfctl that writes after the match still reads as enabled with rules" \
  "$(st phase) $(st pf_enabled) [$(st error)]" "open 1 []"
rm -rf "$STUB"

guard_setup; : > "$STUB/pf_fail"; gt 2
expect_eq "guard: rejected pf load is never reported as a phase" \
  "$(st phase)|$(verdict)|$([[ -e $STUB/states.log ]] && echo reset || echo none)" "failed|unprotected|none"
grep -q 'pf rejected' <<< "$(st error)" && ok "guard: rejected pf load shows an error" || ko "guard: rejected pf load shows an error" "$(st error)"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\necho "phase=probe" > "$STUB/pf_fail"; rm -f "$STUB/ssh_up"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: rejected open -> probe falls back to the emergency block" \
  "$(verdict) | $(st phase) | $(grep -c 'label "tunlock-emergency"' "$STUB/anchor") $(grep -c 'to any no state' "$STUB/anchor")" \
  "unprotected | emergency | 1 0"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\n: > "$STUB/pf_fail"; rm -f "$STUB/ssh_up"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: pf refusing every load takes the untrusted utun down" \
  "$(verdict) | $(st phase) | $(cat "$STUB/down.log" 2>/dev/null) | $(st error | grep -c 'taken down: utun7')" "unprotected | failed | utun7 | 1"
grep -q 'block drop quick all' "$STUB/anchor" && ok "guard: the old set's final block still stops direct traffic" \
  || ko "guard: the old set's final block still stops direct traffic" "$(cat "$STUB/anchor")"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\n: > "$STUB/pf_fail"; sed -i "" s/utun7/utun8/ "$STUB/ifconfig.txt"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: a utun allowed by the loaded rules is taken down after a renumber" \
  "$(cat "$STUB/down.log" 2>/dev/null) | $(st tun)" "utun7 | utun8"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\n: > "$STUB/pf_fail"; touch "$STUB/ifconfig_fail"; rm -f "$STUB/ssh_up"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: a failed ifconfig down is reported, not claimed" \
  "$(st error | grep -c 'could NOT confirm taken down: utun7') $(st error | grep -c '; taken down:')" "1 0"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\nrm -f "$STUB/ssh_up"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: ssh down closes the tunnel until verified" "$(st phase) $(st egress_ok) $(verdict)" "probe 0 blocked"
rm -rf "$STUB"

# A verified exit that misses one check stays open and is asked again soon
guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && { rm -f "$STUB/egress"; sleep 6; }\nexit 0\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: one missed exit check keeps the verified tunnel open" \
  "$(st phase) $(st egress_ok) $(verdict) $(grep -c 'no answer (1 of 3): tunnel kept open' "$STUB/guard.log")" "open 1 protected 1"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && { rm -f "$STUB/egress"; sleep 6; }\n[[ $1 == 1 ]] && { echo 203.0.113.10 > "$STUB/egress"; sleep 3; }\nexit 0\n' > "$hook"; gt 3 "$hook"
expect_eq "guard: an exit that answers again after a miss stays open" \
  "$(st phase) $(st egress_ok) $(grep -c 'answers again after 1 missed' "$STUB/guard.log") $(grep -c 'tunnel closed' "$STUB/guard.log")" "open 1 1 0"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && { rm -f "$STUB/egress"; sleep 6; }\n[[ $1 -ge 1 ]] && sleep 3\nexit 0\n' > "$hook"; gt 4 "$hook"
expect_eq "guard: missed exit checks in a row close the tunnel" \
  "$(st phase) $(st egress_ok) $(verdict) $(grep -c 'egress check got no answer: tunnel closed' "$STUB/guard.log")" "probe 0 blocked 1"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && { echo 198.51.100.9 > "$STUB/egress"; sleep 6; }\nexit 0\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: another exit closes the tunnel at once" "$(st phase) $(st egress_ok) $(verdict)" "probe 0 blocked"
rm -rf "$STUB"

guard_setup; touch "$STUB/states_fail"; gt 2
expect_eq "guard: failed connection reset is an error" "$(verdict) | $(st error)" "unprotected | could not reset existing connections"
expect_eq "guard: no open phase while old connections were not reset" "$(st phase) $(st egress_ok)" "probe 0"
rm -rf "$STUB"

guard_setup; echo "192.168.0.0/24 192.168.1.1" > "$STUB/run/routes"; echo "utun6 10.20.0.1" > "$STUB/kernel_route"; gt 1
expect_eq "routes: a recorded route that moved to the tunnel is restored" \
  "$(cat "$STUB/kernel_route") | $(grep -c '^add 192.168.0.0/24 192.168.1.1' "$STUB/route.log")" "en0 192.168.1.1 | 1"
grep -q 'on en0 inet from any to 192.168.0.0/24' "$STUB/anchor" \
  && ok "routes: exception rule is bound to the physical interface" || ko "routes: exception rule is bound to the physical interface" "$(cat "$STUB/anchor")"
rm -rf "$STUB"

guard_setup; sed -i '' '/^BYPASS_NETS/d' "$STUB/conf"; echo 'BYPASS_DNS="corp.example=172.16.5.2"' >> "$STUB/conf"
echo "utun6 10.20.0.1" > "$STUB/kernel_route"; gt 1
expect_eq "routes: a DNS server outside the exception networks gets a host route" \
  "$(grep -c '^add 172.16.5.2 192.168.1.1' "$STUB/route.log")" "1"
rm -rf "$STUB"

guard_setup; printf '#!/bin/bash\n: > "$STUB/pf_fail"; touch "$STUB/ifconfig_fail" "$STUB/ifconfig_read_fail"; rm -f "$STUB/ssh_up"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: an unreadable interface is never reported as taken down" \
  "$(st error | grep -c 'could NOT confirm taken down: utun7') $(st error | grep -c '; taken down:')" "1 0"
rm -rf "$STUB"

guard_setup; echo AI_NETS=none >> "$STUB/conf"; printf '#!/bin/bash\necho direct > "$STUB/db/mode"; touch "$STUB/flush_fail"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: direct mode with rules stuck in pf is a failed switch, not direct" \
  "$(verdict) | $(st error) | $([[ -e $STUB/release.log ]] && echo released || echo kept)" \
  "error | pf did not remove the tunlock rules | kept"
rm -rf "$STUB"

guard_setup; echo AI_NETS=none >> "$STUB/conf"; printf '#!/bin/bash\necho direct > "$STUB/db/mode"; touch "$STUB/read_fail"\n' > "$hook"; gt 2 "$hook"
expect_eq "guard: direct mode when pf does not answer is a failed switch" "$(verdict) | $(st error)" \
  "error | pf did not answer; tunlock rules may still be loaded"
rm -rf "$STUB"

# Direct mode: everything goes directly, except the AI networks (#35)
guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && echo direct > "$STUB/db/mode"\nexit 0\n' > "$hook"; gt 3 "$hook"
expect_eq "direct: only the AI networks stay closed, on every interface" \
  "$(verdict) | $(grep -vc '^$' "$STUB/anchor") | $(grep -c 'quick inet from any to 160.79.104.0/21 label' "$STUB/anchor") $(grep -c 'quick inet6 from any to 2607:6bc0::/32 label' "$STUB/anchor") | $(grep -c 'block drop quick all' "$STUB/anchor")" \
  "direct | 2 | 1 1 | 0"
expect_eq "direct: the state says the AI networks are closed" "$(st ai_closed) | $(st ai_nets) | $(st reason) | [$(st warning)]" \
  "1 | 160.79.104.0/21 2607:6bc0::/32 | off | []"
expect_eq "direct: open connections to the AI networks are dropped, the rest kept" \
  "$(paste -sd'|' "$STUB/kill.log")" "kill 0.0.0.0/0 160.79.104.0/21|kill ::/0 2607:6bc0::/32"
expect_eq "direct: pf stays enabled with tunlock's reference" "$([[ -e $STUB/enabled ]] && echo on) $([[ -e $STUB/release.log ]] && echo released || echo kept)" "on kept"
out=$(TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T status 2>&1)
grep -q 'except AI services (Claude): closed' <<< "$out" && grep -q '^Closed   160.79.104.0/21 2607:6bc0::/32' <<< "$out" \
  && ok "direct: status says Claude stays closed" || ko "direct: status says Claude stays closed" "$out"
expect_eq "direct: two ticks in direct mode load the rules once" "$(grep -c 'only the AI networks stay closed' "$STUB/guard.log")" "1"
echo protected > "$STUB/db/mode"; gt 2
expect_eq "direct -> protected: the tunnel rules replace the direct ones" "$(verdict) $(st ai_closed) $(tail -1 "$STUB/anchor" | cut -c1-20)" "protected 1 block drop quick all"
rm -rf "$STUB"
guard_setup; echo direct > "$STUB/db/mode"; : > "$STUB/pf_fail"; gt 2
expect_eq "direct: a rejected AI block is a warning, the switch to direct still holds" \
  "$(verdict) | $(st ai_closed) | $(st warning | cut -c1-41) | [$(st error)]" "direct | 0 | AI networks NOT closed outside the tunnel | []"
rm -rf "$STUB"
guard_setup; echo direct > "$STUB/db/mode"; printf 'pass out quick all\nanchor "com.apple/*" all\n' > "$STUB/root_rules"; gt 2
expect_eq "direct: a rule deciding before tunlock means the AI networks are not closed" \
  "$(verdict) | $(st ai_closed) | $(st warning)" "direct | 0 | AI networks NOT closed outside the tunnel: other pf rules decide before tunlock (tunlock conflicts)"
rm -rf "$STUB"
guard_setup; echo AI_NETS=none >> "$STUB/conf"; echo direct > "$STUB/db/mode"; gt 2
expect_eq "direct: AI_NETS=none keeps the old direct mode, nothing loaded" \
  "$(verdict) | $(st ai_closed) | [$(st ai_nets)] | [$(cat "$STUB/anchor" 2>/dev/null)]" "direct | 0 | [] | []"
rm -rf "$STUB"
bad_conf "an AI network that is not a network" "AI_NETS=claude.ai"
expect_eq "AI_NETS takes custom IPv4 and IPv6 networks" \
  "$(tmpa=$(mktemp); cat "$F/good.conf" > "$tmpa"; echo 'AI_NETS="198.51.100.0/24 2001:db8::/32"' >> "$tmpa"; TUNLOCK_CONF=$tmpa $T render-rules direct | grep -c label; rm -f "$tmpa")" "2"

# pf conflicts: rules that decide before tunlock make "protected" untrue
guard_setup; printf 'scrub-anchor "com.apple/*" all fragment reassemble\npass out quick all\nanchor "com.apple/*" all\n' > "$STUB/root_rules"; gt 2
expect_eq "conflict: a quick rule before our anchor is not protected" \
  "$(verdict) | $(st pf_conflict)" "unprotected | rule evaluated first: pass out quick all"
rm -rf "$STUB"
guard_setup; printf 'anchor "other_lock" quick all\nanchor "com.apple/*" all\n' > "$STUB/root_rules"
echo 'pass out quick on utun3 all' > "$STUB/anchor-other_lock"; gt 2
expect_eq "conflict: another kill switch's anchor evaluated first" "$(verdict) | $(st pf_conflict)" \
  "unprotected | anchor \"other_lock\" is evaluated first"
rm -rf "$STUB"
guard_setup; printf '  com.apple/000.aaa\n  com.apple/000.tunlock\n  com.apple/250.ApplicationFirewall\n' > "$STUB/children-com.apple"
echo 'pass out quick all' > "$STUB/anchor-com.apple_000.aaa"; echo 'pass in quick all' > "$STUB/anchor-com.apple_250.ApplicationFirewall"; gt 2
expect_eq "conflict: only a sibling sorting before ours counts" "$(verdict) | $(st pf_conflict)" \
  "unprotected | anchor com.apple/000.aaa sorts before ours"
rm -rf "$STUB"
conflict_case() { # label, root rules, then pairs of stub file name and contents (\n escapes)
  local root=$2; shift 2
  guard_setup; printf '%b' "$root" > "$STUB/root_rules"
  while (( $# )); do printf '%b' "$2" > "$STUB/$1"; shift 2; done
  gt 2
}
conflict_case x 'anchor "grp/*" quick all\nanchor "com.apple/*" all\n' children-grp '  grp/a\n' anchor-grp_a 'pass out all\n'
expect_eq "conflict: quick on a group call, non-quick rule inside" "$(verdict) | $(st pf_conflict)" \
  "unprotected | anchor grp/a (via \"grp/*\") is evaluated first"; rm -rf "$STUB"
conflict_case x 'anchor "solo" quick all\nanchor "com.apple/*" all\n' anchor-solo 'pass out all\n'
expect_eq "conflict: quick on an anchor call, non-quick rule inside" "$(verdict)" "unprotected"; rm -rf "$STUB"
conflict_case x 'anchor "empty" quick all\nanchor "com.apple/*" all\n'
expect_eq "conflict: an empty quick anchor decides nothing" "$(verdict) | $(st pf_conflict)" "protected | "; rm -rf "$STUB"
conflict_case x 'anchor "outer" all\nanchor "com.apple/*" all\n' anchor-outer 'anchor "inner" quick all\n' anchor-inner 'pass out all\n'
expect_eq "conflict: a nested quick anchor" "$(verdict) | $(st pf_conflict)" "unprotected | anchor \"outer\" is evaluated first"; rm -rf "$STUB"
conflict_case x 'anchor "outer" all\nanchor "com.apple/*" all\n' anchor-outer 'pass out all\n'
expect_eq "conflict: non-quick rules before ours are overridden, no conflict" "$(verdict)" "protected"; rm -rf "$STUB"
conflict_case x 'anchor "grp/*" quick all\nanchor "com.apple/*" all\n' children-grp '  grp/a\n' anchor-grp_a 'pass out all\n' anchors_fail ''
expect_eq "conflict: an unreadable group listing is a conflict, not an empty group" \
  "$(verdict) | $(st pf_conflict | grep -c 'cannot list the anchors under "grp/\*"')" "unprotected | 1"; rm -rf "$STUB"
conflict_case x 'anchor "com.apple/*" all\n' anchors_fail ''
expect_eq "conflict: unreadable siblings of our anchor are a conflict" "$(verdict) | $(st pf_conflict)" \
  "unprotected | cannot list the anchors under \"com.apple\""; rm -rf "$STUB"
conflict_case x 'anchor "com.apple/*" quick all\n' children-com.apple '  com.apple/000.aaa\n  com.apple/000.tunlock\n' anchor-com.apple_000.aaa 'pass out all\n'
expect_eq "conflict: quick on com.apple/* makes an earlier sibling decide" "$(verdict) | $(st pf_conflict)" \
  "unprotected | anchor com.apple/000.aaa sorts before ours"; rm -rf "$STUB"

guard_setup; printf 'scrub-anchor "com.apple/*" all fragment reassemble\nanchor "com.apple/*" all\n' > "$STUB/root_rules"; gt 2
expect_eq "conflict: stock macOS layout has none" "$(verdict) | $(st pf_conflict)" "protected | "
rm -rf "$STUB"

# Before sleep: the tunnel closes and the helper is told; no reopening until wake
guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && touch "$STUB/run/sleep-request"\nexit 0\n' > "$hook"; chmod +x "$hook"; gt 3 "$hook"
expect_eq "sleep: the tunnel closes before the Mac sleeps and the helper is told" \
  "$(st phase) $(st egress_ok) $(cat "$STUB/run/sleep-ack")" "probe 0 probe"
rm -f "$STUB/run/sleep-request" "$STUB/run/sleep-ack"; gt 2
expect_eq "sleep: after wake it reopens only after a fresh check" "$(st phase) $(st egress_ok)" "open 1"
rm -rf "$STUB"

# A sleep request during a slow exit check is answered within the helper's 5 s
guard_setup; echo 6 > "$STUB/probe_delay"
start=$SECONDS; gt 3 & gp=$!
for _ in $(seq 50); do [[ -e $STUB/probing ]] && break; sleep 0.1; done
touch "$STUB/run/sleep-request"; pkill -USR1 -P "$gp"
wait "$gp"
expect_eq "sleep: a request during a slow exit check gets the ack in time" \
  "$(cat "$STUB/run/sleep-ack" 2>/dev/null) $((SECONDS - start < 5)) $(st egress_ok)" "probe 1 0"
rm -rf "$STUB"

# Sleep and wake in one guard: each step is logged once, with the confirmed phase and the time since wake
guard_setup
printf '#!/bin/bash\n[[ $1 == 0 ]] && touch "$STUB/run/sleep-request"\n[[ $1 == 2 ]] && { rm -f "$STUB/run/sleep-request" "$STUB/run/sleep-ack"; touch "$STUB/run/woke"; sleep 3; }\nexit 0\n' > "$hook"
gt 4 "$hook"
expect_eq "sleep log: request, confirmed phase, wake, exit check and reopening" \
  "$(grep -cE 'sleep requested: closing the tunnel \(last confirmed: phase open, exit check ok\)' "$STUB/guard.log") \
$(grep -c 'sleep: pf phase probe confirmed' "$STUB/guard.log") $(grep -c 'woke: checking the exit' "$STUB/guard.log") \
$(grep -cE 'egress verified: .*\(probe took [0-9]+s\), [0-9]+s after wake' "$STUB/guard.log") $(grep -cE 'tunnel reopened [0-9]+s after wake' "$STUB/guard.log") \
$(grep -c 'without a sleep request seen' "$STUB/guard.log") $([[ -e $STUB/run/woke ]] && echo mark || echo no-mark)" \
  "1 1 1 1 1 0 no-mark"
rm -rf "$STUB"

# A sleep can start after the guard has already sampled the time for this tick.
guard_setup
wake_stubs=$(mktemp -d); cp "$STUBS"/* "$wake_stubs/"
mv "$wake_stubs/netstat" "$wake_stubs/netstat-original"
cat > "$wake_stubs/netstat" <<'STUB'
#!/bin/bash
if [[ -e $STUB/wake-during-tick ]]; then
  echo "$(($(cat "$STUB/clock") + 120))" > "$STUB/clock"
  rm -f "$STUB/wake-during-tick" "$STUB/run/sleep-request" "$STUB/run/sleep-ack"
fi
exec "${0%/*}/netstat-original" "$@"
STUB
cat > "$wake_stubs/date" <<'STUB'
#!/bin/bash
if [[ $1 == +%s ]]; then cat "$STUB/clock"; else exec /bin/date "$@"; fi
STUB
chmod +x "$wake_stubs/netstat" "$wake_stubs/date"
date +%s > "$STUB/clock"
cat > "$hook" <<'STUB'
#!/bin/bash
[[ $1 == 0 ]] && touch "$STUB/run/sleep-request"
if [[ $1 == 1 ]]; then
  echo "$(($(cat "$STUB/clock") + 3))" > "$STUB/clock"
  touch "$STUB/wake-during-tick"
fi
STUB
STUBS=$wake_stubs gt 4 "$hook"
expect_eq "sleep log: wake during a tick uses the fresh time and reopens once" \
  "$(st phase) $(grep -c 'tunnel reopened 0s after wake' "$STUB/guard.log") $(grep -c 'tunnel reopened' "$STUB/guard.log") $(grep -c 'guard tick gap:' "$STUB/guard.log")" \
  "open 1 1 0"
rm -rf "$STUB" "$wake_stubs"

# The exit is silent after wake: logged once, though it was not verified before
guard_setup
printf '#!/bin/bash\n[[ $1 == 0 ]] && touch "$STUB/run/sleep-request"\n[[ $1 == 2 ]] && { rm -f "$STUB/run/sleep-request" "$STUB/egress"; sleep 3; }\n[[ $1 == 3 ]] && sleep 3\nexit 0\n' > "$hook"
gt 5 "$hook"
expect_eq "sleep log: no answer after wake is logged once" \
  "$(st phase) $(grep -cE 'egress check got no answer: .*[0-9]+s after wake' "$STUB/guard.log")" "probe 1"
rm -rf "$STUB"

guard_setup
printf '#!/bin/bash\n[[ $1 == 0 ]] && touch "$STUB/run/sleep-request"\n[[ $1 == 2 ]] && { rm -f "$STUB/run/sleep-request" "$STUB/run/sleep-ack"; echo 192.0.2.55 > "$STUB/egress"; sleep 3; }\nexit 0\n' > "$hook"
gt 4 "$hook"
expect_eq "sleep log: a mismatched exit is recorded and does not reopen the tunnel" \
  "$(st phase) $(grep -cE 'egress MISMATCH: got 192\.0\.2\.55 \(NL\),.*\(probe took [0-9]+s\), [0-9]+s after wake' "$STUB/guard.log") $(grep -c 'tunnel reopened' "$STUB/guard.log")" \
  "probe 1 0"
rm -rf "$STUB"

# pf rejects the sleep phase: no ack for the helper, the log tells requested from last confirmed
guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && { touch "$STUB/run/sleep-request"; : > "$STUB/pf_fail"; }\nexit 0\n' > "$hook"; gt 2 "$hook"
expect_eq "sleep log: an unconfirmed phase is not acked and names both phases" \
  "$([[ -e $STUB/run/sleep-ack ]] && echo ack || echo no-ack) $(grep -c 'FAILED to apply phase probe (last confirmed: open, exit check pending)' "$STUB/guard.log")" \
  "no-ack 1"
rm -rf "$STUB"

# The phase can be loaded while publishing the acknowledgement fails.
guard_setup
printf '#!/bin/bash\n[[ $1 == 0 ]] && { touch "$STUB/run/sleep-request"; mkdir "$STUB/run/sleep-ack.tmp"; }\nexit 0\n' > "$hook"
gt 2 "$hook"
expect_eq "sleep log: acknowledgement write failure is reported without a success message" \
  "$(st phase) $([[ -e $STUB/run/sleep-ack ]] && echo ack || echo no-ack) $(grep -c 'could not publish acknowledgement' "$STUB/guard.log") $(grep -c 'acknowledgement published' "$STUB/guard.log")" \
  "probe no-ack 1 0"
rm -rf "$STUB"

# A wake the guard never saw a sleep request for still closes the tunnel until a fresh exit check.
# The sleep is long: the tick gap fires too, and the log still names the phase loaded through sleep.
guard_setup
clock_stubs=$(mktemp -d); cp "$STUBS"/* "$clock_stubs/"
printf '#!/bin/bash\nif [[ $1 == +%%s ]]; then cat "$STUB/clock"; else exec /bin/date "$@"; fi\n' > "$clock_stubs/date"; chmod +x "$clock_stubs/date"
date +%s > "$STUB/clock"
printf '#!/bin/bash\n[[ $1 == 0 ]] && { echo $(($(cat "$STUB/clock") + 120)) > "$STUB/clock"; touch "$STUB/run/woke"; rm -f "$STUB/egress"; }\nexit 0\n' > "$hook"
STUBS=$clock_stubs gt 2 "$hook"
expect_eq "sleep: an unseen sleep closes the tunnel on wake until the exit is checked" \
  "$(st phase) $(st egress_ok) $(grep -c 'woke without a sleep request seen: closing the tunnel (phase loaded through sleep: open)' "$STUB/guard.log") $(grep -c 'guard tick gap:' "$STUB/guard.log") $([[ -e $STUB/run/woke ]] && echo mark || echo no-mark)" \
  "probe 0 1 1 no-mark"
rm -rf "$STUB" "$clock_stubs"

# Another Wi-Fi on the same en0: the exit is checked at once, and the log names the IP it changed from.
guard_setup
clock_stubs=$(mktemp -d); cp "$STUBS"/* "$clock_stubs/"
printf '#!/bin/bash\nif [[ $1 == +%%s ]]; then cat "$STUB/clock"; else exec /bin/date "$@"; fi\n' > "$clock_stubs/date"; chmod +x "$clock_stubs/date"
date +%s > "$STUB/clock"
cat > "$hook" <<'EOF'
#!/bin/bash
case $1 in
  0)
    echo "$(($(cat "$STUB/clock") + 1))" > "$STUB/clock"
    echo 192.168.50.1 > "$STUB/gateway"
    echo 192.0.2.55 > "$STUB/egress"
    ;;
  1)
    echo "$(($(cat "$STUB/clock") + 3))" > "$STUB/clock"
    echo 203.0.113.10 > "$STUB/egress"
    ;;
esac
EOF
STUBS=$clock_stubs gt 3 "$hook"
expect_eq "network: a gateway change re-checks the exit even one second after the previous probe" \
  "$(grep -c 'network: en0 via 192.168.1.1 -> en0 via 192.168.50.1, re-verifying egress' "$STUB/guard.log") \
$(grep -c 'network:' "$STUB/guard.log") $(grep -cE 'egress MISMATCH: got 192\.0\.2\.55 \(NL\), expected .*, previously 203\.0\.113\.10; tunnel closed' "$STUB/guard.log") \
$(grep -c 'egress verified: 203.0.113.10 (NL) via utun7, previously 192.0.2.55' "$STUB/guard.log") $(st phase) $(st egress_ok)" \
  "1 1 1 1 open 1"
expect_eq "network: PF confirms the probe phase before the new exit check returns" \
  "$(awk '/network: / { changed=1 } changed && /pf: phase probe/ { closed=1 } /egress MISMATCH/ { print closed+0; exit }' "$STUB/guard.log")" "1"
rm -rf "$STUB"
# A verified exit that moves is logged once, with the AI clients running then (#73).
exit_change_ticks() { # extra-conf ps(ok|fail) ip-after-tick-0; the country turns DE after tick 2
  local stubs
  guard_setup
  printf '%s\n' "$1" >> "$STUB/conf"
  echo "$3" > "$STUB/next_egress"
  stubs=$(mktemp -d); cp "$STUBS"/* "$stubs/"
  printf '#!/bin/bash\nif [[ $1 == +%%s ]]; then cat "$STUB/clock"; else exec /bin/date "$@"; fi\n' > "$stubs/date"; chmod +x "$stubs/date"
  [[ $2 == ok ]] || { printf '#!/bin/bash\nexit 1\n' > "$stubs/ps"; chmod +x "$stubs/ps"; }
  date +%s > "$STUB/clock"
  cat > "$hook" <<'EOF2'
#!/bin/bash
echo "$(($(cat "$STUB/clock") + 6))" > "$STUB/clock"
case $1 in
  0) cp "$STUB/next_egress" "$STUB/egress" ;;
  2) echo DE > "$STUB/egress_country" ;;
esac
EOF2
  TUNLOCK_AI_APPS=bash STUBS=$stubs gt 4 "$hook"
  rm -rf "$stubs"
}
exit_change_ticks $'EXPECTED_EGRESS=any\nEXPECTED_COUNTRY=NL' ok 203.0.113.11
expect_eq "exit change: a new IP is logged once with the running AI clients, a foreign country is not a change" \
  "$(grep -c 'exit changed:' "$STUB/guard.log") $(grep -c 'exit changed: 203.0.113.10 (NL) -> 203.0.113.11 (NL); AI clients running: bash$' "$STUB/guard.log")" "1 1"
rm -rf "$STUB"
exit_change_ticks '' fail 203.0.113.10
expect_eq "exit change: a new country is logged once, an unreadable process list as unknown" \
  "$(grep -c 'exit changed:' "$STUB/guard.log") $(grep -c 'exit changed: 203.0.113.10 (NL) -> 203.0.113.10 (DE); AI clients running: unknown$' "$STUB/guard.log")" "1 1"
rm -rf "$STUB"

guard_setup
printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8388\nTUN_ADDR=10.20.0.1\n' > "$STUB/conf"
date +%s > "$STUB/clock"
cat > "$hook" <<'EOF'
#!/bin/bash
if [[ $1 == 0 ]]; then
  echo "$(($(cat "$STUB/clock") + 1))" > "$STUB/clock"
  echo en1 > "$STUB/physical_iface"
  rm -f "$STUB/egress"
fi
EOF
echo 198.51.100.20 > "$STUB/egress"
STUBS=$clock_stubs gt 2 "$hook"
expect_eq "network: an interface change closes a verified proxy tunnel even when the new probe times out" \
  "$(st phase) $(st egress_check) $(grep -c 'network: en0 via 192.168.1.1 -> en1 via 192.168.1.1' "$STUB/guard.log") $(grep -c 'egress check got no answer: tunnel closed' "$STUB/guard.log")" \
  "probe no_answer 1 1"
rm -rf "$STUB" "$clock_stubs"

# Block reasons: one code from the guard, the same order as the verdict
reason() { TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T status --porcelain | awk -F= '$1 == "reason" { print $2 }'; }
human() { TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T status 2>&1 || true; }
reason_case() { # label, expected "verdict reason egress_check", setup commands (eval'd), ticks
  guard_setup; eval "$3"; gt "${4:-2}"
  expect_eq "reason: $1" "$(verdict) $(reason) $(st egress_check)" "$2"
  expect_eq "reason: $1 (porcelain has one reason line)" "$(TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T status --porcelain | grep -c '^reason=')" "1"
}
reason_case "verified exit" "protected ok ok" ":"; rm -rf "$STUB"
reason_case "no TUN interface" "blocked no_tun pending" "sed -i '' 's/^utun7:/utunX:/' \"\$STUB/ifconfig.txt\""
grep -q 'no TUN interface; turn on your TUN app' <<< "$(human)" && ok "reason: status says what to do without TUN" \
  || ko "reason: status says what to do without TUN" "$(human)"; rm -rf "$STUB"
reason_case "SSH forward down" "blocked ssh_down pending" "rm -f \"\$STUB/ssh_up\""; rm -rf "$STUB"
reason_case "unexpected exit" "blocked exit_mismatch mismatch" "echo 198.51.100.9 > \"\$STUB/egress\""
grep -q 'Egress   198.51.100.9 (NOT expected' <<< "$(human)" && ok "reason: an unexpected exit is shown as such" \
  || ko "reason: an unexpected exit is shown as such" "$(human)"; rm -rf "$STUB"
reason_case "exit check without an answer" "blocked exit_no_answer no_answer" "rm -f \"\$STUB/egress\""
grep -q 'Egress   no answer through the tunnel' <<< "$(human)" && ok "reason: no answer is not called a wrong exit" \
  || ko "reason: no answer is not called a wrong exit" "$(human)"; rm -rf "$STUB"
# Built-in sing-box behind a SOCKS5 proxy that refuses the login or password
sbx_auth='sed -i "" "/^SSH_FORWARD=/d" "$STUB/conf"; printf "SSH_FORWARD=\"-D 1080\"\nTUN_ENGINE=sing-box\n" >> "$STUB/conf"; rm -f "$STUB/egress"'
reason_case "rejection logged before this probe is not this one" "blocked exit_no_answer no_answer" \
  "$sbx_auth; echo 'old: socks5: incorrect user name or password' > \"\$STUB/tun.log\""; rm -rf "$STUB"
reason_case "SOCKS5 proxy rejects the credentials" "blocked proxy_auth no_answer" "$sbx_auth; touch \"\$STUB/auth_reject\""
grep -q 'proxy rejected the login or password' <<< "$(human)" && ok "reason: status names the rejected credentials" \
  || ko "reason: status names the rejected credentials" "$(human)"
grep -q 'incorrect user name' "$STUB/run/state" && ko "reason: the log line stays out of the state" "$(cat "$STUB/run/state")" \
  || ok "reason: the log line stays out of the state"; rm -rf "$STUB"
reason_case "HTTP proxy rejects the credentials (407)" "blocked proxy_auth no_answer" "$sbx_auth; touch \"\$STUB/http_auth_reject\""
grep -q 'proxy rejected the login or password' <<< "$(human)" && ok "reason: HTTP 407 is reported as proxy_auth" \
  || ko "reason: HTTP 407 is reported as proxy_auth" "$(human)"; rm -rf "$STUB"
guard_setup; eval "$sbx_auth"; touch "$STUB/auth_reject"
printf '#!/bin/bash\n[[ $1 == 0 ]] && { rm -f "$STUB/auth_reject"; echo 203.0.113.10 > "$STUB/egress"; sleep 3; }\nexit 0\n' > "$hook"; gt 2 "$hook"
expect_eq "reason: fixed credentials reach a verified exit" "$(grep -c 'rejected the login' "$STUB/guard.log") $(verdict) $(reason)" "1 protected ok"; rm -rf "$STUB"
reason_case "rejected pf load" "unprotected pf_error pending" ": > \"\$STUB/pf_fail\""; rm -rf "$STUB"
reason_case "pf conflict" "unprotected pf_conflict ok" "printf 'pass out quick all\nanchor \"com.apple/*\" all\n' > \"\$STUB/root_rules\""; rm -rf "$STUB"
reason_case "direct mode" "direct off pending" "echo direct > \"\$STUB/db/mode\""
human | grep '^Reason' >/dev/null && ko "reason: direct mode has no Reason line" "$(human)" || ok "reason: direct mode has no Reason line"; rm -rf "$STUB"
guard_setup; printf '#!/bin/bash\n[[ $1 == 0 ]] && touch "$STUB/run/sleep-request"\nexit 0\n' > "$hook"; chmod +x "$hook"; gt 3 "$hook"
expect_eq "reason: going to sleep" "$(verdict) $(reason)" "blocked sleep"; rm -rf "$STUB"
# Proxy: the TCP port check and the exit check are separate results
reason_case "proxy port open, exit not ours" "blocked exit_mismatch mismatch" \
  "printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8080\nEXPECTED_EGRESS=203.0.113.10\nTUN_ADDR=10.20.0.1\nTUN_MASK=0xfffffffc\n' > \"\$STUB/conf\"; echo 198.51.100.9 > \"\$STUB/egress\""
out=$(human)
grep -q '^Proxy    TCP port open  198.51.100.20:8080' <<< "$out" && grep -q '^Reason   exit_mismatch' <<< "$out" \
  && ok "reason: an open proxy port and an unverified exit are both shown" || ko "reason: an open proxy port and an unverified exit are both shown" "$out"
rm -rf "$STUB"
reason_case "proxy port closed" "blocked entry_down no_answer" \
  "printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8080\nTUN_ADDR=10.20.0.1\nTUN_MASK=0xfffffffc\n' > \"\$STUB/conf\"; touch \"\$STUB/entry_down\"; rm -f \"\$STUB/egress\""
grep -q '^Proxy    TCP port closed' <<< "$(human)" && ok "reason: a closed proxy port is shown" || ko "reason: a closed proxy port is shown" "$(human)"
rm -rf "$STUB"
# Cascade: a wrong exit seen through a working SSH outranks a failed entry probe
reason_case "cascade: wrong exit with the entry probe failing" "blocked exit_mismatch mismatch" \
  "cat \"\$F/cascade.extra\" >> \"\$STUB/conf\"; touch \"\$STUB/entry_down\"; echo 198.51.100.9 > \"\$STUB/egress\""
grep -q '^Entry    TCP port closed' <<< "$(human)" && ok "reason: the failed entry probe stays visible" || ko "reason: the failed entry probe stays visible" "$(human)"
rm -rf "$STUB"
reason_case "cascade: entry down, exit not answering" "blocked entry_down no_answer" \
  "cat \"\$F/cascade.extra\" >> \"\$STUB/conf\"; touch \"\$STUB/entry_down\"; rm -f \"\$STUB/egress\""
rm -rf "$STUB"
# Old or missing state: say so, never repeat the old reason
guard_setup; gt 2; sed -i '' "s/^updated=.*/updated=$(( $(date +%s) - 60 ))/" "$STUB/run/state"
expect_eq "reason: stale state is stale, not the old reason" "$(verdict) $(reason)" "unknown stale"; rm -rf "$STUB"
guard_setup
expect_eq "reason: no state at all" "$(reason)" "no_state"; rm -rf "$STUB"
guard_setup; gt 2; sed -i '' '/^reason=/d' "$STUB/run/state"
expect_eq "reason: a guard that writes no reason gives unknown, not a guess" "$(reason)" "unknown"; rm -rf "$STUB"

# tunlock run: the command starts only after a fresh check for this request
printf '#!/bin/bash\nprintf "%%s|" "$@"; exit 7\n' > "$hook.prog"; chmod +x "$hook.prog"
# run_case setup -- run args...: the guard ticks until the client is done,
# like the real one. Leaves $STUB/run.rc and $STUB/run.out; the client reads
# $RUN_CONF if set (a config edited after the guard started).
run_case() {
  local setup=$1; shift 2
  guard_setup; gt 1; eval "$setup"
  ( TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=${RUN_CONF:-$STUB/conf} TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
      $T run "$@" > "$STUB/run.out" 2>&1; echo $? > "$STUB/run.rc" ) &
  local i
  for (( i = 0; i < 40; i++ )); do
    [[ -e $STUB/run.rc ]] && break
    gt 1; sleep 0.2
  done
  wait
}
rr() { echo "$(cat "$STUB/run.rc") $(grep -c "$1" "$STUB/run.out")"; }
run_case : -- --timeout 5 -- "$hook.prog" "a b" '$x' ''
expect_eq "run: a verified exit starts the command with its arguments and status" \
  "$(cat "$STUB/run.rc") $(tail -1 "$STUB/run.out")" '7 a b|$x||'
expect_eq "run: says which exit was verified" "$(grep -c 'exit 203.0.113.10 verified' "$STUB/run.out")" "1"; rm -rf "$STUB"
run_case : -- --quiet --timeout 5 -- "$hook.prog" q
expect_eq "run: --quiet prints only the command's output" "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "7 q|"; rm -rf "$STUB"
LANG=C LC_ALL=C TZ=UTC run_case : -- --timeout 5 --locale POSIX --timezone Europe/Amsterdam -- \
  /bin/bash -c 'printf "%s|%s|%s\n" "$LANG" "$LC_ALL" "$TZ"'
expect_eq "run: manual regional settings reach the command after verification" \
  "$(cat "$STUB/run.rc") $(tail -1 "$STUB/run.out")" "0 POSIX|POSIX|Europe/Amsterdam"
expect_eq "run: reports the country and the source of both settings" \
  "$(grep -c 'country NL' "$STUB/run.out") $(grep -cF 'LANG=POSIX LC_ALL=POSIX (--locale), TZ=Europe/Amsterdam (--timezone)' "$STUB/run.out")" "1 1"
rm -rf "$STUB"
LANG=C LC_ALL=C TZ=UTC run_case : -- --timeout 5 --timezone Europe/Amsterdam -- \
  /bin/bash -c 'printf "%s|%s|%s\n" "$LANG" "$LC_ALL" "$TZ"'
expect_eq "run: timezone override preserves the inherited locale" \
  "$(cat "$STUB/run.rc") $(tail -1 "$STUB/run.out")" "0 C|C|Europe/Amsterdam"
expect_eq "run: reports inherited locale" "$(grep -cF 'LANG=C LC_ALL=C (inherited)' "$STUB/run.out")" "1"
rm -rf "$STUB"
run_region_case() {
  LANG=C LC_ALL=C TZ=UTC run_case "$1" -- --timeout 5 "${@:2}" -- \
    /bin/bash -c 'printf "%s|%s|%s\n" "$LANG" "$LC_ALL" "$TZ"'
}
run_region_case 'echo RUN_BY_COUNTRY=yes >> "$STUB/conf"'
expect_eq "run: a single-zone country suggests a locale and applies the zone" \
  "$(cat "$STUB/run.rc") $(tail -1 "$STUB/run.out")" "0 C|C|Europe/Amsterdam"
expect_eq "run: explains how to confirm the suggested locale" \
  "$(grep -cF 'select for NL in RUN_COUNTRY_LOCALES: nl_NL.UTF-8' "$STUB/run.out")" "1"
rm -rf "$STUB"
run_region_case 'echo CA > "$STUB/egress_country"; echo RUN_BY_COUNTRY=yes >> "$STUB/conf"'
expect_eq "run: the fresh CA answer replaces the previous NL country" \
  "$(cat "$STUB/run.rc") $(grep -cF 'country CA' "$STUB/run.out") $(tail -1 "$STUB/run.out")" "0 1 C|C|UTC"
expect_eq "run: offers options for a multilingual country with multiple time zones" \
  "$(grep -cF 'en_CA.UTF-8' "$STUB/run.out") $(grep -cF 'fr_CA.UTF-8' "$STUB/run.out") $(grep -cF 'select for CA in RUN_COUNTRY_TIMEZONES:' "$STUB/run.out")" "1 1 1"
rm -rf "$STUB"
run_region_case 'echo CA > "$STUB/egress_country"; printf "%s\n" RUN_BY_COUNTRY=yes "RUN_COUNTRY_LOCALES=\"NL=nl_NL.UTF-8 CA=fr_CA.UTF-8\"" "RUN_COUNTRY_TIMEZONES=CA=America/Toronto" >> "$STUB/conf"' --quiet
expect_eq "run: uses saved choices for the fresh exit country" \
  "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "0 fr_CA.UTF-8|fr_CA.UTF-8|America/Toronto"
rm -rf "$STUB"
run_region_case 'printf "%s\n" RUN_BY_COUNTRY=yes RUN_LOCALE=POSIX RUN_TIMEZONE=America/New_York >> "$STUB/conf"' --timezone UTC
expect_eq "run: the flag overrides the profile and the profile overrides the country" \
  "$(cat "$STUB/run.rc") $(grep -cF 'LANG=POSIX LC_ALL=POSIX (profile), TZ=UTC (--timezone)' "$STUB/run.out") $(tail -1 "$STUB/run.out")" "0 1 POSIX|POSIX|UTC"
rm -rf "$STUB"
run_region_case 'printf "%s\n" RUN_BY_COUNTRY=yes RUN_LOCALE_MODE=system RUN_LOCALE=POSIX RUN_TIMEZONE_MODE=country RUN_TIMEZONE=America/New_York >> "$STUB/conf"' --quiet
expect_eq "run: system locale and country zone independently override legacy settings" \
  "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "0 C|C|Europe/Amsterdam"
rm -rf "$STUB"
run_region_case 'echo CA > "$STUB/egress_country"; printf "%s\n" RUN_LOCALE_MODE=country RUN_TIMEZONE_MODE=manual RUN_TIMEZONE=UTC "RUN_COUNTRY_LOCALES=\"NL=nl_NL.UTF-8 CA=fr_CA.UTF-8\"" >> "$STUB/conf"' --quiet
expect_eq "run: country locale and manual zone work without the legacy toggle" \
  "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "0 fr_CA.UTF-8|fr_CA.UTF-8|UTC"
rm -rf "$STUB"
mkdir -p "$hook.codex" "$hook.zdotdir"
cp "$hook.prog" "$hook.codex/codex"
ZDOTDIR=$'test dir"\\\n' run_case 'printf "%s\n" RUN_LOCALE=POSIX RUN_TIMEZONE=UTC >> "$STUB/conf"' -- \
  --quiet --timeout 5 -- "$hook.codex/codex" 'a b' '$x' ''
codex_shim=$(cd bin/codex-zsh && pwd -P)
expect_eq "run: Codex gets launch-scoped shell overrides and keeps its arguments" \
  "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" \
  "7 --config|shell_environment_policy.set.TZ=\"UTC\"|--config|shell_environment_policy.set.ZDOTDIR=\"$codex_shim\"|"'--config|shell_environment_policy.set.TUNLOCK_CODEX_ZDOTDIR="set:test dir\"\\\u000a"|--config|shell_environment_policy.set.TUNLOCK_CODEX_LOCALE="POSIX"|a b|$x||'
rm -rf "$STUB"
run_case : -- --quiet --timeout 5 -- "$hook.codex/codex" q
expect_eq "run: inherited region passes Codex arguments unchanged" \
  "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "7 q|"
rm -rf "$STUB"
run_case 'echo RUN_TIMEZONE=UTC >> "$STUB/conf"' -- --quiet --timeout 5 \
  --launch-env 'BROWSER=browser with spaces' --launch-env 'TUNLOCK_CONF=/child-only' --launch-env 'TZ=Europe/Moscow' -- \
  /bin/bash -c 'printf "%s|%s|%s" "$BROWSER" "$TUNLOCK_CONF" "$TZ"'
expect_eq "run: alias assignments reach only the verified child and the profile zone takes precedence" \
  "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "0 browser with spaces|/child-only|UTC"
rm -rf "$STUB"
printf '%s\n' 'export CODEX_PROBE_ZSHENV=read LANG=C LC_ALL=C' > "$hook.zdotdir/.zshenv"
printf '%s\n' 'export CODEX_PROBE_ZPROFILE=read' > "$hook.zdotdir/.zprofile"
expect_eq "run: Codex zsh startup keeps the user files and restores the selected locale" \
  "$(ZDOTDIR=$codex_shim TUNLOCK_CODEX_ZDOTDIR=set:$hook.zdotdir TUNLOCK_CODEX_LOCALE=POSIX /bin/zsh -lc \
      'printf "%s|%s|%s|%s|%s|%s" "$LANG" "$LC_ALL" "$LC_CTYPE" "$ZDOTDIR" "$CODEX_PROBE_ZSHENV" "$CODEX_PROBE_ZPROFILE"')" \
  "POSIX|POSIX|POSIX|$hook.zdotdir|read|read"
run_region_case 'echo ZZ > "$STUB/egress_country"; echo RUN_BY_COUNTRY=yes >> "$STUB/conf"'
expect_eq "run: an unrecognized country falls back independently and explains both omissions" \
  "$(cat "$STUB/run.rc") $(grep -cF 'no installed UTF-8 locale for ZZ' "$STUB/run.out") $(grep -cF 'no time zone for ZZ' "$STUB/run.out") $(tail -1 "$STUB/run.out")" "0 1 1 C|C|UTC"
rm -rf "$STUB"
run_region_case ': > "$STUB/egress_country"; printf "%s\n" RUN_BY_COUNTRY=yes RUN_TIMEZONE=America/New_York >> "$STUB/conf"'
expect_eq "run: with no country, uses the fixed profile zone and inherits the locale" \
  "$(cat "$STUB/run.rc") $(grep -cF 'inherited: exit country unavailable' "$STUB/run.out") $(tail -1 "$STUB/run.out")" "0 1 C|C|America/New_York"
rm -rf "$STUB"
run_case 'echo RUN_TIMEZONE=Europe/Amsterdam >> "$STUB/conf"' -- --timeout 5 --preview-region
region=$(awk -F= '$1 == "region" { print $2 }' "$STUB/run.out")
expect_eq "run: the preview reports confirmed settings and allows no command" \
  "$(cat "$STUB/run.rc") ${#region} $(grep -cF 'timezone=Europe/Amsterdam' "$STUB/run.out")" "0 64 1"
expect_eq "run: the preview exposes selectable options even with automatic modes off" \
  "$(grep -cF 'country_locales=nl_NL.UTF-8' "$STUB/run.out") $(grep -cFx 'country_timezones=Europe/Amsterdam' "$STUB/run.out")" "1 1"
rm -rf "$STUB"
run_case 'echo RUN_TIMEZONE=Europe/Amsterdam >> "$STUB/conf"' -- --timeout 5 --quiet --expect-region "$region" -- "$hook.prog" launched
expect_eq "run: fresh checks with matching settings permit a reviewed launch" \
  "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "7 launched|"
rm -rf "$STUB"
run_case 'echo RUN_TIMEZONE=Europe/Amsterdam >> "$STUB/conf"; echo CA > "$STUB/egress_country"' -- \
  --timeout 5 --quiet --expect-region "$region" -- "$hook.prog" must-not-launch
expect_eq "run: changed exit refuses a previously reviewed launch" "$(rr 'region_changed')" "125 1"
rm -rf "$STUB"
run_case 'echo direct > "$STUB/db/mode"' -- --timeout 5 --preview-region
expect_eq "run: a preview also requires protection" "$(rr 'not started: off')" "125 1"
rm -rf "$STUB"
expect_eq "run: rejects an unknown locale" \
  "$(TUNLOCK_TEST_PATH=$STUBS $T run --locale no_such_locale -- /usr/bin/true 2>/dev/null; echo $?)" "2"
expect_eq "run: rejects a time zone path outside zoneinfo" \
  "$(TUNLOCK_TEST_PATH=$STUBS $T run --timezone /etc/localtime -- /usr/bin/true 2>/dev/null; echo $?)" "2"
mkdir -p "$hook.bin"; cp "$hook.prog" "$hook.bin/myprog"
PATH=$hook.bin:$PATH run_case : -- --quiet --timeout 5 -- myprog p
expect_eq "run: the command is looked up in the caller's PATH" "$(cat "$STUB/run.rc") $(cat "$STUB/run.out")" "7 p|"
rm -rf "$STUB" "$hook.bin"
run_case 'echo direct > "$STUB/db/mode"' -- --timeout 5 --locale POSIX --timezone Europe/Amsterdam -- "$hook.prog"
expect_eq "run: direct mode refuses at once" "$(rr 'not started: off')" "125 1"; rm -rf "$STUB"
run_case 'echo 198.51.100.9 > "$STUB/egress"' -- --timeout 5 -- "$hook.prog"
expect_eq "run: an unexpected exit refuses at once" "$(rr 'not started: exit_mismatch')" "125 1"; rm -rf "$STUB"
run_case "sed -i '' 's/^utun7:/utunX:/' \"\$STUB/ifconfig.txt\"" -- --timeout 2 -- "$hook.prog"
expect_eq "run: no TUN interface refuses after the timeout with the reason" "$(rr 'not started: no_tun')" "125 1"; rm -rf "$STUB"
run_case 'rm -f "$STUB/egress"' -- --timeout 2 -- "$hook.prog"
expect_eq "run: an exit that stops answering refuses, even if it was verified before" "$(rr 'not started: exit_no_answer')" "125 1"; rm -rf "$STUB"
RUN_CONF=$hook.conf run_case '{ cat "$STUB/conf"; echo "# edited"; } > "$hook.conf"' -- --timeout 5 -- "$hook.prog"
expect_eq "run: a config changed after the guard started refuses" "$(rr 'configuration changed')" "125 1"; rm -rf "$STUB" "$hook.conf"
run_case 'echo 1 > "$STUB/stat_uid"' -- --timeout 2 -- "$hook.prog"
expect_eq "run: a request from a system account gets no answer" "$(rr 'no answer from the guard')" "125 1"; rm -rf "$STUB"
expect_eq "run: an unknown command is 127 and asks nothing" \
  "$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf $T run -- no-such-cmd-xyz >/dev/null 2>&1; echo $?)" "127"
expect_eq "run: without -- arguments it is a usage error" \
  "$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf $T run >/dev/null 2>&1; echo $?)" "2"
guard_setup; gt 1; rm -rf "$STUB/run/check"
TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T run -- "$hook.prog" > "$STUB/run.out" 2>&1; echo $? > "$STUB/run.rc"
expect_eq "run: a guard without the check channel refuses" "$(rr 'takes no checks')" "125 1"; rm -rf "$STUB"
# The queue is read by a background scanner: wait for it like the next tick would.
scan_wait() { local i; for (( i = 0; i < 50; i++ )); do [[ -e $STUB/run/check.scan ]] || return 0; sleep 0.1; done; }
guard_setup; gt 1; scan_wait; echo keep > "$STUB/target"; ln -s "$STUB/target" "$STUB/run/check/0123456789abcdef0123456789abcdef"; : > "$STUB/run/check/not-an-id"; gt 1; scan_wait; gt 1; scan_wait
expect_eq "run: the guard drops links and bad names without following them" \
  "$(cat "$STUB/target") $(find "$STUB/run/check" "$STUB/run/answer" -mindepth 1 | wc -l | tr -d ' ')" "keep 0"
rm -rf "$STUB"
guard_setup; gt 1; scan_wait
for i in $(seq 1 40); do : > "$STUB/run/check/junk$i"; done
: > "$STUB/run/check/0123456789abcdef0123456789abcdef"
gt 1; scan_wait
expect_eq "run: a scan looks at a bounded number of queue entries" \
  "$(find "$STUB/run/check" -mindepth 1 | wc -l | tr -d ' ')" "25"
rm -rf "$STUB"
slow_find=$(mktemp -d); cp "$STUBS"/* "$slow_find/"; printf '#!/bin/bash\n[[ $1 == */check ]] && sleep 30\nexec /usr/bin/find "$@"\n' > "$slow_find/find"; chmod +x "$slow_find/find"
guard_setup; t0=$(date +%s)
TUNLOCK_TEST_PATH=$slow_find TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
  TUNLOCK_RESOLVER_DIR=$STUB/resolver TUNLOCK_TEST_IFCONFIG=$STUB/ifconfig.txt $T _guard-ticks 2 > "$STUB/guard.log" 2>&1
expect_eq "run: a slow queue listing never holds up the guard's tick" \
  "$(( $(date +%s) - t0 < 20 )) $(st phase)" "1 open"
pkill -f "$slow_find/find" 2>/dev/null || true; rm -rf "$STUB" "$slow_find"
# A directory where the answer's temporary file goes: the write must fail.
guard_setup; gt 1; scan_wait; mkdir "$STUB/run/answer/.0123456789abcdef0123456789abcdef"; : > "$STUB/run/check/0123456789abcdef0123456789abcdef"
gt 1; scan_wait; gt 1; rc=$?
expect_eq "run: an answer that cannot be written is logged, the guard keeps running" \
  "$rc $(grep -c 'could not answer a tunlock run check' "$STUB/guard.log")" "0 1"
scan_wait; rm -rf "$STUB/run/check" "$STUB/run/answer"; gt 1
expect_eq "run: removed check directories are made again" \
  "$([[ -d $STUB/run/check && -k $STUB/run/check ]] && echo sticky) $([[ -d $STUB/run/answer ]] && echo answer)" "sticky answer"
rm -rf "$STUB" "$hook.prog"

guard_setup; echo "req-42" > "$STUB/db/request"; gt 1
expect_eq "guard: echoes the request id it has applied" "$(st ack) $(st mode)" "req-42 protected"
rm -rf "$STUB"

guard_setup; gt 1
expect_eq "routes: a working route is left alone" "$([[ -e $STUB/route.log ]] && cat "$STUB/route.log")" ""
rm -rf "$STUB" "$hook"

guard_setup
echo "192.168.0.0/24 192.168.1.1 en0 192.168.1.208" > "$STUB/run/routes"
echo "192.168.1.45" > "$STUB/route_source"
echo "192.168.1.208" > "$STUB/physical_ipv4"
gt 2
expect_eq "routes: stale kernel source is rebound once despite a current record" \
  "$(cat "$STUB/route.log")" 'change 192.168.0.0/24 192.168.1.1 -ifp en0 -ifa 192.168.1.208'
expect_eq "routes: kernel uses the current source address" "$(cat "$STUB/route_source")" "192.168.1.208"
rm -rf "$STUB"
guard_setup
echo "192.168.0.0/24 192.168.1.1 en0 192.168.1.208" > "$STUB/run/routes"
echo "192.168.1.45" > "$STUB/route_source"; echo "192.168.1.45" > "$STUB/probe_route_source"
echo "192.168.1.208" > "$STUB/physical_ipv4"
gt 4
expect_eq "routes: a stale cloned host route does not trigger a change every tick" \
  "$(grep -c '^change' "$STUB/route.log")" "1"
rm -rf "$STUB"
guard_setup
echo "192.168.0.0/24 192.168.1.1 en0 192.168.1.208" > "$STUB/run/routes"
echo "192.168.1.208" > "$STUB/physical_ipv4"
gt 2
expect_eq "routes: an unknown kernel source is never a reason to change" \
  "$([[ -e $STUB/route.log ]] && cat "$STUB/route.log")" ""
rm -rf "$STUB"

# #139: macOS route -n -v get prints no gateway: line for an ARP entry or a
# directly connected link# network, while IFA still prints the source address.
# Probing .1 also hits the router's /32 ARP entry instead of the subnet route.
guard_setup
sed -i '' 's|^BYPASS_NETS=.*|BYPASS_NETS="192.168.1.0/24"|' "$STUB/conf"
echo "utun6 10.20.0.1" > "$STUB/kernel_route"
echo "192.168.1.1 en0 192.168.1.45" > "$STUB/arp_route"
gt 4
expect_eq "routes: an exception subnet is added once even when .1 has an ARP entry on en0" \
  "$(cat "$STUB/route.log") | $(grep -c 'exception: 192.168.1.0/24' "$STUB/guard.log")" \
  "add 192.168.1.0/24 192.168.1.1 -ifp en0 -ifa 192.168.1.45 | 1"
rm -rf "$STUB"
guard_setup
sed -i '' 's|^BYPASS_NETS=.*|BYPASS_NETS="192.168.1.5/24"|' "$STUB/conf"
echo "utun6 10.20.0.1" > "$STUB/kernel_route"
echo "192.168.1.6 en0 192.168.1.45" > "$STUB/arp_route"
gt 3
expect_eq "routes: a non-canonical CIDR probes its masked network address" \
  "$(grep -c '^add 192.168.1.5/24 ' "$STUB/route.log") $(grep -c '^delete' "$STUB/route.log")" "1 0"
rm -rf "$STUB"
guard_setup
sed -i '' 's|^BYPASS_NETS=.*|BYPASS_NETS="192.168.1.0/24"|' "$STUB/conf"
echo "192.168.1.0/24 192.168.9.1 en0 192.168.1.208" > "$STUB/run/routes"
echo "en0 192.168.9.1" > "$STUB/kernel_route"
echo "192.168.1.1 en0 192.168.1.45" > "$STUB/arp_route"
gt 4
expect_eq "routes: a new gateway moves an exception subnet once when .1 has an ARP entry" \
  "$(tr '\n' ';' < "$STUB/route.log") | $(grep -c 'exception: 192.168.1.0/24 via 192.168.1.1' "$STUB/guard.log")" \
  "delete 192.168.1.0/24 192.168.9.1;add 192.168.1.0/24 192.168.1.1 -ifp en0 -ifa 192.168.1.45; | 1"
rm -rf "$STUB"
guard_setup; sed -i '' '/^BYPASS_NETS/d' "$STUB/conf"; echo 'BYPASS_DNS="corp.example=192.168.1.1"' >> "$STUB/conf"
echo "utun6 10.20.0.1" > "$STUB/kernel_route"
echo "192.168.1.1 en0 192.168.1.45" > "$STUB/arp_route"
gt 3
expect_eq "routes: a DNS server that is the router on the link needs no route" \
  "$([[ -e $STUB/route.log ]] && cat "$STUB/route.log") | $(grep -c 'exception' "$STUB/guard.log")" " | 0"
rm -rf "$STUB"
guard_setup
sed -i '' 's|^BYPASS_NETS=.*|BYPASS_NETS="192.168.1.0/24"|' "$STUB/conf"
echo "utun6 10.20.0.1" > "$STUB/kernel_route"
echo "192.168.1.1 en0 192.168.1.45" > "$STUB/arp_route"
touch "$STUB/route_add_fail"
gt 2
expect_eq "routes: a failed add is reported even when .1 has an ARP entry on en0" \
  "$(st warning)" "192.168.1.0/24 routes via utun6, not en0 (a route tunlock did not create may be in the way)"
rm -rf "$STUB"
guard_setup
echo "en0" > "$STUB/kernel_route"; echo "192.168.1.45" > "$STUB/route_source"
gt 3
expect_eq "routes: a route without a gateway does not take the source for one" \
  "$([[ -e $STUB/route.log ]] && cat "$STUB/route.log") | $(grep -c 'exception' "$STUB/guard.log")" " | 0"
rm -rf "$STUB"

# ---- protect/direct: success only when the guard answers this very request
# fake_guard mode phase pf_enabled [error] [answer=1]: a background responder
# that echoes the request id, like the real guard; answer=0 never answers.
fake_guard() {
  STUB=$(mktemp -d); mkdir -p "$STUB/db" "$STUB/run"
  # A fresh-looking snapshot from before the command: must never count.
  printf 'updated=%s\nack=old\nmode=%s\nphase=%s\npf_enabled=%s\npf_rules=7\npf_reachable=1\nssh=%s\nerror=%s\n' \
    "$(date +%s)" "$1" "$2" "$3" "${FAKE_SSH:-up}" "${4:-}" > "$STUB/run/state"
  [[ ${5:-1} == 1 ]] || return 0
  (
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if [[ -s $STUB/db/request ]]; then
        printf 'updated=%s\nack=%s\nmode=%s\nphase=%s\npf_enabled=%s\npf_rules=7\npf_reachable=1\nssh=%s\nerror=%s\n' \
          "$(date +%s)" "$(cat "$STUB/db/request")" "$(cat "$STUB/db/mode")" "$2" "$3" "${FAKE_SSH:-up}" "${4:-}" > "$STUB/run/state"
        exit 0
      fi
      sleep 0.3
    done
  ) &
}
cli() { export STUB; TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T "$@" >/dev/null 2>&1; echo $?; }
done_guard() { wait; rm -rf "$STUB"; }
fake_guard protected open 1 "" 0; expect_eq "protect fails on a fresh snapshot the guard never answered" "$(cli protect)" "1"; done_guard
fake_guard direct direct 1 "" 0;  expect_eq "direct fails on a fresh snapshot the guard never answered" "$(cli direct)" "1"; done_guard
fake_guard protected open 0;      expect_eq "protect fails when pf is disabled" "$(cli protect)" "1"; done_guard
fake_guard protected open 1 "pf rejected"; expect_eq "protect fails on a guard error" "$(cli protect)" "1"; done_guard
fake_guard protected failed 1;    expect_eq "protect fails when no phase is confirmed" "$(cli protect)" "1"; done_guard
fake_guard protected open 1;      expect_eq "protect succeeds when the guard confirms protected" "$(cli protect)" "0"; done_guard
fake_guard protected block 1;     expect_eq "protect succeeds when the guard confirms blocked" "$(cli protect)" "0"; done_guard
fake_guard direct direct 1;       expect_eq "direct succeeds when the guard confirms direct" "$(cli direct)" "0"; done_guard
fake_guard protected block 1 "" 0
expect_eq "start: a running guard is left alone" \
  "$(cli start) $([[ -e $STUB/launchctl.log ]] && grep -c bootstrap "$STUB/launchctl.log" || echo 0)" "0 0"; done_guard
fake_guard protected block 1 "" 0; touch "$STUB/guard.plist"
expect_eq "start: a guard launchd lost is bootstrapped from its plist" \
  "$(TUNLOCK_TEST_NO_GUARD=1 TUNLOCK_TEST_GUARD_PLIST=$STUB/guard.plist cli start) $(grep -c "^bootstrap system $STUB/guard.plist" "$STUB/launchctl.log")" "0 1"; done_guard
fake_guard protected block 1 "" 0
expect_eq "start: without an installed guard it fails and loads nothing" \
  "$(TUNLOCK_TEST_NO_GUARD=1 TUNLOCK_TEST_GUARD_PLIST=$STUB/missing.plist cli start) $([[ -e $STUB/launchctl.log ]] && echo touched || echo untouched)" "1 untouched"; done_guard
STUB=$(mktemp -d); mkdir -p "$STUB/db" "$STUB/run"; echo 4242 > "$STUB/run/token"
echo 'block drop quick all label "tunlock-x"' > "$STUB/anchor"; touch "$STUB/flush_fail"
expect_eq "direct without a guard fails when pf keeps the rules, and keeps the token" \
  "$(TUNLOCK_TEST_NO_GUARD=1 cli direct) $(cat "$STUB/run/token") $([[ -e $STUB/release.log ]] && echo released || echo kept)" "1 4242 kept"
rm -f "$STUB/flush_fail"; touch "$STUB/read_fail"
expect_eq "direct without a guard fails when pf does not answer the read" \
  "$(TUNLOCK_TEST_NO_GUARD=1 cli direct) $(cat "$STUB/run/token") $([[ -e $STUB/release.log ]] && echo released || echo kept)" "1 4242 kept"
rm -f "$STUB/read_fail"; touch "$STUB/release_fail"
expect_eq "direct without a guard fails when pf refuses to release the reference" \
  "$(TUNLOCK_TEST_NO_GUARD=1 cli direct) $(cat "$STUB/run/token")" "1 4242"
rm -f "$STUB/release_fail"
expect_eq "direct without a guard succeeds once the rules are really gone" \
  "$(TUNLOCK_TEST_NO_GUARD=1 cli direct) $([[ -e $STUB/run/token ]] && echo token || echo none) $(cat "$STUB/release.log")" "0 none released"
rm -rf "$STUB"
# The app's confirmation is checked again as root, just before the rules go.
ack_off() { # ack contents, path dir, optional AI names: exit code, mode written, ack state
  STUB=$(mktemp -d); mkdir -p "$STUB/db" "$STUB/run"; printf '%s\n' "$1" > "$STUB/ack"
  export STUB
  local rc
  rc=$(TUNLOCK_AI_APPS="${3-nope bash}" TUNLOCK_OFF_ACK=$STUB/ack TUNLOCK_TEST_NO_GUARD=1 TUNLOCK_TEST_PATH=${2:-$STUBS} TUNLOCK_CONF=$F/good.conf \
    TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T off >/dev/null 2>&1; echo $?)
  echo "$rc $(cat "$STUB/db/mode" 2>/dev/null || echo unchanged) $([[ -e $STUB/ack ]] && echo left || echo used)"
  rm -rf "$STUB"
}
psok=$(mktemp -d)
cp "$STUBS"/* "$psok/"
printf '#!/bin/bash\nprintf "%%s\\n" /bin/bash\n' > "$psok/ps"
chmod +x "$psok/ps"
expect_eq "off: a client started after the app's confirmation keeps protection on" "$(ack_off "" "$psok")" "1 unchanged used"
expect_eq "off: clients the user confirmed in the app do not stop it" "$(ack_off "bash" "$psok")" "0 direct used"
rm -rf "$psok"
psfail=$(mktemp -d); cp "$STUBS"/* "$psfail/"; printf '#!/bin/bash\nexit 1\n' > "$psfail/ps"; chmod +x "$psfail/ps"
expect_eq "off: a failed recheck keeps protection on" "$(ack_off "bash" "$psfail")" "1 unchanged used"
expect_eq "off: a failed recheck passes when the user confirmed a failed check" "$(ack_off "?" "$psfail")" "0 direct used"
rm -rf "$psfail"
# on/off drive the TUN client and the SSH keeper, after the guard confirms
# With a proxy upstream "on" starts the TUN client itself (with SSH the guard does)
svc_conf=$(mktemp); printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8080\nTUN_ADDR=10.20.0.1\nTUN_MASK=0xfffffffc\nTUN_SERVICE=Karing\n' > "$svc_conf"
clis() { export STUB; TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$svc_conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T "$@" >/dev/null 2>&1; echo $?; }
fake_guard protected open 1
expect_eq "on: the CLI never starts the TUN client itself, the guard does" "$(clis on) | $(cat "$STUB/scutil.log" 2>/dev/null)" "0 | "; done_guard
ssh_svc_conf=$(mktemp); { cat "$F/good.conf"; echo 'TUN_SERVICE="Karing"'; } > "$ssh_svc_conf"
fake_guard protected open 1
expect_eq "on: with SSH the start is left to the guard, never done by the CLI" \
  "$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$ssh_svc_conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T on >/dev/null 2>&1; echo $?) | $(cat "$STUB/scutil.log" 2>/dev/null)" "0 | "; done_guard
fake_guard protected open 1
expect_eq "off: with SSH stops the TUN client too" \
  "$(echo direct > "$STUB/db/mode"; TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$ssh_svc_conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T off >/dev/null 2>&1; echo $?) | $(cat "$STUB/scutil.log" 2>/dev/null)" "0 | --nc stop Karing"; done_guard
rm -f "$ssh_svc_conf"
fake_guard protected open 0
expect_eq "on: TUN client NOT started when protection is not confirmed" "$(clis on) | $(cat "$STUB/scutil.log" 2>/dev/null)" "1 | "; done_guard
fake_guard direct direct 1
expect_eq "off: frees the SSH port and stops the TUN client" \
  "$(clis off) | $(grep -c 'kickstart -k gui/501/tunlock.ssh' "$STUB/launchctl.log") | $(cat "$STUB/scutil.log")" "0 | 1 | --nc stop Karing"; done_guard
fake_guard protected open 1 "" 0
expect_eq "off: nothing is stopped while direct is not confirmed" \
  "$(clis off) | $([[ -e $STUB/scutil.log || -e $STUB/launchctl.log ]] && echo touched || echo untouched)" "1 | untouched"; done_guard
rm -f "$svc_conf"

# ---- a TUN client update may orphan the configured service: control the live one
svc2_conf=$(mktemp); printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8080\nTUN_ADDR=10.20.0.1\nTUN_MASK=0xfffffffc\nTUN_SERVICE=Karing\n' > "$svc2_conf"
clis2() { export STUB; TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$svc2_conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T "$@" >/dev/null 2>&1; echo $?; }
export STUB_NC_LIST=$F/nc-list.karing.txt STUB_NC_SHOW_DIR=$F/nc-show STUB_SYSEXT=$F/sysext.karing.txt
fake_guard protected open 1
expect_eq "off: an orphaned service is replaced by its live rename" \
  "$(clis2 off) | $(tail -1 "$STUB/scutil.log")" "0 | --nc stop 00000000-0000-4000-8000-000000000001"; done_guard
fake_guard protected open 1
expect_eq "off: stops the same live service" \
  "$(clis2 off) | $(tail -1 "$STUB/scutil.log")" "0 | --nc stop 00000000-0000-4000-8000-000000000001"; done_guard
export STUB_SYSEXT=$F/sysext.both.txt
fake_guard protected open 1
expect_eq "off: the configured service wins while its provider is live" \
  "$(clis2 off) | $(tail -1 "$STUB/scutil.log")" "0 | --nc stop 00000000-0000-4000-8000-000000000002"; done_guard
export STUB_NC_LIST=$F/nc-list.other.txt
fake_guard protected open 1
expect_eq "off: a configured service that is gone is not swapped for another" \
  "$(clis2 off) | $(cat "$STUB/scutil.log" 2>/dev/null)" "0 | --nc stop Karing"; done_guard
export STUB_NC_LIST=$F/nc-list.ambiguous.txt STUB_SYSEXT=$F/sysext.karing.txt
fake_guard protected open 1
expect_eq "off: without the old service a lookalike is never taken" \
  "$(clis2 off) | $(cat "$STUB/scutil.log" 2>/dev/null)" "0 | --nc stop Karing"; done_guard
export STUB_NC_LIST=$F/nc-list.otherapp.txt
fake_guard protected open 1
expect_eq "off: a lookalike name from another app is never taken" \
  "$(clis2 off) | $(tail -1 "$STUB/scutil.log")" "0 | --nc stop 00000000-0000-4000-8000-000000000002"; done_guard
unset STUB_NC_LIST STUB_NC_SHOW_DIR STUB_SYSEXT
rm -f "$svc2_conf"

# Proxy upstream: no SSH forward to wait for, the client starts right away
pxs_conf=$(mktemp); printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8080\nTUN_ADDR=10.20.0.1\nTUN_MASK=0xfffffffc\nTUN_SERVICE=Karing\n' > "$pxs_conf"
FAKE_SSH=none fake_guard protected open 1
expect_eq "on: with a proxy upstream the CLI does not wait for SSH and leaves the start to the guard" \
  "$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$pxs_conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T on 2>&1 | grep -c 'once the proxy port answers') | $(cat "$STUB/scutil.log" 2>/dev/null)" "1 | "; done_guard
rm -f "$pxs_conf"

# ---- built-in sing-box TUN (#57)
sb_conf=$F/singbox.conf
expect_eq "sing-box: config matches golden file" "$(TUNLOCK_CONF=$sb_conf $T render-singbox)" "$(cat "$F/singbox.json")"
bad_conf "an unknown TUN_ENGINE" "TUN_ENGINE=karing"
bad_conf "sing-box behind an -L forward without an outbound file" "TUN_ENGINE=sing-box"
sbx=$(mktemp); { cat "$sb_conf"; echo 'TUN_SERVICE="Karing"'; } > "$sbx"
if out=$(TUNLOCK_CONF=$sbx $T render-singbox 2>&1); then ko "sing-box: rejects a TUN_SERVICE next to it" "$out"
else ok "sing-box: rejects a TUN_SERVICE next to it: ${out#tunlock: }"; fi
ob=$(mktemp)
printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8388\nTUN_ADDR=172.19.0.1\nTUN_ENGINE=sing-box\nSINGBOX_OUTBOUND=%s\n' "$ob" > "$sbx"
echo '{ "type": "shadowsocks", "tag": "other", "server": "198.51.100.20", "server_port": 8388 }' > "$ob"
if out=$(TUNLOCK_CONF=$sbx $T render-singbox 2>&1); then ko "sing-box: rejects an outbound not tagged proxy" "$out"
else ok "sing-box: rejects an outbound not tagged proxy: ${out#tunlock: }"; fi
echo '{ "type": "shadowsocks", "tag": "proxy", "server": "198.51.100.20", "server_port": 8388 }' > "$ob"
out=$(TUNLOCK_CONF=$sbx $T render-singbox 2>&1)
expect_eq "sing-box: the outbound file is used, the proxy stays outside the utun, mask defaults to /30" \
  "$(grep -c '"type": "shadowsocks", "tag": "proxy"' <<< "$out") $(grep -c '"route_exclude_address": \[ "198.51.100.20/32" \]' <<< "$out") $(grep -c '"172.19.0.1/30"' <<< "$out")" "1 1 1"
# #87: pf allows only PROXY_HOST:PROXY_PORT, so the outbound must point there.
for wrong in '"198.51.100.20", "server_port": 1080' '"198.51.100.21", "server_port": 8388'; do
  echo "{ \"type\": \"socks\", \"tag\": \"proxy\", \"server\": $wrong, \"password\": \"s3cret\" }" > "$ob"
  if out=$(TUNLOCK_CONF=$sbx $T render-singbox 2>&1); then ko "sing-box: rejects an outbound that is not PROXY_HOST:PROXY_PORT ($wrong)" "$out"
  elif [[ $out == *s3cret* ]]; then ko "sing-box: the mismatch error leaks credentials" "$out"
  else ok "sing-box: rejects an outbound that is not PROXY_HOST:PROXY_PORT: ${out#tunlock: }"; fi
done
{ cat "$sb_conf"; echo "SINGBOX_OUTBOUND=$ob"; } > "$sbx"
if out=$(TUNLOCK_CONF=$sbx $T render-singbox 2>&1); then ok "sing-box: over SSH the outbound is not compared with a proxy"
else ko "sing-box: over SSH the outbound is not compared with a proxy" "$out"; fi
rm -f "$sbx" "$ob"
expect_eq "sing-box: a config without TUN_ENGINE keeps the external TUN app" \
  "$($T config | awk -F= '$1 == "TUN_ENGINE" { print $2 }')" "app"

sb_guard() { # extra conf lines; then gt args
  guard_setup; { cat "$sb_conf"; echo 'TUN_ADDR=10.99.0.1'; echo PROBE_INTERVAL=5; printf '%b' "$1"; } > "$STUB/conf"; shift
  TUNLOCK_SINGBOX=${SB_BIN-$STUBS/sing-box} gt "$@"
}
export TUNLOCK_SINGBOX
sb_guard '' 2
expect_eq "sing-box: the guard starts the built-in TUN once the forward is up and no tunnel is" \
  "$(st phase) | $(grep -c 'kickstart system/tunlock.tun' "$STUB/launchctl.log") | $([[ -e $STUB/scutil.log ]] && grep -c 'nc start' "$STUB/scutil.log")" "block | 1 | "
rm -rf "$STUB"
SB_BIN=/nonexistent/sing-box sb_guard '' 1
expect_eq "sing-box: a missing binary is a warning, nothing is started" \
  "$(cat "$STUB/launchctl.log" 2>/dev/null | grep -c 'kickstart system/tunlock.tun') | $(st warning | grep -c 'built-in sing-box is not installed')" "0 | 1"
rm -rf "$STUB"
guard_setup; : > "$STUB/pf_fail"; rm -f "$STUB/egress"
{ cat "$sb_conf"; echo 'TUN_ADDR=10.99.0.1'; } > "$STUB/conf"; TUNLOCK_SINGBOX=$STUBS/sing-box gt 2
expect_eq "sing-box: never started while pf rules are not confirmed" \
  "$(cat "$STUB/launchctl.log" 2>/dev/null | grep -c 'kickstart system/tunlock.tun')" "0"
rm -rf "$STUB"
sbrun() { # mode -> exit status of tun-run
  echo "$1" > "$STUB/db/mode"
  TUNLOCK_SINGBOX=$STUBS/sing-box TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$sb_conf TUNLOCK_STATE_DIR=$STUB/db \
    TUNLOCK_RUN_DIR=$STUB/run $T tun-run >/dev/null 2>&1; echo $?
}
guard_setup
expect_eq "sing-box: tun-run checks the config, then runs it, readable by root only" \
  "$(sbrun protected) | $(cat "$STUB/sing-box.log") | $(stat -f %Lp "$STUB/run/sing-box.json")" \
  "0 | check -c $STUB/run/sing-box.json
run -c $STUB/run/sing-box.json -D $STUB/run/sing-box | 600"
rm -f "$STUB/sing-box.log"
printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8388\nTUN_ADDR=172.19.0.1\nTUN_ENGINE=sing-box\nSINGBOX_OUTBOUND=%s\n' \
  "$STUB/outbound.json" > "$STUB/conf"
echo '{ "type": "socks", "tag": "proxy", "server": "198.51.100.20", "server_port": 1080 }' > "$STUB/outbound.json"
expect_eq "sing-box: a render failure never reuses the previous config" \
  "$(sb_conf=$STUB/conf sbrun protected) | $(cat "$STUB/sing-box.log" 2>/dev/null)" "1 | "
rm -f "$STUB/sing-box.log"
expect_eq "sing-box: tun-run does not start while protection is off" "$(sbrun direct) | $(cat "$STUB/sing-box.log" 2>/dev/null)" "0 | "
expect_eq "sing-box: tun-run with an external TUN app exits cleanly, so launchd keeps it stopped" \
  "$(echo protected > "$STUB/db/mode"; TUNLOCK_SINGBOX=$STUBS/sing-box TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T tun-run >/dev/null 2>&1; echo $?) | $(cat "$STUB/sing-box.log" 2>/dev/null)" "0 | "
: > "$STUB/singbox_reject"
expect_eq "sing-box: a config sing-box rejects is never run" \
  "$(sbrun protected) | $(grep -c '^run ' "$STUB/sing-box.log")" "1 | 0"
rm -rf "$STUB"
fake_guard protected open 1
expect_eq "sing-box: off stops the built-in TUN" \
  "$(echo direct > "$STUB/db/mode"; TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$sb_conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T off >/dev/null 2>&1; echo $?) | $(grep -c 'kill SIGTERM system/tunlock.tun' "$STUB/launchctl.log")" "0 | 1"
done_guard
rm -rf "$STUB"
fake_guard protected open 1
expect_eq "sing-box: off after a switch to an external TUN app still stops the built-in TUN" \
  "$(echo direct > "$STUB/db/mode"; TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T off >/dev/null 2>&1; echo $?) | $(grep -c 'kill SIGTERM system/tunlock.tun' "$STUB/launchctl.log")" "0 | 1"
done_guard
unset TUNLOCK_SINGBOX

# ---- the guard restarts a TUN client that gave up while the forward was down
guard_setup
{ cat "$F/good.conf"; echo 'TUN_SERVICE="Karing"'; echo 'TUN_ADDR=10.99.0.1'; echo PROBE_INTERVAL=5; } > "$STUB/conf"
export STUB_NC_LIST=$F/nc-list.karing.txt STUB_NC_SHOW_DIR=$F/nc-show STUB_SYSEXT=$F/sysext.karing.txt
gt 2
expect_eq "guard: starts the TUN client once the forward is up and no tunnel is" \
  "$(st phase) | $(grep -c 'nc start 00000000-0000-4000-8000-000000000001' "$STUB/scutil.log" 2>/dev/null)" "block | 1"
unset STUB_NC_LIST STUB_NC_SHOW_DIR STUB_SYSEXT
rm -rf "$STUB"
svc_guard() { # extra conf lines; then gt args
  guard_setup; { cat "$F/good.conf"; echo 'TUN_SERVICE="Karing"'; echo PROBE_INTERVAL=5; printf '%b' "$1"; } > "$STUB/conf"; shift
  gt "$@"
}
svc_guard 'TUN_ADDR=10.99.0.1\n' 3
expect_eq "guard: one start per minute, not one per tick" "$(grep -c 'nc start' "$STUB/scutil.log")" "1"; rm -rf "$STUB"
guard_setup; : > "$STUB/pf_fail"; rm -f "$STUB/egress"
{ cat "$F/good.conf"; echo 'TUN_SERVICE="Karing"'; echo 'TUN_ADDR=10.99.0.1'; } > "$STUB/conf"; gt 2
expect_eq "guard: never starts the TUN client while pf rules are not confirmed" \
  "$([[ -e $STUB/scutil.log ]] && cat "$STUB/scutil.log")" ""; rm -rf "$STUB"
guard_setup; printf 'pass out quick all\nanchor "com.apple/*" all\n' > "$STUB/root_rules"
{ cat "$F/good.conf"; echo 'TUN_SERVICE="Karing"'; echo 'TUN_ADDR=10.99.0.1'; } > "$STUB/conf"; gt 2
expect_eq "guard: never starts the TUN client while other pf rules decide first" \
  "$([[ -e $STUB/scutil.log ]] && cat "$STUB/scutil.log") | $(grep -c 'pf protection is not confirmed' "$STUB/guard.log")" " | 1"; rm -rf "$STUB"
export STUB_NC_LIST=$F/nc-list.ambiguous.txt
svc_guard 'TUN_ADDR=10.99.0.1\n' 1
expect_eq "guard: a configured TUN app that is gone shows a warning, nothing is started" \
  "$([[ -e $STUB/scutil.log ]] && cat "$STUB/scutil.log") | $(st warning | grep -c 'no longer exists (found: Karing (system) Karing (beta))')" " | 1"
unset STUB_NC_LIST; rm -rf "$STUB"
printf '#!/bin/bash\n[[ $1 == 0 ]] && sed -i "" s/^utun7:/utunX:/ "$STUB/ifconfig.txt"\nexit 0\n' > "$hook"; chmod +x "$hook"
svc_guard '' 3 "$hook"
expect_eq "guard: a client stopped after its tunnel was up is not started again" \
  "$([[ -e $STUB/scutil.log ]] && cat "$STUB/scutil.log") | $(st tun)" " | "; rm -rf "$STUB"
svc_guard 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8080\nTUN_ADDR=10.99.0.1\n' 2
expect_eq "guard: with a proxy upstream it starts the client once the proxy port answers" \
  "$(grep -c 'nc start' "$STUB/scutil.log" 2>/dev/null)" "1"; rm -rf "$STUB"

# A failing "scutil --nc list" must not end the guard
nc_fail=$(mktemp -d); cp "$STUBS"/* "$nc_fail/"
printf '#!/bin/bash\n[[ $1 == --nc && $2 == list ]] && exit 1\necho "$*" >> "$STUB/scutil.log"\n' > "$nc_fail/scutil"; chmod +x "$nc_fail/scutil"
guard_setup; { cat "$F/good.conf"; echo 'TUN_SERVICE="Karing"'; echo 'TUN_ADDR=10.99.0.1'; } > "$STUB/conf"
TUNLOCK_TEST_PATH=$nc_fail TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
  TUNLOCK_RESOLVER_DIR=$STUB/resolver TUNLOCK_TEST_IFCONFIG=$STUB/ifconfig.txt $T _guard-ticks 2 > "$STUB/guard.log" 2>&1; rc=$?
expect_eq "guard: a failed VPN service listing is retried, the guard keeps running" "$rc $(st phase)" "0 block"
rm -rf "$STUB" "$nc_fail"

# The SSH keeper backs off between failed attempts instead of exiting
ssh_stubs=$(mktemp -d); cp "$STUBS"/* "$ssh_stubs/"
# ssh records the -B interface; the second attempt finds Ethernet instead of Wi-Fi
printf '#!/bin/bash\nwhile (( $# )); do [[ $1 == -B ]] && echo "$2" >> "$STUB/ssh.log"; shift; done\necho en7 > "$STUB/phys"\n(( $(wc -l < "$STUB/ssh.log") >= 3 )) && echo direct > "$STUB/db/mode"\nexit 255\n' > "$ssh_stubs/ssh"
printf '#!/bin/bash\necho "$*" >> "$STUB/sleep.log"\n' > "$ssh_stubs/sleep"
printf '#!/bin/bash\nexit 0\n' > "$ssh_stubs/ssh-add"
printf '#!/bin/bash\necho "default 192.168.1.1 UGScg $(cat "$STUB/phys")"\n' > "$ssh_stubs/netstat"
chmod +x "$ssh_stubs"/*
STUB=$(mktemp -d); export STUB; mkdir -p "$STUB/db" "$STUB/run"; echo protected > "$STUB/db/mode"; echo en0 > "$STUB/phys"
TUNLOCK_TEST_PATH=$ssh_stubs TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T ssh-run > "$STUB/out" 2>&1; rc=$?
expect_eq "ssh-run: failed attempts wait longer each time, and stop once off" \
  "$rc $(paste -sd' ' "$STUB/ssh.log") $(paste -sd' ' "$STUB/sleep.log")" "0 en0 en7 en7 10 15"
rm -rf "$STUB" "$ssh_stubs"

STUB=$(mktemp -d); mkdir -p "$STUB/db" "$STUB/run"
expect_eq "protect fails without any guard state" "$(cli protect)" "1"; rm -rf "$STUB"
fake_guard protected open 0 "" 0; expect_eq "status exits 1 when not protected" "$(cli status)" "1"; done_guard

# ---- install: reload waits until launchd has dropped the old job (#37)
eval "$(sed -n '/^reload_job()/,/^}/p' install.sh)"
# shellcheck disable=SC2329  # die is called by reload_job, loaded by eval above
rj() { ( PATH=$STUBS:$PATH; die() { echo "die: $*"; exit 1; }; reload_job system tunlock.guard /x.plist "$@" 2>/dev/null; echo "$?" ) }
STUB=$(mktemp -d); export STUB; echo 3 > "$STUB/launchctl.lag"
expect_eq "install bootstraps a job only after bootout has finished" \
  "$(rj) $(grep -c '^print system/tunlock.guard' "$STUB/launchctl.log") $(tail -1 "$STUB/launchctl.log")" \
  "0 4 bootstrap system /x.plist"
rm -rf "$STUB"

# The retiring guard can write a protected snapshot after apply has started.
STUB=$(mktemp -d); export STUB
echo 1 > "$STUB/launchctl.lag"
touch "$STUB/launchctl.fail-bootstrap"
expect_eq "install reports the guard failed to start after bootout" \
  "$(rj "$STUB/state")" "die: tunlock.guard did not start; the config is saved, run the installer again"
if [[ -e $STUB/state ]]; then
  ko "failed bootstrap leaves no protected snapshot from the retiring guard" "old snapshot still exists"
else
  ok "failed bootstrap leaves no protected snapshot from the retiring guard"
fi
rm -rf "$STUB"

# ---- install --verify: keep a config only with a verified exit, else roll back (#22)
eval "$(sed -n '/^apply_progress()/,/^}/p; /^verify_exit()/,/^}/p; /^reason_of()/p; /^verify_or_roll_back()/,/^}/p' install.sh)"
STUB=$(mktemp -d); export STUB
APPLY_FILE=$STUB/run/apply APPLY_TUN_WAIT=0
printf '#!/bin/bash\necho "$1" >> "$STUB/cli.log"\n[[ $1 == protect ]] || cat "$STUB/porcelain"\n' > "$STUB/cli"
chmod +x "$STUB/cli"
echo a > "$STUB/conf"; echo b > "$STUB/good"
# shellcheck disable=SC2329  # called by verify_or_roll_back, loaded by eval above
vr() { ( die() { echo "die: $*"; exit 1; }; roll_back() { echo "roll_back $1 $2"; exit 0; }
         TUNLOCK_ROLLBACK_INFO=${1:-} verify_or_roll_back "$STUB/cli" "$STUB/conf" "${2:-$STUB/good}" ) }
failed='reason=entry_down entry=192.0.2.1:1080 upstream=proxy ssh=none egress_ip= egress_country='
printf 'verdict=protected\nreason=ok\n' > "$STUB/porcelain"
out=$(vr); rc=$?
expect_eq "verify: a verified exit keeps the new config" "$out rc=$rc $(head -1 "$STUB/cli.log")" \
  "tunlock-apply: result=applied rc=0 protect"
expect_eq "verify: the app sees the phase and whether there is a config to go back to" \
  "$(grep -E '^(phase|fallback)=' "$APPLY_FILE" | paste -sd ' ' -)" "phase=verifying fallback=1"
expect_eq "verify: the restored config with a verified exit still reports the rollback" "$(vr "$failed")" \
  "tunlock-apply: result=rolled_back $failed
die: rolled back: the new config's exit was not verified (entry_down); restored the last verified config, its exit is verified"
expect_eq "verify: the restore run shows its own phase" "$(sed -n 's/^phase=//p' "$APPLY_FILE")" "restoring"
printf 'verdict=blocked\nreason=entry_down\nentry=192.0.2.1:1080\nupstream=proxy\nssh=none\n' > "$STUB/porcelain"
expect_eq "verify: an unverified exit restores the last verified config with the guard's view" \
  "$(vr)" "roll_back $STUB/good $failed"
expect_eq "verify: without a last verified config the internet stays closed" "$(vr '' "$STUB/none" | head -1)" \
  "tunlock-apply: result=not_verified $failed fallback=none"
expect_eq "verify: the same config as the last verified one is not restored again" "$(vr '' "$STUB/conf" | head -1)" \
  "tunlock-apply: result=not_verified $failed fallback=same"
# #76: when tunlock.conf is unchanged but the managed outbound changed (e.g. password/protocol), rollback still triggers.
echo '{"type":"socks","server_port":1080,"password":"new"}' > "$STUB/ob.json"
echo '{"type":"socks","server_port":1080,"password":"old"}' > "$STUB/last-ob.json"
# shellcheck disable=SC2329  # invoked indirectly by verify_or_roll_back
out=$( ( die() { echo "die: $*"; exit 1; }; roll_back() { echo "roll_back $1 $2"; exit 0; }
         verify_or_roll_back "$STUB/cli" "$STUB/conf" "$STUB/conf" "$STUB/ob.json" "$STUB/last-ob.json" ) )
expect_eq "verify: changed managed outbound triggers rollback even when tunlock.conf is identical" \
  "$out" "roll_back $STUB/conf $failed"
# #76: update_outbound_fields preserves credentials while updating non-secret fields; write_outbound_meta excludes secrets.
eval "$(sed -n '/^update_outbound_fields()/,/^}/p; /^write_outbound_meta()/,/^}/p' install.sh)"
printf '{"type":"socks","tag":"proxy","server":"198.51.100.1","server_port":1080,"version":"5","username":"alice","password":"s3cr3t!\\"$"}\n' > "$STUB/m.json"
update_outbound_fields "$STUB/m.json" "198.51.100.20" "443" "http" "1" "proxy.example.com"
expect_eq "outbound update: updates host, port, type, tls and keeps credentials intact" \
  "$(plutil -extract type raw -o - "$STUB/m.json") $(plutil -extract server raw -o - "$STUB/m.json") $(plutil -extract server_port raw -o - "$STUB/m.json") $(plutil -extract tls.enabled raw -o - "$STUB/m.json") $(plutil -extract tls.insecure raw -o - "$STUB/m.json") $(plutil -extract tls.server_name raw -o - "$STUB/m.json") $(plutil -extract username raw -o - "$STUB/m.json")" \
  "http 198.51.100.20 443 true false proxy.example.com alice"
# shellcheck disable=SC2329  # stubbed for write_outbound_meta without root
chown() { :; }
write_outbound_meta "$STUB/m.json" "$STUB/meta"
unset -f chown
expect_eq "outbound meta: records transport and auth flag without secrets" \
  "$(tr '\n' ' ' < "$STUB/meta")" "type=http tls=1 server_name=proxy.example.com auth=1 "
grep -qE 'alice|s3cr3t' "$STUB/meta" && ko "outbound meta: leaked credentials" "$(cat "$STUB/meta")" \
  || ok "outbound meta: never contains username or password"
expect_eq "verify: a restored config without a verified exit never loops" "$(vr "reason=proxy_auth" | head -1)" \
  "tunlock-apply: result=rollback_failed reason=proxy_auth restore_reason=entry_down"
# shellcheck disable=SC2034  # read by verify_or_roll_back, loaded by eval above
APPLY_TUN_WAIT=3
: > "$STUB/cli.log"; vr >/dev/null
expect_eq "verify: a definite failure is rolled back without extra waiting" "$(grep -c status "$STUB/cli.log")" "1"
printf 'verdict=blocked\nreason=no_tun\n' > "$STUB/porcelain"
: > "$STUB/cli.log"
expect_eq "verify: a missing TUN interface gets time before a rollback" \
  "$(vr | cut -d' ' -f1) $( (( $(grep -c status "$STUB/cli.log") > 1 )) && echo waited)" "roll_back waited"
rm -rf "$STUB"

# A verified exit whose open rules pf rejects is not a verified config: the
# guard keeps the earlier copy, so the installer can still roll back to it.
guard_setup; gt 2
cp "$STUB/db/last-good.conf" "$STUB/good"
echo PROBE_INTERVAL=6 >> "$STUB/conf"; echo 'phase=open' > "$STUB/pf_fail"
gt 2
expect_eq "guard: pf rejecting the open rules after a verified exit is a pf error" \
  "$(st egress_ok) $(st phase) $(st reason)" "1 emergency pf_error"
cmp -s "$STUB/db/last-good.conf" "$STUB/good" && ok "guard: rejected open rules keep the earlier verified config" \
  || ko "guard: rejected open rules keep the earlier verified config" "$(diff "$STUB/good" "$STUB/db/last-good.conf")"
printf '#!/bin/bash
[[ $1 == protect ]] || TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run %q status --porcelain
' "$T" > "$STUB/cli"
chmod +x "$STUB/cli"
expect_eq "verify: rejected open rules roll back to the earlier verified config" \
  "$(APPLY_FILE=$STUB/run/apply APPLY_TUN_WAIT=0 vr '' "$STUB/db/last-good.conf" | cut -d' ' -f1-3)" \
  "roll_back $STUB/db/last-good.conf reason=pf_error"
rm -rf "$STUB"

# ---- install: --confirm-off keeps off behind the password even with --sudoers (#60)
eval "$(sed -n '/^sudoers_entry()/,/^}/p' install.sh)"
expect_eq "sudoers lets off and direct run without a password by default" \
  "$(sudoers_entry me /t 0)" "me ALL=(root) NOPASSWD: /t protect, /t on, /t test, /t direct, /t direct --end-held, /t off, /t off --end-held"
expect_eq "sudoers with --confirm-off leaves off and direct out" \
  "$(sudoers_entry me /t 1)" "me ALL=(root) NOPASSWD: /t protect, /t on, /t test"

# ---- uninstall: never delete state before pf confirms rules and reference are gone
un_setup() {
  STUB=$(mktemp -d); export STUB
  R=$STUB/root
  mkdir -p "$R/prefix/libexec/tunlock" "$R/prefix/etc" "$R/db" "$R/run" "$R/daemons"
  # Installed CLI stand-in: real config parser, every other command a no-op.
  printf '#!/bin/bash\n[[ $1 == config ]] && exec /bin/bash %q config\nexit 0\n' "$PWD/bin/tunlock" > "$R/prefix/libexec/tunlock/tunlock"
  chmod +x "$R/prefix/libexec/tunlock/tunlock"
  cp "$F/good.conf" "$R/prefix/etc/tunlock.conf"
  echo 4242 > "$R/run/token"; echo protected > "$R/db/mode"; : > "$R/daemons/tunlock.guard.plist"
  echo 'block drop quick all label "tunlock-x"' > "$STUB/anchor"
}
un() { SUDO_USER='' TUNLOCK_TEST_PATH=$STUBS TUNLOCK_TEST_ROOT=$R ./uninstall.sh >/dev/null 2>&1; echo $?; }
kept() { [[ -s $R/run/token && -e $R/db/mode && -e $R/daemons/tunlock.guard.plist && -d $R/prefix/libexec/tunlock ]] && echo kept || echo lost; }
un_setup; printf '   PF_ANCHOR="custom/tl"   # indented, quoted, commented\n' >> "$R/prefix/etc/tunlock.conf"
echo 'block drop quick all label "tunlock-x"' > "$STUB/anchor-custom_tl"; : > "$STUB/anchor"; touch "$STUB/flush_fail"
expect_eq "uninstall checks the anchor the config really names" "$(un) $(kept)" "1 kept"
rm -f "$STUB/flush_fail"
expect_eq "uninstall clears the configured anchor" "$(un) $(grep -c tunlock "$STUB/anchor-custom_tl")" "0 0"
rm -rf "$STUB"
un_setup; echo 'PF_ANCHOR=bad anchor!' >> "$R/prefix/etc/tunlock.conf"
expect_eq "uninstall stops when the config cannot be read" "$(un) $(kept)" "1 kept"; rm -rf "$STUB"
un_setup; rm -f "$R/prefix/etc/tunlock.conf"
expect_eq "uninstall works without a config" "$(un)" "0"; rm -rf "$STUB"
un_setup; touch "$STUB/release_fail"
expect_eq "uninstall stops before deleting anything when pf keeps the reference" "$(un) $(kept)" "1 kept"; rm -rf "$STUB"
un_setup; touch "$STUB/read_fail"
expect_eq "uninstall stops before deleting anything when pf does not answer" "$(un) $(kept)" "1 kept"; rm -rf "$STUB"
un_setup; touch "$STUB/flush_fail"
expect_eq "uninstall stops before deleting anything when the rules stay" "$(un) $(kept)" "1 kept"; rm -rf "$STUB"
un_setup
expect_eq "uninstall removes everything once pf confirms" \
  "$(un) $(kept) $(cat "$STUB/release.log") $([[ -e $R/prefix/libexec/tunlock || -e $R/db || -e $R/run ]] && echo leftovers || echo clean)" \
  "0 lost released clean"
rm -rf "$STUB"

# TUN subnet: system-stack clients answer from a peer inside it
expect_eq "tun subnet from the mask" "$(TUNLOCK_CONF=$F/good.conf $T config | grep '^TUN_MASK=')" "TUN_MASK=0xfffffffc"
pr=$(TUNLOCK_CONF=$F/good.conf $T render-rules probe utun7 en0)
expect_eq "probe: the TUN stack's internal leg passes, both ways" \
  "$(grep -c 'on utun7 inet from 10.20.0.0/30 to 10.20.0.0/30 no state' <<< "$pr")" "2"
expect_eq "probe: still only the probe may leave the subnet" \
  "$(grep 'pass out quick on utun7' <<< "$pr" | grep -vc -e '10.20.0.0/30 to 10.20.0.0/30' -e '1.1.1.1 port 443')" "0"
tmpm=$(mktemp); sed 's/^TUN_MASK=.*/TUN_MASK=0xffffff00/' "$F/good.conf" > "$tmpm"
expect_eq "probe: a /24 TUN subnet" "$(TUNLOCK_CONF=$tmpm $T render-rules probe utun7 en0 | grep -c '10.20.0.0/24 to 10.20.0.0/24')" "2"
sed -i '' 's/^TUN_MASK=.*/TUN_MASK=/' "$tmpm"
expect_eq "probe: without a known mask no internal leg is opened" \
  "$(TUNLOCK_CONF=$tmpm $T render-rules probe utun7 en0 | grep -c -e '/32 to' -e '/30 to')" "0"
rm -f "$tmpm"
guard_setup; sed -i '' 's/^TUN_MASK=.*/TUN_MASK=/' "$STUB/conf"; touch "$STUB/egress_never"; rm -f "$STUB/egress"; gt 1
expect_eq "guard: learns the TUN subnet from the interface when no mask is set" \
  "$(grep -c '10.20.0.0/30 to 10.20.0.0/30' "$STUB/anchor")" "2"
rm -rf "$STUB"

# ---- UPSTREAM=proxy: no server, no SSH; the TUN client talks to a proxy directly
pxc=$(mktemp); printf 'UPSTREAM=proxy\nPROXY_HOST=198.51.100.20\nPROXY_PORT=8080\nTUN_ADDR=10.20.0.1\nTUN_MASK=0xfffffffc\n' > "$pxc"
pr=$(TUNLOCK_CONF=$pxc $T render-rules open utun7 en0)
expect_eq "proxy: only the proxy is reachable outside the tunnel (tcp+udp)" \
  "$(grep -c 'to 198.51.100.20 port 8080' <<< "$pr") $(grep -c 'port 22' <<< "$pr")" "2 0"
expect_eq "proxy: the expected exit defaults to the proxy's IP" \
  "$(TUNLOCK_CONF=$pxc $T config | grep -E '^(EXPECTED_EGRESS|ENTRY_HOST)=' | tr '\n' ' ')" "EXPECTED_EGRESS=198.51.100.20 ENTRY_HOST=198.51.100.20 "
expect_eq "proxy: no SSH is run" "$(TUNLOCK_CONF=$pxc $T ssh-command)" "none: UPSTREAM=proxy runs no SSH"
for bad in 'PROXY_HOST=proxy.example.com' 'PROXY_PORT=99999' 'UPSTREAM=vpn'; do
  tmpx=$(mktemp); grep -v "^${bad%%=*}=" "$pxc" > "$tmpx"; echo "$bad" >> "$tmpx"
  if out=$(TUNLOCK_CONF=$tmpx $T config 2>&1); then ko "proxy: rejects $bad" "$out"; else ok "proxy: rejects $bad"; fi
  rm -f "$tmpx"
done
guard_setup; cp "$pxc" "$STUB/conf"; echo PROBE_INTERVAL=5 >> "$STUB/conf"; echo 198.51.100.20 > "$STUB/egress"; rm -f "$STUB/ssh_up"; gt 2
expect_eq "proxy: guard opens once the exit is the proxy's IP, without any SSH" \
  "$(st phase) $(st egress_ok) $(st ssh) $(st upstream) $(verdict)" "open 1 none proxy protected"
rm -rf "$STUB"
guard_setup; cp "$pxc" "$STUB/conf"; echo PROBE_INTERVAL=5 >> "$STUB/conf"; echo 198.51.100.20 > "$STUB/egress"
printf '#!/bin/bash\n[[ $1 == 0 ]] && { rm -f "$STUB/egress"; sleep 6; }\n[[ $1 -ge 1 ]] && sleep 3\nexit 0\n' > "$hook"; chmod +x "$hook"; gt 4 "$hook"
expect_eq "proxy: proxy stops answering for several checks -> tunnel closed" "$(st phase) $(st egress_ok) $(verdict)" "probe 0 blocked"
rm -rf "$STUB"
guard_setup; cp "$pxc" "$STUB/conf"; echo 203.0.113.99 > "$STUB/egress"; gt 2
expect_eq "proxy: a different exit IP never opens" "$(st phase) $(st egress_ok) $(verdict)" "probe 0 blocked"
rm -rf "$STUB" "$pxc"

# The exact file Tunlock.app writes in proxy mode must load
appx=$(mktemp); printf '%s\n' "# Written by Tunlock.app. See tunlock.conf.example for all options." \
  "# The proxy's login and password live only in the TUN app." "UPSTREAM=proxy" "PROXY_HOST=198.51.100.20" \
  "PROXY_PORT=8080" "TUN_ADDR=10.20.0.1" "TUN_MASK=0xfffffffc" "PROBE_INTERVAL=30" 'TUN_SERVICE=""' > "$appx"
if out=$(TUNLOCK_CONF=$appx $T render-rules block "" en0 2>&1); then ok "proxy: the app's config format loads"; else ko "proxy: the app's config format loads" "$out"; fi
rm -f "$appx"

# ---- exit by country: pin an IP, a country, or both
geo() { # extra config lines..., then runs 2 guard ticks
  guard_setup; for l in "$@"; do echo "$l" >> "$STUB/conf"; done; gt 2
}
geo EXPECTED_COUNTRY=NL
expect_eq "geo: pinned IP and the right country opens" "$(st phase) $(st egress_ok) $(st egress_country)" "open 1 NL"; rm -rf "$STUB"
geo EXPECTED_COUNTRY=us
expect_eq "geo: the right IP in the wrong country stays closed" "$(st phase) $(st egress_ok) $(verdict)" "probe 0 blocked"; rm -rf "$STUB"
geo EXPECTED_EGRESS=any EXPECTED_COUNTRY=NL
expect_eq "geo: any IP accepted within the country (rotating exits)" "$(st phase) $(st egress_ok)" "open 1"; rm -rf "$STUB"
guard_setup; printf 'EXPECTED_EGRESS=any\nEXPECTED_COUNTRY=NL\n' >> "$STUB/conf"; echo 192.0.2.77 > "$STUB/egress"; gt 2
expect_eq "geo: a new IP in the same country keeps it open" "$(st phase) $(st egress_ip)" "open 192.0.2.77"; rm -rf "$STUB"
bad_conf "EXPECTED_EGRESS=any without a country" "EXPECTED_EGRESS=any"
bad_conf "a bad country code" "EXPECTED_COUNTRY=USA"

GITHUB_ACTIONS='' TUNLOCK_PF_LIVE=1 bash tests/pf-live.sh >/dev/null 2>&1; rc=$?
expect_eq "pf-live refuses to run outside CI (it would cut the network)" "$rc" "2"

# Restarted guard: reset old connections again only if the outside policy changed
guard_setup; gt 1; gt 1
expect_eq "restart with the same policy keeps connections" "$(wc -l < "$STUB/states.log" | tr -d ' ')" "1"
echo 'BYPASS_NETS="10.9.0.0/16"' >> "$STUB/conf"; gt 1
expect_eq "restart after an exception changed resets old connections" "$(wc -l < "$STUB/states.log" | tr -d ' ')" "2"
sed -i '' 's/^VPS_IP=.*/VPS_IP=203.0.113.11/' "$STUB/conf"; echo 'EXPECTED_EGRESS=203.0.113.10' >> "$STUB/conf"; gt 1
expect_eq "restart after the server/proxy changed resets old connections" "$(wc -l < "$STUB/states.log" | tr -d ' ')" "3"
rm -rf "$STUB"
# Same host and port, proxy -> ssh: proxy allowed UDP too, so reset again
guard_setup; printf 'UPSTREAM=proxy\nPROXY_HOST=203.0.113.10\nPROXY_PORT=22\nTUN_ADDR=10.20.0.1\nTUN_MASK=0xfffffffc\n' > "$STUB/conf"; gt 1
cp "$F/good.conf" "$STUB/conf"; gt 1
expect_eq "restart after proxy -> ssh on the same host:port resets old connections" "$(wc -l < "$STUB/states.log" | tr -d ' ')" "2"
rm -rf "$STUB"

bad_conf "a host name for VPS_IP" "VPS_IP=vps.example.com"
bad_conf "an octet over 255" "VPS_IP=203.0.113.300"
bad_conf "unknown keys" "SSH_OPTS=-o ProxyCommand=evil"
bad_conf "other ssh options in SSH_FORWARD" 'SSH_FORWARD="-o ProxyCommand=x -D 1080"'
bad_conf "shell syntax in SSH_FORWARD" 'SSH_FORWARD="-D 1080;id"'
bad_conf "a probe URL with a host name" "PROBE_URL=https://one.one.one.one/cdn-cgi/trace"
bad_conf "a bad mask" "TUN_MASK=255.255.255.252"
bad_conf "a tiny probe interval" "PROBE_INTERVAL=1"
bad_conf "a bad user" 'SSH_USER=$(id)'

# ---- ai-clients: what would reconnect directly once off
expect_eq "ai-clients finds a running client by process name" "$(TUNLOCK_AI_APPS="nope bash" $T ai-clients)" "bash"
expect_eq "ai-clients is empty and succeeds when none run" "$(TUNLOCK_AI_APPS="nope-1 nope-2" $T ai-clients; echo "rc=$?")" "rc=0"
psfail=$(mktemp -d); printf '#!/bin/bash\nexit 1\n' > "$psfail/ps"; chmod +x "$psfail/ps"
expect_eq "ai-clients fails when the process list cannot be read" \
  "$(TUNLOCK_TEST_PATH=$psfail $T ai-clients 2>&1; echo "rc=$?")" "tunlock: cannot list processes"$'\n'"rc=1"
rm -rf "$psfail"

google_ps=$(mktemp -d); cp "$STUBS"/* "$google_ps/"
cat > "$google_ps/ps" <<'STUB'
#!/bin/bash
case ${*: -1} in
  comm=) cat "${0%/*}/comms" ;;
  args=) cat "${0%/*}/args" ;;
esac
STUB
chmod +x "$google_ps/ps"
google_bundle() {
  local bundle=$google_ps/$1.app
  mkdir -p "$bundle/Contents"
  plutil -create xml1 "$bundle/Contents/Info.plist"
  plutil -insert CFBundleIdentifier -string "$2" "$bundle/Contents/Info.plist"
  plutil -insert CFBundleShortVersionString -string "$3" "$bundle/Contents/Info.plist"
}
google_bundle 'Renamed Antigravity' com.google.antigravity 2.36.0
google_bundle 'Antigravity IDE' com.google.antigravity-ide 2.10.0
google_bundle 'Legacy Antigravity' com.google.antigravity 1.22.0
gemini_fixture="$google_ps/npm install/node_modules/@google/gemini-cli/dist"
mkdir -p "$gemini_fixture" "$google_ps/npm install/bin"
touch "$gemini_fixture/index.js"
ln -s ../node_modules/@google/gemini-cli/dist/index.js "$google_ps/npm install/bin/gemini"
printf '%s\n' \
  /opt/homebrew/Caskroom/antigravity-cli/1.5/antigravity \
  '/usr/bin/node' "$google_ps/Renamed Antigravity.app/Contents/MacOS/Electron" > "$google_ps/comms"
printf 'node --max-old-space-size=4096 %s --prompt /tmp/gemini\n' "$google_ps/npm install/bin/gemini" > "$google_ps/args"
expect_eq "ai-clients recognizes brewed agy, npm Gemini and the renamed Antigravity app" \
  "$(TUNLOCK_TEST_PATH=$google_ps $T ai-clients)" $'agy\nantigravity-app\ngemini'
expect_eq "off: new Google clients keep protection on after the app's confirmation" \
  "$(ack_off '' "$google_ps" '')" "1 unchanged used"
expect_eq "off: the app can confirm all three Google clients" \
  "$(ack_off $'agy\nantigravity-app\ngemini' "$google_ps" '')" "0 direct used"

gemini_bundle="${gemini_fixture%/dist}/bundle"
mkdir -p "$gemini_bundle"
touch "$gemini_bundle/gemini.js"
ln -sf ../node_modules/@google/gemini-cli/bundle/gemini.js "$google_ps/npm install/bin/gemini"
printf '%s\n' /usr/bin/node > "$google_ps/comms"
printf 'node %s\n' "$google_ps/npm install/bin/gemini" > "$google_ps/args"
expect_eq "ai-clients follows the npm Gemini command to the published bundle" \
  "$(TUNLOCK_TEST_PATH=$google_ps $T ai-clients)" "gemini"
printf 'node %s\n' "$gemini_bundle/gemini.js" > "$google_ps/args"
expect_eq "ai-clients recognizes Gemini launched directly through the npm bundle" \
  "$(TUNLOCK_TEST_PATH=$google_ps $T ai-clients)" "gemini"

printf '%s\n' agy /opt/bin/gemini /opt/bin/agy-helper > "$google_ps/comms"
: > "$google_ps/args"
expect_eq "ai-clients recognizes the CLI executable names and skips similarly named tools" \
  "$(TUNLOCK_TEST_PATH=$google_ps $T ai-clients)" $'agy\ngemini'

printf '%s\n' /usr/bin/node /tmp/Antigravity /tmp/antigravity-app \
  "$google_ps/Antigravity IDE.app/Contents/MacOS/Electron" \
  "$google_ps/Legacy Antigravity.app/Contents/MacOS/Electron" > "$google_ps/comms"
printf 'node /tmp/server.js --prompt %s\n' "$gemini_fixture/index.js" > "$google_ps/args"
expect_eq "ai-clients ignores Antigravity IDE, legacy or unrelated processes and Node arguments" \
  "$(TUNLOCK_TEST_PATH=$google_ps $T ai-clients)" ""
rm -rf "$google_ps"

expect_eq "off without a terminal does not ask (the app asks itself)" \
  "$(S=$(mktemp -d); TUNLOCK_AI_APPS=bash TUNLOCK_TEST_NO_GUARD=1 TUNLOCK_TEST_PATH=$STUBS TUNLOCK_STATE_DIR=$S/db TUNLOCK_RUN_DIR=$S/run STUB=$S $T off 2>&1 | grep -c 'Turn off anyway'; rm -rf "$S")" "0"

# ---- leak test: "no answer" proves blocking only from a target known to answer
# Own stubs: $LT/<switch> files say what answers. direct4/direct6/route6: the
# leak paths; ctrl4: 1.1.1.1 answers through the tunnel; ctrl_udp: 1.1.1.1
# answers DNS through the tunnel as itself (whoami = the exit), ctrl_udp_fake:
# something else answers in its place; udp: the direct UDP query; has6/v6gw:
# the network has IPv6 and an IPv6 router; mac2: another router behind the
# same fe80::1.
LTS=$(mktemp -d); cp "$STUBS"/* "$LTS/"
cat > "$LTS/curl" <<'STUB'
#!/bin/bash
v='' bound=0 url=''
for a in "$@"; do case $a in -4) v=4 ;; -6) v=6 ;; --interface) bound=1 ;; https://*) url=$a ;; esac; done
if [[ $url == */cdn-cgi/trace ]]; then echo "ip=203.0.113.10"; exit 0; fi
case $v$bound in
  41) f=direct4 ;; 40) f=ctrl4 ;; 61) f=direct6 ;; 60) f=route6 ;; *) exit 2 ;;
esac
[[ -e $STUB/$f ]] || exit 28
STUB
cat > "$LTS/nc" <<'STUB'
#!/bin/bash
cat > /dev/null
for a in "$@"; do [[ $a == -b ]] && { [[ ! -e $STUB/udp ]] || printf 'answer'; }; done
exit 0
STUB
cat > "$LTS/ndp" <<'STUB'
#!/bin/bash
echo "Neighbor                                Linklayer Address  Netif Expire    St Flgs Prbs"
[[ -e $STUB/mac2 ]] && mac=aa:bb:cc:00:00:02 || mac=aa:bb:cc:00:00:01
echo "fe80::1%en0                             $mac  en0 permanent R"
STUB
cat > "$LTS/route" <<'STUB'
#!/bin/bash
[[ -e $STUB/v6gw ]] && echo "    gateway: fe80::1%en0"
exit 0
STUB
cat > "$LTS/ifconfig" <<'STUB'
#!/bin/bash
if [[ ${1:-} == -a ]]; then exec cat tests/fixtures/ifconfig.txt; fi
echo "  inet 192.168.1.45 netmask 0xffffff00"
[[ -e $STUB/has6 ]] && echo "  inet6 2001:db8::5 prefixlen 64 autoconf secured"
exit 0
STUB
cat > "$LTS/dig" <<'STUB'
#!/bin/bash
[[ -e $STUB/dig_timeout_all ]] && exit 9
[[ " $* " == *" whoami.cloudflare "* ]] || exit 0
[[ -e $STUB/dig_timeout ]] && exit 9
if [[ -e $STUB/ctrl_udp ]]; then echo '"203.0.113.10"'; elif [[ -e $STUB/ctrl_udp_fake ]]; then echo '"198.18.0.7"'; fi
exit 0
STUB
chmod +x "$LTS"/*
lt() { # mode, then switches to create; prints the result lines and the labelled SKIP/PASS/FAIL tags
  STUB=$(mktemp -d); mkdir -p "$STUB/db" "$STUB/run"; export STUB
  echo "$1" > "$STUB/db/mode"; shift
  touch "$STUB/enabled"; echo 'block drop quick all label "tunlock-x"' > "$STUB/anchor"
  local f; for f in "$@"; do touch "$STUB/$f"; done
  TUNLOCK_TEST_PATH=$LTS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
    $T test 2>&1 | awk '/^(PASS|FAIL|SKIP|INFO) +direct|^(PASS|FAIL|SKIP|INFO) +IPv6|^UNCONFIRMED=|^RESULT=/ { print ($1 ~ /^UNCONFIRMED=/ ? $0 : $1) }' | paste -sd' ' -
}
expect_eq "leak test: IPv6 without a reference run on this network stays unconfirmed" \
  "$(lt protected ctrl4 ctrl_udp has6 v6gw)" "PASS PASS SKIP SKIP UNCONFIRMED=ipv6 RESULT=pass"
expect_eq "leak test: no IPv6 on the network says IPv6 blocking is unconfirmed" \
  "$(lt protected ctrl4 ctrl_udp)" "PASS PASS SKIP UNCONFIRMED=ipv6 RESULT=pass"
expect_eq "leak test: IPv4 without an answer through the tunnel is not proof: incomplete" \
  "$(lt protected ctrl_udp)" "SKIP PASS SKIP UNCONFIRMED=ipv4 ipv6 RESULT=incomplete"
expect_eq "leak test: no UDP through the tunnel leaves UDP unconfirmed" \
  "$(lt protected ctrl4)" "PASS SKIP SKIP UNCONFIRMED=udp ipv6 RESULT=pass"
expect_eq "leak test: a DNS answer that is not from 1.1.1.1 does not confirm UDP blocking" \
  "$(lt protected ctrl4 ctrl_udp_fake)" "PASS SKIP SKIP UNCONFIRMED=udp ipv6 RESULT=pass"
expect_eq "leak test: a timed-out UDP control is a SKIP and the test goes on" \
  "$(lt protected ctrl4 dig_timeout has6 v6gw)" "PASS SKIP SKIP SKIP UNCONFIRMED=udp ipv6 RESULT=pass"
expect_eq "leak test: DNS timing out everywhere does not end the test" \
  "$(lt protected ctrl4 dig_timeout_all)" "PASS SKIP SKIP UNCONFIRMED=udp ipv6 RESULT=pass"
expect_eq "leak test: a direct answer is a leak whatever the control says" \
  "$(lt protected ctrl_udp direct4 has6 v6gw direct6)" "FAIL PASS FAIL SKIP UNCONFIRMED=ipv6 RESULT=fail"
# A direct reference run on this network makes IPv6 provable.
STUB_KEEP=$(mktemp -d)
lt_chain() { # mode switches...: like lt, on one persistent state dir
  local mode=$1; shift
  STUB=$STUB_KEEP; mkdir -p "$STUB/db" "$STUB/run"; export STUB
  rm -f "$STUB"/direct6 "$STUB"/route6; echo "$mode" > "$STUB/db/mode"
  touch "$STUB/enabled"; echo 'block drop quick all label "tunlock-x"' > "$STUB/anchor"
  local f; for f in "$@"; do touch "$STUB/$f"; done
  TUNLOCK_TEST_PATH=$LTS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
    $T test 2>&1 | awk '/^(PASS|FAIL|SKIP|INFO) +direct|^(PASS|FAIL|SKIP|INFO) +IPv6|^UNCONFIRMED=|^RESULT=/ { print ($1 ~ /^UNCONFIRMED=/ ? $0 : $1) }' | paste -sd' ' -
}
expect_eq "leak test: the direct run is reference only and saves the IPv6 baseline" \
  "$(lt_chain direct ctrl4 ctrl_udp has6 v6gw direct6 route6) $(awk '{ print $1, $2 }' "$STUB_KEEP/db/ipv6-baseline")" \
  "INFO INFO INFO INFO RESULT=baseline en0|fe80::1%en0|aa:bb:cc:00:00:01|2001:db8:0:0 1"
expect_eq "leak test: after that reference, no IPv6 answer counts as blocked" \
  "$(lt_chain protected ctrl4 ctrl_udp has6 v6gw)" "PASS PASS PASS PASS UNCONFIRMED= RESULT=pass"
expect_eq "leak test: another network behind the same router address gets no reference" \
  "$(lt_chain protected ctrl4 ctrl_udp has6 v6gw mac2; rm -f "$STUB_KEEP/mac2")" "PASS PASS SKIP SKIP UNCONFIRMED=ipv6 RESULT=pass"
awk '{ $3 = $3 - 90000; print }' "$STUB_KEEP/db/ipv6-baseline" > "$STUB_KEEP/b" && mv "$STUB_KEEP/b" "$STUB_KEEP/db/ipv6-baseline"
expect_eq "leak test: a reference older than a day proves nothing" \
  "$(lt_chain protected ctrl4 ctrl_udp has6 v6gw)" "PASS PASS SKIP SKIP UNCONFIRMED=ipv6 RESULT=pass"
rm -rf "$STUB_KEEP" "$LTS"

# ---- automatic background service update (#103)
if command -v swiftc >/dev/null; then
  AU=$(mktemp -d)
  AU_FLAGS=()
  CLT_MAP=/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
  if [[ $(xcode-select -p 2>/dev/null || true) == /Library/Developer/CommandLineTools && -s $CLT_MAP ]]; then
    : > "$AU/empty.modulemap"
    printf '{"version":0,"case-sensitive":"false","roots":[{"type":"directory","name":"%s","contents":[{"type":"file","name":"module.modulemap","external-contents":"%s"}]}]}' \
      "${CLT_MAP%/*}" "$AU/empty.modulemap" > "$AU/overlay.yaml"
    AU_FLAGS=(-vfsoverlay "$AU/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$AU/overlay.yaml")
  fi
  printf 'let embeddedReleasePublicKeyBase64 = ""\n' > "$AU/key.swift"
  cat > "$AU/signer.swift" <<'SWIFT'
import CryptoKit
import Foundation
let args = CommandLine.arguments
if args.count == 2 && args[1] == "gen" {
    let key = Curve25519.Signing.PrivateKey()
    print(key.rawRepresentation.base64EncodedString())
    print(key.publicKey.rawRepresentation.base64EncodedString())
} else if args.count == 4 && args[1] == "sign" {
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: args[2])!)
    let data = try Data(contentsOf: URL(fileURLWithPath: args[3]))
    print(try key.signature(for: data).base64EncodedString())
} else { exit(2) }
SWIFT
  swiftc -swift-version 5 -parse-as-library ${AU_FLAGS[@]+"${AU_FLAGS[@]}"} -framework CryptoKit \
    app/Helpers/VerifyUpdate.swift "$AU/key.swift" -o "$AU/tunlock-verify"
  swiftc -swift-version 5 ${AU_FLAGS[@]+"${AU_FLAGS[@]}"} -framework CryptoKit \
    "$AU/signer.swift" -o "$AU/signer"

  keys=$("$AU/signer" gen)
  PRIV_KEY=$(sed -n '1p' <<< "$keys")
  PUB_KEY=$(sed -n '2p' <<< "$keys")
  keys2=$("$AU/signer" gen)
  OTHER_PUB_KEY=$(sed -n '2p' <<< "$keys2")

  make_fake_backend() { # dir version [install_body]
    local d=$1 v=$2 body=${3:-'echo "ARGS:$*" > "$TUNLOCK_AUTOUPDATE_RECORD"'}
    rm -rf "$d"
    mkdir -p "$d/bin/codex-zsh" "$d/launchd"
    printf '#!/bin/bash\nVERSION=%s\n' "$v" > "$d/bin/tunlock"
    printf '#!/bin/bash\n%s\n' "$body" > "$d/install.sh"
    printf 'export PATH=$PATH\n' > "$d/bin/codex-zsh/.zshenv"
    chmod 755 "$d/bin/tunlock" "$d/install.sh"
    chmod 644 "$d/bin/codex-zsh/.zshenv"
    bash tools/make-manifest.sh "$d" "$v"
    "$AU/signer" sign "$PRIV_KEY" "$d/MANIFEST" > "$d/MANIFEST.sig"
    chmod 644 "$d/MANIFEST.sig"
  }

  # 1. Valid manifest + semver 0.10.0 > 0.9.0 + 0700 staging
  make_fake_backend "$AU/b1" "0.10.0"
  vout=$("$AU/tunlock-verify" --source "$AU/b1" --staging "$AU/st1" --installed-version 0.9.0 --public-key "$PUB_KEY" 2>&1)
  expect_eq "autoupdate verify: valid signed manifest stages 0.10.0 over 0.9.0 with mode 700" \
    "$(grep -E '^(status|version)=' <<< "$vout" | paste -sd' ' -) | $(stat -f %Lp "$AU/st1") | $(test -x "$AU/st1/install.sh" && echo x)" \
    "status=ok version=0.10.0 | 700 | x"

  # 2. TOCTOU: mutating source after staging does not alter staged file
  orig_hash=$(shasum -a 256 "$AU/st1/install.sh" | awk '{ print $1 }')
  echo "evil" >> "$AU/b1/install.sh"
  after_hash=$(shasum -a 256 "$AU/st1/install.sh" | awk '{ print $1 }')
  expect_eq "autoupdate TOCTOU: modifying source after staging does not affect staged copy" \
    "$after_hash" "$orig_hash"

  # 3. Tampered file fails verification and removes staging
  vout=$("$AU/tunlock-verify" --source "$AU/b1" --staging "$AU/st2" --installed-version 0.9.0 --public-key "$PUB_KEY" 2>&1 || true)
  expect_eq "autoupdate verify: tampered file is rejected and staging is deleted" \
    "$(awk -F= '$1 == "reason" { print $2; exit }' <<< "$vout") | $([[ -e $AU/st2 ]] && echo exists || echo gone)" \
    "hash_mismatch | gone"

  # 4. Symlink in source is rejected
  make_fake_backend "$AU/bsym" "0.10.0"
  rm -f "$AU/bsym/bin/codex-zsh/.zshenv"
  ln -s /etc/hosts "$AU/bsym/bin/codex-zsh/.zshenv"
  vout=$("$AU/tunlock-verify" --source "$AU/bsym" --staging "$AU/stsym" --installed-version 0.9.0 --public-key "$PUB_KEY" 2>&1 || true)
  expect_eq "autoupdate verify: symlink in backend is rejected" \
    "$(awk -F= '$1 == "reason" { print $2; exit }' <<< "$vout") | $([[ -e $AU/stsym ]] && echo exists || echo gone)" \
    "file_missing | gone"

  # 5. Wrong signature / missing signature / missing key
  make_fake_backend "$AU/b2" "0.10.0"
  vout=$("$AU/tunlock-verify" --source "$AU/b2" --staging "$AU/st3" --installed-version 0.9.0 --public-key "$OTHER_PUB_KEY" 2>&1 || true)
  expect_eq "autoupdate verify: wrong key rejects signature" \
    "$(awk -F= '$1 == "reason" { print $2; exit }' <<< "$vout")" "bad_signature"

  rm -f "$AU/b2/MANIFEST.sig"
  vout=$("$AU/tunlock-verify" --source "$AU/b2" --staging "$AU/st4" --installed-version 0.9.0 --public-key "$PUB_KEY" 2>&1 || true)
  expect_eq "autoupdate verify: missing signature is rejected as unsigned" \
    "$(awk -F= '$1 == "reason" { print $2; exit }' <<< "$vout")" "unsigned"

  make_fake_backend "$AU/b3" "0.10.0"
  vout=$("$AU/tunlock-verify" --source "$AU/b3" --staging "$AU/st5" --installed-version 0.9.0 2>&1 || true)
  expect_eq "autoupdate verify: empty embedded key rejects update" \
    "$(awk -F= '$1 == "reason" { print $2; exit }' <<< "$vout")" "no_key"

  # 6. Downgrade and same-version are rejected
  make_fake_backend "$AU/bold" "0.9.0"
  vout=$("$AU/tunlock-verify" --source "$AU/bold" --staging "$AU/st6" --installed-version 0.10.0 --public-key "$PUB_KEY" 2>&1 || true)
  expect_eq "autoupdate verify: downgrade is rejected" \
    "$(awk -F= '$1 == "reason" { print $2; exit }' <<< "$vout")" "downgrade"

  vout=$("$AU/tunlock-verify" --source "$AU/bold" --staging "$AU/st7" --installed-version 0.9.0 --public-key "$PUB_KEY" 2>&1 || true)
  expect_eq "autoupdate verify: same version is rejected" \
    "$(awk -F= '$1 == "reason" { print $2; exit }' <<< "$vout")" "same_version"

  # 7. Guard tick with valid signed bundle stages and bootstraps tunlock.autoupdate
  STUB=$(mktemp -d); export STUB; mkdir -p "$STUB/db" "$STUB/run" "$STUB/resolver"
  echo direct > "$STUB/db/mode"
  make_fake_backend "$AU/app-ok" "9.9.9"
  TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run TUNLOCK_RESOLVER_DIR=$STUB/resolver \
    TUNLOCK_APP_BACKEND="$AU/app-ok" TUNLOCK_VERIFY_BIN="$AU/tunlock-verify" TUNLOCK_TEST_PUBKEY="$PUB_KEY" \
    $T _guard-ticks 1 >/dev/null 2>&1
  expect_eq "autoupdate guard: valid signed newer bundle stages and launches launchd job" \
    "$(grep -c 'bootstrap system .*/autoupdate.plist' "$STUB/launchctl.log" 2>/dev/null || echo 0) | $(test -x "$STUB/db/staging/install.sh" && echo staged)" \
    "1 | staged"

  # 8. autoupdate-apply preserves --user, --sudoers, --confirm-off and cleans up staging
  printf 'USER_NAME=alice\nSUDOERS=1\nCONFIRM_OFF=1\n' > "$STUB/db/install.env"
  TUNLOCK_AUTOUPDATE_RECORD="$STUB/install-args" \
    TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
    $T autoupdate-apply >/dev/null 2>&1
  expect_eq "autoupdate apply: preserves user, sudoers, confirm-off and records updated status" \
    "$(cat "$STUB/install-args") | $(awk -F= '$1 == "state" { print $2 }' "$STUB/db/autoupdate-status") | $([[ -e $STUB/db/staging ]] && echo left || echo clean)" \
    "ARGS:--user alice --sudoers --confirm-off | updated | clean"
  rm -rf "$STUB"

  # 9. Guard tick with unsigned bundle does not launch installer and records failure
  STUB=$(mktemp -d); export STUB; mkdir -p "$STUB/db" "$STUB/run" "$STUB/resolver"
  echo direct > "$STUB/db/mode"
  make_fake_backend "$AU/app-unsigned" "9.9.9"
  rm -f "$AU/app-unsigned/MANIFEST.sig"
  TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run TUNLOCK_RESOLVER_DIR=$STUB/resolver \
    TUNLOCK_APP_BACKEND="$AU/app-unsigned" TUNLOCK_VERIFY_BIN="$AU/tunlock-verify" TUNLOCK_TEST_PUBKEY="$PUB_KEY" \
    $T _guard-ticks 1 >/dev/null 2>&1
  expect_eq "autoupdate guard: unsigned bundle is not installed and records reason" \
    "$(grep -c 'bootstrap system .*/autoupdate.plist' "$STUB/launchctl.log" 2>/dev/null || echo 0) | $(awk -F= '$1 == "reason" { print $2 }' "$STUB/db/autoupdate-status")" \
    "0 | unsigned"
  rm -rf "$STUB"

  # 10. Guard tick with downgrade does not launch installer and records downgrade
  STUB=$(mktemp -d); export STUB; mkdir -p "$STUB/db" "$STUB/run" "$STUB/resolver"
  echo direct > "$STUB/db/mode"
  make_fake_backend "$AU/app-old" "0.0.1"
  TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run TUNLOCK_RESOLVER_DIR=$STUB/resolver \
    TUNLOCK_APP_BACKEND="$AU/app-old" TUNLOCK_VERIFY_BIN="$AU/tunlock-verify" TUNLOCK_TEST_PUBKEY="$PUB_KEY" \
    $T _guard-ticks 1 >/dev/null 2>&1
  expect_eq "autoupdate guard: downgrade is skipped without launching installer" \
    "$(grep -c 'bootstrap system .*/autoupdate.plist' "$STUB/launchctl.log" 2>/dev/null || echo 0) | $(awk -F= '$1 == "reason" { print $2 }' "$STUB/db/autoupdate-status")" \
    "0 | downgrade"
  rm -rf "$STUB"

  # 11. Failing staged installer records install_failed and cleans up staging
  STUB=$(mktemp -d); export STUB; mkdir -p "$STUB/db" "$STUB/run"
  make_fake_backend "$AU/app-fail" "9.9.9" 'echo "install: bad config" >&2; exit 1'
  "$AU/tunlock-verify" --source "$AU/app-fail" --staging "$STUB/db/staging" --installed-version 0.1.0 --public-key "$PUB_KEY" >/dev/null
  printf 'state=updating\nversion=9.9.9\nmanifest_sha256=abc\nstarted=1\n' > "$STUB/run/autoupdate"
  printf 'USER_NAME=alice\nSUDOERS=0\nCONFIRM_OFF=0\n' > "$STUB/db/install.env"
  rc=0
  TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$F/good.conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
    $T autoupdate-apply >/dev/null 2>&1 || rc=$?
  expect_eq "autoupdate apply: installer failure is recorded with detail and staging is cleaned" \
    "$rc | $(awk -F= '$1 == "reason" { print $2 }' "$STUB/db/autoupdate-status") | $(awk -F= '$1 == "detail" { print $2 }' "$STUB/db/autoupdate-status") | $([[ -e $STUB/db/staging ]] && echo left || echo clean)" \
    "1 | install_failed | install: bad config | clean"
  rm -rf "$STUB" "$AU"
elif [[ ${GITHUB_ACTIONS:-} == true ]]; then ko "autoupdate tests" "no swiftc on the CI runner"
else echo "skip autoupdate tests (no swiftc)"; fi

# ---- held runs: tunlock run --hold, direct --end-held, config switch refusal (#151)
# 1. status --porcelain reports held and config
guard_setup; gt 1
h_conf_hash=$(shasum -a 256 < "$STUB/conf" | awk '{ print $1 }')
h_porcelain=$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T status --porcelain)
expect_eq "status --porcelain reports held=0 and active config hash" \
  "$(awk -F= '$1 == "held" { print $2 }' <<< "$h_porcelain") | $(awk -F= '$1 == "config" { print $2 }' <<< "$h_porcelain")" \
  "0 | $h_conf_hash"
rm -rf "$STUB"

# 2. run --hold registers pid/pgid/uid/start/config in HELD_DIR; plain direct refuses with held_runs
guard_setup; echo AI_NETS=none >> "$STUB/conf"; gt 1
h_conf_hash=$(shasum -a 256 < "$STUB/conf" | awk '{ print $1 }')
(
  TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
    $T run --hold --quiet --timeout 5 -- /bin/bash -c 'echo $$ > "$1"; sleep 30' _ "$STUB/held.pid" > "$STUB/run.out" 2>&1
) &
h_bg=$!
for (( i = 0; i < 40; i++ )); do
  [[ -s $STUB/held.pid ]] && break
  gt 1; sleep 0.2
done
h_pid=$(cat "$STUB/held.pid" 2>/dev/null || true)
h_porcelain=$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T status --porcelain)
expect_eq "run --hold: registers held session and status --porcelain reports held=1 and config" \
  "$([[ -n $h_pid && -f $STUB/run/held/$h_pid ]] && echo rec || echo missing) | $(awk -F= '$1 == "held" { print $2 }' <<< "$h_porcelain") | $(awk -F= '$1 == "config" { print $2 }' <<< "$h_porcelain")" \
  "rec | 1 | $h_conf_hash"

# Record survives guard restart (fresh _guard-ticks invocation)
gt 1
expect_eq "held: live record survives guard restart" "$(st held)" "1"

# direct without --end-held refuses with held_runs and leaves pf rules untouched
h_anchor_before=$(cat "$STUB/anchor")
h_rc=0
h_out=$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run $T direct --force 2>&1) || h_rc=$?
expect_eq "direct: refuses with held_runs even with --force and leaves pf unchanged" \
  "$h_rc | $(grep -c 'held_runs' <<< "$h_out") | $([[ $(cat "$STUB/anchor") == "$h_anchor_before" ]] && echo same || echo changed) | $(cat "$STUB/db/mode")" \
  "1 | 1 | same | protected"

# Even if mode=direct is written directly to state, guard_tick refuses and restores protected
echo direct > "$STUB/db/mode"; gt 1
expect_eq "guard: refuses direct mode while held session is alive and restores protected" \
  "$(st mode) | $(st refused) | $(cat "$STUB/db/mode") | $([[ $(cat "$STUB/anchor") == "$h_anchor_before" ]] && echo same || echo changed)" \
  "protected | held_runs | protected | same"

# Changing config hash: _held-check refuses for a different hash, allows the same hash
h_other_hash=0000000000000000000000000000000000000000000000000000000000000000
h_same_rc=0; h_same_n=$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T _held-check --config-hash "$h_conf_hash") || h_same_rc=$?
h_diff_rc=0; h_diff_n=$(TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_RUN_DIR=$STUB/run $T _held-check --config-hash "$h_other_hash") || h_diff_rc=$?
expect_eq "held: config hash check allows matching config and refuses different config" \
  "$h_same_rc:$h_same_n | $h_diff_rc:$h_diff_n" "0:0 | 1:1"

# Guard fails closed if started with a different config while a held session from old config is alive
cp "$STUB/conf" "$STUB/conf2"; echo "# changed" >> "$STUB/conf2"
TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf2 TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run TUNLOCK_RESOLVER_DIR=$STUB/resolver \
  $T _guard-ticks 1 >/dev/null 2>&1
expect_eq "guard: different config with live held session from old hash stays blocked with held_runs" \
  "$(st phase) | $(st reason)" "block | held_runs"

kill -KILL -- "-$h_pid" 2>/dev/null || true
wait "$h_bg" 2>/dev/null || true
gt 1
expect_eq "held: dead session is pruned automatically" \
  "$(st held) | $([[ -e $STUB/run/held/$h_pid ]] && echo left || echo pruned)" "0 | pruned"
rm -rf "$STUB"

# 3. direct --end-held terminates process group (SIGTERM -> SIGKILL -> verify -> pf_flush)
guard_setup; echo AI_NETS=none >> "$STUB/conf"; gt 1
(
  TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run \
    $T run --hold --quiet --timeout 5 -- /bin/bash -c 'trap "" TERM; sleep 30 & echo $$ > "$1"; wait' _ "$STUB/held.pid" > "$STUB/run.out" 2>&1
) &
h_bg=$!
for (( i = 0; i < 40; i++ )); do
  [[ -s $STUB/held.pid ]] && break
  gt 1; sleep 0.2
done
h_pid=$(cat "$STUB/held.pid" 2>/dev/null || true)
h_log=$STUB/order.log; : > "$h_log"
printf 'req-end end-held\n' > "$STUB/db/request"
echo direct > "$STUB/db/mode"
TUNLOCK_TEST_PATH=$STUBS TUNLOCK_CONF=$STUB/conf TUNLOCK_STATE_DIR=$STUB/db TUNLOCK_RUN_DIR=$STUB/run TUNLOCK_RESOLVER_DIR=$STUB/resolver \
  TUNLOCK_TEST_TERM_WAIT=1 TUNLOCK_TEST_KILL_WAIT=2 TUNLOCK_TEST_HELD_LOG="$h_log" \
  $T _guard-ticks 1 >/dev/null 2>&1
wait "$h_bg" 2>/dev/null || true
expect_eq "direct --end-held: ends SIGTERM-ignoring group via SIGKILL, verifies dead, then flushes pf" \
  "$(tr '\n' '|' < "$h_log") | $(verdict) | $(st held)" \
  "signal TERM $h_pid|signal KILL $h_pid|verified 0|pf_flush| | direct | 0"
rm -rf "$STUB"

# 4. PID reuse with different start time is rejected and pruned
guard_setup; gt 1
sleep 30 &
h_reuse=$!
mkdir -p "$STUB/run/held"
printf 'pid=%s\npgid=%s\nuid=%s\nstart=Thu Jan  1 00:00:00 1970\nconfig=%s\n' \
  "$h_reuse" "$h_reuse" "$(id -u)" "$(shasum -a 256 < "$STUB/conf" | awk '{ print $1 }')" > "$STUB/run/held/$h_reuse"
gt 1
expect_eq "held: record with mismatched start time (PID reuse) is discarded" \
  "$(st held) | $([[ -e $STUB/run/held/$h_reuse ]] && echo left || echo pruned)" "0 | pruned"
kill "$h_reuse" 2>/dev/null || true; wait "$h_reuse" 2>/dev/null || true
rm -rf "$STUB"

# 5. Plain tunlock run (without --hold) does not create a held record
run_case : -- --quiet --timeout 5 -- /bin/bash -c 'echo ok'
expect_eq "run: without --hold creates no held record" \
  "$(cat "$STUB/run.rc") | $(find "$STUB/run/held" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')" "0 | 0"
rm -rf "$STUB"

# The app's config model (Swift), when a Swift compiler is around.
if command -v swiftc >/dev/null; then
  while IFS= read -r line; do
    case $line in "ok   "*) ok "${line#ok   }" ;; "FAIL "*) ko "${line#FAIL }" ;; *) [[ -z $line ]] || ko "swift build: $line" ;; esac
  done < <(tests/swift-model.sh 2>&1)
elif [[ ${GITHUB_ACTIONS:-} == true ]]; then ko "swift model tests" "no swiftc on the CI runner"
else echo "skip swift model tests (no swiftc)"; fi

echo "$pass passed, $fail failed"
(( fail == 0 ))
