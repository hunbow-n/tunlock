import AppKit
import Foundation

extension StatusModel {
    func openChatGPT() {
        guard busy == nil, offPrompt == nil else { return }
        message = nil
        busy = L("Checking the exit for ChatGPT…", "Проверяю выход для ChatGPT…")
        Task {
            defer { busy = nil }
            await launchChatGPT()
        }
    }

    private func launchChatGPT() async {
        let workspace = NSWorkspace.shared
        let candidates = [
            workspace.urlForApplication(withBundleIdentifier: "com.openai.chat"),
            URL(fileURLWithPath: "/Applications/ChatGPT.app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/ChatGPT.app"),
        ]
        guard let app = candidates.compactMap({ $0 }).first(where: { url in
            guard let bundle = Bundle(url: url),
                  let id = bundle.bundleIdentifier,
                  let executable = bundle.executableURL else { return false }
            return ["com.openai.chat", "com.openai.codex"].contains(id)
                && executable.lastPathComponent == "ChatGPT"
                && FileManager.default.isExecutableFile(atPath: executable.path)
        }) else {
            chatGPTError(L("A supported ChatGPT application could not be found.",
                           "Поддерживаемое приложение ChatGPT не найдено."))
            return
        }

        let preview = await run(Paths.cli, ["run", "--preview-region"])
        let updateBackend = L("Update the Tunlock backend in Settings and try again.",
                              "Обновите backend Tunlock в настройках и повторите попытку.")
        guard preview.ok else {
            chatGPTError(preview.status == 2 && preview.output.contains("usage: tunlock run")
                         ? updateBackend : preview.output)
            return
        }
        var values: [String: String] = [:]
        for line in preview.output.split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            values[String(line[..<separator])] = String(line[line.index(after: separator)...])
        }
        guard let fingerprint = values["region"], fingerprint.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let profile = values["profile"], let ip = values["ip"], !ip.isEmpty,
              let lang = values["lang"], let lc = values["lc_all"], let localeSource = values["locale_source"],
              let zone = values["timezone"], let zoneSource = values["timezone_source"] else {
            chatGPTError(updateBackend)
            return
        }

        let running = workspace.runningApplications.filter {
            $0.executableURL?.lastPathComponent == "ChatGPT"
                && ["com.openai.chat", "com.openai.codex"].contains($0.bundleIdentifier ?? "")
        }
        let code = values["country"] ?? ""
        let country = code.isEmpty ? L("Unknown", "Неизвестно") : countryName(code)
        let alert = NSAlert()
        alert.messageText = running.isEmpty
            ? L("Open ChatGPT through Tunlock?", "Открыть ChatGPT через Tunlock?")
            : L("Restart ChatGPT through Tunlock?", "Перезапустить ChatGPT через Tunlock?")
        let details = [
            L("Profile: \(profile)", "Профиль: \(profile)"),
            L("Verified exit: \(country) · \(ip)", "Подтверждённый выход: \(country) · \(ip)"),
            "LANG=\(lang), LC_ALL=\(lc) (\(localeSource))",
            "TZ=\(zone) (\(zoneSource))",
            L("ChatGPT uses the time zone. In the tested build, changing LANG and LC_ALL leaves the interface language the same.",
              "ChatGPT учитывает часовой пояс. В проверенной сборке LANG и LC_ALL не меняют язык интерфейса."),
        ]
        alert.informativeText = details.joined(separator: "\n")
        alert.addButton(withTitle: running.isEmpty ? L("Open", "Открыть") : L("Restart", "Перезапустить"))
        alert.addButton(withTitle: L("Cancel", "Отмена")).keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        for client in running where !client.isTerminated {
            _ = client.terminate()
        }
        let deadline = Date().addingTimeInterval(15)
        while running.contains(where: { !$0.isTerminated }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard running.allSatisfy(\.isTerminated) else {
            chatGPTError(L("ChatGPT did not quit. No new instance was started.",
                           "ChatGPT не завершился. Новый экземпляр не запущен."))
            return
        }

        // Launch Services needs explicit environment entries. Check for an
        // externally opened instance after the second Tunlock check as well.
        let launch = #"""
        /usr/bin/pgrep -x -U "$UID" ChatGPT >/dev/null
        case $? in
          0) echo chatgpt_already_running; exit 125 ;;
          1) ;;
          *) echo chatgpt_check_failed; exit 125 ;;
        esac
        args=()
        [[ ! ${LANG+x} ]] || args+=(--env "LANG=$LANG")
        [[ ! ${LC_ALL+x} ]] || args+=(--env "LC_ALL=$LC_ALL")
        [[ ! ${TZ+x} ]] || args+=(--env "TZ=$TZ")
        exec /usr/bin/open -n "${args[@]}" -a "$1"
        """#
        let result = await run(Paths.cli, ["run", "--quiet", "--expect-region", fingerprint,
                                           "--", "/bin/bash", "-c", launch, "tunlock-open", app.path])
        guard !result.ok else { return }
        if result.output.contains("region_changed:") {
            chatGPTError(L("The verified exit or regional settings changed. Open ChatGPT through Tunlock again to review them.",
                           "Подтверждённый выход или региональные настройки изменились. Запустите ChatGPT через Tunlock ещё раз, чтобы проверить их."))
        } else if result.output.contains("chatgpt_already_running") {
            chatGPTError(L("ChatGPT opened during the check. Try again to confirm a restart.",
                           "ChatGPT открылся во время проверки. Повторите действие, чтобы подтвердить перезапуск."))
        } else if result.output.contains("chatgpt_check_failed") {
            chatGPTError(L("Tunlock could not check whether ChatGPT is already open.",
                           "Tunlock не смог проверить, открыт ли ChatGPT."))
        } else {
            chatGPTError(result.output)
        }
    }

    private func chatGPTError(_ details: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("ChatGPT could not be opened", "Не удалось открыть ChatGPT")
        alert.informativeText = details.trimmingCharacters(in: .whitespacesAndNewlines)
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
