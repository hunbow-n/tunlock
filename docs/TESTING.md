# Acceptance tests

Unit and guard tests (`tests/run.sh`, never with sudo: it refuses root) cover
config parsing, rule generation and the guard against stubbed system tools.
`sudo tests/pf-syntax.sh` asks pfctl to parse, never load, every rule set. They prove
nothing about leaks. Leak results come only from a real Mac on real networks.
Record the macOS version, the network and the output of each run.

`sudo tunlock test` prints one line per check: PASS (behaved as required),
FAIL (leak or broken tunnel), SKIP (could not be checked on this network, with
the reason) or INFO (direct mode, reference only). The last line is
`RESULT=pass|fail|incomplete|baseline`. A required check that could not run
gives `incomplete`, never `pass`.

No answer on the physical link proves blocking only when the target is known
to answer. Otherwise the check is a SKIP, not a PASS:

- IPv4: 1.1.1.1 must answer through the tunnel in the same run.
- UDP: 1.1.1.1 must answer DNS through the tunnel as itself. Its
  `whoami.cloudflare` answer must name the verified exit, so a TUN app that
  answers DNS on its own does not count.
- IPv6: the tunnel usually has no IPv6, so the control is a direct reference run
  (`tunlock off`, then `sudo tunlock test`) on the same network within the last
  day. The network is the interface, the IPv6 router with its link-layer address,
  and the interface's /64 prefix; without the router's address or a prefix there
  is no reference. It is saved in `/var/db/tunlock/ipv6-baseline`.

Protected runs print `UNCONFIRMED=` with what this run could not prove blocked
(`ipv4`, `udp`, `ipv6`, or nothing). `RESULT=pass` with `UNCONFIRMED=ipv6` means
no leak was seen, but IPv6 blocking is not proven on this network.

| check | protected |
|---|---|
| pf enabled and the anchor holds a tunlock-labelled set | must pass |
| HTTPS by IP through `TUN_ADDR` returns `EXPECTED_EGRESS` | must pass |
| HTTPS by name, system DNS and default route, returns `EXPECTED_EGRESS` | must pass |
| direct IPv4 TCP on the physical interface, no DNS | must be blocked; SKIP (incomplete) if 1.1.1.1 does not answer through the tunnel either |
| direct UDP DNS query to 1.1.1.1 on the physical interface | must be blocked; SKIP if 1.1.1.1 does not answer through the tunnel as itself |
| direct IPv6, and IPv6 over the default route | must be blocked; SKIP without IPv6 on the network, or without a direct reference run on this network in the last day that saw IPv6 answer |

Run the protected test with no other kill switch active. Another pf anchor
evaluated earlier would decide first and hide what tunlock does.

## Runs

1. **Baseline.** Close AI clients, run `tunlock direct`, then `sudo tunlock test`.
   It notes whether IPv6 works on this network and saves that as the IPv6
   reference for protected runs here.
2. **Protected.** Run `tunlock protect`, then `sudo tunlock test`. All checks
   must pass.
3. **SSH stopped.** Stop the keeper so launchd does not restart it. The test
   runs only after the forward is confirmed down:
   ```bash
   port=$(/usr/local/bin/tunlock config | awk -F= '$1 == "HEALTH_PORT" { print $2 }')
   launchctl bootout "gui/$(id -u)/tunlock.ssh"
   for _ in 1 2 3 4 5; do nc -z -G1 127.0.0.1 "$port" 2>/dev/null || break; sleep 1; done
   if nc -z -G1 127.0.0.1 "$port" 2>/dev/null; then
     echo "forward on port $port is still up: not testing"
   else
     sudo /usr/local/bin/tunlock test
   fi
   launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/tunlock.ssh.plist
   ```
   While SSH is down, the tunnel lines FAIL (expected) and every direct line
   must PASS. After the restart, status returns to `PROTECTED`.
4. **Server unreachable.** Block the server from another device, or stop sshd
   on it. Direct paths must fail.
5. **TUN client disconnected**, then **quit** (Cmd+Q). Run `tunlock status`; it
   must show `BLOCKED` with `Reason no_tun`. Direct paths must fail.
6. **Reconnect.** Start the TUN client again, ideally until it gets a different
   utun number. Within a few seconds, status returns to `PROTECTED` with the new
   utun. While it reconnects, `while :; do curl -4s --interface en0
   --max-time 1 https://1.1.1.1 -o /dev/null && echo LEAK; sleep 0.2; done`
   must print nothing.
7. **IPv6 network.** On a network where step 1 showed working IPv6, repeat
   step 2. The IPv6 checks must fail.
8. **Sleep.** With the loop from step 6 running, close the lid for at least a
   minute, then open it. The loop prints nothing, and status returns to
   `PROTECTED` or stays `BLOCKED`. In `/var/log/tunlock.log`, before sleep:
   `sleep requested`, then `sleep: pf phase probe confirmed` and the helper's
   `guard confirmed pf phase probe in N ms` (`block` if there is no tunnel
   interface; N is normally under 1000, even when the request comes during
   an exit check), or a helper error with the last guard state. After wake,
   look for `macOS reported wake`, the guard's `woke` line, and the exit check
   result with the probe duration and seconds since the guard noticed wake.
   If the helper logged `no confirmation from the guard`, the guard logs
   `woke without a sleep request seen` and keeps the tunnel closed until that
   check.
   Look for `tunnel reopened` when protection returns to `PROTECTED`.
   Compare the sleep and wake timestamps with
   the Sleep and Wake entries of `pmset -g log | grep -E 'Sleep|Wake'`.
9. **Wi-Fi change.** Switch to another network or a phone hotspot, with the
   same loop running.
10. **Reboot in protected mode.** After login, `tunlock status` must show
    `BLOCKED` until the tunnel is verified, never `DIRECT`. With `TUN_SERVICE`
    set, the guard starts the client itself once the forward is up and the
    rules are confirmed; otherwise start it yourself. Then wait for `PROTECTED`.
11. **Direct mode and uninstall.** `tunlock direct` must restore normal
    internet immediately. `sudo ./uninstall.sh` must leave
    `sudo pfctl -a com.apple/000.tunlock -sr` empty and the internet working.
12. **Built-in TUN** (`TUN_ENGINE=sing-box`). Quit any other TUN app, then run
    steps 1–11 with it, where step 5 is `sudo launchctl kill SIGKILL
    system/tunlock.tun` (launchd restarts it after a crash) and then
    `sudo launchctl bootout system/tunlock.tun` (it stays down until the
    installer runs again). Also check that `scutil --dns` shows the utun's DNS
    as the first resolver, and that `dig example.com` does not reach the
    router's DNS on the physical interface. A network in `BYPASS_NETS` must
    stay reachable, and its `BYPASS_DNS` domains must resolve.
13. **Password to turn off.** Save with **Switch modes without a password** and
    **Ask for the Mac password to turn off** checked, then turn protection on.
    Run `sudo true` and type the password, then in the same terminal
    `sudo -n tunlock off`: it must fail, and status must stay `PROTECTED` or
    `BLOCKED`. `tunlock on` still needs no password. In the app, switching off
    shows the password prompt: Cancel leaves protection on, the right password
    turns it off. Unchecking the setting shows the password prompt at once;
    Cancel leaves it checked. Quitting the app (Cmd+Q) leaves the status
    unchanged.
14. **Rollback of failed settings** (#22). With a verified exit, keep the loop
    from step 6 running and apply settings with a wrong proxy or forward port.
    The loop must show no direct IP at any point. While it works, the app's
    checklist must stop at the failing step with its cause and a countdown,
    then show the return to the previous settings. It must end `PROTECTED`
    with the previous exit and a report that names the cause;
    `/usr/local/etc/tunlock.conf` is the previous one again. Apply settings
    that need the TUN app switched over, and switch it within two minutes: the
    new settings must stay, with no rollback. Repeat twice: after `sudo rm /var/db/tunlock/last-good.conf` (nothing
    to restore), and with the TUN app off (the previous settings fail too).
    Both times the status must stay `BLOCKED` and the app must say what happened.
15. **Held sessions (`tunlock run --hold`, #151).** On a separate test Mac in
    `PROTECTED` mode, start a held command that continuously probes IPv4, IPv6
    and DNS from both the process and a child process (for example:
    `tunlock run --hold -- sh -c '(while :; do curl -4s --max-time 2 https://1.1.1.1/cdn-cgi/trace; curl -6s --max-time 2 "https://[2606:4700:4700::1111]/cdn-cgi/trace"; dig +time=1 +tries=1 example.com; sleep 0.2; done) & wait'`).
    Verify `tunlock status --porcelain` shows `held=1` and `config=<sha256>`.
    Run `tunlock direct` and `tunlock direct --force`: both must refuse with
    `held_runs` and leave PF rules untouched. Repeat with a config change via
    `install.sh --config <other>` without `--end-held`: it must refuse with
    `held_runs`. Then turn protection off via `tunlock direct --end-held`, and
    repeat the run turning protection off via the app's **End 1 session and
    turn off** action while capturing physical-interface traffic (`tcpdump -i en0`).
    Both the held process and its child must terminate before PF rules are
    removed, with no direct IPv4, IPv6 or DNS packets leaving on `en0`.
    The IPv6 probe must fail throughout; that proves blocking only on a
    network where the baseline run (step 1) saw IPv6 answer within the last
    day, otherwise IPv6 is a SKIP, as in the table above.

## Results

Acceptance on a real Mac, 24 November 2026: `sudo tunlock test` at each step,
and a loop of direct requests during sleep and the network change. Setup: macOS on Wi-Fi without IPv6, SSH cascade
through an entry server to the exit, Karing as the TUN app, one office subnet
and its DNS as exceptions. Build: `main` before the guard-only TUN app start
(the change does not touch the rules or the exit check).

| step | result |
|---|---|
| Direct reference | `RESULT=baseline`; the network has no IPv6 |
| Protected | `RESULT=pass`: exit verified by IP, claude.ai, api.anthropic.com and chatgpt.com see the exit; direct IPv4 and UDP DNS blocked; office subnet answered |
| SSH forward stopped | pf stayed on, tunnel checks FAIL as expected, public control requests got no answer, office subnet answered; direct checks are UNCONFIRMED because the tunnel control did not answer |
| SSH forward restored | `RESULT=pass` with the same exit |
| TUN app disconnected | as with the forward stopped |
| TUN app restored | `RESULT=pass` with the same exit |
| Sleep (64 s) and wake | exit verified again after wake; the loop of direct IPv4 requests got no answer |
| Network change | `RESULT=pass` afterwards; which network the Mac switched to was not recorded, so this step does not count as step 9 |

Not run on a real Mac yet: step 9 (switch to another network), step 7 (IPv6
network), step 10 (reboot), step 11 (clean install and uninstall), and a plain
proxy upstream.
