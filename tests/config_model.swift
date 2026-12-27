// Tests the app's models without any UI. Built by tests/swift-model.sh.
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print((ok ? "ok   " : "FAIL ") + "swift: " + name)
    if !ok { failures += 1 }
}

@main
enum ConfigModelTests {
    static func main() {
        var c = TunConfig()
        c.vpsIP = "203.0.113.10"; c.tunAddr = "10.20.0.1"; c.tunMask = "0xfffffffc"
        let first = TunInterface(name: "utun7", address: c.tunAddr, mask: c.tunMask)
        let second = TunInterface(name: "utun8", address: c.tunAddr, mask: c.tunMask)
        let otherMask = TunInterface(name: "utun9", address: c.tunAddr, mask: "0xffffff00")
        let interfaces = [first, second, otherMask]
        check("TUN address and mask can still be ambiguous",
              matchingTunInterfaces(interfaces, address: c.tunAddr, mask: c.tunMask) == [first, second])
        check("an explicit mask disambiguates different subnets",
              matchingTunInterfaces(interfaces, address: c.tunAddr, mask: otherMask.mask) == [otherMask])
        check("legacy address-only settings consider every matching interface",
              matchingTunInterfaces(interfaces, address: c.tunAddr, mask: "") == interfaces)
        c.exitMode = .both
        check("'IP and country' stays chosen while the country is empty", c.exitMode == .both)
        c.expectedCountry = "nl"
        check("both: right IP + country matches", c.exitMatches(ip: "203.0.113.10", country: "NL"))
        check("both: right IP, wrong country fails", !c.exitMatches(ip: "203.0.113.10", country: "DE"))
        check("both: writes the country", c.render().contains("EXPECTED_COUNTRY=NL"))
        check("AWDL is off unless chosen", !c.render().contains("ALLOW_AWDL"))
        var awdl = c; awdl.allowAWDL = true
        check("AWDL round-trips as a modeled key",
              TunConfig.parse(awdl.render()).allowAWDL && !TunConfig.parse(awdl.render()).extras.contains { $0.key == "ALLOW_AWDL" })

        c.exitMode = .ip
        check("ip: a stale country is not written", !c.render().contains("EXPECTED_COUNTRY"))
        check("ip: country ignored", c.exitMatches(ip: "203.0.113.10", country: ""))

        c.exitMode = .country
        check("country: writes EXPECTED_EGRESS=any", c.render().contains("EXPECTED_EGRESS=any"))
        check("country: any IP in the country matches", c.exitMatches(ip: "192.0.2.5", country: "NL"))
        check("country: other country fails", !c.exitMatches(ip: "192.0.2.5", country: "US"))

        let back = TunConfig.parse(c.render())
        check("round trip keeps the country mode", back.exitMode == .country && back.expectedCountry == "NL")
        c.exitMode = .both; c.expectedEgress = "203.0.113.10"
        let both = TunConfig.parse(c.render())
        check("round trip keeps 'IP and country'", both.exitMode == .both && both.effectiveEgress == "203.0.113.10")

        var regional = TunConfig.parse("""
            RUN_BY_COUNTRY=yes
            RUN_LOCALE=en_US.UTF-8
            RUN_COUNTRY_LOCALES="NL=nl_NL.UTF-8 CA=en_CA.UTF-8 CA=fr_CA.UTF-8"
            """)
        check("legacy launch modes retain manual precedence independently",
              regional.launchLocale.mode(legacyByCountry: regional.runByCountry) == .manual &&
              regional.launchTimeZone.mode(legacyByCountry: regional.runByCountry) == .country)
        check("regional choices use the first match like the CLI", regional.launchLocale.choice(for: "CA") == "en_CA.UTF-8")
        regional.launchLocale.modeOverride = LaunchRegionMode.country.rawValue
        regional.launchLocale.setChoice("fr_CA.UTF-8", for: "CA")
        regional.launchTimeZone.modeOverride = LaunchRegionMode.system.rawValue
        let savedRegion = TunConfig.parse(regional.render())
        check("saving independent modes and a country choice preserves the other countries and manual default",
              savedRegion.launchLocale.mode(legacyByCountry: savedRegion.runByCountry) == .country &&
              savedRegion.launchTimeZone.mode(legacyByCountry: savedRegion.runByCountry) == .system &&
              savedRegion.launchLocale.fixed == "en_US.UTF-8" &&
              savedRegion.launchLocale.countryChoices == "NL=nl_NL.UTF-8 CA=fr_CA.UTF-8")
        let regionalLocale = savedRegion.launchLocale
        let regionalZone = savedRegion.launchTimeZone
        check("launch preview resolves mixed manual and saved country choices",
              regionalLocale.previewValue(mode: .manual, installed: ["en_US.UTF-8"], country: nil,
                                          candidates: [], useSingleCandidate: false) == .explicit("en_US.UTF-8") &&
              regionalLocale.previewValue(mode: .country, installed: nil, country: "CA",
                                          candidates: ["en_CA.UTF-8", "fr_CA.UTF-8"], useSingleCandidate: false) == .explicit("fr_CA.UTF-8"))
        check("launch preview waits for the country and only auto-selects single time zones",
              regionalZone.previewValue(mode: .country, installed: nil, country: nil,
                                        candidates: [], useSingleCandidate: true) == .pending &&
              regionalZone.previewValue(mode: .country, installed: nil, country: "NL",
                                        candidates: ["Europe/Amsterdam"], useSingleCandidate: true) == .explicit("Europe/Amsterdam") &&
              regionalLocale.previewValue(mode: .country, installed: nil, country: "JP",
                                          candidates: ["ja_JP.UTF-8"], useSingleCandidate: false) == .inherited)
        check("launch preview falls back for missing fixed values, unknown countries and system mode",
              regionalLocale.previewValue(mode: .manual, installed: [], country: nil,
                                          candidates: [], useSingleCandidate: false) == .inherited &&
              regionalZone.previewValue(mode: .country, installed: nil, country: "",
                                        candidates: [], useSingleCandidate: true) == .inherited &&
              regionalLocale.previewValue(mode: .system, installed: ["en_US.UTF-8"], country: "CA",
                                          candidates: [], useSingleCandidate: false) == .inherited)

        var p = TunConfig()
        p.upstream = "proxy"; p.proxyHost = "198.51.100.20"; p.proxyPort = "8080"; p.tunAddr = "10.20.0.1"
        let pr = p.render()
        check("proxy: no SSH keys written", !pr.contains("SSH_") && pr.contains("UPSTREAM=proxy"))
        check("proxy: exit defaults to the proxy IP", p.exitMatches(ip: "198.51.100.20", country: ""))
        var r = TunConfig()
        r.upstream = "proxy"; r.proxyHost = "198.51.100.20"; r.tunAddr = "10.20.0.1"
        r.expectedEgress = " 162.210.67.182\n"  // pasted with a space and a newline (seen in the wild)
        check("a pasted exit IP with whitespace still matches", r.exitMatches(ip: "162.210.67.182", country: "US"))
        check("and is saved clean", r.render().contains("EXPECTED_EGRESS=162.210.67.182\n"))
        check("garbage in the field is not taken for an IPv4", !looksLikeIPv4("162.210.67.182\n162.210.67.182"))

        var x = TunConfig.parse("VPS_IP=203.0.113.10\nSSH_HOST=198.51.100.9\nPROBE_URL=https://1.0.0.1/cdn-cgi/trace\nTUN_ADDR=10.20.0.1\n")
        x.sshUser = "me"
        let xr = x.render()
        check("keys the form has no field for are kept on save", xr.contains("SSH_HOST=\"198.51.100.9\"") && xr.contains("PROBE_URL=\"https://1.0.0.1/cdn-cgi/trace\""))
        let cr = LeakOutput("PASS a\rSKIP ipv6 no baseline\rUNCONFIRMED=ipv6\rRESULT=pass\r")
        check("leak test: CR line breaks keep UNCONFIRMED", cr.unconfirmed == ["ipv6"] && cr.result == "pass")
        check("leak test: metadata is not shown as lines", cr.lines == ["PASS a", "SKIP ipv6 no baseline"])
        var sb = TunConfig()
        sb.vpsIP = "203.0.113.10"; sb.tunAddr = "10.20.0.1"; sb.tunMask = "0xfffffffc"; sb.forward = .socks; sb.localPort = "1080"
        sb.builtinTun = true; sb.tunService = "Karing"
        let sbr = sb.render()
        check("built-in TUN: writes TUN_ENGINE and no TUN_SERVICE", sbr.contains("TUN_ENGINE=sing-box") && sbr.contains("TUN_SERVICE=\"\"\n"))
        check("built-in TUN: TUN_ENGINE is not carried as an extra", !sbr.contains("TUN_ENGINE=\"sing-box\""))
        let sbBack = TunConfig.parse(sbr + "SINGBOX_OUTBOUND=/usr/local/etc/tunlock-outbound.json\n")
        check("built-in TUN: round trip keeps it and SINGBOX_OUTBOUND", sbBack.builtinTun && sbBack.render().contains("SINGBOX_OUTBOUND=\"/usr/local/etc/tunlock-outbound.json\""))
        check("built-in TUN: manual outbound path is detected as manual", sbBack.usesManualOutbound)
        var managedProxy = TunConfig()
        managedProxy.upstream = "proxy"; managedProxy.proxyHost = "198.51.100.20"; managedProxy.proxyPort = "1080"
        managedProxy.tunAddr = "10.20.0.1"; managedProxy.tunMask = "0xfffffffc"; managedProxy.builtinTun = true
        managedProxy.singboxOutbound = Paths.managedOutbound
        check("built-in TUN: managed outbound is not treated as manual", !managedProxy.usesManualOutbound && managedProxy.render().contains("SINGBOX_OUTBOUND=\"\(Paths.managedOutbound)\""))
        managedProxy.upstream = "ssh"; managedProxy.vpsIP = "203.0.113.10"; managedProxy.forward = .socks; managedProxy.localPort = "1080"
        check("built-in TUN: switching proxy to SSH drops managed proxy outbound", !managedProxy.render().contains(Paths.managedOutbound))

        var form = ManagedProxyForm()
        form.kind = .socks5; form.useAuth = true; form.username = "alice"; form.password = "p@ss\"\\word"
        check("proxy form: valid SOCKS5 with credentials passes validation", form.validationError() == nil)
        let socksData = form.renderJSON(host: "198.51.100.20", port: 1080)
        let socksObj = socksData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        check("proxy form: SOCKS5 JSON has tag, endpoint, version 5, and escaped credentials",
              socksObj?["type"] as? String == "socks" && socksObj?["tag"] as? String == "proxy"
                && socksObj?["server"] as? String == "198.51.100.20" && socksObj?["server_port"] as? Int == 1080
                && socksObj?["version"] as? String == "5" && socksObj?["username"] as? String == "alice"
                && socksObj?["password"] as? String == "p@ss\"\\word")

        var httpForm = ManagedProxyForm()
        httpForm.kind = .http; httpForm.tls = true; httpForm.tlsServerName = "proxy.example.com"; httpForm.useAuth = false
        check("proxy form: HTTP+TLS without auth passes validation", httpForm.validationError() == nil)
        let httpData = httpForm.renderJSON(host: "198.51.100.20", port: 443)
        let httpObj = httpData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let tlsObj = httpObj?["tls"] as? [String: Any]
        check("proxy form: HTTP+TLS JSON verifies cert (insecure=false) with SNI and omits empty auth",
              httpObj?["type"] as? String == "http" && httpObj?["username"] == nil && httpObj?["password"] == nil
                && tlsObj?["enabled"] as? Bool == true && tlsObj?["insecure"] as? Bool == false
                && tlsObj?["server_name"] as? String == "proxy.example.com")

        let meta = OutboundMeta.parse("type=http\ntls=1\nserver_name=proxy.example.com\nauth=1\n")
        check("outbound meta: parses transport and auth flag", meta?.kind == .http && meta?.tls == true && meta?.serverName == "proxy.example.com" && meta?.hasAuth == true)
        var savedForm = ManagedProxyForm.fromInstalled(meta: meta, managedFileExists: true)
        check("proxy form: leaving saved credentials empty uses non-secret update plan",
              savedForm.installPlan(host: "198.51.100.20", port: "8443") == .updateNonSecret(kind: .http, tls: true, serverName: "proxy.example.com"))
        savedForm.username = "onlyuser"
        check("proxy form: entering only username without password is rejected", savedForm.validationError() != nil)
        check("built-in TUN: off by default", !TunConfig.parse(c.render()).builtinTun)
        let lf = LeakOutput("PASS a\nUNCONFIRMED=ipv4 udp\nRESULT=pass\n")
        check("leak test: LF line breaks too", lf.unconfirmed == ["ipv4", "udp"] && lf.lines == ["PASS a"])
        let failed = "0:349: execution error: install: tunlock.guard did not start; the config is saved, run the installer again (1)\n"
        check("apply failure: osascript wrapper removed",
              installerMessage(failed) == "install: tunlock.guard did not start; the config is saved, run the installer again")
        let report = applyFailureReport(output: failed, saved: true, hadConfig: true, protection: "P").text
        check("apply failure: names the service, keeps protection and the raw text",
              report.hasPrefix(L("The settings are saved, but the tunlock.guard service",
                                 "Настройки сохранены, но служба tunlock.guard"))
                && report.contains("\nP\ninstall: tunlock.guard did not start"))
        check("apply failure: unsaved config says the previous one stays",
              applyFailureReport(output: "bad VPS_IP", saved: false, hadConfig: true, protection: "").text
                == L("The settings were not saved: the previous ones stay in force.", "Настройки не сохранены: действуют прежние.") + "\nbad VPS_IP")
        // osascript returns the installer's lines joined with CR.
        let rolledBack = "0:12: execution error: install: the exit was not verified (entry_down); restoring\r"
            + "tunlock-apply: result=rolled_back reason=entry_down entry=192.0.2.1:1080 upstream=proxy egress_ip=\r"
            + "install: rolled back: … (1)"
        let outcome = ApplyOutcome(output: rolledBack)
        check("apply outcome: read from the installer's line, CR line endings too",
              outcome?.result == "rolled_back" && outcome?.values["entry"] == "192.0.2.1:1080" && outcome?.values["egress_ip"] == "")
        check("apply outcome: none without the line", ApplyOutcome(output: "install: run with sudo") == nil)
        var seen: [String: String]?
        let rb = applyFailureReport(output: rolledBack, saved: false, hadConfig: true, protection: "P",
                                    reasonText: { code, values in seen = values; return "R:" + code })
        check("apply failure: a rollback says what happened, why with the failed settings' values, and what holds now",
              rb.title.hasPrefix(L("The new settings did not work. Tunlock went back", "Новые настройки не заработали. Tunlock вернул"))
                && rb.reason.hasSuffix("R:entry_down") && seen?["entry"] == "192.0.2.1:1080" && rb.now == "P" && !rb.hint.isEmpty
                && rb.details.contains("tunlock-apply:"))
        let failedBack = applyFailureReport(output: "tunlock-apply: result=rollback_failed reason=entry_down restore_reason=no_tun",
                                            saved: false, hadConfig: true, protection: "P",
                                            reasonText: { code, values in (values == nil ? "now:" : "new:") + code })
        check("apply failure: a failed rollback names both causes, the previous settings' from the current state",
              failedBack.reason.contains("new:entry_down") && failedBack.reason.contains("now:no_tun"))
        check("apply failure: nothing to go back to is said so",
              applyFailureReport(output: "tunlock-apply: result=not_verified reason=no_tun fallback=none", saved: true,
                                 hadConfig: true, protection: "").title.contains(L("no earlier verified settings", "более ранних подтверждённых настроек нет")))
        let heldReport = applyFailureReport(output: "tunlock-apply: result=held_runs held=2\ninstall: held_runs: 2 held session(s)",
                                            saved: false, hadConfig: true, protection: "P")
        check("apply failure: held_runs names the blocked apply and keeps protection",
              heldReport.title.contains("2") && heldReport.now == "P" && !heldReport.hint.isEmpty)
        let progress = ["phase": "verifying", "since": "100", "deadline": "220", "fallback": "1"]
        let statuses = { (s: [String: String], p: [String: String]) in applySteps(state: s, progress: p).map { "\($0.status)" }.joined(separator: " ") }
        check("apply steps: before the check begins only installing runs",
              statuses([:], [:]) == "current pending pending pending pending")
        check("apply steps: the previous guard's state does not count",
              statuses(["updated": "99", "pf_enabled": "1", "pf_rules": "5", "pf_reachable": "1", "ssh": "up", "tun": "utun7", "egress_ok": "1"], progress)
                == "done current pending pending pending")
        check("apply steps: a proxy waits for its port, then the TUN interface",
              statuses(["updated": "101", "pf_enabled": "1", "pf_rules": "5", "pf_reachable": "1", "upstream": "proxy", "entry_up": "up"], progress)
                == "done done done current pending")
        var hops = HopNames.setting("Warsaw", for: HopNames.entry(host: "198.51.100.7"), in: "")
        hops = HopNames.setting("Amsterdam", for: HopNames.exit(expected: "203.0.113.10", country: "NL"), in: hops)
        check("hop names: cascade names do not bleed into another proxy config",
              HopNames.name(in: hops, for: HopNames.entry(host: "198.51.100.20")).isEmpty
                && HopNames.name(in: hops, for: HopNames.exit(expected: "198.51.100.20", country: "US")).isEmpty)
        hops = HopNames.setting("Proxy NY", for: HopNames.entry(host: "198.51.100.20"), in: hops)
        hops = HopNames.setting("Exit NY", for: HopNames.exit(expected: "198.51.100.20", country: "US"), in: hops)
        check("hop names: entry and exit with the same IP stay distinct and previous config returns",
              HopNames.name(in: hops, for: HopNames.entry(host: HopNames.host(ofEntry: "198.51.100.20:8080"))) == "Proxy NY"
                && HopNames.name(in: hops, for: HopNames.exit(expected: "198.51.100.20", country: "US")) == "Exit NY"
                && HopNames.name(in: hops, for: HopNames.entry(host: HopNames.host(ofEntry: "198.51.100.7:22"))) == "Warsaw"
                && HopNames.name(in: hops, for: HopNames.exit(expected: "203.0.113.10", country: "")) == "Amsterdam")
        hops = HopNames.setting("Netherlands", for: HopNames.exit(expected: "any", country: "nl"), in: hops)
        check("hop names: country key is case-insensitive and empty country yields nil",
              HopNames.name(in: hops, for: HopNames.exit(expected: "any", country: "NL")) == "Netherlands"
                && HopNames.exit(expected: "any", country: "") == nil
                && HopNames.entry(host: "  ") == nil)
        let beforeNil = hops
        hops = HopNames.setting("Ignored", for: nil, in: hops)
        check("hop names: missing key leaves store unchanged", hops == beforeNil)
        hops = HopNames.setting("   ", for: HopNames.entry(host: "198.51.100.7"), in: hops)
        check("hop names: blank name removes the entry",
              HopNames.name(in: hops, for: HopNames.entry(host: "198.51.100.7")).isEmpty
                && HopNames.decode("not json").isEmpty)
        do { try testTerminalIntegration() }
        catch { check("terminal integration: \(error)", false) }

        // Auto-update & post-update settings (#103, #97)
        check("semver: numeric comparison handles 0.10.0 > 0.9.0",
              compareSemVer("0.10.0", "0.9.0") == 1
                && compareSemVer("0.9.0", "0.10.0") == -1
                && compareSemVer("1.2.3", "1.2.3") == 0
                && compareSemVer("bad", "1.0.0") == nil)
        check("service update: signed newer release in /Applications waits for auto-update",
              evaluateServiceUpdate(installed: true, installedVersion: "0.24.0", bundledVersion: "0.25.0",
                                    bundleSigned: true, appInApplications: true, hasVerifierInstalled: true,
                                    liveStatus: [:], persistedStatus: [:]) == .updating(targetVersion: "0.25.0"))
        check("service update: unsigned build offers manual update",
              evaluateServiceUpdate(installed: true, installedVersion: "0.24.0", bundledVersion: "0.25.0",
                                    bundleSigned: false, appInApplications: true, hasVerifierInstalled: true,
                                    liveStatus: [:], persistedStatus: [:])
                == .manualUpdate(installed: "0.24.0", bundled: "0.25.0", reason: "unsigned", detail: ""))
        check("service update: failed verification surfaces manual update with reason",
              evaluateServiceUpdate(installed: true, installedVersion: "0.24.0", bundledVersion: "0.25.0",
                                    bundleSigned: true, appInApplications: true, hasVerifierInstalled: true,
                                    liveStatus: [:],
                                    persistedStatus: ["state": "failed", "version": "0.25.0", "reason": "bad_signature"])
                == .manualUpdate(installed: "0.24.0", bundled: "0.25.0", reason: "bad_signature", detail: ""))
        check("service update: older app version reports downgrade without auto-update",
              evaluateServiceUpdate(installed: true, installedVersion: "0.25.0", bundledVersion: "0.24.0",
                                    bundleSigned: true, appInApplications: true, hasVerifierInstalled: true,
                                    liveStatus: [:], persistedStatus: [:])
                == .downgrade(installed: "0.25.0", bundled: "0.24.0"))
        check("service update: same version is up to date",
              evaluateServiceUpdate(installed: true, installedVersion: "0.25.0", bundledVersion: "0.25.0",
                                    bundleSigned: true, appInApplications: true, hasVerifierInstalled: true,
                                    liveStatus: [:], persistedStatus: [:]) == .upToDate)
        check("post-update settings: compatible config shows no warning",
              evaluatePostUpdateSettings(installed: true, serviceUpdate: .upToDate,
                                         configValidationError: nil, terminalIntegrationNeedsUpdate: false) == .none)
        check("post-update settings: invalid config after update triggers fixSettings",
              evaluatePostUpdateSettings(installed: true, serviceUpdate: .upToDate,
                                         configValidationError: "missing VPS_IP", terminalIntegrationNeedsUpdate: false)
                == .fixSettings(reason: L("The current settings need attention for this version of Tunlock.",
                                          "Текущие настройки нужно обновить для этой версии Tunlock."),
                                detail: "missing VPS_IP"))
        check("post-update settings: install_failed triggers fixSettings",
              evaluatePostUpdateSettings(installed: true,
                                         serviceUpdate: .manualUpdate(installed: "0.24.0", bundled: "0.25.0", reason: "install_failed", detail: "bad config"),
                                         configValidationError: nil, terminalIntegrationNeedsUpdate: false)
                == .fixSettings(reason: L("The background service could not apply the current settings after the update.",
                                          "Фоновая служба не смогла применить текущие настройки после обновления."),
                                detail: "bad config"))
        check("post-update settings: outdated terminal integration triggers reapplySettings",
              evaluatePostUpdateSettings(installed: true, serviceUpdate: .upToDate,
                                         configValidationError: nil, terminalIntegrationNeedsUpdate: true)
                == .reapplySettings(reason: L("Terminal integration uses an older wrapper and needs to be re-applied.",
                                              "Интеграция с терминалом использует старую обёртку и требует повторного применения.")))

        // Status delay vs stopped service (#149)
        check("guard liveness: launchctl running state parses as running",
              parseGuardLiveness(status: 0, output: "system/tunlock.guard = {\n\tstate = running\n\tpid = 123\n}") == .running)
        check("guard liveness: waiting or unloaded job parses as stopped",
              parseGuardLiveness(status: 0, output: "system/tunlock.guard = {\n\tstate = waiting\n}") == .stopped
                && parseGuardLiveness(status: 113, output: "Could not find service") == .stopped)
        check("guard liveness: spawn error stays unknown",
              parseGuardLiveness(status: -1, output: "failed") == .unknown)

        var tracker = StatusFreshnessTracker()
        check("freshness: steady fresh updates stay fresh",
              tracker.evaluate(now: 100, updated: 99, liveness: .unknown) == .fresh
                && tracker.evaluate(now: 102, updated: 101, liveness: .unknown) == .fresh)
        check("freshness: delayed status with running guard is delayed, not unresponsive",
              tracker.evaluate(now: 112, updated: 101, liveness: .running) == .delayed)
        check("freshness: repeated late updates stay stably delayed without flapping",
              tracker.evaluate(now: 114, updated: 113, liveness: .running) == .delayed
                && tracker.evaluate(now: 125, updated: 113, liveness: .running) == .delayed
                && tracker.evaluate(now: 127, updated: 126, liveness: .running) == .delayed
                && tracker.evaluate(now: 138, updated: 126, liveness: .running) == .delayed)
        check("freshness: sustained steady updates recover back to fresh",
              tracker.evaluate(now: 140, updated: 140, liveness: .running) == .delayed
                && tracker.evaluate(now: 144, updated: 144, liveness: .running) == .delayed
                && tracker.evaluate(now: 149, updated: 148, liveness: .running) == .delayed
                && tracker.evaluate(now: 150, updated: 150, liveness: .running) == .fresh)
        check("freshness: urgent fresh failure bypasses recovery hysteresis immediately",
              tracker.evaluate(now: 162, updated: 150, liveness: .running) == .delayed
                && tracker.evaluate(now: 164, updated: 164, liveness: .running, isUrgentFreshState: true) == .fresh)
        check("freshness: confirmed stop while stale becomes unresponsive immediately",
              tracker.evaluate(now: 176, updated: 164, liveness: .stopped) == .unresponsive)
        var hung = StatusFreshnessTracker()
        check("freshness: prolonged silence escalates to unresponsive even if launchd says running",
              hung.evaluate(now: 115, updated: 100, liveness: .running) == .delayed
                && hung.evaluate(now: 160, updated: 100, liveness: .running) == .delayed
                && hung.evaluate(now: 161, updated: 100, liveness: .running) == .unresponsive)
        var missing = StatusFreshnessTracker()
        check("freshness: missing updated timestamp is unresponsive",
              missing.evaluate(now: 100, updated: 0, liveness: .running) == .unresponsive)

        exit(failures == 0 ? 0 : 1)
    }
}
