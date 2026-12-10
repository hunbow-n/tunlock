import Foundation

struct TerminalIntegration {
    enum Client: String, CaseIterable {
        case codex, claude, agy, gemini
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
    let needsUpdate: Bool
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
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == CocoaError.fileNoSuchFile.rawValue || error.code == CocoaError.fileReadNoSuchFile.rawValue) {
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
            needsUpdate = false
            block = nil
            return
        }
        guard starts.count == 1, ends.count == 1, let first = starts.first,
              let last = ends.first, first < last else { throw EditError.invalidBlock }
        let body = lines[(first + 1)..<last].joined(separator: "\n")
        let current = Set(Client.allCases.filter { body.contains(Self.script([$0])) })
        let legacy = current.isEmpty
        let selection = legacy ? Set(Client.allCases.filter { body.contains(Self.script([$0], legacy: true)) }) : current
        guard !selection.isEmpty, Self.script(selection, legacy: legacy) == body else {
            throw EditError.invalidBlock
        }
        clients = selection
        needsUpdate = legacy
        block = first...last
    }

    func save(_ selection: Set<Client>) throws {
        let current = try Self(directory: file.deletingLastPathComponent().path)
        guard current.target == target, current.source.utf8.elementsEqual(source.utf8) else {
            throw EditError.changed
        }
        guard selection != clients || needsUpdate else { return }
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

    private static func script(_ selection: Set<Client>, legacy: Bool = false) -> String {
        Client.allCases.filter { selection.contains($0) }.map { client in
            let name = client.rawValue
            let functionBlock = """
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
            if legacy { return functionBlock }
            return #"""
            if () {
                local name=$1 word executable
                (( ${+aliases[$name]} && ! ${+galiases[$name]} && ! ${+functions[$name]} )) || return 1
                local definition=${aliases[$name]} MATCH MBEGIN MEND
                [[ $definition != *$'\n'* && $definition != *[[:space:]] ]] || return 1
                local literal='^([[:alnum:]_./=:@,+%-]|'"'[^']*'"'|"[^"$`\\]*"|\\.)+$'
                local assignment='^[A-Za-z_][A-Za-z0-9_]*='
                local -a words launch match mbegin mend
                words=( "${(@z)definition}" )
                for word in "${words[@]}"; do
                    [[ $word =~ $literal ]] || return 1
                done
                if [[ ${words[1]-} == env || ${words[1]-} == /usr/bin/env ]]; then shift words; fi
                launch=( '\#(Paths.cli)' run )
                while [[ ${words[1]-} =~ $assignment ]]; do
                    launch+=( --launch-env "${(Q)words[1]}" )
                    shift words
                done
                (( $#words )) || return 1
                executable=${(Q)words[1]}
                [[ -n $executable && $executable != -* ]] || return 1
                if [[ $executable != "$name" && $executable != */* ]]; then
                    [[ $(builtin whence -w -- "$executable") == "$executable: command" ]] || return 1
                fi
                launch+=( -- "${(@Q)words}" )
                builtin alias -- "$name=${(j: :)${(@qq)launch}}"
            } '\#(name)'; then
                :
            else
            \#(functionBlock)
            fi
            """#
        }.joined(separator: "\n")
    }
}
