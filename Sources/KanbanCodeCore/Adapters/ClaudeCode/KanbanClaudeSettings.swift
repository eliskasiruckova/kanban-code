import Foundation

/// The settings Kanban Code gives the Claude sessions it starts, and only
/// those: a file of its own passed with `--settings` on each launch, and a
/// plugin folder (the kanban-code skill) passed with `--plugin-dir`. The
/// user's `~/.claude/settings.json` is never written, so a `claude` started
/// anywhere else gets none of Kanban's hooks, status line or permission
/// answers.
///
/// The same files are written on a machine by `kanban hooks install`
/// (cli/src/hooks.ts), under that machine's `~/.kanban-code`.
public enum KanbanClaudeSettings {
    public static let settingsFileName = "claude-settings.json"
    public static let pluginDirName = "claude-plugin"
    public static let rushWrapperName = "rush/claude-wrapper.sh"

    /// `~/.kanban-code`, as a launch command names it. A tilde works in
    /// every shell the command can be typed into (fish has no `${…:-…}`),
    /// and on a machine it is that machine's home.
    static let shellHome = "~/.kanban-code"

    /// The arguments every Kanban-started `claude` gets, after the permission flags.
    public static let claudeArguments = [
        "--settings", "\(shellHome)/\(settingsFileName)",
        "--plugin-dir", "\(shellHome)/\(pluginDirName)",
    ]

    public static func settingsPath(kanbanHome: String = HookRestorer.defaultKanbanHome) -> String {
        (kanbanHome as NSString).appendingPathComponent(settingsFileName)
    }

    public static func pluginPath(kanbanHome: String = HookRestorer.defaultKanbanHome) -> String {
        (kanbanHome as NSString).appendingPathComponent(pluginDirName)
    }

    public static func rushWrapperPath(kanbanHome: String = HookRestorer.defaultKanbanHome) -> String {
        (kanbanHome as NSString).appendingPathComponent(rushWrapperName)
    }

    /// Whether the settings file is in place.
    public static func isInstalled(kanbanHome: String = HookRestorer.defaultKanbanHome) -> Bool {
        FileManager.default.fileExists(atPath: settingsPath(kanbanHome: kanbanHome))
    }

    /// The settings file's content.
    static func content(kanbanHome: String, skipDangerousModePrompt: Bool = false) -> [String: Any] {
        func command(_ name: String) -> String { (kanbanHome as NSString).appendingPathComponent(name) }
        var hooks: [String: Any] = [:]
        for event in HookManager.requiredHooks(for: .claude) {
            hooks[event] = [["matcher": "", "hooks": [["type": "command", "command": command("hook.sh")]]]]
        }
        hooks[PermissionHook.event] = [["matcher": "", "hooks": [["type": "command", "command": command("permission-hook.sh")]]]]
        hooks["PreToolUse"] = [["matcher": "Bash", "hooks": [["type": "command", "command": command("vault-hook.sh"), "timeout": 900]]]]
        var root: [String: Any] = [
            "hooks": hooks,
            "statusLine": ["type": "command", "command": command("statusline.sh")],
            // Cards resume from their transcripts; Claude Code deletes ones
            // older than this at startup.
            "cleanupPeriodDays": 99999,
        ]
        if skipDangerousModePrompt { root["skipDangerousModePermissionPrompt"] = true }
        return root
    }

    /// Writes the settings file, the scripts it calls, the rush wrapper and
    /// the plugin folder. Returns whether the settings file changed.
    @discardableResult
    public static func write(
        kanbanHome: String = HookRestorer.defaultKanbanHome,
        skillSource: String? = nil
    ) throws -> Bool {
        // Written only when they differ: this runs every few minutes, and an
        // unchanged script is left as it is.
        let hook = (kanbanHome as NSString).appendingPathComponent("hook.sh")
        if (try? String(contentsOfFile: hook, encoding: .utf8)) != HookManager.hookScriptContent {
            try HookManager.deployHookScript(to: hook)
        }
        let statusLine = (kanbanHome as NSString).appendingPathComponent("statusline.sh")
        if (try? String(contentsOfFile: statusLine, encoding: .utf8)) != HookManager.statusLineScriptContent {
            try HookManager.deployStatusLineScript(to: statusLine)
        }
        _ = try PermissionHook.writeScript((kanbanHome as NSString).appendingPathComponent("permission-hook.sh"))
        _ = try VaultHook.writeScript((kanbanHome as NSString).appendingPathComponent("vault-hook.sh"))
        try writeRushWrapper(kanbanHome: kanbanHome)
        writePlugin(kanbanHome: kanbanHome, skillSource: skillSource)

        let path = settingsPath(kanbanHome: kanbanHome)
        let existing = FileManager.default.contents(atPath: path)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        // A machine set up by `kanban hooks install --skip-dangerous-prompt` keeps it.
        let wanted = content(
            kanbanHome: kanbanHome,
            skipDangerousModePrompt: existing?["skipDangerousModePermissionPrompt"] as? Bool == true)
        // The CLI writes the same settings in its own formatting: only a
        // different content is written.
        if let existing, NSDictionary(dictionary: existing).isEqual(to: wanted) { return false }
        let data = try JSONSerialization.data(
            withJSONObject: wanted, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try HookRestorer.writeSettings(data, to: path)
        return true
    }

    /// What rush runs in place of `claude`: rush builds Claude's arguments
    /// itself, so Kanban's own arguments go in front of them here. The same
    /// content as `writeRushClaudeWrapper` in cli/src/hooks.ts writes, so
    /// the app and the CLI do not rewrite each other's copy.
    /// `claude` is named by its absolute path when found, so a host rush
    /// restarts later from a process with a bare PATH still finds it.
    public static func rushWrapperScript(
        kanbanHome: String = HookRestorer.defaultKanbanHome,
        claude: String = ShellCommand.findExecutable(CodingAssistant.claude.cliCommand) ?? CodingAssistant.claude.cliCommand
    ) -> String {
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let args = [claude,
                    "--settings", settingsPath(kanbanHome: kanbanHome),
                    "--plugin-dir", pluginPath(kanbanHome: kanbanHome),
                    "--allow-dangerously-skip-permissions"]
        return "#!/bin/sh\n# Written by Kanban Code: claude with Kanban's settings and plugin, for rush.\n"
            + "exec \(args.map(quote).joined(separator: " ")) \"$@\"\n"
    }

    static func writeRushWrapper(kanbanHome: String) throws {
        let path = rushWrapperPath(kanbanHome: kanbanHome)
        let script = rushWrapperScript(kanbanHome: kanbanHome)
        guard (try? String(contentsOfFile: path, encoding: .utf8)) != script else { return }
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    /// The plugin folder: a manifest and a copy of the repo's kanban-code
    /// skill, as cli/src/hooks.ts writes it.
    static func writePlugin(kanbanHome: String, skillSource: String?) {
        let fm = FileManager.default
        let plugin = pluginPath(kanbanHome: kanbanHome)
        let manifestDir = (plugin as NSString).appendingPathComponent(".claude-plugin")
        let manifest = (manifestDir as NSString).appendingPathComponent("plugin.json")
        // As cli/src/hooks.ts writes it (`KANBAN_PLUGIN_MANIFEST`).
        let manifestContent = """
            {
              "name": "kanban-code",
              "description": "Kanban Code card tools",
              "version": "1.0.0"
            }

            """
        do {
            try fm.createDirectory(atPath: manifestDir, withIntermediateDirectories: true)
            if (try? String(contentsOfFile: manifest, encoding: .utf8)) != manifestContent {
                try manifestContent.write(toFile: manifest, atomically: true, encoding: .utf8)
            }
            let skillDir = (plugin as NSString).appendingPathComponent("skills/kanban-code")
            let skill = (skillDir as NSString).appendingPathComponent("SKILL.md")
            guard let skillSource,
                  let content = fm.contents(atPath: (skillSource as NSString).appendingPathComponent("SKILL.md")) else {
                if !fm.fileExists(atPath: skill) {
                    KanbanCodeLog.info("hooks", "kanban-code skill source not found; the plugin has no skill")
                }
                return
            }
            guard fm.contents(atPath: skill) != content else { return }
            try fm.createDirectory(atPath: skillDir, withIntermediateDirectories: true)
            try content.write(to: URL(fileURLWithPath: skill), options: .atomic)
        } catch {
            KanbanCodeLog.warn("hooks", "could not write the Kanban Claude plugin: \(error)")
        }
    }
}
