import Foundation

/// What the Rig State tabs show: a rig-snapshot/1 reading laid over the project's topology,
/// so every port reads as a name and a place instead of an id.
///
/// Pure data, no SwiftUI and no device access: it only looks at the snapshot and the
/// loaded topology, so it can be tested with the fixture snapshot (Tests/RigMap).
///
/// Three views come out of it:
/// - `cables`: one row per physical cable (topology wires), with the name each end shows.
/// - `chains`: each signal traced back from where it ends (a router output, a deck input,
///   an ATEM input fed from another device) through routes and cables to its source.
/// - `devices`: per device, its ports with live names, sources and where they go.
struct RigMap {
    let topo: Topology
    let snapshot: JSONValue
    /// "<subject> <what>" -> what a reset would set; empty when there is no project.
    let expectations: OrderedMap<TopoLayered<String>>
    private let projectNames: [String: String]
    private let wireInto: [String: TopoWire]
    private let wiresFrom: [String: [TopoWire]]

    init(topo: Topology, snapshot: JSONValue, compare: Bool = true) {
        self.topo = topo
        self.snapshot = snapshot
        expectations = compare ? topo.expectations() : OrderedMap()
        var names: [String: String] = [:]
        if compare { for n in topo.targetNames() { names[n.port] = n.text } }
        projectNames = names
        var into: [String: TopoWire] = [:], from: [String: [TopoWire]] = [:]
        for w in topo.wires {
            into[w.dst] = w
            from[w.src, default: []].append(w)
        }
        wireInto = into
        wiresFrom = from
    }

    // MARK: - Names

    enum Name: Equatable {
        /// A name the device holds that someone set.
        case named(String)
        /// The device's own default ("Input 7", "Aux 3").
        case factory(String)
        /// Not a rig device (a camera, a witcam): the project's name for it.
        case project(String)
        /// The device was read but doesn't report a name for this port.
        case notRead
        /// The device is offline or had no tab, so nothing was read.
        case offline

        var text: String {
            switch self {
            case .named(let s), .factory(let s), .project(let s): return s
            case .notRead: return "not read"
            case .offline: return "offline"
            }
        }
        var known: String? {
            switch self {
            case .named(let s), .factory(let s), .project(let s): return s
            case .notRead, .offline: return nil
            }
        }
    }

    var snapshotDevices: OrderedMap<JSONValue> { snapshot["devices"]?.object ?? OrderedMap() }

    func entry(_ devID: String) -> JSONValue? { snapshotDevices[devID] }
    func isOnline(_ devID: String) -> Bool { entry(devID)?["online"]?.truthy == true }

    static func deviceID(_ port: String) -> String {
        Topology.splitPort(port)?.device ?? Topology.devicePart(port)
    }

    /// "ATEM 1 Aux 3", "Cart Videohub In 30", "Color 1".
    func label(_ port: String) -> String {
        if port.hasPrefix("sdk:"), let id = Int(port.dropFirst(4)) { return Self.sdkName(id) }
        if let p = topo.portInfo(port) {
            if p.kind == .internalSource {
                let list = p.device.spec.internalSources
                let what = p.number <= list.count ? list[p.number - 1].label : "Internal \(p.number)"
                return "\(p.device.label) \(what)"
            }
            return topo.portLabel(port)
        }
        guard let (dev, kind, n) = Topology.splitPort(port) else { return port }
        let devLabel = topo.devices[dev]?.label ?? dev
        let word = [TopoPortKind.input: "In", .output: "Out", .aux: "Aux", .multiview: "MV", .internalSource: "Int"][kind] ?? ""
        return "\(devLabel) \(word) \(n)"
    }

    /// Switcher SDK sources that aren't inputs or library internal sources.
    static func sdkName(_ id: Int) -> String {
        switch id {
        case 0: return "Black"
        case 1000: return "Color Bars"
        case 2001: return "Color 1"
        case 2002: return "Color 2"
        case 3010: return "Media Player 1"
        case 3020: return "Media Player 2"
        case 3030: return "Media Player 3"
        case 3040: return "Media Player 4"
        default: return "SDK source \(id)"
        }
    }

    /// True for a device's own default label: "Input 7" on in7, "Aux 3" on aux3.
    static func isFactory(_ name: String, port: String) -> Bool {
        guard let (_, kind, n) = Topology.splitPort(port) else { return false }
        let words: [String]
        switch kind {
        case .input: words = ["input", "in", "camera", "cam"]
        case .output: words = ["output", "out"]
        case .aux: words = ["aux", "auxiliary"]
        case .multiview: words = ["multiview", "mv", "multi view"]
        case .internalSource: return false
        }
        let t = name.lowercased().trimmingCharacters(in: .whitespaces)
        return words.contains { t == "\($0) \(n)" || t == "\($0)\(n)" }
    }

    /// The name the device itself shows for `port`.
    func liveName(_ port: String) -> Name {
        if port.hasPrefix("sdk:") { return .project(label(port)) }
        if let p = topo.portInfo(port), p.kind == .internalSource { return .project(label(port)) }
        let dev = Self.deviceID(port)
        guard let d = entry(dev) else {
            if let s = sourceName(port) { return .project(s) }
            if let d = topo.devices[dev] { return .project(d.label) }
            return .notRead
        }
        guard d["online"]?.truthy == true else { return .offline }
        guard let n = d["names"]?[port]?.string, !n.isEmpty else { return .notRead }
        return Self.isFactory(n, port: port) ? .factory(n) : .named(n)
    }

    /// The name the project gives `port`: what a reset would set, else what the topology
    /// calls the thing on it (a camera, a workstation input, a destination).
    func projectName(_ port: String) -> String? {
        if let n = projectNames[port] { return n }
        if let s = sourceName(port) { return s }
        if let w = wireInto[port], let s = sourceName(w.src) { return s }
        if let src = topo.pinned[port] { return topo.sources[src]?.name ?? src }
        if let m = topo.inputsMeta[port], !m.label.isEmpty { return m.label }
        if let d = topo.destinations[port] { return d.label }
        if let p = topo.portInfo(port), p.kind == .internalSource { return label(port) }
        return nil
    }

    private func sourceName(_ port: String) -> String? {
        topo.sources.values.first { $0.port == port }?.name
    }

    /// The project's value when it differs from what was read, else nil.
    func drift(_ subject: String, _ what: String, live: String?) -> String? {
        let devID = topo.devices[subject] != nil ? subject : Self.deviceID(subject)
        guard let want = expectations["\(subject) \(what)"], isOnline(devID) else { return nil }
        guard let live else { return want.value }
        return Topology.matches(want.value, live) ? nil : want.value
    }

    func nameDrift(_ port: String) -> String? { drift(port, "name", live: liveName(port).known) }

    /// The port an aux or router output selects, as read.
    func selected(_ port: String) -> String? {
        entry(Self.deviceID(port))?["crosspoints"]?[port]?.string
    }

    // MARK: - Cables

    enum Verdict: String {
        case match = "match"
        case differ = "two names"
        case unnamed = "default label"
        case unknown = "one end unknown"
    }

    struct Cable: Identifiable {
        var id: String { src + ">" + dst }
        var src: String
        var dst: String
        var evidence: String
        var srcLabel: String
        var dstLabel: String
        var srcName: Name
        var dstName: Name
        /// What the project calls each end (what a reset would set, or the topology's name).
        var srcProject: String?
        var dstProject: String?
        var verdict: Verdict
    }

    struct CableGroup: Identifiable {
        var id: String { title }
        var title: String
        var cables: [Cable]
    }

    static func normalized(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static func verdict(_ a: Name, _ b: Name) -> Verdict {
        switch (a, b) {
        case (.notRead, _), (.offline, _), (_, .notRead), (_, .offline): return .unknown
        case (.factory, _), (_, .factory): return .unnamed
        default:
            return normalized(a.text) == normalized(b.text) ? .match : .differ
        }
    }

    func cable(_ w: TopoWire) -> Cable {
        let a = liveName(w.src), b = liveName(w.dst)
        return Cable(src: w.src, dst: w.dst, evidence: w.evidence,
                     srcLabel: label(w.src), dstLabel: label(w.dst), srcName: a, dstName: b,
                     srcProject: projectName(w.src), dstProject: projectName(w.dst),
                     verdict: Self.verdict(a, b))
    }

    /// Every cable in the rig and project, grouped by the devices at its two ends.
    var cables: [CableGroup] {
        var groups = OrderedMap<[Cable]>()
        for w in topo.wires {
            let srcDev = Self.deviceID(w.src), dstDev = Self.deviceID(w.dst)
            let from: String
            if entry(srcDev) == nil, let g = topo.sources.values.first(where: { $0.port == w.src })?.group {
                from = g == "array" ? "Camera array" : g.prefix(1).uppercased() + g.dropFirst()
            } else {
                from = topo.devices[srcDev]?.label ?? srcDev
            }
            let to = topo.devices[dstDev]?.label ?? dstDev
            let title: String
            if w.evidence == "workstation" || w.evidence == "insert" {
                title = "\(topo.devices[srcDev]?.spec.behaviour == "matrix" ? from : to) workstation loops"
            } else {
                title = srcDev == dstDev ? "\(from) loopbacks" : "\(from) → \(to)"
            }
            var list = groups[title] ?? []
            list.append(cable(w))
            groups[title] = list
        }
        return groups.entries.map { CableGroup(title: $0.key, cables: $0.value) }
    }

    // MARK: - Signal chains

    enum Link: String {
        /// A physical cable into the next hop.
        case cable
        /// A route inside a device (router crosspoint, ATEM aux source).
        case route
    }

    struct Hop: Identifiable {
        var id: String { port }
        var port: String
        var label: String
        var name: Name
        var project: String?
        var drift: String?
        /// How the signal gets from this hop to the next one; nil on the last.
        var link: Link?
    }

    struct Chain: Identifiable {
        var id: String { end }
        var end: String
        var hops: [Hop]
        /// True when the signal crosses a cable between two rig devices.
        var crossesDevices: Bool
        /// Something along the way differs from the project.
        var drifts: Bool
    }

    func hop(_ port: String, link: Link?) -> Hop {
        let name = liveName(port)
        var d = nameDrift(port)
        if d == nil, let sel = selected(port) { d = drift(port, "source", live: sel).map { "source \(label($0))" } }
        return Hop(port: port, label: label(port), name: name, project: projectName(port), drift: d, link: link)
    }

    /// The signal arriving at `end`, traced back to where it starts.
    func trace(_ end: String) -> [Hop] {
        var hops = [hop(end, link: nil)]
        var cur = end, seen: Set<String> = [end]
        for _ in 0..<12 {
            let next: String, link: Link
            if let sel = selected(cur) {
                next = sel; link = .route
            } else if let w = wireInto[cur] {
                next = w.src; link = .cable
            } else {
                break
            }
            guard seen.insert(next).inserted else { break }
            hops.insert(hop(next, link: link), at: 0)
            cur = next
        }
        return hops
    }

    /// Ports of `kind` a device has: from its model, else from what the snapshot holds.
    func ports(_ devID: String, _ kind: TopoPortKind) -> [String] {
        let spec = topo.devices[devID]?.spec
        let count: Int?
        switch kind {
        case .input: count = spec?.inputs
        case .output: count = spec?.outputs
        case .aux: count = spec.map(\.selectorCount)
        case .multiview: count = spec.map(\.compositeCount)
        case .internalSource: count = spec.map { $0.internalSources.count }
        }
        if let count, count > 0 { return (1...count).map { "\(devID).\(kind.rawValue)\($0)" } }
        let d = entry(devID)
        var found = Set<Int>()
        for key in (d?["names"]?.object?.keys ?? []) + (d?["crosspoints"]?.object?.keys ?? [])
            + (d?["multiviews"]?.object?.keys ?? []) {
            if let s = Topology.splitPort(key), s.device == devID, s.kind == kind { found.insert(s.number) }
        }
        return found.sorted().map { "\(devID).\(kind.rawValue)\($0)" }
    }

    func driver(_ devID: String) -> String? {
        if let d = topo.devices[devID]?.spec.driver { return d }
        guard let e = entry(devID) else { return nil }
        if e["multiviews"] != nil { return "atem" }
        if e["settings"] != nil { return "hyperdeck" }
        return e["crosspoints"] != nil ? "videohub" : nil
    }

    /// Every signal that ends somewhere on the rig: router outputs, deck inputs, and
    /// ATEM inputs fed by a cable from another rig device.
    var chains: [Chain] {
        var ends: [String] = []
        for devID in snapshotDevices.keys {
            switch driver(devID) {
            case "videohub": ends += ports(devID, .output)
            case "hyperdeck": ends.append("\(devID).in1")
            case "atem":
                ends += ports(devID, .input).filter { p in
                    guard let w = wireInto[p] else { return false }
                    let src = Self.deviceID(w.src)
                    return src != devID && entry(src) != nil
                }
            default: break
            }
        }
        return ends.map { end -> Chain in
            let hops = trace(end)
            var crosses = false
            for (i, h) in hops.enumerated() where h.link == .cable && i + 1 < hops.count {
                if entry(Self.deviceID(h.port)) != nil, Self.deviceID(h.port) != Self.deviceID(hops[i + 1].port) {
                    crosses = true
                }
            }
            return Chain(end: end, hops: hops, crossesDevices: crosses, drifts: hops.contains { $0.drift != nil })
        }
    }

    // MARK: - Devices

    struct DeviceSummary: Identifiable {
        var id: String
        var label: String
        var driver: String?
        var online: Bool
        var address: String?
        var standard: String?
        var standardDrift: String?
        var driftCount: Int
        /// Set for a device Nexus can't read (a USB converter or LUT box): how it is set instead.
        var control: String? = nil
    }

    var devices: [DeviceSummary] {
        read + topo.devices.entries.compactMap { pair -> DeviceSummary? in
            guard snapshotDevices[pair.key] == nil, let c = pair.value.spec.control else { return nil }
            let how = [c.transport?.uppercased(), c.vendorApp.map { "set in \($0)" }].compactMap { $0 }
            let model = pair.value.spec.raw["vendor"]?.string.map { "\($0) \(pair.value.model)" } ?? pair.value.model
            return DeviceSummary(id: pair.key, label: pair.value.label, driver: nil, online: false, address: nil,
                                 standard: nil, standardDrift: nil, driftCount: 0,
                                 control: ([model] + how + ["not read by Nexus"]).joined(separator: " · "))
        }
    }

    private var read: [DeviceSummary] {
        snapshotDevices.entries.map { pair -> DeviceSummary in
            let devID = pair.key, e = pair.value
            let std = e["standard"]?.string
            let prefix = devID + "."
            let n = expectations.keys.filter { key in
                guard key.hasPrefix(prefix) || key.hasPrefix(devID + " ") else { return false }
                let space = key.firstIndex(of: " ")!
                let subject = String(key[..<space]), what = String(key[key.index(after: space)...])
                return liveDrift(subject, what) != nil
            }.count
            return DeviceSummary(id: devID, label: topo.devices[devID]?.label ?? devID, driver: driver(devID),
                                 online: e["online"]?.truthy == true, address: e["address"]?.string,
                                 standard: std, standardDrift: drift(devID, "standard", live: std), driftCount: n)
        }
    }

    /// Drift for one expectation key, reading the live value the way driftLines does.
    func liveDrift(_ subject: String, _ what: String) -> String? {
        let devID = topo.devices[subject] != nil ? subject : Self.deviceID(subject)
        guard let d = entry(devID), d["online"]?.truthy == true else { return nil }
        let live: String?
        switch what {
        case "standard": live = d["standard"]?.string
        case "name": live = d["names"]?[subject]?.string
        case "source": live = d["crosspoints"]?[subject]?.string
        case "layout": live = d["multiviews"]?[subject]?["layout"].map(\.pythonString)
        default:
            if what.hasPrefix("window ") {
                live = d["multiviews"]?[subject]?["windows"]?[String(what.dropFirst(7))]?.string
            } else {
                live = d["settings"]?[what].map(\.pythonString)
            }
        }
        return drift(subject, what, live: live)
    }

    struct RouterRow: Identifiable {
        var id: String { output }
        var output: String
        var number: Int
        var outputName: Name
        var outputProject: String?
        var outputDrift: String?
        var input: String?
        var inputName: Name?
        var inputProject: String?
        /// What feeds the routed input, from the cabling: "ATEM 1 Aux 1 “Cart Return 1” ← Program".
        var feed: String?
        var routeDrift: String?
        /// Renamed, not one-to-one, fed over a cable, or the project wants something.
        var notable: Bool
    }

    /// A short description of what feeds `port` from upstream, two hops at most.
    func feed(_ port: String) -> String? {
        let hops = trace(port).dropLast()
        guard let last = hops.last else { return projectName(port) }
        var s = last.label
        if let n = last.name.known, n != last.label { s += " “\(n)”" }
        if hops.count >= 2 {
            let before = hops[hops.count - 2]
            s += " ← " + (before.name.known.map { "\(before.label) “\($0)”" } ?? before.label)
        }
        return s
    }

    func routerRows(_ devID: String) -> [RouterRow] {
        ports(devID, .output).map { out -> RouterRow in
            let n = Topology.splitPort(out)?.number ?? 0
            let inp = selected(out)
            let oName = liveName(out)
            let iName = inp.map(liveName)
            let routeDrift = drift(out, "source", live: inp).map(label)
            let oDrift = nameDrift(out)
            let oneToOne = inp.flatMap { Topology.splitPort($0)?.number } == n
            var notable = !oneToOne || routeDrift != nil || oDrift != nil
            if case .named = oName { notable = true }
            if case .named? = iName { notable = true }
            if let inp, let w = wireInto[inp], entry(Self.deviceID(w.src)) != nil { notable = true }
            return RouterRow(output: out, number: n, outputName: oName, outputProject: projectName(out),
                             outputDrift: oDrift, input: inp, inputName: iName,
                             inputProject: inp.flatMap(projectName), feed: inp.flatMap(feed),
                             routeDrift: routeDrift, notable: notable)
        }
    }

    struct AuxRow: Identifiable {
        var id: String { port }
        var port: String
        var number: Int
        var name: Name
        var nameDrift: String?
        var source: String?
        var sourceLabel: String?
        var sourceName: String?
        var sourceDrift: String?
        /// Where the aux's cable goes: "Cart Videohub In 30 “ATEM 1 Aux 1”".
        var goesTo: [String]
        var pinned: String?
    }

    func auxRows(_ devID: String) -> [AuxRow] {
        ports(devID, .aux).compactMap { port -> AuxRow? in
            let src = selected(port)
            let name = liveName(port)
            if src == nil, case .notRead = name, wiresFrom[port] == nil { return nil }
            let goes = (wiresFrom[port] ?? []).map { w -> String in
                let n = liveName(w.dst).known.map { " “\($0)”" } ?? ""
                return label(w.dst) + n
            }
            return AuxRow(port: port, number: Topology.splitPort(port)?.number ?? 0, name: name,
                          nameDrift: nameDrift(port), source: src, sourceLabel: src.map(label),
                          sourceName: src.flatMap { liveName($0).known ?? projectName($0) },
                          sourceDrift: drift(port, "source", live: src).map(label), goesTo: goes,
                          pinned: topo.pinned[port].map { topo.sources[$0]?.name ?? $0 })
        }
    }

    struct InputRow: Identifiable {
        var id: String { port }
        var port: String
        var number: Int
        var name: Name
        var project: String?
        var fedBy: String?
    }

    func inputRows(_ devID: String) -> [InputRow] {
        ports(devID, .input).map { port -> InputRow in
            let w = wireInto[port]
            let fed = w.map { w -> String in
                let n = liveName(w.src).known
                return n.map { "\(label(w.src)) “\($0)”" } ?? label(w.src)
            }
            return InputRow(port: port, number: Topology.splitPort(port)?.number ?? 0, name: liveName(port),
                            project: projectName(port), fedBy: fed)
        }
    }

    struct MultiviewWindow: Identifiable {
        var id: Int { number }
        var number: Int
        var label: String
        var drift: String?
    }

    struct MultiviewView: Identifiable {
        var id: String { port }
        var port: String
        var layout: String?
        var layoutDrift: String?
        var windows: [MultiviewWindow]
        var goesTo: [String]
    }

    func multiviews(_ devID: String) -> [MultiviewView] {
        let mvs = entry(devID)?["multiviews"]?.object ?? OrderedMap()
        return mvs.entries.map { pair -> MultiviewView in
            let port = pair.key, spec = pair.value
            let layout = spec["layout"].map(\.pythonString)
            let wins = (spec["windows"]?.object ?? OrderedMap()).entries.compactMap { pair -> (Int, String, String?)? in
                guard let n = Int(pair.key), let src = pair.value.string else { return nil }
                let name = liveName(src).known ?? projectName(src)
                var text = label(src)
                if let name, let sp = Topology.splitPort(src) { text = "\(name) (\(sp.kind.rawValue)\(sp.number))" }
                return (n, text, drift(port, "window \(n)", live: src).map(label))
            }.sorted { $0.0 < $1.0 }
            return MultiviewView(port: port, layout: layout, layoutDrift: drift(port, "layout", live: layout),
                                 windows: wins.map { MultiviewWindow(number: $0.0, label: $0.1, drift: $0.2) },
                                 goesTo: (wiresFrom[port] ?? []).map { label($0.dst) })
        }
    }

    struct Setting: Identifiable {
        var id: String { key }
        var key: String
        var value: String
        var drift: String?
    }

    func settings(_ devID: String) -> [Setting] {
        var keys = (entry(devID)?["settings"]?.object?.keys ?? [])
        for k in expectations.keys where k.hasPrefix(devID + " ") {
            let what = String(k.dropFirst(devID.count + 1))
            if what != "standard", !keys.contains(what) { keys.append(what) }
        }
        return keys.map { k -> Setting in
            let v = entry(devID)?["settings"]?[k].map(\.pythonString)
            return Setting(key: k.replacingOccurrences(of: "_", with: " "), value: v ?? "—",
                           drift: isOnline(devID) ? drift(devID, k, live: v) : expectations["\(devID) \(k)"]?.value)
        }
    }

    // MARK: - Cables Nexus can guess

    /// Ports that drive a cable on the rig's own devices: ATEM auxes and multiviews,
    /// router outputs.
    var cableSources: [String] {
        snapshotDevices.keys.flatMap { devID -> [String] in
            switch driver(devID) {
            case "atem": return ports(devID, .aux) + ports(devID, .multiview)
            case "videohub": return ports(devID, .output)
            default: return []
            }
        }
    }

    /// Ports that receive a cable on the rig's own devices: ATEM and router inputs, a
    /// deck's record input.
    var cableDestinations: [String] {
        snapshotDevices.keys.flatMap { devID -> [String] in
            switch driver(devID) {
            case "atem", "videohub": return ports(devID, .input)
            case "hyperdeck": return ["\(devID).in1"]
            default: return []
            }
        }
    }

    struct Suggestion: Identifiable {
        var id: String { src + ">" + dst }
        var src: String
        var dst: String
        var srcLabel: String
        var dstLabel: String
        /// Why Nexus thinks this cable exists, in words.
        var why: String
    }

    /// Cables the names imply but the rig file doesn't have: an input named after an
    /// output ("ATEM 1 Aux 1", "Atem1 aux2"), both ends with the same name ("Cart Return 1"),
    /// or an aux named for a deck ("HD1 Record"). Only one guess per port, and none for a
    /// port already cabled. These are guesses until someone adds them and traces them.
    var suggestedCables: [Suggestion] {
        var usedSrc = Set(topo.wires.map(\.src)), usedDst = Set(topo.wires.map(\.dst))
        let sources = cableSources.filter { !usedSrc.contains($0) }
        var out: [Suggestion] = []
        for dst in cableDestinations where !usedDst.contains(dst) {
            let dstDev = Self.deviceID(dst)
            var match: (String, String)?
            if driver(dstDev) == "hyperdeck" {
                let n = Self.normalized(dstDev)
                let dev = Self.normalized(topo.devices[dstDev]?.label ?? dstDev)
                for src in sources where Self.deviceID(src) != dstDev {
                    guard case .named(let m) = liveName(src) else { continue }
                    let nm = Self.normalized(m)
                    if (nm.hasPrefix(n) && nm.contains("rec")) || (!dev.isEmpty && nm.contains(dev)) {
                        match = (src, "\(label(src)) is called “\(m)”"); break
                    }
                }
            } else if case .named(let name) = liveName(dst) {
                let nn = Self.normalized(name)
                for src in sources where Self.deviceID(src) != dstDev {
                    if Self.normalized(label(src)) == nn {
                        match = (src, "\(label(dst)) is called “\(name)”"); break
                    }
                    if case .named(let m) = liveName(src), Self.normalized(m) == nn {
                        match = (src, "both ends are called “\(name)”"); break
                    }
                }
            }
            guard let (src, why) = match, !usedSrc.contains(src) else { continue }
            usedSrc.insert(src)
            usedDst.insert(dst)
            out.append(Suggestion(src: src, dst: dst, srcLabel: label(src), dstLabel: label(dst), why: why))
        }
        return out
    }

    /// The cable list as text, for --rig-report and tests.
    var cableReport: [String] {
        cables.flatMap { g -> [String] in
            ["\(g.title):"] + g.cables.map { c in
                "  \(c.srcLabel) “\(c.srcName.text)” -> \(c.dstLabel) “\(c.dstName.text)”"
                    + " [project: \(c.srcProject ?? "-") / \(c.dstProject ?? "-")]" + " \(c.verdict.rawValue) (\(c.evidence))"
            }
        }
    }

    /// The signal chains as text, for --rig-report and tests.
    var chainReport: [String] {
        chains.filter(\.crossesDevices).map { ch -> String in
            ch.hops.map { h -> String in
                let n = h.name.known.flatMap { $0 == h.label ? nil : " “\($0)”" } ?? ""
                let d = h.drift.map { " [want \($0)]" } ?? ""
                let arrow = h.link == .cable ? " =cable=> " : h.link == .route ? " -> " : ""
                return h.label + n + d + arrow
            }.joined()
        }
    }

    /// The snapshot with every ATEM input name taken out. Nexus reads them to show where
    /// cables land but doesn't set them yet, so a captured default must not carry them.
    static func withoutATEMInputNames(_ snap: JSONValue, topo: Topology) -> JSONValue {
        guard var root = snap.object, var devs = root["devices"]?.object else { return snap }
        for (devID, d) in devs.entries {
            guard topo.devices[devID]?.spec.driver == "atem", var e = d.object, let names = e["names"]?.object else { continue }
            var kept = OrderedMap<JSONValue>()
            for (port, v) in names.entries where Topology.splitPort(port)?.kind != .input { kept[port] = v }
            e["names"] = .object(kept)
            devs[devID] = .object(e)
        }
        root["devices"] = .object(devs)
        return .object(root)
    }
}

/// A rig file Nexus wrote itself (Capture as New Rig): comment lines, then JSON (valid YAML),
/// with a json/ mirror that Nexus loads. Cables are added to and removed from its `wires`.
/// A hand-written rig file (YAML proper) is never rewritten: `read` returns nil for it.
enum RigFile {
    static func read(_ yaml: URL) -> (header: String, body: OrderedMap<JSONValue>)? {
        guard let text = try? String(contentsOf: yaml, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\n")
        let header = lines.prefix { $0.hasPrefix("#") }
        let rest = lines.dropFirst(header.count).joined(separator: "\n")
        guard let doc = try? OrderedJSON.parse(Data(rest.utf8)), let obj = doc.object else { return nil }
        return (header.map { $0 + "\n" }.joined(), obj)
    }

    /// Appends the cables not already there; returns how many it added.
    static func add(_ cables: [(src: String, dst: String, evidence: String)], to wires: inout [JSONValue]) -> Int {
        var added = 0
        for c in cables where !c.src.isEmpty && !c.dst.isEmpty
            && !wires.contains(where: { $0["from"]?.string == c.src && $0["to"]?.string == c.dst }) {
            var w = OrderedMap<JSONValue>()
            w["from"] = .string(c.src)
            w["to"] = .string(c.dst)
            w["evidence"] = .string(c.evidence)
            wires.append(.object(w))
            added += 1
        }
        return added
    }

    /// Takes a cable out; false if it wasn't there.
    static func remove(src: String, dst: String, from wires: inout [JSONValue]) -> Bool {
        let before = wires.count
        wires.removeAll { $0["from"]?.string == src && $0["to"]?.string == dst }
        return wires.count != before
    }

    /// Applies `change` to the file's wires and writes the yaml (same header) and its json
    /// mirror. Returns what `change` said, or nil (and writes nothing) for a hand-written file.
    static func edit(yaml: URL, json: URL, _ change: (inout [JSONValue]) -> String) throws -> String? {
        guard let file = read(yaml) else { return nil }
        var doc = file.body
        var wires = doc["wires"]?.array ?? []
        let outcome = change(&wires)
        doc["wires"] = .array(wires)
        let text = JSONValue.object(doc).serialized() + "\n"
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((file.header + text).utf8).write(to: yaml, options: .atomic)
        try Data(text.utf8).write(to: json, options: .atomic)
        return outcome
    }
}
