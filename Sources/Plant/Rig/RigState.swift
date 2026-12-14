import Foundation
import Observation
import SwiftUI

/// The Rig State window: reads the live rig, compares it with what a reset to the chosen
/// project would set (drift), saves snapshots, and captures the rig's house default.
///
/// Nothing here sends anything to a device. "Read Rig" only looks at state the hardware
/// tabs already hold; capture writes files.
@MainActor @Observable
final class RigStateModel {
    private(set) var projects: [String] = []
    var project: String {
        didSet { UserDefaults.standard.set(project, forKey: "nexus.rig.project") }
    }
    private(set) var rig: String?
    private(set) var reading: RigReader.Reading?
    /// The topology the last reading was taken through (open tabs only when no project).
    private(set) var topology: Topology?
    /// Cables someone ticked as traced, by `RigMap.Cable.id`, kept per rig.
    private(set) var traced: Set<String> = []
    private(set) var drift: [String] = []
    private(set) var issues: [String] = []
    /// The tab the sheet shows; remembered (`-nexus.rig.tab Cables` on the command line picks one).
    var tab: RigTab = RigTab(rawValue: UserDefaults.standard.string(forKey: "nexus.rig.tab") ?? "") ?? .devices {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: "nexus.rig.tab") }
    }
    /// Last outcome to show under the buttons: an error, or where a file went.
    private(set) var message: String?

    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored let topologyDir: URL
    @ObservationIgnored private let appVersion: String

    init(workspace: Workspace, topologyDir: URL? = nil) {
        self.workspace = workspace
        self.topologyDir = topologyDir ?? SurfaceController.topologyDir()
        appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        project = UserDefaults.standard.string(forKey: "nexus.rig.project") ?? ""
        let seeded = Self.seedTopology(into: jsonDir)
        if seeded > 0 { NexusLog.shared.info("Rig State: seeded \(seeded) Topology files into \(jsonDir.path)") }
        refreshProjects()
    }

    var jsonDir: URL { topologyDir.appendingPathComponent("json", isDirectory: true) }

    /// Copies the Topology json bundled in the app (library, workstations, rigs, projects)
    /// into `jsonDir`, file by file, skipping any file already there. A Mac with no Topology
    /// folder (a new workstation) then has the library and the house projects. Returns how
    /// many files it copied.
    @discardableResult
    static func seedTopology(into jsonDir: URL, from bundled: URL? = Bundle.main.resourceURL?
        .appendingPathComponent("Topology/json", isDirectory: true)) -> Int {
        guard let bundled else { return 0 }
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: bundled, includingPropertiesForKeys: [.isDirectoryKey]) else { return 0 }
        var copied = 0
        for case let src as URL in walker {
            guard (try? src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { continue }
            let rel = String(src.standardizedFileURL.path.dropFirst(bundled.standardizedFileURL.path.count + 1))
            let dst = jsonDir.appendingPathComponent(rel)
            guard !fm.fileExists(atPath: dst.path) else { continue }
            do {
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: src, to: dst)
                copied += 1
            } catch {
                NexusLog.shared.info("Rig State: couldn't seed \(rel): \(error.localizedDescription)")
            }
        }
        return copied
    }

    /// A rig or project name as a file name: lower case, letters, digits and dashes.
    static func slug(_ s: String) -> String {
        let lowered = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(lowered).split(separator: "-").joined(separator: "-")
    }

    /// With no project: writes a new rig named `name` from the open tabs (rigs/<name>.yaml
    /// and its json mirror), a project that stands on it (projects/<name>), then reads the
    /// rig through that project and captures the reading as the new rig's default.
    func captureNewRig(named raw: String) {
        let name = Self.slug(raw)
        guard !name.isEmpty else { message = "Give the rig a name."; return }
        let fm = FileManager.default
        let rigJSON = jsonDir.appendingPathComponent("rigs/\(name).json")
        let projJSON = jsonDir.appendingPathComponent("projects/\(name).json")
        guard !fm.fileExists(atPath: rigJSON.path), !fm.fileExists(atPath: projJSON.path) else {
            message = "A rig or project called \(name) already exists. Pick it in the list, or choose another name."
            return
        }
        let devices = RigReader.rigDevices(workspace)
        guard !devices.isEmpty else { message = "No hardware tabs are open, so there is no rig to capture."; return }

        var rigDoc = OrderedMap<JSONValue>()
        rigDoc["rig"] = .string(name)
        rigDoc["label"] = .string(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        rigDoc["devices"] = .object(devices)
        var projDoc = OrderedMap<JSONValue>()
        projDoc["project"] = .string(name)
        projDoc["label"] = .string("\(raw.trimmingCharacters(in: .whitespacesAndNewlines)) (rig only)")
        projDoc["rig"] = .string(name)
        let rigBody = JSONValue.object(rigDoc).serialized() + "\n"
        let projBody = JSONValue.object(projDoc).serialized() + "\n"
        let header = { (what: String) in
            "# \(what) written by Nexus \(self.appVersion) (Rig State > Capture as New Rig) from its open tabs.\n"
                + "# Models are guessed from the tab kind; wires, pins and destinations are not known yet.\n"
                + "# JSON is valid YAML; topo.py tojson mirrors it.\n"
        }
        do {
            for (url, body) in [(topologyDir.appendingPathComponent("rigs/\(name).yaml"), header("Rig") + rigBody),
                                (topologyDir.appendingPathComponent("projects/\(name).yaml"), header("Project") + projBody),
                                (rigJSON, rigBody), (projJSON, projBody)] {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(body.utf8).write(to: url, options: .atomic)
            }
        } catch {
            message = "Couldn't write the new rig: \(error.localizedDescription)"
            return
        }
        NexusLog.shared.info("Rig State: wrote new rig \(name) with \(devices.count) devices")
        refreshProjects()
        project = name
        read()
        guard rig == name, reading != nil else {
            message = "Wrote rig \(name), but couldn't read it: \(message ?? "unknown error")"
            return
        }
        captureDefault()
    }

    func refreshProjects() {
        let dir = jsonDir.appendingPathComponent("projects", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        projects = files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
        if !project.isEmpty, !projects.contains(project) { project = projects.first ?? "" }
    }

    /// Reads every mapped device and compares it with the project's target state. With no
    /// project chosen (or none found in the Topology folder) it reads every open hardware tab
    /// as it is, with nothing to compare against.
    func read() {
        message = nil
        if project.isEmpty {
            let topo = RigReader.openTabsTopology(workspace)
            topology = topo
            rig = nil
            loadTraced()
            let r = RigReader(workspace: workspace).read(topo, by: "Nexus \(appVersion)")
            reading = r
            drift = ["No project chosen: this is the live rig as the open tabs hold it, with no target to compare against."]
            issues = []
            if projects.isEmpty {
                message = "No Topology projects found in \(jsonDir.appendingPathComponent("projects").path), so only the open tabs were read."
            }
            NexusLog.shared.info("Rig State: read open tabs (\(topo.devices.count) devices, no project)")
            return
        }
        do {
            let topo = try TopologyLoader(root: jsonDir).project(project)
            topology = topo
            rig = topo.rig
            loadTraced()
            let r = RigReader(workspace: workspace).read(topo, by: "Nexus \(appVersion)")
            reading = r
            drift = topo.driftLines(snapshot: r.snapshot)
            issues = topo.issues.filter { $0.level != .info }.map { "[\($0.level.rawValue)] \($0.message)" }
            NexusLog.shared.info("Rig State: read \(project): \(drift.first ?? "")")
        } catch {
            reading = nil
            topology = nil
            drift = []
            issues = []
            message = "Couldn't load \(project): \(error)"
        }
    }

    static var snapshotsDir: URL {
        let dir = SurfaceController.supportDir.appendingPathComponent("snapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func stamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    /// Writes the last reading to Application Support/Nexus/snapshots/.
    @discardableResult
    func saveSnapshot(tag: String = "") -> URL? {
        guard let reading else { message = "Read the rig first."; return nil }
        let url = Self.snapshotsDir.appendingPathComponent("\(rig ?? project)\(tag)-\(Self.stamp()).json")
        do {
            try Data((reading.snapshot.serialized() + "\n").utf8).write(to: url, options: .atomic)
            message = "Saved snapshot \(url.lastPathComponent)"
            return url
        } catch {
            message = "Couldn't save the snapshot: \(error.localizedDescription)"
            return nil
        }
    }

    var capturedYAML: URL? { rig.map { topologyDir.appendingPathComponent("rigs/\($0).captured.yaml") } }
    var capturedJSON: URL? { rig.map { jsonDir.appendingPathComponent("rigs/\($0).captured.json") } }

    /// Makes the last reading the rig's captured default: rigs/<rig>.captured.yaml (what
    /// topo.py reads) and json/rigs/<rig>.captured.json (what Nexus reads). The previous
    /// capture, if any, is kept in the snapshots folder first.
    func captureDefault() {
        guard let reading, let rig, let yaml = capturedYAML, let json = capturedJSON else {
            message = rig == nil ? "\(project) names no rig, so there is no rig default to capture." : "Read the rig first."
            return
        }
        do {
            if FileManager.default.fileExists(atPath: json.path) {
                let keep = Self.snapshotsDir.appendingPathComponent("\(rig)-captured-before-\(Self.stamp()).json")
                try FileManager.default.copyItem(at: json, to: keep)
            }
            let body = (topology.map { RigMap.withoutATEMInputNames(reading.snapshot, topo: $0) } ?? reading.snapshot)
                .serialized() + "\n"
            let header = "# Captured rig default for \(rig): a rig-snapshot/1 document written by Nexus\n"
                + "# (Rig State > Capture as Rig Default). JSON is valid YAML; topo.py tojson mirrors it.\n"
                + "# The rig's own `default:` block and every show type and project override it.\n"
            try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: yaml.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((header + body).utf8).write(to: yaml, options: .atomic)
            try Data(body.utf8).write(to: json, options: .atomic)
            saveSnapshot(tag: "-captured")
            NexusLog.shared.info("Rig State: captured default for \(rig) into \(yaml.path)")
            read()
            message = "Captured as the default for \(rig): \(yaml.path)"
        } catch {
            message = "Couldn't write the captured default: \(error.localizedDescription)"
        }
    }

    /// The last reading laid over its topology, for the Devices, Signal flow and Cables tabs.
    var map: RigMap? {
        guard let reading, let topology else { return nil }
        return RigMap(topo: topology, snapshot: reading.snapshot, compare: !project.isEmpty)
    }

    private var tracedFile: URL {
        let dir = SurfaceController.supportDir.appendingPathComponent("traced", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(rig ?? "open-tabs").json")
    }

    private func loadTraced() {
        let list = (try? Data(contentsOf: tracedFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String] }
        traced = Set(list ?? [])
    }

    /// Ticks or unticks a cable as traced on the rig. Kept in Application Support, per rig.
    func toggleTraced(_ id: String) {
        if traced.contains(id) { traced.remove(id) } else { traced.insert(id) }
        if let data = try? JSONSerialization.data(withJSONObject: traced.sorted(), options: [.prettyPrinted]) {
            try? data.write(to: tracedFile, options: .atomic)
        }
    }

    /// Adds cables to the rig file (rigs/<rig>.yaml and its json mirror), then reads again.
    /// Only for a rig Nexus wrote itself (Capture as New Rig: JSON under a comment header);
    /// a hand-written rig file is left alone and the message says where to add them.
    func addCables(_ cables: [(src: String, dst: String, evidence: String)]) {
        editRigWires { wires in
            var added = 0
            for c in cables where !wires.contains(where: { $0["from"]?.string == c.src && $0["to"]?.string == c.dst }) {
                var w = OrderedMap<JSONValue>()
                w["from"] = .string(c.src)
                w["to"] = .string(c.dst)
                w["evidence"] = .string(c.evidence)
                wires.append(.object(w))
                added += 1
            }
            return "Added \(added) cable\(added == 1 ? "" : "s") to the rig file"
        }
    }

    /// Takes one cable out of the rig file Nexus wrote, then reads again.
    func removeCable(src: String, dst: String) {
        editRigWires { wires in
            let before = wires.count
            wires.removeAll { $0["from"]?.string == src && $0["to"]?.string == dst }
            return before == wires.count ? "That cable isn't in the rig file (it comes from the project or workstation)."
                : "Removed the cable from the rig file"
        }
    }

    /// True when Nexus can add cables to this rig's file itself.
    var canEditRigWires: Bool { rig.flatMap { rigFileBody($0) } != nil }

    /// The rig file's header comments and JSON body, or nil if it isn't one Nexus wrote.
    private func rigFileBody(_ rig: String) -> (header: String, body: OrderedMap<JSONValue>)? {
        let yaml = topologyDir.appendingPathComponent("rigs/\(rig).yaml")
        guard let text = try? String(contentsOf: yaml, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\n")
        let header = lines.prefix { $0.hasPrefix("#") }
        let rest = lines.dropFirst(header.count).joined(separator: "\n")
        guard let doc = try? OrderedJSON.parse(Data(rest.utf8)), let obj = doc.object else { return nil }
        return (header.map { $0 + "\n" }.joined(), obj)
    }

    private func editRigWires(_ change: (inout [JSONValue]) -> String) {
        guard let rig else { message = "Pick a project first: cables belong to its rig."; return }
        guard let file = rigFileBody(rig) else {
            message = "rigs/\(rig).yaml is a hand-written rig file, so Nexus won't rewrite it. Add the cables under `wires:` there."
            return
        }
        var doc = file.body
        var wires = doc["wires"]?.array ?? []
        let outcome = change(&wires)
        doc["wires"] = .array(wires)
        let text = JSONValue.object(doc).serialized() + "\n"
        do {
            let json = jsonDir.appendingPathComponent("rigs/\(rig).json")
            if FileManager.default.fileExists(atPath: json.path) {
                let keep = Self.snapshotsDir.appendingPathComponent("\(rig)-rig-before-\(Self.stamp()).json")
                try? FileManager.default.copyItem(at: json, to: keep)
            }
            try Data((file.header + text).utf8).write(to: topologyDir.appendingPathComponent("rigs/\(rig).yaml"), options: .atomic)
            try Data(text.utf8).write(to: json, options: .atomic)
        } catch {
            message = "Couldn't write the rig file: \(error.localizedDescription)"
            return
        }
        NexusLog.shared.info("Rig State: \(outcome) (\(rig))")
        let keepTab = tab
        read()
        tab = keepTab
        message = outcome + ": rigs/\(rig).yaml. Nothing was sent to any device."
    }

    /// Plain text of the last reading, for --rig-report and the log.
    var reportText: String {
        var lines = ["Rig State: \(project.isEmpty ? "no project" : project) (rig \(rig ?? "-"))", "", "Devices:"]
        lines += (reading?.mapping ?? []).map { "  " + $0 }
        lines += ["", "Drift:"] + drift
        if !issues.isEmpty { lines += ["", "Project issues:"] + issues.map { "  " + $0 } }
        if let map {
            lines += ["", "Cables:"] + map.cableReport.map { "  " + $0 }
            lines += ["", "Signals across devices:"] + map.chainReport.map { "  " + $0 }
        }
        if let reading { lines += ["", "Snapshot:", reading.snapshot.serialized()] }
        return lines.joined(separator: "\n") + "\n"
    }
}

struct RigStateSheet: View {
    @Bindable var model: RigStateModel
    var onDone: () -> Void
    @State private var confirmCapture = false
    @State private var askNewRig = false
    @State private var newRigName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Rig State").font(.title2.bold())
                Spacer()
                Picker("Project", selection: $model.project) {
                    Text("No project (open tabs only)").tag("")
                    ForEach(model.projects, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 280)
                .onChange(of: model.project) { model.read() }
            }
            Text("Compares the live rig with what a reset to this project would set. Reading sends nothing to any device.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Read Rig") { model.read() }.keyboardShortcut("r")
                Button("Save Snapshot") { model.saveSnapshot() }.disabled(model.reading == nil)
                if model.project.isEmpty {
                    Button("Capture as New Rig…") { newRigName = ""; askNewRig = true }
                        .disabled(model.reading == nil)
                        .help("Make a rig from the open tabs and capture what was just read as its house default")
                } else {
                    Button("Capture as Rig Default…") { confirmCapture = true }
                        .disabled(model.reading == nil || model.rig == nil)
                        .help("Write what was just read as this rig's house default")
                }
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.cancelAction)
            }
            if let message = model.message { Text(message).font(.callout).textSelection(.enabled) }
            Picker("View", selection: $model.tab) {
                ForEach(RigTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 520)
            Group {
                switch model.tab {
                case .devices, .flow, .cables:
                    if let map = model.map {
                        switch model.tab {
                        case .devices: RigDevicesView(map: map)
                        case .flow: RigFlowView(map: map)
                        default: RigCablesView(map: map, model: model)
                        }
                    } else {
                        Text("Read the rig to see it here.").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .drift:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if let reading = model.reading {
                                DisclosureGroup("Devices (\(reading.mapping.count))") {
                                    VStack(alignment: .leading, spacing: 2) {
                                        ForEach(Array(reading.mapping.enumerated()), id: \.offset) { Text($0.element) }
                                    }
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            Text((model.drift + (model.issues.isEmpty ? [] : [""] + model.issues)).joined(separator: "\n"))
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("rig-drift")
                        }
                        .padding(8)
                    }
                    .background(Color.black.opacity(0.25))
                case .json:
                    ScrollView {
                        Text(model.reading?.snapshot.serialized() ?? "Read the rig first.")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .background(Color.black.opacity(0.25))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(20)
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 1100, idealWidth: 1280, minHeight: 720, idealHeight: 820)
        .alert("Capture as the default for \(model.rig ?? "this rig")?", isPresented: $confirmCapture) {
            Button("Cancel", role: .cancel) {}
            Button("Capture") { model.captureDefault() }
        } message: {
            let offline = model.reading?.offline ?? []
            Text("What Nexus just read becomes the rig's house state, the starting point of every reset. "
                 + "It writes \(model.capturedYAML?.lastPathComponent ?? "the rig file") in the Topology folder and keeps the previous capture. "
                 + "Nothing is sent to any device."
                 + (offline.isEmpty ? "" : " Not read (offline or no tab): \(offline.joined(separator: ", ")), so they get no captured values."))
        }
        .alert("Capture as a new rig", isPresented: $askNewRig) {
            TextField("Rig name", text: $newRigName)
            Button("Cancel", role: .cancel) {}
            Button("Capture") { model.captureNewRig(named: newRigName) }
        } message: {
            Text("Nexus writes a rig and a project with this name from the open tabs, reads the rig through them, "
                 + "and captures the reading as the rig's house default. Nothing is sent to any device.")
        }
        .onAppear {
            model.refreshProjects()
            model.read()
        }
    }
}
