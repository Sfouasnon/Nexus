import Foundation

/// A command for the HyperDeck Ethernet Protocol.
///
/// Every command the app sends is built here, so its spelling is tested in one place.
/// `wireText` is the line to send, without the line ending; `wireData` adds `\r\n`.
public struct HyperDeckCommand: Equatable, Sendable, CustomStringConvertible {
    public var name: String
    public var parameters: [HyperDeckField]

    public init(_ name: String, _ parameters: [HyperDeckField] = []) {
        self.name = name
        self.parameters = parameters
    }

    public var wireText: String {
        guard !parameters.isEmpty else { return name }
        let body = parameters.map { "\($0.key): \($0.value)" }.joined(separator: " ")
        return "\(name): \(body)"
    }

    public var wireData: Data { Data((wireText + "\r\n").utf8) }
    public var description: String { wireText }

    // MARK: Queries

    public static let ping = HyperDeckCommand("ping")
    public static let deviceInfo = HyperDeckCommand("device info")
    public static let transportInfo = HyperDeckCommand("transport info")
    public static let remoteInfo = HyperDeckCommand("remote")
    public static let configurationInfo = HyperDeckCommand("configuration")
    public static let clipsGet = HyperDeckCommand("clips get")

    public static func slotInfo(_ slotID: Int? = nil) -> HyperDeckCommand {
        guard let slotID else { return HyperDeckCommand("slot info") }
        return HyperDeckCommand("slot info", [.init("slot id", "\(slotID)")])
    }

    // MARK: Session

    /// Bypasses a deck whose remote control is disabled, for this connection only.
    /// Deliberately the only remote command offered: `remote: enable` changes the
    /// deck's own setting for every client, which this app must never do.
    public static func remoteOverride(_ enabled: Bool) -> HyperDeckCommand {
        HyperDeckCommand("remote", [.init("override", "\(enabled)")])
    }

    /// The deck closes the connection if this client sends nothing for `seconds`.
    public static func watchdog(seconds: Int) -> HyperDeckCommand {
        HyperDeckCommand("watchdog", [.init("period", "\(seconds)")])
    }

    public enum NotifyTopic: String, CaseIterable, Sendable {
        case transport, slot, remote, configuration
        case displayTimecode = "display timecode"
        case timelinePosition = "timeline position"
        case clips, disk
    }

    public static func notify(_ topics: [NotifyTopic], enabled: Bool = true) -> HyperDeckCommand {
        HyperDeckCommand("notify", topics.map { .init($0.rawValue, "\(enabled)") })
    }

    // MARK: Transport

    public static let stop = HyperDeckCommand("stop")

    /// `speed` is percent of normal, -5000...5000.
    public static func play(speed: Int? = nil, loop: Bool? = nil, singleClip: Bool? = nil) -> HyperDeckCommand {
        var parameters: [HyperDeckField] = []
        if let speed { parameters.append(.init("speed", "\(clampSpeed(speed))")) }
        if let loop { parameters.append(.init("loop", "\(loop)")) }
        if let singleClip { parameters.append(.init("single clip", "\(singleClip)")) }
        return HyperDeckCommand("play", parameters)
    }

    public static func record(name: String? = nil) -> HyperDeckCommand {
        guard let name, !name.isEmpty else { return HyperDeckCommand("record") }
        return HyperDeckCommand("record", [.init("name", sanitized(name))])
    }

    public static func shuttle(speed: Int) -> HyperDeckCommand {
        HyperDeckCommand("shuttle", [.init("speed", "\(clampSpeed(speed))")])
    }

    /// Jog is by timecode in this protocol. `offset` is signed: `+00:00:00:01`.
    public static func jog(to timecode: String) -> HyperDeckCommand {
        HyperDeckCommand("jog", [.init("timecode", timecode)])
    }

    public static func jog(frames: Int) -> HyperDeckCommand {
        let sign = frames < 0 ? "-" : "+"
        return jog(to: sign + String(format: "00:00:00:%02d", min(abs(frames), 99)))
    }

    public enum ClipTarget: Equatable, Sendable {
        case id(Int)
        case relative(Int)
        case start
        case end
    }

    public static func gotoClip(_ target: ClipTarget) -> HyperDeckCommand {
        let value: String
        switch target {
        case .id(let id): value = "\(id)"
        case .relative(let offset): value = offset < 0 ? "\(offset)" : "+\(offset)"
        case .start: value = "start"
        case .end: value = "end"
        }
        return HyperDeckCommand("goto", [.init("clip id", value)])
    }

    public static func gotoTimecode(_ timecode: String) -> HyperDeckCommand {
        HyperDeckCommand("goto", [.init("timecode", timecode)])
    }

    public static func slotSelect(_ slotID: Int) -> HyperDeckCommand {
        HyperDeckCommand("slot select", [.init("slot id", "\(slotID)")])
    }

    /// Loads the clips of one video format into the timeline (the deck rescans).
    public static func slotSelect(videoFormat: String) -> HyperDeckCommand {
        HyperDeckCommand("slot select", [.init("video format", sanitized(videoFormat))])
    }

    // MARK: Configuration

    /// One `configuration:` setting, for example `("default standard", "2160p23.98")`.
    /// A `file format` change can reboot the deck (213) and drop every client.
    public static func configure(_ key: String, _ value: String) -> HyperDeckCommand {
        HyperDeckCommand("configuration", [.init(key, sanitized(value))])
    }

    // MARK: Helpers

    static func clampSpeed(_ speed: Int) -> Int { max(-5000, min(5000, speed)) }

    /// Values travel on one line; a newline would split the command.
    static func sanitized(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }
}
