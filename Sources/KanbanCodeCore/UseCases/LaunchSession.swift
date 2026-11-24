import Foundation

/// Launches a coding assistant session inside a tmux session.
/// Does NOT manage Link records — the caller owns link lifecycle.
public final class LaunchSession: SessionLauncher, @unchecked Sendable {
    private let tmux: TmuxManagerPort

    public init(tmux: TmuxManagerPort) {
        self.tmux = tmux
    }

    public func launch(
        sessionName: String,
        projectPath: String,
        prompt: String,
        worktreeName: String?,
        shellOverride: String?,
        extraEnv: [String: String] = [:],
        commandOverride: String? = nil,
        commandTemplate: String? = nil,
        permissionLevel: PermissionLevel = .ask,
        preamble: String? = nil,
        assistant: CodingAssistant = .claude,
        service: APIService? = nil,
        modelOverride: String? = nil
    ) async throws -> String {

        let cmd: String
        if let commandOverride, !commandOverride.isEmpty {
            // User provided a custom command — use it as-is
            cmd = commandOverride
        } else {
            // Build the CLI command (prompt is sent via send-keys after assistant is ready)
            var built = assistant.launchCommand(
                permissionLevel: permissionLevel,
                worktreeName: worktreeName,
                service: service,
                modelOverride: modelOverride
            )

            // The user's template wraps the assistant command, and the env
            // prefix goes in front of the result.
            built = CodingAssistant.applyCommandTemplate(built, template: commandTemplate)

            // Prepend environment variables (SHELL override + KANBAN_CODE_* vars)
            let envPrefix = buildEnvPrefix(shellOverride: shellOverride, extraEnv: extraEnv)
            if !envPrefix.isEmpty {
                built = envPrefix + " " + built
            }
            cmd = built
        }

        // Prepend cd to ensure we're in the right directory even if zshrc changes it
        var fullCmd = "cd \(shellEscape(projectPath))"
        if let preamble, !preamble.isEmpty {
            fullCmd += " && \(preamble)"
        }
        fullCmd += " && \(cmd)"

        // Kill any stale session with the same name before launching.
        // This handles disconnected cards where the old tmux session lingers.
        try? await tmux.killSession(name: sessionName)

        try await tmux.createSession(name: sessionName, path: projectPath, command: fullCmd,
                                     environment: Self.sessionEnvironment(extraEnv))
        return sessionName
    }

    /// A tmux session a resume of `sessionId` replaces: the primary of that
    /// conversation, not one of the extra terminals named after it.
    static func isStalePrimary(_ name: String, sessionId: String, sessionName: String) -> Bool {
        if name == sessionName { return true }
        guard name.contains(String(sessionId.prefix(8))) else { return false }
        return name.wholeMatch(of: /.*-sh[0-9]+/) == nil
    }

    public func resume(
        sessionId: String,
        projectPath: String,
        shellOverride: String?,
        extraEnv: [String: String] = [:],
        commandOverride: String? = nil,
        commandTemplate: String? = nil,
        permissionLevel: PermissionLevel = .ask,
        preamble: String? = nil,
        assistant: CodingAssistant = .claude,
        service: APIService? = nil,
        modelOverride: String? = nil
    ) async throws -> String {
        // Create new tmux session with resume command
        let sessionName = "\(assistant.cliCommand)-\(String(sessionId.prefix(8)))"

        // Kill a stale session of this conversation — we always want a fresh
        // resume — but never the card's extra terminals (`<primary>-shN`),
        // whose names carry the same session id.
        let existing = try await tmux.listSessions()
        for stale in existing where Self.isStalePrimary(stale.name, sessionId: sessionId, sessionName: sessionName) {
            try? await tmux.killSession(name: stale.name)
        }
        let cmd: String
        if let commandOverride, !commandOverride.isEmpty {
            cmd = commandOverride
        } else {
            var built = assistant.resumeCommand(
                sessionId: sessionId,
                permissionLevel: permissionLevel,
                service: service,
                modelOverride: modelOverride
            )
            built = CodingAssistant.applyCommandTemplate(built, template: commandTemplate)
            let envPrefix = buildEnvPrefix(shellOverride: shellOverride, extraEnv: extraEnv)
            if !envPrefix.isEmpty {
                built = envPrefix + " " + built
            }
            cmd = built
        }

        // Prepend cd to ensure we're in the right directory even if zshrc changes it
        var fullCmd = "cd \(shellEscape(projectPath))"
        if let preamble, !preamble.isEmpty {
            fullCmd += " && \(preamble)"
        }
        fullCmd += " && \(cmd)"

        try await tmux.createSession(name: sessionName, path: projectPath, command: fullCmd,
                                     environment: Self.sessionEnvironment(extraEnv))
        return sessionName
    }

    /// The part of `extraEnv` the tmux session carries itself (the card's
    /// id and session token), so it never shows in the pane.
    static func sessionEnvironment(_ extraEnv: [String: String]) -> [String: String] {
        extraEnv.filter { InheritedSessionEnvironment.sessionOwned.contains($0.key) }
    }

    // MARK: - Private

    /// Build a string of VAR=value assignments to prepend to the command.
    private func buildEnvPrefix(shellOverride: String?, extraEnv: [String: String]) -> String {
        var parts: [String] = []

        if let shellOverride {
            parts.append("SHELL=\(shellOverride)")
        }

        // Sort for deterministic output
        for key in extraEnv.keys.sorted() where !InheritedSessionEnvironment.sessionOwned.contains(key) {
            if let value = extraEnv[key] {
                if value.contains("$") {
                    // Use double quotes so shell variables like $PATH get expanded
                    let escaped = value.replacingOccurrences(of: "\"", with: "\\\"")
                    parts.append("\(key)=\"\(escaped)\"")
                } else {
                    parts.append("\(key)=\(shellEscape(value))")
                }
            }
        }

        return parts.joined(separator: " ")
    }

    public static func tmuxSessionName(project: String, worktree: String?) -> String {
        let projectName = (project as NSString).lastPathComponent
        if let worktree {
            return "\(projectName)-\(worktree)"
        }
        return projectName
    }

    private func shellEscape(_ str: String) -> String {
        "'" + str.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
