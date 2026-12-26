<h1 align="center">Tunlock</h1>

<p align="center">
  <b>A fail-closed SSH tunnel for macOS.</b><br>
  Your Mac reaches the internet only through your own server.<br>
  If the tunnel breaks, the internet stops. It never falls back to your real IP.
</p>

<p align="center">
  macOS 14+ · menu bar app + CLI · MIT · <a href="https://github.com/hunbow-n/tunlock/releases/latest"><img src="https://img.shields.io/github/v/release/hunbow-n/tunlock?label=release" alt="Latest release" align="absmiddle"></a> · <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="docs/screenshots/en-light-menu.png" width="320" alt="Tunlock menu bar panel">
  &nbsp;
  <img src="docs/screenshots/en-dark-menu.png" width="320" alt="Tunlock menu bar panel, dark">
</p>

> **Preview.** 200+ tests run the guard against stubbed system tools, and the
> acceptance run on a real Mac passed: the exit was verified by IP and by what
> claude.ai, api.anthropic.com and chatgpt.com see; direct IPv4 and UDP DNS
> were blocked; with the SSH forward stopped or the TUN app disconnected pf
> stayed on, public control requests got no answer and the office exception
> kept working; after recovery and after sleep the exit was verified again.
> Not yet checked on a real Mac: a switch to another network, an IPv6
> network, a reboot, a clean install and uninstall, a plain proxy.
> [Results and the checklist](docs/TESTING.md#results): run it on your Mac
> before you rely on Tunlock.

## Why

You route your Mac through your own server: an SSH tunnel plus a TUN app such
as Karing or sing-box. Then the tunnel drops, the Mac wakes from sleep on
another Wi-Fi, or the TUN app quits, and apps quietly continue over your home,
office or mobile IP. Nothing tells you.

Tunlock closes that gap at the firewall level:

- **Kill switch in pf.** Outside the verified tunnel, nothing leaves: IPv4,
  IPv6, DNS and UDP, by IP or by name.
- **Verified exit.** The internet opens only after Tunlock sees traffic leave
  with your server's IP, and it re-checks regularly.
- **Keeps the tunnel up.** It reconnects SSH after drops, sleep and network
  changes, and rebinds pf without a direct-access window.
- **One switch.** On: firewall first, then SSH, then your TUN app. Off: nothing
  blocked, tunnel stopped.

## How it works

```
 apps ──► TUN app (utunN, e.g. 10.20.0.1) ──► SSH forward ──► [relay] ──► your server ──► internet
                                                                          exit IP is verified
 pf (Tunlock anchor): everything else is dropped, IPv6 included
```

Two background parts do the work. The app is only a remote control: closing it
changes nothing.

| part | runs as | job |
|---|---|---|
| **guard** | LaunchDaemon, root | owns the pf rules, checks the exit IP, writes the status |
| **SSH keeper** | LaunchAgent, you | runs `ssh -N` with your forwards while Tunlock is on |

While Tunlock is on, the guard moves between three phases, every 2 seconds and
on every network change:

| phase | when | what may leave the Mac |
|---|---|---|
| `block` | the TUN interface is missing | SSH to your server, DHCP, loopback, your exceptions |
| `probe` | TUN is up, exit not verified yet | the above, plus one HTTPS check through the tunnel |
| `open` | the check returned your server's IP | everything through the tunnel |

Every phase ends in `block drop quick all`. The guard returns to `probe` and
closes the tunnel when any of these happens: the exit IP differs, three checks
in a row get no answer, SSH goes down, the TUN interface changes, or the Mac
wakes from sleep. When the physical interface or IPv4 default gateway changes, the
guard closes the tunnel and checks the exit again in the same tick.

Without a local network event, a responsive exit is checked within the usual
`PROBE_INTERVAL` (30 s by default), plus the guard's tick and the time for the
check itself. An IP change that reverses between two checks can go unnoticed.
Traffic still follows the TUN interface. A smaller `PROBE_INTERVAL` (minimum
5 s) narrows this window and sends HTTPS checks more often.

**What makes the status trustworthy:**

- **Rules are confirmed.** Each rule set carries a hashed label. A phase counts
  only after pf reports that exact label.
- **It fails closed.** If pf rejects a rule set, the guard loads a minimal
  emergency block. If pf rejects that too, it takes the untrusted utun down.
- **Conflicts are detected.** If another firewall rule can decide before
  Tunlock's (another kill switch, a custom `/etc/pf.conf`), the status says
  **not protected** and names the rule.
- **Rebinding is atomic.** When the utun number changes after sleep, the anchor
  is replaced in one pf transaction, so the old block holds until the new
  rules are in.
- **Your pf setup is left alone.** Rules live in their own anchor under Apple's
  `com.apple/*`. Tunlock never edits `/etc/pf.conf` or reloads the root ruleset.

## Quick start

**You need** a TUN app (Karing, sing-box…), or nothing extra with the
[built-in TUN](#built-in-tun-no-extra-app), and one of these:

- **your own server** you can SSH into by IPv4 (host key in `~/.ssh/known_hosts`):
  Tunlock keeps the SSH tunnel up and the TUN app sends traffic into it;
- **or just a proxy** (IP, port, login, password) that already works in your TUN
  app: no server and no SSH needed, see [No server? Use your proxy](#no-server-use-your-proxy).

Tunlock manages the firewall (and SSH, if used) around the TUN app you already
use, or runs its own built-in one.

```bash
git clone https://github.com/hunbow-n/tunlock.git && cd tunlock
./build-app.sh                       # Xcode or Command Line Tools
cp -R build/Tunlock.app /Applications/ && open /Applications/Tunlock.app
```

1. The setup window opens on first launch. Enter your server and press **Check SSH**.
2. Turn on your TUN app, pick its interface from the detected list and press
   **Check exit IP**.
3. Optionally add exceptions (office or home network) and choose which VPN
   service Tunlock starts and stops.
4. Press **Save and apply**. One administrator prompt installs the background
   service. With **Switch modes without a password** checked, it never asks again.
   With **Ask for the Mac password to turn off** also checked, only switching
   off still asks, so an AI agent or a script cannot turn protection off on its
   own, even right after you typed a sudo password in the same terminal. The
   switch applies at once and asks for the password both ways.
   If applying fails, Tunlock says whether the settings were saved, which
   service did not start and whether protection holds now, with the installer's
   message below. If the previous guard stops and no replacement reports its
   state, the status says **Service not running**.
   If the installed service is not running when Tunlock opens (for example
   after a restart), the app starts it itself with one administrator prompt and
   shows **Starting the service** meanwhile; the menu also has **Start service**.
   If macOS has switched Tunlock's background items off, the menu says so and
   **Open Login Items** takes you to the setting: under **Allow in the
   Background**, turn on the items named “bash”. Otherwise the service does not
   start after a restart.
5. Flip the switch in the menu bar. If AI apps are still running when you
   switch off, confirm or cancel in the Tunlock panel.

<p align="center">
  <img src="docs/screenshots/en-light-exit.png" width="270" alt="Exit tab: pin by IP, country or both">
  <img src="docs/screenshots/en-light-activity.png" width="270" alt="Activity tab: events in plain words">
  <img src="docs/screenshots/en-foreign-menu.png" width="190" alt="The exit changed: pin it or keep it closed">
</p>

- **Exit tab.** Decide what counts as your exit: the exact IP (strictest), a
  country (for rotating proxies), or both. **Check the exit now** shows the IP
  and country, and one click pins them.
- **Activity tab.** New events appear while the tab is open, including network
  changes, exit checks, wake events, and SSH disconnects. When a verified exit
  changes its IP or country, the tab names the AI clients that were running then.
  The leak test is here too.
- **When the exit changes**, the menu says where to, keeps the internet closed
  and offers **Pin…**, but only for when you changed the server yourself.
- **Notifications** tell you when the internet closes and when protection
  returns. Short blips under four seconds are not reported.
- **What AI services see.** The exit check and the leak test also ask
  `claude.ai`, `api.anthropic.com` and `chatgpt.com` which address reached them
  (a TUN app's rules may route them differently), and the menu warns when the
  Mac's time zone does not match the exit's country, since sites can read it.
- **Before sleep** the tunnel closes; after waking it reopens only once the exit
  is verified again. A Mac that wakes on another Wi-Fi sends nothing through a
  tunnel that may have reconnected elsewhere.
- **Keep the Mac awake while AI clients run** (General, off by default) stops
  sleep from inactivity while a recognized AI client is open, so a long
  session is not cut off. The display can still turn off; closing the lid or
  choosing Sleep still puts the Mac to sleep. The menu shows when it is holding.

The build is ad-hoc signed and not notarized. A copy you build yourself opens
normally. The first time you open a downloaded copy, macOS blocks it: on macOS 15
and later, open System Settings → Privacy & Security and click **Open Anyway**;
on macOS 13 and 14, right-click the app and choose **Open**.

Later versions install from the app, without the DMG or the Gatekeeper prompt:
the arrow button at the bottom of the menu (**Check for Updates…**) downloads the
new release, checks its signature, replaces the app and restarts it. If
`/Applications/Tunlock.app` belongs to another user, macOS asks for an
administrator password. Tunlock also checks for updates once a day and asks
before installing; when it finds one, the menu shows **Tunlock X is available —
Update**. Settings → General → Updates shows the version and turns automatic
checks and automatic installs on or off. For signed releases in `/Applications/Tunlock.app`,
the background service verifies the release signature and updates itself automatically
within a minute while keeping your config, mode, `--sudoers`, and `--confirm-off`
settings (if protection is on, the tunnel stays closed until the exit is verified again).
Local or unsigned builds never auto-update: the panel shows an **Update service** card
that asks for the macOS password. If a new version needs settings to be changed or
re-applied, the app shows a warning with a direct link to Settings.

## Built-in TUN: no extra app

Tunlock ships sing-box and can run it itself instead of Karing: set
`TUN_ENGINE=sing-box` in the config and leave `TUN_SERVICE` empty. Nothing else
needs to be downloaded or installed.

- With `SSH_FORWARD="-D 127.0.0.1:1080"` nothing else is needed: sing-box sends
  traffic into the SSH SOCKS forward, and a `JUMP_HOST` cascade (two servers)
  works as before. SSH carries TCP only, so UDP is refused, never sent around.
- For a **SOCKS5 or HTTP (CONNECT)** proxy with the built-in TUN, configure
  the proxy directly in Tunlock's **Connection** settings: choose SOCKS5 or
  HTTP (optionally over TLS with certificate verification and optional SNI),
  and enter the IP, port, and optional login/password. The same IP and port
  feed both pf and sing-box. Tunlock writes the outbound to
  `/usr/local/etc/tunlock-proxy.json` (root-only, mode 600) and links it in
  `SINGBOX_OUTBOUND`; credentials never enter `tunlock.conf`, logs, status, or
  MCP. If the proxy rejects the login or password (SOCKS5 or HTTP 407),
  `tunlock on` stops waiting, the app and `tunlock status` report `proxy_auth`
  with a direct button to fix the credentials, and the internet stays blocked.
- For a manual outbound (e.g. Shadowsocks/VLESS or a custom file), write its
  [sing-box outbound](https://sing-box.sagernet.org/configuration/outbound/),
  tagged `"proxy"`, into a file owned by root with mode 600 and point
  `SINGBOX_OUTBOUND` at it (or choose **Manual outbound file** in Settings).
  With `UPSTREAM=proxy` its `server` and `server_port` must equal
  `PROXY_HOST` and `PROXY_PORT`; otherwise Tunlock refuses to apply and keeps
  the installed configuration in place.
- The guard starts sing-box (launchd job `tunlock.tun`) only behind confirmed
  firewall rules; `tunlock off` stops it. DNS goes through the tunnel. pf stays
  the lock: if sing-box stops, the internet stops.
- `tunlock render-singbox` prints the config it runs, changing nothing.

> **Preview.** The built-in TUN passes its tests against stubbed tools and
> `sing-box check`; the leak acceptance on a real Mac is still to be done.

## No server? Use your proxy

<img src="docs/screenshots/en-proxy-menu.png" width="300" align="right" alt="Tunlock in proxy mode">

If all you have is a proxy like `IP:PORT:USER:PASSWORD` and you use it in
Karing, that is enough. Tunlock does not need the login or password and never
sees them: they stay in Karing.

1. In Karing, add the proxy (HTTP or SOCKS5, with its login and password) and
   turn on **global mode**. Check that sites open.
2. In Tunlock's settings choose **Straight to a proxy (no server)**.
3. Enter only the proxy's **IP** and **port**, press **Check proxy**.
4. Pick Karing's TUN interface, press **Check exit IP**. If the proxy exits from
   a different address than its own IP, press **Use … as the expected exit IP**.
5. **Save and apply**, then flip the switch.

From then on, the Mac may only talk to that proxy. If the proxy blinks, goes
down, or Karing quits, the internet stops until traffic exits with the proxy's
IP again. For a **rotating** proxy (a new exit IP every few minutes), set the
exit to **Country** on the Exit tab: any IP in that country is accepted, any
other country keeps the internet closed.

<br clear="right">

## Let an AI agent set it up (MCP)

<img src="docs/screenshots/en-light-agent.png" width="340" align="right" alt="AI agent window">

Tunlock is also a local [MCP](https://modelcontextprotocol.io) server, so Claude
Code, Claude Desktop or Cursor can do the setup with you. Click ✨ in the menu
for a copy-paste, or run:

```bash
claude mcp add tunlock -- "/Applications/Tunlock.app/Contents/MacOS/Tunlock" --mcp
```

Then ask: *"Set up Tunlock on my Mac with the tunlock MCP tools."*

| the agent can | the agent cannot |
|---|---|
| `status`, `detect` (TUN apps, VPNs, network, exits) | apply settings, turn Tunlock on or off |
| `check_ssh`, `check_proxy`, `check_exit` | uninstall or touch the firewall |
| `validate_config`, `propose_config` | see passwords or SSH keys |

A proposed config is only a **draft**. Tunlock opens a one-screen review:
connection, TUN app, expected exit, a live exit check, and what goes around the
tunnel. One button, **Apply and turn on**, saves it, turns protection on and
says how it ended. While it works, a checklist shows each step (firewall,
SSH or proxy, TUN interface, exit), the cause on the current step and how long
Tunlock still waits. If the new settings get no verified exit (a wrong port, a
proxy that does not answer), Tunlock goes back to the last settings whose exit
it verified and checks that exit again. A missing TUN interface gets up to two
minutes first, time to switch the TUN app over. Saving the full settings while
protection is on does the same. Throughout, the internet stays closed until an
exit is verified. A failed apply says what happened, why, what holds now and
what to do, keeps the form as entered, and offers to try again or to copy the
details; a notification brings the result if the window is not in front.
The full settings are one click away. Advanced keys (`PF_ANCHOR`, `PROBE_URL`,
`SSH_HOST`) cannot be changed through MCP, and `check_exit` only works on a TUN
interface, so an agent never learns your direct IP. That way a prompt injection cannot talk an agent into
switching your kill switch off. The server runs on stdio, only while the agent
uses it; it opens no port.

<br clear="right">

## Configuration

The app writes `/usr/local/etc/tunlock.conf`. You can also edit it by hand; see
[`tunlock.conf.example`](tunlock.conf.example).

| key | meaning |
|---|---|
| `UPSTREAM` | `ssh` (default, your server) or `proxy` (no server: the TUN app talks to a proxy) |
| `PROXY_HOST`, `PROXY_PORT` | proxy mode: the proxy's IPv4 and port, the only host reachable outside the tunnel |
| `VPS_IP` | ssh mode: your server, the SSH target and, by default, the only accepted exit IP |
| `SSH_USER`, `SSH_PORT`, `SSH_IDENTITY` | how to log in |
| `SSH_FORWARD` | what SSH forwards: `-L …` to a proxy on the server, or `-D` for SOCKS |
| `JUMP_HOST`, `JUMP_USER`, `JUMP_PORT` | optional relay: SSH enters here and reaches `VPS_IP` from there |
| `TUN_ADDR`, `TUN_MASK` | IPv4 of your TUN app's interface; the utun number may change |
| `TUN_ENGINE` | `app` (default, your TUN app) or `sing-box` (the [built-in TUN](#built-in-tun-no-extra-app)) |
| `SINGBOX_OUTBOUND` | built-in TUN: root-only JSON file with the sing-box outbound tagged `proxy`; not needed with an SSH `-D` forward |
| `TUN_SERVICE` | VPN name from `scutil --nc list` (e.g. `Karing`) to start and stop with Tunlock. When an update of the TUN app registers the VPN under a new name and the configured service can no longer start, Tunlock controls the new one: only a single `<name> (…)` service of the same app, chosen by its UUID |
| `BYPASS_NETS`, `BYPASS_DNS` | exceptions: networks reached directly, and DNS servers per domain |
| `ALLOW_AWDL` | `yes`: nearby Apple devices (wireless Continuity Camera) over AWDL while the tunnel is verified |
| `EXPECTED_EGRESS` | the pinned exit IP, or `any` to accept any IP (then a country is required) |
| `EXPECTED_COUNTRY` | two-letter country the exit must be in, e.g. `US`; optional with a pinned IP |
| `PROBE_URL`, `PROBE_INTERVAL` | the exit check: asked where (an IPv4 literal), how often |

All addresses are IPv4 literals: DNS is blocked outside the tunnel, so names
could not be resolved to reconnect.

If several `utun` interfaces match the configured address and mask, Tunlock
keeps protected traffic blocked and reports the conflict. Stop the extra TUN
app or give it a different address. When only one interface matches, Tunlock
checks its exit again before reopening the tunnel.

The SSH forward is kept up by a background job. After a dropped connection the
next attempt waits a little longer each time (up to a minute), so an entry that
blinks or rate limits new connections is not hit by a retry storm. The guard
starts the TUN app once the forward (or, with a proxy, the proxy port) is up,
and again if the TUN app gave up while it was down: only behind confirmed
firewall rules, at most three tries a minute apart each time the forward comes
back. A TUN app you stop yourself after its tunnel was up stays stopped.

<details>
<summary><b>Example: Karing + Outline (Shadowsocks) behind SSH</b></summary>

```ini
VPS_IP=203.0.113.10
SSH_USER=me
SSH_FORWARD="-L 127.0.0.1:10800:127.0.0.1:8388"   # Outline listens on 8388 on the server
TUN_ADDR=10.20.0.1
TUN_MASK=0xfffffffc
TUN_SERVICE="Karing"
```

In Karing, add a Shadowsocks profile to `127.0.0.1:10800` with your Outline
key's method and password, then use global mode.
</details>

<details>
<summary><b>Example: a cascade through a relay</b></summary>

```ini
VPS_IP=203.0.113.10        # exit server: the only accepted exit IP
JUMP_HOST=198.51.100.7     # relay: the only host reachable outside the tunnel
JUMP_USER=relay
```

Only the outer SSH hop is bound to Wi-Fi/Ethernet. If the relay works but the
exit server is down, the exit check fails and the internet stays blocked. On
the relay, restrict the account to forwarding: `AllowTcpForwarding local`,
`PermitOpen 203.0.113.10:22`, no shell.
</details>

<details>
<summary><b>Example: office and home network exceptions</b></summary>

```ini
BYPASS_NETS="192.168.0.0/24"            # any port, even while the tunnel is down
BYPASS_DNS="corp.example=192.168.0.1"   # names in corp.example use that DNS server
```

These networks bypass the tunnel on every TCP and UDP port, through your
Wi-Fi/Ethernet gateway, even while a TUN app holds the default route. The
public internet stays locked to the tunnel. DNS rules become
`/etc/resolver/<domain>` files. Routes and files Tunlock did not create are
never touched.

For an iPhone as a wireless camera (Continuity Camera), turn on **Allow nearby
Apple devices (AWDL)** in the exceptions (`ALLOW_AWDL=yes`). Tunlock then
allows only link-local IPv6 and multicast DNS on Apple's peer-to-peer Wi-Fi
(`awdl0`), and only while the exit is verified; the internet stays locked to
the tunnel.
</details>

<details>
<summary><b>Claude stays closed outside the tunnel, even while off</b></summary>

Tunlock keeps Anthropic's own networks (`160.79.104.0/21`, `2607:6bc0::/32`:
api.anthropic.com, claude.ai, claude.com) closed outside the tunnel, in both
modes:

- **on:** they are reached only through the verified tunnel; no exception in
  `BYPASS_NETS` can open them directly;
- **off:** everything else goes directly as usual, but Claude Code, Claude
  Desktop, IDE plugins and claude.ai in a browser can't connect until Tunlock
  is on again. Open connections to these networks are dropped when off starts.

`status` shows `Closed` with the networks, and a warning if pf could not take
the rules. Third-party services an app also calls (telemetry, downloads
outside Anthropic's networks) are not covered. `AI_NETS="..."` sets other
networks, `AI_NETS=none` turns this off.
</details>

<details>
<summary><b>Example: sing-box + plain <code>ssh -D</code> (nothing to install on the server)</b></summary>

`SSH_FORWARD="-D 127.0.0.1:1080"`, `TUN_ADDR=172.19.0.1`, and a sing-box 1.12+
config along these lines (not yet covered by test runs):

```json
{
  "dns": { "servers": [{ "type": "tcp", "tag": "remote", "server": "1.1.1.1", "detour": "proxy" }] },
  "inbounds": [{ "type": "tun", "address": ["172.19.0.1/30"], "auto_route": true }],
  "outbounds": [{ "type": "socks", "tag": "proxy", "server": "127.0.0.1", "server_port": 1080 }],
  "route": { "rules": [{ "action": "sniff" }, { "protocol": "dns", "action": "hijack-dns" }],
             "final": "proxy", "auto_detect_interface": true }
}
```

`ssh -D` carries TCP only, so DNS goes over TCP and QUIC falls back to TCP.
</details>

## Command line

Everything the app does is also a command:

```bash
tunlock on            # firewall first, then SSH and the TUN app
tunlock off           # nothing blocked, SSH port freed, TUN app stopped; asks first while recognized AI clients run (--end-held to terminate held sessions)
tunlock ai-clients    # AI apps still running that would reconnect directly once off
tunlock run -- claude # start a command only after a fresh check of the exit (exit 125 if refused; --hold pins protection while it runs)
tunlock status        # SSH, verified exit IP, pf state, why it is blocked  (--porcelain for scripts)
sudo tunlock test     # live leak test: PASS / FAIL / SKIP per check, then what is UNCONFIRMED here
tunlock doctor        # check the installation
tunlock start         # start the installed guard if launchd lost it; a running guard is left alone
```

`on` succeeds only when the guard confirms protection for this very request.
`status` exits 0 for a confirmed state, 1 for not protected, 3 for unknown.
When the internet is blocked or not protected, `Reason` names the first cause
and what to do: no TUN interface, the entry's TCP port closed, SSH down, an
unexpected exit, no answer from the exit, or a pf problem. For a proxy, an open
TCP port only means the port answers; the exit is checked separately. An old
state shows `stale` instead of the last reason. `--porcelain` prints the code
as `reason=`, and the app and MCP use the same codes.
Logs: `/var/log/tunlock.log` (guard) and `~/Library/Logs/tunlock-ssh.log`.
The guard log also shows sleep acknowledgements, exit checks after wake, and
when the tunnel reopens.

`tunlock run [--hold] [--quiet] [--timeout N] -- command [args]` runs as you, without
sudo. It asks the guard for a fresh exit check made for this very request and
starts the command only if that check found protected mode, a verified exit
and the configuration unchanged since the guard started. Without `--hold`, the
check is made right before the start and does not hold protection on afterwards:
switching Tunlock off does not stop the command, and from then on it goes out
directly like everything else. Otherwise `tunlock run` exits with 125 and the
reason; 126/127 mean the command cannot run. The command replaces `tunlock run`,
so its output, terminal, Ctrl-C and exit status are its own.

With `--hold`, the guard records the process group (`pid`, process start time,
`uid`, and active config hash) in its root-owned runtime directory before
returning the check answer. While any held session is alive, `tunlock direct` /
`tunlock off` (even with `--force`) and applying a different configuration
refuse with `held_runs` without changing PF rules. To turn protection off or
apply another configuration explicitly, use `tunlock direct --end-held` (or
`install.sh --end-held`, or **End N sessions and turn off** in the app): the
guard sends `SIGTERM` and then `SIGKILL` to each held process group, verifies
they have exited, and only then changes PF rules. `tunlock status --porcelain`
reports `held=<count>` and `config=<sha256>` so callers can verify the pin
without calling `tunlock config`. Held records survive guard restarts; dead
processes are pruned, and PID reuse is rejected via the process start time.

**Boundary:** `--hold` tracks the process group created for the launched
command. A child process that leaves the process group via `setsid` or a double
fork is not covered; kernel-level isolation (a separate macOS user for agents
with a PF `user` rule) is out of scope here and tracked as a separate spike.

In **Settings → General → Terminal**, select any of `codex`, `claude`,
`agy` (Antigravity CLI), and `gemini` (Gemini CLI). Review the startup file
and confirm **Set up terminal launch checks**. Open a new interactive zsh to
use the commands through `tunlock run` with the current configuration. If you set `ZDOTDIR` in zsh, choose that startup folder in the
app. Tunlock wraps simple aliases to an executable, including literal
environment assignments and arguments. The active profile's selected locale
and time zone take precedence. The terminal reports forms it cannot wrap,
such as shell functions and aliases with pipelines or shell substitutions.
For an older managed block, confirm **Update terminal integration** first.
Clear all selections and confirm to remove the Tunlock block. For scripts
and other shells, call `tunlock run -- command` explicitly, for example
`tunlock run -- agy` or `tunlock run -- gemini`. Sign in using the options your
client and account support. Google directs personal Gemini CLI users to
[Antigravity CLI](https://developers.googleblog.com/an-important-update-transitioning-gemini-cli-to-antigravity-cli/).

For one launch, use `tunlock run --locale en_US.UTF-8 --timezone Europe/Amsterdam -- codex`.
`--locale` accepts a name from `locale -a` and sets both `LANG` and `LC_ALL`.
`--timezone` accepts an installed IANA time zone and sets `TZ`. Without flags,
each setting comes from the active configuration or is inherited. Tunlock prints
the configuration path, verified exit country, and each value and its source
on stderr before launch.
`--quiet` suppresses that summary. The variables apply to the command and its
children. For `codex`, Tunlock also passes configured values to its command
tool, which can run on a shared server and reset the shell locale. The client
decides which settings its interface uses.

In Tunlock Settings → General → **Launch region**, choose **Same as system**,
**By exit country**, or **Manual** independently for the locale and time zone.
The country mode uses a fresh check of the active exit. Choose a suggested
value to save it for that country, then click **Save and apply**. Until you
choose, the command inherits that part of its environment, except when the
country has a single time zone. The next protected launch checks its own exit
and uses the choices for that country. macOS region settings stay the same.
**Launch preview** shows the effective locale, macOS language, local time, and
IANA time zone for the current selection before saving. The preview shows
inherited values from the app's environment. A terminal may inherit different
values, which `tunlock run` displays when it starts the command.

Set `RUN_LOCALE` and `RUN_TIMEZONE` in `tunlock.conf` for fixed values. Set
`RUN_LOCALE_MODE` and `RUN_TIMEZONE_MODE` to `system`, `country`, or `manual`
to select the source independently. When a mode is omitted, a fixed value
takes precedence for that setting. Enable
`RUN_BY_COUNTRY=yes` to fill missing settings from the country in the fresh
exit check. Tunlock suggests installed UTF-8 locales and inherits the locale
until you confirm one in `RUN_COUNTRY_LOCALES`, for example
`RUN_COUNTRY_LOCALES="CA=fr_CA.UTF-8 NL=nl_NL.UTF-8"`. It applies a country's
single IANA time zone automatically. For multiple zones, choose one from the
reported list in `RUN_COUNTRY_TIMEZONES`, for example
`RUN_COUNTRY_TIMEZONES="CA=America/Toronto"`. Each unavailable setting is
inherited with an explanation. CLI flags override the configured modes. Apply
configuration changes in the app or use the standalone installation steps below.

Use **Open ChatGPT through Tunlock…** in the menu bar to review the settings
and open the supported macOS ChatGPT app. If ChatGPT is already running,
Tunlock asks before quitting it. Cancel keeps the existing session open.
Tunlock checks the exit again before opening ChatGPT and asks you to review
the launch again if the exit or settings changed. The tested ChatGPT build
uses `TZ` and keeps its interface language when `LANG` or `LC_ALL` changes.

Use **Open Antigravity App through Tunlock…** for the standalone macOS
Antigravity App (2.0 or newer). This action also reviews the exit and applies
the selected locale and time zone to the new process. If the app is already
open, Tunlock asks before restarting it.

When turning protection off, Tunlock warns if it sees Antigravity CLI
(`agy`), Gemini CLI (`gemini`), or Antigravity App running. It includes
sessions started outside Tunlock.

Without the app: `sudo ./install.sh` (the first run creates the config), edit
the config, then run `sudo ./install.sh` again. Add `--sudoers` to switch
without a password, and `--confirm-off` to keep the password for switching off.
Each run without `--confirm-off` clears that setting. With `--verify` the
installer turns protection on and keeps the config only once its exit is
verified; otherwise it restores the last verified config
(`/var/db/tunlock/last-good.conf`, saved by the guard) and checks it again.
Its last `tunlock-apply: result=…` line names the outcome for scripts.

## Testing

```bash
tests/run.sh               # unit + guard tests against stubbed pfctl, route, curl…; never as root
sudo tests/pf-syntax.sh    # pfctl parses (never loads) every generated rule set
```

On every push, GitHub Actions also runs [`tests/pf-live.sh`](tests/pf-live.sh)
on a throwaway macOS machine. It loads Tunlock's rules into the **real** pf and
checks them with real packets: direct IPv4, UDP and IPv6 are blocked, the
allowed entry and loopback still work, a foreign `quick` rule really opens a
leak and Tunlock reports it, and removing the rules restores the network. Then
it runs the real guard with a real `utun` interface: block without a TUN,
probe when it appears (still no direct traffic), block again when it is gone,
and rules flushed behind the guard's back come back. A failing baseline fails
the job instead of passing it. Not covered on CI: the `open` phase, which needs
a working tunnel to the outside; that one is in the
[acceptance checklist](docs/TESTING.md). The script refuses to run anywhere
else, because on a workstation it would cut the network.

The [acceptance checklist](docs/TESTING.md) covers the runs that only a real
Mac can prove: SSH down, TUN app quit, relay up but exit down, an IPv6 network,
sleep, a Wi-Fi change, a utun renumber, reboot and uninstall.

## Limits

- **Early boot:** until launchd starts the guard (seconds after boot), pf has
  no Tunlock rules.
- **Off with the guard stopped:** if the guard does not run, `tunlock off`
  removes every rule, including the one keeping Claude closed.
- **Root can undo it:** `pfctl -d` or flushing the anchor works for any root
  process. The guard restores the rules within 2 seconds.
- **The local network is blocked** while on (printers, AirDrop, NAS), except
  the networks in `BYPASS_NETS`. Those are fully open, all protocols.
- **A silent exit pauses traffic:** one unanswered check keeps a verified
  tunnel open and asks again within seconds. Three in a row, or no answer for
  `PROBE_INTERVAL * 2 + 10` seconds, close it until the next good answer.
  A wrong exit IP closes it at once. `tunlock run` needs its own answer.
- **TCP to your server's SSH port** (or the relay's) is allowed for every app,
  so SSH can reconnect.
- **Exit, not identity:** Tunlock controls where traffic leaves. Accounts,
  fingerprints, time zones and telemetry can still identify you.

## Downloads

GitHub Actions builds `Tunlock.dmg` with `SHA256SUMS.txt` and its Ed25519
signature, and `appcast.xml`, the signed update feed behind **Check for Updates…**.
See [docs/RELEASES.md](docs/RELEASES.md) to verify a download.

## Uninstall

In the app: Settings → **Uninstall…**. Or:

```bash
sudo ./uninstall.sh            # rules removed and confirmed first, then files
sudo ./uninstall.sh --purge    # also deletes the config
```

## Similar projects

| project | difference |
|---|---|
| [SplitR](https://github.com/tasticolly/splitr) | sshuttle with a pf kill switch; blocks IPv4 only and edits `/etc/pf.conf` |
| [killswitch-menubar](https://github.com/nidecker/killswitch-menubar) | similar pf anchor design, for the WireGuard app only; utun changes need a manual reapply |
| [killswitch](https://github.com/vpn-kill-switch/killswitch) | CLI; allows all TCP/UDP to the VPN IP and flushes pf with `-Fa` |
| [Vigil](https://github.com/ursasi/vigil), [TunnelBar](https://github.com/tanmay-kulkarni/TunnelBar), [SSH Tunnel Manager](https://github.com/0fuz/ssh-tunnel-manager) | keep SSH tunnels up from the menu bar; no kill switch |

## Contributing

See [AGENTS.md](AGENTS.md) for the issue and pull request workflow,
test commands, and release conventions.

## License

[MIT](LICENSE). The app also ships the unmodified
[sing-box](https://github.com/SagerNet/sing-box) binary (GPLv3 or later), a
separate program with its license and a link to its source next to it
(`sing-box.LICENSE`, `sing-box.NOTICE`), and the
[Sparkle](https://sparkle-project.org) update framework (MIT, `Sparkle.LICENSE`).
