import Foundation

// Surface protocol v2 engine (docs/topology/control-protocol-v2.md): one loaded project, the
// live PlantSnapshot, and the commands a surface can send. It plans with the resolver, runs
// plans through the RouteExecutor, and builds the snapshots the server broadcasts.
//
// Pure Swift (Foundation only), so Tools/test-topology.sh can test it with fake drivers.
// Every call must come from one thread (the main thread in the app).
//
// Record protection: the app reports which deck devices are recording (`setRecording`), and
// their `protect: while_recording` destinations refuse routes until the deck stops. A deck
// with no tab, or offline, counts as not recording.
//
// Thin slice, not yet here: reverse lookup of what a drifted destination really shows, and
// compensation after a failed hop.

final class SurfaceEngine {
    struct Favorite: Codable, Equatable {
        var label: String
        var source: String
        var looks: [String]
        var destination: String
    }

    let topologyDir: URL
    let executor: RouteExecutor
    private(set) var topo: Topology?
    private(set) var projectID = ""
    private(set) var state = PlantSnapshot()
    private(set) var revision = 0
    /// Opaque id of the loaded show file's bytes (project + every workstation and library file
    /// it pulls in). "" when no project is loaded. See TopologyReadLog.revision.
    private(set) var fileRevision = ""
    /// "Show is live": set by the operator, read by CompanionRouting, which regenerates buttons
    /// only while this is false. Changes no routing. Survives a project switch.
    private(set) var live = false
    private(set) var liveSince: Date?
    /// Project device ids of the decks recording right now, from deck transport.
    private(set) var recordingDevices: Set<String> = []
    /// Persist the live flag (the app keeps it across relaunches).
    var onLiveChanged: (Bool, Date?) -> Void = { _, _ in }

    /// Called after anything a surface shows may have changed. The server coalesces.
    var onChange: () -> Void = {}
    /// One JSON object per line for `route-log.jsonl`.
    var onLog: (String) -> Void = { _ in }
    /// Favourites per project. Persisted by whoever sets this.
    var favorites: [String: [Int: Favorite]] = [:]
    var onFavoritesChanged: () -> Void = {}
    var appVersion = "0"
    /// Lines for the operator log (device mapping, project load), not sent per command.
    private(set) var notices: [String] = []

    private var raw: JSONValue = .null
    private var pending: [String: Int] = [:]         // destination -> generation
    private var failed: [String: String] = [:]       // destination -> why its last route failed
    private var routeIDs: [String: String] = [:]     // destination -> routeID
    private var routeCommands: [String: [DeviceCommand]] = [:]
    private var routeSeq = 0
    private var generation = 0
    private var lastSnapshotBody: String?

    init(topologyDir: URL, executor: RouteExecutor) {
        self.topologyDir = topologyDir
        self.executor = executor
    }

    // MARK: - Project

    var availableProjects: [String] {
        let dir = topologyDir.appendingPathComponent("json/projects")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    func load(project: String) throws {
        let readLog = TopologyReadLog()
        let loader = TopologyLoader(root: topologyDir.appendingPathComponent("json"), readLog: readLog)
        let json = try loader.loadJSON("projects/\(project).json")
        let t = try loader.project(json: json)
        topo = t
        raw = json
        projectID = project
        fileRevision = readLog.revision
        reset()
        let errors = t.issues.filter { $0.level == .error }.count
        notices.append("Loaded \(project): \(t.sources.count) sources, \(t.destinations.count) destinations"
                       + (errors > 0 ? ", \(errors) validation error(s)" : ""))
        changed()
    }

    func unload() {
        topo = nil
        projectID = ""
        fileRevision = ""
        reset()
        changed()
    }

    func reset() {
        state = PlantSnapshot()
        pending = [:]
        failed = [:]
        routeIDs = [:]
        routeCommands = [:]
        applyRecording()
    }

    func note(_ line: String) { notices.append(line) }

    /// Sets "show is live". `since` restores a saved start time; otherwise going live stamps now.
    func setLive(_ on: Bool, since: Date? = nil, surface: String? = nil) {
        guard on != live else { return }
        live = on
        liveSince = on ? (since ?? Date()) : nil
        log(["type": "show.live", "surface": surface as Any, "on": on,
             "since": liveSince.map { Self.iso($0) } as Any])
        onLiveChanged(live, liveSince)
        changed()
    }

    /// Sets which devices are recording (project device ids, e.g. "hd1"). Every
    /// `protect: while_recording` destination on those devices is protected until the set
    /// drops them. Logs each start and stop.
    func setRecording(_ devices: Set<String>) {
        guard devices != recordingDevices else { return }
        let started = devices.subtracting(recordingDevices).sorted()
        let stopped = recordingDevices.subtracting(devices).sorted()
        recordingDevices = devices
        applyRecording()
        log(["type": "recording", "started": started, "stopped": stopped])
        changed()
    }

    private func applyRecording() {
        var out = Set<String>()
        for e in topo?.destinations.entries ?? [] where e.value.protect == "while_recording" {
            let device = String(e.value.port.prefix { $0 != "." })
            if recordingDevices.contains(device) { out.insert(e.key) }
        }
        state.recording = out
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    // MARK: - Commands

    /// Handles one client message. Returns the ack to send back, or nil for a message that
    /// gets none (unknown types are ignored, per the spec).
    /// `reply` carries later messages for the same client: the `routed` report of a route
    /// sent with `await: "confirmed"`. The server passes one per connection.
    func handle(_ msg: [String: Any], surface: String? = nil,
                reply: (([String: Any]) -> Void)? = nil) -> [String: Any]? {
        guard let type = msg["type"] as? String else { return nil }
        let id = msg["id"].map { "\($0)" } ?? ""
        func ack(_ refusal: [String: Any]? = nil, _ extra: [String: Any] = [:]) -> [String: Any] {
            var out: [String: Any] = ["type": "ack", "id": id, "ok": refusal == nil]
            if let refusal { out["refusal"] = refusal }
            for (k, v) in extra { out[k] = v }
            return out
        }
        func invalid(_ why: String) -> [String: Any] { ack(Self.refusal("invalid", why)) }
        let known = ["route", "salvo", "view", "favorite.bind", "favorite.clear", "ping", "show.live"]
        guard known.contains(type) else { return nil }
        guard msg["id"] != nil else { return invalid("missing id") }
        if type == "ping" { return ack() }
        if type == "show.live" {
            guard let on = msg["on"] as? Bool else { return invalid("show.live needs on: true or false") }
            setLive(on, surface: surface)
            return ack()
        }
        guard topo != nil else { return ack(Self.refusal("unknown", "no project is loaded in Nexus")) }

        switch type {
        case "route":
            guard let dest = msg["destination"] as? String else {
                return invalid("route needs source and destination strings")
            }
            // A camera may be named by its camera number (ShowConsole's stable key) instead of
            // its source id; Nexus Space #3 and #25.
            let source: String
            if let s = msg["source"] as? String {
                source = s
            } else if let n = msg["camera"] as? Int {
                guard let id = cameraSource(n) else {
                    return ack(Self.refusal("unknown", "no camera \(n) in this project"))
                }
                source = id
            } else {
                return invalid("route needs source and destination strings")
            }
            let awaitConfirmed: Bool
            switch msg["await"] {
            case nil: awaitConfirmed = false
            case let a as String where a == "confirmed": awaitConfirmed = true
            default: return invalid("await must be \"confirmed\" or absent")
            }
            guard let looks = Self.looks(msg["looks"]) else { return invalid("looks must be a list of strings") }
            let steal = msg["steal"] as? Bool ?? false
            let (plan, refusal) = self.plan(source: source, looks: looks, dest: dest, steal: steal, state: state)
            if let refusal {
                log(["type": "route", "surface": surface as Any, "source": source, "looks": looks,
                     "destination": dest, "steal": steal, "ok": false, "refusal": refusal])
                return ack(refusal)
            }
            var done: ((ExecutionResult, String) -> Void)? = nil
            if awaitConfirmed, let reply {
                done = { [weak self] result, routeID in
                    guard let self, let topo = self.topo else { return }
                    var m: [String: Any] = ["type": "routed", "id": id, "routeID": routeID, "ok": result.ok,
                                            "hops": result.hops.map { h -> [String: Any] in
                                                ["command": h.command.describe(in: topo), "confirmed": h.confirmed, "ms": h.ms]
                                            }]
                    if let f = result.failure { m["failure"] = f }
                    reply(m)
                }
            }
            let routeID = execute(plan!, surface: surface, done: done)
            changed()
            return ack(nil, ["routeID": routeID])

        case "salvo":
            guard let salvoID = msg["salvoID"] as? String else { return invalid("salvo needs salvoID") }
            let steal = msg["steal"] as? Bool ?? false
            if let refusal = salvo(salvoID, steal: steal, surface: surface) { return ack(refusal) }
            return ack()

        case "view":
            return ack()

        case "favorite.bind":
            guard let slot = msg["slot"] as? Int, let routeID = msg["routeID"] as? String else {
                return invalid("favorite.bind needs slot and routeID")
            }
            guard let dest = routeIDs.first(where: { $0.value == routeID && state.routes[$0.key] != nil })?.key,
                  let route = state.routes[dest], let topo else {
                return ack(Self.refusal("unknown", "route \(routeID) is no longer current"))
            }
            let name = topo.sources[route.source]?.name ?? route.source
            favorites[projectID, default: [:]][slot] = Favorite(
                label: "\(name) > \(topo.destinations[dest]?.label ?? dest)",
                source: route.source, looks: route.looks, destination: dest)
            onFavoritesChanged()
            changed()
            return ack()

        case "favorite.clear":
            guard let slot = msg["slot"] as? Int else { return invalid("favorite.clear needs slot") }
            favorites[projectID]?[slot] = nil
            onFavoritesChanged()
            changed()
            return ack()

        default:
            return nil
        }
    }

    static func refusal(_ code: String, _ reason: String, stealable: Bool = false) -> [String: Any] {
        ["code": code, "reason": reason, "stealable": stealable]
    }

    private static func looks(_ v: Any?) -> [String]? {
        guard let v else { return [] }
        guard let a = v as? [Any] else { return nil }
        let s = a.compactMap { $0 as? String }
        return s.count == a.count ? s.filter { $0 != "cam" } : nil
    }

    /// Plans one request against `state`. Exactly one of the two results is non-nil.
    func plan(source: String, looks: [String], dest: String, steal: Bool,
              state: PlantSnapshot) -> (RoutePlan?, [String: Any]?) {
        guard let topo else { return (nil, Self.refusal("unknown", "no project is loaded")) }
        let plan = topo.resolve(source: source, looks: looks, destination: dest, state: state, allowSteal: steal)
        if !plan.ok {
            let r = plan.refusal ?? Refusal(kind: .noPath, message: "refused")
            switch r.kind {
            case .unknownSource, .unknownDestination:
                return (nil, Self.refusal("unknown", r.message))
            case .protectedDestination:
                return (nil, Self.refusal("protected", r.message))
            case .blocked, .noPath:
                if !steal {
                    let s = topo.resolve(source: source, looks: looks, destination: dest, state: state, allowSteal: true)
                    if s.ok && !s.steals.isEmpty {
                        var out = Self.refusal("occupied", r.message, stealable: true)
                        out["steals"] = s.orderedSteals.map { e -> [String: Any] in
                            ["resource": e.resource, "destinations": e.destinations,
                             "labels": e.destinations.map { topo.destinations[$0]?.label ?? $0 }]
                        }
                        return (nil, out)
                    }
                }
                return (nil, Self.refusal("unreachable", r.message))
            }
        }
        if let b = executor.blocker(for: plan.commands) {
            return (nil, Self.refusal("offline", b.reason))
        }
        return (plan, nil)
    }

    /// Reserves the plan's resources now (commit), runs it, and confirms from readback.
    @discardableResult
    func execute(_ plan: RoutePlan, surface: String?,
                 done: ((ExecutionResult, String) -> Void)? = nil) -> String {
        guard let topo else { return "" }
        let dest = plan.destination
        state.commit(plan, in: topo)
        routeSeq += 1
        let routeID = "r-\(routeSeq)"
        routeIDs[dest] = routeID
        routeCommands[dest] = plan.commands
        failed[dest] = nil
        generation += 1
        let gen = generation
        pending[dest] = gen
        executor.run(plan.commands) { [weak self] result in
            guard let self else { return }
            if self.pending[dest] == gen { self.pending[dest] = nil }
            if !result.ok && self.routeIDs[dest] == routeID {
                self.failed[dest] = result.failure ?? "a hop failed"
                self.release(dest)
            }
            self.log(["type": "route", "surface": surface as Any, "routeID": routeID, "source": plan.source,
                      "looks": plan.looks, "destination": dest, "ok": result.ok,
                      "failure": result.failure as Any,
                      "steals": plan.orderedSteals.map { s -> [String: Any] in ["resource": s.resource, "destinations": s.destinations] },
                      "hops": result.hops.map { h -> [String: Any] in
                          ["command": h.command.describe(in: topo), "confirmed": h.confirmed, "ms": h.ms]
                      }])
            self.changed()
            done?(result, routeID)
        }
        return routeID
    }

    /// The source id of array camera number `n`, or nil.
    func cameraSource(_ n: Int) -> String? {
        topo?.sources.entries.first { $0.value.n == n }?.key
    }

    /// Drops a destination's route and frees what only it used.
    private func release(_ dest: String) {
        guard let old = state.routes.removeValue(forKey: dest) else { return }
        routeCommands[dest] = nil
        for res in old.resources where !state.routes.values.contains(where: { $0.resources.contains(res) }) {
            state.carries.removeValue(forKey: res)
        }
    }

    // MARK: - Salvos and snapshot content

    var salvos: [[String: Any]] {
        (raw["salvos"]?.array ?? []).compactMap { s -> [String: Any]? in
            guard let id = s["id"]?.string else { return nil }
            let routes = (s["routes"]?.array ?? []).compactMap { r -> [String: Any]? in
                guard let src = r["source"]?.string, let dst = r["destination"]?.string else { return nil }
                return ["source": src, "looks": r["looks"]?.array?.compactMap(\.string) ?? [], "destination": dst]
            }
            return ["id": id, "name": s["name"]?.pythonString ?? id, "routes": routes]
        }
    }

    /// All or nothing: every route is planned on a scratch copy first. A salvo never steals
    /// from a destination it routes itself.
    private func salvo(_ salvoID: String, steal: Bool, surface: String?) -> [String: Any]? {
        guard let topo, let s = salvos.first(where: { $0["id"] as? String == salvoID }) else {
            return Self.refusal("unknown", "unknown salvo \(salvoID)")
        }
        let routes = s["routes"] as? [[String: Any]] ?? []
        var scratch = state
        var plans: [RoutePlan] = []
        var mine = Set<String>()
        for r in routes {
            let src = r["source"] as? String ?? "", dst = r["destination"] as? String ?? ""
            let lk = (r["looks"] as? [String] ?? []).filter { $0 != "cam" }
            let label = topo.destinations[dst]?.label ?? dst
            let (plan, refusal) = self.plan(source: src, looks: lk, dest: dst, steal: steal, state: scratch)
            if var refusal {
                refusal["reason"] = "\(label): \(refusal["reason"] ?? "")"
                return refusal
            }
            let victims = plan!.steals.values.flatMap { $0 }
            if victims.contains(where: mine.contains) {
                return Self.refusal("unreachable", "\(label): the salvo would steal from its own routes")
            }
            scratch.commit(plan!, in: topo)
            mine.insert(dst)
            plans.append(plan!)
        }
        for p in plans { execute(p, surface: surface) }
        changed()
        return nil
    }

    func destinationState(_ dest: String, protected: Set<String>) -> (String, String?) {
        guard let topo else { return ("offline", "no project") }
        let label = topo.destinations[dest]?.label ?? dest
        if protected.contains(dest) {
            return ("protected", state.recording.contains(dest) ? "\(label) is recording" : "\(label) is always protected")
        }
        let route = state.routes[dest]
        // Offline: any driven device on the route, or the destination's own device.
        let resources = route?.resources ?? [dest]
        for res in resources {
            guard let dev = topo.portInfo(res)?.device, dev.spec.driver == "videohub" || dev.spec.driver == "atem"
            else { continue }
            guard let d = executor.drivers[dev.id] else { return ("offline", "no Nexus connection for \(dev.label)") }
            if !d.isOnline { return ("offline", "\(dev.label) is offline") }
        }
        if pending[dest] != nil { return ("pending", nil) }
        if let why = failed[dest] { return ("broken", "route failed: \(why)") }
        if let route {
            if route.broken { return ("broken", "a resource this route used was taken by another route") }
            for cmd in routeCommands[dest] ?? [] where executor.drivers[cmd.deviceID]?.readback(cmd) == false {
                return ("drifted", "changed outside Nexus (\(cmd.describe(in: topo)) no longer holds)")
            }
        }
        return ("ok", nil)
    }

    func snapshot() -> [String: Any] {
        guard let topo else {
            return ["revision": revision, "project": ["id": "", "label": "No project loaded", "fileRevision": NSNull()],
                    "online": false, "live": live, "liveSince": liveSince.map { Self.iso($0) } as Any,
                    "sources": [], "groups": [], "destinations": [], "views": [], "favorites": [], "salvos": []]
        }
        let protected = topo.protectedDestinations(state)
        var groups: [String] = []
        for s in topo.sources.values where !groups.contains(s.group) { groups.append(s.group) }
        let dests: [[String: Any]] = topo.destinations.entries.map { e -> [String: Any] in
            let (st, reason) = destinationState(e.key, protected: protected)
            let route = state.routes[e.key]
            let drifted = st == "drifted"
            let source: String? = drifted ? nil : route?.source
            return ["id": e.key, "label": e.value.label, "kind": e.value.kind ?? "other",
                    "source": source as Any, "sourceName": source.map { topo.sources[$0]?.name ?? $0 } as Any,
                    "looks": drifted ? [] : route?.looks ?? [],
                    "state": st, "routeID": (route != nil ? routeIDs[e.key] : nil) as Any, "reason": reason as Any]
        }
        let views: [[String: Any]]
        if topo.views.isEmpty {
            views = topo.destinations.entries.filter { $0.value.kind == "monitor" }.map { e -> [String: Any] in
                ["id": e.key, "label": e.value.label, "destination": e.key, "groups": groups, "looks": ["cam"]]
            }
        } else {
            views = topo.views.entries.map { e -> [String: Any] in
                ["id": e.key, "label": e.value.label, "destination": e.value.destination ?? "",
                 "groups": e.value.groups.isEmpty ? groups : e.value.groups,
                 "looks": e.value.looks.isEmpty ? ["cam"] : e.value.looks]
            }
        }
        let favs: [[String: Any]] = (favorites[projectID] ?? [:]).sorted { $0.key < $1.key }.map { e -> [String: Any] in
            ["slot": e.key, "label": e.value.label,
             "route": ["source": e.value.source, "looks": e.value.looks, "destination": e.value.destination]]
        }
        return ["revision": revision,
                "project": ["id": projectID, "label": topo.label.isEmpty ? projectID : topo.label,
                            "fileRevision": fileRevision],
                "online": true,
                "live": live,
                "liveSince": liveSince.map { Self.iso($0) } as Any,
                "sources": topo.sources.entries.map { e -> [String: Any] in
                    var s: [String: Any] = ["id": e.key, "name": e.value.name, "group": e.value.group]
                    if let n = e.value.n { s["cameraNumber"] = n }
                    return s
                },
                "groups": groups,
                "destinations": dests,
                "views": views,
                "favorites": favs,
                "salvos": salvos]
    }

    /// Re-reads device state; bumps the revision and notifies if any destination changed
    /// (drift, a device going offline). The app calls this on a short timer.
    func poll() {
        var body = snapshot()
        body["revision"] = 0
        let text = Self.encode(body)
        if text != lastSnapshotBody {
            lastSnapshotBody = text
            revision += 1
            onChange()
        }
    }

    private func changed() {
        lastSnapshotBody = nil
        poll()
    }

    func hello() -> [String: Any] {
        ["type": "hello", "protocolVersion": 2, "app": "Nexus", "appVersion": appVersion]
    }

    func snapshotMessage() -> [String: Any] { ["type": "snapshot", "snapshot": snapshot()] }

    private func log(_ entry: [String: Any]) {
        var e = entry
        e["time"] = ISO8601DateFormatter().string(from: Date())
        e["project"] = projectID
        onLog(Self.encode(e))
    }

    /// Compact JSON with sorted keys (stable for change detection), `null` for nil.
    static func encode(_ obj: Any) -> String {
        let clean = scrub(obj)
        guard JSONSerialization.isValidJSONObject(clean),
              let data = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Optional-wrapped `Any` values become NSNull or their payload.
    private static func scrub(_ v: Any) -> Any {
        let m = Mirror(reflecting: v)
        if m.displayStyle == .optional {
            guard let child = m.children.first else { return NSNull() }
            return scrub(child.value)
        }
        if let d = v as? [String: Any] { return d.mapValues(scrub) }
        if let a = v as? [Any] { return a.map(scrub) }
        return v
    }
}
