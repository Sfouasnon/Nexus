import Foundation

// The contract between the topology core (Lane A), the plant/drivers (Lane B) and the
// surface (Lane D). Change these only after announcing it in the Quad room.

/// One crosspoint change on one device. Every number is 1-based; drivers convert.
enum DeviceCommand: Equatable, Hashable, Codable {
    /// Videohub: `output` takes `input`. The Videohub protocol itself is 0-based.
    case videohubRoute(device: String, output: Int, input: Int)
    /// ATEM aux `aux` selects `sourceID`. `ATEMController setAuxOutput:` takes a 0-based aux.
    /// For physical inputs the SDK source ID is the input number (verify on hardware).
    case atemAux(device: String, aux: Int, sourceID: Int64)
    case atemMultiviewWindow(device: String, mv: Int, window: Int, sourceID: Int64)

    var deviceID: String {
        switch self {
        case .videohubRoute(let d, _, _), .atemAux(let d, _, _), .atemMultiviewWindow(let d, _, _, _): return d
        }
    }
}

/// Why a request was refused, naming what blocks it.
struct Refusal: Equatable, Codable {
    enum Kind: String, Equatable, Codable {
        case unknownSource
        case unknownDestination
        /// The destination itself is protected (recording, or `protect: always`).
        case protectedDestination
        /// A path exists but something on it is busy, protected, pinned or an empty insert.
        case blocked
        /// Nothing in the declared cabling can carry this request.
        case noPath
    }
    var kind: Kind
    /// Operator-facing text, identical to topo.py's `reason`.
    var message: String
    /// The resources or inserts that block the request ("atem1.aux3", "cart.ext_lut_b").
    var blockers: [String] = []
}

struct RoutePlan: Equatable {
    var ok: Bool
    var source: String = ""
    var looks: [String] = []
    var destination: String = ""
    /// In execution order: upstream first, the destination last.
    var commands: [DeviceCommand] = []
    /// Every port the route occupies, in path order, e.g. "atem1.aux3", "cart.vh.out9".
    var resources: [String] = []
    /// Resources already carrying exactly this signal, reused at no cost.
    var shared: [String] = []
    /// resource -> destinations that lose their picture. Iterate in `resources` order.
    var steals: [String: [String]] = [:]
    var refusal: Refusal? = nil

    /// Steals in path order.
    var orderedSteals: [(resource: String, destinations: [String])] {
        resources.compactMap { r in steals[r].map { (r, $0) } }
    }

    static func refused(_ kind: Refusal.Kind, _ message: String, blockers: [String] = []) -> RoutePlan {
        RoutePlan(ok: false, refusal: Refusal(kind: kind, message: message, blockers: blockers))
    }
}

/// What a resource carries: a source plus the looks applied so far, in order.
struct Signature: Hashable, Codable {
    var source: String
    var looks: [String]

    init(_ source: String, _ looks: [String] = []) {
        self.source = source
        self.looks = looks
    }
}

/// A route that is live at a destination.
struct ActiveRoute: Equatable {
    var source: String
    var looks: [String]
    var resources: [String]
    /// A steal took one of its resources; the key shows amber.
    var broken: Bool = false
    /// `PlantSnapshot.clock` when it was last committed. Least recently used loses a steal tie.
    var lastUsed: Int = 0
}

/// The live picture of the plant that the resolver reads. A value type: Lane B builds it
/// from device readback, the resolver never mutates it, `commit` updates a copy.
struct PlantSnapshot: Equatable {
    /// resource -> signature it carries right now.
    var carries: [String: Signature] = [:]
    /// destination -> live route, in the order routes were first made (topo.py dict order).
    var routes = OrderedMap<ActiveRoute>()
    /// Protected sinks right now, e.g. "hd1.in1" while HyperDeck 1 records.
    var recording: Set<String> = []
    /// Bumped by every commit; stamps `ActiveRoute.lastUsed`.
    var clock: Int = 0

    init() {}
}

/// Phase 3 executor <-> Lane B drivers. Drivers are read-only until Phase 3.
protocol DeviceDriver: AnyObject {
    var deviceID: String { get }
    var isOnline: Bool { get }
    func send(_ command: DeviceCommand)
    /// true = the device reports this crosspoint, false = it reports something else,
    /// nil = no readback yet.
    func readback(_ command: DeviceCommand) -> Bool?
}

extension DeviceCommand {
    /// Operator-readable form, matching topo.py's command strings.
    func describe(in topo: Topology) -> String {
        func label(_ id: String) -> String { topo.devices[id]?.label ?? id }
        /// "Program" for an internal source the model names, else "input N".
        func source(_ device: String, _ id: Int64) -> String {
            topo.devices[device]?.spec.internalSources.first { $0.id == id }?.label ?? "input \(id)"
        }
        switch self {
        case let .videohubRoute(d, o, i):
            return "\(label(d)): out \(o) <- in \(i)"
        case let .atemAux(d, a, src):
            return "\(label(d)): Aux \(a) <- \(source(d, src))"
        case let .atemMultiviewWindow(d, mv, w, src):
            return "\(label(d)): MV \(mv) window \(w) <- \(source(d, src))"
        }
    }
}
