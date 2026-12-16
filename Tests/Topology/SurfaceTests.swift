import Foundation

// Executor and surface-engine checks on a fake clock with fake drivers. No network, no
// devices. Called from main.swift.

final class ManualScheduler: ExecutorScheduler {
    private(set) var now: TimeInterval = 0
    private var tasks: [(at: TimeInterval, seq: Int, work: () -> Void)] = []
    private var seq = 0

    func after(_ delay: TimeInterval, _ work: @escaping () -> Void) {
        seq += 1
        tasks.append((now + max(0, delay), seq, work))
    }

    /// Runs everything due within `seconds`, in time order, including work scheduled meanwhile.
    func advance(_ seconds: TimeInterval) {
        let end = now + seconds
        while let next = tasks.filter({ $0.at <= end }).min(by: { ($0.at, $0.seq) < ($1.at, $1.seq) }) {
            tasks.removeAll { $0.seq == next.seq }
            now = max(now, next.at)
            next.work()
        }
        now = end
    }
}

/// A device that applies each command `latency` seconds after it's sent, unless `deaf`.
final class FakeDriver: DeviceDriver {
    let deviceID: String
    var isOnline = true
    var latency: TimeInterval = 0.03
    var deaf = false
    var sent: [DeviceCommand] = []
    var crosspoints: [String: Int64] = [:]       // "out9" / "aux3" -> input / source ID
    private let clock: ManualScheduler

    init(_ id: String, clock: ManualScheduler) {
        deviceID = id
        self.clock = clock
    }

    static func key(_ c: DeviceCommand) -> (String, Int64) {
        switch c {
        case let .videohubRoute(_, o, i): return ("out\(o)", Int64(i))
        case let .atemAux(_, a, s): return ("aux\(a)", s)
        case let .atemMultiviewWindow(_, m, w, s): return ("mv\(m).\(w)", s)
        }
    }

    func send(_ command: DeviceCommand) {
        sent.append(command)
        guard !deaf else { return }
        let (k, v) = Self.key(command)
        clock.after(latency) { [weak self] in self?.crosspoints[k] = v }
    }

    func readback(_ command: DeviceCommand) -> Bool? {
        let (k, v) = Self.key(command)
        guard let cur = crosspoints[k] else { return nil }
        return cur == v
    }
}

func runSurfaceTests(loader: TopologyLoader, topoDir: URL, check: (Bool, String) -> Void) {
    // MARK: executor
    do {
        let clock = ManualScheduler()
        let a = FakeDriver("atem1", clock: clock), v = FakeDriver("cart.vh", clock: clock)
        let ex = RouteExecutor(drivers: ["atem1": a, "cart.vh": v], scheduler: clock)
        let cmds: [DeviceCommand] = [.atemAux(device: "atem1", aux: 1, sourceID: 1),
                                     .videohubRoute(device: "cart.vh", output: 8, input: 30)]
        var result: ExecutionResult?
        ex.run(cmds) { result = $0 }
        check(a.sent.count == 1 && v.sent.isEmpty, "executor: destination waits for the upstream readback")
        clock.advance(0.02)
        check(v.sent.isEmpty, "executor: no destination send before the aux confirms")
        clock.advance(0.2)
        check(result?.ok == true && result?.hops.count == 2, "executor: two hops confirmed")
        check((result?.hops.first?.ms ?? 0) >= 30 && (result?.hops.first?.ms ?? 999) < 60, "executor: hop time measured")

        // Timeout: the aux never reads back; the destination is never touched.
        a.deaf = true
        result = nil
        ex.run([.atemAux(device: "atem1", aux: 2, sourceID: 5), .videohubRoute(device: "cart.vh", output: 9, input: 31)]) { result = $0 }
        clock.advance(0.49)
        check(result == nil, "executor: still waiting inside 500 ms")
        clock.advance(0.05)
        check(result?.ok == false && result?.failure?.contains("500 ms") == true, "executor: hop times out at 500 ms")
        check(v.sent.count == 1, "executor: destination not sent after an upstream failure")

        // Readback that says something else.
        a.deaf = false
        a.crosspoints["aux3"] = 7
        a.latency = 10
        result = nil
        ex.run([.atemAux(device: "atem1", aux: 3, sourceID: 9)]) { result = $0 }
        clock.advance(0.6)
        check(result?.failure?.contains("still reports something else") == true, "executor: wrong readback named")

        // Offline is refused before sending; plans queue one at a time.
        a.latency = 0.03
        v.isOnline = false
        check(ex.blocker(for: cmds)?.device == "cart.vh", "executor: offline device blocks")
        v.isOnline = true
        var order: [Int] = []
        ex.run([.atemAux(device: "atem1", aux: 4, sourceID: 1)]) { _ in order.append(1) }
        ex.run([.atemAux(device: "atem1", aux: 5, sourceID: 1)]) { _ in order.append(2) }
        check(ex.queuedCount == 1, "executor: second plan queues")
        clock.advance(0.2)
        check(order == [1, 2], "executor: plans run in order")
        // Re-sending a route that's already up confirms at once (key pressed twice).
        result = nil
        ex.run([.atemAux(device: "atem1", aux: 4, sourceID: 1)]) { result = $0 }
        check(result?.ok == true && a.sent.last == .atemAux(device: "atem1", aux: 4, sourceID: 1),
              "executor: a repeated route re-sends and confirms")
    }

    // MARK: engine
    do {
        let clock = ManualScheduler()
        let a1 = FakeDriver("atem1", clock: clock), a2 = FakeDriver("atem2", clock: clock)
        let vh = FakeDriver("cart.vh", clock: clock)
        let ex = RouteExecutor(drivers: ["atem1": a1, "atem2": a2, "cart.vh": vh], scheduler: clock)
        let engine = SurfaceEngine(topologyDir: topoDir, executor: ex)
        var changes = 0
        engine.onChange = { changes += 1 }
        var logLines: [String] = []
        engine.onLog = { logLines.append($0) }
        try engine.load(project: "hercules-rebuild")
        check(engine.availableProjects.contains("example-3cam"), "engine: lists projects")

        func dest(_ id: String) -> [String: Any] {
            (engine.snapshot()["destinations"] as? [[String: Any]] ?? []).first { $0["id"] as? String == id } ?? [:]
        }
        func send(_ m: [String: Any]) -> [String: Any] { engine.handle(m) ?? [:] }

        let snap = engine.snapshot()
        let views = (snap["views"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
        check(views == ["Smart Cart", "Add'l 1", "Add'l 2"], "engine: views in project order")
        check((snap["sources"] as? [Any])?.count == 53, "engine: 53 sources")
        check(engine.handle(["type": "mock.reset"]) == nil, "engine: unknown types get no ack")
        check(send(["type": "ping", "id": "p"])["ok"] as? Bool == true, "engine: ping")
        let bad = send(["type": "route", "id": "b", "source": 5])
        check((bad["refusal"] as? [String: Any])?["code"] as? String == "invalid", "engine: malformed route is invalid")
        let unk = send(["type": "route", "id": "u", "source": "nope", "destination": "cart.vh.out1"])
        check((unk["refusal"] as? [String: Any])?["code"] as? String == "unknown", "engine: unknown source")

        let r1 = send(["type": "route", "id": "1", "source": "kx01", "looks": ["cam"], "destination": "cart.vh.out8"])
        check(r1["ok"] as? Bool == true && r1["routeID"] as? String == "r-1", "engine: route acked with a routeID")
        check(dest("cart.vh.out8")["state"] as? String == "pending", "engine: pending until readback")
        clock.advance(0.2)
        check(dest("cart.vh.out8")["state"] as? String == "ok" && dest("cart.vh.out8")["source"] as? String == "kx01",
              "engine: ok after readback")
        check(a1.sent.first == .atemAux(device: "atem1", aux: 1, sourceID: 1), "engine: upstream aux sent first")
        check(logLines.last?.contains("\"ok\":true") == true, "engine: route logged")

        // Fill the 8 ATEM 1 returns, then the 9th is occupied and stealable.
        for n in 2...8 {
            _ = send(["type": "route", "id": "f\(n)", "source": "kx0\(n)", "destination": "cart.vh.out\(n - 1)"])
        }
        clock.advance(1)
        let ninth = send(["type": "route", "id": "9", "source": "kx09", "destination": "cart.vh.out9"])
        let refusal = ninth["refusal"] as? [String: Any] ?? [:]
        check(refusal["code"] as? String == "occupied" && refusal["stealable"] as? Bool == true, "engine: 9th is occupied, stealable")
        let victims = (refusal["steals"] as? [[String: Any]] ?? []).flatMap { $0["destinations"] as? [String] ?? [] }
        check(victims.count == 1, "engine: steal names one victim")
        let stolen = send(["type": "route", "id": "9s", "source": "kx09", "destination": "cart.vh.out9", "steal": true])
        clock.advance(0.3)
        check(stolen["ok"] as? Bool == true && dest(victims.first ?? "")["state"] as? String == "broken",
              "engine: steal marks the victim broken")

        // Drift: someone changes out9 by hand.
        vh.crosspoints["out9"] = 1
        engine.poll()
        check(dest("cart.vh.out9")["state"] as? String == "drifted", "engine: readback change shows drifted")

        // Offline.
        a2.isOnline = false
        let off = send(["type": "route", "id": "o", "source": "wit1", "destination": "cart.vh.out9"])
        check((off["refusal"] as? [String: Any])?["code"] as? String == "offline", "engine: offline device refuses")
        a2.isOnline = true

        // A hop that never confirms: the destination shows broken and its resources free up.
        engine.reset()
        a1.deaf = true
        _ = send(["type": "route", "id": "d", "source": "kx20", "destination": "cart.vh.out1"])
        clock.advance(0.6)
        let d1 = dest("cart.vh.out1")
        check(d1["state"] as? String == "broken" && (d1["reason"] as? String ?? "").contains("500 ms"),
              "engine: failed hop shows broken with the reason")
        check(engine.state.routes["cart.vh.out1"] == nil && engine.state.carries.isEmpty, "engine: failed route released")
        a1.deaf = false

        // Favourites.
        _ = send(["type": "route", "id": "w", "source": "wit2", "destination": "cart.vh.out8"])
        clock.advance(0.3)
        let rid = dest("cart.vh.out8")["routeID"] as? String ?? ""
        check(send(["type": "favorite.bind", "id": "fb", "slot": 1, "routeID": rid])["ok"] as? Bool == true, "engine: favourite binds")
        check((engine.snapshot()["favorites"] as? [[String: Any]])?.first?["label"] as? String == "Witcam 2 > Addl 1",
              "engine: favourite label")
        check(send(["type": "favorite.bind", "id": "fx", "slot": 2, "routeID": "r-nope"])["ok"] as? Bool == false,
              "engine: stale routeID refused")
        check((send(["type": "salvo", "id": "s", "salvoID": "nope"])["refusal"] as? [String: Any])?["code"] as? String == "unknown",
              "engine: unknown salvo")

        // Project switch and JSON encoding.
        try engine.load(project: "example-3cam")
        let v3 = (engine.snapshot()["views"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
        check(v3 == ["TV Logic 1", "Top Left"], "engine: example-3cam views")
        let lut = send(["type": "route", "id": "l", "source": "camA", "looks": ["lut:dit"], "destination": "cart.vh.out4"])
        check(lut["ok"] as? Bool == true, "engine: Ext LUT route on example-3cam")
        let text = SurfaceEngine.encode(engine.snapshotMessage())
        check(text.contains("\"reason\":null") && text.contains("\"type\":\"snapshot\""), "engine: snapshot encodes nil as null")
        check(changes > 0, "engine: change callbacks fire")

        // Show file revision and "show is live" (Nexus-Space #8).
        func project() -> [String: Any] { engine.snapshot()["project"] as? [String: Any] ?? [:] }
        let rev3 = project()["fileRevision"] as? String ?? ""
        check(rev3.hasPrefix("sha256:") && rev3.count == 23, "engine: fileRevision is sha256:<16 hex>")
        // Same rule as streamdeck/mock/mock_server.py file_revision(); update with the JSON mirror.
        check(rev3 == "sha256:ddb15708ea2ebafe", "engine: fileRevision matches the Python mock's (got \(rev3))")
        try engine.load(project: "example-3cam")
        check(project()["fileRevision"] as? String == rev3, "engine: same files give the same fileRevision")
        try engine.load(project: "hercules-rebuild")
        check(project()["fileRevision"] as? String != rev3, "engine: another project has another fileRevision")
        check(engine.snapshot()["live"] as? Bool == false && (engine.snapshot()["liveSince"] as? String) == nil,
              "engine: not live by default, liveSince null")
        var saved: [Bool] = []
        engine.onLiveChanged = { on, _ in saved.append(on) }
        let before = engine.revision
        check(send(["type": "show.live", "id": "lv", "on": true])["ok"] as? Bool == true, "engine: show.live acked")
        check(engine.snapshot()["live"] as? Bool == true && engine.snapshot()["liveSince"] is String,
              "engine: live with a start time")
        check(engine.revision > before && saved == [true], "engine: going live is a change and is persisted")
        check(logLines.last?.contains("\"type\":\"show.live\"") == true, "engine: show.live logged")
        _ = send(["type": "show.live", "id": "lv2", "on": true])
        check(saved == [true], "engine: repeating show.live changes nothing")
        let badLive = send(["type": "show.live", "id": "lv3", "on": "yes"])
        check((badLive["refusal"] as? [String: Any])?["code"] as? String == "invalid", "engine: show.live needs a bool")
        try engine.load(project: "example-3cam")
        check(engine.live, "engine: live survives a project switch")
        engine.unload()
        let empty = engine.snapshot()
        check(empty["live"] as? Bool == true && (empty["project"] as? [String: Any])?["fileRevision"] is NSNull,
              "engine: no project keeps live, fileRevision null")
        check(send(["type": "show.live", "id": "lv4", "on": false])["ok"] as? Bool == true && !engine.live
              && saved == [true, false], "engine: show.live works with no project loaded")
    } catch {
        check(false, "surface engine: \(error)")
    }

    // MARK: routing through Nexus: camera numbers, confirmed routes, ties (Nexus Space #25)
    do {
        let clock = ManualScheduler()
        let a1 = FakeDriver("atem1", clock: clock), a2 = FakeDriver("atem2", clock: clock)
        let vh = FakeDriver("cart.vh", clock: clock)
        let ex = RouteExecutor(drivers: ["atem1": a1, "atem2": a2, "cart.vh": vh], scheduler: clock)
        let engine = SurfaceEngine(topologyDir: topoDir, executor: ex)
        try engine.load(project: "hercules-52")
        var replies: [[String: Any]] = []
        func send(_ m: [String: Any]) -> [String: Any] { engine.handle(m, reply: { replies.append($0) }) ?? [:] }
        func dest(_ id: String) -> [String: Any] {
            (engine.snapshot()["destinations"] as? [[String: Any]] ?? []).first { $0["id"] as? String == id } ?? [:]
        }

        let srcs = engine.snapshot()["sources"] as? [[String: Any]] ?? []
        let cam35 = srcs.first { $0["id"] as? String == "kx35" } ?? [:]
        check(cam35["cameraNumber"] as? Int == 35 && cam35["name"] as? String == "IC Cam", "camera number: in the snapshot")
        check(srcs.first { $0["id"] as? String == "wit1" }?["cameraNumber"] == nil, "camera number: only array cameras carry one")

        // Camera 35 is on ATEM 2; Top Left goes through an ATEM 2 return.
        let r = send(["type": "route", "id": "c35", "camera": 35, "destination": "cart.vh.out1", "await": "confirmed"])
        check(r["ok"] as? Bool == true, "camera number: route by camera number")
        check(replies.isEmpty, "confirmed: no routed report before readback")
        clock.advance(0.3)
        check(dest("cart.vh.out1")["source"] as? String == "kx35", "camera number: camera 35 on Top Left")
        let routed = replies.first ?? [:]
        check(replies.count == 1 && routed["type"] as? String == "routed" && routed["id"] as? String == "c35"
              && routed["ok"] as? Bool == true && routed["routeID"] as? String == r["routeID"] as? String,
              "confirmed: one routed report with the request id and routeID")
        check((routed["hops"] as? [[String: Any]])?.count == 2, "confirmed: report lists each confirmed hop")

        // No await: no report.
        _ = send(["type": "route", "id": "n", "camera": 1, "destination": "cart.vh.out2"])
        clock.advance(0.3)
        check(replies.count == 1, "confirmed: plain routes send no routed report")

        // A failing hop reports ok false with the reason.
        a2.deaf = true
        _ = send(["type": "route", "id": "f", "camera": 40, "destination": "cart.vh.out3", "await": "confirmed"])
        clock.advance(0.7)
        let fail = replies.last ?? [:]
        check(replies.count == 2 && fail["ok"] as? Bool == false && (fail["failure"] as? String ?? "").contains("atem2"),
              "confirmed: failed route reports ok false and the device")
        a2.deaf = false

        let none = send(["type": "route", "id": "x", "camera": 99, "destination": "cart.vh.out4"])
        check((none["refusal"] as? [String: Any])?["code"] as? String == "unknown", "camera number: unknown camera")
        let badAwait = send(["type": "route", "id": "y", "camera": 2, "destination": "cart.vh.out4", "await": "soon"])
        check((badAwait["refusal"] as? [String: Any])?["code"] as? String == "invalid", "confirmed: bad await is invalid")

        // ATEM 2 cameras beyond its 5 returns go through a tie into ATEM 1.
        engine.reset()
        for (i, n) in (29...35).enumerated() {
            _ = send(["type": "route", "id": "t\(n)", "camera": n, "destination": "cart.vh.out\(i + 1)"])
        }
        clock.advance(1)
        let tied = engine.state.routes["cart.vh.out7"]?.resources ?? []
        check(tied.first == "atem2.aux21" && tied.contains("atem1.aux2"), "ties: 7th ATEM 2 camera crosses a tie")
        check(dest("cart.vh.out7")["state"] as? String == "ok", "ties: tied route confirmed")

        // Decks protect their record input while they record.
        engine.reset()
        check(dest("hd1.in1")["state"] as? String != "protected", "recording: idle deck input is free")
        engine.setRecording(["hd1"])
        let rec = dest("hd1.in1")
        check(rec["state"] as? String == "protected" && (rec["reason"] as? String ?? "").contains("recording"),
              "recording: recording deck input shows protected")
        check(dest("hd2.in1")["state"] as? String != "protected", "recording: only the recording deck")
        let blocked = send(["type": "route", "id": "r1", "camera": 3, "destination": "hd1.in1"])
        check((blocked["refusal"] as? [String: Any])?["code"] as? String == "protected", "recording: route to it refused")
        let other = send(["type": "route", "id": "r2", "camera": 3, "destination": "hd2.in1"])
        check(other["ok"] as? Bool == true, "recording: the other deck still routes")
        engine.reset()
        check(engine.state.recording == ["hd1.in1"], "recording: survives reset")
        engine.setRecording([])
        let freed = send(["type": "route", "id": "r3", "camera": 3, "destination": "hd1.in1"])
        check(freed["ok"] as? Bool == true, "recording: route allowed once the deck stops")
    } catch {
        check(false, "routing through Nexus: \(error)")
    }
}
