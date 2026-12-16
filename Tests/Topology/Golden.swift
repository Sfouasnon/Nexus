import Foundation

// The same scenarios as `topo.py golden`, printing the same text. The runner in main.swift
// diffs each against Topology/golden/<name>.

final class TextOut {
    var text = ""
    func line(_ s: String = "") { text += s + "\n" }
}

struct GoldenScenarios {
    let loader: TopologyLoader

    func printIssues(_ topo: Topology, _ out: TextOut) {
        for i in topo.issues { out.line("  [\(i.level.rawValue)] \(i.message)") }
    }

    var jobs: [(String, (TextOut) throws -> Void)] {
        [
            ("validate-hercules.txt", { o in printIssues(try loader.project("hercules"), o) }),
            ("validate-hercules-42.txt", { o in printIssues(try loader.project("hercules", cameraCount: 42), o) }),
            ("validate-hercules-rebuild.txt", { o in printIssues(try loader.project("hercules-rebuild"), o) }),
            ("validate-example-3cam.txt", { o in printIssues(try loader.project("example-3cam"), o) }),
            ("loadtest-hercules.txt", { o in try loadTest("hercules", o) }),
            ("loadtest-hercules-rebuild.txt", { o in try loadTest("hercules-rebuild", o) }),
            ("demo.txt", { o in try demo(o) }),
            ("refusals.txt", { o in try refusals(o) }),
            ("internal.txt", { o in try internalSources(o) }),
            ("state-hercules-rebuild.txt", { o in try loader.project("hercules-rebuild").stateReport().forEach(o.line) }),
            ("state-example-3cam.txt", { o in try loader.project("example-3cam").stateReport().forEach(o.line) }),
            ("state-errors.txt", { o in
                try loader.project(json: loader.loadJSON("fixtures/state-errors.json")).stateReport().forEach(o.line)
            }),
            ("state-captured.txt", { o in
                try loader.project("hercules-rebuild", captured: loader.loadJSON("fixtures/snapshot-hercules.json"))
                    .stateReport().forEach(o.line)
            }),
            ("drift-hercules-rebuild.txt", { o in
                try loader.project("hercules-rebuild")
                    .driftLines(snapshot: loader.loadJSON("fixtures/snapshot-hercules.json")).forEach(o.line)
            }),
            ("validate-hercules-52.txt", { o in printIssues(try loader.project("hercules-52"), o) }),
            ("loadtest-hercules-52.txt", { o in try loadTest("hercules-52", o) }),
            ("state-hercules-52.txt", { o in try loader.project("hercules-52").stateReport().forEach(o.line) }),
            ("ties-hercules-52.txt", { o in try ties(o) }),
        ]
    }

    /// 52-camera recable: ATEM 2 cameras reach the cart through ties into ATEM 1.
    func ties(_ out: TextOut) throws {
        let t = try loader.project("hercules-52")
        var st = PlantSnapshot()
        let monitors = t.destinations.entries.filter { $0.value.kind == "monitor" }.map(\.key)
        out.line("hercules-52: cameras 29-37 (all on ATEM 2) on the 9 cart monitors, then more screens")
        var reqs = monitors.enumerated().map { (TopologyLoader.format("kx{n:02}", ["n": .int(29 + $0.offset)]), $0.element) }
        reqs += [("kx01", "cart.vh.out10"), ("kx40", "cart.vh.out11"), ("kx02", "cart.vh.out11")]
        for (src, dst) in reqs {
            let p = t.resolve(source: src, destination: dst, state: st)
            out.line("> \(t.sources[src]?.name ?? src)  ->  \(t.destinations[dst]?.label ?? dst)")
            guard p.ok else {
                out.line("  REFUSED: \(p.refusal?.message ?? "")")
                continue
            }
            st.commit(p, in: t)
            out.line("  ok via \(p.resources.joined(separator: ", "))")
        }
    }

    /// Route a different array camera to every cart monitor at once; report refusals.
    func loadTest(_ name: String, _ out: TextOut) throws {
        let topo = try loader.project(name)
        var st = PlantSnapshot()
        let monitors = topo.destinations.entries.filter { $0.value.kind == "monitor" }.map(\.key)
        let cams = topo.sources.entries.filter { $0.value.group == "array" }.map(\.key)
        var ok = 0, refused = 0
        for (i, dest) in monitors.enumerated() {
            let cam = cams[(i * 5) % cams.count]
            let p = topo.resolve(source: cam, destination: dest, state: st)
            if p.ok {
                st.commit(p, in: topo)
                ok += 1
            } else {
                refused += 1
            }
        }
        out.line("\(topo.project): \(monitors.count) cart monitors, distinct camera on each -> "
                 + "\(ok) routed, \(refused) refused without stealing")
    }

    @discardableResult
    func route(_ out: TextOut, _ topo: Topology, _ st: inout PlantSnapshot, _ src: String, _ dst: String,
               looks: [String] = [], steal: Bool = false) -> RoutePlan {
        let p = topo.resolve(source: src, looks: looks, destination: dst, state: st, allowSteal: steal)
        let dl = topo.destinations[dst]?.label ?? dst
        let tag = looks.isEmpty ? "" : " + \(looks.joined(separator: "+"))"
        out.line("\n> \(topo.sources[src]?.name ?? src)\(tag)  ->  \(dl)")
        guard p.ok else {
            out.line("  REFUSED: \(p.refusal?.message ?? "")")
            return p
        }
        for c in p.commands { out.line("  \(c.describe(in: topo))") }
        if !p.shared.isEmpty { out.line("  shares already-live: \(p.shared.joined(separator: ", "))") }
        for (res, imp) in p.orderedSteals {
            out.line("  STEALS \(res) from: \(imp.map { topo.destinations[$0]?.label ?? $0 }.joined(separator: ", "))")
        }
        st.commit(p, in: topo)
        return p
    }

    /// One request per kind of refusal, so both engines name blockers the same way.
    func refusals(_ out: TextOut) throws {
        func show(_ topo: Topology, _ st: inout PlantSnapshot, _ src: String, _ dst: String,
                  looks: [String] = [], steal: Bool = false) {
            let p = topo.resolve(source: src, looks: looks, destination: dst, state: st, allowSteal: steal)
            let tag = looks.isEmpty ? "" : " + \(looks.joined(separator: "+"))"
            let sname = topo.sources[src]?.name ?? src
            let dname = topo.destinations[dst]?.label ?? dst
            out.line("> \(sname)\(tag)  ->  \(dname)" + (steal ? "  (second press)" : ""))
            guard p.ok else {
                out.line("  REFUSED: \(p.refusal?.message ?? "")")
                return
            }
            for (res, imp) in p.orderedSteals {
                out.line("  STEALS \(res) from: \(imp.map { topo.destinations[$0]?.label ?? $0 }.joined(separator: ", "))")
            }
            st.commit(p, in: topo)
            out.line("  ok via \(p.resources.joined(separator: ", "))")
        }

        let rb = try loader.project("hercules-rebuild")
        var st = PlantSnapshot()
        let monitors = rb.destinations.entries.filter { $0.value.kind == "monitor" }.map(\.key)
        out.line("hercules-rebuild: ATEM 1 cameras 1-8 on the first 8 cart monitors, then a 9th")
        for (i, dest) in monitors.prefix(8).enumerated() {
            let cam = TopologyLoader.format("kx{n:02}", ["n": .int(i + 1)])
            st.commit(rb.resolve(source: cam, destination: dest, state: st), in: rb)
        }
        show(rb, &st, "kx09", monitors[8])
        show(rb, &st, "kx09", monitors[8], steal: true)
        show(rb, &st, "kx02", "hd2.in1")
        st.recording.insert("hd2.in1")
        show(rb, &st, "kx40", "hd2.in1")

        let hz = try loader.project("hercules")
        st = PlantSnapshot()
        out.line("\nhercules (as documented)")
        show(hz, &st, "clean1", "hd1.in1")
        show(hz, &st, "kx01", "cart.vh.out1", looks: ["denoise"])
        show(hz, &st, "kx01", "cart.vh.out1", looks: ["lut:dit"])
        show(hz, &st, "kx01", "nowhere")
        show(hz, &st, "kx99", "cart.vh.out1")
    }

    /// ATEM internal sources: program and clean feeds, selected on an aux like any input.
    func internalSources(_ out: TextOut) throws {
        let rb = try loader.project("hercules-rebuild")
        var st = PlantSnapshot()
        let feeds = rb.sources.entries.filter { $0.value.group == "feeds" }
            .map { "\($0.key) = \($0.value.port) (\($0.value.name))" }
        out.line("hercules-rebuild feeds: " + feeds.joined(separator: ", "))
        for (src, dst) in [("atem1.program", "cart.vh.out1"), ("atem1.clean1", "hd1.in1"),
                           ("atem2.program", "cart.vh.out2"), ("atem1.program", "cart.vh.out3")] {
            let p = rb.resolve(source: src, destination: dst, state: st)
            out.line("\n> \(rb.sources[src]?.name ?? src)  ->  \(rb.destinations[dst]?.label ?? dst)")
            guard p.ok else {
                out.line("  REFUSED: \(p.refusal?.message ?? "")")
                continue
            }
            for c in p.commands { out.line("  \(c.describe(in: rb))") }
            if !p.shared.isEmpty { out.line("  shares already-live: \(p.shared.joined(separator: ", "))") }
            st.commit(p, in: rb)
        }
    }

    func demo(_ out: TextOut) throws {
        let rule = String(repeating: "=", count: 78)
        out.line(rule)
        out.line("HERCULES -- validate as documented (36 cameras)")
        let topo = try loader.project("hercules")
        printIssues(topo, out)

        out.line("\nHERCULES -- validate at 42 cameras (37-42 -> ATEM 2 inputs 9-14, planned)")
        let t42 = try loader.project("hercules", cameraCount: 42)
        for i in t42.issues where i.message.contains("kx3") || i.message.contains("kx4") || i.level == .info {
            out.line("  [\(i.level.rawValue)] \(i.message)")
        }
        out.line("  cameras loaded: \(t42.sources.values.filter { $0.group == "array" }.count)")

        var st = PlantSnapshot()
        out.line("\n" + rule)
        out.line("SCENARIO 1 -- the Aux 3 clash in today's Companion pages")
        out.line("Companion pins BOTH 'Add'l 2 camera picks' and 'Smart Cart multiview cycle' to ATEM 1 Aux 3")
        out.line("(Videohub in 3). Start from the state the Smart Cart multiview button leaves behind:")
        st.carries["atem1.aux3"] = Signature("atem1.mv1")
        st.carries["cart.vh.out2"] = Signature("atem1.mv1")
        st.routes["cart.vh.out2"] = ActiveRoute(source: "atem1.mv1", looks: [],
                                                resources: ["atem1.aux3", "cart.vh.out2"])
        out.line("  Smart Cart (Top Right) = ATEM1 Multi 1 via Aux 3 -> Videohub in 3")
        out.line("  Companion's 'FC Cam' key on Add'l 2 would now set Aux 3 to input 23 and silently")
        out.line("  replace the Smart Cart multiview. The engine instead:")
        route(out, topo, &st, "kx23", "cart.vh.out9")
        route(out, topo, &st, "kx10", "cart.vh.out8")

        out.line("\nSCENARIO 2 -- same camera to a second destination reuses the live path")
        route(out, topo, &st, "kx23", "cart.vh.out3")

        out.line("\nSCENARIO 3 -- recording protection")
        st.recording.insert("hd1.in1")
        route(out, topo, &st, "kx05", "hd1.in1")

        out.line("\nSCENARIO 4 -- the tie-line pool runs out (ATEM 1 has 4 returns into the cart)")
        route(out, topo, &st, "kx30", "cart.vh.out4")
        out.line("  (Aux 1-4 now all carry a different picture)")
        route(out, topo, &st, "kx01", "cart.vh.out6")
        out.line("\n  Same request with confirm-before-steal (second press):")
        route(out, topo, &st, "kx01", "cart.vh.out6", steal: true)
        out.line("  (Aux 2, 3 and 4 each feed one picture; the least recently used one goes)")
        let broken = st.routes.entries.filter { $0.value.broken }.map { topo.destinations[$0.key]?.label ?? $0.key }
        out.line("  now flagged broken (amber keys): \(broken.joined(separator: ", "))")

        out.line("\n" + rule)
        out.line("EXAMPLE 3-CAM SHOW on the DTSv2 cart -- same engine, different project file")
        let ex = try loader.project("example-3cam")
        printIssues(ex, out)
        var s2 = PlantSnapshot()
        out.line("\n  The sheets' three look modes, as requests:")
        route(out, ex, &s2, "camA", "cart.vh.out3", looks: ["lut:cart"])
        route(out, ex, &s2, "camA", "cart.vh.out4", looks: ["lut:dit"])
        route(out, ex, &s2, "camB", "cart.vh.out5", looks: ["lut:dit"])
        route(out, ex, &s2, "camA", "cart.vh.out1", looks: ["lut:cart", "downconvert_1080"])

        out.line("\n" + rule)
        out.line("STREAM DECK PAGE MATH (Hercules views, MK.2 = 15 keys, 4 source keys per bank)")
        let groups = ["array", "multiviews", "witcams", "feeds"]
        let counts = groups.map { g in t42.sources.values.filter { $0.group == g }.count }
        let dict = zip(groups, counts).map { "'\($0)': \($1)" }.joined(separator: ", ")
        out.line("  sources at 42 cams: {\(dict)}  total \(counts.reduce(0, +))")
        out.line("  views: \(topo.views.count) template pages (one per destination), "
                 + "vs 33 bank pages + 3 hubs in Companion at 36 cameras")
    }
}
