import Foundation

// Topology model: what the loader builds from Topology/json (library -> workstation ->
// variant -> project). Pure Swift, no AppKit, no device SDKs.
//
// Ports are 1-based strings everywhere in the model: "cart.vh.in7", "atem1.aux3",
// "atem1.mv2". Device drivers convert to each protocol's own numbering.
//
// Types are prefixed `Topo` because the Nexus module already has `Route`, `State`,
// `Entry` and friends. Collections that `topo.py` iterates in declaration order are
// `OrderedMap`s: the resolver's tie-breaks and the validator's message order depend on it.
// (That is also why these aren't Decodable: JSONDecoder doesn't keep key order.
// Load them with `TopologyLoader`.)

enum TopoIssueLevel: String, Equatable {
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
}

struct TopoIssue: Equatable {
    var level: TopoIssueLevel
    var message: String
}

/// What a KIND of device can do (`library/equipment.yaml` -> `models`).
struct EquipmentSpec: Equatable {
    var raw: OrderedMap<JSONValue>

    init(_ raw: OrderedMap<JSONValue> = OrderedMap()) { self.raw = raw }

    /// matrix | transform | passthru | sink | source, or nil (a switcher has selectors instead).
    var behaviour: String? { raw["behaviour"]?.string }
    var driver: String? { raw["driver"]?.string }
    /// The transform tag a `transform` device applies: "lut", "downconvert_1080".
    var transform: String? { raw["transform"]?.string }
    var inputs: Int? { raw["inputs"]?.int }
    var outputs: Int? { raw["outputs"]?.int }
    /// Aux count on a switcher.
    var selectorCount: Int { raw["selectors"]?["count"]?.int ?? 0 }
    /// Multiview count on a switcher.
    var compositeCount: Int { raw["composites"]?["count"]?.int ?? 0 }
    /// A DA's output count; nil/0 means one SDI output can feed one input.
    var fanout: Int? {
        guard let f = raw["fanout"], f.truthy else { return nil }
        return f.int
    }
    var hasSelectors: Bool { raw["selectors"]?.truthy ?? false }
    /// How a device Nexus has no driver for is set today (`control:` in the library):
    /// level inventory | read | read_write, transport usb | ip, and the vendor app.
    var control: (level: String, transport: String?, vendorApp: String?)? {
        guard let c = raw["control"], c.truthy else { return nil }
        return (c["level"]?.string ?? "inventory", c["transport"]?.string, c["vendor_app"]?.string)
    }
    /// The switcher's own sources an aux can select (program, clean feed), in library
    /// order. Port `<dev>.int<N>` is the Nth. `id` is the Switcher SDK source ID.
    var internalSources: [(key: String, id: Int64, label: String)] {
        (raw["internal_sources"]?.object ?? OrderedMap()).entries.map { e in
            (e.key, Int64(e.value["id"]?.int ?? 0), e.value["label"]?.pythonString ?? e.key)
        }
    }
}

struct TopoDevice: Equatable {
    var id: String            // namespaced: "cart.vh", "atem1", "kx23"
    var model: String
    var spec: EquipmentSpec
    var label: String
    var host: String?
    /// Qualifies a transform tag: a cart LUT box is `lut:cart`, a DIT box `lut:dit`.
    var look: String?

    /// The look this device adds when a signal passes through it, if any.
    var tag: String? {
        guard let t = spec.transform else { return nil }
        if let look, !look.isEmpty { return "\(t):\(look)" }
        return t
    }
}

/// A cable from an output-type port (out/aux/mv) to an input port.
struct TopoWire: Equatable {
    var src: String
    var dst: String
    /// workstation | insert | diagram | companion | planned | verified | declared
    var evidence: String = "declared"
    /// The workstation label of the input this wire repurposes, if any.
    var replaces: String? = nil
}

/// A logical source an operator can pick: a camera, a witcam, a multiview.
struct TopoSource: Equatable {
    var id: String
    var port: String          // where the picture leaves: "kx23.out1", "atem1.mv1"
    var name: String
    var group: String
    var n: Int? = nil         // camera number within the array
}

struct TopoDestination: Equatable {
    var port: String
    var raw: OrderedMap<JSONValue>

    var label: String { raw["label"]?.pythonString ?? port }
    /// monitor | patch | send | recorder ...
    var kind: String? { raw["kind"]?.string }
    /// "always" | "while_recording" | nil
    var protect: String? { raw["protect"]?.string }
}

/// What the workstation says arrives on an input (label, slot, resolution).
struct TopoInputMeta: Equatable {
    var port: String
    var raw: OrderedMap<JSONValue>

    var label: String { raw["label"]?.pythonString ?? "" }
    var slot: String? { raw["slot"]?.string }
}

/// A send/return pair whose processor the project supplies (a DIT LUT box).
struct TopoInsert: Equatable {
    var id: String            // "cart.ext_lut_a"
    var send: String          // "cart.vh.out25"
    var ret: String           // "cart.vh.in10"
    var transform: String?
    var label: String
    var filledBy: String?
}

/// An operator view: one Stream Deck template page per destination.
struct TopoView: Equatable {
    var id: String
    var raw: OrderedMap<JSONValue>

    var destination: String? { raw["destination"]?.string }
    var label: String { raw["label"]?.pythonString ?? id }
    var groups: [String] { raw["groups"]?.array?.compactMap(\.string) ?? [] }
    var looks: [String] { raw["looks"]?.array?.compactMap(\.string) ?? [] }
}

/// A loaded, validated project: the declared plant.
struct Topology: Equatable {
    var project: String
    var label: String = ""
    var devices = OrderedMap<TopoDevice>()
    var wires: [TopoWire] = []
    var sources = OrderedMap<TopoSource>()        // logical source id -> source
    var destinations = OrderedMap<TopoDestination>()
    var inputsMeta = OrderedMap<TopoInputMeta>()
    var inserts = OrderedMap<TopoInsert>()
    var views = OrderedMap<TopoView>()
    var issues: [TopoIssue] = []
    /// Fixed-duty resources: resource -> the only source allowed on it (rig pins first).
    var pinned = OrderedMap<String>()
    /// The rig and show type the project stands on, if any (`rigs/`, `showtypes/`).
    var rig: String? = nil
    var showtype: String? = nil
    /// What a reset to this project sets on the rig (TargetState.swift).
    var target = TopoTargetState()

    var hasErrors: Bool { issues.contains { $0.level == .error } }

    mutating func warn(_ m: String) { issues.append(TopoIssue(level: .warn, message: m)) }
    mutating func error(_ m: String) { issues.append(TopoIssue(level: .error, message: m)) }
    mutating func info(_ m: String) { issues.append(TopoIssue(level: .info, message: m)) }
}

// MARK: - Port algebra

enum TopoPortKind: String, Equatable {
    case input = "in"
    case output = "out"
    case aux = "aux"
    case multiview = "mv"
    /// A switcher's own source (program, clean feed): selectable by its auxes, never cabled.
    case internalSource = "int"

    /// Output-type ports drive a cable; inputs receive one.
    var isOutput: Bool { self == .output || self == .aux || self == .multiview }
}

struct TopoPort: Equatable {
    var device: TopoDevice
    var kind: TopoPortKind
    var number: Int
}

extension Topology {
    /// Splits "cart.vh.in7" into ("cart.vh", "in", 7) the way topo.py's PORT_RE does.
    static func splitPort(_ port: String) -> (device: String, kind: TopoPortKind, number: Int)? {
        guard let dot = port.lastIndex(of: "."), dot > port.startIndex else { return nil }
        let dev = String(port[..<dot])
        let suffix = port[port.index(after: dot)...]
        // "int" before "in": topo.py's regex backtracks from "in" to "int" on "int3".
        for kind in [TopoPortKind.internalSource, .input, .output, .aux, .multiview] where suffix.hasPrefix(kind.rawValue) {
            let digits = suffix.dropFirst(kind.rawValue.count)
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(digits)
            else { return nil }
            return (dev, kind, n)
        }
        return nil
    }

    /// The device, kind and number of a port, or nil if the port can't exist on that model.
    func portInfo(_ port: String) -> TopoPort? {
        guard let (devID, kind, num) = Topology.splitPort(port), let dev = devices[devID] else { return nil }
        let s = dev.spec
        let beh = s.behaviour
        let limit: Int
        switch kind {
        case .input:
            limit = s.inputs ?? (["transform", "passthru", "sink"].contains(beh ?? "") ? 1 : 0)
        case .output:
            if beh == "passthru", let f = s.fanout {
                limit = f
            } else {
                limit = s.outputs ?? (["transform", "passthru", "source"].contains(beh ?? "") ? 1 : 0)
            }
        case .aux:
            limit = s.selectorCount
        case .multiview:
            limit = s.compositeCount
        case .internalSource:
            limit = s.internalSources.count
        }
        guard num >= 1, num <= limit else { return nil }
        return TopoPort(device: dev, kind: kind, number: num)
    }
}
