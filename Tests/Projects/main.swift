import Foundation

// CompanionRouting project loading tests. Run with Tools/test-projects.sh (through Quad).
// With CR_MOCK_URL set (the script starts Tools/mock-companionrouting.py), the last part
// runs the real URLSession client against the stand-in. Never against a real Companion.

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what) (line \(line))") }
}
func json(_ s: String) -> Data { Data(s.utf8) }

// MARK: Project list shapes

// CR's own answer (Nexus-Space showfile/samples/companionrouting/api-projects.json).
var list = try CRProject.parseList(json("""
{"projects":[{"path":"/Users/tech/CompanionRouting Projects/12-camera-array.project.json","file":"12-camera-array.project.json",
 "name":"12 Camera Array","named":true,"readable":true,"steps":1,"updatedAt":1797030814012,"bytes":3624,
 "openAs":"3835c305-89b9-4baf-b7da-9e874ced7277"},
 {"path":"/Users/tech/CompanionRouting Projects/azores.project.json","file":"azores.project.json","name":"Azores Demo",
 "named":true,"readable":false,"steps":4,"updatedAt":1797030000000,"bytes":10,"openAs":null}],
 "dir":"/Users/tech/CompanionRouting Projects"}
"""))
check(list.map(\.name) == ["12 Camera Array", "Azores Demo"], "CR sample list, sorted")
check(list[0].path == "/Users/tech/CompanionRouting Projects/12-camera-array.project.json", "full path kept, not file")
check(list[0].steps == 1 && list[0].openAs == "3835c305-89b9-4baf-b7da-9e874ced7277" && list[0].readable, "steps, openAs, readable")
check(list[0].modified?.hasPrefix("2026-12-") == true, "updatedAt ms read as a date: \(list[0].modified ?? "nil")")
check(!list[1].readable && list[1].openAs == nil, "readable false, openAs null")

list = try CRProject.parseList(json("""
["/p/B.project.json", "/p/a.project.json", {"title":"T","file":"/p/t.project.json"}]
"""))
check(list.map(\.name) == ["a", "B", "T"], "bare array of paths and objects")

list = try CRProject.parseList(json(#"[{"name":"no path"}]"#))
check(list.isEmpty, "entry with no path skipped")
check((try? CRProject.parseList(json(#"{"error":"x"}"#))) == nil, "non-list object rejected")

// MARK: Endpoints

let suite = "nexus.projects.tests.\(getpid())"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
var ep = CREndpoints.from(defaults)
check(ep.base.absoluteString == "http://127.0.0.1:8080" && ep.companion == "127.0.0.1:8000", "loopback defaults")
let open = ep.openInBrowserURL(path: "/Users/x/CompanionRouting Projects/A+B & C.project.json").absoluteString
check(open == "http://127.0.0.1:8080/?open=/Users/x/CompanionRouting%20Projects/A%2BB%20%26%20C.project.json", "?open= encodes space, + and &: \(open)")
defaults.set("10.0.0.5:8080", forKey: "nexus.companionRouting.url")
defaults.set("10.0.0.5:8001", forKey: "nexus.companion.address")
ep = CREndpoints.from(defaults)
check(ep.base.absoluteString == "http://10.0.0.5:8080" && ep.companionHost == "10.0.0.5" && ep.companionPort == 8001, "overrides, scheme added")
defaults.set("http://172.20.114.36:8000/", forKey: "nexus.companion.address")
ep = CREndpoints.from(defaults)
check(ep.companion == "172.20.114.36:8000" && ep.companionHost == "172.20.114.36" && ep.companionPort == 8000,
      "Companion address typed with http:// and a slash: \(ep.companion)")

// MARK: Load as is (fake transport)

final class Recorder: @unchecked Sendable {
    var requests: [(method: String, path: String, body: [String: Any])] = []
    var answers: [String: (Int, String)] = [:]
    let lock = NSLock()
}
func fake(_ r: Recorder) -> CRClient.Transport {
    { request in
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let path = request.url!.path
        let (status, text): (Int, String) = r.lock.withLock {
            r.requests.append((request.httpMethod ?? "GET", path, body))
            return r.answers[path] ?? (200, #"{"ok":true}"#)
        }
        return (status, Data(text.utf8))
    }
}
let loop = CREndpoints(base: CREndpoints.defaultBase, companion: "127.0.0.1:8000")

let okReply = """
{"ok":true,"version":"5.1.3","page":3,"backup":"2026-12-11 151335 before sending 12 Camera Array.companionconfig",
 "decks":{"page":3,"moved":["Deck A"],"failed":[]},"ipads":{"set":[],"failed":[],"unlimited":[]},
 "configId":"3835c305","name":"12 Camera Array","path":"/p/A.project.json","open":"/#/build/3835c305/layout"}
"""
var rec = Recorder()
rec.answers["/api/nexus/load"] = (200, okReply)
let result = try await CRClient(endpoints: loop, transport: fake(rec)).loadAsIs(path: "/p/A.project.json", isLive: { false })
check(rec.requests.map(\.path) == ["/api/nexus/load"] && rec.requests[0].method == "POST", "one POST /api/nexus/load")
check(rec.requests[0].body["path"] as? String == "/p/A.project.json", "body path")
check(rec.requests[0].body["host"] as? String == "127.0.0.1" && rec.requests[0].body["port"] as? Int == 8000, "body host + port (Companion)")
check(result.name == "12 Camera Array" && result.companionVersion == "5.1.3" && result.firstPage == 3, "200 read")
check(result.backup?.hasSuffix(".companionconfig") == true && result.open == "/#/build/3835c305/layout", "backup and open kept")

func expectError(_ status: Int, _ body: String, _ what: String, _ test: (CRError?) -> Bool) async {
    let r = Recorder()
    r.answers["/api/nexus/load"] = (status, body)
    do {
        _ = try await CRClient(endpoints: loop, transport: fake(r)).loadAsIs(path: "/p/A.project.json", isLive: { false })
        check(false, "\(what): should throw")
    } catch { check(test(error as? CRError), "\(what): \(error)") }
}
await expectError(409, #"{"error":"The show is live in Nexus","live":true,"held":false,"step":"live"}"#, "409 live") { $0 == .showLive }
await expectError(409, #"{"error":"step 2 no longer matches","step":"replay","kind":"port"}"#, "409 replay") {
    $0 == .doesNotReplay("step 2 no longer matches") }
await expectError(502, #"{"error":"could not reach Companion at ws://127.0.0.1:8000/trpc","step":"connect"}"#, "502 connect") {
    guard case .companion(let step, _)? = $0 else { return false }
    return step == "connect" && $0!.description.contains("nothing was sent") }
await expectError(502, #"{"error":"import failed","step":"import"}"#, "502 import") {
    guard case .companion("import", _)? = $0 else { return false }
    return $0!.description.contains("Put back what was there") }
await expectError(400, #"{"error":"/x is not a build in the projects folder"}"#, "400") {
    $0 == .refused(400, "/x is not a build in the projects folder") }
await expectError(200, #"{"error":"odd"}"#, "200 without ok") { if case .badResponse? = $0 { true } else { false } }

rec = Recorder()
do {
    _ = try await CRClient(endpoints: loop, transport: fake(rec)).loadAsIs(path: "/p/A.project.json", isLive: { true })
    check(false, "live load must throw")
} catch { check(error as? CRError == .showLive && rec.requests.isEmpty, "live here: refused before any request") }

do {
    _ = try await CRClient(endpoints: loop, transport: { _ in throw URLError(.cannotConnectToHost) }).listProjects()
    check(false, "unreachable must throw")
} catch {
    if case .unreachable = error as? CRError { check(true, "connection refused reads as unreachable") }
    else { check(false, "unreachable: got \(error)") }
}

// MARK: Push to surfaces (fake transport)

rec = Recorder()
rec.answers["/api/deck/push-build"] = (200, #"{"pushed":true,"phase":"running","running":true,"build":{"name":"Azores Demo","file":"/p/A.project.json"}}"#)
let pushed = try await CRClient(endpoints: loop, transport: fake(rec)).pushToSurfaces(path: "/p/A.project.json", isLive: { false })
check(rec.requests.map(\.path) == ["/api/deck/push-build"] && rec.requests[0].method == "POST"
      && rec.requests[0].body.count == 1 && rec.requests[0].body["path"] as? String == "/p/A.project.json",
      "push: one POST /api/deck/push-build with only the path")
check(pushed == .init(pushed: true, name: "Azores Demo", running: true), "push: 200 read")
rec = Recorder()
rec.answers["/api/deck/push-build"] = (200, #"{"pushed":false,"running":true,"build":{"name":"Azores Demo"}}"#)
let same = try await CRClient(endpoints: loop, transport: fake(rec)).pushToSurfaces(path: "/p/A.project.json", isLive: { false })
check(!same.pushed, "push: pushed false kept (nothing changed)")
for (status, msg) in [(400, "That file isn't in the projects folder."), (404, "That project file is gone."),
                      (409, "The surfaces can't take a project right now."), (500, "The project file is damaged.")] {
    let r = Recorder()
    r.answers["/api/deck/push-build"] = (status, "{\"error\":\"\(msg)\"}")
    do {
        _ = try await CRClient(endpoints: loop, transport: fake(r)).pushToSurfaces(path: "/p/A.project.json", isLive: { false })
        check(false, "push \(status) must throw")
    } catch { check(error as? CRError == .pushRefused(status, msg) && "\(error)" == msg, "push \(status): ShowConsole's words shown as is") }
}
rec = Recorder()
do {
    _ = try await CRClient(endpoints: loop, transport: fake(rec)).pushToSurfaces(path: "/p/A.project.json", isLive: { true })
    check(false, "live push must throw")
} catch { check(error as? CRError == .showLive && rec.requests.isEmpty, "push while live: refused here before any request") }

rec = Recorder()
rec.answers["/api/deck"] = (200, #"{"available":true,"running":true,"build":{"name":"12 Camera Array","file":"/p/12.project.json"}}"#)
let deck = try await CRClient(endpoints: loop, transport: fake(rec)).deckStatus()
check(deck == .init(available: true, running: true, buildName: "12 Camera Array", buildFile: "/p/12.project.json"), "deck status read")
rec.answers["/api/deck"] = (200, #"{"available":true,"running":false,"build":{"file":"/p/Azores Demo.project.json"}}"#)
check(try await CRClient(endpoints: loop, transport: fake(rec)).deckStatus()?.buildName == "Azores Demo", "deck: name from file when missing")
rec.answers["/api/deck"] = (200, #"{"available":false,"running":false,"build":null}"#)
let off = try await CRClient(endpoints: loop, transport: fake(rec)).deckStatus()
check(off?.available == false && off?.buildName == nil, "deck: unavailable, nothing on the surfaces")
rec.answers["/api/deck"] = (404, #"{"error":"not found"}"#)
check(try await CRClient(endpoints: loop, transport: fake(rec)).deckStatus() == nil, "deck: 404 (older ShowConsole) is nil, button hidden")

// MARK: Preview parsing

let pv = try CRPreview.parse(Data(##"{"name":"X","hardware":[{"label":"ATEM 1"},"VideoHub 40x40"],"pages":[{"page":"2","buttons":[{"row":0,"col":9,"label":"Go","bg":"#ff0000"}]}]}"##.utf8))
check(pv.hardware == ["ATEM 1", "VideoHub 40x40"] && pv.pages[0].number == 2 && pv.pages[0].columns == 10
      && pv.pages[0].buttons[0].text == "Go" && pv.pages[0].buttons[0].color == "#ff0000", "preview takes alternate keys")

// MARK: Links

let linkURL = FileManager.default.temporaryDirectory.appendingPathComponent("cr-links-\(getpid()).json")
defer { try? FileManager.default.removeItem(at: linkURL) }
let store = CRLinkStore(url: linkURL)
check(store.link(for: "hercules") == nil, "no link yet")
try store.setLink(.init(path: "/p/A.project.json", name: "A", linkedAt: "t"), for: "hercules")
try store.setLink(.init(path: "/p/B.project.json", name: "B", linkedAt: "t"), for: "default")
check(store.link(for: "hercules")?.path == "/p/A.project.json" && store.link(for: "default")?.name == "B", "one link per show")
try store.setLink(nil, for: "hercules")
check(store.link(for: "hercules") == nil && store.all().count == 1, "unlink")

// MARK: Against the stand-in CompanionRouting

if let mock = ProcessInfo.processInfo.environment["CR_MOCK_URL"], let base = URL(string: mock) {
    let client = CRClient(endpoints: CREndpoints(base: base, companion: "127.0.0.1:8000"))
    let projects = try await client.listProjects()
    check(projects.map(\.name) == ["12 Camera Array", "Azores Demo", "broken"], "mock lists three projects")
    check(projects.first { $0.name == "broken" }?.readable == false, "mock unreadable row")
    let sent = try await client.loadAsIs(path: projects[1].path, isLive: { false })
    check(sent.name == "Azores Demo" && sent.backup != nil, "mock load as is: \(sent)")
    do {
        _ = try await client.preview(path: "/elsewhere.project.json")
        check(false, "mock preview outside folder must refuse")
    } catch { if case .refused(400, _)? = error as? CRError { check(true, "mock preview 400 outside folder") } else { check(false, "preview 400: \(error)") } }
    let preview = try await client.preview(path: projects[0].path)
    check(preview.name == "12 Camera Array" && preview.pages.count == 3 && preview.pages[0].columns == 8
          && preview.pages[0].buttons.contains { $0.text == "A\nCams" && $0.color == "#F85353" }, "mock preview: \(preview.pages.first?.buttons.count ?? 0) buttons")
    func post(_ path: String, _ body: String) async throws {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = "POST"
        r.httpBody = Data(body.utf8)
        _ = try await URLSession.shared.data(for: r)
    }
    // URLSession sends no Origin; CR refuses requests that carry one (403).
    var browser = URLRequest(url: base.appendingPathComponent("api/nexus/load"))
    browser.httpMethod = "POST"
    browser.setValue("http://evil.example", forHTTPHeaderField: "Origin")
    browser.httpBody = Data(#"{"path":"x"}"#.utf8)
    let (_, r403) = try await URLSession.shared.data(for: browser)
    check((r403 as? HTTPURLResponse)?.statusCode == 403, "mock refuses a browser Origin")
    do {
        _ = try await client.loadAsIs(path: "/elsewhere.project.json", isLive: { false })
        check(false, "mock outside folder must refuse")
    } catch { if case .refused(400, _)? = error as? CRError { check(true, "mock 400 outside folder") } else { check(false, "400: \(error)") } }
    try await post("mock/fail", #"{"step":"connect"}"#)
    do {
        _ = try await client.loadAsIs(path: projects[0].path, isLive: { false })
        check(false, "mock 502 must throw")
    } catch { if case .companion("connect", _)? = error as? CRError { check(true, "mock 502 connect") } else { check(false, "502: \(error)") } }
    try await post("mock/fail", #"{"step":null}"#)
    try await post("mock/live", #"{"live":true}"#)
    do {
        _ = try await client.loadAsIs(path: projects[0].path, isLive: { false })
        check(false, "mock live must refuse")
    } catch { check(error as? CRError == .showLive, "mock answers 409 while live") }
    // Push to surfaces: the stand-in doesn't refuse while live, like ShowConsole; Nexus does.
    do {
        _ = try await client.pushToSurfaces(path: projects[0].path, isLive: { true })
        check(false, "push while live must refuse")
    } catch { check(error as? CRError == .showLive, "push refused by Nexus while live") }
    try await post("mock/live", #"{"live":false}"#)
    let before = try await client.deckStatus()
    check(before?.available == true && before?.buildName == nil, "mock deck: available, empty")
    let p1 = try await client.pushToSurfaces(path: projects[0].path, isLive: { false })
    check(p1.pushed && p1.name == "12 Camera Array", "mock push: \(p1)")
    check(try await client.deckStatus()?.buildName == "12 Camera Array", "mock deck shows the pushed project")
    check(try await client.pushToSurfaces(path: projects[0].path, isLive: { false }).pushed == false, "mock push again: nothing changed")
    do {
        _ = try await client.pushToSurfaces(path: "/elsewhere.project.json", isLive: { false })
        check(false, "mock push outside folder must refuse")
    } catch { if case .pushRefused(400, let why)? = error as? CRError { check(!why.isEmpty, "mock push 400: \(why)") } else { check(false, "push 400: \(error)") } }
    do {
        _ = try await client.pushToSurfaces(path: projects[2].path, isLive: { false })
        check(false, "mock push broken file must refuse")
    } catch { if case .pushRefused(500, _)? = error as? CRError { check(true, "mock push 500 damaged file") } else { check(false, "push 500: \(error)") } }
    let (page, _) = try await URLSession.shared.data(from: client.endpoints.openInBrowserURL(path: projects[0].path))
    check(String(decoding: page, as: UTF8.self).contains("12 Camera Array"), "mock ?open= finds the project")
} else {
    print("skip stand-in checks (CR_MOCK_URL not set)")
}

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
