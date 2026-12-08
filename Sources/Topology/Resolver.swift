import Foundation

// Port of topo.py's resolver: a cheapest-path search over (port, looks satisfied).
//
// - A resource already carrying the identical signal is shared at cost 0.
// - A look nobody asked for is never added.
// - Protected and pinned resources are forbidden, never just expensive.
// - Stealing is allowed only when asked (second press), costs 50 per destination that
//   loses its picture, and marks those destinations broken on commit. Among steals that
//   cost the same, the least recently used resource goes.
// - A refusal names its blocker: a relaxed search that allows every refused hop at a
//   penalty finds the path with the fewest blockers, and those are reported.

/// One step out of a port: the next port, the resource it occupies, the look it adds,
/// and the device command that makes it.
struct TopoHop {
    var next: String
    var resource: String?
    var tag: String?
    var command: DeviceCommand?
}

/// Why the strict search refused a hop (relaxed search only).
enum TopoBlocker: Equatable {
    case emptyInsert(String)     // insert id
    case pinned(String)          // resource
    case protected(String)       // resource feeding a protected destination
    case busy(String)            // resource carrying someone else's picture

    var id: String {
        switch self {
        case .emptyInsert(let s), .pinned(let s), .protected(let s), .busy(let s): return s
        }
    }
}

/// One hop of a found path.
struct TopoStep {
    var from: String
    var resource: String?
    var command: DeviceCommand?
    var done: Int                // looks satisfied after this hop
    var steal: Bool
    var blocker: TopoBlocker?
}

extension Topology {
    /// Penalty for a refused hop in the relaxed search that explains a refusal.
    static let refusalPenalty = 1000

    /// Destinations that may not change right now.
    func protectedDestinations(_ state: PlantSnapshot) -> Set<String> {
        var out = Set<String>()
        for (dest, meta) in destinations {
            let p = meta.protect
            if p == "always" || (p == "while_recording" && state.recording.contains(dest)) {
                out.insert(dest)
            }
        }
        return out
    }

    /// Wires leaving each output port, in declaration order.
    var wiresBySource: [String: [TopoWire]] {
        var out: [String: [TopoWire]] = [:]
        for w in wires { out[w.src, default: []].append(w) }
        return out
    }

    func neighbours(_ port: String, wiresFrom: [String: [TopoWire]]) -> [TopoHop] {
        guard let info = portInfo(port) else { return [] }
        let dev = info.device
        if info.kind.isOutput {                                   // follow the cable
            return (wiresFrom[port] ?? []).map { TopoHop(next: $0.dst) }
        }
        let num = info.number
        if info.kind == .internalSource {                         // internal source -> any aux
            let id = dev.spec.internalSources[num - 1].id
            return (0..<dev.spec.selectorCount).map { i in
                let aux = "\(dev.id).aux\(i + 1)"
                return TopoHop(next: aux, resource: aux,
                               command: .atemAux(device: dev.id, aux: i + 1, sourceID: id))
            }
        }
        if dev.spec.behaviour == "matrix" {
            return (0..<(dev.spec.outputs ?? 0)).map { i in
                let out = "\(dev.id).out\(i + 1)"
                return TopoHop(next: out, resource: out,
                               command: .videohubRoute(device: dev.id, output: i + 1, input: num))
            }
        }
        if dev.spec.hasSelectors {                                // switcher: input -> any aux
            return (0..<dev.spec.selectorCount).map { i in
                let aux = "\(dev.id).aux\(i + 1)"
                return TopoHop(next: aux, resource: aux,
                               command: .atemAux(device: dev.id, aux: i + 1, sourceID: Int64(num)))
            }
        }
        if dev.spec.behaviour == "transform" || dev.spec.behaviour == "passthru" {
            let out = "\(dev.id).out\(num)"
            return [TopoHop(next: out, resource: out, tag: dev.tag)]
        }
        return []
    }

    /// Destinations other than `dest` whose live route uses `resource`, in route order.
    static func consumers(_ state: PlantSnapshot, _ resource: String, _ dest: String) -> [String] {
        state.routes.entries.compactMap { e in
            e.value.resources.contains(resource) && e.key != dest ? e.key : nil
        }
    }

    static func wants(_ tag: String, _ want: String?) -> Bool {
        guard let want, !want.isEmpty else { return false }
        return tag == want || tag.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) == want
    }

    /// Cheapest path, or nil. See topo.py `_search`.
    func search(source: String, looks: [String], destination dest: String, state: PlantSnapshot,
                allowSteal: Bool, relaxed: Bool = false) -> [TopoStep]? {
        guard let src = sources[source] else { return nil }
        let protected = protectedDestinations(state)
        let wiresFrom = wiresBySource
        var empty: [String: TopoInsert] = [:]
        if relaxed {
            for ins in inserts.values where ins.filledBy?.isEmpty ?? true { empty[ins.send] = ins }
        }

        struct Key: Hashable { var port: String; var done: Int }
        var heap = TopoHeap<(Key, [TopoStep])>()
        var seq = 0
        let start = Key(port: src.port, done: 0)
        heap.push(TopoHeap.Priority(cost: 0, recency: 0, seq: seq), (start, []))
        var best: [Key: TopoCost] = [start: TopoCost(cost: 0, recency: 0)]

        while let item = heap.pop() {
            let cost = TopoCost(cost: item.0.cost, recency: item.0.recency)
            let (key, steps) = item.1
            if key.port == dest && key.done == looks.count { return steps }
            let want = key.done < looks.count ? looks[key.done] : nil
            var hops: [(TopoHop, TopoBlocker?)] = neighbours(key.port, wiresFrom: wiresFrom).map { ($0, nil) }
            if let ins = empty[key.port], let want,
               let base = want.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first,
               String(base) == ins.transform {
                hops.append((TopoHop(next: ins.ret, tag: want), .emptyInsert(ins.id)))   // as if filled
            }
            for (hop, virtualBlocker) in hops {
                var blocker = virtualBlocker
                var ndone = key.done
                if let tag = hop.tag {
                    if Topology.wants(tag, want) {
                        ndone += 1
                    } else {
                        continue                                  // never add a look nobody asked for
                    }
                }
                var step = 1, recency = 0
                var steal = false
                if let res = hop.resource, let pin = pinned[res], pin != source {
                    if !relaxed { continue }                      // pinned: fixed duty, never a hop
                    blocker = .pinned(res)
                } else if let res = hop.resource, res != dest {
                    let sig = Signature(source, Array(looks.prefix(ndone)))
                    let current = state.carries[res]
                    let users = Topology.consumers(state, res, dest)
                    if current == sig {
                        step = 0                                  // already carrying this exact signal
                    } else if current != nil && !users.isEmpty {
                        if users.contains(where: { protected.contains($0) }) {
                            if !relaxed { continue }              // feeds a protected destination
                            blocker = .protected(res)
                        } else if !allowSteal {
                            if !relaxed { continue }              // occupied by someone else
                            blocker = .busy(res)
                        } else {
                            step = 50 * users.count
                            steal = true
                            recency = 1 + (users.map { state.routes[$0]?.lastUsed ?? 0 }.max() ?? 0)
                        }
                    }
                }
                if blocker != nil { step += Topology.refusalPenalty }
                let nkey = Key(port: hop.next, done: ndone)
                let ncost = TopoCost(cost: cost.cost + step, recency: cost.recency + recency)
                if ncost < (best[nkey] ?? TopoCost(cost: 1 << 30, recency: 0)) {
                    best[nkey] = ncost
                    seq += 1
                    heap.push(TopoHeap.Priority(cost: ncost.cost, recency: ncost.recency, seq: seq),
                              (nkey, steps + [TopoStep(from: key.port, resource: hop.resource, command: hop.command,
                                                       done: ndone, steal: steal, blocker: blocker)]))
                }
            }
        }
        return nil
    }

    /// Plans `source` (+ `looks`, applied in order) to `destination`. Never mutates `state`.
    func resolve(source: String, looks: [String] = [], destination dest: String,
                 state: PlantSnapshot, allowSteal: Bool = false) -> RoutePlan {
        guard sources[source] != nil else {
            return .refused(.unknownSource, "unknown source \(source)")
        }
        guard let destMeta = destinations[dest] else {
            return .refused(.unknownDestination, "unknown destination \(dest)")
        }
        if protectedDestinations(state).contains(dest) {
            return .refused(.protectedDestination, "\(dest) is protected (\(destMeta.label))", blockers: [dest])
        }
        guard let steps = search(source: source, looks: looks, destination: dest, state: state,
                                 allowSteal: allowSteal) else {
            var plan = explainRefusal(source: source, looks: looks, destination: dest, state: state,
                                      allowSteal: allowSteal)
            plan.source = source
            plan.looks = looks
            plan.destination = dest
            return plan
        }
        var plan = RoutePlan(ok: true, source: source, looks: looks, destination: dest)
        for s in steps {
            guard let res = s.resource else { continue }
            plan.resources.append(res)
            if let cmd = s.command { plan.commands.append(cmd) }
            if s.steal {
                plan.steals[res] = Topology.consumers(state, res, dest)
            } else if state.carries[res] == Signature(source, Array(looks.prefix(s.done))) && res != dest {
                plan.shared.append(res)
            }
        }
        return plan
    }

    /// Would the strict search refuse `res` for this signal (without a steal)?
    private func blocked(_ state: PlantSnapshot, source: String, dest: String, res: String, sig: Signature) -> Bool {
        if let pin = pinned[res], pin != source { return true }
        guard let current = state.carries[res] else { return false }
        return current != sig && !Topology.consumers(state, res, dest).isEmpty
    }

    private func cableTargets(_ port: String, _ wiresFrom: [String: [TopoWire]]) -> [String] {
        (wiresFrom[port] ?? []).compactMap { portInfo($0.dst)?.device.id }
    }

    /// Names what blocks a request the strict search refused. See topo.py `explain_refusal`.
    func explainRefusal(source: String, looks: [String], destination dest: String,
                        state: PlantSnapshot, allowSteal: Bool) -> RoutePlan {
        let name = sources[source]?.name ?? source
        let dlabel = destinations[dest]?.label ?? dest
        guard let steps = search(source: source, looks: looks, destination: dest, state: state,
                                 allowSteal: allowSteal, relaxed: true) else {
            if !looks.isEmpty {
                return .refused(.noPath, "nothing between \(name) and \(dlabel) can add \(looks.joined(separator: "+"))")
            }
            return .refused(.noPath, "no cabled path from \(name) to \(dlabel)")
        }
        let wiresFrom = wiresBySource
        func labels(_ res: String) -> String {
            Topology.consumers(state, res, dest).map { destinations[$0]?.label ?? $0 }.joined(separator: ", ")
        }
        var parts: [String] = []
        var blockers: [TopoBlocker] = []
        for s in steps {
            guard let blocker = s.blocker else { continue }
            blockers.append(blocker)
            switch blocker {
            case .emptyInsert(let id):
                parts.append("\(inserts[id]?.label ?? id) insert is empty")
            case .pinned(let res):
                let pin = pinned[res] ?? ""
                parts.append("\(res) is pinned to \(sources[pin]?.name ?? pin)")
            case .protected(let res):
                parts.append("\(res) feeds protected \(labels(res))")
            case .busy(let res):
                // A pool: every sibling the same device could use to reach the same place is busy.
                let targets = cableTargets(res, wiresFrom)
                let sig = Signature(source, Array(looks.prefix(s.done)))
                let pool = targets.isEmpty ? [] : neighbours(s.from, wiresFrom: wiresFrom).compactMap { h -> String? in
                    guard let r = h.resource, cableTargets(r, wiresFrom) == targets else { return nil }
                    return r
                }
                if pool.count > 1,
                   pool.allSatisfy({ blocked(state, source: source, dest: dest, res: $0, sig: sig) }),
                   let dev = portInfo(s.from)?.device {
                    let kindWord = portInfo(res)?.kind == .aux ? "auxes" : "outputs"
                    let target = devices[targets[0]]?.label ?? targets[0]
                    parts.append("all \(pool.count) \(dev.label) \(kindWord) feeding \(target) are busy")
                } else {
                    parts.append("\(res) is in use by \(labels(res))")
                }
            }
        }
        var reason = "no free path: " + parts.joined(separator: "; ")
        let allBusy = !blockers.isEmpty && blockers.allSatisfy { if case .busy = $0 { return true } else { return false } }
        if allBusy && !allowSteal { reason += " -- a second press steals" }
        return .refused(.blocked, reason, blockers: blockers.map(\.id))
    }
}

extension PlantSnapshot {
    /// What the engine does AFTER every hop is confirmed by device readback.
    mutating func commit(_ plan: RoutePlan, in topo: Topology) {
        guard plan.ok else { return }
        let dest = plan.destination
        for (_, impacted) in plan.orderedSteals {
            for d in impacted { routes[d]?.broken = true }
        }
        let old = routes[dest]
        var done = 0
        var sigByRes = OrderedMap<Signature>()
        for res in plan.resources {
            if let dev = topo.portInfo(res)?.device, dev.spec.behaviour == "transform", res.hasSuffix(".out1") {
                done += 1
            }
            sigByRes[res] = Signature(plan.source, Array(plan.looks.prefix(done)))
        }
        for (res, sig) in sigByRes { carries[res] = sig }
        clock += 1
        routes[dest] = ActiveRoute(source: plan.source, looks: plan.looks, resources: plan.resources,
                                   broken: false, lastUsed: clock)
        if let old {                                              // release what only the old route used
            for res in old.resources where !plan.resources.contains(res) {
                let stillUsed = routes.entries.contains { $0.key != dest && $0.value.resources.contains(res) }
                if !stillUsed { carries.removeValue(forKey: res) }
            }
        }
    }
}

/// A path cost: hops plus steal cost first, then steal recency (lower = older).
struct TopoCost: Comparable {
    var cost: Int
    var recency: Int
    static func < (a: TopoCost, b: TopoCost) -> Bool {
        a.cost != b.cost ? a.cost < b.cost : a.recency < b.recency
    }
}

/// Binary min-heap ordered by (cost, recency, seq), like topo.py's heapq entries.
struct TopoHeap<Element> {
    struct Priority: Comparable {
        var cost: Int
        var recency: Int
        var seq: Int
        static func < (a: Priority, b: Priority) -> Bool {
            if a.cost != b.cost { return a.cost < b.cost }
            if a.recency != b.recency { return a.recency < b.recency }
            return a.seq < b.seq
        }
    }

    private var items: [(Priority, Element)] = []

    var isEmpty: Bool { items.isEmpty }

    mutating func push(_ p: Priority, _ e: Element) {
        items.append((p, e))
        var i = items.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            guard items[i].0 < items[parent].0 else { break }
            items.swapAt(i, parent)
            i = parent
        }
    }

    mutating func pop() -> (Priority, Element)? {
        guard !items.isEmpty else { return nil }
        items.swapAt(0, items.count - 1)
        let top = items.removeLast()
        var i = 0
        while true {
            let l = 2 * i + 1, r = l + 1
            var m = i
            if l < items.count && items[l].0 < items[m].0 { m = l }
            if r < items.count && items[r].0 < items[m].0 { m = r }
            if m == i { break }
            items.swapAt(i, m)
            i = m
        }
        return top
    }
}
