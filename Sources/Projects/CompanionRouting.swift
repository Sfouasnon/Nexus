import Foundation

// CompanionRouting (Diego's tool) project loading, Phase 1 (Nexus Space board #21).
//
// Nexus LINKS to CompanionRouting's project files (<name>.project.json in
// ~/CompanionRouting Projects) and keeps no copy. CompanionRouting lists them for us
// (GET /api/projects), so the folder can move.
//
// Two ways to load a project:
// - "Open in CompanionRouting" (the default): open http://<cr>/?open=<path> in the browser;
//   the tech checks the Layout page there and presses Send everything.
// - "Load as is": POST /api/nexus/load; CompanionRouting opens the project and does Send
//   everything with no review, saving a Companion backup first. Refused while the show is
//   live, here and by CompanionRouting (409).
//
// - "Push to surfaces": POST /api/deck/push-build {path}; ShowConsole (CompanionRouting's
//   new name) puts the project on its own Stream Decks and iPads, without Companion. Shown
//   only when GET /api/deck says available. Refused here while live: ShowConsole doesn't
//   refuse it, and the surfaces drop out briefly (board #21 msg 136, Stephen yes 2026-12-22).
//
// Contract: CompanionRouting main 953a7a7 (PR #206), board #21 msg 124; samples in
// Nexus-Space showfile/samples/companionrouting/.
//
// Phase 1 renames no hardware: nothing here talks to a router, ATEM or HyperDeck.
//
// This file has no AppKit/SwiftUI so the tests can compile it on its own.

/// One project as CompanionRouting lists it.
struct CRProject: Equatable, Identifiable, Sendable {
    var name: String
    /// The .project.json path on the Mac running CompanionRouting. This is what Nexus links to.
    var path: String
    var modified: String?
    /// `readable: false` in CR's list: the file can't be opened.
    var readable = true
    /// Recorded steps since the starting config (each one an undo step).
    var steps: Int?
    /// The id of the build already open in CompanionRouting, if any.
    var openAs: String?
    var id: String { path }

    /// Reads GET /api/projects: `{projects: [{path, file, name, named, readable, steps,
    /// updatedAt (ms), bytes, openAs}], dir}`. Also takes a bare array, a bare path string per
    /// entry, and `file`/`title` when `path`/`name` are missing.
    static func parseList(_ data: Data) throws -> [CRProject] {
        let object = try JSONSerialization.jsonObject(with: data)
        let entries: [Any]
        if let array = object as? [Any] {
            entries = array
        } else if let dict = object as? [String: Any],
                  let array = (dict["projects"] ?? dict["items"] ?? dict["data"]) as? [Any] {
            entries = array
        } else {
            throw CRError.badResponse("GET /api/projects: expected a list of projects")
        }
        var out: [CRProject] = []
        for entry in entries {
            if let path = entry as? String, !path.isEmpty {
                out.append(CRProject(name: displayName(path: path), path: path))
                continue
            }
            guard let dict = entry as? [String: Any] else { continue }
            let path = ["path", "filePath", "fullPath", "file", "filename"]
                .lazy.compactMap { dict[$0] as? String }.first { !$0.isEmpty }
            guard let path else { continue }
            let name = ["name", "title"].lazy.compactMap { dict[$0] as? String }.first { !$0.isEmpty }
                ?? displayName(path: path)
            var modified: String?
            for key in ["modified", "modifiedAt", "updatedAt", "savedAt", "mtime"] {
                if let s = dict[key] as? String { modified = s; break }
                if let n = dict[key] as? Double {
                    // Seconds or milliseconds since 1970.
                    let seconds = n > 1e11 ? n / 1000 : n
                    let f = DateFormatter()
                    f.locale = Locale(identifier: "en_US_POSIX")
                    f.dateFormat = "yyyy-MM-dd HH:mm"
                    modified = f.string(from: Date(timeIntervalSince1970: seconds))
                    break
                }
            }
            var project = CRProject(name: name, path: path, modified: modified)
            project.readable = dict["readable"] as? Bool ?? true
            project.steps = dict["steps"] as? Int
            project.openAs = dict["openAs"] as? String
            out.append(project)
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func displayName(path: String) -> String {
        var name = (path as NSString).lastPathComponent
        for suffix in [".project.json", ".json"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        return name
    }
}

/// What a project will put on Companion, as CompanionRouting renders it: the pages of
/// buttons, for checking before Load as is. From GET /api/nexus/preview?path=<path>
/// (CompanionRouting PR #210, board #21 msg 129):
///
///     {name, hardware: ["VideoHub 40x40", "ATEM 1"], groups: [{name, color}],
///      pages: [{number, name, rows, columns,
///               buttons: [{row, column, text, color, textColor}]}]}
///
/// Rows and columns are 0-based; colors are "#RRGGBB"; text lines are joined by "\n".
/// A bad or missing path answers 400; a CompanionRouting without the call answers 404.
struct CRPreview: Equatable, Sendable {
    struct Button: Equatable, Sendable {
        var row: Int
        var column: Int
        var text: String
        var color: String?
        var textColor: String?
    }
    struct Page: Equatable, Sendable {
        var number: Int
        var name: String
        var rows: Int
        var columns: Int
        var buttons: [Button]
    }
    struct Group: Equatable, Sendable {
        var name: String
        var color: String?
    }
    var name: String
    var hardware: [String] = []
    var groups: [Group] = []
    var pages: [Page] = []

    static func parse(_ data: Data) throws -> CRPreview {
        guard let d = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CRError.badResponse("preview: expected an object")
        }
        func int(_ v: Any?) -> Int? { (v as? Int) ?? (v as? Double).map { Int($0) } ?? (v as? String).flatMap { Int($0) } }
        func str(_ o: [String: Any], _ keys: String...) -> String? {
            keys.lazy.compactMap { o[$0] as? String }.first
        }
        var out = CRPreview(name: str(d, "name", "title") ?? "")
        out.hardware = (d["hardware"] as? [Any] ?? []).compactMap { ($0 as? String) ?? (($0 as? [String: Any]).flatMap { str($0, "label", "name") }) }
        out.groups = (d["groups"] as? [[String: Any]] ?? []).map { Group(name: str($0, "name", "label") ?? "", color: str($0, "color", "bg")) }
        for (i, p) in (d["pages"] as? [[String: Any]] ?? []).enumerated() {
            let buttons = (p["buttons"] as? [[String: Any]] ?? []).compactMap { b -> Button? in
                guard let r = int(b["row"]), let c = int(b["column"] ?? b["col"]) else { return nil }
                return Button(row: r, column: c, text: str(b, "text", "label") ?? "",
                              color: str(b, "color", "bg", "bgcolor"), textColor: str(b, "textColor", "fg", "color_text"))
            }
            let rows = int(p["rows"]) ?? max(4, (buttons.map(\.row).max() ?? 0) + 1)
            let cols = int(p["columns"] ?? p["cols"]) ?? max(8, (buttons.map(\.column).max() ?? 0) + 1)
            out.pages.append(Page(number: int(p["number"] ?? p["page"]) ?? i + 1, name: str(p, "name", "title") ?? "",
                                  rows: rows, columns: cols, buttons: buttons))
        }
        return out
    }
}

/// What is on ShowConsole's own Stream Decks and iPads, from GET /api/deck:
/// `{available, running, build: {name, file}}`.
struct CRDeckStatus: Equatable, Sendable {
    var available: Bool
    var running: Bool
    var buildName: String?
    var buildFile: String?

    static func parse(_ data: Data) throws -> CRDeckStatus {
        guard let d = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CRError.badResponse("GET /api/deck: expected an object")
        }
        let build = d["build"] as? [String: Any]
        let file = build?["file"] as? String
        let name = (build?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? file.map { CRProject.displayName(path: $0) }
        return CRDeckStatus(available: d["available"] as? Bool ?? false,
                            running: d["running"] as? Bool ?? false,
                            buildName: name, buildFile: file)
    }
}

enum CRError: Error, Equatable, CustomStringConvertible {
    case unreachable(String)
    case showLive
    case refused(Int, String)
    /// 409 with a step other than "live": the build's recorded steps no longer replay on this rig.
    case doesNotReplay(String)
    /// 502: Companion said no or didn't answer. `step` is connect, version, backup, upload,
    /// import or decks; up to and including backup, nothing was sent.
    case companion(step: String, message: String)
    case badResponse(String)
    /// Push to surfaces refused by ShowConsole; its own words, meant for the tech.
    case pushRefused(Int, String)

    var description: String {
        switch self {
        case .unreachable(let why): "CompanionRouting isn't answering (\(why)). Is it running?"
        case .showLive: "Show Is Live is on, so nothing was sent to Companion. Turn it off first."
        case .refused(let status, let body): "CompanionRouting refused (HTTP \(status))\(body.isEmpty ? "" : ": \(body)")"
        case .doesNotReplay(let why): "This project's recorded steps no longer replay on this rig: \(why). Open it in CompanionRouting to fix it."
        case .companion(let step, let message):
            ["connect", "version", "backup"].contains(step)
                ? "Companion didn't take it at the \(step) step, and nothing was sent: \(message)"
                : "Companion stopped at the \(step) step, part way through: \(message). Use Put back what was there in CompanionRouting to undo."
        case .badResponse(let why): why
        case .pushRefused(let status, let why): why.isEmpty ? "ShowConsole refused the push (HTTP \(status))." : why
        }
    }
}

/// Where CompanionRouting and Companion are. Both run on the stage Mac with Nexus (#10),
/// so the defaults are loopback; `nexus.companionRouting.url` and `nexus.companion.address`
/// override them.
struct CREndpoints: Equatable, Sendable {
    var base: URL
    /// Companion's address as CompanionRouting needs it, host:port. CR keeps this per
    /// computer, not per project, so Nexus passes it with each load.
    var companion: String

    static let defaultBase = URL(string: "http://127.0.0.1:8080")!
    static let defaultCompanion = "127.0.0.1:8000"

    static func from(_ defaults: UserDefaults) -> CREndpoints {
        var base = defaultBase
        if let s = defaults.string(forKey: "nexus.companionRouting.url")?.trimmingCharacters(in: .whitespaces),
           !s.isEmpty, let url = URL(string: s.contains("://") ? s : "http://\(s)"), url.host != nil {
            base = url
        }
        let c = defaults.string(forKey: "nexus.companion.address")?.trimmingCharacters(in: .whitespaces) ?? ""
        let bare = hostPort(c)
        return CREndpoints(base: base, companion: bare.isEmpty ? defaultCompanion : bare)
    }

    /// An address as host:port, whether typed with a scheme or path or not:
    /// "http://172.20.114.36:8000/" -> "172.20.114.36:8000".
    static func hostPort(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if let r = t.range(of: "://") { t = String(t[r.upperBound...]) }
        if let slash = t.firstIndex(of: "/") { t = String(t[..<slash]) }
        return t
    }

    var projectsURL: URL { base.appendingPathComponent("api/projects") }

    /// "Open in CompanionRouting": CR opens the project on its Layout page.
    func openInBrowserURL(path: String) -> URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = "/"
        c.queryItems = [URLQueryItem(name: "open", value: path)]
        // URLComponents leaves "+" alone in a query; a server reading form encoding would see a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    var companionHost: String { String(companion.split(separator: ":").first ?? "127.0.0.1") }
    var companionPort: Int {
        companion.split(separator: ":").dropFirst().first.flatMap { Int($0) } ?? 8000
    }
}

/// HTTP to CompanionRouting. The transport is injectable for tests.
struct CRClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (status: Int, body: Data)

    var endpoints: CREndpoints
    var transport: Transport

    init(endpoints: CREndpoints, transport: @escaping Transport = CRClient.urlSession) {
        self.endpoints = endpoints
        self.transport = transport
    }

    static let urlSession: Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    func listProjects() async throws -> [CRProject] {
        var request = URLRequest(url: endpoints.projectsURL, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (status, body) = try await send(request)
        guard (200..<300).contains(status) else { throw CRError.refused(status, Self.text(body)) }
        return try CRProject.parseList(body)
    }

    /// The project's pages as CompanionRouting would send them. Sends nothing to Companion.
    /// Throws `.refused(404, …)` when this CompanionRouting has no preview call.
    func preview(path: String) async throws -> CRPreview {
        var c = URLComponents(url: endpoints.base.appendingPathComponent("api/nexus/preview"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "path", value: path)]
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: c.url!, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (status, body) = try await send(request)
        guard (200..<300).contains(status) else { throw CRError.refused(status, Self.text(body)) }
        return try CRPreview.parse(body)
    }

    /// What CompanionRouting answers when a load went in (200).
    struct LoadResult: Equatable, Sendable {
        var name: String
        var companionVersion: String?
        /// The file name of Companion's setup saved before the load.
        var backup: String?
        var firstPage: Int?
        /// The build's Layout address on CR's Mac, e.g. /#/build/<id>/layout.
        var open: String?
    }

    /// "Load as is": POST /api/nexus/load {path, host, port}. CompanionRouting opens the
    /// project and does Send everything to Companion, saving a backup of Companion first.
    ///
    /// `isLive` is asked first, so nothing is sent while Show Is Live is on here; CR
    /// checks again and answers 409 while live.
    func loadAsIs(path: String, isLive: @Sendable () async -> Bool) async throws -> LoadResult {
        guard await !isLive() else { throw CRError.showLive }
        // A full rebuild of Companion can take a while.
        let reply = try await post("api/nexus/load",
                                   ["path": path,
                                    "host": endpoints.companionHost,
                                    "port": endpoints.companionPort],
                                   timeout: 180)
        let dict = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] ?? [:]
        guard dict["ok"] as? Bool == true else {
            throw CRError.badResponse("CompanionRouting answered 200 without ok: \(Self.text(reply))")
        }
        return LoadResult(name: dict["name"] as? String ?? CRProject.displayName(path: path),
                          companionVersion: dict["version"] as? String,
                          backup: dict["backup"] as? String,
                          firstPage: dict["page"] as? Int,
                          open: dict["open"] as? String)
    }

    /// What is on ShowConsole's surfaces. nil when this ShowConsole has no /api/deck (404),
    /// so the button stays hidden on older builds.
    func deckStatus() async throws -> CRDeckStatus? {
        var request = URLRequest(url: endpoints.base.appendingPathComponent("api/deck"), timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (status, body) = try await send(request)
        if status == 404 { return nil }
        guard (200..<300).contains(status) else { throw CRError.refused(status, Self.text(body)) }
        return try CRDeckStatus.parse(body)
    }

    /// What ShowConsole answers when a push went in (200).
    struct PushResult: Equatable, Sendable {
        /// false: nothing had changed since that project's last push.
        var pushed: Bool
        var name: String
        var running: Bool?
    }

    /// "Push to surfaces": POST /api/deck/push-build {path}. ShowConsole replaces the project
    /// on its Stream Decks and iPads. Companion isn't touched. `isLive` is asked first;
    /// ShowConsole itself doesn't refuse while live, so this check is the only one.
    func pushToSurfaces(path: String, isLive: @Sendable () async -> Bool) async throws -> PushResult {
        guard await !isLive() else { throw CRError.showLive }
        var request = URLRequest(url: endpoints.base.appendingPathComponent("api/deck/push-build"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["path": path], options: [.sortedKeys])
        let (status, reply) = try await send(request)
        guard (200..<300).contains(status) else { throw CRError.pushRefused(status, Self.text(reply)) }
        let dict = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] ?? [:]
        let build = dict["build"] as? [String: Any]
        return PushResult(pushed: dict["pushed"] as? Bool ?? true,
                          name: (build?["name"] as? String) ?? CRProject.displayName(path: path),
                          running: dict["running"] as? Bool)
    }

    private func post(_ path: String, _ body: [String: Any], timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: endpoints.base.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let (status, reply) = try await send(request)
        let dict = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] ?? [:]
        let step = dict["step"] as? String ?? ""
        if status == 409 {
            if step == "live" || dict["live"] as? Bool == true || step.isEmpty { throw CRError.showLive }
            throw CRError.doesNotReplay(Self.text(reply))
        }
        if status == 502 { throw CRError.companion(step: step.isEmpty ? "?" : step, message: Self.text(reply)) }
        guard (200..<300).contains(status) else { throw CRError.refused(status, Self.text(reply)) }
        return reply
    }

    private func send(_ request: URLRequest) async throws -> (Int, Data) {
        do {
            let r = try await transport(request)
            return (r.status, r.body)
        } catch let error as CRError {
            throw error
        } catch {
            throw CRError.unreachable((error as NSError).localizedDescription)
        }
    }

    /// A short human-readable form of a reply: its `error`/`message` field, else the text.
    static func text(_ data: Data) -> String {
        if let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for key in ["error", "message"] { if let s = dict[key] as? String { return s } }
        }
        let s = String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }
}

/// Which CompanionRouting project each Nexus show uses. A show is the Stream Deck v2
/// project (Topology/projects/<id>.yaml) when one is open, else "default".
/// Stored as a small JSON file: show -> link. Holds the path only, never a copy.
struct CRLinkStore {
    struct Link: Codable, Equatable {
        var path: String
        var name: String
        var linkedAt: String
    }

    let url: URL

    func all() -> [String: Link] {
        guard let data = try? Data(contentsOf: url),
              let links = try? JSONDecoder().decode([String: Link].self, from: data) else { return [:] }
        return links
    }

    func link(for show: String) -> Link? { all()[show] }

    func setLink(_ link: Link?, for show: String) throws {
        var links = all()
        links[show] = link
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(links).write(to: url, options: .atomic)
    }
}
