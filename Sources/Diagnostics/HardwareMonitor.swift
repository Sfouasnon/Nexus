import Foundation
import Network

/// Watches the workspace from outside and writes what changes to `NexusLog`: each device's
/// connection state, Videohub routes and operator notices, ATEM aux sources, HyperDeck status,
/// and this Mac's network path (Wi-Fi vs wired, addresses). It only reads public state, so the
/// device code in Sources/ATEM, Sources/Videohub and Sources/HyperDeck stays untouched.
@MainActor
final class HardwareMonitor {
    private let workspace: Workspace
    private let log: NexusLog
    private var tracker = ConnectionTracker()
    private var timer: Timer?
    private var routes: [String: [PortNumber: PortNumber]] = [:]
    private var notices: [String: UUID] = [:]
    private var auxes: [String: [Int: Int64]] = [:]
    private var deckMessages: [String: String] = [:]
    private var known: [String: String] = [:]
    private var polled = false
    private let pathMonitor = NWPathMonitor()
    private(set) var networkSummary = "unknown"
    let launched = Date()

    /// A routing change touching more outputs than this at once (a salvo, the first sync)
    /// is summarised, then listed up to this many lines.
    static let routeLineLimit = 40

    init(workspace: Workspace, log: NexusLog = .shared) {
        self.workspace = workspace
        self.log = log
    }

    func start() {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        log.info("Nexus \(version) launched\(workspace.demo ? " in DEMO mode" : "") on \(Self.machineModel()), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let summary = Self.describe(path)
            let satisfied = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.wiredEthernet)
            DispatchQueue.main.async {
                guard let self, summary != self.networkSummary else { return }
                self.networkSummary = summary
                if !satisfied { self.log.warn("Network: \(summary)") }
                else if wifi { self.log.warn("Network: \(summary). On Wi-Fi only: expect dropouts on a busy show network; prefer wired Ethernet") }
                else { self.log.info("Network: \(summary)") }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "nexus.log.path"))
        poll()
        // 0.5 s catches a drop-and-reconnect that the 1 s UI refresh could straddle.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pathMonitor.cancel()
        log.info("Nexus quit after \(NexusLog.duration(Date().timeIntervalSince(launched)))")
        log.flush()
    }

    // MARK: - Polling

    func poll() {
        let now = Date()
        var seen: [String: String] = [:]

        for atem in workspace.atems {
            let key = "atem:\(atem.id)"
            seen[key] = "ATEM “\(atem.name)”"
            let address = atem.bridge.switcherAddress(0)
            record(key, name: atem.name, status: atem.status, address: address, now: now)
            if atem.bridge.isOnline(0), !workspace.demo { pollAux(key, name: atem.name, bridge: atem.bridge) }
            else { auxes[key] = nil }
        }
        for router in workspace.routers {
            let key = "videohub:\(router.id)"
            seen[key] = "Videohub “\(router.name)”"
            let store = router.store
            record(key, name: router.name, status: workspace.demo ? "Demo" : store.connectionState.label,
                   address: store.host, now: now)
            pollRoutes(key, name: router.name, store: store)
            if let notice = store.notice, notices[key] != notice.id {
                notices[key] = notice.id
                switch notice.kind {
                case .error: log.error(notice.message, device: router.name)
                case .information, .success: log.info(notice.message, device: router.name)
                }
            }
        }
        for deck in workspace.hyperdecks {
            let key = "hyperdeck:\(deck.id)"
            seen[key] = "HyperDeck “\(deck.name)”"
            record(key, name: deck.name, status: deck.connectionState.rawValue, address: deck.host, now: now)
            // The status line carries connect failures and refusals ("Connection refused", …).
            if deckMessages[key] != deck.message {
                if deckMessages[key] != nil, deck.connectionState != .connected {
                    log.info("Status: \(deck.message)", device: deck.name)
                }
                deckMessages[key] = deck.message
            }
        }

        for (key, label) in known where seen[key] == nil {
            log.info("Removed \(label) from Nexus")
            tracker.forget(key)
            routes[key] = nil; notices[key] = nil; auxes[key] = nil; deckMessages[key] = nil
        }
        for (key, label) in seen where known[key] == nil && polled {
            log.info("Added \(label) to Nexus")
        }
        known = seen
        polled = true
    }

    private func record(_ key: String, name: String, status: String, address: String, now: Date) {
        let state = ConnectionTracker.State(rawValue: status) ?? .offline
        guard let event = tracker.update(key, state: state, address: address, at: now) else { return }
        log.write(event.level, event.message, device: name)
    }

    private func pollRoutes(_ key: String, name: String, store: RouterStore) {
        let current = store.routes
        let previous = routes[key] ?? [:]
        guard current != previous else { return }
        routes[key] = current
        if store.connectionState != .connected && current.isEmpty { return }
        if previous.isEmpty {
            log.info("Routing table received: \(current.count) outputs (\(store.device.modelName), \(store.device.videoInputCount)×\(store.device.videoOutputCount))", device: name)
            return
        }
        let changed = current.keys.sorted().filter { current[$0] != previous[$0] }
        guard !changed.isEmpty else { return }
        if changed.count > 1 { log.info("\(changed.count) routes changed at once", device: name) }
        for output in changed.prefix(Self.routeLineLimit) {
            let to = current[output].map { describe(input: $0, store: store) } ?? "nothing"
            let from = previous[output].map { describe(input: $0, store: store) } ?? "nothing"
            log.info("Route: Out \(output.uiNumber) \(quoted(store.outputs.first { $0.id == output }?.videohubLabel)) ← \(to) (was \(from))", device: name)
        }
        if changed.count > Self.routeLineLimit {
            log.info("… and \(changed.count - Self.routeLineLimit) more route changes", device: name)
        }
    }

    private func describe(input: PortNumber, store: RouterStore) -> String {
        "In \(input.uiNumber) \(quoted(store.inputs.first { $0.id == input }?.videohubLabel))"
    }

    private func quoted(_ label: String?) -> String { label.map { "\"\($0)\"" } ?? "" }

    private func pollAux(_ key: String, name: String, bridge: NexusBridge) {
        let count = bridge.auxCount(0)
        guard count > 0 else { return }
        var current: [Int: Int64] = [:]
        for aux in 0..<count { current[aux] = bridge.auxSource(UInt(aux), session: 0) }
        let previous = auxes[key]
        auxes[key] = current
        guard let previous, previous != current else { return }
        for aux in current.keys.sorted() where current[aux] != previous[aux] {
            log.info("Aux \(aux + 1) → source \(current[aux] ?? -1) (was \(previous[aux] ?? -1))", device: name)
        }
    }

    // MARK: - Export

    /// The header of an exported log: what's running and the state of every device right now.
    func snapshot() -> String {
        let info = Bundle.main.infoDictionary
        var lines = [
            "Nexus troubleshooting log",
            "Exported:  \(NexusLog.timestamp(Date()))",
            "Nexus:     \(info?["CFBundleShortVersionString"] as? String ?? "?") (build \(info?["CFBundleVersion"] as? String ?? "?"))\(workspace.demo ? " DEMO" : "")",
            "Mac:       \(Self.machineModel()) “\(Host.current().localizedName ?? "?")”, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Running:   \(NexusLog.duration(Date().timeIntervalSince(launched))) since launch",
            "Network:   \(networkSummary)",
            "Addresses: \(Self.interfaceAddresses().joined(separator: ", "))",
            "",
            "Devices:",
        ]
        for atem in workspace.atems {
            let key = "atem:\(atem.id)"
            lines.append("  ATEM       \(atem.name): \(atem.status) \(atem.bridge.switcherAddress(0)) drops=\(tracker.drops(key))")
        }
        for router in workspace.routers {
            let key = "videohub:\(router.id)"
            let s = router.store
            lines.append("  Videohub   \(router.name): \(workspace.demo ? "Demo" : s.connectionState.label) \(s.host) \(s.device.modelName) \(s.device.videoInputCount)×\(s.device.videoOutputCount) drops=\(tracker.drops(key))")
        }
        for deck in workspace.hyperdecks {
            let key = "hyperdeck:\(deck.id)"
            lines.append("  HyperDeck  \(deck.name): \(deck.connectionState.rawValue) \(deck.host) drops=\(tracker.drops(key)) “\(deck.message)”")
        }
        if workspace.atems.isEmpty && workspace.routers.isEmpty && workspace.hyperdecks.isEmpty {
            lines.append("  (none)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Mac facts

    nonisolated static func describe(_ path: NWPath) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "up"
        case .unsatisfied: status = "DOWN"
        case .requiresConnection: status = "waiting for a connection"
        @unknown default: status = "unknown"
        }
        let names = path.availableInterfaces.map { interface -> String in
            let kind: String
            switch interface.type {
            case .wiredEthernet: kind = "Ethernet"
            case .wifi: kind = "Wi-Fi"
            case .loopback: kind = "loopback"
            case .cellular: kind = "cellular"
            case .other: kind = "other"
            @unknown default: kind = "unknown"
            }
            return "\(interface.name) (\(kind))"
        }
        return "\(status) via \(names.isEmpty ? "no interface" : names.joined(separator: ", "))"
    }

    /// IPv4 address of every interface that's up, e.g. "en0 192.168.10.20".
    nonisolated static func interfaceAddresses() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            result.append("\(String(cString: entry.ifa_name)) \(String(cString: host))")
        }
        return result.isEmpty ? ["none"] : result
    }

    nonisolated static func machineModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var model = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(cString: model)
    }
}
