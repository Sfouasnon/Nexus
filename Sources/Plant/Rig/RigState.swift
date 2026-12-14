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
    private(set) var drift: [String] = []
    private(set) var issues: [String] = []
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
        refreshProjects()
    }

    var jsonDir: URL { topologyDir.appendingPathComponent("json", isDirectory: true) }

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
            rig = nil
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
            rig = topo.rig
            let r = RigReader(workspace: workspace).read(topo, by: "Nexus \(appVersion)")
            reading = r
            drift = topo.driftLines(snapshot: r.snapshot)
            issues = topo.issues.filter { $0.level != .info }.map { "[\($0.level.rawValue)] \($0.message)" }
            NexusLog.shared.info("Rig State: read \(project): \(drift.first ?? "")")
        } catch {
            reading = nil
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
            let body = reading.snapshot.serialized() + "\n"
            let header = "# Captured rig default for \(rig): a rig-snapshot/1 document written by Nexus\n"
                + "# (Rig State > Capture as Rig Default). JSON is valid YAML; topo.py tojson mirrors it.\n"
                + "# The rig's own `default:` block and every show type and project override it.\n"
            try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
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

    /// Plain text of the last reading, for --rig-report and the log.
    var reportText: String {
        var lines = ["Rig State: \(project.isEmpty ? "no project" : project) (rig \(rig ?? "-"))", "", "Devices:"]
        lines += (reading?.mapping ?? []).map { "  " + $0 }
        lines += ["", "Drift:"] + drift
        if !issues.isEmpty { lines += ["", "Project issues:"] + issues.map { "  " + $0 } }
        if let reading { lines += ["", "Snapshot:", reading.snapshot.serialized()] }
        return lines.joined(separator: "\n") + "\n"
    }
}

struct RigStateSheet: View {
    @Bindable var model: RigStateModel
    var onDone: () -> Void
    @State private var confirmCapture = false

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
                Button("Capture as Rig Default…") { confirmCapture = true }
                    .disabled(model.reading == nil || model.rig == nil)
                    .help("Write what was just read as this rig's house default")
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.cancelAction)
            }
            if let message = model.message { Text(message).font(.callout).textSelection(.enabled) }
            if let reading = model.reading {
                DisclosureGroup("Devices (\(reading.mapping.count))") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(reading.mapping.enumerated()), id: \.offset) { Text($0.element) }
                    }
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            ScrollView {
                Text((model.drift + (model.issues.isEmpty ? [] : [""] + model.issues)).joined(separator: "\n"))
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color.black.opacity(0.25))
            .accessibilityIdentifier("rig-drift")
        }
        .padding(20)
        .frame(minWidth: 820, minHeight: 560)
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
        .onAppear {
            model.refreshProjects()
            model.read()
        }
    }
}
