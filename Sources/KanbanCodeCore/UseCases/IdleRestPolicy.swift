import Foundation

/// Decides when a card's Claude stops to save memory, the way a chat app
/// keeps most conversations saved rather than running: a card that finished
/// its turn and sat idle rests, and starts again from its transcript when
/// it is used. A card nobody touched for hours stops even with background
/// programs running (a forgotten dev server), since those cost memory for
/// nothing.
///
/// Nothing that would lose work stops: a pending question or permission
/// prompt, a running Task subagent or child card, a background task Claude
/// started (until the forgotten limit), a queued prompt, the card the user
/// is looking at, or a card marked Keep running.
public enum IdleRestPolicy {
    public enum Decision: Equatable, Sendable {
        case keep
        /// Stop Claude; extra terminals and their programs stay.
        case rest
        /// Stop Claude, the background programs under it and the card's
        /// extra terminals: nobody used the card for the forgotten limit.
        case stopForgotten
    }

    public struct Input: Sendable {
        public var link: Link
        /// The session's activity (`AppState.activityMap`).
        public var activity: ActivityState?
        /// A question, plan or permission prompt waits on the user.
        public var hasOpenAttention: Bool
        /// The newest hook event or transcript write of the session.
        public var lastSessionActivity: Date?
        /// The newest keypress or attach in any of the card's terminals.
        public var lastTerminalUse: Date?
        /// Background tasks Claude started that have not finished.
        public var openBackgroundTasks: Int
        /// A child card (`parentCardId`) is working.
        public var childWorking: Bool
        /// The card is open in front of the user.
        public var isSelected: Bool
        /// The primary session is a live local tmux session (not rush, a
        /// machine or a peer, which rest their own way).
        public var isLocalTmux: Bool

        public init(link: Link, activity: ActivityState?, hasOpenAttention: Bool, lastSessionActivity: Date?,
                    lastTerminalUse: Date?, openBackgroundTasks: Int, childWorking: Bool, isSelected: Bool,
                    isLocalTmux: Bool) {
            self.link = link
            self.activity = activity
            self.hasOpenAttention = hasOpenAttention
            self.lastSessionActivity = lastSessionActivity
            self.lastTerminalUse = lastTerminalUse
            self.openBackgroundTasks = openBackgroundTasks
            self.childWorking = childWorking
            self.isSelected = isSelected
            self.isLocalTmux = isLocalTmux
        }
    }

    public static func decide(_ input: Input, settings: IdleRestSettings, now: Date = .now) -> Decision {
        let link = input.link
        guard input.isLocalTmux,
              link.keepRunning != true,
              link.restingSince == nil,
              link.isLaunching != true,
              link.sessionLink != nil,
              !input.isSelected,
              !input.hasOpenAttention,
              !input.childWorking,
              input.activity != .activelyWorking,
              !(link.queuedPrompts ?? []).contains(where: \.sendAutomatically)
        else { return .keep }

        let lastUse = [input.lastSessionActivity, input.lastTerminalUse, link.lastOpenedAt]
            .compactMap { $0 }.max() ?? link.updatedAt
        let idle = now.timeIntervalSince(lastUse)

        if settings.forgottenStopHours > 0, idle >= TimeInterval(settings.forgottenStopHours) * 3600 {
            return .stopForgotten
        }
        let sessionIdle = now.timeIntervalSince(input.lastSessionActivity ?? lastUse)
        if settings.restAfterMinutes > 0,
           input.openBackgroundTasks == 0,
           input.activity == .needsAttention || input.activity == .idleWaiting,
           sessionIdle >= TimeInterval(settings.restAfterMinutes) * 60,
           idle >= TimeInterval(settings.restAfterMinutes) * 60 {
            return .rest
        }
        return .keep
    }

    /// Background tasks a transcript started and has not reported finished:
    /// "running in background with ID: X" without a later
    /// `<task-notification>` for X whose status is final.
    public static func openBackgroundTasks(transcript: String) -> Int {
        var open = Set<String>()
        let started = /running in background with ID: ([A-Za-z0-9_-]+)/
        for match in transcript.matches(of: started) { open.insert(String(match.1)) }
        let finished = /<task-id>([A-Za-z0-9_-]+)<\/task-id>[\s\S]{0,4000}?<status>(completed|failed|killed|stopped)<\/status>/
        for match in transcript.matches(of: finished) { open.remove(String(match.1)) }
        return open.count
    }

    /// The tail of a transcript, enough for the background tasks of the
    /// last turns without reading a long session whole.
    public static func transcriptTail(path: String, bytes: UInt64 = 2 * 1024 * 1024) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        let size = handle.seekToEndOfFile()
        handle.seek(toFileOffset: size > bytes ? size - bytes : 0)
        return String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
    }
}
