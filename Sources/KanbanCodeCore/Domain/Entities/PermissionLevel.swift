import Foundation

/// How much a card's assistant may do without asking. Chosen when a card
/// launches and kept on the card, so a resume starts at the same level.
/// Inside a Claude session Shift+Tab moves between Ask, Accept edits and
/// Auto. Bypass is reached only by starting in it: the flag that keeps it in
/// the cycle (`--allow-dangerously-skip-permissions`) makes every session
/// show Claude Code's bypass warning at startup, whatever its level.
public enum PermissionLevel: String, Codable, Sendable, CaseIterable {
    /// Asks before commands and edits.
    case ask
    /// Edits go through; commands still ask.
    case acceptEdits
    /// Claude Code's auto mode: a classifier approves routine actions and blocks risky ones.
    case auto
    /// Never asks.
    case bypass

    public static let `default`: PermissionLevel = .auto

    public var displayName: String {
        switch self {
        case .ask: "Ask"
        case .acceptEdits: "Accept edits"
        case .auto: "Auto"
        case .bypass: "Bypass (never ask)"
        }
    }

    /// Claude Code's `--permission-mode` value, also what rush passes on.
    public var claudePermissionMode: String {
        switch self {
        case .ask: "manual"
        case .acceptEdits: "acceptEdits"
        case .auto: "auto"
        case .bypass: "bypassPermissions"
        }
    }

    /// The flags that start `assistant` at this level.
    public func launchFlags(for assistant: CodingAssistant) -> [String] {
        switch assistant {
        case .claude:
            ["--permission-mode", claudePermissionMode]
        case .gemini:
            switch self {
            case .ask: ["--approval-mode", "default"]
            case .acceptEdits, .auto: ["--approval-mode", "auto_edit"]
            case .bypass: ["--approval-mode", "yolo"]
            }
        case .codex:
            switch self {
            case .ask: []
            case .acceptEdits, .auto: ["--sandbox", "workspace-write", "--ask-for-approval", "on-request"]
            case .bypass: ["--dangerously-bypass-approvals-and-sandbox"]
            }
        }
    }

    /// The level of a Claude `permission_mode` (what a hook reports); nil
    /// for plan mode and unknown modes, which keep the card's level.
    public init?(claudePermissionMode mode: String) {
        switch mode {
        case "default", "manual": self = .ask
        case "acceptEdits": self = .acceptEdits
        case "auto": self = .auto
        case "bypassPermissions": self = .bypass
        default: return nil
        }
    }

    /// The level a card launched before levels existed gets from the old
    /// on/off "skip permissions" choice.
    public init(skipPermissions: Bool) {
        self = skipPermissions ? .bypass : .ask
    }
}
