import Foundation

func testTerminalIntegration() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("tunlock zsh \(UUID())")
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let rc = directory.appendingPathComponent(".zshrc")
    let runner = directory.appendingPathComponent("tunlock")
    let original = Data("# Keep this comment\r\nexport EXISTING=kept".utf8)
    func integration() throws -> TerminalIntegration { try TerminalIntegration(directory: directory.path) }
    func executable(_ name: String, _ script: String) throws {
        let url = directory.appendingPathComponent(name)
        try Data(("#!/bin/sh\n" + script).utf8).write(to: url)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    func shell(_ command: String, protected: Bool = true) throws -> (Int32, String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-ic", command]
        process.environment = [
            "HOME": directory.path, "ZDOTDIR": directory.path, "PATH": directory.path + ":/usr/bin:/bin",
            "LANG": "C", "TZ": "UTC", "TERM": "dumb", "client": "kept", "PROTECTED": protected ? "yes" : "no"
        ]
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    let missing = try integration()
    check("terminal: reviewing a missing startup file leaves it absent",
          missing.clients.isEmpty && !files.fileExists(atPath: rc.path))
    try missing.save([.agy, .gemini])
    let created = try integration()
    check("terminal: confirming creates the startup file with the selected clients",
          created.clients == [.agy, .gemini] && !created.needsUpdate)

    try original.write(to: rc)
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rc.path)
    try integration().save([.codex, .claude])
    let installed = try Data(contentsOf: rc)
    try integration().save([.codex, .claude])
    let repeated = try Data(contentsOf: rc)
    let mode = try files.attributesOfItem(atPath: rc.path)[.posixPermissions] as? Int
    check("terminal: repeat is idempotent and file permissions survive", installed == repeated && mode == 0o600)
    try integration().save([.claude])
    let updated = try integration()
    check("terminal: selected commands can be changed", updated.clients == [.claude])
    try updated.save([])
    let restored = try Data(contentsOf: rc)
    check("terminal: disable restores the original bytes", restored == original)

    let snapshot = try integration()
    try Data("# newer user edit\n".utf8).write(to: rc)
    do {
        try snapshot.save([.codex])
        check("terminal: a newer user edit blocks a pending write", false)
    } catch TerminalIntegration.EditError.changed {
        check("terminal: a newer user edit blocks a pending write", true)
    }

    let linkedFile = directory.appendingPathComponent("shared-zshrc")
    try files.moveItem(at: rc, to: linkedFile)
    try files.createSymbolicLink(at: rc, withDestinationURL: linkedFile)
    try integration().save([.codex])
    let linked = try integration()
    check("terminal: editing a linked startup file preserves the link",
          linked.clients == [.codex] && (try? files.destinationOfSymbolicLink(atPath: rc.path)) == linkedFile.path)
    try linked.save([])
    try files.removeItem(at: rc)

    try executable("tunlock", """
        [ "$1" = run ] || exit 99
        shift
        if [ "$PROTECTED" = no ]; then
            echo 'tunlock run: not started: off' >&2
            exit 125
        fi
        while [ "$1" = --launch-env ]; do
            export "$2"
            shift 2
        done
        [ "$1" = -- ] || exit 99
        shift
        TZ=Europe/Amsterdam LANG=nl_NL.UTF-8 exec "$@"
        """)
    try executable("codex", """
        printf '<%s>|<%s>|<%s>|<%s>|<%s>|<%s>\n' "$LANG" "$TZ" "$client" "$1" "$2" "$3"
        exit 7
        """)
    try original.write(to: rc)
    try integration().save([.codex, .claude])
    let previous = try integration()
    check("terminal: existing Codex and Claude block is still recognized",
          previous.clients == [.codex, .claude] && !previous.needsUpdate)
    try previous.save([.codex, .claude, .agy, .gemini])
    let expanded = try integration()
    check("terminal: adding both Google commands preserves existing selections",
          expanded.clients == [.codex, .claude, .agy, .gemini])
    for client in ["agy", "gemini"] {
        try executable(client, """
            printf '<%s>|<%s>|<%s>|<%s>\\n' "${0##*/}" "$LANG" "$TZ" "$1"
            exit 7
            """)
    }
    let script = try String(contentsOf: rc, encoding: .utf8)
        .replacingOccurrences(of: Paths.cli, with: runner.path)
    try Data(script.utf8).write(to: rc)
    let wrapped = try shell(#"codex 'a b' '$x' ''; code=$?; print -r -- "$LANG|$TZ"; exit $code"#)
    let explicit = try shell(#""$ZDOTDIR/tunlock" run -- "$ZDOTDIR/codex" 'a b' '$x' ''; code=$?; print -r -- "$LANG|$TZ"; exit $code"#)
    check("terminal: wrapper preserves arguments and status and matches explicit run",
          wrapped == explicit && wrapped.0 == 7 &&
          wrapped.1 == "<nl_NL.UTF-8>|<Europe/Amsterdam>|<kept>|<a b>|<$x>|<>\nC|UTC\n")
    let blocked = try shell("codex", protected: false)
    check("terminal: a refusal prevents client launch", blocked == (125, "tunlock run: not started: off\n"))
    let loaded = try shell("builtin whence -w -- codex claude agy gemini")
    check("terminal: all selected functions load in a new shell",
          loaded == (0, "codex: function\nclaude: function\nagy: function\ngemini: function\n"))
    for client in ["agy", "gemini"] {
        let started = try shell("\(client) 'a b'")
        let refused = try shell(client, protected: false)
        check("terminal: \(client) starts through Tunlock with its argument and exit status",
              started == (7, "<\(client)>|<nl_NL.UTF-8>|<Europe/Amsterdam>|<a b>\n"))
        check("terminal: \(client) is not started when protection is off",
              refused == (125, "tunlock run: not started: off\n"))
    }

    let definitions = "alias codex='print -r -- user-alias'\nfunction claude { :; }\n"
    try Data((definitions + script).utf8).write(to: rc)
    let conflicts = try shell("codex; builtin functions claude")
    check("terminal: existing alias and function survive and conflicts are reported",
          conflicts.0 == 0 && conflicts.1.contains("codex: existing zsh alias or function kept") &&
          conflicts.1.contains("claude: existing zsh alias or function kept") &&
          conflicts.1.contains("user-alias\nclaude ()") && conflicts.1.contains("\t:\n"))

    try executable("claude", """
        printf '<%s>|<%s>|<%s>|<%s>\\n' "$BROWSER" "$1" "$2" "$3"
        """)
    let aliases = """
        alias codex="env client='existing assignment' codex 'a b'"
        alias claude="BROWSER='open with spaces' claude --model 'model name'"

        """
    try Data((aliases + script).utf8).write(to: rc)
    let aliasedClaude = try shell("claude 'user argument'")
    let aliasedCodex = try shell(#"codex '$x' ''"#)
    check("terminal: all integrated aliases keep environment and quoted arguments behind the check",
          aliasedClaude == (0, "<open with spaces>|<--model>|<model name>|<user argument>\n") &&
          aliasedCodex == (7, "<nl_NL.UTF-8>|<Europe/Amsterdam>|<existing assignment>|<a b>|<$x>|<>\n"))
    let blockedAlias = try shell("claude", protected: false)
    check("terminal: an aliased client is refused when protection is off",
          blockedAlias == (125, "tunlock run: not started: off\n"))
    try Data(("alias claude='claude | cat'\n" + script).utf8).write(to: rc)
    let pipeline = try shell("builtin alias -- claude")
    check("terminal: a pipeline alias remains unchanged and is reported",
          pipeline.0 == 0 && pipeline.1.contains("claude: existing zsh alias or function kept") &&
          pipeline.1.contains("claude | cat"))

    let legacy = """
        \(aliases)# >>> Tunlock zsh >>>
        if (( ${+aliases[claude]} || ${+galiases[claude]} || ${+functions[claude]} )); then
            builtin print -ru2 -- 'Tunlock: claude: existing zsh alias or function kept'
        else
            function 'claude' {
                builtin set -- "$(builtin whence -p -- 'claude')" "$@"
                if [[ -z "$1" ]]; then
                    builtin print -ru2 -- 'Tunlock: claude: executable not found in PATH'
                    return 127
                fi
                '\(Paths.cli)' run -- "$@"
            }
        fi
        # <<< Tunlock zsh <<<

        """
    try Data(legacy.utf8).write(to: rc)
    let old = try integration()
    try old.save(old.clients)
    let migrated = try integration()
    check("terminal: the original managed block upgrades with the same selection",
          old.needsUpdate && migrated.clients == [.claude] && !migrated.needsUpdate)
    try migrated.save([])
    let restoredAliases = try String(contentsOf: rc, encoding: .utf8)
    check("terminal: disabling restores the original alias declarations", restoredAliases == aliases)
}
