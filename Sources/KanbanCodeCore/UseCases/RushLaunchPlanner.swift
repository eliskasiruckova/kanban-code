import Foundation

/// Decides whether a card's session runs on rush, and builds the
/// `rush session start` request for it.
public enum RushLaunchPlanner {
    /// Why a card set to rush still runs on tmux, or nil when it runs on rush.
    public enum Fallback: Equatable, Sendable {
        case notClaude
        case remote
        case commandOverride
        case notInstalled

        public var reason: String {
            switch self {
            case .notClaude: "cards run only Claude Code on rush"
            case .remote: "remote cards run on tmux"
            case .commandOverride: "a custom command runs on tmux"
            case .notInstalled: "rush is not installed"
            }
        }
    }

    public enum Choice: Equatable, Sendable {
        case tmux
        case rush
        /// The card is set to rush but runs on tmux.
        case fallback(Fallback)
    }

    public static func choose(
        assistant: CodingAssistant,
        runtime: SessionRuntime,
        remote: Bool,
        commandOverride: String?,
        rushInstalled: Bool
    ) -> Choice {
        guard runtime == .rush else { return .tmux }
        if assistant != .claude { return .fallback(.notClaude) }
        if remote { return .fallback(.remote) }
        if let commandOverride, !commandOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .fallback(.commandOverride)
        }
        if !rushInstalled { return .fallback(.notInstalled) }
        return .rush
    }

    /// Whether a command template or an API service launcher wraps `claude`.
    public static func wraps(template: String?, service: APIService?) -> Bool {
        wrappedCommand(template: template, service: service) != CodingAssistant.claude.cliCommand
    }

    private static func wrappedCommand(template: String?, service: APIService?) -> String {
        var parts: [String] = []
        if let launcher = service?.launcherPrefix { parts.append(launcher) }
        parts.append(CodingAssistant.claude.cliCommand)
        if service?.launcherPrefix != nil { parts.append("--") }
        return CodingAssistant.applyCommandTemplate(parts.joined(separator: " "), template: template)
    }

    /// The command rush runs in place of `claude`. rush builds Claude's
    /// arguments itself, so the command adds Kanban's own (its settings
    /// file and skill, `KanbanClaudeSettings`) in front of rush's, and wraps
    /// the CLI in a command template or an API service launcher when one is
    /// set.
    public static func wrapperCommand(template: String?, service: APIService?) -> String {
        ([wrappedCommand(template: template, service: service)]
            + KanbanClaudeSettings.claudeArguments + ["--allow-dangerously-skip-permissions"])
            .joined(separator: " ")
    }

    /// What rush runs in place of `claude`: a card's own wrapper script when
    /// a template or service wraps the CLI, else the shared wrapper that
    /// adds Kanban's arguments (`KanbanClaudeSettings.rushWrapperPath`), on
    /// this machine or under `remoteHome` on a machine, where
    /// `kanban hooks install` writes it.
    public static func binary(
        wrapper: String?,
        remoteHome: String?,
        kanbanHome: String = HookRestorer.defaultKanbanHome
    ) -> String {
        if let wrapper { return wrapper }
        if let remoteHome { return "\(remoteHome)/.kanban-code/\(KanbanClaudeSettings.rushWrapperName)" }
        return KanbanClaudeSettings.rushWrapperPath(kanbanHome: kanbanHome)
    }

    /// A shell script that runs `command` with the arguments it is given.
    public static func wrapperScript(command: String) -> String {
        "#!/bin/sh\nexec \(command) \"$@\"\n"
    }

    /// Environment the hosted Claude gets. `KANBAN_CARD_ID` tells the
    /// kanban CLI inside the session which card it runs in.
    public static func environment(cardId: String, extraEnv: [String: String]) -> [String: String] {
        var env = extraEnv
        env["KANBAN_CARD_ID"] = cardId
        return env
    }

    public static func request(
        cardId: String,
        cwd: String,
        sessionId: String,
        resume: Bool,
        name: String?,
        prompt: String?,
        imagePaths: [String],
        extraEnv: [String: String],
        permissionLevel: PermissionLevel,
        model: String?,
        binary: String?
    ) -> RushStartRequest {
        RushStartRequest(
            cwd: cwd,
            sessionId: sessionId,
            resume: resume,
            name: name,
            prompt: prompt,
            imagePaths: imagePaths,
            env: environment(cardId: cardId, extraEnv: extraEnv),
            model: model,
            permissionMode: permissionLevel.claudePermissionMode,
            binary: binary,
            meta: ["kanban_card": cardId, RushSessionName.metaKey: RushSessionName.name(sessionId: sessionId)]
        )
    }
}
