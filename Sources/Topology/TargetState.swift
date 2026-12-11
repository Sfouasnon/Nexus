import Foundation

// Port of topo.py's target state: what a reset to a project sets on its rig. The rig's
// `default:`, then the show type's `state:`, then the project's `state:`, merged key by
// key; each value remembers the layer it came from. Planning only: nothing here talks to
// hardware. Messages and print order match topo.py byte for byte (golden/state-*.txt).

/// A value and the layer that set it: "default", "showtype" or "project".
struct TopoLayered<T: Equatable>: Equatable {
    var value: T
    var layer: String
}

struct TopoWindowTarget: Equatable {
    var window: Int           // 1-based; the ATEM driver converts
    var source: String
    var layer: String
}

struct TopoMultiviewTarget: Equatable {
    /// "programTop" ... or a raw 0-15 quadrant mask, as written.
    var layout: TopoLayered<JSONValue>?
    /// In the order first set (topo.py dict order); print sorted by window.
    var windows: [TopoWindowTarget] = []

    mutating func set(window: Int, source: String, layer: String) {
        let w = TopoWindowTarget(window: window, source: source, layer: layer)
        if let i = windows.firstIndex(where: { $0.window == window }) { windows[i] = w } else { windows.append(w) }
    }
}

struct TopoTargetState: Equatable {
    var standard: TopoLayered<String>?
    var names = OrderedMap<TopoLayered<String>>()             // port -> text
    var routes = OrderedMap<TopoLayered<String>>()            // destination -> source id
    var multiviews = OrderedMap<TopoMultiviewTarget>()        // "atem1.mv1" -> layout + windows
    var decks = OrderedMap<OrderedMap<TopoLayered<String>>>() // device -> setting -> value
    var plans = OrderedMap<RoutePlan>()                       // destination -> resolved route

    /// Merges `(layer, block)` pairs in order; later layers win key by key.
    static func merge(_ layers: [(String, JSONValue?)]) -> TopoTargetState {
        var t = TopoTargetState()
        for (layer, maybeBlock) in layers {
            guard let block = maybeBlock, let obj = block.object else { continue }
            if let s = obj["standard"], !s.isNull {
                t.standard = TopoLayered(value: s.pythonString, layer: layer)
            }
            for (port, text) in obj["names"]?.object ?? OrderedMap() {
                t.names[port] = TopoLayered(value: text.pythonString, layer: layer)
            }
            for (dest, src) in obj["routes"]?.object ?? OrderedMap() {
                t.routes[dest] = TopoLayered(value: src.pythonString, layer: layer)
            }
            for (mv, spec) in obj["multiviews"]?.object ?? OrderedMap() {
                var cur = t.multiviews[mv] ?? TopoMultiviewTarget()
                if let l = spec["layout"], !l.isNull { cur.layout = TopoLayered(value: l, layer: layer) }
                if let list = spec["windows"]?.array {
                    for (i, src) in list.enumerated() { cur.set(window: i + 1, source: src.pythonString, layer: layer) }
                } else {
                    for (k, src) in spec["windows"]?.object ?? OrderedMap() {
                        guard let n = Int(k) else { continue }
                        cur.set(window: n, source: src.pythonString, layer: layer)
                    }
                }
                t.multiviews[mv] = cur
            }
            for (dev, settings) in obj["decks"]?.object ?? OrderedMap() {
                var cur = t.decks[dev] ?? OrderedMap()
                for (k, v) in settings.object ?? OrderedMap() { cur[k] = TopoLayered(value: v.pythonString, layer: layer) }
                t.decks[dev] = cur
            }
        }
        return t
    }
}

extension Topology {
    static let multiviewLayouts = ["programTop", "programBottom", "programLeft", "programRight"]
    /// HyperDeck `configuration:` values a reset may set (verify on hardware). nil = any text;
    /// {date} in record_prefix becomes YYYYMMDD when the reset runs.
    static let deckSettings: [(key: String, allowed: [String]?)] = [
        ("record_prefix", nil),
        ("video_input", ["SDI", "HDMI", "optical"]),
        ("timecode_input", ["external", "embedded", "preset", "clip"]),
    ]
    static let atemNameMax = 20
    private static let standardPattern = try! NSRegularExpression(
        pattern: #"^(720p|1080[pi]|2160p|4320p)(23\.98|24|25|29\.97|30|47\.95|48|50|59\.94|60)$"#)

    static func isKnownStandard(_ s: String) -> Bool {
        standardPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// True if `source` can be picked on `dev`: cabled into one of its inputs, or its own.
    func feedsSwitcher(_ source: String, _ dev: TopoDevice) -> Bool {
        guard let port = sources[source]?.port else { return false }
        if port.hasPrefix(dev.id + ".int") { return true }
        return wires.contains { $0.src == port && $0.dst.hasPrefix(dev.id + ".in") }
    }

    /// Merges and checks the target state. Called by the loader after `validate()`.
    mutating func loadState(_ layers: [(String, JSONValue?)]) {
        var t = TopoTargetState.merge(layers)
        if let s = t.standard, !Self.isKnownStandard(s.value) {
            error("state (\(s.layer)): standard \(s.value) is not a video standard Nexus knows (e.g. 2160p23.98)")
        }
        for (port, n) in t.names {
            guard let info = portInfo(port) else {
                error("state (\(n.layer)): names: no port \(port)")
                continue
            }
            let driver = info.device.spec.driver
            if driver == "atem" && info.kind == .input {
                error("state (\(n.layer)): names: \(port) is an ATEM input; ATEM input names stay "
                      + "generic on the switcher (Nexus Space #4)")
            } else if driver != "atem" && driver != "videohub" {
                error("state (\(n.layer)): names: \(info.device.label) has no port names Nexus can set")
            }
        }
        for (mv, spec) in t.multiviews {
            guard let info = portInfo(mv), info.kind == .multiview else {
                error("state: multiviews: no multiview \(mv)")
                continue
            }
            let dev = info.device
            if let l = spec.layout {
                let ok: Bool
                switch l.value {
                case .string(let s): ok = Self.multiviewLayouts.contains(s)
                case .int(let i): ok = (0...15).contains(i)
                default: ok = false
                }
                if !ok {
                    error("state (\(l.layer)): \(mv): layout \(l.value.pythonString) is not programTop, programBottom, "
                          + "programLeft, programRight or 0-15")
                }
            }
            let count = dev.spec.raw["composites"]?["windows"]?.int ?? 16
            for w in spec.windows {
                if w.window < 1 || w.window > count {
                    error("state (\(w.layer)): \(mv): no window \(w.window) (1-\(count))")
                } else if sources[w.source] == nil {
                    error("state (\(w.layer)): \(mv) window \(w.window): unknown source \(w.source)")
                } else if !feedsSwitcher(w.source, dev) {
                    error("state (\(w.layer)): \(mv) window \(w.window): \(sources[w.source]!.name) "
                          + "is not an input of \(dev.label)")
                }
            }
        }
        var st = PlantSnapshot()
        for (dest, r) in t.routes {
            let plan = resolve(source: r.value, destination: dest, state: st)
            guard plan.ok else {
                error("state (\(r.layer)): route \(r.value) -> \(dest) refused: \(plan.refusal?.message ?? "")")
                continue
            }
            st.commit(plan, in: self)
            t.plans[dest] = plan
        }
        for (devID, settings) in t.decks {
            guard let dev = devices[devID], dev.spec.driver == "hyperdeck" else {
                error("state: decks: \(devID) is not a HyperDeck")
                continue
            }
            for (key, v) in settings {
                if key == "file_format" {
                    error("state (\(v.layer)): \(devID): file_format is set by deck setup, not by a "
                          + "reset (it can reboot the deck)")
                } else if let rule = Self.deckSettings.first(where: { $0.key == key }) {
                    if let allowed = rule.allowed, !allowed.contains(v.value) {
                        error("state (\(v.layer)): \(devID): \(key) \(v.value) is not one of "
                              + allowed.joined(separator: ", "))
                    }
                } else {
                    error("state (\(v.layer)): \(devID): unknown deck setting \(key)")
                }
            }
        }
        target = t
        for n in targetNames() {
            guard let dev = portInfo(n.port)?.device, dev.spec.driver == "atem" else { continue }
            let scalars = n.text.unicodeScalars
            if !(1...Self.atemNameMax).contains(scalars.count) || !scalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) {
                error("state (\(n.origin)): name '\(n.text)' for \(n.port) must be 1-\(Self.atemNameMax) "
                      + "printable ASCII characters on an ATEM")
            }
        }
    }

    /// A device port as people say it: "ATEM 1 Aux 1", or "Cart LUT box A" when it has one.
    func portLabel(_ port: String) -> String {
        guard let p = portInfo(port) else { return port }
        if (p.kind == .input || p.kind == .output) && p.number == 1
            && portInfo("\(p.device.id).\(p.kind.rawValue)2") == nil {
            return p.device.label
        }
        let word: String
        switch p.kind {
        case .input: word = "In"
        case .output: word = "Out"
        case .aux: word = "Aux"
        case .multiview: word = "MV"
        case .internalSource: word = "Int"
        }
        return "\(p.device.label) \(word) \(p.number)"
    }

    /// Input port -> the wire feeding it, last one winning, as topo.py's validate() builds it.
    private var fedBy: [String: TopoWire] {
        var out: [String: TopoWire] = [:]
        for w in wires {
            guard let si = portInfo(w.src), si.kind.isOutput, let di = portInfo(w.dst), di.kind == .input else { continue }
            out[w.dst] = w
        }
        return out
    }

    /// The label a port gets when no layer names it, and why. nil: Nexus leaves it alone.
    func derivedName(_ port: String, fedBy: [String: TopoWire]) -> (text: String, origin: String)? {
        guard let p = portInfo(port) else { return nil }
        let matrix = p.device.spec.behaviour == "matrix"
        if matrix && p.kind == .input {
            let w = fedBy[port]
            let src = w.flatMap { w in sources.values.first { $0.port == w.src } }
            if let src, let w, w.evidence != "workstation", w.evidence != "insert" { return (src.name, "source") }
            if let meta = inputsMeta[port] { return (meta.label, "workstation") }
            if let src { return (src.name, "source") }
            if let w { return (portLabel(w.src), "wire") }
            return nil
        }
        if matrix && p.kind == .output {
            if let d = destinations[port] { return (d.label, "destination") }
            if let w = wires.first(where: { $0.src == port }) { return (portLabel(w.dst), "wire") }
            return nil
        }
        if p.kind == .aux, let w = wires.first(where: { $0.src == port }), let d = destinations[w.dst] {
            return (d.label, "destination")
        }
        return nil
    }

    /// Every port name a reset sets, device by device: explicit names and derived ones.
    func targetNames() -> [(port: String, text: String, origin: String)] {
        let fed = fedBy
        let kindOrder: [TopoPortKind: Int] = [.input: 0, .output: 1, .aux: 2, .multiview: 3, .internalSource: 4]
        var out: [(port: String, text: String, origin: String)] = []
        for dev in devices.values {
            var ports = target.names.keys.filter { Topology.splitPort($0)?.device == dev.id && portInfo($0) != nil }
            if dev.spec.behaviour == "matrix" {
                ports += (0..<(dev.spec.inputs ?? 0)).map { "\(dev.id).in\($0 + 1)" }
                ports += (0..<(dev.spec.outputs ?? 0)).map { "\(dev.id).out\($0 + 1)" }
            }
            if dev.spec.driver == "atem" {
                ports += (0..<dev.spec.selectorCount).map { "\(dev.id).aux\($0 + 1)" }
            }
            var seen = Set<String>()
            let ordered = ports.filter { seen.insert($0).inserted }.sorted { a, b in
                let pa = portInfo(a)!, pb = portInfo(b)!
                return (kindOrder[pa.kind]!, pa.number) < (kindOrder[pb.kind]!, pb.number)
            }
            for p in ordered {
                if let n = target.names[p] {
                    out.append((p, n.value, n.layer))
                } else if let d = derivedName(p, fedBy: fed) {
                    out.append((p, d.text, d.origin))
                }
            }
        }
        return out
    }

    /// The reset target as text, the same lines `topo.py state` prints.
    func stateReport() -> [String] {
        var lines = ["\(project): rig \(rig ?? "-"), show type \(showtype ?? "-")"]
        if let s = target.standard { lines.append("standard: \(s.value) (\(s.layer))") }
        lines.append("names:")
        for n in targetNames() { lines.append("  \(n.port)  \(n.text) (\(n.origin))") }
        lines.append("multiviews:")
        for (mv, spec) in target.multiviews {
            let layout = spec.layout.map { " layout \($0.value.pythonString) (\($0.layer))" } ?? ""
            let wins = spec.windows.sorted { $0.window < $1.window }
                .map { "\($0.window) \(sources[$0.source]?.name ?? $0.source)" }.joined(separator: ", ")
            lines.append("  \(mv)\(layout): \(wins)")
        }
        lines.append("routes:")
        for (dest, r) in target.routes {
            let name = sources[r.value]?.name ?? r.value
            let via = target.plans[dest].map { " via " + $0.resources.joined(separator: ", ") } ?? " REFUSED"
            lines.append("  \(dest) <- \(name) (\(r.layer))\(via)")
        }
        for (res, src) in pinned {
            lines.append("  \(res) <- \(sources[src]?.name ?? src) (pinned)")
        }
        lines.append("decks:")
        for (dev, settings) in target.decks {
            lines.append("  \(dev): " + settings.entries.map { "\($0.key) \($0.value.value) (\($0.value.layer))" }
                .joined(separator: ", "))
        }
        for i in issues { lines.append("  [\(i.level.rawValue)] \(i.message)") }
        return lines
    }
}
