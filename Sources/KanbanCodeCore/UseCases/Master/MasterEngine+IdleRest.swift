import Foundation

// MARK: - Idle rest

/// Cards whose Claude sat idle rest: the process stops and the card keeps
/// its conversation, context, branch and diffs on screen. Using the card
/// (a click on its terminal area, a message from the chat bar, `kanban
/// send`, a channel) wakes it from the transcript. See `IdleRestPolicy`.
extension MasterEngine {
    public func runIdleRestMonitor(interval: Duration = .seconds(60)) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: interval)
            await restIdleCards()
        }
    }

    public func restIdleCards(now: Date = .now) async {
        let settings = (try? await settingsStore.read())?.idleRest ?? IdleRestSettings()
        guard settings.restAfterMinutes > 0 || settings.forgottenStopHours > 0 else { return }
        let state = store.state
        let candidates = state.links.values.filter { isLocalTmuxCard($0, state: state) }
        guard !candidates.isEmpty else { return }

        let terminalUse = ProcessTree.lastUse()
        let transcripts = await Self.readTranscripts(Set(candidates.compactMap { $0.sessionLink?.sessionPath }))
        var decisions: [(Link, IdleRestPolicy.Decision)] = []
        for link in candidates {
            let sessionId = link.sessionLink?.sessionId
            let transcript = link.sessionLink?.sessionPath
            let names = [link.tmuxLink?.sessionName].compactMap { $0 } + (link.tmuxLink?.extraSessions ?? [])
            let input = IdleRestPolicy.Input(
                link: link,
                activity: sessionId.flatMap { state.activityMap[$0] },
                hasOpenAttention: state.openAttentionRequests.contains { $0.cardId == link.id },
                lastSessionActivity: transcript.flatMap { transcripts[$0]?.modified },
                lastTerminalUse: names.compactMap { terminalUse[$0] }.max(),
                openBackgroundTasks: transcript.flatMap { transcripts[$0]?.openBackgroundTasks } ?? 0,
                childWorking: state.links.values.contains { child in
                    child.parentCardId == link.id
                        && child.sessionLink.flatMap { state.activityMap[$0.sessionId] } == .activelyWorking
                },
                isSelected: state.selectedCardId == link.id,
                isLocalTmux: true
            )
            let decision = IdleRestPolicy.decide(input, settings: settings, now: now)
            if decision != .keep { decisions.append((link, decision)) }
        }
        guard !decisions.isEmpty else { return }
        let table = ProcessTree.table()
        let panes = ProcessTree.panePids()
        for (link, decision) in decisions {
            await rest(link, forgotten: decision == .stopForgotten, settings: settings, table: table, panes: panes)
        }
    }

    /// A card whose Claude runs in a tmux session of this master. Rush,
    /// machine and peer cards rest their own way.
    func isLocalTmuxCard(_ link: Link, state: AppState) -> Bool {
        guard let tmux = link.tmuxLink, tmux.isShellOnly != true, tmux.isPrimaryDead != true,
              !link.isRemote, link.remote == nil, !link.manuallyArchived,
              !RushSessionName.isRush(tmux.sessionName),
              state.tmuxSessions.contains(tmux.sessionName),
              state.isOwnedLocally(link)
        else { return false }
        return true
    }

    private func rest(_ link: Link, forgotten: Bool, settings: IdleRestSettings,
                      table: [ProcessTree.Record], panes: [String: Int32]) async {
        guard let primary = link.tmuxLink?.sessionName else { return }
        // What the session changed in itself comes back on the wake.
        if let sessionId = link.sessionLink?.sessionId {
            if let mode = HookEventStore.lastPermissionMode(sessionId: sessionId),
               let level = PermissionLevel(claudePermissionMode: mode), level != link.permissionLevel {
                store.dispatch(.setCardPermissionLevel(cardId: link.id, level: level))
            }
            if let model = store.state.sessionModels[sessionId], model != link.modelOverride {
                store.dispatch(.setCardModel(cardId: link.id, model: model))
            }
        }

        var sessions = [primary]
        if forgotten { sessions += link.tmuxLink?.extraSessions ?? [] }
        // Programs under the sessions, gathered before tmux goes: a
        // background shell can outlive the pane it started in.
        let programs = sessions.compactMap { panes[$0] }
            .flatMap { ProcessTree.descendants(of: $0, in: table) }
        for session in sessions { try? await tmux.killSession(name: session) }

        var note: String?
        if forgotten {
            let names = programs
                .filter { !["claude", "zsh", "bash", "sh", "fish", "login", "tmux"].contains($0.programName) }
                .map(\.programName)
            let unique = NSOrderedSet(array: names).array as? [String] ?? []
            var parts: [String] = []
            if !unique.isEmpty { parts.append(unique.prefix(3).map { "`\($0)`" }.joined(separator: ", ")) }
            let extras = sessions.count - 1
            if extras > 0 { parts.append("\(extras) terminal\(extras == 1 ? "" : "s")") }
            let what = parts.isEmpty ? "Claude" : parts.joined(separator: " and ")
            note = "Stopped \(what): unused for \(settings.forgottenStopHours)h."
            await ProcessTree.terminate(programs.map(\.pid))
        }
        store.dispatch(.cardRested(cardId: link.id, note: note))
        KanbanCodeLog.info("idle-rest", "card=\(link.id.prefix(12)) \(forgotten ? "stopped, forgotten" : "rests")\(note.map { ": \($0)" } ?? "")")
        if let note, let notifier = platform.notifier {
            try? await notifier.sendNotification(
                title: link.displayTitle, message: note, imageData: nil, cardId: link.id)
        }
    }

    // MARK: - Wake

    /// Starts a resting card again from its transcript, with no dialog, at
    /// its own level, model and service. Its automatic queued prompts go out
    /// once Claude is ready. A card whose session ended another way wakes
    /// the same way when a message is sent to it.
    public func wake(cardId: String) {
        guard let link = store.state.links[cardId], link.sessionLink != nil,
              !wakingCards.contains(cardId), !resumingCards.contains(cardId),
              link.isLaunching != true, !isForeign(cardId)
        else { return }
        if let primary = link.tmuxLink, primary.isShellOnly != true, primary.isPrimaryDead != true,
           store.state.tmuxSessions.contains(primary.sessionName) {
            return
        }
        wakingCards.insert(cardId)
        KanbanCodeLog.info("idle-rest", "waking card=\(cardId.prefix(12))")
        resumeRemoteCard(cardId)
        Task { @MainActor in
            defer { wakingCards.remove(cardId) }
            await sendQueuedPromptsAfterWake(cardId: cardId)
        }
    }

    private func sendQueuedPromptsAfterWake(cardId: String) async {
        // The resume names the new primary and starts it; wait for it.
        var sessionName: String?
        for _ in 0..<240 {
            if let link = store.state.links[cardId], link.isLaunching != true, link.restingSince == nil,
               let name = link.tmuxLink?.sessionName, link.tmuxLink?.isPrimaryDead != true,
               store.state.tmuxSessions.contains(name) {
                sessionName = name
                break
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard let sessionName, let link = store.state.links[cardId] else {
            KanbanCodeLog.warn("idle-rest", "card=\(cardId.prefix(12)) did not come back; its queued prompts wait")
            return
        }
        try? await ImageSender(tmux: tmux).waitForReady(sessionName: sessionName, assistant: link.effectiveAssistant)
        if let first = store.state.links[cardId]?.queuedPrompts?.first(where: \.sendAutomatically) {
            store.dispatch(.sendQueuedPrompt(cardId: cardId, promptId: first.id))
        }
    }

    private nonisolated static func modifiedTime(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// What the idle check needs from each transcript, read off the main
    /// actor: scanning the 2 MB tail of a long session for background tasks
    /// takes about a second, and on the main actor it froze the window once
    /// a minute.
    @concurrent
    private nonisolated static func readTranscripts(
        _ paths: Set<String>
    ) async -> [String: (modified: Date?, openBackgroundTasks: Int)] {
        var out: [String: (modified: Date?, openBackgroundTasks: Int)] = [:]
        for path in paths {
            out[path] = (
                modified: modifiedTime(path),
                openBackgroundTasks: IdleRestPolicy.openBackgroundTasks(
                    transcript: IdleRestPolicy.transcriptTail(path: path))
            )
        }
        return out
    }
}
