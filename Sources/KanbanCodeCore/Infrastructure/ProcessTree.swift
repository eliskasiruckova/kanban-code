import Foundation

/// The processes of this machine and how they nest, from `ps`, and the
/// tmux panes they run under: what a card's session runs besides Claude
/// (a dev server, a test watcher) and what runs outside every card.
public enum ProcessTree {
    public struct Record: Sendable, Equatable {
        public let pid: Int32
        public let ppid: Int32
        public let rssKB: Int
        /// Seconds since the process started.
        public let elapsedSeconds: Int
        public let command: String

        public init(pid: Int32, ppid: Int32, rssKB: Int, elapsedSeconds: Int, command: String) {
            self.pid = pid
            self.ppid = ppid
            self.rssKB = rssKB
            self.elapsedSeconds = elapsedSeconds
            self.command = command
        }

        /// The program's name: `pnpm` for `/opt/homebrew/bin/pnpm dev`.
        public var programName: String {
            let first = command.split(separator: " ").first.map(String.init) ?? command
            return (first as NSString).lastPathComponent
        }
    }

    /// Every process of this machine.
    public static func table() -> [Record] {
        guard let out = run("/bin/ps", ["-axo", "pid=,ppid=,rss=,etime=,command="]) else { return [] }
        return parse(out)
    }

    static func parse(_ out: String) -> [Record] {
        out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 5,
                  let pid = Int32(parts[0]), let ppid = Int32(parts[1]), let rss = Int(parts[2]),
                  let elapsed = elapsedSeconds(String(parts[3]))
            else { return nil }
            return Record(pid: pid, ppid: ppid, rssKB: rss, elapsedSeconds: elapsed,
                          command: parts[4...].joined(separator: " "))
        }
    }

    /// `ps` etime: `[[dd-]hh:]mm:ss`.
    static func elapsedSeconds(_ etime: String) -> Int? {
        var days = 0
        var rest = Substring(etime)
        if let dash = rest.firstIndex(of: "-") {
            guard let d = Int(rest[..<dash]) else { return nil }
            days = d
            rest = rest[rest.index(after: dash)...]
        }
        let fields = rest.split(separator: ":").map { Int($0) }
        guard !fields.isEmpty, fields.allSatisfy({ $0 != nil }) else { return nil }
        let values = fields.compactMap { $0 }
        var seconds = 0
        for value in values { seconds = seconds * 60 + value }
        return days * 86_400 + seconds
    }

    /// The processes under `root`, `root` excluded, nearest first.
    public static func descendants(of root: Int32, in table: [Record]) -> [Record] {
        var children: [Int32: [Record]] = [:]
        for record in table { children[record.ppid, default: []].append(record) }
        var out: [Record] = []
        var queue = children[root] ?? []
        var seen = Set<Int32>([root])
        while !queue.isEmpty {
            let record = queue.removeFirst()
            guard seen.insert(record.pid).inserted else { continue }
            out.append(record)
            queue.append(contentsOf: children[record.pid] ?? [])
        }
        return out
    }

    /// The pid of each tmux session's first pane, by session name.
    public static func panePids(tmux: String? = ShellCommand.findExecutable("tmux")) -> [String: Int32] {
        guard let tmux, let out = run(tmux, ["list-panes", "-a", "-F", "#{session_name}\t#{pane_pid}"]) else { return [:] }
        var pids: [String: Int32] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard parts.count == 2, let pid = Int32(parts[1]), pids[String(parts[0])] == nil else { continue }
            pids[String(parts[0])] = pid
        }
        return pids
    }

    /// When someone last used each tmux session: the newest keypress of a
    /// client attached to it, else when it was last attached. Output a
    /// program writes (a dev server's log) does not count.
    public static func lastUse(tmux: String? = ShellCommand.findExecutable("tmux")) -> [String: Date] {
        guard let tmux else { return [:] }
        var use: [String: Date] = [:]
        func note(_ session: String, _ epoch: String) {
            guard let seconds = TimeInterval(epoch), seconds > 0 else { return }
            let date = Date(timeIntervalSince1970: seconds)
            if date > (use[session] ?? .distantPast) { use[session] = date }
        }
        if let out = run(tmux, ["list-sessions", "-F", "#{session_name}\t#{session_last_attached}"]) {
            for line in out.split(separator: "\n") {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                if parts.count == 2 { note(String(parts[0]), String(parts[1])) }
            }
        }
        if let out = run(tmux, ["list-clients", "-F", "#{client_session}\t#{client_activity}"]) {
            for line in out.split(separator: "\n") {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                if parts.count == 2 { note(String(parts[0]), String(parts[1])) }
            }
        }
        return use
    }

    /// Ends `pids`: SIGTERM, then SIGKILL for those still alive after `grace`.
    public static func terminate(_ pids: [Int32], grace: Duration = .seconds(10)) async {
        let alive = pids.filter { $0 > 1 && kill($0, 0) == 0 }
        guard !alive.isEmpty else { return }
        for pid in alive { kill(pid, SIGTERM) }
        try? await Task.sleep(for: grace)
        for pid in alive where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    private static func run(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        defer { try? pipe.fileHandleForReading.close() }
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
        } catch {
            return nil
        }
    }
}
