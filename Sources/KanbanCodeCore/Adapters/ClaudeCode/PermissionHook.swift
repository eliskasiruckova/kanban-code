import Foundation

/// The Claude Code PermissionRequest hook of Kanban sessions: in bypass
/// mode every tool permission prompt is answered yes. In any other mode the
/// hook stays out of the way and the prompt reaches the user, so switching
/// a session to Ask with Shift+Tab really asks. It is only in the settings
/// file Kanban passes to the sessions it starts (`KanbanClaudeSettings`),
/// never in the user's own settings.
///
/// Bypass mode does not cover everything: Claude Code still asks for some
/// commands it cannot resolve ahead of time (`cd a && rm -rf ../../x/*`),
/// and a PreToolUse "allow" does not override that check. A PermissionRequest
/// hook does, in a terminal session and in a headless one (rush runs Claude
/// with `--permission-prompt-tool stdio`: the hook answers first and Claude
/// withdraws the request it sent to rush).
///
/// AskUserQuestion and ExitPlanMode go through the same prompt but are a
/// question and a plan for the user, so they fall through, and so does any
/// prompt in plan mode.
public enum PermissionHook {
    public static let marker = ".kanban-code/permission-hook.sh"
    public static let event = "PermissionRequest"

    public static var scriptPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(marker)
    }

    public static let scriptContent = """
    #!/bin/sh
    # Installed by Kanban Code: PermissionRequest hook of Kanban's Claude sessions.
    # In bypass mode every tool permission is allowed; the vault guards
    # credentials. In any other mode, and for questions and plan approvals,
    # the prompt falls through to the user.
    input=$(cat)
    if ! printf '%s' "$input" | grep -Eq '"permission_mode" *: *"bypassPermissions"'; then
      exit 0
    fi
    if printf '%s' "$input" | grep -Eq '"tool_name" *: *"(AskUserQuestion|ExitPlanMode)"'; then
      exit 0
    fi
    printf '%s\\n' '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'

    """

    static func writeScript(_ script: String) throws -> Bool {
        guard (try? String(contentsOfFile: script, encoding: .utf8)) != scriptContent else { return false }
        try FileManager.default.createDirectory(atPath: (script as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try scriptContent.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        return true
    }
}
