import SwiftUI

/// The tabs of the Rig State sheet. Devices, Signal flow and Cables draw a `RigMap`;
/// Drift and JSON are the text the sheet always had.
enum RigTab: String, CaseIterable, Identifiable {
    case devices = "Devices"
    case flow = "Signal flow"
    case cables = "Cables"
    case drift = "Drift"
    case json = "JSON"
    var id: String { rawValue }
}

private enum RigStyle {
    static let drift = Color.orange
    static let cable = Color.accentColor
    static let panel = Color.white.opacity(0.05)
    static let line = Color.white.opacity(0.08)
}

/// A port name as the device shows it: bold when someone set it, grey for a default label.
private struct NameText: View {
    var name: RigMap.Name
    var body: some View {
        switch name {
        case .named(let s): Text(s).fontWeight(.semibold)
        case .factory(let s): Text(s).foregroundStyle(.secondary)
        case .project(let s): Text(s)
        case .notRead: Text("not read").foregroundStyle(.tertiary).italic()
        case .offline: Text("offline").foregroundStyle(.red.opacity(0.8)).italic()
        }
    }
}

/// "● want X" beside a value that differs from the project.
private struct DriftText: View {
    var want: String?
    var body: some View {
        if let want { Text("● \(want)").foregroundStyle(RigStyle.drift).help("A reset to this project would set \(want)") }
    }
}

// MARK: - Cables

struct RigCablesView: View {
    let map: RigMap
    @Bindable var model: RigStateModel
    @State private var onlyIssues = false
    /// Groups opened or closed by hand; small groups start open, big ones closed.
    @State private var toggled: Set<String> = []
    @State private var rejected: Set<String> = []
    @State private var newFrom = ""
    @State private var newTo = ""

    var body: some View {
        let groups = map.cables
        let all = groups.flatMap(\.cables)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 24) {
                stat("\(all.count)", "cables")
                stat("\(all.filter { $0.verdict == .differ }.count)", "with two names", RigStyle.drift)
                stat("\(all.filter { $0.verdict == .unknown }.count)", "one end not read")
                stat("\(all.filter { model.traced.contains($0.id) }.count) of \(all.count)", "traced", .green)
                Spacer()
                Toggle("Only cables to check", isOn: $onlyIssues).toggleStyle(.switch)
            }
            Text("One row per cable in the rig and project files. Sender and receiver are the names each device shows; the project columns are what a reset would set. Tick a cable once you've traced it on the rig.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                    if model.project.isEmpty {
                        Text("No project chosen, so Nexus only knows the open tabs and no cables. Pick a project to see its rig's cabling.")
                            .foregroundStyle(.secondary).padding(.vertical, 8)
                    } else {
                        if groups.isEmpty {
                            Text("This rig's file has no cable map yet. A rig made with Capture as New Rig records the devices only, so Nexus doesn't know which output feeds which input. Add the cables below: Nexus can guess some from the names, and you can add the rest by hand.")
                                .foregroundStyle(.secondary).padding(.vertical, 8)
                        }
                        suggestions
                        addCable
                    }
                    ForEach(groups) { group in
                        let rows = group.cables.filter { !onlyIssues || $0.verdict == .differ || $0.verdict == .unnamed }
                        if !rows.isEmpty {
                            DisclosureGroup(isExpanded: Binding(
                                get: { (rows.count <= 12) != toggled.contains(group.id) },
                                set: { _ in if toggled.contains(group.id) { toggled.remove(group.id) } else { toggled.insert(group.id) } })) {
                                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                                    GridRow {
                                        Text("Traced"); Text("From"); Text("Sender calls it"); Text("")
                                        Text("To"); Text("Receiver calls it"); Text("Project calls them"); Text("Names"); Text("Evidence")
                                    }
                                    .font(.caption).foregroundStyle(.secondary)
                                    ForEach(rows) { c in
                                        GridRow {
                                            Toggle("", isOn: Binding(get: { model.traced.contains(c.id) },
                                                                     set: { _ in model.toggleTraced(c.id) }))
                                                .labelsHidden().toggleStyle(.checkbox)
                                                .help("Traced on the rig")
                                            Text(c.srcLabel).foregroundStyle(.secondary)
                                            NameText(name: c.srcName)
                                            Image(systemName: "arrow.right").foregroundStyle(RigStyle.cable)
                                            Text(c.dstLabel).foregroundStyle(.secondary)
                                            NameText(name: c.dstName)
                                            Text(projectText(c)).foregroundStyle(.secondary)
                                            verdict(c.verdict)
                                            Text(c.evidence).foregroundStyle(.tertiary)
                                        }
                                        .font(.callout)
                                        .contextMenu {
                                            Button("Remove from the rig file") { model.removeCable(src: c.src, dst: c.dst) }
                                                .disabled(!model.canEditRigWires)
                                        }
                                    }
                                }
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } label: {
                                Text("\(group.title)  (\(rows.count))").font(.headline)
                            }
                            .padding(.vertical, 4)
                            Divider()
                        }
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    /// Cables the names imply: tick off the wrong ones, add the rest in one go.
    @ViewBuilder private var suggestions: some View {
        let guesses = map.suggestedCables.filter { !rejected.contains($0.id) }
        if !guesses.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Cables the names suggest (\(guesses.count))").font(.headline)
                Text("Guesses from what the devices are called. Remove any that are wrong, then add the rest. They go into the rig file as evidence “named” until you trace them.")
                    .font(.caption).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    ForEach(guesses) { g in
                        GridRow {
                            Text(g.srcLabel)
                            Image(systemName: "arrow.right").foregroundStyle(RigStyle.cable)
                            Text(g.dstLabel)
                            Text(g.why).foregroundStyle(.secondary)
                            Button("Not this one") { rejected.insert(g.id) }.buttonStyle(.link)
                        }
                        .font(.callout)
                    }
                }
                Button("Add \(guesses.count) cable\(guesses.count == 1 ? "" : "s") to the rig") {
                    model.addCables(guesses.map { (src: $0.src, dst: $0.dst, evidence: "named") })
                }
                .disabled(!model.canEditRigWires)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RigStyle.panel, in: RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 8)
        }
    }

    /// Pick an output and the input its cable lands on.
    @ViewBuilder private var addCable: some View {
        let used = Set(map.cables.flatMap(\.cables).map(\.dst))
        HStack(spacing: 8) {
            Text("Add a cable").font(.headline)
            Picker("From", selection: $newFrom) {
                Text("Choose an output").tag("")
                ForEach(map.cableSources, id: \.self) { p in Text(portMenuText(p)).tag(p) }
            }
            .frame(maxWidth: 320)
            Image(systemName: "arrow.right").foregroundStyle(RigStyle.cable)
            Picker("To", selection: $newTo) {
                Text("Choose an input").tag("")
                ForEach(map.cableDestinations.filter { !used.contains($0) }, id: \.self) { p in Text(portMenuText(p)).tag(p) }
            }
            .frame(maxWidth: 320)
            Button("Add") {
                model.addCables([(src: newFrom, dst: newTo, evidence: "declared")])
                newFrom = ""; newTo = ""
            }
            .disabled(newFrom.isEmpty || newTo.isEmpty || !model.canEditRigWires)
            Spacer()
        }
        .padding(.bottom, 8)
        if !model.canEditRigWires {
            Text("This rig file was written by hand, so add cables under `wires:` in rigs/\(model.rig ?? "<rig>").yaml.")
                .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
        }
    }

    private func portMenuText(_ port: String) -> String {
        let label = map.label(port)
        guard let n = map.liveName(port).known, n != label else { return label }
        return "\(label) “\(n)”"
    }

    private func projectText(_ c: RigMap.Cable) -> String {
        switch (c.srcProject, c.dstProject) {
        case let (a?, b?) where RigMap.normalized(a) == RigMap.normalized(b): return a
        case let (a?, b?): return "\(a) / \(b)"
        case let (a?, nil): return a
        case let (nil, b?): return b
        default: return "—"
        }
    }

    private func verdict(_ v: RigMap.Verdict) -> some View {
        let color: Color = v == .match ? .green : v == .differ ? RigStyle.drift : .secondary
        let text = v == .match ? "✓ match" : v == .differ ? "● two names" : v.rawValue
        return Text(text).foregroundStyle(color).fontWeight(v == .differ ? .semibold : .regular)
    }

    private func stat(_ value: String, _ label: String, _ color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.title2.bold()).foregroundStyle(color)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Signal flow

struct RigFlowView: View {
    let map: RigMap
    @State private var acrossOnly = true

    var body: some View {
        let all = map.chains
        let anyAcross = all.contains { $0.crossesDevices }
        let chains = all.filter { !acrossOnly || !anyAcross || $0.crossesDevices }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(anyAcross ? "Each signal traced back from where it ends to where it starts."
                     : "No cables between devices in this rig's file yet, so each signal stops at its own device. Add cables in the Cables tab.")
                    .font(.callout).foregroundStyle(anyAcross ? Color.secondary : RigStyle.drift)
                Spacer()
                Label("cable", systemImage: "arrow.right").foregroundStyle(RigStyle.cable).font(.caption)
                Label("route inside a device", systemImage: "arrow.right").foregroundStyle(.secondary).font(.caption)
                Toggle("Only signals that cross devices", isOn: $acrossOnly).toggleStyle(.switch).disabled(!anyAcross)
            }
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(chains) { chain in
                        ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(chain.hops) { hop in
                                HopCard(hop: hop)
                                if let link = hop.link {
                                    Image(systemName: "arrow.right")
                                        .foregroundStyle(link == .cable ? RigStyle.cable : Color.secondary)
                                        .help(link == .cable ? "Cable" : "Route inside the device")
                                        .frame(width: 22)
                                }
                            }
                        }
                        }
                    }
                    if chains.isEmpty {
                        Text("Nothing to trace yet: read the rig with a project chosen.").foregroundStyle(.secondary)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct HopCard: View {
    let hop: RigMap.Hop
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(hop.label).font(.caption).foregroundStyle(.secondary)
            if hop.name.known != hop.label { NameText(name: hop.name).font(.callout) }
            if let p = hop.project, p != hop.name.known, p != hop.label {
                Text("project: \(p)").font(.caption).foregroundStyle(.tertiary)
            }
            DriftText(want: hop.drift).font(.caption)
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .frame(width: 190, alignment: .leading)
        .background(hop.drift != nil ? Color.orange.opacity(0.12) : RigStyle.panel, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(hop.drift != nil ? Color.orange.opacity(0.5) : RigStyle.line))
    }
}

// MARK: - Devices

struct RigDevicesView: View {
    let map: RigMap
    @State private var selection: String?

    var body: some View {
        let devices = map.devices
        HStack(alignment: .top, spacing: 0) {
            List(devices, selection: $selection) { d in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Circle().fill(d.control != nil ? Color.gray : d.online ? Color.green : Color.red).frame(width: 8, height: 8)
                        Text(d.label).fontWeight(.semibold)
                        Spacer()
                        if d.driftCount > 0 {
                            Text("\(d.driftCount)").font(.caption.bold()).padding(.horizontal, 6)
                                .background(RigStyle.drift, in: Capsule()).foregroundStyle(.black)
                        }
                    }
                    Text([d.id, d.address, d.standard].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .tag(d.id)
            }
            .frame(width: 230)
            Divider()
            ScrollView {
                if let id = selection ?? devices.first?.id, let d = devices.first(where: { $0.id == id }) {
                    DeviceDetail(map: map, device: d).padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
    }
}

private struct DeviceDetail: View {
    let map: RigMap
    let device: RigMap.DeviceSummary
    @State private var allOutputs = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(device.label).font(.title2.bold())
                Text([device.id, device.address].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
                if let s = device.standard { Text(s).foregroundStyle(device.standardDrift == nil ? .green : RigStyle.drift) }
                DriftText(want: device.standardDrift)
                Spacer()
            }
            if let control = device.control {
                Text(control).foregroundStyle(.secondary)
            } else if !device.online {
                Text("Offline or no tab, so nothing was read from it.").foregroundStyle(.secondary)
            }
            switch device.driver ?? "" {
            case "videohub": router
            case "atem": atem
            case "hyperdeck": deck
            default: EmptyView()
            }
        }
    }

    // Videohub: outputs, what's routed to each, and what feeds that input.
    @ViewBuilder private var router: some View {
        let rows = map.routerRows(device.id)
        let shown = allOutputs ? rows : rows.filter(\.notable)
        HStack {
            Text(allOutputs ? "All \(rows.count) outputs."
                 : "\(shown.count) of \(rows.count) outputs: renamed, not one-to-one, fed over a cable, or the project wants something else. The rest are default labels routed one-to-one.")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Picker("", selection: $allOutputs) {
                Text("Changed only").tag(false)
                Text("All outputs").tag(true)
            }
            .pickerStyle(.segmented).frame(width: 220).labelsHidden()
        }
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                Text("Out"); Text("Output label"); Text("Project"); Text("Routed from"); Text("Input label"); Text("What feeds that input")
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(shown) { r in
                GridRow {
                    Text("\(r.number)").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) { NameText(name: r.outputName); DriftText(want: r.outputDrift).font(.caption) }
                    Text(r.outputProject ?? "").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.input.flatMap { Topology.splitPort($0).map { "← In \($0.number)" } } ?? "—")
                        DriftText(want: r.routeDrift).font(.caption)
                    }
                    if let n = r.inputName { NameText(name: n) } else { Text("") }
                    Text(r.feed ?? "").foregroundStyle(.secondary)
                }
                .font(.callout)
                Divider().opacity(0.4)
            }
        }
    }

    // ATEM: auxes with name, source and cable; inputs with what feeds them; multiviews.
    @ViewBuilder private var atem: some View {
        let auxes = map.auxRows(device.id)
        if !auxes.isEmpty {
            Text("Aux outputs").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(auxes) { a in
                    let drifts = a.nameDrift != nil || a.sourceDrift != nil
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Aux \(a.number)").font(.caption).foregroundStyle(.secondary)
                        NameText(name: a.name)
                        DriftText(want: a.nameDrift).font(.caption)
                        if let s = a.sourceLabel {
                            Text("← " + s + (a.sourceName.map { $0 == s ? "" : " · \($0)" } ?? "")).font(.caption)
                        }
                        DriftText(want: a.sourceDrift.map { "source \($0)" }).font(.caption)
                        ForEach(a.goesTo, id: \.self) { Text("→ \($0)").font(.caption).foregroundStyle(RigStyle.cable) }
                        if let p = a.pinned { Text("pinned to \(p)").font(.caption).foregroundStyle(.tertiary) }
                    }
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(drifts ? Color.orange.opacity(0.12) : RigStyle.panel, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(drifts ? Color.orange.opacity(0.5) : RigStyle.line))
                }
            }
        }
        let inputs = map.inputRows(device.id).filter { r in
            if case .notRead = r.name, r.fedBy == nil { return false }
            return true
        }
        if !inputs.isEmpty {
            Text("Inputs").font(.headline)
            Text("Read only: Nexus shows ATEM input names but doesn't set them yet.").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 6)], alignment: .leading, spacing: 4) {
                ForEach(inputs) { r in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("In \(r.number)").font(.caption).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                        VStack(alignment: .leading, spacing: 0) {
                            NameText(name: r.name).font(.callout)
                            if let f = r.fedBy { Text("← \(f)").font(.caption).foregroundStyle(RigStyle.cable) }
                        }
                    }
                }
            }
        }
        let mvs = map.multiviews(device.id)
        if !mvs.isEmpty {
            Text("Multiviews").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(mvs) { mv in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(map.label(mv.port)).fontWeight(.semibold)
                            if let l = mv.layout { Text("layout \(l)").foregroundStyle(.secondary) }
                            DriftText(want: mv.layoutDrift.map { "layout \($0)" })
                        }
                        .font(.callout)
                        ForEach(mv.goesTo, id: \.self) { Text("→ \($0)").font(.caption).foregroundStyle(RigStyle.cable) }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 4), spacing: 3) {
                            ForEach(mv.windows) { w in
                                VStack(spacing: 1) {
                                    Text(w.label).font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                                    if let d = w.drift { Text("● \(d)").font(.caption2).foregroundStyle(RigStyle.drift).lineLimit(1) }
                                }
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 3))
                            }
                        }
                    }
                    .padding(10)
                    .background(RigStyle.panel, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    // HyperDeck: what feeds the record input, and the settings Nexus reads.
    @ViewBuilder private var deck: some View {
        let hops = map.trace("\(device.id).in1").dropLast()
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("Record input fed by").foregroundStyle(.secondary)
                if hops.isEmpty { Text("no cable in the rig file") }
                ForEach(Array(hops.reversed())) { h in
                    Text(h.label + (h.name.known.map { $0 == h.label ? "" : " “\($0)”" } ?? "")).fontWeight(.semibold)
                    if h.id != hops.first?.id { Text("←").foregroundStyle(.secondary) }
                }
            }
            .font(.callout)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(map.settings(device.id)) { s in
                    GridRow {
                        Text(s.key.capitalized).foregroundStyle(.secondary)
                        Text(s.value)
                        DriftText(want: s.drift)
                    }
                    .font(.callout)
                }
            }
        }
        .padding(12)
        .background(RigStyle.panel, in: RoundedRectangle(cornerRadius: 8))
    }
}
