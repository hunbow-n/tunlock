import Foundation

struct TerminalIntegration {
    enum Client: String, CaseIterable {
        case codex, claude
    }

    enum EditError: LocalizedError {
        case invalidFile, invalidBlock, changed

        var errorDescription: String? {
            switch self {
            case .invalidFile:
                return L("The zsh startup file must be a regular UTF-8 file.",
                         "Файл запуска zsh должен быть обычным файлом в UTF-8.")
            case .invalidBlock:
                return L("The Tunlock block is incomplete, duplicated or has been edited. Review it in the startup file.",
                         "Блок Tunlock неполный, дублируется или был изменён. Проверьте его в файле запуска.")
            case .changed:
                return L("The startup file changed. Review the settings and confirm again.",
                         "Файл запуска изменился. Проверьте настройки и подтвердите их ещё раз.")
            }
        }
    }

    private static let start = "# >>> Tunlock zsh >>>"
    private static let joinedStart = "# >>> Tunlock zsh (added newline) >>>"
    private static let end = "# <<< Tunlock zsh <<<"

    static var defaultDirectory: String {
        if let directory = ProcessInfo.processInfo.environment["ZDOTDIR"], directory.hasPrefix("/") {
            return directory
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    let file: URL
    let target: URL
    let clients: Set<Client>
    private let source: String
    private let lines: [String]
    private let block: ClosedRange<Int>?

    init(directory: String) throws {
        file = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(".zshrc")
        target = file.resolvingSymlinksInPath()
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw EditError.invalidFile }
            data = try Data(contentsOf: target)
        } catch CocoaError.fileNoSuchFile {
            data = Data()
        } catch CocoaError.fileReadNoSuchFile {
            data = Data()
        }
        source = String(decoding: data, as: UTF8.self)
        guard source.utf8.elementsEqual(data) else { throw EditError.invalidFile }
        let lines = source.components(separatedBy: "\n")
        self.lines = lines
        let starts = lines.indices.filter { lines[$0] == Self.start || lines[$0] == Self.joinedStart }
        let ends = lines.indices.filter { lines[$0] == Self.end }
        if starts.isEmpty, ends.isEmpty {
            clients = []
            block = nil
            return
        }
        guard starts.count == 1, ends.count == 1, let first = starts.first,
              let last = ends.first, first < last else { throw EditError.invalidBlock }
        let body = lines[(first + 1)..<last].joined(separator: "\n")
        let choices: [Set<Client>] = [[.codex], [.claude], [.codex, .claude]]
        guard let selection = choices.first(where: { Self.script($0) == body }) else {
            throw EditError.invalidBlock
        }
        clients = selection
        block = first...last
    }

    func save(_ selection: Set<Client>) throws {
        let current = try Self(directory: file.deletingLastPathComponent().path)
        guard current.target == target, current.source.utf8.elementsEqual(source.utf8) else {
            throw EditError.changed
        }
        guard selection != clients else { return }
        var updated = lines
        if let block {
            if selection.isEmpty {
                updated.removeSubrange(block)
                if lines[block.lowerBound] == Self.joinedStart, updated.last == "",
                   block.upperBound == lines.count - 2 {
                    updated.removeLast()
                }
            } else {
                updated.replaceSubrange(block, with: [
                    lines[block.lowerBound], Self.script(selection), Self.end
                ])
            }
        } else {
            let marker = source.isEmpty || source.utf8.last == 10 ? Self.start : Self.joinedStart
            if updated.last == "" { updated.removeLast() }
            updated += [marker, Self.script(selection), Self.end, ""]
        }
        try Data(updated.joined(separator: "\n").utf8).write(to: target, options: .atomic)
    }

    private static func script(_ selection: Set<Client>) -> String {
        Client.allCases.filter { selection.contains($0) }.map { client in
            let name = client.rawValue
            return """
            if (( ${+aliases[\(name)]} || ${+galiases[\(name)]} || ${+functions[\(name)]} )); then
                builtin print -ru2 -- 'Tunlock: \(name): existing zsh alias or function kept'
            else
                function '\(name)' {
                    builtin set -- "$(builtin whence -p -- '\(name)')" "$@"
                    if [[ -z "$1" ]]; then
                        builtin print -ru2 -- 'Tunlock: \(name): executable not found in PATH'
                        return 127
                    fi
                    '\(Paths.cli)' run -- "$@"
                }
            fi
            """
        }.joined(separator: "\n")
    }
}
