import Foundation
import Testing

@testable import KanbanCodeCore

@Suite("Idle cards rest")
struct IdleRestTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private let settings = IdleRestSettings(restAfterMinutes: 30, forgottenStopHours: 24)

    private func link(idleFor seconds: TimeInterval) -> Link {
        var link = Link(id: "card_a", name: "A", projectPath: "/p")
        link.sessionLink = SessionLink(sessionId: "sid-a", sessionPath: "/p/sid-a.jsonl")
        link.tmuxLink = TmuxLink(sessionName: "claude-sid-a")
        link.updatedAt = now.addingTimeInterval(-seconds)
        link.lastOpenedAt = now.addingTimeInterval(-seconds)
        return link
    }

    private func input(
        _ link: Link, activity: ActivityState? = .needsAttention, idleFor seconds: TimeInterval,
        terminalUse: TimeInterval? = nil, attention: Bool = false, background: Int = 0,
        child: Bool = false, selected: Bool = false, local: Bool = true
    ) -> IdleRestPolicy.Input {
        IdleRestPolicy.Input(
            link: link, activity: activity, hasOpenAttention: attention,
            lastSessionActivity: now.addingTimeInterval(-seconds),
            lastTerminalUse: terminalUse.map { now.addingTimeInterval(-$0) },
            openBackgroundTasks: background, childWorking: child, isSelected: selected, isLocalTmux: local)
    }

    private func decide(_ input: IdleRestPolicy.Input) -> IdleRestPolicy.Decision {
        IdleRestPolicy.decide(input, settings: settings, now: now)
    }

    @Test func aCardThatFinishedItsTurnRestsAfterTheLimit() {
        #expect(decide(input(link(idleFor: 31 * 60), idleFor: 31 * 60)) == .rest)
        #expect(decide(input(link(idleFor: 29 * 60), idleFor: 29 * 60)) == .keep)
        #expect(decide(input(link(idleFor: 31 * 60), activity: .idleWaiting, idleFor: 31 * 60)) == .rest)
    }

    @Test func nothingThatWouldLoseWorkRests() {
        let idle: TimeInterval = 3600
        let card = link(idleFor: idle)
        #expect(decide(input(card, idleFor: idle, attention: true)) == .keep)
        #expect(decide(input(card, activity: .activelyWorking, idleFor: idle)) == .keep)
        #expect(decide(input(card, idleFor: idle, child: true)) == .keep)
        #expect(decide(input(card, idleFor: idle, background: 1)) == .keep)
        #expect(decide(input(card, idleFor: idle, selected: true)) == .keep)
        #expect(decide(input(card, idleFor: idle, local: false)) == .keep)
        #expect(decide(input(card, idleFor: idle, terminalUse: 60)) == .keep)

        var queued = card
        queued.queuedPrompts = [QueuedPrompt(body: "next", sendAutomatically: true)]
        #expect(decide(input(queued, idleFor: idle)) == .keep)
        var kept = card
        kept.keepRunning = true
        #expect(decide(input(kept, idleFor: 48 * 3600)) == .keep)
        var resting = card
        resting.restingSince = now
        #expect(decide(input(resting, idleFor: idle)) == .keep)
    }

    @Test func aForgottenCardStopsEvenWithBackgroundTasks() {
        let day: TimeInterval = 24 * 3600 + 60
        #expect(decide(input(link(idleFor: day), idleFor: day, background: 2)) == .stopForgotten)
        // A keypress in a terminal is use.
        #expect(decide(input(link(idleFor: day), idleFor: day, terminalUse: 600, background: 2)) == .keep)
        // Waiting on the user is never forgotten work to throw away.
        #expect(decide(input(link(idleFor: day), idleFor: day, attention: true)) == .keep)
    }

    @Test func zeroTurnsALimitOff() {
        let off = IdleRestSettings(restAfterMinutes: 0, forgottenStopHours: 0)
        #expect(IdleRestPolicy.decide(input(link(idleFor: 72 * 3600), idleFor: 72 * 3600), settings: off, now: now) == .keep)
    }

    @Test func backgroundTasksCountUntilTheirNotification() {
        let started = #"{"content":"Command running in background with ID: b6ksib48p. Output is being written to: /tmp/x"}"#
        let other = #"{"content":"Command running in background with ID: bq2."}"#
        let done = #"{"content":"<task-notification>\n<task-id>b6ksib48p</task-id>\n<status>completed</status>"}"#
        #expect(IdleRestPolicy.openBackgroundTasks(transcript: started) == 1)
        #expect(IdleRestPolicy.openBackgroundTasks(transcript: started + "\n" + other) == 2)
        #expect(IdleRestPolicy.openBackgroundTasks(transcript: [started, other, done].joined(separator: "\n")) == 1)
    }

    @Test func restingKeepsExtrasAndAMessageWakesTheCard() {
        var state = AppState()
        var card = link(idleFor: 3600)
        card.tmuxLink = TmuxLink(sessionName: "claude-sid-a", extraSessions: ["claude-sid-a-sh1", "gone"])
        state.links[card.id] = card
        state.tmuxSessions = ["claude-sid-a", "claude-sid-a-sh1"]

        _ = Reducer.reduce(state: &state, action: .cardRested(cardId: card.id, note: nil))
        let rested = state.links[card.id]!
        #expect(rested.restingSince != nil)
        #expect(rested.tmuxLink?.isPrimaryDead == true)
        #expect(rested.tmuxLink?.extraSessions == ["claude-sid-a-sh1"])
        #expect(CardSessionStatus.of(link: rested, moving: nil, report: nil, machineState: nil) == .resting)

        let prompt = QueuedPrompt(body: "hi", sendAutomatically: false)
        state.links[card.id]?.queuedPrompts = [prompt]
        let effects = Reducer.reduce(state: &state, action: .sendQueuedPrompt(cardId: card.id, promptId: prompt.id))
        #expect(state.links[card.id]?.queuedPrompts?.first?.sendAutomatically == true)
        #expect(effects.contains { if case .wakeCard(let id) = $0 { return id == card.id } else { return false } })
        #expect(!effects.contains { if case .sendPromptToTmux = $0 { return true } else { return false } })

        _ = Reducer.reduce(state: &state, action: .resumeCard(cardId: card.id))
        #expect(state.links[card.id]?.restingSince == nil)
    }

    @Test func aResumeReplacesOnlyTheClaudeSession() {
        let sid = "abcdef12-3456"
        #expect(LaunchSession.isStalePrimary("claude-abcdef12", sessionId: sid, sessionName: "claude-abcdef12"))
        #expect(LaunchSession.isStalePrimary("project-abcdef12", sessionId: sid, sessionName: "claude-abcdef12"))
        #expect(!LaunchSession.isStalePrimary("claude-abcdef12-sh1", sessionId: sid, sessionName: "claude-abcdef12"))
        #expect(!LaunchSession.isStalePrimary("claude-abcdef12-sh12", sessionId: sid, sessionName: "claude-abcdef12"))
        #expect(!LaunchSession.isStalePrimary("other", sessionId: sid, sessionName: "claude-abcdef12"))
    }

    @Test func permissionModesMapToLevels() {
        #expect(PermissionLevel(claudePermissionMode: "acceptEdits") == .acceptEdits)
        #expect(PermissionLevel(claudePermissionMode: "default") == .ask)
        #expect(PermissionLevel(claudePermissionMode: "bypassPermissions") == .bypass)
        #expect(PermissionLevel(claudePermissionMode: "plan") == nil)
    }

    @Test func theHookEventsFileGivesTheLastMode() throws {
        let home = NSTemporaryDirectory() + "idle-rest-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        try """
        {"sessionId":"s1","event":"UserPromptSubmit","timestamp":"2026-01-01T00:00:00Z","permissionMode":"auto"}
        {"sessionId":"s2","event":"Stop","timestamp":"2026-01-01T00:00:01Z","permissionMode":"bypassPermissions"}
        {"sessionId":"s1","event":"Stop","timestamp":"2026-01-01T00:00:02Z","permissionMode":"acceptEdits"}
        {"sessionId":"s1","event":"Notification","timestamp":"2026-01-01T00:00:03Z"}

        """.write(toFile: home + "/hook-events.jsonl", atomically: true, encoding: .utf8)
        #expect(HookEventStore.lastPermissionMode(sessionId: "s1", basePath: home) == "acceptEdits")
        #expect(HookEventStore.lastPermissionMode(sessionId: "s2", basePath: home) == "bypassPermissions")
        #expect(HookEventStore.lastPermissionMode(sessionId: "s3", basePath: home) == nil)
    }

    @Test func processTreeParsesPsAndWalksChildren() {
        let table = ProcessTree.parse("""
              10     1  1000 01-02:03:04 /bin/zsh -l
              11    10  2048      05:06 /opt/homebrew/bin/pnpm dev
              12    11  4096   01:02:03 node vite
              20     1   100      00:01 /usr/bin/other
            """)
        #expect(table.count == 4)
        #expect(table[0].elapsedSeconds == 86_400 + 2 * 3600 + 3 * 60 + 4)
        #expect(table[1].elapsedSeconds == 5 * 60 + 6)
        #expect(table[1].programName == "pnpm")
        #expect(ProcessTree.descendants(of: 10, in: table).map(\.pid) == [11, 12])
    }
}
