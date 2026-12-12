import Foundation
import Observation

/// Sets one video standard on every ATEM and HyperDeck tab: ATEMs first, then decks.
///
/// Nothing is sent until `apply` is called from the review sheet. `apply` builds the plan
/// again from live state first, so a deck that started recording, or Show Is Live turned on,
/// after the review stops the whole change.
@MainActor @Observable
final class VideoStandardSwitcher {
    enum Phase: Equatable {
        case idle
        case running(String)
        case finished
    }

    private(set) var phase: Phase = .idle
    private(set) var results: [StandardResult] = []
    /// Why the last apply sent nothing, when live state changed after the review.
    private(set) var blocked: [String] = []

    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored private let isLive: () -> Bool
    @ObservationIgnored private let projectID: () -> String?

    init(workspace: Workspace, isLive: @escaping () -> Bool, projectID: @escaping () -> String?) {
        self.workspace = workspace
        self.isLive = isLive
        self.projectID = projectID
    }

    var showLive: Bool { isLive() }

    // MARK: Snapshot

    func devices() -> [StandardDevice] {
        var out: [StandardDevice] = []
        for atem in workspace.atems {
            let online = atem.bridge.isOnline(0)
            let current = atem.bridge.videoModeName(0)
            out.append(StandardDevice(
                id: "atem:\(atem.id)", kind: .atem, name: atem.displayName, online: online,
                current: current.isEmpty ? nil : current,
                supported: atem.bridge.supportedVideoModeNames(0)))
        }
        for session in workspace.hyperdecks {
            let deck = session.deck
            let online = deck.isDemo || deck.connection == .connected
            let transport: StandardDevice.Transport
            switch deck.transport.status {
            case .stopped, .preview: transport = .idle
            case .record: transport = .recording
            case .unknown(let raw): transport = raw.isEmpty ? .unknown : .busy(raw)
            default: transport = .busy(deck.transport.status.label.lowercased())
            }
            out.append(StandardDevice(
                id: "hyperdeck:\(session.id)", kind: .hyperdeck, name: deck.name, online: online,
                current: deck.defaultStandard,
                supported: HyperDeckVideoStandard.options(model: deck.device.model, current: deck.defaultStandard),
                transport: transport,
                outputFormat: deck.transport.videoFormat))
        }
        return out
    }

    func plan(for standard: VideoStandard) -> StandardPlan {
        StandardPlan.make(standard, devices: devices(), showLive: isLive())
    }

    /// The open Stream Deck v2 project and the standard it asks for: its target state's
    /// `standard` (rig default, show type, then project `state:`), or a top-level
    /// `standard:` in the project YAML.
    func projectStandard() -> (project: String, standard: VideoStandard)? {
        guard let projectID = projectID() else { return nil }
        let jsonDir = SurfaceController.topologyDir().appendingPathComponent("json")
        if let topo = try? TopologyLoader(root: jsonDir).project(projectID),
           let text = topo.target.standard?.value, let standard = VideoStandard(text) {
            return (projectID, standard)
        }
        let url = jsonDir.appendingPathComponent("projects/\(projectID).json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["standard"] as? String,
              let standard = VideoStandard(text) else { return nil }
        return (projectID, standard)
    }

    func reset() {
        phase = .idle
        results = []
        blocked = []
    }

    // MARK: Apply

    func apply(_ standard: VideoStandard) async {
        if case .running = phase { return }
        let plan = plan(for: standard)
        results = []
        blocked = plan.blockers
        guard plan.blockers.isEmpty else {
            results = plan.rows.map { StandardResult(device: $0.device, status: .skipped, detail: "Not sent") }
            phase = .finished
            NexusLog.shared.warn("Video standard \(standard.name) not applied: \(plan.blockers.joined(separator: " "))")
            return
        }
        NexusLog.shared.info("Video standard: applying \(standard.name) to \(plan.changes) device(s)")

        var collected: [String: StandardResult] = [:]
        for row in plan.rows {
            switch row.action {
            case .unchanged:
                collected[row.device.id] = StandardResult(device: row.device, status: .unchanged, detail: "Already \(standard.name)")
            case .skip(let why):
                collected[row.device.id] = StandardResult(device: row.device, status: .skipped, detail: why)
            case .change:
                break
            }
        }

        // ATEMs first: the decks record whatever the ATEMs send.
        phase = .running("Switching ATEMs to \(standard.name)…")
        await withTaskGroup(of: StandardResult.self) { group in
            for row in plan.rows where row.device.kind == .atem {
                guard case .change(let wire) = row.action,
                      let atem = workspace.atems.first(where: { "atem:\($0.id)" == row.device.id }) else { continue }
                let bridge = atem.bridge
                // Demo switchers take an unaddressed setup.
                let address = bridge.status(0) == "Connected" ? bridge.switcherAddress(0) : ""
                let device = row.device
                group.addTask { @MainActor in
                    await Self.applyATEM(bridge: bridge, device: device, wire: wire, address: address)
                }
            }
            for await result in group { collected[result.device.id] = result }
        }

        phase = .running("Setting HyperDecks to \(standard.name)…")
        await withTaskGroup(of: StandardResult.self) { group in
            for row in plan.rows where row.device.kind == .hyperdeck {
                guard case .change(let wire) = row.action,
                      let session = workspace.hyperdecks.first(where: { "hyperdeck:\($0.id)" == row.device.id }) else { continue }
                let deck = session.deck
                let device = row.device
                if deck.isDemo {
                    collected[device.id] = StandardResult(device: device, status: .skipped,
                                                          detail: "Demo deck: \(wire) not sent")
                    continue
                }
                group.addTask { @MainActor in
                    switch await deck.setVideoStandard(wire) {
                    case .applied:
                        return StandardResult(device: device, status: .confirmed, detail: "Deck reports \(wire)")
                    case .appliedTimelineNotLoaded(let message):
                        return StandardResult(device: device, status: .failed, detail: "Standard set, timeline not loaded: \(message)")
                    case .refused(let message):
                        return StandardResult(device: device, status: .failed, detail: message)
                    }
                }
            }
            for await result in group { collected[result.device.id] = result }
        }

        results = plan.rows.compactMap { collected[$0.device.id] }
        for result in results {
            let line = "Video standard \(standard.name): \(result.status) – \(result.detail)"
            if result.status == .failed { NexusLog.shared.warn(line, device: result.device.name) }
            else { NexusLog.shared.info(line, device: result.device.name) }
        }
        phase = .finished
    }

    /// ATEM CNTRL's report is a header line plus fixed-width columns per item. Keep the item
    /// lines, with each column run joined by " · ": "video standard · 1080p30 · confirmed · Outputs re-synced."
    nonisolated static func reportText(summary: String, detail: String) -> String {
        let lines = detail.split(separator: "\n").dropFirst().map { line in
            line.split(separator: " ", omittingEmptySubsequences: false)
                .map(String.init)
                .reduce(into: [String]()) { cols, word in
                    if word.isEmpty { if cols.last != "" { cols.append("") } }
                    else if let last = cols.last, !last.isEmpty { cols[cols.count - 1] = last + " " + word }
                    else { cols.append(word) }
                }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
        }.filter { !$0.isEmpty }
        return lines.isEmpty ? summary : lines.joined(separator: "\n")
    }

    private static func applyATEM(bridge: NexusBridge, device: StandardDevice, wire: String, address: String) async -> StandardResult {
        // An addressed atem-setup/1 file: if the tab reconnected elsewhere since review, nothing is sent.
        var setup: [String: Any] = ["schema": "atem-setup/1", "name": "Nexus video standard", "videoMode": wire]
        if !address.isEmpty { setup["address"] = address }
        guard let json = try? JSONSerialization.data(withJSONObject: setup) else {
            return StandardResult(device: device, status: .failed, detail: "Couldn't build the request")
        }
        return await withCheckedContinuation { continuation in
            bridge.applySetupJSON(json, session: 0) { succeeded, summary, detail in
                let unchanged = succeeded && summary.hasSuffix("unchanged") && !summary.contains(",")
                continuation.resume(returning: StandardResult(
                    device: device,
                    status: succeeded ? (unchanged ? .unchanged : .confirmed) : .failed,
                    detail: Self.reportText(summary: summary, detail: detail)))
            }
        }
    }
}
