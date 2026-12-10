import Foundation

/// The protocol's response and async codes this package interprets.
public enum HyperDeckCode {
    public static let syntaxError = 100
    public static let unsupportedParameter = 101
    public static let invalidValue = 102
    public static let unsupported = 103
    public static let diskFull = 104
    public static let noDisk = 105
    public static let diskError = 106
    public static let timelineEmpty = 107
    public static let internalError = 108
    public static let outOfRange = 109
    public static let noInput = 110
    public static let remoteControlDisabled = 111
    public static let clipNotFound = 112
    /// The deck refused this client, usually because its client limit is reached.
    public static let connectionFailed = 120
    public static let authenticationFailed = 121
    public static let authenticationRequired = 122
    public static let invalidState = 150
    public static let invalidCodec = 151
    public static let invalidFormat = 160

    public static let ok = 200
    public static let slotInfo = 202
    public static let deviceInfo = 204
    public static let clipsInfo = 205
    public static let diskList = 206
    public static let transportInfo = 208
    public static let notifyInfo = 209
    public static let remoteInfo = 210
    public static let configuration = 211
    /// Sent after a change (for example file format) that reboots the deck. The connection will close.
    public static let deckRebooting = 213

    public static let connectionInfo = 500
    public static let asyncSlotInfo = 502
    public static let asyncTransportInfo = 508
    public static let asyncRemoteInfo = 510
    public static let asyncConfiguration = 511
    /// The clip list changed (notify: clips).
    public static let asyncClipsInfo = 519
}

public enum HyperDeckTransportStatus: Equatable, Sendable {
    case preview, stopped, play, forward, rewind, jog, shuttle, record
    case unknown(String)

    public init(_ raw: String) {
        switch raw.lowercased() {
        case "preview": self = .preview
        case "stopped": self = .stopped
        case "play": self = .play
        case "forward": self = .forward
        case "rewind": self = .rewind
        case "jog": self = .jog
        case "shuttle": self = .shuttle
        case "record": self = .record
        default: self = .unknown(raw)
        }
    }

    public var isRecording: Bool { self == .record }
}

public enum HyperDeckSlotStatus: Equatable, Sendable {
    case empty, mounting, error, mounted
    case unknown(String)

    public init(_ raw: String) {
        switch raw.lowercased() {
        case "empty": self = .empty
        case "mounting": self = .mounting
        case "error": self = .error
        case "mounted": self = .mounted
        default: self = .unknown(raw)
        }
    }
}

/// A partial transport update: only the fields present in the response are set,
/// so a notify that carries one field never clears the others.
public struct HyperDeckTransportUpdate: Equatable, Sendable {
    public var status: HyperDeckTransportStatus?
    public var speed: Int?
    public var slotID: Int?
    public var clipID: Int?
    public var singleClip: Bool?
    public var loop: Bool?
    public var displayTimecode: String?
    public var timecode: String?
    public var videoFormat: String?
    public var inputVideoFormat: String?

    public init() {}

    /// Reads a 208 or 508 response. Ignores fields it does not know.
    public init(_ response: HyperDeckResponse) {
        for field in response.fields {
            let value = field.value
            switch field.key.lowercased() {
            case "status": status = HyperDeckTransportStatus(value)
            case "speed": speed = Int(value)
            case "slot id": slotID = Int(value)
            case "clip id": clipID = Int(value)
            case "single clip": singleClip = HyperDeckValue.bool(value)
            case "loop": loop = HyperDeckValue.bool(value)
            case "display timecode": displayTimecode = value
            case "timecode": timecode = value
            case "video format": videoFormat = value
            case "input video format": inputVideoFormat = value
            default: break
            }
        }
    }
}

public struct HyperDeckSlotUpdate: Equatable, Sendable {
    public var slotID: Int?
    public var status: HyperDeckSlotStatus?
    public var volumeName: String?
    /// Recording time remaining, in seconds.
    public var recordingTime: Int?
    public var videoFormat: String?

    public init() {}

    /// Reads a 202 or 502 response. Its `status` is the *media* status, never transport.
    public init(_ response: HyperDeckResponse) {
        for field in response.fields {
            let value = field.value
            switch field.key.lowercased() {
            case "slot id": slotID = Int(value)
            case "status": status = HyperDeckSlotStatus(value)
            case "volume name": volumeName = value
            case "recording time": recordingTime = Int(value)
            case "video format": videoFormat = value
            default: break
            }
        }
    }
}

public struct HyperDeckDeviceInfo: Equatable, Sendable {
    public var protocolVersion: String?
    public var model: String?
    public var uniqueID: String?
    public var slotCount: Int?
    public var softwareVersion: String?

    public init() {}

    /// Reads a 204 device info or 500 connection info response.
    public init(_ response: HyperDeckResponse) {
        for field in response.fields {
            let value = field.value
            switch field.key.lowercased() {
            case "protocol version": protocolVersion = value
            case "model": model = value
            case "unique id": uniqueID = value
            case "slot count": slotCount = Int(value)
            case "software version": softwareVersion = value
            default: break
            }
        }
    }
}

public struct HyperDeckRemoteInfo: Equatable, Sendable {
    public var enabled: Bool?
    public var override: Bool?

    public init(_ response: HyperDeckResponse) {
        enabled = response.value("enabled").flatMap(HyperDeckValue.bool)
        override = response.value("override").flatMap(HyperDeckValue.bool)
    }
}

public struct HyperDeckClip: Equatable, Sendable {
    public var id: Int
    public var name: String
    public var startTimecode: String?
    public var duration: String?

    public init(id: Int, name: String, startTimecode: String? = nil, duration: String? = nil) {
        self.id = id
        self.name = name
        self.startTimecode = startTimecode
        self.duration = duration
    }

    /// Reads a 205 `clips info` response in response version 1:
    /// `{id}: {name} {start timecode} {duration}`. Names may contain spaces,
    /// so the two timecodes are taken from the end of the line.
    public static func list(from response: HyperDeckResponse) -> [HyperDeckClip] {
        response.fields.compactMap { field in
            guard let id = Int(field.key) else { return nil }
            var parts = field.value.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            var duration: String?
            var start: String?
            if let last = parts.last, HyperDeckValue.isTimecode(last) {
                duration = parts.removeLast()
                if let previous = parts.last, HyperDeckValue.isTimecode(previous) {
                    start = parts.removeLast()
                }
            }
            return HyperDeckClip(id: id, name: parts.joined(separator: " "), startTimecode: start, duration: duration)
        }
    }
}

public enum HyperDeckValue {
    public static func bool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    /// `HH:MM:SS:FF` or `HH:MM:SS;FF` (drop frame).
    public static func isTimecode(_ value: String) -> Bool {
        let parts = value.split(whereSeparator: { $0 == ":" || $0 == ";" })
        return parts.count == 4 && parts.allSatisfy { $0.count == 2 && $0.allSatisfy(\.isNumber) }
    }
}
