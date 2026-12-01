import Testing
import Foundation
@testable import KanbanCodeCore

@Suite("PermissionHook")
struct PermissionHookTests {
    private func tempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "permission-hook-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Runs the deployed script on a payload and returns its stdout.
    private func run(_ script: String, payload: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: script)
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(payload.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test func allowsOnlyInBypassModeAndLetsQuestionsAndPlansThrough() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let script = dir + "/permission-hook.sh"
        #expect(try PermissionHook.writeScript(script))

        let bash = try run(script, payload: #"{"hook_event_name":"PermissionRequest","permission_mode":"bypassPermissions","tool_name":"Bash","tool_input":{"command":"cd a && rm -rf ../../x/*"}}"#)
        let decision = try JSONSerialization.jsonObject(with: Data(bash.utf8)) as! [String: Any]
        let specific = decision["hookSpecificOutput"] as! [String: Any]
        #expect(specific["hookEventName"] as? String == "PermissionRequest")
        #expect((specific["decision"] as! [String: Any])["behavior"] as? String == "allow")

        // A command that only mentions the question tool is still a command.
        let mention = try run(script, payload: #"{"permission_mode":"bypassPermissions","tool_name":"Bash","tool_input":{"command":"echo AskUserQuestion"}}"#)
        #expect(mention.contains("allow"))

        // Every other mode, a switch with Shift+Tab included, asks the user.
        for mode in ["default", "manual", "acceptEdits", "auto", "plan"] {
            #expect(try run(script, payload: #"{"permission_mode":"\#(mode)","tool_name":"Bash","tool_input":{"command":"rm x"}}"#).isEmpty)
        }
        for tool in ["AskUserQuestion", "ExitPlanMode"] {
            #expect(try run(script, payload: #"{"permission_mode":"bypassPermissions","tool_name":"\#(tool)","tool_input":{}}"#).isEmpty)
        }
    }
}

@Suite("KanbanClaudeSettings")
struct KanbanClaudeSettingsTests {
    private func tempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "kanban-settings-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func writesTheSessionSettingsScriptsWrapperAndPlugin() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let skill = home + "/repo-skill"
        try FileManager.default.createDirectory(atPath: skill, withIntermediateDirectories: true)
        try "# skill".write(toFile: skill + "/SKILL.md", atomically: true, encoding: .utf8)

        #expect(try KanbanClaudeSettings.write(kanbanHome: home, skillSource: skill))
        #expect(try !KanbanClaudeSettings.write(kanbanHome: home, skillSource: skill))

        let root = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: KanbanClaudeSettings.settingsPath(kanbanHome: home)))) as! [String: Any]
        let hooks = root["hooks"] as! [String: Any]
        for event in HookManager.requiredHooks(for: .claude) {
            let command = ((hooks[event] as! [[String: Any]])[0]["hooks"] as! [[String: Any]])[0]["command"] as? String
            #expect(command == home + "/hook.sh")
        }
        let permission = ((hooks["PermissionRequest"] as! [[String: Any]])[0]["hooks"] as! [[String: Any]])[0]
        #expect(permission["command"] as? String == home + "/permission-hook.sh")
        let vault = (hooks["PreToolUse"] as! [[String: Any]])[0]
        #expect(vault["matcher"] as? String == "Bash")
        #expect((root["statusLine"] as! [String: Any])["command"] as? String == home + "/statusline.sh")
        #expect(root["cleanupPeriodDays"] as? Int == 99999)
        #expect(root["skipDangerousModePermissionPrompt"] == nil)

        for script in ["hook.sh", "statusline.sh", "permission-hook.sh", "vault-hook.sh", "rush/claude-wrapper.sh"] {
            #expect(FileManager.default.isExecutableFile(atPath: home + "/" + script))
        }
        let wrapper = try String(contentsOfFile: home + "/rush/claude-wrapper.sh", encoding: .utf8)
        #expect(wrapper.contains("'--settings' '\(home)/claude-settings.json' '--plugin-dir' '\(home)/claude-plugin'"))
        #expect(try String(contentsOfFile: home + "/claude-plugin/skills/kanban-code/SKILL.md", encoding: .utf8) == "# skill")
        #expect(FileManager.default.fileExists(atPath: home + "/claude-plugin/.claude-plugin/plugin.json"))
    }

    @Test func keepsTheBypassPromptSettingAMachineWasGiven() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try #"{"skipDangerousModePermissionPrompt":true}"#
            .write(toFile: KanbanClaudeSettings.settingsPath(kanbanHome: home), atomically: true, encoding: .utf8)
        try KanbanClaudeSettings.write(kanbanHome: home)
        let root = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: KanbanClaudeSettings.settingsPath(kanbanHome: home)))) as! [String: Any]
        #expect(root["skipDangerousModePermissionPrompt"] as? Bool == true)
        #expect(root["hooks"] != nil)
    }

    @Test func claudeLaunchesCarryTheLevelAndKanbanSettings() {
        let launch = CodingAssistant.claude.launchCommand(permissionLevel: .auto, worktreeName: nil)
        #expect(launch == "claude --permission-mode auto --settings ~/.kanban-code/claude-settings.json --plugin-dir ~/.kanban-code/claude-plugin")
        let resume = CodingAssistant.claude.resumeCommand(sessionId: "abc", permissionLevel: .ask)
        #expect(resume == "claude --permission-mode manual --settings ~/.kanban-code/claude-settings.json --plugin-dir ~/.kanban-code/claude-plugin --resume abc")
        #expect(!CodingAssistant.gemini.launchCommand(permissionLevel: .bypass, worktreeName: nil).contains("--settings"))
        #expect(CodingAssistant.codex.launchCommand(permissionLevel: .ask, worktreeName: nil).hasPrefix("codex -c"))
    }

    @Test("No level starts Claude with the flag that shows the bypass warning at startup")
    func noLevelAllowsBypassFromOtherModes() {
        for level in PermissionLevel.allCases {
            #expect(!level.launchFlags(for: .claude).contains("--allow-dangerously-skip-permissions"))
        }
        #expect(!KanbanClaudeSettings.rushWrapperScript(claude: "/bin/claude").contains("--allow-dangerously-skip-permissions"))
    }
}
