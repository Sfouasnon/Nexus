import Foundation

/// App side of the v2 surface (thin slice): loads a project, maps its devices onto the
/// open hardware tabs, runs the SurfaceServer, and polls readback for drift.
///
/// Off until started, from the Surface menu or with `--surface-v2 <project>`. While it's
/// off, nothing here talks to any device. While it's on, devices are only commanded when a
/// surface asks for a route.
///
/// Device mapping, per project device with a driver:
/// 1. a tab whose address equals the device's `host` in the project, else
/// 2. the Nth tab of that kind, for the Nth device of that kind in the project.
@MainActor
final class SurfaceController {
    let workspace: Workspace
    private(set) var engine: SurfaceEngine?
    private(set) var server: SurfaceServer?
    private var timer: Timer?
    private(set) var mapping: [String] = []
    var onStatusChange: () -> Void = {}

    init(workspace: Workspace) {
        self.workspace = workspace
    }

    var isRunning: Bool { engine != nil }
    var isLive: Bool { engine?.live ?? false }

    /// Operator toggle for "show is live" (Surface menu). Only while the surface runs.
    func setLive(_ on: Bool) { engine?.setLive(on, surface: "menu") }
    var projectID: String? { engine?.projectID }

    /// `--topology <dir>`, else the `nexus.topologyDir` default, else Topology/ next to the
    /// build folder (build/Nexus.app -> ../Topology), else ~/Desktop/Apps/Nexus/Topology.
    static func topologyDir(arguments: [String] = ProcessInfo.processInfo.arguments) -> URL {
        if let i = arguments.firstIndex(of: "--topology"), arguments.indices.contains(i + 1) {
            return URL(fileURLWithPath: (arguments[i + 1] as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let d = UserDefaults.standard.string(forKey: "nexus.topologyDir"), !d.isEmpty {
            return URL(fileURLWithPath: (d as NSString).expandingTildeInPath, isDirectory: true)
        }
        let besideBuild = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Topology", isDirectory: true)
        if FileManager.default.fileExists(atPath: besideBuild.appendingPathComponent("json/projects").path) {
            return besideBuild
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/Apps/Nexus/Topology", isDirectory: true)
    }

    var availableProjects: [String] {
        SurfaceEngine(topologyDir: Self.topologyDir(), executor: RouteExecutor(scheduler: MainQueueScheduler()))
            .availableProjects
    }

    static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("Nexus", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var statusText: String {
        guard let engine, let server else { return "Surface v2: off" }
        let port: String
        switch server.status {
        case .running(let p): port = "port \(p)"
        case .starting: port = "starting"
        case .failed(let why): port = "failed: \(why)"
        case .stopped: port = "stopped"
        }
        return "Surface v2: \(engine.projectID)\(engine.live ? " (SHOW LIVE)" : ""), \(port), "
            + "\(server.clientCount) deck connection(s)"
    }

    func start(project: String) throws {
        stop()
        let hopMs = UserDefaults.standard.integer(forKey: "nexus.surface.hopTimeoutMs")
        let executor = RouteExecutor(scheduler: MainQueueScheduler(),
                                     hopTimeout: Double(hopMs > 0 ? hopMs : 500) / 1000)
        let engine = SurfaceEngine(topologyDir: Self.topologyDir(), executor: executor)
        engine.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        engine.favorites = loadFavorites()
        engine.onFavoritesChanged = { [weak self, weak engine] in
            if let engine { self?.saveFavorites(engine.favorites) }
        }
        let logURL = Self.supportDir.appendingPathComponent("route-log.jsonl")
        engine.onLog = { line in Self.append(line, to: logURL) }
        // "Show is live" outlives a relaunch: Nexus coming back mid-show must not tell
        // CompanionRouting it's free to rebuild buttons.
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "nexus.surface.showLive") {
            let t = defaults.double(forKey: "nexus.surface.showLiveSince")
            engine.setLive(true, since: t > 0 ? Date(timeIntervalSince1970: t) : nil, surface: "restored")
        }
        engine.onLiveChanged = { [weak self] on, since in
            defaults.set(on, forKey: "nexus.surface.showLive")
            defaults.set(since?.timeIntervalSince1970 ?? 0, forKey: "nexus.surface.showLiveSince")
            self?.onStatusChange()
        }
        try engine.load(project: project)
        refreshDrivers(engine)
        for line in engine.notices { Self.append(SurfaceEngine.encode(["time": ISO8601DateFormatter().string(from: Date()),
                                                                        "type": "notice", "message": line]), to: logURL) }

        let server = SurfaceServer(engine: engine)
        engine.onChange = { [weak server] in server?.scheduleBroadcast() }
        server.onStatus = { [weak self] _ in self?.onStatusChange() }
        server.onClientCount = { [weak self] _ in self?.onStatusChange() }
        let port = UserDefaults.standard.integer(forKey: "nexus.surface.port")
        server.start(port: port > 0 && port < 65536 ? UInt16(port) : SurfaceServer.defaultPort)

        self.engine = engine
        self.server = server
        UserDefaults.standard.set(project, forKey: "nexus.surface.project")
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine else { return }
                self.refreshDrivers(engine)
                engine.poll()
            }
        }
        onStatusChange()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        server?.stop()
        server = nil
        engine = nil
        mapping = []
        onStatusChange()
    }

    /// Maps project devices onto the open tabs. Re-run on every poll so a tab added or
    /// connected after start is picked up.
    private func refreshDrivers(_ engine: SurfaceEngine) {
        guard let topo = engine.topo else { return }
        var drivers: [String: DeviceDriver] = [:]
        var lines: [String] = []
        let devices = topo.devices.values

        func assign<T: AnyObject>(_ devs: [TopoDevice], _ tabs: [T], kind: String, name: (T) -> String,
                                  address: (T) -> String, use: (TopoDevice, T) -> Void) {
            var used = Set<ObjectIdentifier>()
            var chosen: [String: (tab: T, how: String)] = [:]
            // Address matches first, so a positional pick can't take a tab another device names.
            for d in devs {
                guard let h = d.host, !h.isEmpty,
                      let t = tabs.first(where: { RigReader.sameAddress(address($0), h) && !used.contains(ObjectIdentifier($0)) }) else { continue }
                used.insert(ObjectIdentifier(t))
                chosen[d.id] = (t, "by address \(h)")
            }
            for d in devs where chosen[d.id] == nil {
                guard let t = tabs.first(where: { !used.contains(ObjectIdentifier($0)) }) else { continue }
                used.insert(ObjectIdentifier(t))
                let at = address(t).isEmpty ? "" : ", tab is at \(address(t))"
                chosen[d.id] = (t, "BY ORDER (project says \(d.host ?? "no address")\(at))")
            }
            for d in devs {
                if let c = chosen[d.id] {
                    use(d, c.tab)
                    lines.append("\(d.label) -> \(kind) tab \"\(name(c.tab))\" \(c.how)")
                } else {
                    lines.append("\(d.label) -> no \(kind) tab (add one with Add Hardware)")
                }
            }
        }
        assign(devices.filter { $0.spec.driver == "videohub" }, workspace.routers, kind: "Videohub",
               name: { $0.name }, address: { $0.store.host },
               use: { drivers[$0.id] = VideohubRouteDriver(deviceID: $0.id, store: $1.store) })
        assign(devices.filter { $0.spec.driver == "atem" }, workspace.atems, kind: "ATEM",
               name: { $0.name }, address: { $0.bridge.switcherAddress(0) },
               use: { drivers[$0.id] = ATEMAuxDriver(deviceID: $0.id, bridge: $1.bridge) })
        // Decks drive no routes here; their transport protects their record inputs.
        var recording = Set<String>()
        assign(devices.filter { $0.spec.driver == "hyperdeck" }, workspace.hyperdecks, kind: "HyperDeck",
               name: { $0.name }, address: { $0.host },
               use: { d, tab in if tab.deck.isRecording { recording.insert(d.id) } })
        engine.setRecording(recording)
        if lines != mapping {
            mapping = lines
            for l in lines { engine.note(l) }
            Self.append(SurfaceEngine.encode(["time": ISO8601DateFormatter().string(from: Date()),
                                              "type": "mapping", "lines": lines]),
                        to: Self.supportDir.appendingPathComponent("route-log.jsonl"))
            onStatusChange()
        }
        // Keep existing driver objects when the mapping is unchanged, so a running plan's
        // driver and the poll's driver are the same object.
        let same = drivers.count == engine.executor.drivers.count && drivers.allSatisfy { k, v in
            guard let old = engine.executor.drivers[k] else { return false }
            switch (old, v) {
            case let (a as VideohubRouteDriver, b as VideohubRouteDriver): return a.store === b.store
            case let (a as ATEMAuxDriver, b as ATEMAuxDriver): return a.bridge === b.bridge
            default: return false
            }
        }
        if !same { engine.executor.drivers = drivers }
    }

    // MARK: - Files

    private var favoritesURL: URL { Self.supportDir.appendingPathComponent("favorites.json") }

    private func loadFavorites() -> [String: [Int: SurfaceEngine.Favorite]] {
        guard let data = try? Data(contentsOf: favoritesURL),
              let raw = try? JSONDecoder().decode([String: [String: SurfaceEngine.Favorite]].self, from: data)
        else { return [:] }
        return raw.mapValues { slots in
            Dictionary(uniqueKeysWithValues: slots.compactMap { k, v in Int(k).map { ($0, v) } })
        }
    }

    private func saveFavorites(_ favs: [String: [Int: SurfaceEngine.Favorite]]) {
        let raw = favs.mapValues { slots in Dictionary(uniqueKeysWithValues: slots.map { ("\($0.key)", $0.value) }) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(raw) { try? data.write(to: favoritesURL, options: .atomic) }
    }

    static func append(_ line: String, to url: URL) {
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
