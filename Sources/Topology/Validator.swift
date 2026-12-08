import Foundation

// Port of topo.py's validate(): same checks, same messages, same order.

extension Topology {
    mutating func validate() {
        var fedBy: [String: TopoWire] = [:]
        var drives = OrderedMap<[TopoWire]>()
        for w in wires {
            let si = portInfo(w.src), di = portInfo(w.dst)
            guard let si, si.kind.isOutput else {
                error("wire \(w.src) -> \(w.dst): source port does not exist or is not an output")
                continue
            }
            guard let di, di.kind == .input else {
                error("wire \(w.src) -> \(w.dst): destination port does not exist or is not an input")
                continue
            }
            if let prior = fedBy[w.dst] {
                error("\(w.dst) is fed twice: \(prior.src) and \(w.src)")
            }
            fedBy[w.dst] = w
            drives[w.src] = (drives[w.src] ?? []) + [w]
            if let meta = inputsMeta[w.dst], !meta.raw.isEmpty, w.evidence != "workstation", w.evidence != "insert" {
                if let replaces = w.replaces {
                    if replaces != meta.label {
                        error("\(w.dst): replaces '\(replaces)' but the workstation calls it '\(meta.label)'")
                    }
                } else {
                    warn("\(w.dst) is labelled '\(meta.label)' by the workstation; "
                         + "\(w.src) takes it over without saying so (add replaces:)")
                }
            }
        }
        for (src, ws) in drives {
            guard let dev = portInfo(src)?.device else { continue }
            if ws.count > 1 && dev.spec.fanout == nil {
                error("\(src) drives \(ws.count) inputs (\(ws.map(\.dst).joined(separator: ", "))) "
                      + "-- one SDI output needs a DA to do that")
            }
        }
        for ins in inserts.values where ins.filledBy?.isEmpty ?? true {
            warn("insert \(ins.id) (\(ins.label)) is empty -- routes needing it are unavailable")
        }
        let unverified = wires.filter { ["diagram", "companion", "planned"].contains($0.evidence) }.count
        info("\(wires.count) wires, \(unverified) not cable-verified (diagram/companion/planned)")
    }
}
