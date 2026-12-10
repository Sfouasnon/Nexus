import Foundation

/// Nexus's troubleshooting log: a plain-text, timestamped record of what the hardware did
/// (connects, drops, reconnects, routes, operator errors, network changes) that Stephen can
/// export from the Nexus menu and send to whoever is helping.
///
/// Files live in `~/Library/Logs/Nexus/` so Console.app can open them too. `nexus.log` is
/// current; it rolls to `nexus.1.log` … `nexus.<keep>.log` at `maxBytes`. Writes happen on
/// one serial queue, so any thread may log. Foundation only: Tests/Diagnostics compiles it
/// on its own.
final class NexusLog: @unchecked Sendable {
    enum Level: String, Sendable {
        case info = "INFO "
        case warn = "WARN "
        case error = "ERROR"
    }

    static let shared = NexusLog(directory: NexusLog.defaultDirectory)

    static var defaultDirectory: URL {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        return library.appendingPathComponent("Logs/Nexus", isDirectory: true)
    }

    let directory: URL
    let maxBytes: Int
    let keep: Int
    private let queue = DispatchQueue(label: "nexus.log")
    private var handle: FileHandle?
    private var size = 0
    private let clock: @Sendable () -> Date

    init(directory: URL, maxBytes: Int = 5_000_000, keep: Int = 3,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.keep = max(1, keep)
        self.clock = clock
    }

    var currentFile: URL { directory.appendingPathComponent("nexus.log") }

    /// Every log file, oldest first.
    var files: [URL] {
        let rolled = (1...keep).reversed().map { directory.appendingPathComponent("nexus.\($0).log") }
        return (rolled + [currentFile]).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func info(_ message: String, device: String? = nil) { write(.info, message, device: device) }
    func warn(_ message: String, device: String? = nil) { write(.warn, message, device: device) }
    func error(_ message: String, device: String? = nil) { write(.error, message, device: device) }

    func write(_ level: Level, _ message: String, device: String? = nil) {
        let line = Self.format(date: clock(), level: level, device: device, message: message)
        queue.async { self.append(line) }
    }

    /// Blocks until every line logged so far is on disk.
    func flush() { queue.sync { try? handle?.synchronize() } }

    static func format(date: Date, level: Level, device: String?, message: String) -> String {
        let tag = device.map { "[\($0)] " } ?? ""
        // One record per line, whatever the message holds.
        let flat = message.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " | ")
        return "\(timestamp(date))  \(level.rawValue)  \(tag)\(flat)\n"
    }

    static func timestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS xx"
        return f.string(from: date)
    }

    /// "4.2 s", "3m 07s", "1h 02m 03s".
    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return String(format: "%.1f s", max(0, seconds)) }
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%dh %02dm %02ds", h, m, s) : String(format: "%dm %02ds", m, s)
    }

    /// Writes one text file: `header`, then every log file oldest first, then `extras`
    /// (title, contents) sections. Returns the number of bytes written.
    @discardableResult
    func export(to url: URL, header: String, extras: [(String, String)] = []) throws -> Int {
        flush()
        var out = header
        if !out.hasSuffix("\n") { out += "\n" }
        for file in files {
            out += "\n===== \(file.lastPathComponent) =====\n"
            out += (try? String(contentsOf: file, encoding: .utf8)) ?? "(unreadable)\n"
        }
        if files.isEmpty { out += "\n(no log lines yet)\n" }
        for (title, body) in extras {
            out += "\n===== \(title) =====\n" + body
            if !body.hasSuffix("\n") { out += "\n" }
        }
        let data = Data(out.utf8)
        try data.write(to: url, options: .atomic)
        return data.count
    }

    // MARK: - Queue-only

    private func append(_ line: String) {
        let data = Data(line.utf8)
        if handle == nil { open() }
        if size + data.count > maxBytes, size > 0 {
            roll()
            open()
        }
        guard let handle else { return }
        handle.write(data)
        size += data.count
    }

    private func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: currentFile.path) { fm.createFile(atPath: currentFile.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: currentFile)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func roll() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        func rolled(_ n: Int) -> URL { directory.appendingPathComponent("nexus.\(n).log") }
        try? fm.removeItem(at: rolled(keep))
        if keep > 1 {
            for n in (1..<keep).reversed() where fm.fileExists(atPath: rolled(n).path) {
                try? fm.moveItem(at: rolled(n), to: rolled(n + 1))
            }
        }
        try? fm.moveItem(at: currentFile, to: rolled(1))
    }
}

/// Turns a device's polled connection state into log events: first connect, drops (with how
/// long the link was up), reconnects (with how long it was down), and a per-device drop count.
/// Pure, so it's tested without hardware.
struct ConnectionTracker {
    enum State: String { case offline = "Offline", connecting = "Connecting", connected = "Connected", demo = "Demo" }

    struct Event: Equatable {
        let level: NexusLog.Level
        let message: String
    }

    private struct Entry {
        var state: State
        var since: Date
        var everConnected: Bool
        var drops: Int
        var downSince: Date?
    }

    private var entries: [String: Entry] = [:]

    /// Feeds the latest state of `key`. Returns what to log, or nil when nothing changed.
    mutating func update(_ key: String, state: State, address: String, at now: Date) -> Event? {
        let target = address.isEmpty ? "" : " \(address)"
        guard var entry = entries[key] else {
            entries[key] = Entry(state: state, since: now, everConnected: state == .connected, drops: 0)
            switch state {
            case .connected: return Event(level: .info, message: "Connected to\(target)")
            case .connecting: return Event(level: .info, message: "Connecting to\(target)")
            case .demo: return Event(level: .info, message: "Demo mode")
            case .offline: return nil
            }
        }
        guard entry.state != state else { return nil }
        let held = NexusLog.duration(now.timeIntervalSince(entry.since))
        let previous = entry.state
        let event: Event?
        switch (previous, state) {
        case (.connected, .connecting):
            entry.drops += 1
            event = Event(level: .warn, message: "Connection lost to\(target) after \(held) up; reconnecting (drop #\(entry.drops) this session)")
        case (.connected, .offline):
            entry.drops += 1
            event = Event(level: .warn, message: "Disconnected from\(target) after \(held) up (drop #\(entry.drops) this session)")
        case (_, .connected):
            // A reconnect measures the outage from the moment the link went down, not from the
            // last connecting/offline flip.
            let down = entry.everConnected ? NexusLog.duration(now.timeIntervalSince(entry.downSince ?? entry.since)) : nil
            event = Event(level: .info, message: down.map { "Reconnected to\(target) after \($0) down" } ?? "Connected to\(target)")
            entry.everConnected = true
        case (.offline, .connecting):
            event = Event(level: .info, message: "Connecting to\(target)")
        case (.connecting, .offline):
            event = Event(level: entry.everConnected ? .warn : .info,
                          message: entry.everConnected ? "Gave up reconnecting to\(target); offline" : "Could not connect to\(target); offline")
        default:
            event = Event(level: .info, message: "\(previous.rawValue) → \(state.rawValue)")
        }
        if previous == .connected { entry.downSince = now }
        if state == .connected { entry.downSince = nil }
        entry.state = state
        entry.since = now
        entries[key] = entry
        return event
    }

    func drops(_ key: String) -> Int { entries[key]?.drops ?? 0 }

    mutating func forget(_ key: String) { entries[key] = nil }
}
