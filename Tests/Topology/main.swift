import Foundation

// Topology test runner. Built by Tools/test-topology.sh.
//
//   build/topology-tests <Topology dir> [actual-output dir]
//
// Runs the `topo.py golden` scenarios through the Swift engine and compares each with
// Topology/golden/<name> byte for byte. Exits 0 only if every file matches and every
// unit check passes. Mismatching output is written to the actual-output dir for diffing.

let args = CommandLine.arguments
let topoDir = URL(fileURLWithPath: args.count > 1 ? args[1] : "Topology", isDirectory: true)
let actualDir = URL(fileURLWithPath: args.count > 2 ? args[2] : "build/topology-actual", isDirectory: true)
let loader = TopologyLoader(root: topoDir.appendingPathComponent("json"))

var failures = 0

func check(_ ok: Bool, _ what: String) {
    if !ok {
        failures += 1
        print("FAIL unit: \(what)")
    }
}

// Unit checks for the pieces the golden files don't isolate.
do {
    let v = try OrderedJSON.parse(Data(#"{"b": 1, "a": [true, null, "xé\n"], "c": {"z": 2.5, "y": -3}}"#.utf8))
    check(v.object?.keys == ["b", "a", "c"], "JSON keeps key order")
    check(v["c"]?.object?.keys == ["z", "y"], "JSON keeps nested key order")
    check(v["a"]?.array?[2].string == "xé\n", "JSON string escapes")
    check(v["c"]?["y"]?.int == -3, "JSON negative int")
} catch {
    check(false, "JSON parse: \(error)")
}
// JSONWrite: writing a file topo.py mirrored gives back the same bytes (json.dumps indent=2).
do {
    let url = topoDir.appendingPathComponent("json/fixtures/snapshot-hercules.json")
    let bytes = try Data(contentsOf: url)
    let v = try OrderedJSON.parse(bytes)
    check(Data((v.serialized() + "\n").utf8) == bytes, "JSON writer matches topo.py's json.dumps")
    check(try OrderedJSON.parse(Data(JSONValue.string("a\"b\\c\n\u{1}é").serialized().utf8)) == .string("a\"b\\c\n\u{1}é"),
          "JSON writer escapes")
} catch {
    check(false, "JSON writer: \(error)")
}
check(Topology.matches("HD1_{date}_", "HD1_20261211_") && !Topology.matches("HD1_{date}_", "HD1_2026121_")
      && !Topology.matches("HD1_{date}_", "HD1_20261211_x"), "{date} matching")
check(Topology.splitPort("cart.vh.in7").map { "\($0.device)|\($0.kind.rawValue)|\($0.number)" } == "cart.vh|in|7",
      "splitPort namespaced")
check(Topology.splitPort("atem1.aux24").map { "\($0.device)|\($0.kind.rawValue)|\($0.number)" } == "atem1|aux|24",
      "splitPort aux")
check(Topology.splitPort("atem1.mvx") == nil && Topology.splitPort(".in1") == nil, "splitPort rejects")
check(TopologyLoader.format("kx{n:02}", ["n": .int(7)]) == "kx07", "format zero pad")
check(TopologyLoader.format("{bank}{pos} Cam", ["bank": .string("F"), "pos": .string("C")]) == "FC Cam", "format names")
check(TopologyLoader.bankName(23, size: 4) == ("F", "C"), "bank name 23 = FC")
check(TopologyLoader.bankName(41, size: 4) == ("K", "A"), "bank name 41 = KA")

var map = OrderedMap<Int>()
map["x"] = 1; map["y"] = 2; map["x"] = 3
check(map.keys == ["x", "y"] && map["x"] == 3, "OrderedMap replaces in place")
map["x"] = nil
check(map.keys == ["y"], "OrderedMap removes")

do {
    let cmd = DeviceCommand.atemAux(device: "atem1", aux: 3, sourceID: 23)
    let data = try JSONEncoder().encode(cmd)
    check(try JSONDecoder().decode(DeviceCommand.self, from: data) == cmd, "DeviceCommand round-trips as JSON")
} catch {
    check(false, "DeviceCommand Codable: \(error)")
}

// A resolver never mutates the snapshot it reads; commit does.
do {
    let topo = try loader.project("hercules-rebuild")
    var st = PlantSnapshot()
    let p = topo.resolve(source: "kx01", destination: "cart.vh.out1", state: st)
    check(p.ok && st.routes.isEmpty, "resolve leaves the snapshot alone")
    var firstIsAux = false
    if case .atemAux? = p.commands.first { firstIsAux = true }
    check(firstIsAux, "upstream hop first")
    var lastOutput = 0
    if case .videohubRoute(_, let o, _)? = p.commands.last { lastOutput = o }
    check(lastOutput == 1, "destination hop last")
    st.commit(p, in: topo)
    check(st.routes["cart.vh.out1"]?.source == "kx01" && st.clock == 1, "commit records the route")
    let again = topo.resolve(source: "kx01", destination: "cart.vh.out2", state: st)
    check(again.ok && again.shared.first == p.resources.first, "second destination shares the aux")
} catch {
    check(false, "resolver checks: \(error)")
}

// Executor and v2 surface engine on a fake clock (Tests/Topology/SurfaceTests.swift).
runSurfaceTests(loader: loader, topoDir: topoDir, check: check)

// Golden files.
let scenarios = GoldenScenarios(loader: loader)
var passed = 0
for (name, job) in scenarios.jobs {
    let out = TextOut()
    do {
        try job(out)
    } catch {
        failures += 1
        print("FAIL \(name): \(error)")
        continue
    }
    let goldenURL = topoDir.appendingPathComponent("golden").appendingPathComponent(name)
    guard let golden = try? Data(contentsOf: goldenURL) else {
        failures += 1
        print("FAIL \(name): no golden file at \(goldenURL.path)")
        continue
    }
    let actual = Data(out.text.utf8)
    if actual == golden {
        passed += 1
        print("ok   \(name)")
        continue
    }
    failures += 1
    let a = out.text.components(separatedBy: "\n")
    let g = String(decoding: golden, as: UTF8.self).components(separatedBy: "\n")
    let n = zip(a, g).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.count, g.count)
    print("FAIL \(name): first difference at line \(n + 1)")
    print("  golden: \(n < g.count ? g[n] : "<end of file>")")
    print("  swift:  \(n < a.count ? a[n] : "<end of file>")")
    try? FileManager.default.createDirectory(at: actualDir, withIntermediateDirectories: true)
    try? actual.write(to: actualDir.appendingPathComponent(name))
}

let total = scenarios.jobs.count
print("\(passed)/\(total) golden files match; \(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
