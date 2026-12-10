import Foundation

// Diagnostics tests: NexusLog formatting, rotation, export, and ConnectionTracker events.
// Run with Tools/test-diagnostics.sh (through Quad).

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what) (line \(line))") }
}

let t0 = Date(timeIntervalSince1970: 1_800_000_000)

// Duration text
check(NexusLog.duration(4.24) == "4.2 s", "duration under a minute")
check(NexusLog.duration(187) == "3m 07s", "duration in minutes")
check(NexusLog.duration(3723) == "1h 02m 03s", "duration in hours")

// One record per line, device tag
let line = NexusLog.format(date: t0, level: .warn, device: "Videohub 1", message: "a\nb")
check(line.hasSuffix("  WARN   [Videohub 1] a | b\n"), "format flattens newlines and tags device: \(line)")
check(line.filter { $0 == "\n" }.count == 1, "format is one line")

// Tracker: connect, drop, reconnect, give up
var tracker = ConnectionTracker()
check(tracker.update("vh", state: .offline, address: "10.0.0.5", at: t0) == nil, "first offline is silent")
check(tracker.update("vh", state: .offline, address: "10.0.0.5", at: t0) == nil, "no change is silent")
check(tracker.update("vh", state: .connecting, address: "10.0.0.5", at: t0)?.message == "Connecting to 10.0.0.5", "connecting")
check(tracker.update("vh", state: .connected, address: "10.0.0.5", at: t0 + 1)?.message == "Connected to 10.0.0.5", "first connect")
let drop = tracker.update("vh", state: .connecting, address: "10.0.0.5", at: t0 + 3601)
check(drop?.level == .warn, "drop is a warning")
check(drop?.message == "Connection lost to 10.0.0.5 after 1h 00m 00s up; reconnecting (drop #1 this session)", "drop text: \(drop?.message ?? "nil")")
_ = tracker.update("vh", state: .offline, address: "10.0.0.5", at: t0 + 3605)
_ = tracker.update("vh", state: .connecting, address: "10.0.0.5", at: t0 + 3610)
let back = tracker.update("vh", state: .connected, address: "10.0.0.5", at: t0 + 3613.5)
check(back?.message == "Reconnected to 10.0.0.5 after 12.5 s down", "reconnect measures whole outage: \(back?.message ?? "nil")")
check(tracker.drops("vh") == 1, "one drop counted")
_ = tracker.update("vh", state: .offline, address: "10.0.0.5", at: t0 + 4000)
check(tracker.drops("vh") == 2, "second drop counted")
let failed = tracker.update("hd", state: .connecting, address: "10.0.0.9", at: t0)
check(failed?.message == "Connecting to 10.0.0.9", "deck connecting")
check(tracker.update("hd", state: .offline, address: "10.0.0.9", at: t0 + 5)?.message == "Could not connect to 10.0.0.9; offline", "never-connected failure")
check(tracker.update("demo", state: .demo, address: "", at: t0)?.message == "Demo mode", "demo")
tracker.forget("vh")
check(tracker.drops("vh") == 0, "forget clears drops")

// File: write, rotate, export
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-log-test-\(UUID().uuidString)")
let log = NexusLog(directory: dir, maxBytes: 400, keep: 2, clock: { t0 })
for i in 0..<30 { log.info("line \(i)", device: "ATEM 1") }
log.flush()
let names = log.files.map(\.lastPathComponent)
check(names == ["nexus.2.log", "nexus.1.log", "nexus.log"], "rotation keeps 2 old files, oldest first: \(names)")
let sizes = log.files.map { (try? Data(contentsOf: $0).count) ?? 0 }
check(sizes.allSatisfy { $0 <= 400 }, "no file over maxBytes: \(sizes)")
let out = dir.appendingPathComponent("export.txt")
let bytes = try! log.export(to: out, header: "HEADER", extras: [("route-log", "{\"a\":1}")])
let text = try! String(contentsOf: out, encoding: .utf8)
check(bytes > 0 && text.hasPrefix("HEADER\n"), "export starts with header")
check(text.contains("line 29"), "export has the newest line")
check(!text.contains("line 0\n"), "export dropped lines rotated past keep")
let order = ["===== nexus.2.log", "===== nexus.1.log", "===== nexus.log", "===== route-log"].compactMap { text.range(of: $0)?.lowerBound }
check(order.count == 4 && order == order.sorted(), "export sections in order")

// A fresh logger appends to an existing file rather than truncating it.
let again = NexusLog(directory: dir, maxBytes: 100_000, keep: 2, clock: { t0 })
again.info("after relaunch")
again.flush()
let current = try! String(contentsOf: again.currentFile, encoding: .utf8)
check(current.contains("line 29") && current.contains("after relaunch"), "relaunch appends")

try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
