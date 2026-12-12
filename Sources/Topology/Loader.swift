import CryptoKit
import Foundation

// Port of topo.py's loader: extends-merge of workstations, namespacing by alias
// (cart.vh.in7), camera generation, inserts. Reads the JSON mirror in Topology/json.

struct TopologyLoadError: Error, CustomStringConvertible {
    var description: String
}

/// Records every file a loader reads, so the show file's revision covers the project and
/// every workstation and library file it pulls in.
final class TopologyReadLog {
    private(set) var files: [String: Data] = [:]

    func record(_ rel: String, _ data: Data) { files[rel] = data }

    /// Opaque, stable id of exactly these bytes: "sha256:" + 16 hex digits over each file's
    /// relative path and contents, in path order. Changes whenever any file read changes.
    var revision: String {
        var h = SHA256()
        for rel in files.keys.sorted() {
            h.update(data: Data((rel + "\n").utf8))
            h.update(data: files[rel]!)
            h.update(data: Data("\n".utf8))
        }
        return "sha256:" + h.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

struct TopologyLoader {
    /// The `Topology/json` folder: library/, workstations/, projects/.
    var root: URL
    /// When set, every file read is recorded (SurfaceEngine uses it for `fileRevision`).
    var readLog: TopologyReadLog?

    init(root: URL, readLog: TopologyReadLog? = nil) {
        self.root = root
        self.readLog = readLog
    }

    func loadJSON(_ rel: String) throws -> JSONValue {
        let url = root.appendingPathComponent(rel)
        do {
            let data = try Data(contentsOf: url)
            readLog?.record(rel, data)
            return try OrderedJSON.parse(data)
        } catch let e as JSONParseError {
            throw TopologyLoadError(description: "\(rel): \(e)")
        } catch {
            throw TopologyLoadError(description: "\(rel): \(error.localizedDescription)")
        }
    }

    func library() throws -> OrderedMap<EquipmentSpec> {
        var out = OrderedMap<EquipmentSpec>()
        for (k, v) in try loadJSON("library/equipment.json")["models"]?.object ?? OrderedMap() {
            out[k] = EquipmentSpec(v.object ?? OrderedMap())
        }
        return out
    }

    /// A workstation with its `extends` chain merged (child wins per port).
    struct Workstation {
        var name: String
        var devices = OrderedMap<JSONValue>()
        var inputs = OrderedMap<JSONValue>()
        var destinations = OrderedMap<JSONValue>()
        var inserts = OrderedMap<JSONValue>()
        var lookModes = OrderedMap<JSONValue>()
        var wires: [JSONValue] = []
    }

    func workstation(_ name: String, depth: Int = 0) throws -> Workstation {
        guard depth < 16 else { throw TopologyLoadError(description: "workstation \(name): extends loop") }
        let data = try loadJSON("workstations/\(name).json")
        func map(_ key: String) -> OrderedMap<JSONValue> { data[key]?.object ?? OrderedMap() }
        let own = Workstation(name: data["workstation"]?.string ?? name,
                              devices: map("devices"), inputs: map("inputs"),
                              destinations: map("destinations"), inserts: map("inserts"),
                              lookModes: map("look_modes"), wires: data["wires"]?.array ?? [])
        guard let baseName = data["extends"]?.string, !baseName.isEmpty else { return own }
        let base = try workstation(baseName, depth: depth + 1)
        return Workstation(name: own.name,
                           devices: base.devices.merging(own.devices),
                           inputs: base.inputs.merging(own.inputs),
                           destinations: base.destinations.merging(own.destinations),
                           inserts: base.inserts.merging(own.inserts),
                           lookModes: base.lookModes.merging(own.lookModes),
                           wires: base.wires + own.wires)
    }

    /// Loads `projects/<name>.json` and validates it. `cameraCount` overrides `cameras.count`.
    func project(_ name: String, cameraCount: Int? = nil, captured: JSONValue? = nil) throws -> Topology {
        try project(json: loadJSON("projects/\(name).json"), cameraCount: cameraCount, captured: captured)
    }

    /// `captured` is a rig-snapshot/1 document to use as the captured default; nil reads
    /// rigs/<rig>.captured.json when it exists (what Capture Rig Default writes).
    func project(json proj: JSONValue, cameraCount: Int? = nil, captured: JSONValue? = nil) throws -> Topology {
        let lib = try library()
        var topo = Topology(project: proj["project"]?.pythonString ?? "")
        topo.label = proj["label"]?.pythonString ?? ""
        // A project may stand on a rig (permanent cabling + house default) and a show type
        // (what a kind of show changes). Rig parts load first, then the project's own.
        var rig = JSONValue.null, showtype = JSONValue.null
        if let r = proj["rig"], r.truthy {
            topo.rig = r.pythonString
            rig = try loadJSON("rigs/\(r.pythonString).json")
        }
        if let s = proj["showtype"], s.truthy {
            topo.showtype = s.pythonString
            showtype = try loadJSON("showtypes/\(s.pythonString).json")
        }
        func both(_ key: String) -> OrderedMap<JSONValue> {
            (rig[key]?.object ?? OrderedMap()).merging(proj[key]?.object ?? OrderedMap())
        }

        func addDevice(_ id: String, _ model: String, _ label: String?, _ host: String?, _ look: String?) {
            let spec: EquipmentSpec
            if let s = lib[model] {
                spec = s
            } else {
                topo.error("\(id): unknown model \(model)")
                spec = EquipmentSpec()
            }
            topo.devices[id] = TopoDevice(id: id, model: model, spec: spec, label: (label?.isEmpty == false) ? label! : id,
                                          host: host, look: look)
        }

        let workstations = both("workstations")
        // Workstations are namespaced by their alias in the project: cart.vh, cart.lutbox_a ...
        for (alias, ref) in workstations {
            let ws = try workstation(ref["use"]?.string ?? "")
            let pre = "\(alias)."
            for (devID, d) in ws.devices {
                addDevice(pre + devID, d["model"]?.string ?? "", d["label"]?.string,
                          devID == "vh" ? ref["host"]?.string : nil, d["look"]?.string)
            }
            for w in ws.wires {
                topo.wires.append(TopoWire(src: pre + (w["from"]?.string ?? ""),
                                           dst: pre + (w["to"]?.string ?? ""), evidence: "workstation"))
            }
            for (port, meta) in ws.inputs {
                topo.inputsMeta[pre + port] = TopoInputMeta(port: pre + port, raw: meta.object ?? OrderedMap())
            }
            for (port, meta) in ws.destinations {
                topo.destinations[pre + port] = TopoDestination(port: pre + port, raw: meta.object ?? OrderedMap())
            }
            for (insID, ins) in ws.inserts {
                topo.inserts[pre + insID] = TopoInsert(
                    id: pre + insID, send: pre + (ins["send"]?.string ?? ""), ret: pre + (ins["return"]?.string ?? ""),
                    transform: ins["transform"]?.string, label: ins["label"]?.pythonString ?? insID, filledBy: nil)
            }
        }

        for (devID, d) in both("devices") {
            addDevice(devID, d["model"]?.string ?? "", d["label"]?.string, d["host"]?.string, d["look"]?.string)
        }

        if let cams = proj["cameras"], cams.truthy {
            let count = (cameraCount ?? 0) != 0 ? cameraCount! : (cams["count"]?.int ?? 0)
            let size = cams["bank_size"]?.int ?? 4
            let idFormat = cams["id"]?.string ?? "cam{n}"
            let nameFormat = cams["name"]?.string ?? "{n}"
            let group = cams["group"]?.string ?? "cameras"
            let model = cams["model"]?.string ?? ""
            let rules = cams["wiring"]?.array ?? []
            if count >= 1 {
                for n in 1...count {
                    let (bank, pos) = Self.bankName(n, size: size)
                    let devID = Self.format(idFormat, ["n": .int(n)])
                    let name = Self.format(nameFormat, ["bank": .string(bank), "pos": .string(pos), "n": .int(n)])
                    addDevice(devID, model, name, nil, nil)
                    topo.sources[devID] = TopoSource(id: devID, port: "\(devID).out1", name: name, group: group, n: n)
                    let rule = rules.first { r in
                        guard let range = r["range"]?.array, range.count == 2,
                              let lo = range[0].int, let hi = range[1].int else { return false }
                        return lo <= n && n <= hi
                    }
                    guard let rule, let lo = rule["range"]?.array?[0].int else {
                        topo.error("\(devID) (\(name)): no wiring rule covers camera \(n)")
                        continue
                    }
                    let first = rule["first_input"]?.int ?? 1
                    let port = "\(rule["to"]?.string ?? "").in\(first + n - lo)"
                    topo.wires.append(TopoWire(src: "\(devID).out1", dst: port,
                                               evidence: rule["evidence"]?.string ?? "declared"))
                }
            }
        }

        for (srcID, s) in proj["sources"]?.object ?? OrderedMap() {
            addDevice(srcID, s["model"]?.string ?? "generic.witcam", s["name"]?.string, nil, nil)
            topo.sources[srcID] = TopoSource(id: srcID, port: "\(srcID).out1",
                                             name: s["name"]?.pythonString ?? srcID,
                                             group: s["group"]?.string ?? "sources")
            if let check = s["check"], check.truthy {
                topo.warn("\(srcID): \(check.pythonString)")
            }
        }

        for (port, c) in proj["composites"]?.object ?? OrderedMap() {
            topo.sources[port] = TopoSource(id: port, port: port, name: c["name"]?.pythonString ?? port,
                                            group: c["group"]?.string ?? "composites")
        }

        // A switcher's own sources (program, clean feed ...) that its auxes can select.
        // Source id atem1.program, port atem1.int1 (the model's first internal source).
        for (devID, keys) in proj["internal_sources"]?.object ?? OrderedMap() {
            let dev = topo.devices[devID]
            let table = dev?.spec.internalSources ?? []
            for keyValue in keys.array ?? [] {
                let key = keyValue.pythonString
                guard let dev, let i = table.firstIndex(where: { $0.key == key }) else {
                    topo.error("internal_sources: \(devID) has no internal source \(key)")
                    continue
                }
                topo.sources["\(devID).\(key)"] = TopoSource(id: "\(devID).\(key)", port: "\(devID).int\(i + 1)",
                                                           name: "\(dev.label) \(table[i].label)", group: "feeds")
            }
        }

        for w in (rig["wires"]?.array ?? []) + (proj["wires"]?.array ?? []) {
            topo.wires.append(TopoWire(src: w["from"]?.string ?? "", dst: w["to"]?.string ?? "",
                                       evidence: w["evidence"]?.string ?? "declared",
                                       replaces: w["replaces"].flatMap { $0.isNull ? nil : $0.pythonString }))
        }

        for (insID, devValue) in proj["fill_inserts"]?.object ?? OrderedMap() {
            guard var ins = topo.inserts[insID] else {
                topo.error("fill_inserts: no insert \(insID)")
                continue
            }
            let devID = devValue.pythonString
            ins.filledBy = devID
            topo.inserts[insID] = ins
            topo.wires.append(TopoWire(src: ins.send, dst: "\(devID).in1", evidence: "insert"))
            topo.wires.append(TopoWire(src: "\(devID).out1", dst: ins.ret, evidence: "insert"))
        }

        for (port, meta) in both("destinations") {
            topo.destinations[port] = TopoDestination(port: port, raw: meta.object ?? OrderedMap())
        }
        for (id, v) in proj["views"]?.object ?? OrderedMap() {
            topo.views[id] = TopoView(id: id, raw: v.object ?? OrderedMap())
        }
        for (res, src) in both("pinned") {
            topo.pinned[res] = src.pythonString
        }
        for (alias, ref) in workstations {
            if let check = ref["check"], check.truthy {
                topo.warn("workstation \(alias): \(check.pythonString)")
            }
        }
        topo.validate()
        var snapshot = captured
        if snapshot == nil, let r = topo.rig {
            let rel = "rigs/\(r).captured.json"
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(rel).path) {
                snapshot = try loadJSON(rel)
            }
        }
        var capturedBlock: JSONValue? = nil
        if let snapshot {
            let (block, mixed) = TopoTargetState.snapshotBlock(snapshot)
            capturedBlock = block
            if !mixed.isEmpty {
                topo.warn("captured: devices report different standards (\(mixed.joined(separator: ", "))); no captured standard")
            }
        }
        topo.loadState([("captured", capturedBlock), ("default", rig["default"]), ("showtype", showtype["state"]),
                        ("project", proj["state"])])
        return topo
    }

    /// Banks of `size` named A, B, C...: n=1 -> ("A","A"), n=23 -> ("F","C") with size 4.
    static func bankName(_ n: Int, size: Int) -> (String, String) {
        func letter(_ i: Int) -> String { String(Character(Unicode.Scalar(UInt8(65 + i)))) }
        return (letter((n - 1) / size), letter((n - 1) % size))
    }

    /// The subset of Python's str.format the camera block uses: "{name}" and "{n:02}".
    static func format(_ template: String, _ args: [String: JSONValue]) -> String {
        var out = ""
        var i = template.startIndex
        while i < template.endIndex {
            let c = template[i]
            if c == "{", let close = template[i...].firstIndex(of: "}") {
                let field = template[template.index(after: i)..<close]
                let parts = field.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(parts[0])
                let value = args[key] ?? .string("{\(key)}")
                if parts.count == 2, case .int(let v) = value {
                    var spec = Substring(parts[1])
                    if spec.hasSuffix("d") { spec = spec.dropLast() }
                    let zero = spec.hasPrefix("0")
                    let width = Int(spec) ?? 0
                    var s = String(v)
                    if s.count < width { s = String(repeating: zero ? "0" : " ", count: width - s.count) + s }
                    out += s
                } else {
                    out += value.pythonString
                }
                i = template.index(after: close)
            } else {
                out.append(c)
                i = template.index(after: i)
            }
        }
        return out
    }
}
