import AppKit
import Foundation

enum ProtectedDesktopClient: String {
    case chatGPT, antigravity

    static let checkArgument = "--check-desktop-client"
    private static let alreadyRunning = "desktop_client_already_running"

    var name: String {
        switch self {
        case .chatGPT: return "ChatGPT"
        case .antigravity: return "Antigravity App"
        }
    }

    private var bundleIDs: [String] {
        switch self {
        case .chatGPT: return ["com.openai.chat", "com.openai.codex"]
        case .antigravity: return ["com.google.antigravity"]
        }
    }

    private var appName: String {
        switch self {
        case .chatGPT: return "ChatGPT.app"
        case .antigravity: return "Antigravity.app"
        }
    }

    func supports(_ url: URL) -> Bool {
        guard let bundle = Bundle(url: url),
              let id = bundle.bundleIdentifier, bundleIDs.contains(id),
              let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return false }
        switch self {
        case .chatGPT:
            return executable.lastPathComponent == "ChatGPT"
        case .antigravity:
            // Versions before 2.0 used this bundle ID for the original IDE.
            let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            guard let major = Int(version?.split(separator: ".").first ?? "") else { return false }
            return major >= 2
        }
    }

    func installedApp() -> URL? {
        let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIDs[0])
        let systemApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        return [registered, systemApps.appendingPathComponent(appName), userApps.appendingPathComponent(appName)]
            .compactMap { $0 }.first(where: supports)
    }

    func runningApps() -> [NSRunningApplication] {
        bundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .filter { app in
                !app.isTerminated && (self == .antigravity || app.executableURL?.lastPathComponent == "ChatGPT")
            }
    }

    // Invoked by tunlock run after the second exit check, before opening the app.
    static func check(_ arguments: ArraySlice<String>) -> Never {
        guard arguments.count == 2, let name = arguments.first, let path = arguments.last,
              let client = Self(rawValue: name) else { exit(2) }
        guard client.supports(URL(fileURLWithPath: path)) else {
            fputs(client.missingApp + "\n", stderr)
            exit(125)
        }
        guard client.runningApps().isEmpty else {
            fputs(alreadyRunning + "\n", stderr)
            exit(125)
        }

        exit(0)
    }

    var missingApp: String {
        L("A supported \(name) application could not be found.",
          "Поддерживаемое приложение \(name) не найдено.")
    }

    func launchError(_ output: String) -> String {
        if output.contains("region_changed:") {
            return L("The verified exit or regional settings changed. Open \(name) through Tunlock again to review them.",
                     "Подтверждённый выход или региональные настройки изменились. Запустите \(name) через Tunlock ещё раз, чтобы проверить их.")
        }
        if output.trimmingCharacters(in: .whitespacesAndNewlines) == Self.alreadyRunning {
            return L("\(name) opened during the check. Try again to confirm a restart.",
                     "\(name) открылся во время проверки. Повторите действие, чтобы подтвердить перезапуск.")
        }
        return output
    }
}

extension StatusModel {
    func openDesktopClient(_ client: ProtectedDesktopClient) {
        guard busy == nil, offPrompt == nil else { return }
        message = nil
        let name = client.name
        busy = L("Checking the exit for \(name)…", "Проверяю выход для \(name)…")
        Task {
            defer { busy = nil }
            await launchDesktopClient(client)
        }
    }

    private func launchDesktopClient(_ client: ProtectedDesktopClient) async {
        let name = client.name
        guard let app = client.installedApp(), let launcher = Bundle.main.executableURL else {
            desktopLaunchError(client, client.missingApp)
            return
        }

        let preview = await run(Paths.cli, ["run", "--preview-region"])
        let updateBackend = L("Update the Tunlock backend in Settings and try again.",
                              "Обновите backend Tunlock в настройках и повторите попытку.")
        guard preview.ok else {
            desktopLaunchError(client, preview.status == 2 && preview.output.contains("usage: tunlock run")
                         ? updateBackend : preview.output)
            return
        }
        let values = parseRegionPreview(preview.output)
        guard let fingerprint = values["region"], fingerprint.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let profile = values["profile"], let ip = values["ip"], !ip.isEmpty,
              let lang = values["lang"], let lc = values["lc_all"], let localeSource = values["locale_source"],
              let zone = values["timezone"], let zoneSource = values["timezone_source"] else {
            desktopLaunchError(client, updateBackend)
            return
        }

        let running = client.runningApps()
        if client == .antigravity, running.contains(where: { app in
            app.bundleURL.map(client.supports) != true
        }) {
            desktopLaunchError(client, L("An older Antigravity app is using the same bundle ID. Quit it and try again.",
                                         "Открыта другая версия Antigravity с тем же идентификатором. Закройте её и повторите попытку."))
            return
        }
        let code = values["country"] ?? ""
        let country = code.isEmpty ? L("Unknown", "Неизвестно") : countryName(code)
        let alert = NSAlert()
        alert.messageText = running.isEmpty
            ? L("Open \(name) through Tunlock?", "Открыть \(name) через Tunlock?")
            : L("Restart \(name) through Tunlock?", "Перезапустить \(name) через Tunlock?")
        var details = [
            L("Profile: \(profile)", "Профиль: \(profile)"),
            L("Verified exit: \(country) · \(ip)", "Подтверждённый выход: \(country) · \(ip)"),
            "LANG=\(lang), LC_ALL=\(lc) (\(localeSource))",
            "TZ=\(zone) (\(zoneSource))",
        ]
        if client == .chatGPT {
            details.append(L("ChatGPT uses the time zone. In the tested build, changing LANG and LC_ALL leaves the interface language the same.",
                             "ChatGPT учитывает часовой пояс. В проверенной сборке LANG и LC_ALL не меняют язык интерфейса."))
        }
        alert.informativeText = details.joined(separator: "\n")
        alert.addButton(withTitle: running.isEmpty ? L("Open", "Открыть") : L("Restart", "Перезапустить"))
        alert.addButton(withTitle: L("Cancel", "Отмена")).keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        for app in running where !app.isTerminated {
            _ = app.terminate()
        }
        let deadline = Date().addingTimeInterval(15)
        while running.contains(where: { !$0.isTerminated }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard running.allSatisfy(\.isTerminated) else {
            desktopLaunchError(client, L("\(name) did not quit. No new instance was started.",
                                         "\(name) не завершился. Новый экземпляр не запущен."))
            return
        }

        // Launch Services needs explicit environment entries. Check again for an
        // independently opened instance after tunlock run verifies the exit.
        let launch = #"""
        "$1" "$2" "$3" "$4" || exit $?
        args=()
        [[ ! ${LANG+x} ]] || args+=(--env "LANG=$LANG")
        [[ ! ${LC_ALL+x} ]] || args+=(--env "LC_ALL=$LC_ALL")
        [[ ! ${TZ+x} ]] || args+=(--env "TZ=$TZ")
        exec /usr/bin/open -n "${args[@]}" -a "$4"
        """#
        let result = await run(Paths.cli, ["run", "--quiet", "--expect-region", fingerprint,
                                           "--", "/bin/bash", "-c", launch, "tunlock-open",
                                           launcher.path, ProtectedDesktopClient.checkArgument,
                                           client.rawValue, app.path])
        if !result.ok { desktopLaunchError(client, client.launchError(result.output)) }
    }

    private func desktopLaunchError(_ client: ProtectedDesktopClient, _ details: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("\(client.name) could not be opened", "Не удалось открыть \(client.name)")
        alert.informativeText = details.trimmingCharacters(in: .whitespacesAndNewlines)
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
