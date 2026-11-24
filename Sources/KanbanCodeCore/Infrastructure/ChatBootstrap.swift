import Foundation

/// One-shot, idempotent bootstrap for the chat channels feature:
///   1. Ensures `~/.kanban-code/channels/` exists.
///   2. Writes the settings and plugin folder Kanban's Claude sessions are
///      started with (`KanbanClaudeSettings`), the plugin carrying the
///      kanban-code skill. Nothing goes in `~/.claude`, so only sessions
///      Kanban starts get the skill.
///
/// Called on app launch. Side-effects are all best-effort — failures are logged,
/// not fatal.
public enum ChatBootstrap {

    public static func run(repoRoot: String? = nil) {
        ensureChannelsDir()
        ensureKanbanClaudeSettings(repoRoot: repoRoot)
    }

    private static func ensureChannelsDir() {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let dir = (home as NSString).appendingPathComponent(".kanban-code/channels")
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let dm = (dir as NSString).appendingPathComponent("dm")
            try fm.createDirectory(atPath: dm, withIntermediateDirectories: true)
        } catch {
            KanbanCodeLog.warn("bootstrap", "ensureChannelsDir failed: \(error)")
        }
    }

    private static func ensureKanbanClaudeSettings(repoRoot: String?) {
        let skill = locateRepoRoot(override: repoRoot)
            .map { ($0 as NSString).appendingPathComponent(".claude/skills/kanban-code") }
        do {
            try KanbanClaudeSettings.write(skillSource: skill)
        } catch {
            KanbanCodeLog.warn("bootstrap", "could not write the Kanban Claude settings: \(error)")
        }
    }

    private static func locateRepoRoot(override: String?) -> String? {
        if let override, FileManager.default.fileExists(atPath: override) {
            return override
        }
        if let env = ProcessInfo.processInfo.environment["KANBAN_CODE_REPO"],
           FileManager.default.fileExists(atPath: env) {
            return env
        }
        // Walk up from the app bundle looking for Package.swift.
        var path = Bundle.main.bundlePath
        for _ in 0..<8 {
            let candidate = (path as NSString).appendingPathComponent("Package.swift")
            if FileManager.default.fileExists(atPath: candidate) { return path }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path { break }
            path = parent
        }
        // Fallback: check ~/Projects/kanban (common location — CLAUDE.md references it)
        let fallback = (NSHomeDirectory() as NSString).appendingPathComponent("Projects/kanban")
        if FileManager.default.fileExists(atPath: (fallback as NSString).appendingPathComponent("Package.swift")) {
            return fallback
        }
        return nil
    }
}
