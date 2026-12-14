import Foundation

// Rig State map checks. Built by Tools/test-rigmap.sh.
//
//   build/rigmap-tests <Topology dir>
//
// Lays the fixture snapshot (Topology/json/fixtures/snapshot-hercules.json) over
// hercules-rebuild and checks the cable list, signal chains and device rows. Exits 0 only
// if every check passes. Pure logic: no device, no AppKit.

let args = CommandLine.arguments
let topoDir = URL(fileURLWithPath: args.count > 1 ? args[1] : "Topology", isDirectory: true)
let jsonDir = topoDir.appendingPathComponent("json")
var failures = 0

func check(_ ok: Bool, _ what: String) {
    if !ok {
        failures += 1
        print("FAIL: \(what)")
    }
}

do {
    let topo = try TopologyLoader(root: jsonDir).project("hercules-rebuild")
    var snap = try OrderedJSON.parse(contentsOf: jsonDir.appendingPathComponent("fixtures/snapshot-hercules.json"))
    // An ATEM input name, as RigReader now reads them.
    if case .object(var root) = snap, var devs = root["devices"]?.object, var a1 = devs["atem1"]?.object,
       var names = a1["names"]?.object {
        names["atem1.in5"] = .string("BA Cam")
        a1["names"] = .object(names)
        devs["atem1"] = .object(a1)
        root["devices"] = .object(devs)
        snap = .object(root)
    }
    let map = RigMap(topo: topo, snapshot: snap)

    print("Cables:")
    for line in map.cableReport { print("  " + line) }
    print("Signals across devices:")
    for line in map.chainReport { print("  " + line) }

    // Cables: both ends' names.
    let all = map.cables.flatMap(\.cables)
    let aux1 = all.first { $0.src == "atem1.aux1" && $0.dst == "cart.vh.in30" }
    check(aux1?.srcName == .named("Cart Return 1"), "aux1 sender name")
    check(aux1?.dstName == .named("ATEM 1 Aux 1"), "aux1 receiver name")
    check(aux1?.verdict == .differ, "aux1 two names")
    let aux3 = all.first { $0.src == "atem1.aux3" }
    check(aux3?.srcName == .factory("Aux 3") && aux3?.verdict == .unnamed, "aux3 factory label")
    let rec = all.first { $0.src == "atem1.aux24" }
    check(rec?.dstName == .notRead, "deck input has no name: \(String(describing: rec?.dstName))")
    let hd2 = all.first { $0.src == "atem2.aux24" }
    check(hd2?.dstName == .offline && hd2?.verdict == .unknown, "hd2 offline")
    let cam = all.first { $0.dst == "atem1.in5" }
    check(cam?.srcName == .project("BA Cam") && cam?.dstName == .named("BA Cam") && cam?.verdict == .match,
          "camera cable matches the read input name: \(String(describing: cam))")
    check(map.cables.contains { $0.title == "Camera array → ATEM 1" }, "camera group title: \(map.cables.map(\.title))")

    // Chains: Videohub Out 1 traced back to ATEM 1 Program over the Aux 1 cable.
    let out1 = map.chains.first { $0.end == "cart.vh.out1" }
    check(out1?.hops.map(\.port) == ["atem1.int1", "atem1.aux1", "cart.vh.in30", "cart.vh.out1"],
          "out1 chain: \(out1?.hops.map(\.port) ?? [])")
    check(out1?.hops.map(\.link) == [.route, .cable, .route, nil], "out1 links")
    check(out1?.crossesDevices == true, "out1 crosses devices")
    let deck = map.chains.first { $0.end == "hd1.in1" }
    check(deck?.hops.map(\.port) == ["atem1.int3", "atem1.aux24", "hd1.in1"], "deck chain: \(deck?.hops.map(\.port) ?? [])")
    check(map.chains.contains { $0.end == "atem2.in5" }, "ATEM 2 In 5 fed from ATEM 1 is a chain end")

    // Devices.
    let rows = map.routerRows("cart.vh")
    check(rows.count == 40, "40 router outputs")
    check(rows[0].feed?.contains("ATEM 1 Aux 1") == true, "out1 feed: \(rows[0].feed ?? "-")")
    check(rows.filter(\.notable).count < 40 && rows[0].notable, "notable filter")
    let auxes = map.auxRows("atem1")
    check(auxes.first?.goesTo.first?.hasPrefix(map.label("cart.vh.in30")) == true, "aux1 goes to: \(auxes.first?.goesTo ?? [])")
    check(auxes.first { $0.number == 2 }?.nameDrift == "Cart Return 2", "aux2 name drift")
    check(map.label("sdk:2001") == "Color 1", "sdk label")
    let mv1 = map.multiviews("atem1").first { $0.port == "atem1.mv1" }
    check(mv1?.layout == "3" && mv1?.layoutDrift == "15", "mv1 layout drift: \(String(describing: mv1?.layoutDrift))")
    let summaries = map.devices
    check(summaries.first { $0.id == "atem2" }?.standardDrift == "2160p23.98", "atem2 standard drift")
    check(summaries.first { $0.id == "hd2" }?.online == false, "hd2 offline")
    // USB converters and LUT boxes Nexus can't read are listed with how they're set.
    let decim = summaries.first { $0.id == "cart.decim_a" }
    check(decim?.control?.contains("Decimator USB Control Panel") == true && decim?.control?.contains("USB") == true,
          "Decimator A listed as vendor-app device: \(String(describing: decim?.control))")
    check(summaries.first { $0.id == "cart.lutbox_a" }?.control?.contains("WonderLookPro") == true, "IS-mini listed")
    check(!summaries.contains { $0.id == "cart.lutbox_c" }, "generic LUT box C not listed")
    check(summaries.filter { $0.id == "cart.vh" }.count == 1 && summaries.first { $0.id == "cart.vh" }?.control == nil,
          "Videohub listed once, from the snapshot")

    // A rig with no cable map (Capture as New Rig): Nexus guesses cables from the names.
    var bare = topo
    bare.wires = []
    let guesses = RigMap(topo: bare, snapshot: snap).suggestedCables
    let pairs = Set(guesses.map(\.id))
    for want in ["atem1.aux1>cart.vh.in30", "atem1.aux2>cart.vh.in31", "atem1.aux24>hd1.in1", "atem2.aux24>hd2.in1"] {
        check(pairs.contains(want), "guess \(want): \(pairs.sorted())")
    }
    check(guesses.count == 4, "only those four guesses: \(pairs.sorted())")
    check(map.suggestedCables.isEmpty, "no guesses where the rig already has the cables")
    print("Guessed cables:")
    for g in guesses { print("  \(g.srcLabel) -> \(g.dstLabel): \(g.why)") }

    // Adding and removing cables in a rig file Nexus wrote, on a copy of the Topology json.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rigmap-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.removeItem(at: tmp)
    let tmpJSON = tmp.appendingPathComponent("json")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: jsonDir, to: tmpJSON)
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent("rigs"), withIntermediateDirectories: true)
    let rigBody = #"{"rig": "cap", "label": "Captured", "devices": {"atem1": {"model": "bmd.atem.constellation.8k.uhd", "label": "ATEM 1"}, "vh1": {"model": "bmd.videohub.40x40.12g", "label": "Videohub 1"}, "hd1": {"model": "bmd.hyperdeck.extreme.8k", "label": "HyperDeck 1"}}}"#
    let header = "# Rig written by Nexus (Rig State > Capture as New Rig) from its open tabs.\n# JSON is valid YAML.\n"
    let yaml = tmp.appendingPathComponent("rigs/cap.yaml"), rigJSON = tmpJSON.appendingPathComponent("rigs/cap.json")
    try Data((header + rigBody + "\n").utf8).write(to: yaml)
    try Data((rigBody + "\n").utf8).write(to: rigJSON)
    try Data(#"{"project": "cap", "label": "Captured (rig only)", "rig": "cap"}"#.utf8)
        .write(to: tmpJSON.appendingPathComponent("projects/cap.json"))
    let toAdd: [(src: String, dst: String, evidence: String)] = [
        (src: "atem1.aux1", dst: "vh1.in30", evidence: "named"),
        (src: "atem1.aux24", dst: "hd1.in1", evidence: "declared"),
        (src: "atem1.aux1", dst: "vh1.in30", evidence: "named")]
    let out = try RigFile.edit(yaml: yaml, json: rigJSON) { wires -> String in
        let n = RigFile.add(toAdd, to: &wires)
        return "added \(n)"
    }
    check(out == "added 2", "add skips a duplicate: \(out ?? "nil")")
    let yamlText = try String(contentsOf: yaml, encoding: .utf8)
    check(yamlText.hasPrefix(header), "yaml keeps its header")
    var loaded = try TopologyLoader(root: tmpJSON).project("cap")
    check(loaded.wires.map { "\($0.src)>\($0.dst):\($0.evidence)" } == ["atem1.aux1>vh1.in30:named", "atem1.aux24>hd1.in1:declared"],
          "loader reads the added cables: \(loaded.wires.map(\.src))")
    check(!loaded.hasErrors, "rig with added cables loads clean: \(loaded.issues.map(\.message))")
    let removed = try RigFile.edit(yaml: yaml, json: rigJSON) { wires in
        RigFile.remove(src: "atem1.aux1", dst: "vh1.in30", from: &wires) ? "removed" : "missing"
    }
    check(removed == "removed", "remove")
    loaded = try TopologyLoader(root: tmpJSON).project("cap")
    check(loaded.wires.count == 1 && loaded.wires.first?.dst == "hd1.in1", "one cable left after remove")
    let handWritten = topoDir.appendingPathComponent("rigs/hercules-stage.yaml")
    let before = try Data(contentsOf: handWritten)
    check(try RigFile.edit(yaml: handWritten, json: tmp.appendingPathComponent("x.json")) { _ in "x" } == nil,
          "a hand-written rig file is refused")
    check(try Data(contentsOf: handWritten) == before, "and left untouched")
    try? FileManager.default.removeItem(at: tmp)

    // Capture never keeps ATEM input names; everything else stays.
    let captured = RigMap.withoutATEMInputNames(snap, topo: topo)
    check(captured["devices"]?["atem1"]?["names"]?["atem1.in5"] == nil, "capture drops ATEM input names")
    check(captured["devices"]?["atem1"]?["names"]?["atem1.aux1"]?.string == "Cart Return 1", "capture keeps aux names")
    check(captured["devices"]?["cart.vh"]?["names"]?["cart.vh.in1"]?.string == "A 5OC", "capture keeps Videohub input names")

    // Factory labels.
    check(RigMap.isFactory("Input 7", port: "cart.vh.in7"), "Input 7 is factory")
    check(!RigMap.isFactory("Input 7", port: "cart.vh.in8"), "Input 7 on in8 is a name")
    check(!RigMap.isFactory("A 5OC", port: "cart.vh.in1"), "A 5OC is a name")
} catch {
    failures += 1
    print("FAIL: \(error)")
}

print(failures == 0 ? "rigmap: all checks passed" : "rigmap: \(failures) failed")
exit(failures == 0 ? 0 : 1)
