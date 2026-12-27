import AppKit
import Foundation
import IOKit.pwr_mgt
import ServiceManagement
import SwiftUI

enum Verdict {
    case notSetUp, starting, delayed, notRunning, protected, blocked, direct, unprotected, switchFailed

    var symbol: String {
        switch self {
        case .protected: return "lock.shield.fill"
        case .blocked: return "exclamationmark.shield.fill"
        case .direct: return "shield.slash"
        case .notSetUp: return "shield"
        case .starting: return "hourglass"
        case .delayed: return "clock"
        case .notRunning, .unprotected, .switchFailed: return "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .protected: return .green
        case .blocked, .delayed: return .orange
        case .direct: return .secondary
        case .notSetUp, .starting: return .secondary
        case .notRunning, .unprotected, .switchFailed: return .red
        }
    }

    var title: String {
        switch self {
        case .protected: return L("Protected", "Защищено")
        case .blocked: return L("Internet blocked", "Интернет заблокирован")
        case .direct: return L("Off", "Выключено")
        case .notSetUp: return L("Not set up", "Не настроено")
        case .starting: return L("Starting the service", "Запуск службы")
        case .delayed: return L("Status delayed", "Данные не обновились")
        case .notRunning: return L("Service not running", "Служба не работает")
        case .unprotected: return L("Protection failed", "Защита не действует")
        case .switchFailed: return L("Switch failed", "Сбой переключения")
        }
    }

    var explanation: String {
        switch self {
        case .protected:
            return L("All traffic leaves through your server, and its IP is verified.",
                     "Весь трафик идёт через ваш сервер, его IP проверен.")
        case .blocked:
            return L("No verified tunnel, so nothing leaves the Mac. Turn on your TUN app or wait for reconnection.",
                     "Проверенного туннеля нет, поэтому ничего не выходит наружу. Включите TUN-приложение или дождитесь переподключения.")
        case .direct:
            return L("Tunlock blocks nothing. Its SSH tunnel and the TUN app are stopped; traffic goes as usual.",
                     "Tunlock ничего не блокирует. Его SSH-туннель и TUN-приложение остановлены, трафик идёт как обычно.")
        case .notSetUp:
            return L("Enter your server once, and Tunlock does the rest.",
                     "Один раз укажите сервер, остальное Tunlock сделает сам.")
        case .starting:
            return L("Tunlock is checking its background service and starts it if it is not running.",
                     "Tunlock проверяет фоновую службу и запускает её, если она не работает.")
        case .delayed:
            return L("The background service is running, but its status has not updated yet. Protection is confirmed only when fresh data arrives.",
                     "Фоновая служба работает, но статус пока не обновился. Защита подтверждается только по свежим данным.")
        case .notRunning:
            return L("The background service is not running, so protection cannot be turned on. Press Start service below.",
                     "Фоновая служба не работает, поэтому защиту не включить. Нажмите «Запустить службу» ниже.")
        case .unprotected:
            return L("Protected mode is on, but Tunlock's firewall rules are not the ones deciding.",
                     "Защищённый режим включён, но решают не правила Tunlock.")
        case .switchFailed:
            return L("Direct mode was asked, but the firewall rules could not be removed: the internet may still be blocked.",
                     "Запрошен прямой режим, но правила файрвола снять не удалось: интернет может оставаться заблокированным.")
        }
    }
}

/// Why off asks first.
func ruSessionsAcc(_ n: Int) -> String {
    let m100 = n % 100, m10 = n % 10
    if m10 == 1 && m100 != 11 { return "сессию" }
    if (2...4).contains(m10) && !(12...14).contains(m100) { return "сессии" }
    return "сессий"
}

func ruSessionsNom(_ n: Int) -> String {
    let m100 = n % 100, m10 = n % 10
    if m10 == 1 && m100 != 11 { return "сессия" }
    if (2...4).contains(m10) && !(12...14).contains(m100) { return "сессии" }
    return "сессий"
}

struct OffPrompt: Equatable {
    enum ClientsState: Equatable {
        case none
        case clients([String])
        case checkFailed
    }

    var clients: ClientsState
    var heldCount: Int

    /// Claude's own processes: with AI_NETS on, Anthropic stays closed while off.
    static let claudeProcesses: Set<String> = ["claude", "Claude"]

    var title: String {
        if heldCount > 0 {
            return L("Protected sessions are running", "Активны закреплённые сессии")
        }
        return clients == .checkFailed
            ? L("Could not check AI apps", "Не удалось проверить AI-приложения")
            : L("AI apps are still running", "AI-приложения ещё запущены")
    }

    var confirmButtonTitle: String {
        if heldCount > 0 {
            return L("End \(heldCount) \(heldCount == 1 ? "session" : "sessions") and turn off",
                     "Завершить \(heldCount) \(ruSessionsAcc(heldCount)) и выключить")
        }
        return L("Turn off anyway", "Всё равно выключить")
    }

    /// claudeClosed: the guard keeps Anthropic's networks closed outside the tunnel.
    func message(claudeClosed: Bool) -> String {
        var parts: [String] = []
        if heldCount > 0 {
            parts.append(L("\(heldCount) \(heldCount == 1 ? "session was" : "sessions were") started with tunlock run --hold. Turning Tunlock off will terminate \(heldCount == 1 ? "it" : "them") before removing firewall rules so traffic cannot leave directly.",
                           "Через tunlock run --hold \(heldCount == 1 ? "запущена" : "запущено") \(heldCount) \(ruSessionsNom(heldCount)). Выключение Tunlock сначала завершит \(heldCount == 1 ? "её" : "их") и только потом снимет правила файрвола, чтобы трафик не ушёл напрямую."))
        }
        switch clients {
        case .none:
            break
        case .clients(let processes):
            let closed = claudeClosed ? processes.filter { Self.claudeProcesses.contains($0) } : []
            let open = processes.filter { !closed.contains($0) }
            if !open.isEmpty {
                let list = aiDisplayNames(open).joined(separator: ", ")
                parts.append(L("\(list): their next request will leave with your direct IP. Close them first (/exit in Claude Code), then turn Tunlock off.",
                               "\(list): их следующий запрос уйдёт с вашим прямым IP. Сначала закройте их (/exit в Claude Code), потом выключайте Tunlock."))
            }
            if !closed.isEmpty {
                let list = aiDisplayNames(closed).joined(separator: ", ")
                parts.append(L("\(list): Anthropic stays closed while Tunlock is off, so their requests fail instead of leaving directly.",
                               "\(list): пока Tunlock выключен, Anthropic закрыт, поэтому их запросы не уйдут напрямую, а завершатся ошибкой."))
            }
        case .checkFailed:
            parts.append(L("Tunlock could not check for running AI apps. If an AI client is open, its next request will leave with your direct IP.",
                           "Tunlock не смог проверить, запущены ли AI-приложения. Если открыт AI-клиент, его следующий запрос уйдёт с вашим прямым IP."))
        }
        return parts.joined(separator: " ")
    }
}

@MainActor
final class StatusModel: ObservableObject {
    static let shared = StatusModel()

    @Published private(set) var state: [String: String] = [:]
    @Published private(set) var installed = false
    @Published private(set) var stale = true
    @Published private(set) var freshness: StatusFreshness = .unresponsive
    private var freshnessTracker = StatusFreshnessTracker()
    private var serviceLiveness: ServiceLiveness = .unknown
    private var livenessCheckedAt = Date.distantPast
    private var checkingLiveness = false
    @Published private(set) var rate: (down: Double, up: Double)?
    @Published private(set) var totalDown: Double = 0
    @Published private(set) var totalUp: Double = 0
    /// Public IP and country seen in direct mode (the guard only probes the tunnel).
    @Published private(set) var directIP: String?
    @Published private(set) var directCountry: String?
    private var directCheckedAt = Date.distantPast
    @Published private(set) var rateInterface: String?
    @Published var busy: String?
    /// install.sh --verify's phase and deadline while it checks the exit.
    @Published var applyProgress: [String: String] = [:]
    /// Live and persisted background service auto-update status (#103).
    @Published private(set) var autoupdateLive: [String: String] = [:]
    @Published private(set) var autoupdateStatus: [String: String] = [:]
    @Published var serviceUpdateError: ApplyReport?
    @Published private(set) var installedConfigError: String?
    @Published private(set) var terminalIntegrationNeedsUpdate = false
    private var postUpdateCheckKey = ""
    private var applyStartedAt = TimeInterval.infinity
    @Published var message: String?
    @Published var testOutput: String?
    /// Set when off was asked while AI clients run, or when that could not be checked.
    @Published private(set) var offPrompt: OffPrompt?
    private var checkingOff = false
    /// AI clients running now (display names), checked every few seconds.
    @Published private(set) var aiClients: [String] = []
    private var aiCheckedAt = Date.distantPast
    /// True while the "keep awake" option holds off idle sleep for running AI clients.
    @Published private(set) var keepingAwake = false
    private var sleepAssertion: IOPMAssertionID = 0

    private var meter = RateMeter()
    private var timer: Timer?
    // Notifications fire only for a state that held for a few seconds.
    private var shownVerdict: Verdict?
    private var pendingVerdict: Verdict?
    private var pendingSince = Date()

    /// The pending agent draft (its text doubles as its version), if any.
    @Published private(set) var draftID: String?
    private var initialized = false
    /// A guard that has not written its state yet is "starting" for the
    /// first seconds after launch, then the app starts it itself once.
    private let launchedAt = Date()
    private var startAttempted = false
    @Published private(set) var startingService = false
    /// macOS keeps Tunlock's launchd jobs switched off in Login Items: they do
    /// not start after a restart, even though a manual start still works.
    @Published private(set) var backgroundBlocked = false
    private var backgroundCheckedAt = Date.distantPast

    private init() {
        refresh()
        initialized = true
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in StatusModel.shared.refresh() }
        }
    }

    func refresh() {
        installed = FileManager.default.fileExists(atPath: Paths.daemon)
            && FileManager.default.fileExists(atPath: Paths.config)
        let s = parseKeyValues((try? String(contentsOfFile: Paths.state, encoding: .utf8)) ?? "")
        state = s
        // A file left by an earlier, interrupted apply must not show as this one.
        var progress = parseKeyValues((try? String(contentsOfFile: Paths.apply, encoding: .utf8)) ?? "")
        if (TimeInterval(progress["since"] ?? "") ?? 0) < applyStartedAt { progress = [:] }
        if progress != applyProgress { applyProgress = progress }
        let liveUpd = parseKeyValues((try? String(contentsOfFile: Paths.autoupdateLive, encoding: .utf8)) ?? "")
        if liveUpd != autoupdateLive { autoupdateLive = liveUpd }
        let persUpd = parseKeyValues((try? String(contentsOfFile: Paths.autoupdateStatus, encoding: .utf8)) ?? "")
        if persUpd != autoupdateStatus { autoupdateStatus = persUpd }
        if case .upToDate = serviceUpdate, serviceUpdateError != nil { serviceUpdateError = nil }
        checkPostUpdateSettings()
        if mode != "protected", offPrompt != nil { cancelOff() }
        let now = Date().timeIntervalSince1970
        let updated = TimeInterval(s["updated"] ?? "") ?? 0
        let rawStale = updated <= 0 || now - updated > freshnessTracker.staleThreshold
        stale = rawStale
        if !installed {
            freshnessTracker.reset()
            serviceLiveness = .unknown
            livenessCheckedAt = .distantPast
            freshness = .unresponsive
        } else {
            let rawVerdict = Self.rawFreshVerdict(s)
            let urgent = rawVerdict == .blocked || rawVerdict == .unprotected || rawVerdict == .switchFailed
            let nextFreshness = freshnessTracker.evaluate(
                now: now, updated: updated, liveness: serviceLiveness, isUrgentFreshState: urgent)
            if nextFreshness != freshness { freshness = nextFreshness }
            if rawStale {
                checkServiceLiveness()
            } else if nextFreshness == .fresh {
                serviceLiveness = .unknown
                livenessCheckedAt = .distantPast
            }
        }
        if installed, (freshness == .unresponsive && Date().timeIntervalSince(backgroundCheckedAt) > 10)
            || Date().timeIntervalSince(backgroundCheckedAt) > 30 {
            backgroundCheckedAt = Date()
            let blocked = Self.launchdJobsDisallowed()
            if blocked != backgroundBlocked { backgroundBlocked = blocked }
        } else if !installed, backgroundBlocked {
            backgroundBlocked = false
        }
        if installed, freshness == .unresponsive, !isAutoUpdating, !startAttempted, Date().timeIntervalSince(launchedAt) >= 6 { startService() }
        // Tunnel traffic when there is a tunnel, otherwise the main connection.
        let iface = (s["tun"].flatMap { $0.isEmpty ? nil : $0 }) ?? primaryInterface()
        if iface != rateInterface { totalDown = 0; totalUp = 0 }
        rateInterface = iface
        if let r = meter.sample(iface) {
            rate = (r.down, r.up)
            totalDown += r.dDown
            totalUp += r.dUp
        } else {
            rate = nil
        }
        checkDirectIP()
        checkAIClients()
        holdIdleSleep()
        trackVerdict()
        watchDraft()
    }

    private func checkAIClients() {
        guard Date().timeIntervalSince(aiCheckedAt) > 3 else { return }
        aiCheckedAt = Date()
        Task { aiClients = aiDisplayNames(await runningAIProcesses() ?? []) }
    }

    /// Blocks only idle sleep: closing the lid, choosing Sleep or a critical
    /// battery still sleep the Mac, and the system drops the assertion when
    /// Tunlock exits, so nothing is left behind.
    private func holdIdleSleep() {
        let want = UserDefaults.standard.bool(forKey: "keepAwake") && !aiClients.isEmpty
        guard want != keepingAwake else { return }
        if want {
            keepingAwake = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Tunlock: AI clients are running" as CFString, &sleepAssertion) == kIOReturnSuccess
        } else {
            IOPMAssertionRelease(sleepAssertion)
            keepingAwake = false
        }
    }

    /// Process names of the AI clients running now; nil when the check failed.
    func runningAIProcesses() async -> [String]? {
        let r = await run(Paths.bundledCLI, ["ai-clients"])
        guard r.ok else { return nil }
        return r.output.split(separator: "\n").map { clean(String($0)) }.filter { !$0.isEmpty }
    }

    private func checkDirectIP() {
        guard verdict == .direct else { directIP = nil; directCountry = nil; return }
        guard Date().timeIntervalSince(directCheckedAt) > 60 else { return }
        directCheckedAt = Date()
        Task {
            let r = await run("/usr/bin/curl", ["-4fsS", "--max-time", "6", "https://1.1.1.1/cdn-cgi/trace"])
            var values: [String: String] = [:]
            for line in r.output.split(separator: "\n") {
                let p = line.split(separator: "=", maxSplits: 1).map(String.init)
                if p.count == 2 { values[p[0]] = p[1] }
            }
            directIP = values["ip"]
            directCountry = values["loc"]
        }
    }

    private func checkServiceLiveness() {
        guard !checkingLiveness, Date().timeIntervalSince(livenessCheckedAt) >= 4 else { return }
        checkingLiveness = true
        livenessCheckedAt = Date()
        Task {
            let r = await run("/bin/launchctl", ["print", "system/tunlock.guard"])
            checkingLiveness = false
            let next = parseGuardLiveness(status: r.status, output: r.output)
            if next != serviceLiveness {
                serviceLiveness = next
                let now = Date().timeIntervalSince1970
                let updated = TimeInterval(state["updated"] ?? "") ?? 0
                let rawVerdict = Self.rawFreshVerdict(state)
                let urgent = rawVerdict == .blocked || rawVerdict == .unprotected || rawVerdict == .switchFailed
                let nextFreshness = freshnessTracker.evaluate(
                    now: now, updated: updated, liveness: serviceLiveness, isUrgentFreshState: urgent)
                if nextFreshness != freshness { freshness = nextFreshness }
                trackVerdict()
            }
        }
    }

    private static func rawFreshVerdict(_ s: [String: String]) -> Verdict {
        if s["mode"] == "direct" { return (s["error"] ?? "").isEmpty ? .direct : .switchFailed }
        let rules = Int(s["pf_rules"] ?? "") ?? 0
        if s["pf_enabled"] == "1", s["pf_reachable"] == "1", rules > 0, (s["error"] ?? "").isEmpty,
           (s["pf_conflict"] ?? "").isEmpty {
            return s["phase"] == "open" ? .protected : .blocked
        }
        return .unprotected
    }

    var verdict: Verdict {
        if !installed { return .notSetUp }
        switch freshness {
        case .fresh:
            return Self.rawFreshVerdict(state)
        case .delayed:
            return startingService || isAutoUpdating || (!startAttempted && Date().timeIntervalSince(launchedAt) < 6) ? .starting : .delayed
        case .unresponsive:
            return startingService || isAutoUpdating || (!startAttempted && Date().timeIntervalSince(launchedAt) < 6) ? .starting : .notRunning
        }
    }

    var mode: String { state["mode"] ?? "direct" }
    var heldCount: Int { Int(state["held"] ?? "") ?? 0 }

    var installedVersion: String? { backendVersion(atPath: Paths.cli) }
    var bundledVersion: String? { backendVersion(atPath: Paths.bundledCLI) }

    var serviceUpdate: ServiceUpdateState {
        let fm = FileManager.default
        let bundleSigned = fm.fileExists(atPath: Paths.bundledManifest) && fm.fileExists(atPath: Paths.bundledManifestSig)
        let appInApplications = Bundle.main.bundlePath == "/Applications/Tunlock.app"
        let hasVerifier = fm.isExecutableFile(atPath: "/usr/local/libexec/tunlock/tunlock-verify")
        return evaluateServiceUpdate(
            installed: installed,
            installedVersion: installedVersion,
            bundledVersion: bundledVersion,
            bundleSigned: bundleSigned,
            appInApplications: appInApplications,
            hasVerifierInstalled: hasVerifier,
            liveStatus: autoupdateLive,
            persistedStatus: autoupdateStatus)
    }

    var isAutoUpdating: Bool {
        if case .updating = serviceUpdate { return true }
        return false
    }

    var needsUpdate: Bool {
        guard installed, let a = installedVersion, let b = bundledVersion else { return false }
        return compareSemVer(b, a) == 1
    }

    var postUpdateSettingsAction: PostUpdateSettingsAction {
        evaluatePostUpdateSettings(
            installed: installed,
            serviceUpdate: serviceUpdate,
            configValidationError: installedConfigError,
            terminalIntegrationNeedsUpdate: terminalIntegrationNeedsUpdate)
    }

    /// On launch, open Settings for initial setup, a pending agent draft, or
    /// settings that actually need user attention — never while a signed release
    /// is updating the background service automatically (#103, #97).
    var shouldOpenSettingsOnLaunch: Bool {
        if !installed || draftID != nil { return true }
        if postUpdateSettingsAction != .none { return true }
        return false
    }

    private func checkPostUpdateSettings() {
        guard installed else {
            installedConfigError = nil
            terminalIntegrationNeedsUpdate = false
            postUpdateCheckKey = ""
            return
        }
        let confText = (try? String(contentsOfFile: Paths.config, encoding: .utf8)) ?? ""
        let key = "\(installedVersion ?? "")|\(bundledVersion ?? "")|\(confText.hashValue)"
        guard key != postUpdateCheckKey else { return }
        postUpdateCheckKey = key
        let cfg = TunConfig.loadInstalled()
        Task {
            let err: String?
            if let cfg {
                err = await cfg.validate()
            } else {
                err = nil
            }
            let termNeeds = (try? TerminalIntegration(directory: NSHomeDirectory()))?.needsUpdate ?? false
            if self.postUpdateCheckKey == key {
                self.installedConfigError = err
                self.terminalIntegrationNeedsUpdate = termNeeds
            }
        }
    }

    /// Re-runs the bundled install.sh via the macOS administrator prompt while
    /// preserving the installed config, sudoers, and confirm-off settings (#103).
    func updateServiceManually() {
        guard busy == nil else { return }
        busy = L("Updating background service…", "Обновляю фоновую службу…")
        serviceUpdateError = nil
        let passwordless = FileManager.default.fileExists(atPath: Paths.sudoers)
        let confirmOff = FileManager.default.fileExists(atPath: Paths.confirmOff)
        Task {
            var cmd = "/bin/bash \(shellQuote(Paths.bundled + "/install.sh")) --user \(shellQuote(NSUserName()))"
            if passwordless { cmd += " --sudoers" }
            if confirmOff { cmd += " --confirm-off" }
            let started = Date().timeIntervalSince1970
            let r = await runAsAdmin(cmd)
            busy = nil
            postUpdateCheckKey = ""
            freshnessTracker.reset()
            serviceLiveness = .unknown
            livenessCheckedAt = .distantPast
            refresh()
            if r.cancelled {
                serviceUpdateError = ApplyReport(title: L("Cancelled: nothing changed.", "Отменено: ничего не изменилось."))
                return
            }
            if r.ok {
                serviceUpdateError = nil
                return
            }
            let fresh = { (TimeInterval(self.state["updated"] ?? "") ?? 0) >= started }
            for _ in 0..<10 where installed && !fresh() {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                refresh()
            }
            let v = !installed || fresh() ? verdict : .notRunning
            let now = v == .protected ? L("Protected now: exit ", "Сейчас защищено: выход ") + exitText()
                : L("Protection now: ", "Защита сейчас: ") + v.title + ". " + v.explanation
            serviceUpdateError = applyFailureReport(
                output: r.output, saved: true, hadConfig: true,
                protection: now, reasonText: { self.closeReason($0, $1) })
        }
    }

    // MARK: actions

    func setMode(_ protected: Bool) {
        if protected, verdict == .starting {
            message = L("The background service is starting. Try again in a few seconds.",
                        "Фоновая служба запускается. Повторите через несколько секунд.")
            return
        }
        if protected, verdict == .notRunning {
            message = L("The background service is not running. Press Start service.",
                        "Фоновая служба не запущена. Нажмите «Запустить службу».")
            return
        }
        if !protected {
            // A client opened under protection keeps its session and reconnects
            // with the direct IP once the rules are gone: ask first.
            Task { await askOff() }
            return
        }
        switchMode(true)
    }

    private func askOff() async {
        guard mode == "protected", busy == nil, offPrompt == nil, !checkingOff else { return }
        checkingOff = true
        defer { checkingOff = false }
        let held = heldCount
        let result = await runningAIProcesses()
        guard mode == "protected", busy == nil else { return }
        // A failed check is not "none running": the user decides.
        guard let processes = result else {
            offPrompt = OffPrompt(clients: .checkFailed, heldCount: held)
            return
        }
        aiClients = aiDisplayNames(processes)
        if processes.isEmpty && held == 0 {
            turnOff(confirmed: [], endHeld: false)
        } else {
            offPrompt = OffPrompt(clients: processes.isEmpty ? .none : .clients(processes), heldCount: held)
        }
    }

    func cancelOff() { offPrompt = nil }

    /// Turns off after the held sessions / AI clients warning was confirmed.
    func turnOffAnyway() {
        guard let prompt = offPrompt, mode == "protected", busy == nil else { return }
        cancelOff()
        let endHeld = prompt.heldCount > 0
        switch prompt.clients {
        case .none: turnOff(confirmed: [], endHeld: endHeld)
        case .clients(let processes): turnOff(confirmed: processes, endHeld: endHeld)
        case .checkFailed: turnOff(confirmed: ["?"], endHeld: endHeld)
        }
    }

    /// The password prompt may wait for minutes: the CLI checks the clients
    /// again as root right before the rules go, against what was confirmed here.
    private func turnOff(confirmed: [String], endHeld: Bool) {
        do {
            try FileManager.default.createDirectory(atPath: Paths.draftDir, withIntermediateDirectories: true)
            try (confirmed.map { $0 + "\n" }.joined()).write(toFile: Paths.offAck, atomically: true, encoding: .utf8)
        } catch {
            message = L("Could not save the confirmation (\(error.localizedDescription)). Turn off in Terminal: tunlock off",
                        "Не удалось сохранить подтверждение (\(error.localizedDescription)). Выключите в терминале: tunlock off")
            return
        }
        switchMode(false, endHeld: endHeld)
    }

    private func switchMode(_ protected: Bool, endHeld: Bool = false) {
        let args = protected ? ["on"] : (endHeld ? ["off", "--end-held"] : ["off"])
        if protected {
            busy = TunConfig.loadInstalled()?.builtinTun == true
                ? L("Turning on: firewall, then the built-in sing-box…", "Включаю: сначала файрвол, затем встроенный sing-box…")
                : L("Turning on: firewall, then SSH and the TUN app…", "Включаю: сначала файрвол, потом SSH и TUN-приложение…")
        } else if endHeld {
            busy = L("Ending protected sessions and turning off…", "Завершаю закреплённые сессии и выключаю…")
        } else {
            busy = L("Turning off…", "Выключаю…")
        }
        message = nil
        Task {
            let r = await runCLIAsRoot(args)
            busy = nil
            if !protected {
                // Normally used up by the CLI; a cancelled prompt leaves it.
                try? FileManager.default.removeItem(atPath: Paths.offAck)
                if !r.ok, r.output.contains("after the confirmation") || r.output.contains("could not check AI clients again") || r.output.contains("held_runs") {
                    // Something started while the password prompt waited: ask again.
                    refresh()
                    await askOff()
                    refresh()
                    return
                }
            }
            if !r.ok && !r.cancelled {
                // The CLI ends with the reason; the panel shows the details already.
                message = r.output.split(separator: "\n").last { $0.hasPrefix("tunlock:") }.map(String.init)
                    ?? r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            directCheckedAt = .distantPast
            freshnessTracker.reset()
            refresh()
        }
    }

    func runLeakTest() {
        busy = L("Testing for leaks…", "Проверяю утечки…")
        Task {
            let r = await runCLIAsRoot("test")
            busy = nil
            if r.cancelled { return }
            testOutput = r.output
            Windows.shared.showLeakTest()
        }
    }

    /// The service is installed but launchd has not loaded it (a reboot that
    /// lost it, an interrupted install): start it instead of sending the
    /// user to Save and apply. `tunlock start` never reloads a running guard.
    /// Tried once per launch; a cancelled password prompt leaves "not running".
    private func startService() {
        startAttempted = true
        startServiceNow()
    }

    /// Start service in the menu: the same start, on the user's request.
    func startServiceNow() {
        guard busy == nil else { return }
        startingService = true
        busy = L("Starting the background service…", "Запускаю фоновую службу…")
        // A backend older than the app (right after an app update) has no
        // `start`: load its guard job directly, as `start` would.
        let legacy = needsUpdate
        Task {
            await startSSHKeeper()
            let r = legacy
                ? await runAsAdmin("/bin/launchctl print system/tunlock.guard >/dev/null 2>&1"
                                   + " || /bin/launchctl bootstrap system /Library/LaunchDaemons/tunlock.guard.plist")
                : await runCLIAsRoot("start")
            busy = nil
            startingService = false
            if !r.ok && !r.cancelled {
                message = r.output.split(separator: "\n").last { $0.hasPrefix("tunlock:") }.map(String.init)
                    ?? r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            freshnessTracker.reset()
            serviceLiveness = .unknown
            livenessCheckedAt = .distantPast
            refresh()
        }
    }

    /// Whether macOS has switched Tunlock's background items off in System
    /// Settings > General > Login Items & Extensions. They are listed there
    /// as "bash", the program the launchd jobs run.
    nonisolated static func launchdJobsDisallowed() -> Bool {
        ["/Library/LaunchDaemons/tunlock.guard.plist", "/Library/LaunchDaemons/tunlock.tun.plist"].contains { path in
            FileManager.default.fileExists(atPath: path)
                && SMAppService.statusForLegacyPlist(at: URL(fileURLWithPath: path)) == .requiresApproval
        }
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    /// The SSH keeper is the user's own LaunchAgent: no password needed.
    private func startSSHKeeper() async {
        let agent = NSHomeDirectory() + "/Library/LaunchAgents/tunlock.ssh.plist"
        guard FileManager.default.fileExists(atPath: agent) else { return }
        let domain = "gui/\(getuid())"
        if await run("/bin/launchctl", ["print", domain + "/tunlock.ssh"]).ok { return }
        _ = await run("/bin/launchctl", ["bootstrap", domain, agent])
    }

    /// Writes the config as root and (re)installs the bundled backend.
    /// With verify, the installer turns protection on and keeps the config only
    /// once its exit is verified, else restores the last verified one (#22).
    func apply(_ config: TunConfig, passwordless: Bool,
               confirmOff: Bool = FileManager.default.fileExists(atPath: Paths.confirmOff),
               verify: Bool = false,
               endHeld: Bool = false,
               outbound: OutboundInstallPlan = .none) async -> ApplyReport? {
        // The menu shows it, and the verdict changes it causes raise no notifications.
        if verify {
            busy = L("Applying settings…", "Применяю настройки…")
            applyStartedAt = Date().timeIntervalSince1970
        }
        let report = await install(config, passwordless: passwordless, confirmOff: confirmOff, verify: verify, endHeld: endHeld, outbound: outbound)
        if verify {
            busy = nil
            applyStartedAt = .infinity
            applyProgress = [:]
            // The window may be closed or behind: the result must still reach the user.
            if !NSApp.isActive {
                Notifier.post(report?.title ?? L("Settings applied", "Настройки применены"),
                              report?.now ?? L("Protected: exit ", "Защищено: выход ") + exitText())
            }
        }
        return report
    }

    /// The exit as the guard last verified it: "IP flag country".
    func exitText(_ s: [String: String]? = nil) -> String {
        let s = s ?? state, cc = s["egress_country"] ?? ""
        return [s["egress_ip"] ?? "", cc.isEmpty ? "" : "\(flagEmoji(cc)) \(countryName(cc))"].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func install(_ config: TunConfig, passwordless: Bool, confirmOff: Bool, verify: Bool,
                         endHeld: Bool = false,
                         outbound: OutboundInstallPlan = .none) async -> ApplyReport? {
        let hadConfig = TunConfig.loadInstalled() != nil
        if let error = await config.validate() {
            return applyFailureReport(output: error, saved: false, hadConfig: hadConfig, protection: "")
        }
        let tmp = NSTemporaryDirectory() + "tunlock-\(UUID().uuidString).conf"
        do { try config.render().write(toFile: tmp, atomically: true, encoding: .utf8) } catch { return ApplyReport(title: error.localizedDescription) }
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        var outboundDir: String?
        defer { if let dir = outboundDir { try? FileManager.default.removeItem(atPath: dir) } }
        var cmd = "/bin/bash \(shellQuote(Paths.bundled + "/install.sh")) --user \(shellQuote(NSUserName())) --config \(shellQuote(tmp))"
        switch outbound {
        case .none:
            break
        case .writeJSON(let data):
            let dir = NSTemporaryDirectory() + "tunlock-ob-\(UUID().uuidString)"
            let file = dir + "/outbound.json"
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                outboundDir = dir
                guard FileManager.default.createFile(atPath: file, contents: data, attributes: [.posixPermissions: 0o600]) else {
                    return ApplyReport(title: L("Could not write the temporary proxy file.", "Не удалось записать временный файл прокси."))
                }
            } catch {
                return ApplyReport(title: error.localizedDescription)
            }
            cmd += " --outbound \(shellQuote(file))"
        case .updateNonSecret(let kind, let tls, let serverName):
            cmd += " --update-outbound --outbound-type \(shellQuote(kind.rawValue)) --outbound-tls \(tls ? "1" : "0")"
            if !serverName.isEmpty { cmd += " --outbound-sni \(shellQuote(serverName))" }
        }
        if passwordless { cmd += " --sudoers" }
        if confirmOff { cmd += " --confirm-off" }
        if verify { cmd += " --verify" }
        if endHeld { cmd += " --end-held" }
        let started = Date().timeIntervalSince1970
        let r = await runAsAdmin(cmd)
        freshnessTracker.reset()
        serviceLiveness = .unknown
        livenessCheckedAt = .distantPast
        refresh()
        if r.cancelled { return ApplyReport(title: L("Cancelled: nothing changed.", "Отменено: ничего не изменилось.")) }
        if r.ok {
            serviceUpdateError = nil
            postUpdateCheckKey = ""
            return nil
        }
        // The guard may have just restarted: report its state only once it has
        // written one after the install, never the old one.
        let fresh = { (TimeInterval(self.state["updated"] ?? "") ?? 0) >= started }
        for _ in 0..<10 where installed && !fresh() {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            refresh()
        }
        let v = !installed || fresh() ? verdict : .notRunning
        let now = v == .protected ? L("Protected now: exit ", "Сейчас защищено: выход ") + exitText()
            : L("Protection now: ", "Защита сейчас: ") + v.title + ". " + v.explanation
        return applyFailureReport(output: r.output, saved: TunConfig.loadInstalled() == config, hadConfig: hadConfig,
                                  protection: now, reasonText: { self.closeReason($0, $1) })
    }

    /// An agent proposed a config. The settings window opens (or comes to the
    /// front) and offers it; an open form is never rebuilt under the user's edits.
    /// Never during init: the window reads StatusModel.shared, which would recurse.
    private func watchDraft() {
        let content = try? String(contentsOfFile: Paths.draft, encoding: .utf8)
        guard content != draftID else { return }
        draftID = content
        guard initialized, content != nil else { return }
        DispatchQueue.main.async { Windows.shared.showSettings() }
    }

    private func trackVerdict() {
        let v = verdict
        if v != pendingVerdict {
            pendingVerdict = v
            pendingSince = Date()
            return
        }
        guard v != shownVerdict, Date().timeIntervalSince(pendingSince) >= 4 else { return }
        defer { shownVerdict = v }
        guard let from = shownVerdict, busy == nil, !isAutoUpdating else { return }  // not at launch, not for our own switching or auto-update
        let s = state
        let exit = [s["egress_ip"] ?? "", s["egress_country"].map { "\(flagEmoji($0)) \(countryName($0))" } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
        switch v {
        case .protected where from != .direct && from != .notSetUp && from != .delayed && from != .starting:
            Notifier.post(L("Protected again", "Снова защищено"), L("Exit ", "Выход ") + exit)
        case .blocked where from == .protected:
            Notifier.post(L("Internet closed", "Интернет закрыт"), closeReason())
        case .unprotected:
            Notifier.post(L("Protection is not in force", "Защита не действует"),
                          s["pf_conflict"].flatMap { $0.isEmpty ? nil : $0 } ?? s["error"] ?? "")
        case .notRunning where from == .protected || from == .blocked || from == .delayed:
            Notifier.post(L("Tunlock service not responding", "Служба Tunlock не отвечает"),
                          L("Open Tunlock to see what happened.", "Откройте Tunlock, чтобы посмотреть, что случилось."))
        default:
            break
        }
    }

    /// The guard's reason code (see guard_reason in bin/tunlock): "stale"
    /// when its state is old, "unknown" when a guard writes none.
    var reason: String {
        if !installed || freshness != .fresh { return "stale" }
        return state["reason"].flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
    }

    /// Why the internet is closed or unprotected, and what to do, in one line.
    /// A failed apply passes the reason and values the guard saw for those settings.
    /// shortcut: no_tun and exit_no_answer read the TUN engine from the installed
    /// config, after a rollback the previous one; add it to the outcome line if that misleads.
    func closeReason(_ code: String? = nil, _ values: [String: String]? = nil) -> String {
        let s = values ?? state
        switch code ?? reason {
        case "sleep": return L("The Mac is going to sleep. The exit is checked again after wake.",
                               "Mac засыпает. После пробуждения выход проверится заново.")
        case "tun_ambiguous": return tunConflictMessage()
        case "no_tun":
            if TunConfig.loadInstalled()?.builtinTun == true {
                if s["upstream"] == "ssh", s["ssh"] != "up" {
                    return L("Waiting for SSH. Tunlock starts sing-box when SSH connects.",
                             "Жду SSH. Tunlock запустит sing-box, когда SSH подключится.")
                }
                return L("Waiting for the built-in sing-box interface.", "Жду интерфейс встроенного sing-box.")
            }
            return L("No TUN interface. Turn on your TUN app in TUN mode.",
                     "Нет TUN-интерфейса. Включите TUN-приложение в режиме TUN.")
        case "entry_down":
            return L("The TCP port of \(s["entry"] ?? "the entry") does not answer. Check the proxy or server.",
                     "TCP-порт \(s["entry"] ?? "входа") недоступен. Проверьте прокси или сервер.")
        case "ssh_down": return L("SSH dropped. Waiting for it to reconnect.", "SSH отвалился. Жду переподключения.")
        case "exit_mismatch":
            return L("The detected exit (\(exitText(s))) does not match the expected IP or country.",
                     "Фактический выход (\(exitText(s))) не соответствует ожидаемому IP или стране.")
        case "proxy_auth":
            return L("The proxy rejected the login or password.", "Прокси отклонил логин или пароль.")
        case "exit_no_answer":
            if TunConfig.loadInstalled()?.builtinTun == true {
                return L("No response through sing-box. Tunlock will check the exit again.",
                         "Нет ответа через sing-box. Tunlock проверит выход ещё раз.")
            }
            return L("The exit check through the tunnel got no answer. Check the TUN app's connection.",
                     "Проверка выхода через туннель не получила ответа. Проверьте подключение TUN-приложения.")
        case "exit_pending": return L("Checking the exit through the tunnel…", "Проверяю выход через туннель…")
        case "pf_conflict": return L("Other firewall rules decide before Tunlock.", "Раньше Tunlock решают другие правила файрвола.")
        case "pf_error": return L("Firewall problem, see below. Run tunlock doctor.", "Сбой файрвола, подробности ниже. Запустите tunlock doctor.")
        case "pf_disabled": return L("The firewall is off. Tunlock keeps trying to turn it on.", "Файрвол выключен. Tunlock пытается его включить.")
        case "pf_unreachable": return L("The system firewall does not reach Tunlock's rules. Run tunlock doctor.",
                                        "Системный файрвол не доходит до правил Tunlock. Запустите tunlock doctor.")
        case "pf_no_rules": return L("Tunlock's rules are not loaded. Run tunlock doctor.", "Правила Tunlock не загружены. Запустите tunlock doctor.")
        case "held_runs": return L("Protected sessions from an earlier configuration are still running.", "Активны закреплённые сессии от предыдущей конфигурации.")
        case "stale": return freshness == .delayed ? Verdict.delayed.explanation : Verdict.notRunning.explanation
        default: return L("The reason is unknown. Run tunlock status in Terminal.",
                          "Причина неизвестна. Запустите tunlock status в Терминале.")
        }
    }

    /// The last probe answered, but not with our exit.
    var exitIsForeign: Bool {
        let s = state
        if let check = s["egress_check"] { return check == "mismatch" && !(s["egress_ip"] ?? "").isEmpty }
        // A guard without egress_check: compare what the state holds.
        guard s["egress_ok"] != "1", let ip = s["egress_ip"], !ip.isEmpty else { return false }
        let expected = s["expected"] ?? "", cc = s["expected_country"] ?? ""
        return (expected != "any" && ip != expected) || (!cc.isEmpty && s["egress_country"] != cc)
    }

    /// Pin exactly the exit the user confirmed (not whatever the state says by
    /// the time they click). The current mode is kept: IP, country or both.
    func pinExit(ip: String, country cc: String) {
        guard var config = TunConfig.loadInstalled(), !ip.isEmpty else { return }
        if config.exitMode != .ip, cc.count != 2 {
            message = L("The exit's country is unknown: check again before pinning.",
                        "Страна выхода не определилась: проверьте ещё раз, прежде чем закреплять.")
            return
        }
        switch config.exitMode {
        case .ip: config.expectedEgress = ip
        case .country: config.expectedCountry = cc
        case .both: config.expectedEgress = ip; config.expectedCountry = cc
        }
        busy = L("Pinning the new exit…", "Закрепляю новый выход…")
        Task {
            let error = await apply(config, passwordless: FileManager.default.fileExists(atPath: Paths.sudoers))?.text
            busy = nil
            message = error
            refresh()
        }
    }

    func uninstall() {
        busy = L("Removing…", "Удаляю…")
        Task {
            let r = await runAsAdmin("/bin/bash " + shellQuote(Paths.bundled + "/uninstall.sh") + " --purge --user " + shellQuote(NSUserName()))
            busy = nil
            if !r.ok && !r.cancelled { message = r.output }
            refresh()
        }
    }
}

/// Product names for the panel, without duplicates.
func aiDisplayNames(_ processes: [String]) -> [String] {
    var names: [String] = []
    for name in processes.map(aiAppName) where !names.contains(name) { names.append(name) }
    return names
}

/// The CLI reports process names; the panel shows product names.
func aiAppName(_ process: String) -> String {
    switch process {
    case "claude": return "Claude Code"
    case "Claude": return "Claude"
    case "codex": return "Codex"
    case "agy": return "Antigravity CLI"
    case "gemini": return "Gemini CLI"
    case "antigravity-app": return "Antigravity App"
    default: return process
    }
}
