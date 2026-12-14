import Foundation

/// Reads the live rig into a rig-snapshot/1 document. Read only: it looks at the state the
/// open hardware tabs already hold (ATEM published state, RouterStore, DeckStore) and sends
/// nothing to any device.
///
/// Snapshot ports are 1-based model ports, so the file means the same thing to topo.py and
/// Swift. Only here converts: Videohub protocol ports are 0-based, ATEM auxes and multiview
/// windows are 0-based indices, and ATEM sources are Switcher SDK ids (input N = id N,
/// internal sources from equipment.yaml, anything else is written `sdk:<id>`).
///
/// ATEM input names are read so Rig State can show what each cable lands on, but Nexus
/// doesn't set them yet (Nexus Space #4): `RigStateModel.captureDefault` strips them, so a
/// captured default never carries them and a reset never writes them.
@MainActor
struct RigReader {
    let workspace: Workspace

    struct Reading {
        var snapshot: JSONValue
        /// How each project device was matched to a tab, as the sheet shows it.
        var mapping: [String]
        /// Project devices that were matched to a tab that is offline, or to no tab.
        var offline: [String]
    }

    func read(_ topo: Topology, by: String, now: Date = Date()) -> Reading {
        var devices = OrderedMap<JSONValue>()
        var mapping: [String] = []
        var offline: [String] = []
        func record(_ dev: TopoDevice, _ entry: OrderedMap<JSONValue>?, how: String, kind: String) {
            guard var entry else {
                mapping.append("\(dev.label) (\(dev.id)) -> no \(kind) tab")
                offline.append(dev.id)
                var off = OrderedMap<JSONValue>()
                off["online"] = .bool(false)
                devices[dev.id] = .object(off)
                return
            }
            mapping.append("\(dev.label) (\(dev.id)) -> \(how)")
            if entry["online"] != .bool(true) { offline.append(dev.id) }
            if entry["online"] == nil { entry["online"] = .bool(false) }
            devices[dev.id] = .object(entry)
        }

        let all = topo.devices.values
        let atems = Self.assign(all.filter { $0.spec.driver == "atem" }, workspace.atems,
                                address: { $0.bridge.switcherAddress(0) })
        let routers = Self.assign(all.filter { $0.spec.driver == "videohub" }, workspace.routers,
                                  address: { $0.store.host })
        let decks = Self.assign(all.filter { $0.spec.driver == "hyperdeck" }, workspace.hyperdecks,
                                address: { $0.host })
        for dev in all {
            if let m = atems[dev.id] ?? nil {
                record(dev, atem(dev, m.0), how: "ATEM tab \"\(m.0.displayName)\" \(m.1)", kind: "ATEM")
            } else if let m = routers[dev.id] ?? nil {
                record(dev, router(dev, m.0), how: "Videohub tab \"\(m.0.displayName)\" \(m.1)", kind: "Videohub")
            } else if let m = decks[dev.id] ?? nil {
                record(dev, deck(dev, m.0), how: "HyperDeck tab \"\(m.0.name)\" \(m.1)", kind: "HyperDeck")
            } else if atems[dev.id] != nil {
                record(dev, nil, how: "", kind: "ATEM")
            } else if routers[dev.id] != nil {
                record(dev, nil, how: "", kind: "Videohub")
            } else if decks[dev.id] != nil {
                record(dev, nil, how: "", kind: "HyperDeck")
            }
        }
        var snap = OrderedMap<JSONValue>()
        snap["schema"] = .string("rig-snapshot/1")
        snap["rig"] = topo.rig.map { .string($0) } ?? .null
        snap["project"] = .string(topo.project)
        snap["taken"] = .string(ISO8601DateFormatter().string(from: now))
        snap["by"] = .string(by)
        snap["devices"] = .object(devices)
        return Reading(snapshot: .object(snap), mapping: mapping, offline: offline)
    }

    /// A project-less topology with one device per open hardware tab, so Read Rig works with
    /// no Topology project: ATEMs atem1..., Videohubs vh1..., HyperDecks hd1..., each at its
    /// tab's address. The specs carry only what the reader needs (driver, aux and multiview
    /// counts), so ATEM sources are written as `sdk:<id>`.
    static func openTabsTopology(_ workspace: Workspace) -> Topology {
        var topo = Topology(project: "")
        func add(_ id: String, _ label: String, _ host: String, _ spec: OrderedMap<JSONValue>) {
            topo.devices[id] = TopoDevice(id: id, model: "", spec: EquipmentSpec(spec), label: label,
                                          host: host.isEmpty ? nil : host, look: nil)
        }
        for (n, tab) in workspace.atems.enumerated() {
            var spec = OrderedMap<JSONValue>()
            spec["driver"] = .string("atem")
            var sel = OrderedMap<JSONValue>(); sel["count"] = .int(Int(tab.bridge.auxCount(0)))
            var comp = OrderedMap<JSONValue>(); comp["count"] = .int(tab.bridge.multiviewStates(0).count)
            spec["selectors"] = .object(sel)
            spec["composites"] = .object(comp)
            add("atem\(n + 1)", tab.displayName, tab.bridge.switcherAddress(0), spec)
        }
        for (n, tab) in workspace.routers.enumerated() {
            var spec = OrderedMap<JSONValue>(); spec["driver"] = .string("videohub")
            add("vh\(n + 1)", tab.displayName, tab.store.host, spec)
        }
        for (n, tab) in workspace.hyperdecks.enumerated() {
            var spec = OrderedMap<JSONValue>(); spec["driver"] = .string("hyperdeck")
            add("hd\(n + 1)", tab.name, tab.host, spec)
        }
        return topo
    }

    /// A new rig's `devices:` block built from the open tabs, with the same ids as
    /// `openTabsTopology`. Models are the library's: every ATEM is a Constellation 8K, a
    /// Videohub with 20 or fewer inputs a 20x20, else a 40x40, every HyperDeck an Extreme 8K.
    static func rigDevices(_ workspace: Workspace) -> OrderedMap<JSONValue> {
        var out = OrderedMap<JSONValue>()
        func add(_ id: String, _ model: String, _ host: String, _ label: String) {
            var d = OrderedMap<JSONValue>()
            d["model"] = .string(model)
            let bare = String(host.split(separator: "%", maxSplits: 1).first ?? "")
            if !bare.isEmpty, bare != "demo" { d["host"] = .string(bare) }
            d["label"] = .string(label)
            out[id] = .object(d)
        }
        for (n, tab) in workspace.atems.enumerated() {
            add("atem\(n + 1)", "bmd.atem.constellation.8k.uhd", tab.bridge.switcherAddress(0), tab.displayName)
        }
        for (n, tab) in workspace.routers.enumerated() {
            let inputs = tab.store.device.videoInputCount
            add("vh\(n + 1)", inputs > 0 && inputs <= 20 ? "bmd.videohub.20x20.12g" : "bmd.videohub.40x40.12g",
                tab.store.host, tab.displayName)
        }
        for (n, tab) in workspace.hyperdecks.enumerated() {
            add("hd\(n + 1)", "bmd.hyperdeck.extreme.8k", tab.host, tab.name)
        }
        return out
    }

    /// Project device -> (tab, how it was matched), or nil when no tab is left for it.
    /// Same rule as the Stream Deck v2 surface: a tab whose address equals the device's
    /// `host` first, then the Nth unused tab of that kind.
    static func assign<T: AnyObject>(_ devs: [TopoDevice], _ tabs: [T],
                                      address: (T) -> String) -> [String: (T, String)?] {
        var used = Set<ObjectIdentifier>()
        var chosen: [String: (T, String)?] = [:]
        for d in devs { chosen[d.id] = .some(nil) }
        for d in devs {
            guard let h = d.host, !h.isEmpty,
                  let t = tabs.first(where: { sameAddress(address($0), h) && !used.contains(ObjectIdentifier($0)) }) else { continue }
            used.insert(ObjectIdentifier(t))
            chosen[d.id] = (t, "by address \(h)")
        }
        for d in devs where (chosen[d.id] ?? nil) == nil {
            guard let t = tabs.first(where: { !used.contains(ObjectIdentifier($0)) }) else { continue }
            used.insert(ObjectIdentifier(t))
            let at = address(t).isEmpty ? "" : ", tab is at \(address(t))"
            chosen[d.id] = (t, "BY ORDER (project says \(d.host ?? "no address")\(at))")
        }
        return chosen
    }

    /// Addresses match ignoring case and an IPv6-style interface scope ("172.20.114.84%en8").
    nonisolated static func sameAddress(_ a: String, _ b: String) -> Bool {
        func bare(_ s: String) -> String { String(s.split(separator: "%", maxSplits: 1).first ?? "").lowercased() }
        return !a.isEmpty && bare(a) == bare(b)
    }

    /// A Switcher SDK source id as a model port on `dev`.
    static func port(forSource id: Int64, on dev: TopoDevice) -> String {
        if id >= 1, id <= Int64(dev.spec.inputs ?? 0) { return "\(dev.id).in\(id)" }
        if let k = dev.spec.internalSources.firstIndex(where: { $0.id == id }) { return "\(dev.id).int\(k + 1)" }
        return "sdk:\(id)"
    }

    private func atem(_ dev: TopoDevice, _ tab: ATEMSession) -> OrderedMap<JSONValue> {
        let bridge = tab.bridge
        var e = OrderedMap<JSONValue>()
        e["online"] = .bool(bridge.isOnline(0))
        e["address"] = .string(bridge.switcherAddress(0))
        guard bridge.isOnline(0) else { return e }
        let mode = bridge.videoModeName(0)
        if !mode.isEmpty { e["standard"] = .string(VideoStandard(mode)?.name ?? mode) }

        var names = OrderedMap<JSONValue>()
        let endpoint = bridge.endpointNames(0)
        for id in endpoint.keys.map(\.int64Value).sorted() {
            guard let name = endpoint[NSNumber(value: id)] else { continue }
            if id >= 1, id <= Int64(dev.spec.inputs ?? 999) {
                names["\(dev.id).in\(id)"] = .string(name)
            } else if id > 8000, id <= 8000 + Int64(dev.spec.selectorCount) {
                names["\(dev.id).aux\(id - 8000)"] = .string(name)
            } else if id > 9000, id <= 9000 + Int64(dev.spec.compositeCount) {
                names["\(dev.id).mv\(id - 9000)"] = .string(name)
            }
        }
        e["names"] = .object(names)

        var crosspoints = OrderedMap<JSONValue>()
        let count = bridge.auxCount(0)
        if count > 0 {
            for aux in 0..<count {
                let src = bridge.auxSource(UInt(aux), session: 0)
                if src >= 0 { crosspoints["\(dev.id).aux\(aux + 1)"] = .string(Self.port(forSource: src, on: dev)) }
            }
        }
        e["crosspoints"] = .object(crosspoints)

        var multiviews = OrderedMap<JSONValue>()
        let states = bridge.multiviewStates(0).sorted {
            (($0["index"] as? NSNumber)?.intValue ?? 0) < (($1["index"] as? NSNumber)?.intValue ?? 0)
        }
        for mv in states {
            guard let index = (mv["index"] as? NSNumber)?.intValue else { continue }
            var spec = OrderedMap<JSONValue>()
            if let layout = mv["layout"] as? NSNumber { spec["layout"] = .int(layout.intValue) }
            var windows = OrderedMap<JSONValue>()
            let raw = mv["windows"] as? [NSNumber: NSNumber] ?? [:]
            for w in raw.keys.map(\.intValue).sorted() {
                if let src = raw[NSNumber(value: w)] {
                    windows["\(w + 1)"] = .string(Self.port(forSource: src.int64Value, on: dev))
                }
            }
            spec["windows"] = .object(windows)
            multiviews["\(dev.id).mv\(index + 1)"] = .object(spec)
        }
        e["multiviews"] = .object(multiviews)
        return e
    }

    private func router(_ dev: TopoDevice, _ tab: RouterSession) -> OrderedMap<JSONValue> {
        let store = tab.store
        var e = OrderedMap<JSONValue>()
        let online = workspace.demo || store.connectionState == .connected
        e["online"] = .bool(online)
        e["address"] = .string(store.host)
        guard online else { return e }
        var names = OrderedMap<JSONValue>()
        for input in store.inputs.sorted(by: { $0.id < $1.id }) {
            names["\(dev.id).in\(input.id.uiNumber)"] = .string(input.videohubLabel)
        }
        for output in store.outputs.sorted(by: { $0.id < $1.id }) {
            names["\(dev.id).out\(output.id.uiNumber)"] = .string(output.videohubLabel)
        }
        e["names"] = .object(names)
        var crosspoints = OrderedMap<JSONValue>()
        for (o, i) in store.routes.sorted(by: { $0.key < $1.key }) {
            crosspoints["\(dev.id).out\(o.uiNumber)"] = .string("\(dev.id).in\(i.uiNumber)")
        }
        e["crosspoints"] = .object(crosspoints)
        return e
    }

    private func deck(_ dev: TopoDevice, _ tab: HyperDeckSession) -> OrderedMap<JSONValue> {
        let deck = tab.deck
        var e = OrderedMap<JSONValue>()
        let online = deck.isDemo || deck.connection == .connected
        e["online"] = .bool(online)
        e["address"] = .string(deck.host)
        guard online else { return e }
        if let s = deck.defaultStandard { e["standard"] = .string(VideoStandard(s)?.name ?? s) }
        var settings = OrderedMap<JSONValue>()
        for (key, field) in [("video_input", "video input"), ("timecode_input", "timecode input"),
                             ("record_prefix", "record prefix")] {
            if let v = deck.configuration[field] { settings[key] = .string(v) }
        }
        e["settings"] = .object(settings)
        return e
    }
}
