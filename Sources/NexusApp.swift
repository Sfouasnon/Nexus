import AppKit
import SwiftUI
import Observation
import UniformTypeIdentifiers

enum HardwareKind: String, CaseIterable {
    case atem = "ATEM"
    case videohub = "Videohub"
    case hyperdeck = "HyperDeck"

    var icon: String {
        switch self {
        case .atem: "slider.horizontal.3"
        case .videohub: "square.grid.3x3"
        case .hyperdeck: "record.circle"
        }
    }
}

@MainActor @Observable
final class ATEMSession: Identifiable {
    let id: String
    // A demo run never saves the name: demo and real tabs share the same preferences.
    var name: String { didSet { if !demo { defaults.set(name, forKey: "name") } } }
    var page = "switcher"
    let bridge: NexusBridge
    private let defaults: UserDefaults
    private let demo: Bool
    let defaultName: String
    /// The name shown on tabs and lists: the default when the field was cleared.
    var displayName: String {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? defaultName : name
    }

    init(id: String, number: Int, demo: Bool) {
        self.id = id
        self.demo = demo
        defaultName = "ATEM \(number)"
        defaults = UserDefaults(suiteName: "com.local.nexus-control.atem.\(id)")!
        name = defaults.string(forKey: "name") ?? defaultName
        bridge = NexusBridge(demo: demo, identifier: id)
        bridge.featureHandler = { [weak self] feature, _ in self?.page = feature }
    }

    var status: String { bridge.status(0) }
}

@MainActor @Observable
final class RouterSession: Identifiable {
    let id: String
    var name: String { didSet { if !demo { defaults.set(name, forKey: "name") } } }
    let store: RouterStore
    let bridge: ControlBridge
    private let defaults: UserDefaults
    private let demo: Bool
    let defaultName: String
    var displayName: String {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? defaultName : name
    }

    init(id: String, number: Int, demo: Bool, customizations: CustomizationStore, salvos: SalvoStore) {
        self.id = id
        let defaults = UserDefaults(suiteName: "com.local.nexus-control.router.\(id)")!
        self.defaults = defaults
        self.demo = demo
        defaultName = "Videohub \(number)"
        name = defaults.string(forKey: "name") ?? defaultName
        // First use waits for an explicit Connect; persisted reconnect preferences are honored.
        defaults.register(defaults: ["videohub.reconnectAutomatically": false, "control.port": 5399 + number])
        // `videohub.port` (default 9990) lets a test point a tab at a mock router on another
        // port; Blackmagic's own Videohub server can hold 9990 on this Mac.
        let port = defaults.integer(forKey: "videohub.port")
        store = RouterStore(defaults: defaults, customizationStore: customizations,
                            salvoStore: salvos, demoPortCount: demo ? 16 : nil,
                            connectionPort: (1...65535).contains(port) ? UInt16(port) : 9990)
        bridge = ControlBridge(store: store, defaults: defaults)
        store.start()
        if !demo { bridge.start() }
    }
}

@MainActor @Observable
final class Workspace {
    let demo: Bool
    var atems: [ATEMSession] = []
    var routers: [RouterSession] = []
    var hyperdecks: [HyperDeckSession] = []
    var selection = ""
    var settings = false
    /// The Video Standard sheet (toolbar button or Nexus menu).
    var standardSheet = false
    var standardSwitcher: VideoStandardSwitcher?
    /// The Rig State sheet (Nexus menu): live rig against a project's target state.
    var rigSheet = false
    var rigState: RigStateModel?
    /// The CompanionRouting Projects sheet (toolbar button or Nexus menu).
    var projectsSheet = false
    var companionProjects: CompanionProjects?
    var refreshToken = 0
    let customizations: CustomizationStore
    let salvos: SalvoStore

    init(demo: Bool) {
        self.demo = demo
        customizations = CustomizationStore()
        salvos = SalvoStore()

        let atemIDs = UserDefaults.standard.stringArray(forKey: "nexus.atems") ?? ["primary", "secondary"]
        migrateLegacyATEMAddresses(to: atemIDs)
        atems = atemIDs.enumerated().map { ATEMSession(id: $0.element, number: $0.offset + 1, demo: demo) }

        let routerIDs = UserDefaults.standard.stringArray(forKey: "nexus.routers") ?? ["primary"]
        routers = routerIDs.enumerated().map { RouterSession(id: $0.element, number: $0.offset + 1,
            demo: demo, customizations: customizations, salvos: salvos) }

        let hyperDeckIDs = UserDefaults.standard.stringArray(forKey: "nexus.hyperdecks") ?? []
        hyperdecks = hyperDeckIDs.enumerated().map {
            HyperDeckSession(id: $0.element, number: $0.offset + 1, demo: demo)
        }
        selection = atems.first.map { "atem:\($0.id)" }
            ?? routers.first.map { "videohub:\($0.id)" }
            ?? hyperdecks.first.map { "hyperdeck:\($0.id)" } ?? ""
    }

    func refresh() { refreshToken &+= 1 }

    func addHardware(_ kind: HardwareKind) {
        let id = UUID().uuidString
        switch kind {
        case .atem:
            let device = ATEMSession(id: id, number: atems.count + 1, demo: demo)
            atems.append(device)
            UserDefaults.standard.set(atems.map(\.id), forKey: "nexus.atems")
            selection = "atem:\(id)"
        case .videohub:
            let device = RouterSession(id: id, number: routers.count + 1,
                demo: demo, customizations: customizations, salvos: salvos)
            routers.append(device)
            UserDefaults.standard.set(routers.map(\.id), forKey: "nexus.routers")
            selection = "videohub:\(id)"
        case .hyperdeck:
            let device = HyperDeckSession(id: id, number: hyperdecks.count + 1, demo: demo)
            hyperdecks.append(device)
            UserDefaults.standard.set(hyperdecks.map(\.id), forKey: "nexus.hyperdecks")
            selection = "hyperdeck:\(id)"
        }
    }

    var selectedHardwareName: String {
        if let id = selection.removingPrefix("atem:"),
           let device = atems.first(where: { $0.id == id }) { return device.displayName }
        if let id = selection.removingPrefix("videohub:"),
           let device = routers.first(where: { $0.id == id }) { return device.displayName }
        if let id = selection.removingPrefix("hyperdeck:"),
           let device = hyperdecks.first(where: { $0.id == id }) { return device.name }
        return "Hardware"
    }

    func removeSelectedHardware() {
        let selectionsBeforeRemoval = hardwareSelections
        let removedIndex = selectionsBeforeRemoval.firstIndex(of: selection) ?? 0

        if let id = selection.removingPrefix("atem:"),
           let index = atems.firstIndex(where: { $0.id == id }) {
            atems[index].bridge.shutdown()
            atems.remove(at: index)
            clearDefaults(suite: "com.local.nexus-control.atem.\(id)")
            UserDefaults.standard.removeObject(forKey: "nexus.atem.\(id).0.address")
            UserDefaults.standard.removeObject(forKey: "nexus.atem.\(id).0.address.autoConnect")
            UserDefaults.standard.removeObject(forKey: "nexus.atem.\(id).1.address")
            UserDefaults.standard.set(atems.map(\.id), forKey: "nexus.atems")
        } else if let id = selection.removingPrefix("videohub:"),
                  let index = routers.firstIndex(where: { $0.id == id }) {
            routers[index].store.disconnect()
            routers[index].bridge.shutdown()
            routers.remove(at: index)
            clearDefaults(suite: "com.local.nexus-control.router.\(id)")
            UserDefaults.standard.set(routers.map(\.id), forKey: "nexus.routers")
            settings = false
        } else if let id = selection.removingPrefix("hyperdeck:"),
                  let index = hyperdecks.firstIndex(where: { $0.id == id }) {
            hyperdecks[index].disconnect()
            hyperdecks.remove(at: index)
            clearDefaults(suite: "com.local.nexus-control.hyperdeck.\(id)")
            UserDefaults.standard.set(hyperdecks.map(\.id), forKey: "nexus.hyperdecks")
        }

        let remaining = hardwareSelections
        selection = remaining.isEmpty ? "" : remaining[min(removedIndex, remaining.count - 1)]
    }

    private var hardwareSelections: [String] {
        atems.map { "atem:\($0.id)" }
            + routers.map { "videohub:\($0.id)" }
            + hyperdecks.map { "hyperdeck:\($0.id)" }
    }

    private func clearDefaults(suite: String) {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    func addRouter() {
        addHardware(.videohub)
    }

    private func migrateLegacyATEMAddresses(to ids: [String]) {
        let defaults = UserDefaults.standard
        for (index, id) in ids.prefix(2).enumerated() {
            let destination = "nexus.atem.\(id).0.address"
            guard defaults.string(forKey: destination) == nil else { continue }
            if let address = defaults.string(forKey: "lastSwitcherAddress.\(index)"), !address.isEmpty {
                defaults.set(address, forKey: destination)
            }
        }
    }
}

private extension String {
    func removingPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}

struct ATEMPanel: NSViewRepresentable {
    let bridge: NexusBridge
    let feature: String
    let session: Int
    let window: NSWindow
    final class Coordinator { var key = "" }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ container: NSView, context: Context) {
        let key = "\(feature)-\(session)"
        guard context.coordinator.key != key else { return }
        context.coordinator.key = key
        let surface = bridge.surface(feature, session: UInt(session), window: window)
        guard container.subviews.first !== surface else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        surface.removeFromSuperview()
        surface.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(surface)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            surface.topAnchor.constraint(equalTo: container.topAnchor),
            surface.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }
}

struct NexusSurface: View {
    @Bindable var workspace: Workspace
    let window: NSWindow
    @State private var showingRemoveConfirmation = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private static let brandLogo = Bundle.main.url(forResource: "Nexus-AppIcon", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
    private let pages = [("switcher", "Switcher"), ("audio", "Audio"), ("color", "Camera / Color"),
                         ("labels", "Labels"), ("media", "Media"), ("hyperdeck", "HyperDecks")]
    var body: some View {
        let _ = workspace.refreshToken
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                HStack(spacing: 8) {
                    if let logo = Self.brandLogo {
                        Image(nsImage: logo)
                            .resizable().scaledToFit().frame(width: 42, height: 42)
                            .accessibilityLabel("Nexus Signal N logo")
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("NEXUS").font(.system(size: 18, weight: .bold, design: .rounded)).tracking(3)
                        Text("HARDWARE CONTROL").font(.system(size: 8, weight: .semibold)).tracking(1.6).foregroundStyle(.secondary)
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(workspace.atems) { atem in
                            hardwareTab(atem.displayName, id: "atem:\(atem.id)", icon: HardwareKind.atem.icon,
                                status: atem.status)
                        }
                        ForEach(workspace.routers) { router in
                            hardwareTab(router.displayName, id: "videohub:\(router.id)", icon: HardwareKind.videohub.icon,
                                status: workspace.demo ? "Demo" : router.store.connectionState.label)
                        }
                        ForEach(workspace.hyperdecks) { deck in
                            hardwareTab(deck.name, id: "hyperdeck:\(deck.id)", icon: HardwareKind.hyperdeck.icon,
                                status: deck.statusText)
                        }
                    }
                }
                Button {
                    workspace.standardSheet = true
                } label: {
                    Label("Video Standard", systemImage: "film.stack")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .help("Set one video standard on every ATEM and HyperDeck")
                .accessibilityIdentifier("video-standard-button")
                .disabled(workspace.standardSwitcher == nil)
                Button {
                    workspace.projectsSheet = true
                } label: {
                    Label("Projects", systemImage: "square.grid.3x2")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .help("Load a CompanionRouting project into Companion")
                .accessibilityIdentifier("projects-button")
                .disabled(workspace.companionProjects == nil)
                Menu {
                    ForEach(HardwareKind.allCases, id: \.self) { kind in
                        Button { workspace.addHardware(kind) } label: {
                            Label(kind.rawValue, systemImage: kind.icon)
                        }
                    }
                } label: {
                    Label("Add Hardware", systemImage: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Add an ATEM, Videohub, or standalone HyperDeck")
                .accessibilityLabel("Add Hardware")
                .accessibilityIdentifier("add-hardware-menu")
                Button {
                    showingRemoveConfirmation = true
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .help("Remove the selected hardware connection")
                .accessibilityLabel("Remove Hardware")
                .accessibilityIdentifier("remove-hardware-button")
                .disabled(workspace.selection.isEmpty)
                if workspace.demo { Text("DEMO").font(.caption.bold()).foregroundStyle(.orange) }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(Color(red: 0.055, green: 0.075, blue: 0.10))
            Divider()
            ZStack {
            VStack(spacing: 0) {
            if let atem = selectedATEM {
                HStack(spacing: 8) {
                    ForEach(pages, id: \.0) { page in
                        Button(page.1) { atem.page = page.0 }
                            .buttonStyle(.bordered)
                            .tint(atem.page == page.0 ? .cyan : .gray)
                    }
                    Spacer()
                    TextField("Device name", text: Binding(get: { atem.name }, set: { atem.name = $0 }))
                        .textFieldStyle(.plain).font(.caption.bold()).multilineTextAlignment(.trailing).frame(width: 180)
                }.padding(10)
                ATEMPanel(bridge: atem.bridge, feature: atem.page, session: 0, window: window)
                    .id("atem-panel-\(atem.id)")
            } else if let deck = selectedHyperDeck {
                DeckView(deck: deck.deck, onRemove: { showingRemoveConfirmation = true }, onChange: { deck.save() },
                         onConnectChoice: { deck.setAutoConnect($0) })
                    .id("hyperdeck-panel-\(deck.id)")
            } else if workspace.selection.isEmpty {
                ContentUnavailableView {
                    Label("No Hardware", systemImage: "cable.connector.slash")
                } description: {
                    Text("Use Add Hardware to create an ATEM, Videohub, or HyperDeck connection.")
                }
            }
            }
                // Keep each hosting subtree alive so search, page and routing selection survive tab changes.
                ZStack {
                    ForEach(workspace.routers) { router in
                        VStack(spacing: 0) {
                            HStack {
                                TextField("Device name", text: Binding(get: { router.name }, set: { router.name = $0 }))
                                    .textFieldStyle(.plain).font(.headline).frame(width: 240)
                                Spacer()
                                Button("Router Settings") { workspace.settings = true }
                            }.padding(12)
                            ContentView(store: router.store)
                        }
                        .opacity(workspace.selection == "videohub:\(router.id)" ? 1 : 0)
                        .disabled(workspace.selection != "videohub:\(router.id)")
                        .allowsHitTesting(workspace.selection == "videohub:\(router.id)")
                        .accessibilityHidden(workspace.selection != "videohub:\(router.id)")
                    }
                }
                .opacity(selectedRouter != nil ? 1 : 0)
                .allowsHitTesting(selectedRouter != nil)
                .accessibilityHidden(selectedRouter == nil)
            }
        }
        .frame(minWidth: 1180, minHeight: 800)
        .background(Color(red: 0.035, green: 0.05, blue: 0.07))
        .preferredColorScheme(.dark)
        .onReceive(timer) { _ in workspace.refresh() }
        .sheet(isPresented: $workspace.settings) {
            if let router = selectedRouter {
                VStack {
                    HStack { Text("\(router.displayName) Settings").font(.headline); Spacer(); Button("Done") { workspace.settings = false } }.padding()
                    SettingsView(store: router.store, bridge: router.bridge)
                }.frame(minWidth: 720, minHeight: 550).preferredColorScheme(.dark)
            }
        }
        .sheet(isPresented: $workspace.rigSheet) {
            if let model = workspace.rigState {
                RigStateSheet(model: model) { workspace.rigSheet = false }
            }
        }
        .sheet(isPresented: $workspace.standardSheet) {
            if let switcher = workspace.standardSwitcher {
                VideoStandardSheet(switcher: switcher, refreshToken: workspace.refreshToken) {
                    workspace.standardSheet = false
                }
                .interactiveDismissDisabled(switcher.phase != .idle && switcher.phase != .finished)
            }
        }
        .sheet(isPresented: $workspace.projectsSheet) {
            if let model = workspace.companionProjects {
                CompanionProjectsSheet(model: model, refreshToken: workspace.refreshToken) {
                    workspace.projectsSheet = false
                }
                .interactiveDismissDisabled(model.busy)
            }
        }
        .confirmationDialog("Remove \(workspace.selectedHardwareName)?",
                            isPresented: $showingRemoveConfirmation,
                            titleVisibility: .visible) {
            Button("Remove \(workspace.selectedHardwareName)", role: .destructive) {
                workspace.removeSelectedHardware()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This disconnects the device and deletes its saved Nexus connection settings.")
        }
    }

    private var selectedATEM: ATEMSession? {
        guard workspace.selection.hasPrefix("atem:") else { return nil }
        return workspace.atems.first { workspace.selection == "atem:\($0.id)" }
    }

    private var selectedRouter: RouterSession? {
        guard workspace.selection.hasPrefix("videohub:") else { return nil }
        return workspace.routers.first { workspace.selection == "videohub:\($0.id)" }
    }

    private var selectedHyperDeck: HyperDeckSession? {
        guard workspace.selection.hasPrefix("hyperdeck:") else { return nil }
        return workspace.hyperdecks.first { workspace.selection == "hyperdeck:\($0.id)" }
    }
    private func hardwareTab(_ name: String, id: String, icon: String, status: String) -> some View {
        Button {
            window.makeFirstResponder(nil)
            workspace.selection = id
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(workspace.selection == id ? .cyan : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.system(size: 12, weight: .semibold))
                    HStack(spacing: 4) {
                        Circle().fill(status == "Connected" ? Color.green : status == "Demo" ? .orange : .gray).frame(width: 5, height: 5)
                        Text(status).font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
            }.padding(.horizontal, 14).padding(.vertical, 9)
                .background(workspace.selection == id ? Color.white.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .overlay(alignment: .bottom) { if workspace.selection == id { Capsule().fill(.cyan).frame(height: 2).padding(.horizontal, 12) } }
        }.buttonStyle(.plain).accessibilityIdentifier("tab-\(id)")
    }
}

@main
@MainActor
final class NexusApp: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var workspace: Workspace!
    private var surface: SurfaceController!
    private var monitor: HardwareMonitor!
    private var lastSurfaceStatus = ""
    private let surfaceMenu = NSMenu(title: "Surface")
    static func main() {
        let app = NSApplication.shared
        let delegate = NexusApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = ProcessInfo.processInfo.arguments
        workspace = Workspace(demo: args.contains("--demo"))
        monitor = HardwareMonitor(workspace: workspace)
        monitor.start()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1380, height: 940),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Nexus — Blackmagic Hardware Control"
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 1180, height: 830)
        window.tabbingMode = .disallowed
        window.contentView = NSHostingView(rootView: NexusSurface(workspace: workspace, window: window))
        window.center()
        window.setFrameAutosaveName("Nexus.Main")
        surface = SurfaceController(workspace: workspace)
        workspace.standardSwitcher = VideoStandardSwitcher(
            workspace: workspace,
            isLive: { [weak self] in self?.surface.isLive ?? false },
            projectID: { [weak self] in self?.surface.projectID })
        workspace.rigState = RigStateModel(workspace: workspace)
        // Load is refused while live. The saved flag counts too: Show Is Live stays on
        // across a relaunch even before Stream Deck v2 is started again.
        workspace.companionProjects = CompanionProjects(
            isLive: { [weak self] in
                (self?.surface.isLive ?? false) || UserDefaults.standard.bool(forKey: "nexus.surface.showLive")
            },
            showID: { [weak self] in self?.surface.projectID })
        surface.onStatusChange = { [weak self] in
            guard let self else { return }
            self.rebuildSurfaceMenu()
            let status = self.surface.statusText
            if status != self.lastSurfaceStatus {
                self.lastSurfaceStatus = status
                NexusLog.shared.info(status)
            }
        }
        installMenu()
        // Topology surface v2 stays off unless asked for: Surface menu or --surface-v2 <project>.
        if let i = args.firstIndex(of: "--surface-v2"), args.indices.contains(i + 1) {
            startSurface(args[i + 1])
        }
        // Test runs (--rig-report, --capture-ui) must never take keyboard focus: keystrokes meant
        // for another app would land in a tab's name field. --rig-report needs no window at all.
        let testRun = args.contains("--rig-report") || args.contains("--capture-new-rig") || args.contains("--capture-ui")
        if !testRun {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else if !args.contains("--rig-report"), !args.contains("--capture-new-rig") {
            window.orderFrontRegardless()
        }
        // Nothing is focused at launch, so typing never renames a device by accident.
        window.makeFirstResponder(nil)
        DispatchQueue.main.async { [self] in window.makeFirstResponder(nil) }
        if let i = args.firstIndex(of: "--preview-tab"), args.indices.contains(i + 1) {
            let requested = args[i + 1]
            if requested == "primary" { workspace.selection = "videohub:primary" }
            else if requested == "hyperdeck", let deck = workspace.hyperdecks.first {
                workspace.selection = "hyperdeck:\(deck.id)"
            } else { workspace.selection = requested }
        }
        if args.contains("--preview-projects") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in workspace.projectsSheet = true }
        }
        if args.contains("--preview-standard") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in workspace.standardSheet = true }
        }
        // --rig-report <project> <file>: read the rig (nothing is sent), write the drift report
        // and the snapshot to <file>, and quit. For tests against --demo and mocks.
        if let i = args.firstIndex(of: "--rig-report"), args.indices.contains(i + 2) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                if let model = workspace.rigState {
                    model.project = args[i + 1]
                    model.read()
                    let text = model.reportText + (model.message.map { "\n" + $0 + "\n" } ?? "")
                    try? Data(text.utf8).write(to: URL(fileURLWithPath: args[i + 2]))
                }
                exit(0)
            }
        }
        // --capture-new-rig <name> <file>: Rig State with no project, Capture as New Rig, write
        // the report and message to <file>, and quit. For tests with --demo and --topology.
        if let i = args.firstIndex(of: "--capture-new-rig"), args.indices.contains(i + 2) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                if let model = workspace.rigState {
                    model.project = ""
                    model.read()
                    model.captureNewRig(named: args[i + 1])
                    let text = model.reportText + (model.message.map { "\n" + $0 + "\n" } ?? "")
                    try? Data(text.utf8).write(to: URL(fileURLWithPath: args[i + 2]))
                }
                exit(0)
            }
        }
        if args.contains("--preview-rig") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in workspace.rigSheet = true }
        }
        if let i = args.firstIndex(of: "--capture-ui"), args.indices.contains(i + 1) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                // With --preview-standard or --preview-projects, capture the Video Standard sheet instead of the window.
                let view = window.attachedSheet?.contentView ?? window.contentView!
                view.layoutSubtreeIfNeeded()
                if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
                } else {
                    FileHandle.standardError.write(Data("capture failed\n".utf8))
                }
                // A capture run always quits, even with a sheet open (terminate can stall on one).
                if window.attachedSheet != nil { exit(0) }
                NSApp.terminate(nil)
            }
        }
    }
    private func installMenu() {
        let main = NSMenu()
        let app = NSMenuItem(); main.addItem(app); app.submenu = NSMenu(title: "Nexus")
        let export = NSMenuItem(title: "Export Troubleshooting Log…", action: #selector(exportLog), keyEquivalent: "l")
        export.keyEquivalentModifierMask = [.command, .option]
        export.target = self
        app.submenu?.addItem(export)
        let reveal = NSMenuItem(title: "Show Log Files in Finder", action: #selector(revealLogs), keyEquivalent: "")
        reveal.target = self
        app.submenu?.addItem(reveal)
        app.submenu?.addItem(.separator())
        let standard = NSMenuItem(title: "Video Standard…", action: #selector(showVideoStandard), keyEquivalent: "")
        standard.target = self
        app.submenu?.addItem(standard)
        let rig = NSMenuItem(title: "Rig State…", action: #selector(showRigState), keyEquivalent: "")
        rig.target = self
        app.submenu?.addItem(rig)
        let projects = NSMenuItem(title: "CompanionRouting Projects…", action: #selector(showProjects), keyEquivalent: "")
        projects.target = self
        app.submenu?.addItem(projects)
        app.submenu?.addItem(.separator())
        app.submenu?.addItem(withTitle: "Quit Nexus", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenuItem(); main.addItem(edit); edit.submenu = NSMenu(title: "Edit")
        for (title, selector, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.submenu?.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        let surfaceItem = NSMenuItem(); main.addItem(surfaceItem); surfaceItem.submenu = surfaceMenu
        rebuildSurfaceMenu()
        NSApp.mainMenu = main
    }
    private func rebuildSurfaceMenu() {
        surfaceMenu.removeAllItems()
        let status = NSMenuItem(title: surface.statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        surfaceMenu.addItem(status)
        for line in surface.mapping {
            let item = NSMenuItem(title: "   " + line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            surfaceMenu.addItem(item)
        }
        surfaceMenu.addItem(.separator())
        for project in surface.availableProjects {
            let item = NSMenuItem(title: "Start Stream Deck v2: \(project)", action: #selector(startSurfaceItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = project
            item.state = surface.projectID == project ? .on : .off
            surfaceMenu.addItem(item)
        }
        let stop = NSMenuItem(title: "Stop Stream Deck v2", action: #selector(stopSurface), keyEquivalent: "")
        stop.target = self
        stop.isEnabled = surface.isRunning
        surfaceMenu.addItem(stop)
        surfaceMenu.addItem(.separator())
        let live = NSMenuItem(title: "Show Is Live", action: #selector(toggleShowLive), keyEquivalent: "")
        live.target = self
        live.isEnabled = surface.isRunning
        live.state = surface.isLive ? .on : .off
        live.toolTip = "Tells CompanionRouting not to regenerate buttons. Changes no routing."
        surfaceMenu.addItem(live)
        let log = NSMenuItem(title: "Show Route Log", action: #selector(showRouteLog), keyEquivalent: "")
        log.target = self
        surfaceMenu.addItem(log)
    }
    @objc private func startSurfaceItem(_ sender: NSMenuItem) {
        if let project = sender.representedObject as? String { startSurface(project) }
    }
    private func startSurface(_ project: String) {
        do {
            try surface.start(project: project)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't start Stream Deck v2"
            alert.informativeText = "\(project): \(error)\nTopology folder: \(SurfaceController.topologyDir().path)"
            alert.runModal()
        }
    }
    @objc private func exportLog() {
        NexusLog.shared.info("Troubleshooting log exported")
        let panel = NSSavePanel()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd-HHmm"
        panel.nameFieldStringValue = "Nexus-log-\(stamp.string(from: Date())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var extras: [(String, String)] = []
        let routeLog = SurfaceController.supportDir.appendingPathComponent("route-log.jsonl")
        if let text = try? String(contentsOf: routeLog, encoding: .utf8), !text.isEmpty {
            let tail = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(500)
            extras.append(("Stream Deck v2 route-log.jsonl (last \(tail.count) lines)", tail.joined(separator: "\n")))
        }
        do {
            try NexusLog.shared.export(to: url, header: monitor.snapshot(), extras: extras)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't export the Nexus log"
            alert.informativeText = "\(url.path): \(error.localizedDescription)"
            alert.runModal()
        }
    }
    @objc private func revealLogs() {
        NexusLog.shared.flush()
        let log = NexusLog.shared.currentFile
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.activateFileViewerSelecting([log])
        } else {
            NSWorkspace.shared.open(NexusLog.shared.directory)
        }
    }
    @objc private func showVideoStandard() { workspace.standardSheet = true }
    @objc private func showRigState() { workspace.rigSheet = true }
    @objc private func showProjects() { workspace.projectsSheet = true }
    @objc private func stopSurface() { surface.stop() }
    @objc private func toggleShowLive() { surface.setLive(!surface.isLive) }
    @objc private func showRouteLog() {
        NSWorkspace.shared.activateFileViewerSelecting([SurfaceController.supportDir.appendingPathComponent("route-log.jsonl")])
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        surface?.stop()
        for atem in workspace.atems { atem.bridge.shutdown() }
        for router in workspace.routers { router.store.disconnect() }
        for deck in workspace.hyperdecks { deck.disconnect() }
        monitor?.stop()
    }
}
