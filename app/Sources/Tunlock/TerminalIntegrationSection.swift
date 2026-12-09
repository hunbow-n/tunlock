import SwiftUI

struct TerminalIntegrationSection: View {
    @AppStorage("terminalZshDirectory") private var directory = TerminalIntegration.defaultDirectory
    @State private var setup: TerminalIntegration?
    @State private var selection: Set<TerminalIntegration.Client> = []
    @State private var confirming = false
    @State private var configured = false
    @State private var error: String?

    private var removing: Bool { selection.isEmpty }
    private var action: String {
        if removing { return L("Disable terminal integration", "Отключить интеграцию с терминалом") }
        if setup?.needsUpdate == true { return L("Update terminal integration", "Обновить интеграцию с терминалом") }
        return L("Set up terminal launch checks", "Настроить проверку запуска в терминале")
    }

    var body: some View {
        Section {
            LabeledContent(L("Startup file", "Файл запуска"),
                           value: URL(fileURLWithPath: directory).appendingPathComponent(".zshrc").path)
            if let setup, setup.target.path != setup.file.path {
                LabeledContent(L("Linked file", "Файл по ссылке"), value: setup.target.path)
            }
            Button(L("Choose zsh startup folder…", "Выбрать папку запуска zsh…"), action: chooseDirectory)
                .disabled(setup?.clients.isEmpty == false)
            ForEach(TerminalIntegration.Client.allCases, id: \.self) { client in
                Toggle(client.rawValue, isOn: Binding(
                    get: { selection.contains(client) },
                    set: { on in
                        if on { selection.insert(client) } else { selection.remove(client) }
                    }
                )).disabled(setup == nil)
            }
            Button(action) { confirming = true }
                .disabled(setup == nil || (selection == setup?.clients && setup?.needsUpdate != true))
            if let error {
                Text(error).foregroundStyle(.red)
            } else if configured {
                Text(L("Changes saved. Open a new terminal to use them.",
                       "Изменения сохранены. Откройте новый терминал."))
            }
        } header: {
            Text(L("Terminal", "Терминал"))
        } footer: {
            Text(L("Applies to new interactive zsh shells. If you set ZDOTDIR in zsh, choose that folder. Tunlock wraps simple aliases and preserves their arguments and environment. The terminal reports aliases and functions it cannot wrap. For scripts and other launch methods, use tunlock run -- command.",
                   "Действует в новых интерактивных оболочках zsh. Если ZDOTDIR задан в zsh, выберите эту папку. Tunlock оборачивает простые алиасы с сохранением аргументов и переменных окружения. О неподдерживаемых алиасах и функциях сообщает в терминале. Для скриптов и других способов запуска используйте tunlock run -- команда."))
        }
        .onAppear(perform: reload)
        .alert(action, isPresented: $confirming) {
            Button(L("Cancel", "Отмена"), role: .cancel) {}
            Button(L("Confirm", "Подтвердить"), action: apply)
        } message: {
            if let setup {
                let commands = removing ? setup.clients : selection
                let names = TerminalIntegration.Client.allCases.filter { commands.contains($0) }.map(\.rawValue)
                Text(([setup.target.path] + names).joined(separator: "\n"))
            }
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            directory = url.path
            configured = false
            reload()
        }
    }

    private func reload() {
        do {
            let integration = try TerminalIntegration(directory: directory)
            setup = integration
            selection = integration.clients
            error = nil
        } catch {
            setup = nil
            selection = []
            self.error = error.localizedDescription
        }
    }

    private func apply() {
        do {
            try setup?.save(selection)
            reload()
            configured = error == nil
        } catch {
            reload()
            self.error = error.localizedDescription
        }
    }
}
