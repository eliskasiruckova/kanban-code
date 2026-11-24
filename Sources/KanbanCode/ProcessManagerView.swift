import SwiftUI
import KanbanCodeCore

// MARK: - Data Models

struct ClaudeProcessInfo: Identifiable {
    let id: Int // PID
    let command: String
    let sessionId: String?
    let cardId: String?
    let cardTitle: String?
    var program: String = ""
    var rssMB: Int = 0
    var uptime: String = ""
}

/// A card with a session, as Running Now lists it.
struct RunningCardRow: Identifiable {
    let id: String
    let title: String
    let state: String
    let context: String
    let branch: String
    let subagents: Int
    let backgroundTasks: Int
    let terminals: Int
    let keepRunning: Bool
}

struct WorktreeInfo: Identifiable {
    var id: String { path }
    let project: String
    let branch: String?
    let path: String
    let repoRoot: String
}

// MARK: - Process Manager View

struct ProcessManagerView: View {
    let store: BoardStore
    @Binding var isPresented: Bool
    /// Navigate to card, optionally opening a specific terminal tab
    var onSelectCard: (_ cardId: String, _ terminalSession: String?) -> Void = { _, _ in }

    enum Tab: String, CaseIterable {
        case cards = "Cards"
        case claude = "Other Agents"
        case tmux = "Tmux"
        case worktrees = "Worktrees"
    }

    @State private var selectedTab: Tab = .cards
    @State private var cardRows: [RunningCardRow] = []
    @State private var tmuxSessions: [TmuxSession] = []
    @State private var claudeProcesses: [ClaudeProcessInfo] = []
    @State private var worktreeInfos: [WorktreeInfo] = []
    @State private var isLoading = false
    @State private var selectedTmuxIds: Set<String> = []
    @State private var selectedWorktreeIds: Set<String> = []
    @State private var removingWorktreeIds: Set<String> = []

    private let tmuxAdapter = TmuxAdapter()
    private let worktreeAdapter = GitWorktreeAdapter()

    private let tmuxFound = ShellCommand.findExecutable("tmux") != nil
    private let gitFound = ShellCommand.findExecutable("git") != nil

    var body: some View {
        VStack(spacing: 0) {
            // Tab picker
            Picker("", selection: $selectedTab) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    Text(tabLabel(tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            // Tab content
            Group {
                switch selectedTab {
                case .cards: cardsTab
                case .tmux: tmuxTab
                case .claude: claudeTab
                case .worktrees: worktreesTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Bottom bar
            HStack {
                if selectedTab == .tmux {
                    let ownedCount = tmuxSessions.filter { isOurSession($0) }.count
                    if ownedCount > 0 {
                        Button("Kill All Managed (\(ownedCount))") {
                            Task { await killAllOwned() }
                        }
                    }
                    if !selectedTmuxIds.isEmpty {
                        Button("Kill Selected (\(selectedTmuxIds.count))") {
                            Task { await killSelected() }
                        }
                    }
                } else if selectedTab == .claude {
                    Text("Agents Kanban did not start. Kanban leaves them alone: stop them where they run.")
                        .font(.app(.caption))
                        .foregroundStyle(.secondary)
                } else if selectedTab == .worktrees {
                    let actionableIds = selectedWorktreeIds.subtracting(removingWorktreeIds)
                    if !selectedWorktreeIds.isEmpty {
                        Button {
                            Task { await removeSelectedWorktrees(actionableIds) }
                        } label: {
                            Text("Remove Selected (\(selectedWorktreeIds.count))")
                        }
                        .disabled(actionableIds.isEmpty)
                    }
                }
                Spacer()
                Button {
                    Task { await loadAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
                .help("Refresh")
                Button("Done") {
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 780, height: 480)
        .task { await loadAll() }
    }

    // MARK: - Tab Labels

    private func tabLabel(_ tab: Tab) -> String {
        switch tab {
        case .cards: "Cards (\(cardRows.count))"
        case .tmux: "Tmux (\(tmuxSessions.count))"
        case .claude: "Other Agents (\(claudeProcesses.count))"
        case .worktrees: "Worktrees (\(worktreeInfos.count))"
        }
    }

    // MARK: - Tmux Tab

    private var tmuxTab: some View {
        VStack(spacing: 0) {
            if !tmuxFound {
                binaryNotFoundBanner("tmux")
            }
            Table(tmuxSessions, selection: $selectedTmuxIds) {
            TableColumn("") { session in
                Circle()
                    .fill(session.attached ? .green : .gray)
                    .frame(width: 8, height: 8)
            }
            .width(16)

            TableColumn("Name") { session in
                HStack(spacing: 4) {
                    Text(session.name)
                        .lineLimit(1)
                    if isOurSession(session) {
                        Text("managed")
                            .font(.app(.caption2))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
            }
            .width(min: 150, ideal: 180)

            TableColumn("Tab") { session in
                let info = tabInfo(for: session.name)
                if let label = info.label {
                    Text(label)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else if let role = info.role {
                    Text(role)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .width(min: 60, ideal: 90)

            TableColumn("Path") { session in
                Text(abbreviatePath(session.path))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 100, ideal: 130)

            TableColumn("Card") { session in
                let info = tabInfo(for: session.name)
                if let cardId = info.cardId {
                    Button {
                        onSelectCard(cardId, info.isExtra ? session.name : nil)
                        isPresented = false
                    } label: {
                        HStack(spacing: 2) {
                            Text(info.cardTitle ?? "")
                                .lineLimit(1)
                            Image(systemName: "arrow.forward.circle.fill")
                                .font(.caption2)
                        }
                        .foregroundStyle(.blue)
                    }
                    .buttonStyle(.plain)
                    .help("Go to card\(info.isExtra ? " (open this tab)" : "")")
                }
            }
            .width(min: 80, ideal: 140)

            TableColumn("") { session in
                // Only Kanban's own sessions can be stopped from here.
                if isOurSession(session) {
                    Button {
                        Task { await killTmuxSession(session) }
                    } label: {
                        Image(systemName: "xmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Kill session")
                }
            }
            .width(24)
        }
        }
    }

    // MARK: - Claude Tab

    private let claudeFound = ShellCommand.findExecutable("claude") != nil

    private var claudeTab: some View {
        VStack(spacing: 0) {
            if !claudeFound {
                binaryNotFoundBanner("claude")
            }
            Table(claudeProcesses) {
            TableColumn("Program") { process in
                Text(process.program)
                    .lineLimit(1)
            }
            .width(min: 60, ideal: 70)

            TableColumn("Running for") { process in
                Text(process.uptime)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 70, ideal: 80)

            TableColumn("Memory") { process in
                Text("\(process.rssMB) MB")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 70)

            TableColumn("Command") { process in
                Text(process.command)
                    .lineLimit(1)
            }
            .width(min: 200, ideal: 300)

            TableColumn("Session") { process in
                if let sid = process.sessionId {
                    Text(String(sid.prefix(8)))
                        .foregroundStyle(.secondary)
                        .monospaced()
                }
            }
            .width(80)

            TableColumn("Card") { process in
                if let cardId = process.cardId, let title = process.cardTitle {
                    Button {
                        onSelectCard(cardId, nil)
                        isPresented = false
                    } label: {
                        HStack(spacing: 2) {
                            Text(title)
                                .lineLimit(1)
                            Image(systemName: "arrow.forward.circle.fill")
                                .font(.caption2)
                        }
                        .foregroundStyle(.blue)
                    }
                    .buttonStyle(.plain)
                    .help("Go to card")
                }
            }
            .width(min: 80, ideal: 140)
        }
        }
    }

    // MARK: - Cards Tab

    private var cardsTab: some View {
        Table(cardRows) {
            TableColumn("Card") { row in
                Button {
                    onSelectCard(row.id, nil)
                    isPresented = false
                } label: {
                    HStack(spacing: 4) {
                        Text(row.title).lineLimit(1)
                        if row.keepRunning {
                            Image(systemName: "infinity").font(.caption2).help("Keep running")
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .width(min: 140, ideal: 200)
            TableColumn("State") { row in Text(row.state).foregroundStyle(.secondary) }
                .width(min: 90, ideal: 110)
            TableColumn("Context") { row in Text(row.context).foregroundStyle(.secondary).monospacedDigit() }
                .width(min: 50, ideal: 60)
            TableColumn("Branch") { row in Text(row.branch).foregroundStyle(.secondary).lineLimit(1) }
                .width(min: 80, ideal: 140)
            TableColumn("Background") { row in
                let parts = [row.subagents > 0 ? "\(row.subagents) subagent\(row.subagents == 1 ? "" : "s")" : nil,
                             row.backgroundTasks > 0 ? "\(row.backgroundTasks) task\(row.backgroundTasks == 1 ? "" : "s")" : nil,
                             row.terminals > 0 ? "\(row.terminals) terminal\(row.terminals == 1 ? "" : "s")" : nil]
                Text(parts.compactMap { $0 }.joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 100, ideal: 160)
        }
    }

    // MARK: - Worktrees Tab

    private var worktreesTab: some View {
        VStack(spacing: 0) {
            if !gitFound {
                binaryNotFoundBanner("git")
            }
            Table(worktreeInfos, selection: $selectedWorktreeIds) {
            TableColumn("Project") { info in
                HStack(spacing: 4) {
                    if removingWorktreeIds.contains(info.id) {
                        ProgressView().controlSize(.mini)
                    }
                    Text(info.project)
                        .lineLimit(1)
                }
                .opacity(removingWorktreeIds.contains(info.id) ? 0.4 : 1)
            }
            .width(min: 80, ideal: 120)

            TableColumn("Branch") { info in
                Group {
                    if let branch = info.branch {
                        Text(branch)
                            .lineLimit(1)
                    } else {
                        Text("(detached)")
                            .foregroundStyle(.tertiary)
                    }
                }
                .opacity(removingWorktreeIds.contains(info.id) ? 0.4 : 1)
            }
            .width(min: 100, ideal: 150)

            TableColumn("Path") { info in
                Text(abbreviatePath(info.path))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .opacity(removingWorktreeIds.contains(info.id) ? 0.4 : 1)
            }
            .width(min: 150, ideal: 250)
        }
        }
    }

    // MARK: - Data Loading

    private func loadAll() async {
        isLoading = true
        defer { isLoading = false }

        async let t: Void = loadTmux()
        async let c: Void = loadClaude()
        async let w: Void = loadWorktrees()
        _ = await (t, c, w)
        loadCards()
    }

    private func loadTmux() async {
        tmuxSessions = (try? await tmuxAdapter.listSessions()) ?? []
    }

    private func loadClaude() async {
        claudeProcesses = await discoverOtherAgents()
    }

    /// Every card with a session, live or resting.
    private func loadCards() {
        let state = store.state
        cardRows = state.cards.compactMap { card -> RunningCardRow? in
            let link = card.link
            guard let sessionId = link.sessionLink?.sessionId,
                  link.tmuxLink != nil || link.restingSince != nil else { return nil }
            let live = link.tmuxLink.map { $0.isPrimaryDead != true && state.tmuxSessions.contains($0.sessionName) } ?? false
            let stateText: String
            if link.restingSince != nil {
                stateText = "Resting"
            } else if !live {
                stateText = "Ended"
            } else {
                switch state.activityMap[sessionId] {
                case .activelyWorking: stateText = "Working"
                case .needsAttention:
                    stateText = state.openAttentionRequests.contains { $0.cardId == card.id } ? "Waiting on you" : "Idle"
                default: stateText = "Idle"
                }
            }
            let context = ContextUsageReader.read(sessionId: sessionId).map { "\(Int($0.usedPercentage))%" } ?? ""
            let background = live ? (link.sessionLink?.sessionPath).map {
                IdleRestPolicy.openBackgroundTasks(transcript: IdleRestPolicy.transcriptTail(path: $0))
            } ?? 0 : 0
            let subagents = state.links.values.filter { child in
                child.parentCardId == card.id
                    && child.sessionLink.flatMap { state.activityMap[$0.sessionId] } == .activelyWorking
            }.count
            return RunningCardRow(
                id: card.id, title: card.displayTitle, state: stateText, context: context,
                branch: link.worktreeLink?.branch ?? "", subagents: subagents, backgroundTasks: background,
                terminals: (link.tmuxLink?.extraSessions ?? []).filter { state.tmuxSessions.contains($0) }.count,
                keepRunning: link.keepRunning == true)
        }
    }

    /// Claude Code, Codex and Gemini processes no Kanban session runs.
    private func discoverOtherAgents() async -> [ClaudeProcessInfo] {
        let table = ProcessTree.table()
        let kanbanSessions = Set(store.state.cards.flatMap { card -> [String] in
            guard let tmux = card.link.tmuxLink else { return [] }
            return [tmux.sessionName] + (tmux.extraSessions ?? [])
        })
        let kanbanPids = Set(ProcessTree.panePids().filter { kanbanSessions.contains($0.key) }.values
            .flatMap { root in [root] + ProcessTree.descendants(of: root, in: table).map(\.pid) })
        let agentNames: Set<String> = ["claude", "codex", "gemini"]
        return table.compactMap { record -> ClaudeProcessInfo? in
            guard !kanbanPids.contains(record.pid) else { return nil }
            let name = record.programName
            let node = name == "node" && agentNames.contains { record.command.contains("/\($0)") }
            guard agentNames.contains(name) || node else { return nil }
            // A helper an agent started (an MCP server, a hook) counts with its agent.
            if let parent = table.first(where: { $0.pid == record.ppid }), agentNames.contains(parent.programName) { return nil }
            return ClaudeProcessInfo(
                id: Int(record.pid), command: record.command, sessionId: nil, cardId: nil, cardTitle: nil,
                program: node ? (agentNames.first { record.command.contains("/\($0)") } ?? name) : name,
                rssMB: record.rssKB / 1024, uptime: Self.uptime(record.elapsedSeconds))
        }
        .sorted { $0.rssMB > $1.rssMB }
    }

    private static func uptime(_ seconds: Int) -> String {
        if seconds >= 86_400 { return "\(seconds / 86_400)d \(seconds % 86_400 / 3600)h" }
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        return "\(seconds / 60)m"
    }

    private func loadWorktrees() async {
        var infos: [WorktreeInfo] = []
        for project in store.state.configuredProjects {
            let repoRoot = project.effectiveRepoRoot
            let projectName = project.name
            if let worktrees = try? await worktreeAdapter.listWorktrees(repoRoot: repoRoot) {
                for (i, wt) in worktrees.enumerated() where !wt.isBare {
                    if i == 0 { continue }  // skip main worktree
                    infos.append(WorktreeInfo(
                        project: projectName,
                        branch: wt.branch,
                        path: wt.path,
                        repoRoot: repoRoot
                    ))
                }
            }
        }
        worktreeInfos = infos
    }

    // MARK: - Card Matching

    private struct TmuxTabInfo {
        var cardId: String?
        var cardTitle: String?
        var label: String?   // User-assigned tab name
        var role: String?    // "Claude", "Shell", etc.
        var isExtra: Bool = false
    }

    private func tabInfo(for sessionName: String) -> TmuxTabInfo {
        for card in store.state.cards {
            guard let tmux = card.link.tmuxLink else { continue }
            if tmux.sessionName == sessionName {
                // Primary session
                let label = tmux.tabNames?[sessionName]
                return TmuxTabInfo(
                    cardId: card.id,
                    cardTitle: card.displayTitle,
                    label: label,
                    role: label == nil ? card.link.effectiveAssistant.displayName : nil
                )
            }
            if tmux.extraSessions?.contains(sessionName) == true {
                // Extra terminal tab
                let label = tmux.tabNames?[sessionName]
                return TmuxTabInfo(
                    cardId: card.id,
                    cardTitle: card.displayTitle,
                    label: label,
                    role: label == nil ? "Shell" : nil,
                    isExtra: true
                )
            }
        }
        return TmuxTabInfo()
    }

    private func cardForTmux(_ sessionName: String) -> (String, String)? {
        let info = tabInfo(for: sessionName)
        if let cardId = info.cardId, let title = info.cardTitle {
            return (cardId, title)
        }
        return nil
    }

    private func cardForSession(_ sessionId: String?) -> (String?, String?) {
        guard let sessionId else { return (nil, nil) }
        for card in store.state.cards {
            if card.link.sessionLink?.sessionId == sessionId {
                return (card.id, card.displayTitle)
            }
        }
        return (nil, nil)
    }

    // MARK: - Tmux Actions

    /// A session one of Kanban's cards runs, under whatever name.
    private func isOurSession(_ session: TmuxSession) -> Bool {
        tabInfo(for: session.name).cardId != nil
    }

    private func killTmuxSession(_ session: TmuxSession) async {
        try? await tmuxAdapter.killSession(name: session.name)
        TerminalCache.shared.remove(session.name)
        // If it's our session, find and update the card
        if isOurSession(session) {
            cleanupCardTmux(sessionName: session.name)
        }
        await loadTmux()
    }

    private func killSelected() async {
        for id in selectedTmuxIds {
            if let session = tmuxSessions.first(where: { $0.id == id }) {
                try? await tmuxAdapter.killSession(name: session.name)
                TerminalCache.shared.remove(session.name)
                if isOurSession(session) {
                    cleanupCardTmux(sessionName: session.name)
                }
            }
        }
        selectedTmuxIds.removeAll()
        await loadTmux()
    }

    private func killAllOwned() async {
        for session in tmuxSessions where isOurSession(session) {
            try? await tmuxAdapter.killSession(name: session.name)
            TerminalCache.shared.remove(session.name)
            cleanupCardTmux(sessionName: session.name)
        }
        await loadTmux()
    }

    private func cleanupCardTmux(sessionName: String) {
        for card in store.state.cards {
            guard let tmux = card.link.tmuxLink else { continue }
            if tmux.sessionName == sessionName {
                // Primary session killed — clear entire tmuxLink
                store.dispatch(.unlinkFromCard(cardId: card.id, linkType: .tmux))
                return
            }
            if tmux.extraSessions?.contains(sessionName) == true {
                // Extra session killed
                store.dispatch(.killTerminal(cardId: card.id, sessionName: sessionName))
                return
            }
        }
    }

    // MARK: - Worktree Actions

    private func removeSelectedWorktrees(_ ids: Set<String>) async {
        removingWorktreeIds.formUnion(ids)
        // Remove each worktree concurrently
        await withTaskGroup(of: String?.self) { group in
            for id in ids {
                guard let info = worktreeInfos.first(where: { $0.id == id }) else { continue }
                group.addTask {
                    do {
                        try await self.worktreeAdapter.removeWorktree(path: info.path, repoRoot: info.repoRoot, force: false)
                    } catch {
                        try? await self.worktreeAdapter.removeWorktree(path: info.path, repoRoot: info.repoRoot, force: true)
                    }
                    return id
                }
            }
            for await finishedId in group {
                if let finishedId {
                    removingWorktreeIds.remove(finishedId)
                    selectedWorktreeIds.remove(finishedId)
                }
            }
        }
        await loadWorktrees()
    }

    // MARK: - Helpers

    private func abbreviatePath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func binaryNotFoundBanner(_ name: String) -> some View {
        let home = NSHomeDirectory()
        let paths = [
            "~/.claude/local", "~/.local/bin",
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
        ].map { "\($0)/\(name)" }
            .map { $0.replacingOccurrences(of: home, with: "~") }

        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(name) not found")
                    .font(.app(.callout))
                    .fontWeight(.medium)
                Text("Searched: \(paths.joined(separator: ", "))")
                    .font(.app(.caption))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}
