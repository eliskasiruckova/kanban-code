import Foundation

/// A discovered coding assistant session, extracted from session files.
public struct Session: Identifiable, Sendable, Equatable {
    public let id: String // sessionId (UUID string)
    public var name: String? // Custom name or auto-generated summary
    public var firstPrompt: String? // First user message text
    public var projectPath: String? // Decoded project directory path
    public var gitBranch: String? // Git branch if in a worktree
    public var messageCount: Int
    public var modifiedTime: Date
    /// When the session file was created. A long conversation keeps being
    /// written for days, so its modification time says nothing about when
    /// it started. Nil when the file system did not report it.
    public var createdTime: Date?
    public var jsonlPath: String? // Full path to the session file (.jsonl or .json)
    public var assistant: CodingAssistant // Which assistant this session belongs to
    /// How the assistant was started, as its transcript records it:
    /// Claude Code writes "cli" for an interactive session and "sdk-cli"
    /// for `claude -p` and SDK runs.
    public var entrypoint: String?

    /// Whether a script ran this session without a terminal (`claude -p`).
    public var isHeadless: Bool { entrypoint == Self.headlessEntrypoint }

    public static let headlessEntrypoint = "sdk-cli"

    public init(
        id: String,
        name: String? = nil,
        firstPrompt: String? = nil,
        projectPath: String? = nil,
        gitBranch: String? = nil,
        messageCount: Int = 0,
        modifiedTime: Date = .now,
        createdTime: Date? = nil,
        jsonlPath: String? = nil,
        assistant: CodingAssistant = .claude,
        entrypoint: String? = nil
    ) {
        self.id = id
        self.name = name
        self.firstPrompt = firstPrompt
        self.projectPath = projectPath
        self.gitBranch = gitBranch
        self.messageCount = messageCount
        self.modifiedTime = modifiedTime
        self.createdTime = createdTime
        self.jsonlPath = jsonlPath
        self.assistant = assistant
        self.entrypoint = entrypoint
    }

    /// Display title: custom name → summary → first prompt → session ID prefix.
    public var displayTitle: String {
        if let name, !name.isEmpty { return name }
        if let firstPrompt {
            let prompt = InjectedPromptText.strip(firstPrompt)
            if !prompt.isEmpty { return String(prompt.prefix(100)) }
        }
        return String(id.prefix(8)) + "..."
    }
}
