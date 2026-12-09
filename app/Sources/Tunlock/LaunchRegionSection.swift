import SwiftUI

struct LaunchRegionSection: View {
    @EnvironmentObject private var model: StatusModel
    @Binding var config: TunConfig
    var visible: Bool

    @State private var locales: [String]?
    @State private var check: Check = .idle
    @State private var retry = 0

    private enum Check {
        case idle, checking, failed(String), verified([String: String])
    }

    private enum Field: CaseIterable, Identifiable {
        case locale, timeZone

        var id: Self { self }
        var title: String {
            switch self {
            case .locale: return L("Locale", "Локаль")
            case .timeZone: return L("Time zone", "Часовой пояс")
            }
        }
        var setting: WritableKeyPath<TunConfig, LaunchRegionSetting> {
            switch self {
            case .locale: return \TunConfig.launchLocale
            case .timeZone: return \TunConfig.launchTimeZone
            }
        }
        var candidatesKey: String { self == .locale ? "country_locales" : "country_timezones" }
    }

    private var usesCountry: Bool {
        Field.allCases.contains { config[keyPath: $0.setting].mode(legacyByCountry: config.runByCountry) == .country }
    }

    private var exitID: String? {
        guard visible, usesCountry, model.verdict == .protected, model.state["egress_ok"] == "1",
              let ip = model.state["egress_ip"], !ip.isEmpty else { return nil }
        return ip + "/" + (model.state["egress_country"] ?? "")
    }

    var body: some View {
        Section {
            if usesCountry {
                LabeledContent(L("Active exit", "Активный выход")) { exitStatus }
            }
            ForEach(Field.allCases) { field in regionRow(field) }
        } header: {
            Text(L("Launch region", "Регион запуска"))
        } footer: {
            Text(L("Applies to protected launches after saving. Each launch checks the exit again.",
                   "Действует для защищённых запусков после сохранения. При каждом запуске Tunlock проверяет выход заново."))
        }
        .task {
            guard locales == nil else { return }
            let result = await run("/usr/bin/locale", ["-a"], env: ["LC_ALL": "C"])
            locales = result.ok ? Set(result.output.split(whereSeparator: \.isNewline).map(String.init)).sorted() : []
        }
        .task(id: "\(exitID ?? ""):\(retry)") { await checkExit() }
    }

    private var preview: [String: String]? {
        guard case .verified(let preview) = check, let ip = preview["ip"],
              exitID == ip + "/" + (preview["country"] ?? "") else { return nil }
        return preview
    }

    @ViewBuilder
    private var exitStatus: some View {
        if exitID == nil {
            Text(L("Protected launch requires a verified exit", "Для защищённого запуска нужен подтверждённый выход"))
                .foregroundStyle(.secondary)
        } else {
            HStack {
                if let preview {
                    let country = preview["country"] ?? ""
                    Text(country.isEmpty ? L("Country unknown", "Страна неизвестна") : countryName(country))
                } else if case .failed(let reason) = check {
                    Text(reason).foregroundStyle(.secondary)
                } else if case .checking = check {
                    ProgressView().controlSize(.small)
                    Text(L("Checking…", "Проверяю…"))
                } else {
                    Text(L("Waiting for a fresh check", "Ожидается свежая проверка"))
                }
                if !checking {
                    Button(L("Check again", "Проверить снова")) { retry += 1 }
                }
            }
        }
    }

    private var checking: Bool {
        if case .checking = check { return true }
        return false
    }

    @ViewBuilder
    private func regionRow(_ field: Field) -> some View {
        let setting = $config[dynamicMember: field.setting]
        let mode = Binding(
            get: { setting.wrappedValue.mode(legacyByCountry: config.runByCountry) },
            set: { setting.wrappedValue.modeOverride = $0.rawValue }
        )
        Picker(field.title, selection: mode) {
            ForEach(LaunchRegionMode.allCases) { Text($0.title).tag($0) }
        }
        switch mode.wrappedValue {
        case .system:
            note(L("Inherited from the launch environment.", "Наследуется из окружения запуска."))
        case .manual:
            let fixed = setting.wrappedValue.fixed
            let options = field == .locale ? locales ?? [] : Self.manualTimeZones(including: fixed)
            if options.isEmpty {
                note(L("Installed values are unavailable.", "Установленные значения недоступны."))
            } else {
                ManualRegionPicker(title: field.title, options: options, selection: setting.fixed)
            }
            if !fixed.isEmpty, (field == .timeZone || locales != nil), !options.contains(fixed) {
                note(L("The saved value is unavailable. The launch inherits its environment.",
                       "Сохранённое значение недоступно. Запуск наследует окружение."))
            }
        case .country:
            countryRow(field, setting: setting)
        }
    }

    @ViewBuilder
    private func countryRow(_ field: Field, setting: Binding<LaunchRegionSetting>) -> some View {
        if let preview, let country = preview["country"], !country.isEmpty,
           let options = preview[field.candidatesKey] {
            let candidates = Array(Set(options.split(separator: " ").map(String.init))).sorted()
            if candidates.isEmpty {
                note(L("No matching installed values. Inherits the launch environment.",
                       "Нет подходящих установленных значений. Наследуется окружение запуска."))
            } else if field == .timeZone, candidates.count == 1 {
                LabeledContent(L("Only time zone for this country", "Единственный пояс для этой страны"), value: candidates[0])
            } else {
                let selection = Binding(
                    get: {
                        let choice = setting.wrappedValue.choice(for: country)
                        return candidates.contains(choice) ? choice : ""
                    },
                    set: { setting.wrappedValue.setChoice($0, for: country) }
                )
                Picker(L("Choice for this country", "Выбор для этой страны"), selection: selection) {
                    Text(L("Inherit", "Наследовать")).tag("")
                    ForEach(candidates, id: \.self) { Text($0).tag($0) }
                }
                if selection.wrappedValue.isEmpty {
                    note(L("Inherits the launch environment until you choose a value.",
                           "До выбора значения наследуется окружение запуска."))
                }
            }
        } else if preview != nil {
            note(L("The verified exit has no country. Inherits the launch environment.",
                   "Страна подтверждённого выхода неизвестна. Наследуется окружение запуска."))
        } else {
            note(L("This value is resolved when Tunlock verifies the exit for launch.",
                   "Значение определится, когда Tunlock подтвердит выход для запуска."))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
    }

    private func checkExit() async {
        guard exitID != nil else { check = .idle; return }
        check = .checking
        let result = await run(Paths.cli, ["run", "--preview-region"])
        guard !Task.isCancelled else { return }
        let preview = parseRegionPreview(result.output)
        model.refresh()
        if !result.ok {
            check = .failed(L("Exit check failed.", "Проверка выхода не удалась."))
        } else if preview["country_locales"] == nil || preview["country_timezones"] == nil {
            check = .failed(L("Save and apply to update the Tunlock service.", "Сохраните настройки, чтобы обновить службу Tunlock."))
        } else {
            check = .verified(preview)
        }
    }

    private static let timeZones = Set(TimeZone.knownTimeZoneIdentifiers + ["UTC"]).filter(isInstalledTimeZone).sorted()

    private static func manualTimeZones(including fixed: String) -> [String] {
        if !timeZones.contains(fixed), isInstalledTimeZone(fixed) { return (timeZones + [fixed]).sorted() }
        return timeZones
    }

    private static func isInstalledTimeZone(_ name: String) -> Bool {
        guard name.range(of: #"^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$"#, options: .regularExpression) != nil,
              let file = FileHandle(forReadingAtPath: "/usr/share/zoneinfo/" + name) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: 4)) == Data("TZif".utf8)
    }
}

private struct ManualRegionPicker: View {
    var title: String
    var options: [String]
    @Binding var selection: String
    @State private var open = false
    @State private var search = ""

    var body: some View {
        LabeledContent(L("Manual value", "Ручное значение")) {
            Button(selection.isEmpty ? L("Choose…", "Выбрать…") : selection) {
                search = ""
                open = true
            }
            .accessibilityLabel(title + ": " + (selection.isEmpty ? L("Choose…", "Выбрать…") : selection))
            .popover(isPresented: $open) {
                VStack(alignment: .leading) {
                    TextField(L("Search installed values", "Поиск по установленным значениям"), text: $search)
                    List(options.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { option in
                        Button {
                            selection = option
                            open = false
                        } label: {
                            HStack {
                                Text(option)
                                Spacer()
                                if option == selection { Image(systemName: "checkmark") }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
                .frame(width: 340, height: 300)
            }
        }
    }
}
