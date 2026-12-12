import SwiftUI

/// Pick a CompanionRouting project for this show and load it: "Open in CompanionRouting"
/// (default, review there) or "Load as is" (straight to Companion, confirmed first).
struct CompanionProjectsSheet: View {
    @Bindable var model: CompanionProjects
    /// Ticks once a second so Show Is Live follows the Surface menu.
    let refreshToken: Int
    let onClose: () -> Void
    @State private var selection: String?
    @State private var confirmingLoad = false
    @State private var editingAddresses = false
    @State private var crAddress = ""
    @State private var companionAddress = ""

    var body: some View {
        let _ = refreshToken
        let live = model.isLive
        let endpoints = model.endpoints
        let linked = model.linked
        let selected = model.projects.first { $0.path == (selection ?? linked?.path) && $0.readable }

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("CompanionRouting Projects", systemImage: "square.grid.3x2").font(.title2.bold())
                Spacer()
                Button {
                    model.refresh()
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(model.listing)
                    .accessibilityIdentifier("cr-refresh")
            }
            HStack(spacing: 6) {
                Text("Show: \(model.show)").font(.callout.weight(.semibold))
                Text("·").foregroundStyle(.secondary)
                if let linked {
                    Label("uses \(linked.name)", systemImage: "link").font(.callout)
                        .help(linked.path)
                } else {
                    Text("no project linked yet").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(editingAddresses ? "Hide addresses" : "Addresses…") {
                    crAddress = endpoints.base.absoluteString
                    companionAddress = endpoints.companion
                    editingAddresses.toggle()
                }
                .buttonStyle(.link)
            }
            if editingAddresses { addressEditor }

            if live {
                Label("Show Is Live: Load as is is off. Open in CompanionRouting still works for checking.",
                      systemImage: "dot.radiowaves.left.and.right")
                    .font(.callout.weight(.medium)).foregroundStyle(.red)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(model.projects) { project in
                        row(project, selected: project.path == selected?.path, linked: project.path == linked?.path)
                        Divider().opacity(0.4)
                    }
                    if model.listing && model.projects.isEmpty {
                        HStack { ProgressView().controlSize(.small); Text("Asking CompanionRouting…") }.padding(12)
                    } else if let error = model.listError {
                        Text(error).foregroundStyle(.orange).padding(12).textSelection(.enabled)
                    }
                }
            }
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))

            status

            HStack {
                Text("CompanionRouting \(endpoints.base.host ?? "")\(endpoints.base.port.map { ":\($0)" } ?? "") · Companion \(endpoints.companion)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Close", action: onClose)
                Button("Load as is…", role: .destructive) { confirmingLoad = true }
                    .disabled(selected == nil || live || model.busy)
                    .help(live ? "Refused while Show Is Live" : "Send this project straight to Companion, with no review")
                    .accessibilityIdentifier("cr-load-as-is")
                Button("Open in CompanionRouting") {
                    if let selected { model.openInCompanionRouting(selected) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil || model.busy)
                .accessibilityIdentifier("cr-open")
            }
        }
        .padding(24)
        .frame(width: 680, height: 540, alignment: .topLeading)
        .preferredColorScheme(.dark)
        .onAppear { model.clearPhase(); model.refresh() }
        .confirmationDialog("Load \(selected?.name ?? "") as is?", isPresented: $confirmingLoad, titleVisibility: .visible) {
            Button("Send to Companion now", role: .destructive) {
                if let selected { model.loadAsIs(selected) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("CompanionRouting opens this project and does Send everything to Companion at \(endpoints.companion), with no review. That rebuilds every Companion button. CompanionRouting saves Companion's current setup first; Put back what was there undoes it. Routers, ATEMs and HyperDecks aren't touched.")
        }
    }

    private func row(_ project: CRProject, selected: Bool, linked: Bool) -> some View {
        Button {
            selection = project.path
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? .cyan : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(project.name).font(.system(size: 13, weight: .semibold))
                        if linked { Image(systemName: "link").font(.caption).foregroundStyle(.cyan) }
                    }
                    Text(project.readable ? project.path : "CompanionRouting can't open this file. \(project.path)")
                        .font(.caption).foregroundStyle(project.readable ? Color.secondary : .orange)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    if let modified = project.modified {
                        Text(modified).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        if let steps = project.steps { Text("\(steps) step\(steps == 1 ? "" : "s")") }
                        if project.openAs != nil { Text("open in CompanionRouting") }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!project.readable)
        .accessibilityIdentifier("cr-project-\(project.name)")
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .idle:
            Text("Open in CompanionRouting shows the project on its Layout page to check, then you press Send everything there. Load as is skips that check, for a last-minute change.")
                .font(.callout).foregroundStyle(.secondary)
        case .loading(let text):
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text) }
        case .done(let text):
            Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(.green).textSelection(.enabled)
        case .failed(let text):
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
        }
    }

    private var addressEditor: some View {
        HStack(spacing: 8) {
            Text("CompanionRouting").font(.caption)
            TextField("http://127.0.0.1:8080", text: $crAddress).textFieldStyle(.roundedBorder).frame(width: 200)
            Text("Companion").font(.caption)
            TextField("127.0.0.1:8000", text: $companionAddress).textFieldStyle(.roundedBorder).frame(width: 140)
            Button("Save") {
                model.setAddresses(companionRouting: crAddress, companion: companionAddress)
                editingAddresses = false
            }
        }
    }
}
