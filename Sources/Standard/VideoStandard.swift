import Foundation

/// A video standard (resolution, scan and frame rate) independent of how a device spells it.
///
/// ATEMs say `2160p23.98` and `1080p59.94`. HyperDecks say `2160p23.98`, `4Kp23976`,
/// `1080p23976` or `1080p2997`, depending on model. Both parse to the same value, and
/// `name` is the ATEM spelling, which Nexus shows everywhere.
struct VideoStandard: Hashable, Comparable, CustomStringConvertible {
    /// Active lines: 525/625 for SD, 720, 1080, 2160, 4320.
    let lines: Int
    let interlaced: Bool
    /// Canonical rate: "23.98", "24", "25", "29.97", "30", "50", "59.94", "60".
    let rate: String

    var name: String { "\(lines)\(interlaced ? "i" : "p")\(rate)" }
    var description: String { name }

    /// Parses an ATEM or HyperDeck spelling. Returns nil for SD names and anything else
    /// without a separable resolution and rate.
    init?(_ text: String) {
        let raw = text.replacingOccurrences(of: " ", with: "").lowercased()
        var rest = Substring(raw)
        let lines: Int
        if rest.hasPrefix("4k") { lines = 2160; rest = rest.dropFirst(2) }
        else if rest.hasPrefix("8k") { lines = 4320; rest = rest.dropFirst(2) }
        else {
            let digits = rest.prefix { $0.isNumber }
            guard let value = Int(digits), [720, 1080, 2160, 4320].contains(value) else { return nil }
            lines = value
            rest = rest.dropFirst(digits.count)
        }
        let interlaced: Bool
        if rest.hasPrefix("psf") { interlaced = false; rest = rest.dropFirst(3) }
        else if rest.hasPrefix("p") { interlaced = false; rest = rest.dropFirst() }
        else if rest.hasPrefix("i") { interlaced = true; rest = rest.dropFirst() }
        else { return nil }
        guard let rate = Self.canonicalRate(String(rest)) else { return nil }
        self.lines = lines
        self.interlaced = interlaced
        self.rate = rate
    }

    /// "23976", "23.976", "2398" and "23.98" are all 23.98; "2997" is 29.97; "5994" is 59.94.
    static func canonicalRate(_ text: String) -> String? {
        let digits = text.replacingOccurrences(of: ".", with: "")
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        switch digits {
        case "2398", "23976": return "23.98"
        case "2997": return "29.97"
        case "5994": return "59.94"
        case "24", "25", "30", "50", "60", "48", "4795", "47952": break
        default: return nil
        }
        switch digits {
        case "4795", "47952": return "47.95"
        default: return digits
        }
    }

    /// The first spelling in `options` (a device's own list) that means this standard.
    func spelling(in options: [String]) -> String? {
        options.first { VideoStandard($0) == self }
    }

    private var rateValue: Double { Double(rate) ?? 0 }
    static func < (a: VideoStandard, b: VideoStandard) -> Bool {
        if a.lines != b.lines { return a.lines < b.lines }
        if a.interlaced != b.interlaced { return a.interlaced }
        return a.rateValue < b.rateValue
    }

    /// Standards shown when no device is connected to say what it supports.
    static let common: [VideoStandard] = [
        "1080p23.98", "1080p24", "1080p25", "1080p29.97", "1080p30", "1080p50", "1080p59.94", "1080p60",
        "2160p23.98", "2160p24", "2160p25", "2160p29.97", "2160p30", "2160p50", "2160p59.94", "2160p60",
    ].compactMap(VideoStandard.init)
}

// MARK: - Plan

/// What Nexus knows about one device when the operator reviews a standard change.
struct StandardDevice: Equatable {
    enum Kind: String { case atem = "ATEM", hyperdeck = "HyperDeck" }
    enum Transport: Equatable { case idle, recording, busy(String), unknown }

    var id: String
    var kind: Kind
    var name: String
    var online: Bool
    /// The device's own spelling of its current standard (for a deck, its default standard).
    var current: String?
    /// Spellings the device accepts. ATEM: what the switcher reports. Deck: by model.
    var supported: [String]
    /// HyperDecks only.
    var transport: Transport = .unknown
    /// HyperDecks only: the format the timeline is playing out right now.
    var outputFormat: String?
}

struct StandardPlan: Equatable {
    enum Action: Equatable {
        /// Send this device spelling.
        case change(to: String)
        case unchanged
        case skip(String)
    }

    struct Row: Equatable {
        var device: StandardDevice
        var action: Action
        /// Shown under the row: what else the operator should know.
        var note: String?

        var currentText: String {
            device.current.map { VideoStandard($0)?.name ?? $0 } ?? "unknown"
        }
    }

    var standard: VideoStandard
    var rows: [Row]
    /// Reasons nothing may be sent. Empty when the change can go ahead.
    var blockers: [String]

    var changes: Int { rows.filter { if case .change = $0.action { true } else { false } }.count }
    var canApply: Bool { blockers.isEmpty && changes > 0 }

    /// Builds the review for `standard`. Pure: the sheet shows it, and the switcher builds
    /// it again just before sending, so a deck that started recording meanwhile stops it.
    static func make(_ standard: VideoStandard, devices: [StandardDevice], showLive: Bool) -> StandardPlan {
        var blockers: [String] = []
        if showLive {
            blockers.append("Show Is Live is on. Turn it off in the Surface menu before changing the standard.")
        }
        var rows: [Row] = []
        for device in devices {
            guard device.online else {
                rows.append(Row(device: device, action: .skip("Offline, not changed")))
                continue
            }
            if device.kind == .hyperdeck {
                switch device.transport {
                case .recording:
                    blockers.append("\(device.name) is recording. Stop the record before changing the standard.")
                case .busy(let what):
                    blockers.append("\(device.name) is in \(what). Stop it before changing the standard.")
                case .idle, .unknown:
                    break
                }
            }
            guard let wire = standard.spelling(in: device.supported) else {
                if device.kind == .atem {
                    blockers.append("\(device.name) doesn't support \(standard.name).")
                    rows.append(Row(device: device, action: .skip("Doesn't support \(standard.name)")))
                } else {
                    rows.append(Row(device: device, action: .skip("Doesn't offer \(standard.name), not changed"),
                                    note: "Recording still follows the ATEM feed."))
                }
                continue
            }
            let note: String? = device.kind == .hyperdeck
                ? deckNote(device, standard: standard)
                : nil
            // A deck is only in step when its timeline plays the standard too, not just its default.
            let outputMatches = device.outputFormat.flatMap(VideoStandard.init).map { $0 == standard } ?? true
            if let current = device.current, VideoStandard(current) == standard, outputMatches {
                rows.append(Row(device: device, action: .unchanged, note: note))
            } else {
                rows.append(Row(device: device, action: .change(to: wire), note: note))
            }
        }
        return StandardPlan(standard: standard, rows: rows, blockers: blockers)
    }

    private static func deckNote(_ device: StandardDevice, standard: VideoStandard) -> String {
        var note = "Timeline reloads with \(standard.name) clips. Recording follows the input."
        if let output = device.outputFormat, let playing = VideoStandard(output), playing != standard {
            note = "Plays out \(playing.name) now. " + note
        }
        return note
    }

    /// Standards to offer: those every online ATEM supports, else every online deck, else
    /// the common list. Sorted by resolution, then rate.
    static func choices(devices: [StandardDevice]) -> [VideoStandard] {
        let online = devices.filter(\.online)
        let atems = online.filter { $0.kind == .atem && !$0.supported.isEmpty }
        let pool = atems.isEmpty ? online.filter { !$0.supported.isEmpty } : atems
        guard let first = pool.first else { return VideoStandard.common }
        var shared = Set(first.supported.compactMap(VideoStandard.init))
        for device in pool.dropFirst() { shared.formIntersection(device.supported.compactMap(VideoStandard.init)) }
        return shared.sorted()
    }
}

// MARK: - Result

struct StandardResult: Equatable {
    enum Status: Equatable { case confirmed, unchanged, failed, skipped }
    var device: StandardDevice
    var status: Status
    var detail: String
}
