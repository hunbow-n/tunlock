import Foundation

/// Where the installed backend lives (see install.sh) and what ships inside the app.
enum Paths {
    static let cli = "/usr/local/libexec/tunlock/tunlock"
    static let config = ProcessInfo.processInfo.environment["TUNLOCK_UI_CONFIG"] ?? "/usr/local/etc/tunlock.conf"
    /// Root-only (mode 600) sing-box outbound managed by Tunlock's UI (#76).
    /// Separate from tunlock-outbound.json so manual outbounds are never touched.
    static let managedOutbound = "/usr/local/etc/tunlock-proxy.json"
    /// Non-secret summary of managedOutbound (mode 644, written by install.sh).
    static let outboundMeta = ProcessInfo.processInfo.environment["TUNLOCK_UI_OUTBOUND_META"] ?? "/var/db/tunlock/outbound-meta"
    // Overridable only for UI snapshots (tools/snapshot.swift).
    static let state = ProcessInfo.processInfo.environment["TUNLOCK_UI_STATE"] ?? "/var/run/tunlock/state"
    /// Written by install.sh --verify while it checks the exit (#22).
    static let apply = "/var/run/tunlock/apply"
    /// Written by the guard while an automatic service update is running (#103).
    static let autoupdateLive = ProcessInfo.processInfo.environment["TUNLOCK_UI_AUTOUPDATE_LIVE"] ?? "/var/run/tunlock/autoupdate"
    /// Written by the guard/updater with the last automatic update outcome (#103).
    static let autoupdateStatus = ProcessInfo.processInfo.environment["TUNLOCK_UI_AUTOUPDATE_STATUS"] ?? "/var/db/tunlock/autoupdate-status"
    static let daemon = ProcessInfo.processInfo.environment["TUNLOCK_UI_DAEMON"] ?? "/Library/LaunchDaemons/tunlock.guard.plist"
    static let sudoers = "/etc/sudoers.d/tunlock"
    /// Root-owned: off asks for the Mac password even with the sudoers entry (install.sh --confirm-off).
    static let confirmOff = "/var/db/tunlock/confirm-off"
    static let guardLog = ProcessInfo.processInfo.environment["TUNLOCK_UI_LOG"] ?? "/var/log/tunlock.log"
    static var sshLog: String { NSHomeDirectory() + "/Library/Logs/tunlock-ssh.log" }
    static var bundled: String { (Bundle.main.resourcePath ?? "") + "/backend" }
    static var bundledCLI: String { bundled + "/bin/tunlock" }
    static var bundledManifest: String { bundled + "/MANIFEST" }
    static var bundledManifestSig: String { bundled + "/MANIFEST.sig" }
    /// Where an AI agent's proposed config waits for the user (see MCP.swift).
    static var draftDir: String { NSHomeDirectory() + "/Library/Application Support/Tunlock" }
    /// What the user confirmed before off; the CLI checks it again as root.
    static var offAck: String { draftDir + "/off-ack" }
    static var draft: String { ProcessInfo.processInfo.environment["TUNLOCK_UI_DRAFT"] ?? draftDir + "/draft.conf" }
}

struct RunResult {
    var status: Int32
    var output: String
    var ok: Bool { status == 0 }
    var cancelled: Bool { output.contains("(-128)") }
}

/// The installer's own words without osascript's wrapper ("0:349: execution error: … (1)").
func installerMessage(_ output: String) -> String {
    var s = output.trimmingCharacters(in: .whitespacesAndNewlines)
    if let r = s.range(of: #"^\d+:\d+: execution error: "#, options: .regularExpression) { s.removeSubrange(r) }
    if let r = s.range(of: #" \(-?\d+\)$"#, options: .regularExpression) { s.removeSubrange(r) }
    return s
}

/// The installer's outcome line under --verify: "tunlock-apply: result=… reason=…".
/// The other values are the guard's view of the failed exit (entry, upstream, …).
struct ApplyOutcome: Equatable {
    var result: String
    var values: [String: String]

    init?(output: String) {
        guard let r = output.range(of: #"tunlock-apply: [^\r\n]*"#, options: .regularExpression) else { return nil }
        values = parseKeyValues(output[r].dropFirst("tunlock-apply: ".count).replacingOccurrences(of: " ", with: "\n"))
        result = values["result"] ?? ""
    }
}

/// How an apply ended, in the order a reader needs it: what happened, why,
/// what is in force now, what to do. The installer's own words go last.
struct ApplyReport: Equatable {
    var title: String
    var reason = ""
    var now = ""
    var hint = ""
    var details = ""
    var text: String { [title, reason, now, hint, details].filter { !$0.isEmpty }.joined(separator: "\n") }
}

/// What a failed apply left in force. `reasonText` turns the guard's reason
/// code into words; without values it describes the current state.
func applyFailureReport(output: String, saved: Bool, hadConfig: Bool, protection: String,
                        reasonText: (String, [String: String]?) -> String = { code, _ in code }) -> ApplyReport {
    let raw = installerMessage(output)
    if let o = ApplyOutcome(output: output), o.result != "applied" {
        let why = L("Why: ", "Причина: ") + reasonText(o.values["reason"] ?? "unknown", o.values)
        let fix = L("Fix the cause, then apply the settings again.",
                    "Устраните причину и примените настройки снова.")
        switch o.result {
        case "held_runs":
            let n = Int(o.values["held"] ?? "") ?? 0
            let title = n > 0
                ? L("Cannot apply new settings while \(n) protected \(n == 1 ? "session is" : "sessions are") running.",
                    "Нельзя применить новые настройки, пока активны закреплённые сессии (\(n)).")
                : L("Cannot apply new settings while protected sessions are running.",
                    "Нельзя применить новые настройки, пока активны закреплённые сессии.")
            return ApplyReport(title: title,
                               now: protection,
                               hint: L("End those sessions and apply again, or finish them first.",
                                       "Завершите эти сессии и примените снова, либо дождитесь их завершения."),
                               details: raw)
        case "rolled_back":
            return ApplyReport(title: L("The new settings did not work. Tunlock went back to the last settings with a verified exit.",
                                        "Новые настройки не заработали. Tunlock вернул последние настройки с подтверждённым выходом."),
                               reason: why, now: protection, hint: fix, details: raw)
        case "rollback_failed":
            let restore = reasonText(o.values["restore_reason"] ?? "unknown", nil)
            return ApplyReport(title: L("The new settings did not work, and the last verified settings got no verified exit either.",
                                        "Новые настройки не заработали, и последние подтверждённые настройки тоже не дали подтверждённого выхода."),
                               reason: why + "\n" + L("Previous settings: ", "Прежние настройки: ") + restore,
                               now: protection,
                               hint: L("The internet stays closed until an exit is verified. Check the connection and the TUN app.",
                                       "Интернет закрыт, пока выход не подтвердится. Проверьте подключение и TUN-приложение."),
                               details: raw)
        default:
            let title = o.values["fallback"] == "same"
                ? L("These settings got no verified exit. They are the last verified ones, so there is nothing to go back to.",
                    "Эти настройки не дали подтверждённого выхода. Они и есть последние подтверждённые, возвращать нечего.")
                : L("The new settings got no verified exit, and there are no earlier verified settings to go back to.",
                    "Новые настройки не дали подтверждённого выхода, а более ранних подтверждённых настроек нет.")
            return ApplyReport(title: title, reason: why, now: protection,
                               hint: L("The internet stays closed until the exit is verified. ", "Интернет закрыт, пока выход не подтвердится. ") + fix,
                               details: raw)
        }
    }
    if raw.contains("held_runs:") {
        return ApplyReport(title: L("Cannot apply new settings while protected sessions are running.",
                                    "Нельзя применить новые настройки, пока активны закреплённые сессии."),
                           now: protection,
                           hint: L("End those sessions and apply again, or finish them first.",
                                   "Завершите эти сессии и примените снова, либо дождитесь их завершения."),
                           details: raw)
    }
    // install.sh's reload_job names the launchd job that failed.
    let service = raw.range(of: #"tunlock\.[a-z]+(?= did not start)"#, options: .regularExpression).map { String(raw[$0]) }
    let what: String
    if !saved {
        what = hadConfig ? L("The settings were not saved: the previous ones stay in force.",
                             "Настройки не сохранены: действуют прежние.")
            : L("The settings were not saved.", "Настройки не сохранены.")
    } else if let service {
        what = L("The settings are saved, but the \(service) service did not start.",
                 "Настройки сохранены, но служба \(service) не запустилась.")
    } else {
        what = L("The settings are saved, but the installer failed.",
                 "Настройки сохранены, но установка завершилась ошибкой.")
    }
    return ApplyReport(title: what, now: protection, details: raw)
}

/// One line of the apply checklist. Steps before the current one are done.
struct ApplyStep: Equatable {
    enum Status { case done, current, pending }
    var title: String
    var status: Status
}

/// The checklist while install.sh --verify runs, from its progress file and
/// the guard's state. Only a state written after the check began counts: an
/// older one belongs to the guard that ran the previous settings.
func applySteps(state s: [String: String], progress p: [String: String]) -> [ApplyStep] {
    let since = TimeInterval(p["since"] ?? "")
    let fresh = since.map { (TimeInterval(s["updated"] ?? "") ?? 0) >= $0 } ?? false
    let proxy = s["upstream"] == "proxy"
    let checks: [(String, Bool)] = [
        (L("Settings saved, service installed", "Настройки сохранены, служба установлена"), since != nil),
        (L("Firewall rules in force", "Правила файрвола действуют"),
         fresh && s["pf_enabled"] == "1" && (Int(s["pf_rules"] ?? "") ?? 0) > 0 && s["pf_reachable"] == "1"),
        (proxy ? L("Proxy port answers", "Порт прокси отвечает") : L("SSH connected", "SSH подключён"),
         fresh && (proxy ? s["entry_up"] == "up" : s["ssh"] == "up")),
        (L("TUN interface found", "TUN-интерфейс найден"), fresh && !(s["tun"] ?? "").isEmpty),
        (L("Exit verified", "Выход подтверждён"), fresh && s["egress_ok"] == "1"),
    ]
    let current = checks.firstIndex { !$0.1 } ?? checks.count
    return checks.enumerated().map { i, c in
        ApplyStep(title: c.0, status: i < current ? .done : i == current ? .current : .pending)
    }
}

func parseKeyValues(_ text: String) -> [String: String] {
    var values: [String: String] = [:]
    for line in text.split(separator: "\n") {
        guard let separator = line.firstIndex(of: "=") else { continue }
        values[String(line[..<separator])] = String(line[line.index(after: separator)...])
    }
    return values
}

func parseRegionPreview(_ output: String) -> [String: String] { parseKeyValues(output) }

enum LaunchRegionMode: String, CaseIterable, Identifiable {
    case system, country, manual

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return L("Same as system", "Как в системе")
        case .country: return L("By exit country", "По стране выхода")
        case .manual: return L("Manual", "Вручную")
        }
    }
}

struct LaunchRegionSetting {
    enum Preview: Equatable {
        case explicit(String), inherited, pending
    }

    var modeOverride = ""
    var fixed = ""
    var countryChoices = ""

    func mode(legacyByCountry: String) -> LaunchRegionMode {
        if let explicit = LaunchRegionMode(rawValue: modeOverride) { return explicit }
        if !fixed.isEmpty { return .manual }
        return legacyByCountry == "yes" ? .country : .system
    }

    func choice(for country: String) -> String {
        let prefix = country + "="
        return countryChoices.split(whereSeparator: \.isWhitespace)
            .first(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)) } ?? ""
    }

    func previewValue(mode: LaunchRegionMode, installed: [String]?, country: String?,
                      candidates: [String], useSingleCandidate: Bool) -> Preview {
        switch mode {
        case .system:
            return .inherited
        case .manual:
            guard !fixed.isEmpty else { return .inherited }
            guard let installed else { return .pending }
            return installed.contains(fixed) ? .explicit(fixed) : .inherited
        case .country:
            guard let country else { return .pending }
            let saved = choice(for: country)
            if candidates.contains(saved) { return .explicit(saved) }
            if useSingleCandidate, candidates.count == 1 { return .explicit(candidates[0]) }
            return .inherited
        }
    }

    mutating func setChoice(_ value: String, for country: String) {
        let prefix = country + "="
        var choices = countryChoices.split(whereSeparator: \.isWhitespace).map(String.init)
        choices.removeAll { $0.hasPrefix(prefix) }
        if !value.isEmpty { choices.append(prefix + value) }
        countryChoices = choices.joined(separator: " ")
    }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

func run(_ path: String, _ args: [String], env: [String: String]? = nil) async -> RunResult {
    await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            if let env { p.environment = env }
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch {
                cont.resume(returning: RunResult(status: -1, output: error.localizedDescription))
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            cont.resume(returning: RunResult(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self)))
        }
    }
}

/// Runs a shell command as root behind the standard macOS administrator prompt.
func runAsAdmin(_ command: String) async -> RunResult {
    let escaped = (command + " 2>&1")
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    return await run("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
}

/// Runs an installed CLI command as root: without a password when the sudoers
/// entry allows it, otherwise through the administrator prompt.
func runCLIAsRoot(_ args: [String]) async -> RunResult {
    if FileManager.default.fileExists(atPath: Paths.sudoers) {
        let r = await run("/usr/bin/sudo", ["-n", Paths.cli] + args)
        if r.ok || !r.output.contains("password") { return r }
    }
    let command = ([Paths.cli] + args).map(shellQuote).joined(separator: " ")
    return await runAsAdmin(command)
}

func runCLIAsRoot(_ subcommand: String) async -> RunResult {
    await runCLIAsRoot([subcommand])
}

func backendVersion(atPath path: String) -> String? {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    for line in text.split(separator: "\n") where line.hasPrefix("VERSION=") {
        return String(line.dropFirst("VERSION=".count))
    }
    return nil
}

/// Numeric major.minor.patch comparison: -1 (lhs < rhs), 0 (equal), 1 (lhs > rhs), nil if invalid.
func compareSemVer(_ lhs: String, _ rhs: String) -> Int? {
    func parse(_ s: String) -> (Int, Int, Int)? {
        let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]) else { return nil }
        return (a, b, c)
    }
    guard let l = parse(lhs), let r = parse(rhs) else { return nil }
    if l.0 != r.0 { return l.0 < r.0 ? -1 : 1 }
    if l.1 != r.1 { return l.1 < r.1 ? -1 : 1 }
    if l.2 != r.2 { return l.2 < r.2 ? -1 : 1 }
    return 0
}

/// Background service update state (#103).
enum ServiceUpdateState: Equatable {
    case upToDate
    case updating(targetVersion: String)
    case manualUpdate(installed: String, bundled: String, reason: String, detail: String)
    case downgrade(installed: String, bundled: String)
}

/// Post-update settings action needed by the user (#97, merged into #103).
enum PostUpdateSettingsAction: Equatable {
    case none
    case fixSettings(reason: String, detail: String)
    case reapplySettings(reason: String)
}

func evaluateServiceUpdate(
    installed: Bool,
    installedVersion: String?,
    bundledVersion: String?,
    bundleSigned: Bool,
    appInApplications: Bool,
    hasVerifierInstalled: Bool,
    liveStatus: [String: String],
    persistedStatus: [String: String]
) -> ServiceUpdateState {
    guard installed, let inst = installedVersion, let bund = bundledVersion,
          let cmp = compareSemVer(bund, inst) else {
        return .upToDate
    }
    if cmp == 0 { return .upToDate }
    if cmp < 0 { return .downgrade(installed: inst, bundled: bund) }

    // Bundled version is strictly newer than installed.
    if liveStatus["state"] == "updating" {
        return .updating(targetVersion: liveStatus["version"].flatMap { $0.isEmpty ? nil : $0 } ?? bund)
    }
    if persistedStatus["state"] == "failed",
       persistedStatus["version"] == bund {
        return .manualUpdate(installed: inst, bundled: bund,
                             reason: persistedStatus["reason"] ?? "verify_failed",
                             detail: persistedStatus["detail"] ?? "")
    }
    if !bundleSigned {
        return .manualUpdate(installed: inst, bundled: bund, reason: "unsigned", detail: "")
    }
    if !appInApplications {
        return .manualUpdate(installed: inst, bundled: bund, reason: "not_in_applications", detail: "")
    }
    if !hasVerifierInstalled {
        return .manualUpdate(installed: inst, bundled: bund, reason: "no_verifier", detail: "")
    }
    // Signed release in /Applications with an auto-update-capable guard: wait for the guard's check.
    return .updating(targetVersion: bund)
}

func evaluatePostUpdateSettings(
    installed: Bool,
    serviceUpdate: ServiceUpdateState,
    configValidationError: String?,
    terminalIntegrationNeedsUpdate: Bool
) -> PostUpdateSettingsAction {
    guard installed else { return .none }
    if let err = configValidationError, !err.isEmpty {
        return .fixSettings(
            reason: L("The current settings need attention for this version of Tunlock.",
                      "Текущие настройки нужно обновить для этой версии Tunlock."),
            detail: err)
    }
    if case .manualUpdate(_, _, let reason, let detail) = serviceUpdate, reason == "install_failed" {
        return .fixSettings(
            reason: L("The background service could not apply the current settings after the update.",
                      "Фоновая служба не смогла применить текущие настройки после обновления."),
            detail: detail)
    }
    if terminalIntegrationNeedsUpdate {
        return .reapplySettings(
            reason: L("Terminal integration uses an older wrapper and needs to be re-applied.",
                      "Интеграция с терминалом использует старую обёртку и требует повторного применения."))
    }
    return .none
}

func serviceUpdateReasonText(_ reason: String, detail: String = "") -> String {
    let base: String
    switch reason {
    case "unsigned":
        base = L("This build has no release signature, so the background service does not update automatically.",
                 "У этой сборки нет подписи релиза, поэтому фоновая служба не обновляется автоматически.")
    case "bad_signature":
        base = L("The release signature check failed. Automatic update was blocked.",
                 "Проверка подписи релиза не прошла. Автообновление заблокировано.")
    case "hash_mismatch", "file_missing", "invalid_file", "version_mismatch", "bad_manifest":
        base = L("A bundled service file did not match the signed manifest. Automatic update was blocked.",
                 "Файл службы в приложении не совпал с подписанным манифестом. Автообновление заблокировано.")
    case "no_key":
        base = L("The installed service has no release public key, so it cannot verify automatic updates.",
                 "В установленной службе нет публичного ключа релизов, поэтому автообновление недоступно.")
    case "no_verifier":
        base = L("The installed service predates automatic updates. Update it once to enable automatic updates.",
                 "Установленная служба ещё не поддерживает автообновление. Обновите её один раз вручную.")
    case "not_in_applications":
        base = L("Automatic updates only run from /Applications/Tunlock.app.",
                 "Автообновление работает только из /Applications/Tunlock.app.")
    case "install_failed":
        base = L("Automatic service update failed.",
                 "Автоматическое обновление службы завершилось ошибкой.")
    default:
        base = L("The background service did not update automatically.",
                 "Фоновая служба не обновилась автоматически.")
    }
    let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? base : base + " " + trimmed
}

// MARK: - config

enum ForwardKind: String, CaseIterable, Identifiable {
    case shadowsocks, socks, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .shadowsocks: return L("Proxy on the server (Outline, Shadowsocks…)", "Прокси на сервере (Outline, Shadowsocks…)")
        case .socks: return L("SSH only (SOCKS, nothing on the server)", "Только SSH (SOCKS, на сервере ничего не нужно)")
        case .custom: return L("Custom ssh -L / -D options", "Свои опции ssh -L / -D")
        }
    }
}

struct DNSRule: Equatable, Identifiable {
    var id = UUID()
    var domain: String
    var server: String
    static func == (a: DNSRule, b: DNSRule) -> Bool { a.domain == b.domain && a.server == b.server }
}

/// Proxy protocol supported by the built-in sing-box proxy form (#76, #88).
enum ProxyProtocol: String, CaseIterable, Identifiable {
    case socks5 = "socks"
    case http = "http"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .socks5: return "SOCKS5"
        case .http: return "HTTP (CONNECT)"
        }
    }
}

/// How the built-in sing-box gets its proxy outbound in proxy mode.
enum ProxyOutboundSource: String, CaseIterable, Identifiable {
    case managed, manual

    var id: String { rawValue }
    var title: String {
        switch self {
        case .managed: return L("Configure in Tunlock (SOCKS5 / HTTP)", "Настроить в Tunlock (SOCKS5 / HTTP)")
        case .manual: return L("Manual outbound file (SINGBOX_OUTBOUND)", "Ручной файл outbound (SINGBOX_OUTBOUND)")
        }
    }
}

/// Non-secret metadata of the installed managed outbound (/var/db/tunlock/outbound-meta).
/// Never stores username or password.
struct OutboundMeta: Equatable {
    var kind: ProxyProtocol = .socks5
    var tls = false
    var serverName = ""
    var hasAuth = false

    static func parse(_ text: String) -> OutboundMeta? {
        let v = parseKeyValues(text)
        guard let rawType = v["type"], let kind = ProxyProtocol(rawValue: rawType) else { return nil }
        return OutboundMeta(
            kind: kind,
            tls: v["tls"] == "1",
            serverName: v["server_name"] ?? "",
            hasAuth: v["auth"] == "1"
        )
    }

    static func load(from path: String = Paths.outboundMeta) -> OutboundMeta? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return parse(text)
    }
}

/// How install.sh should handle the managed proxy outbound file.
enum OutboundInstallPlan: Equatable {
    case none
    case writeJSON(Data)
    case updateNonSecret(kind: ProxyProtocol, tls: Bool, serverName: String)
}

/// UI form state for the built-in sing-box SOCKS5 / HTTP proxy (#76, #88).
/// Credentials live only in memory until written to a mode-600 file for install.sh.
struct ManagedProxyForm: Equatable {
    var kind: ProxyProtocol = .socks5
    var tls = false
    var tlsServerName = ""
    var useAuth = true
    var username = ""
    var password = ""
    var hasSavedOutbound = false
    var hasSavedAuth = false

    static func fromInstalled(meta: OutboundMeta? = OutboundMeta.load(),
                              managedFileExists: Bool = FileManager.default.fileExists(atPath: Paths.managedOutbound)) -> ManagedProxyForm {
        var f = ManagedProxyForm()
        if let meta {
            f.kind = meta.kind
            f.tls = meta.kind == .http && meta.tls
            f.tlsServerName = meta.serverName
            f.useAuth = meta.hasAuth
            f.hasSavedOutbound = managedFileExists
            f.hasSavedAuth = meta.hasAuth
        } else if managedFileExists {
            f.hasSavedOutbound = true
            f.hasSavedAuth = true
        }
        return f
    }

    var transportLabel: String {
        switch kind {
        case .socks5:
            return L("SOCKS5 (unencrypted transport to proxy)", "SOCKS5 (без шифрования до прокси)")
        case .http where tls:
            let sni = clean(tlsServerName)
            return sni.isEmpty
                ? L("HTTPS proxy (TLS to proxy, certificate verified)", "HTTPS-прокси (TLS до прокси, сертификат проверяется)")
                : L("HTTPS proxy (TLS to proxy, SNI: \(sni), certificate verified)", "HTTPS-прокси (TLS до прокси, SNI: \(sni), сертификат проверяется)")
        case .http:
            return L("HTTP CONNECT (unencrypted transport to proxy)", "HTTP CONNECT (без шифрования до прокси)")
        }
    }

    func validationError() -> String? {
        if kind == .http, tls {
            let sni = clean(tlsServerName)
            if !sni.isEmpty, sni.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) == nil {
                return L("TLS server name must be a plain hostname without spaces",
                         "Имя сервера TLS должно быть обычным доменным именем без пробелов")
            }
        }
        if useAuth {
            let userEmpty = username.isEmpty
            let passEmpty = password.isEmpty
            if hasSavedOutbound, hasSavedAuth {
                if userEmpty != passEmpty {
                    return L("Enter both login and password to replace the saved credentials, or leave both empty to keep them",
                             "Чтобы заменить сохранённые данные, укажите и логин, и пароль, или оставьте оба поля пустыми")
                }
            } else if userEmpty || passEmpty {
                return L("Enter the proxy login and password, or turn off authentication",
                         "Укажите логин и пароль прокси или отключите авторизацию")
            }
        }
        return nil
    }

    func renderJSON(host: String, port: Int) -> Data? {
        var obj: [String: Any] = [
            "type": kind.rawValue,
            "tag": "proxy",
            "server": clean(host),
            "server_port": port,
        ]
        if kind == .socks5 {
            obj["version"] = "5"
        } else if tls {
            var tlsObj: [String: Any] = ["enabled": true, "insecure": false]
            let sni = clean(tlsServerName)
            if !sni.isEmpty { tlsObj["server_name"] = sni }
            obj["tls"] = tlsObj
        }
        if useAuth, !username.isEmpty || !password.isEmpty {
            obj["username"] = username
            obj["password"] = password
        }
        return try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }

    func installPlan(host: String, port: String) -> OutboundInstallPlan {
        guard let portNum = Int(clean(port)), (1...65535).contains(portNum) else { return .none }
        if useAuth, username.isEmpty, password.isEmpty, hasSavedOutbound, hasSavedAuth {
            let useTLS = kind == .http && tls
            return .updateNonSecret(kind: kind, tls: useTLS, serverName: useTLS ? clean(tlsServerName) : "")
        }
        guard let data = renderJSON(host: host, port: portNum) else { return .none }
        return .writeJSON(data)
    }
}

/// The subset of tunlock.conf the app edits. Unknown lines are not kept:
/// the file is fully owned by this form once saved from the app.
struct TunConfig: Equatable {
    /// "ssh": through an SSH forward to your server. "proxy": the TUN app
    /// connects straight to a proxy; Tunlock runs no SSH and never sees the
    /// proxy's login and password, which stay in the TUN app.
    var upstream = "ssh"
    var proxyHost = ""
    var proxyPort = ""
    var vpsIP = ""
    var sshUser = NSUserName()
    var sshPort = "22"
    var identity = ""
    var forward: ForwardKind = .shadowsocks
    var localPort = "10800"
    var remotePort = ""
    var customForward = ""
    var cascade = false
    var jumpHost = ""
    var jumpUser = ""
    var jumpPort = "22"
    var bypassNets: [String] = []
    var bypassDNS: [DNSRule] = []
    /// ALLOW_AWDL: nearby Apple devices (wireless Continuity Camera) over awdl0.
    var allowAWDL = false
    var tunAddr = ""
    var tunMask = ""
    var expectedEgress = ""
    var probeInterval = "30"
    var tunService = ""
    /// Tunlock runs its bundled sing-box (TUN_ENGINE=sing-box) instead of a TUN app.
    var builtinTun = false
    /// Root-only JSON outbound for the built-in sing-box (managed or manual).
    var singboxOutbound = ""
    /// True when the config uses a manual SINGBOX_OUTBOUND path (not Tunlock's managed file).
    var usesManualOutbound: Bool {
        let ob = clean(singboxOutbound)
        return !ob.isEmpty && ob != Paths.managedOutbound
    }
    /// TUN_ENGINE, TUN_SERVICE and SINGBOX_OUTBOUND lines.
    private var tunLines: [String] {
        guard builtinTun else { return ["TUN_SERVICE=\"\(tunService)\""] }
        var lines = ["TUN_ENGINE=sing-box", "TUN_SERVICE=\"\""]
        let ob = clean(singboxOutbound)
        // Never carry the managed proxy outbound over into SSH mode.
        if !ob.isEmpty, isProxy || ob != Paths.managedOutbound {
            lines.append("SINGBOX_OUTBOUND=\"\(ob)\"")
        }
        return lines
    }

    var forwardString: String {
        switch forward {
        case .shadowsocks: return "-L 127.0.0.1:\(localPort):127.0.0.1:\(remotePort)"
        case .socks: return "-D 127.0.0.1:\(localPort)"
        case .custom: return customForward
        }
    }

    var expectedCountry = ""
    /// Advanced keys, including the launch region set by the user. MCP drafts
    /// carry these through unchanged.
    var extras: [(key: String, value: String)] = []

    var runByCountry: String { extra("RUN_BY_COUNTRY") }

    var launchLocale: LaunchRegionSetting {
        get { launchRegion("RUN_LOCALE", "RUN_COUNTRY_LOCALES") }
        set { setLaunchRegion(newValue, "RUN_LOCALE", "RUN_COUNTRY_LOCALES") }
    }

    var launchTimeZone: LaunchRegionSetting {
        get { launchRegion("RUN_TIMEZONE", "RUN_COUNTRY_TIMEZONES") }
        set { setLaunchRegion(newValue, "RUN_TIMEZONE", "RUN_COUNTRY_TIMEZONES") }
    }

    private func extra(_ key: String) -> String { extras.first { $0.key == key }?.value ?? "" }

    private func launchRegion(_ key: String, _ countryKey: String) -> LaunchRegionSetting {
        LaunchRegionSetting(modeOverride: extra(key + "_MODE"), fixed: extra(key), countryChoices: extra(countryKey))
    }

    private mutating func setLaunchRegion(_ setting: LaunchRegionSetting, _ key: String, _ countryKey: String) {
        for (name, value) in [(key + "_MODE", setting.modeOverride), (key, setting.fixed), (countryKey, setting.countryChoices)] {
            if let index = extras.firstIndex(where: { $0.key == name }) {
                extras[index].value = value
            } else if !value.isEmpty {
                extras.append((name, value))
            }
        }
    }

    static let modeledKeys: Set<String> = [
        "UPSTREAM", "PROXY_HOST", "PROXY_PORT", "VPS_IP", "SSH_USER", "SSH_PORT", "SSH_IDENTITY", "SSH_FORWARD",
        "JUMP_HOST", "JUMP_USER", "JUMP_PORT", "BYPASS_NETS", "BYPASS_DNS", "ALLOW_AWDL", "TUN_ADDR", "TUN_MASK", "TUN_SERVICE", "TUN_ENGINE", "SINGBOX_OUTBOUND",
        "EXPECTED_EGRESS", "EXPECTED_COUNTRY", "PROBE_INTERVAL",
    ]

    private var extraLines: [String] { extras.map { "\($0.key)=\"\($0.value)\"" } }

    static func == (a: TunConfig, b: TunConfig) -> Bool {
        a.render() == b.render()
    }

    var isProxy: Bool { upstream == "proxy" }
    /// The pinned exit IP (empty, or "any" when only the country counts).
    /// Pasted values often carry a space or a newline: never compare those.
    var effectiveEgress: String {
        let e = clean(expectedEgress)
        return e.isEmpty ? clean(isProxy ? proxyHost : vpsIP) : e
    }

    /// What counts as "our" exit.
    enum ExitMode: String, CaseIterable, Identifiable {
        case ip, country, both
        var id: String { rawValue }
        var title: String {
            switch self {
            case .ip: return L("Exact IP", "Точный IP")
            case .country: return L("Country", "Страна")
            case .both: return L("IP and country", "IP и страна")
            }
        }
    }

    /// Stored, not derived from the fields: "IP and country" must stay chosen
    /// while the country is still being typed.
    var exitMode: ExitMode = .ip {
        didSet {
            switch exitMode {
            case .ip, .both: if expectedEgress == "any" { expectedEgress = "" }
            case .country: expectedEgress = "any"
            }
        }
    }

    /// Country written to the config: only when the mode uses it.
    private var countryToWrite: String { exitMode == .ip ? "" : expectedCountry.uppercased() }

    /// Would the guard accept this probe answer?
    func exitMatches(ip: String, country: String) -> Bool {
        let ipOK = exitMode == .country || clean(ip) == effectiveEgress
        let countryOK = exitMode == .ip || country.uppercased() == expectedCountry.uppercased()
        return ipOK && countryOK
    }

    var exitDescription: String {
        let c = expectedCountry.isEmpty ? "" : "\(flagEmoji(expectedCountry)) \(countryName(expectedCountry))"
        switch exitMode {
        case .ip: return effectiveEgress
        case .country: return L("any IP in ", "любой IP, страна ") + c
        case .both: return "\(effectiveEgress) · \(c)"
        }
    }

    func render() -> String {
        if isProxy { return renderProxy() }
        var lines = [
            "# Written by Tunlock.app. See tunlock.conf.example for all options.",
            "VPS_IP=\(clean(vpsIP))",
            "SSH_USER=\(clean(sshUser))",
            "SSH_PORT=\(clean(sshPort))",
            "SSH_FORWARD=\"\(forwardString)\"",
            "TUN_ADDR=\(clean(tunAddr))",
            "TUN_MASK=\(tunMask)",
            "PROBE_INTERVAL=\(probeInterval)",
        ] + tunLines
        if !identity.isEmpty { lines.append("SSH_IDENTITY=\(identity)") }
        if !bypassNets.isEmpty { lines.append("BYPASS_NETS=\"\(bypassNets.joined(separator: " "))\"") }
        let dns = bypassDNS.filter { !$0.domain.isEmpty && !$0.server.isEmpty }
        if !dns.isEmpty { lines.append("BYPASS_DNS=\"\(dns.map { "\($0.domain)=\($0.server)" }.joined(separator: " "))\"") }
        if allowAWDL { lines.append("ALLOW_AWDL=yes") }
        if cascade {
            lines.append("JUMP_HOST=\(clean(jumpHost))")
            lines.append("JUMP_USER=\(jumpUser.isEmpty ? sshUser : jumpUser)")
            lines.append("JUMP_PORT=\(clean(jumpPort))")
        }
        if !expectedEgress.isEmpty, expectedEgress != vpsIP { lines.append("EXPECTED_EGRESS=\(clean(expectedEgress))") }
        if !countryToWrite.isEmpty { lines.append("EXPECTED_COUNTRY=\(countryToWrite)") }
        lines += extraLines
        return lines.joined(separator: "\n") + "\n"
    }

    private func renderProxy() -> String {
        var lines = [
            "# Written by Tunlock.app. See tunlock.conf.example for all options.",
            "# The proxy's login and password live only in the TUN app.",
            "UPSTREAM=proxy",
            "PROXY_HOST=\(clean(proxyHost))",
            "PROXY_PORT=\(clean(proxyPort))",
            "TUN_ADDR=\(clean(tunAddr))",
            "TUN_MASK=\(tunMask)",
            "PROBE_INTERVAL=\(probeInterval)",
        ] + tunLines
        if !bypassNets.isEmpty { lines.append("BYPASS_NETS=\"\(bypassNets.joined(separator: " "))\"") }
        let dns = bypassDNS.filter { !$0.domain.isEmpty && !$0.server.isEmpty }
        if !dns.isEmpty { lines.append("BYPASS_DNS=\"\(dns.map { "\($0.domain)=\($0.server)" }.joined(separator: " "))\"") }
        if allowAWDL { lines.append("ALLOW_AWDL=yes") }
        if !expectedEgress.isEmpty, expectedEgress != proxyHost { lines.append("EXPECTED_EGRESS=\(clean(expectedEgress))") }
        if !countryToWrite.isEmpty { lines.append("EXPECTED_COUNTRY=\(countryToWrite)") }
        lines += extraLines
        return lines.joined(separator: "\n") + "\n"
    }

    static func parse(_ text: String) -> TunConfig {
        var values: [String: String] = [:]
        var order: [String] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            var value = String(line[line.index(after: eq)...])
            if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]) }
            value = value.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if values[key] == nil { order.append(key) }
            values[key] = value
        }
        var c = TunConfig()
        c.extras = order.filter { !modeledKeys.contains($0) }.map { ($0, values[$0] ?? "") }
        c.vpsIP = values["VPS_IP"] ?? ""
        c.sshUser = values["SSH_USER"] ?? c.sshUser
        c.sshPort = values["SSH_PORT"] ?? "22"
        c.identity = values["SSH_IDENTITY"] ?? ""
        c.tunAddr = values["TUN_ADDR"] ?? ""
        c.tunMask = values["TUN_MASK"] ?? ""
        c.expectedEgress = values["EXPECTED_EGRESS"] ?? ""
        c.probeInterval = values["PROBE_INTERVAL"] ?? "30"
        c.jumpHost = values["JUMP_HOST"] ?? ""
        c.cascade = !c.jumpHost.isEmpty
        c.jumpUser = values["JUMP_USER"] ?? ""
        c.jumpPort = values["JUMP_PORT"] ?? "22"
        c.tunService = values["TUN_SERVICE"] ?? ""
        c.builtinTun = values["TUN_ENGINE"] == "sing-box"
        c.singboxOutbound = values["SINGBOX_OUTBOUND"] ?? ""
        c.upstream = values["UPSTREAM"] == "proxy" ? "proxy" : "ssh"
        c.proxyHost = values["PROXY_HOST"] ?? ""
        c.proxyPort = values["PROXY_PORT"] ?? ""
        c.expectedCountry = values["EXPECTED_COUNTRY"] ?? ""
        let pinnedAny = c.expectedEgress == "any"
        c.exitMode = pinnedAny ? .country : (c.expectedCountry.isEmpty ? .ip : .both)
        if pinnedAny { c.expectedEgress = "any" }
        c.allowAWDL = values["ALLOW_AWDL"] == "yes"
        c.bypassNets = (values["BYPASS_NETS"] ?? "").split(separator: " ").map(String.init)
        c.bypassDNS = (values["BYPASS_DNS"] ?? "").split(separator: " ").compactMap { item in
            let p = item.split(separator: "=", maxSplits: 1).map(String.init)
            return p.count == 2 ? DNSRule(domain: p[0], server: p[1]) : nil
        }
        let fwd = values["SSH_FORWARD"] ?? ""
        let parts = fwd.split(separator: " ").map(String.init)
        let spec = parts.count == 2 ? parts[1].split(separator: ":").map(String.init) : []
        if parts.count == 2, parts[0] == "-L", spec.count == 4, spec[0] == "127.0.0.1", spec[2] == "127.0.0.1" {
            c.forward = .shadowsocks; c.localPort = spec[1]; c.remotePort = spec[3]
        } else if parts.count == 2, parts[0] == "-D", spec.count <= 2, let port = spec.last {
            c.forward = .socks; c.localPort = port
        } else if !fwd.isEmpty {
            c.forward = .custom; c.customForward = fwd
        }
        return c
    }

    static func loadDraft() -> TunConfig? {
        guard let text = try? String(contentsOfFile: Paths.draft, encoding: .utf8) else { return nil }
        return parse(text)
    }

    static func loadInstalled() -> TunConfig? {
        guard let text = try? String(contentsOfFile: Paths.config, encoding: .utf8) else { return nil }
        return parse(text)
    }

    /// Validates with the same parser the root guard uses; returns its error.
    func validate() async -> String? {
        let tmp = NSTemporaryDirectory() + "tunlock-check-\(UUID().uuidString).conf"
        do { try render().write(toFile: tmp, atomically: true, encoding: .utf8) } catch { return error.localizedDescription }
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let r = await run("/bin/bash", [Paths.bundledCLI, "config"], env: ["TUNLOCK_CONF": tmp])
        if r.ok { return r.output.split(separator: "\n").contains("TUN_CONFLICT=1") ? tunConflictMessage() : nil }
        return r.output.replacingOccurrences(of: "tunlock: ", with: "").replacingOccurrences(of: tmp + ":", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// VPN services macOS knows (scutil --nc list), e.g. "Karing".
func vpnServices() -> [String] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
    p.arguments = ["--nc", "list"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return out.split(separator: "\n").compactMap { line in
        guard let a = line.firstIndex(of: "\""), let b = line[line.index(after: a)...].firstIndex(of: "\"") else { return nil }
        return String(line[line.index(after: a)..<b])
    }
}

/// Trims spaces and line breaks that come with pasted addresses.
func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

func looksLikeIPv4(_ s: String) -> Bool {
    let p = clean(s).split(separator: ".", omittingEmptySubsequences: false)
    return p.count == 4 && p.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
}

/// The one exit check for the app and for MCP. Only an address that sits on a
/// utun right now, and the request is bound to that interface by name: a Wi-Fi
/// address can never reveal the direct IP. Blocking; call off the main thread.
enum ExitProbe: Equatable {
    case notTun
    case ambiguousTun
    case noAnswer
    case seen(ip: String, country: String, interface: String)
}

func tunConflictMessage() -> String {
    L("Multiple utun interfaces match these settings. Stop the extra TUN app or give it a different address.",
      "Настройкам соответствуют несколько utun. Остановите лишнее TUN-приложение или задайте ему другой адрес.")
}

func probeExit(tunAddr: String, tunMask: String) -> ExitProbe {
    let address = clean(tunAddr), mask = clean(tunMask)
    let candidates = matchingTunInterfaces(tunInterfaces(), address: address, mask: mask)
    guard candidates.count <= 1 else { return .ambiguousTun }
    guard let tun = candidates.first else { return .notTun }
    let r = cloudflareTrace("https://1.1.1.1/cdn-cgi/trace", interface: tun.name)
    let current = matchingTunInterfaces(tunInterfaces(), address: address, mask: mask)
    guard current.count <= 1 else { return .ambiguousTun }
    guard current.first == tun, !r.ip.isEmpty else { return .noAnswer }
    return .seen(ip: r.ip, country: r.country, interface: tun.name)
}

/// AI services behind Cloudflare: what address each of them sees through the
/// TUN interface. A TUN app's routing rules may send them another way than the probe.
let aiHosts = ["claude.ai", "api.anthropic.com", "chatgpt.com"]

func probeAIHosts(interface: String) -> [(host: String, ip: String, country: String)] {
    aiHosts.map { host in
        let r = cloudflareTrace("https://\(host)/cdn-cgi/trace", interface: interface)
        return (host, r.ip, r.country)
    }
}

/// One /cdn-cgi/trace request bound to an interface by name.
func cloudflareTrace(_ url: String, interface: String) -> (ip: String, country: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    p.arguments = ["-4fsS", "--noproxy", "*", "--interface", "if!\(interface)",
                   "--connect-timeout", "4", "--max-time", "6", url]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return ("", "") }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    var ip = "", cc = ""
    for line in out.split(separator: "\n") {
        if line.hasPrefix("ip=") { ip = String(line.dropFirst(3)) }
        if line.hasPrefix("loc=") { cc = String(line.dropFirst(4)) }
    }
    return (ip, cc)
}

/// The Mac's time zone and its country (from the system's zone.tab). Sites can
/// read the browser's time zone; one far from the exit's country stands out.
func macTimeZone() -> (zone: String, country: String) {
    let zone = TimeZone.current.identifier
    guard let tab = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else { return (zone, "") }
    for line in tab.split(separator: "\n") where !line.hasPrefix("#") {
        let f = line.split(separator: "\t")
        if f.count >= 3, f[2] == zone { return (zone, String(f[0])) }
    }
    return (zone, "")
}

/// One parse of `tunlock test` output, for the header and the lines alike.
/// Run through AppleScript, the output comes with CR line breaks.
struct LeakOutput {
    /// The lines to show, without RESULT=, SKIPPED= and UNCONFIRMED=.
    let lines: [String]
    /// The RESULT= value: pass, fail, incomplete or baseline.
    let result: String?
    /// What the run could not prove blocked: ipv4, udp, ipv6.
    let unconfirmed: [String]

    init(_ output: String) {
        let all = output.split(whereSeparator: { $0.isNewline }).map(String.init)
        func value(_ key: String) -> String? {
            all.last { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        result = value("RESULT")
        unconfirmed = (value("UNCONFIRMED") ?? "").split(separator: " ").map(String.init)
        lines = all.filter { !$0.hasPrefix("RESULT=") && !$0.hasPrefix("SKIPPED=") && !$0.hasPrefix("UNCONFIRMED=") }
    }
}

/// User-facing names for the hops, set in Settings (display only).
/// Each name belongs to the server address it was given for, so switching
/// to another configuration never labels its hops with the old names.
enum HopNames {
    /// JSON object in UserDefaults: "entry <host>" or "exit <ip>" → name.
    static let storeKey = "hopNamesByServer"
    /// Global names from 0.23.0 and earlier. They were not tied to a server,
    /// so they are dropped rather than guessed onto the current one.
    static let legacyKeys = ["entryName", "exitName"]

    static func entry(host: String) -> String? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return h.isEmpty ? nil : "entry " + h
    }

    /// The pinned exit IP, or the country when any IP of it is accepted.
    static func exit(expected: String, country: String) -> String? {
        let e = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        if !e.isEmpty, e != "any" { return "exit " + e }
        let c = country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return c.isEmpty ? nil : "exit country " + c
    }

    /// Host part of the state's "entry=host:port".
    static func host(ofEntry entry: String) -> String {
        guard let i = entry.lastIndex(of: ":") else { return entry }
        return String(entry[..<i])
    }

    static func decode(_ raw: String) -> [String: String] {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return obj
    }

    static func name(in raw: String, for key: String?) -> String {
        key.flatMap { decode(raw)[$0] } ?? ""
    }

    /// The store with the name for key set, or removed when empty.
    static func setting(_ name: String, for key: String?, in raw: String) -> String {
        guard let key else { return raw }
        var names = decode(raw)
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names[key] = n.isEmpty ? nil : name
        guard let data = try? JSONSerialization.data(withJSONObject: names, options: [.sortedKeys]) else { return raw }
        return String(decoding: data, as: UTF8.self)
    }

    static func dropLegacy() {
        legacyKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }
}

/// How launchd reports the background guard job (`tunlock.guard`).
enum ServiceLiveness: Equatable {
    case unknown
    case running
    case stopped
}

/// Parses `launchctl print system/tunlock.guard` exit status and output.
/// A spawn failure (`status < 0`) stays `.unknown` so transient process errors
/// are not misreported as a stopped service.
func parseGuardLiveness(status: Int32, output: String) -> ServiceLiveness {
    if status < 0 { return .unknown }
    guard status == 0 else { return .stopped }
    for line in output.split(whereSeparator: \.isNewline) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "state = running" { return .running }
        if trimmed.hasPrefix("state = ") { return .stopped }
    }
    return .stopped
}

/// Freshness of the guard's state file, distinguishing a slow running service
/// from a stopped or hung one (#149).
enum StatusFreshness: Equatable {
    /// Fresh state arriving steadily: safe to show the guard's actual verdict.
    case fresh
    /// Status is older than `staleThreshold` (or recovering from repeated delays)
    /// while the service is running or not yet confirmed stopped. Protection must
    /// not be reported as confirmed in this state.
    case delayed
    /// Service is confirmed stopped or has not updated past `unresponsiveThreshold`.
    case unresponsive
}

/// Tracks state freshness with recovery hysteresis so repeated delayed ticks
/// under high CPU load keep the UI stable without claiming confirmed protection
/// on stale data (#149).
struct StatusFreshnessTracker {
    var staleThreshold: TimeInterval = 10
    var unresponsiveThreshold: TimeInterval = 60
    var recoveryWindow: TimeInterval = 10
    var recoveryUpdatesRequired: Int = 2

    private var wasDelayed = false
    private var recoveryStart: TimeInterval?
    private var recoveryUpdates = 0
    private var lastRecoveryUpdated: TimeInterval = 0

    mutating func reset() {
        wasDelayed = false
        recoveryStart = nil
        recoveryUpdates = 0
        lastRecoveryUpdated = 0
    }

    /// Evaluates current freshness from the latest `updated` timestamp and
    /// launchd liveness. Urgent fresh states (e.g. blocked or unprotected)
    /// bypass recovery hysteresis so failures are never hidden.
    mutating func evaluate(
        now: TimeInterval,
        updated: TimeInterval,
        liveness: ServiceLiveness,
        isUrgentFreshState: Bool = false
    ) -> StatusFreshness {
        let age: TimeInterval = updated > 0 ? max(0, now - updated) : .infinity
        let rawStale = updated <= 0 || now - updated > staleThreshold

        if rawStale {
            recoveryStart = nil
            recoveryUpdates = 0
            lastRecoveryUpdated = 0
            if liveness == .stopped || age > unresponsiveThreshold {
                return .unresponsive
            }
            wasDelayed = true
            return .delayed
        }

        if !wasDelayed {
            return .fresh
        }

        if isUrgentFreshState {
            reset()
            return .fresh
        }

        if recoveryStart == nil {
            recoveryStart = now
            recoveryUpdates = 1
            lastRecoveryUpdated = updated
        } else if updated > lastRecoveryUpdated {
            recoveryUpdates += 1
            lastRecoveryUpdated = updated
        }

        if let start = recoveryStart,
           recoveryUpdates >= recoveryUpdatesRequired,
           now - start >= recoveryWindow {
            reset()
            return .fresh
        }
        return .delayed
    }
}
