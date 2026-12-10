import Foundation
import Observation

/// Transport state with every field the deck has reported so far.
public struct HyperDeckTransportState: Equatable, Sendable {
    public var status: HyperDeckTransportStatus = .unknown("")
    public var speed = 0
    public var slotID: Int?
    public var clipID: Int?
    public var singleClip = false
    public var loop = false
    public var displayTimecode = "--:--:--:--"
    public var videoFormat: String?
    public var inputVideoFormat: String?

    public init() {}

    public mutating func apply(_ update: HyperDeckTransportUpdate) {
        if let value = update.status { status = value }
        if let value = update.speed { speed = value }
        if let value = update.slotID { slotID = value }
        if let value = update.clipID { clipID = value }
        if let value = update.singleClip { singleClip = value }
        if let value = update.loop { loop = value }
        if let value = update.displayTimecode ?? update.timecode { displayTimecode = value }
        if let value = update.videoFormat { videoFormat = value }
        if let value = update.inputVideoFormat { inputVideoFormat = value }
    }
}

public struct HyperDeckSlotState: Equatable, Sendable {
    public var status: HyperDeckSlotStatus = .unknown("")
    public var volumeName: String?
    public var recordingTime: Int?
    public var videoFormat: String?

    public init() {}

    public mutating func apply(_ update: HyperDeckSlotUpdate) {
        if let value = update.status { status = value }
        if let value = update.volumeName { volumeName = value }
        if let value = update.recordingTime { recordingTime = value }
        if let value = update.videoFormat { videoFormat = value }
    }
}

/// Who started the record that is running now.
public enum HyperDeckRecordSource: Equatable, Sendable {
    case thisApp
    /// Another client, for example REDConductor or Companion, or the deck's front panel.
    case elsewhere
}

/// Everything the app and Nexus know about one deck. The only thing views read.
///
/// Main-actor isolated. Client callbacks arrive on the client's queue and are
/// forwarded with `DispatchQueue.main.async`, which keeps them in order.
@MainActor @Observable
public final class DeckStore: Identifiable {
    public let id: UUID
    public var name: String
    public var host: String
    /// Optional per-deck lock on Record. Off by default: the module must be able to
    /// record standalone, in Nexus, or alongside REDConductor.
    public var recordLocked: Bool

    public private(set) var connection: HyperDeckConnectionState = .offline
    public private(set) var device = HyperDeckDeviceInfo()
    public private(set) var transport = HyperDeckTransportState()
    public private(set) var slots: [Int: HyperDeckSlotState] = [:]
    public private(set) var clips: [HyperDeckClip] = []
    public private(set) var remoteEnabled: Bool?
    public private(set) var configuration: [String: String] = [:]
    public private(set) var recordSource: HyperDeckRecordSource?
    public private(set) var lastError: String?
    public private(set) var lastErrorAt: Date?

    public var isRecording: Bool { transport.status.isRecording }
    public var activeSlot: HyperDeckSlotState? { transport.slotID.flatMap { slots[$0] } }
    public var currentClip: HyperDeckClip? { transport.clipID.flatMap { id in clips.first { $0.id == id } } }

    /// A demo deck shows sample state and sends nothing.
    public private(set) var isDemo = false

    @ObservationIgnored private var client: HyperDeckClient?
    @ObservationIgnored private var recordRequestedAt: Date?
    @ObservationIgnored public var clientConfiguration = HyperDeckClientConfiguration()

    public init(id: UUID = UUID(), name: String, host: String, recordLocked: Bool = false) {
        self.id = id
        self.name = name
        self.host = host
        self.recordLocked = recordLocked
    }

    // MARK: Connection

    public func connect() {
        guard !isDemo else { return }
        let target = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            report("Enter the deck's IP address")
            return
        }
        client?.disconnect()
        let client = HyperDeckClient(
            label: id.uuidString,
            stateHandler: { [weak self] state in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.setConnection(state) } }
            },
            messageHandler: { [weak self] response in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.apply(response) } }
            },
            errorHandler: { [weak self] message in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.report(message) } }
            }
        )
        self.client = client
        client.connect(host: target, configuration: clientConfiguration)
    }

    public func disconnect() {
        guard !isDemo else { return }
        client?.disconnect()
        client = nil
        connection = .offline
    }

    // MARK: Commands

    /// Sent with every Play. The protocol has no standalone loop command, so a loop
    /// change takes effect on the next Play instead of starting playback by itself.
    public var loopOnPlay = false

    public func play() { perform(.play(loop: loopOnPlay)) }
    public func stop() { perform(.stop) }
    public func shuttle(speed: Int) { perform(.shuttle(speed: speed)) }
    public func jog(frames: Int) { perform(.jog(frames: frames)) }
    public func previousClip() { perform(.gotoClip(.relative(-1))) }
    public func nextClip() { perform(.gotoClip(.relative(1))) }
    public func cue(clipID: Int) { perform(.gotoClip(.id(clipID))) }
    public func selectSlot(_ slotID: Int) { perform(.slotSelect(slotID)) }
    public func refreshClips() { perform(.clipsGet) }

    /// Starts a record. `name` overrides the deck's record prefix for this clip.
    public func record(name: String? = nil) {
        guard !recordLocked else {
            report("Record is locked for \(self.name)")
            return
        }
        recordRequestedAt = Date()
        perform(.record(name: name))
    }

    // MARK: Video standard

    /// The deck's base standard, used when the timeline is empty.
    public var defaultStandard: String? { configuration["default standard"] }

    /// Changing the standard reloads the timeline, so only while the deck is idle.
    public var canChangeStandard: Bool {
        guard isDemo || connection == .connected else { return false }
        switch transport.status {
        case .stopped, .preview: return true
        default: return false
        }
    }

    /// Outcome of `setVideoStandard(_:)`.
    public enum StandardChange: Equatable, Sendable {
        /// The deck reports the new default standard and loaded its clips.
        case applied
        /// The default standard changed, but loading that standard's clips failed.
        case appliedTimelineNotLoaded(String)
        /// Nothing changed: the deck refused, wasn't idle, or isn't connected.
        case refused(String)
    }

    /// Sets the deck's default standard, then loads that standard's clips so playback
    /// follows it right away (what changing the standard on the deck itself does).
    /// Confirms by reading `configuration` back. Refuses unless the deck is stopped
    /// or in preview, so it never interrupts playback or a record.
    @discardableResult
    public func setVideoStandard(_ format: String) async -> StandardChange {
        guard canChangeStandard else {
            let message = "Stop \(name) before changing its video standard"
            report(message)
            return .refused(message)
        }
        if isDemo {
            let message = "Demo deck: video standard \(format) was not sent"
            report(message)
            return .refused(message)
        }
        guard let client else { return .refused("\(name) is not connected") }

        if case .failure(let error) = await Self.reply(client, .configure("default standard", format)) {
            let message = "Video standard: \(Self.describe(error))"
            report(message)
            return .refused(message)
        }
        let readBack = await Self.reply(client, .configurationInfo)
        if case .success(let response) = readBack { apply(response) }
        guard defaultStandard == format else {
            let message = "Deck reports default standard \(defaultStandard ?? "unknown"), not \(format)"
            report(message)
            return .refused(message)
        }
        let load = await Self.reply(client, .slotSelect(videoFormat: format))
        client.send(.transportInfo)
        client.send(.slotInfo())
        client.send(.clipsGet)
        if case .failure(let error) = load {
            let message = "Load \(format) clips: \(Self.describe(error))"
            report(message)
            return .appliedTimelineNotLoaded(message)
        }
        return .applied
    }

    private static func reply(_ client: HyperDeckClient, _ command: HyperDeckCommand) async
        -> Result<HyperDeckResponse, HyperDeckClientError> {
        await withCheckedContinuation { continuation in
            client.send(command) { continuation.resume(returning: $0) }
        }
    }

    public func perform(_ command: HyperDeckCommand) {
        if isDemo {
            report("Demo deck: \(command.wireText) was not sent")
            return
        }
        guard let client, connection == .connected else {
            report("\(name) is not connected")
            return
        }
        client.send(command) { [weak self] result in
            guard case .failure(let error) = result else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.report("\(command.name): \(Self.describe(error))") }
            }
        }
    }

    // MARK: State

    func setConnection(_ state: HyperDeckConnectionState) {
        connection = state
        if state == .connected { lastError = nil }
    }

    func report(_ message: String) {
        lastError = message
        lastErrorAt = Date()
    }

    /// Applies one response or async message. Internal so tests can drive it directly.
    func apply(_ response: HyperDeckResponse) {
        switch response.code {
        case HyperDeckCode.connectionInfo, HyperDeckCode.deviceInfo:
            let info = HyperDeckDeviceInfo(response)
            if let value = info.model { device.model = value }
            if let value = info.protocolVersion { device.protocolVersion = value }
            if let value = info.uniqueID { device.uniqueID = value }
            if let value = info.slotCount { device.slotCount = value }
            if let value = info.softwareVersion { device.softwareVersion = value }

        case HyperDeckCode.transportInfo, HyperDeckCode.asyncTransportInfo:
            let wasRecording = isRecording
            transport.apply(HyperDeckTransportUpdate(response))
            updateRecordSource(wasRecording: wasRecording)

        case HyperDeckCode.slotInfo, HyperDeckCode.asyncSlotInfo:
            let update = HyperDeckSlotUpdate(response)
            guard let slotID = update.slotID ?? transport.slotID else { return }
            slots[slotID, default: HyperDeckSlotState()].apply(update)
            if response.code == HyperDeckCode.asyncSlotInfo { refreshClipsQuietly() }

        case HyperDeckCode.clipsInfo:
            clips = HyperDeckClip.list(from: response)

        case HyperDeckCode.asyncClipsInfo:
            refreshClipsQuietly()

        case HyperDeckCode.remoteInfo, HyperDeckCode.asyncRemoteInfo:
            if let enabled = HyperDeckRemoteInfo(response).enabled { remoteEnabled = enabled }

        case HyperDeckCode.configuration, HyperDeckCode.asyncConfiguration:
            for field in response.fields { configuration[field.key.lowercased()] = field.value }

        default:
            break
        }
    }

    private func updateRecordSource(wasRecording: Bool) {
        guard isRecording else {
            recordSource = nil
            return
        }
        guard !wasRecording || recordSource == nil else { return }
        if let requested = recordRequestedAt, Date().timeIntervalSince(requested) < 3 {
            recordSource = .thisApp
        } else {
            recordSource = .elsewhere
        }
        recordRequestedAt = nil
    }

    private func refreshClipsQuietly() {
        guard let client, connection == .connected else { return }
        client.send(.clipsGet)
    }

    static func describe(_ error: HyperDeckClientError) -> String {
        switch error {
        case .failed(let code, let text): return "deck answered \(code) \(text)"
        case .offline: return "deck is offline"
        case .timedOut: return "no answer from the deck"
        case .connectionLost: return "connection lost before the deck answered"
        }
    }
}

// MARK: - Demo

extension DeckStore {
    /// A deck filled with sample state for previews and `--demo`. It never opens a
    /// connection; its commands report that nothing was sent.
    public static func demo(name: String, host: String = "172.20.114.184", recordingElsewhere: Bool = false) -> DeckStore {
        let deck = DeckStore(name: name, host: host)
        let prefix = name.replacingOccurrences(of: " ", with: "") + "_ANYMA_20261205_"
        deck.isDemo = true
        deck.setConnection(.connected)
        deck.apply(HyperDeckResponse(code: 500, text: "connection info", fields: [
            .init("protocol version", "1.11"), .init("model", "HyperDeck Extreme 8K HDR"),
        ]))
        deck.apply(HyperDeckResponse(code: 202, text: "slot info", fields: [
            .init("slot id", "1"), .init("status", "mounted"), .init("volume name", "ANYMA A"),
            .init("recording time", "11520"), .init("video format", "2160p23.98"),
        ]))
        deck.apply(HyperDeckResponse(code: 205, text: "clips info", fields: [
            .init("clip count", "4"),
            .init("1", "\(prefix)0001.mov 00:00:00:00 00:12:04:10"),
            .init("2", "\(prefix)0002.mov 00:12:04:10 00:03:18:02"),
            .init("3", "\(prefix)0003.mov 00:15:22:12 00:07:41:20"),
            .init("4", "\(prefix)0004.mov 00:23:04:08 00:00:18:12"),
        ]))
        deck.apply(HyperDeckResponse(code: 208, text: "transport info", fields: [
            .init("status", "stopped"), .init("speed", "0"), .init("slot id", "1"), .init("clip id", "2"),
            .init("display timecode", "00:13:41:06"), .init("video format", "2160p23.98"),
            .init("input video format", "2160p23.98"), .init("loop", "false"), .init("single clip", "false"),
        ]))
        if recordingElsewhere {
            deck.apply(HyperDeckResponse(code: 508, text: "transport info", fields: [
                .init("status", "record"), .init("speed", "100"), .init("clip id", "4"),
                .init("display timecode", "01:02:17:14"),
            ]))
        }
        deck.apply(HyperDeckResponse(code: 210, text: "remote info", fields: [.init("enabled", "true")]))
        deck.apply(HyperDeckResponse(code: 211, text: "configuration", fields: [
            .init("video input", "SDI"), .init("file format", "QuickTimeProResHQ"),
            .init("record prefix", prefix), .init("timecode input", "external"),
        ]))
        return deck
    }
}
