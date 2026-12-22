import SwiftUI

/// Pick a CompanionRouting project for this show and load it: "Open in CompanionRouting"
/// (default, review there), "Load as is" (straight to Companion, confirmed first), or
/// "Push to surfaces" (ShowConsole's own Stream Decks and iPads, confirmed first, shown only
/// when ShowConsole has surfaces).
struct CompanionProjectsSheet: View {
    @Bindable var model: CompanionProjects
    /// Ticks once a second so Show Is Live follows the Surface menu.
    let refreshToken: Int
    let onClose: () -> Void
    @State private var selection: String?
    @State private var confirmingLoad = false
    @State private var confirmingPush = false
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
                    model.loadPreview(selected)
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
                if let deck = model.deck, deck.available {
                    Text("·").foregroundStyle(.secondary)
                    Label(deck.buildName.map { "surfaces show \($0)" } ?? "surfaces empty",
                          systemImage: "rectangle.grid.3x2")
                        .font(.callout)
                        .foregroundStyle(deck.running ? Color.primary : .orange)
                        .help(deck.running ? "On ShowConsole's Stream Decks and iPads" : "ShowConsole's surfaces aren't running")
                        .accessibilityIdentifier("cr-surfaces")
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
                Label("Show Is Live: Load as is and Push to surfaces are off. Open in CompanionRouting still works for checking.",
                      systemImage: "dot.radiowaves.left.and.right")
                    .font(.callout.weight(.medium)).foregroundStyle(.red)
            }

            HStack(alignment: .top, spacing: 14) {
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
            .frame(width: 400)

            CRPreviewPanel(state: model.preview, selected: selected)
            }
            .onChange(of: selected?.path, initial: true) { model.loadPreview(selected) }

            status

            HStack {
                Text("CompanionRouting \(endpoints.base.host ?? "")\(endpoints.base.port.map { ":\($0)" } ?? "") · Companion \(endpoints.companion)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Close", action: onClose)
                if model.deck?.available == true {
                    Button("Push to surfaces…", role: .destructive) { confirmingPush = true }
                        .disabled(selected == nil || live || model.busy)
                        .help(live ? "Refused while Show Is Live" : "Put this project on ShowConsole's Stream Decks and iPads, without Companion")
                        .accessibilityIdentifier("cr-push-surfaces")
                }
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
        .frame(width: 1060, height: 600, alignment: .topLeading)
        .preferredColorScheme(.dark)
        .onAppear { model.clearPhase(); model.refresh() }
        // Screenshot tests pass -nexus.test.crSelect <name> (launch-argument domain, never saved).
        .onChange(of: model.projects) {
            if selection == nil, let name = UserDefaults.standard.string(forKey: "nexus.test.crSelect") {
                selection = model.projects.first { $0.name == name }?.path
            }
        }
        .confirmationDialog("Load \(selected?.name ?? "") as is?", isPresented: $confirmingLoad, titleVisibility: .visible) {
            Button("Send to Companion now", role: .destructive) {
                if let selected { model.loadAsIs(selected) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("CompanionRouting opens this project and does Send everything to Companion at \(endpoints.companion), with no review. That rebuilds every Companion button. CompanionRouting saves Companion's current setup first; Put back what was there undoes it. Routers, ATEMs and HyperDecks aren't touched.")
        }
        .confirmationDialog("Push \(selected?.name ?? "") to the surfaces?", isPresented: $confirmingPush, titleVisibility: .visible) {
            Button("Push to surfaces now", role: .destructive) {
                if let selected { model.pushToSurfaces(selected) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(pushMessage(model.deck?.buildName))
        }
    }

    private func pushMessage(_ replaced: String?) -> String {
        let what = replaced.map { "This replaces \($0) on ShowConsole's Stream Decks and iPads." }
            ?? "Nothing is on ShowConsole's Stream Decks and iPads yet."
        let undo = replaced.map { " To undo, push \($0) again." } ?? ""
        return what + " The surfaces drop out briefly while the project changes. Companion, routers, ATEMs and HyperDecks aren't touched." + undo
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

/// The selected project's pages as CompanionRouting would send them to Companion, so the
/// tech can check what Load as is sends. Read only.
struct CRPreviewPanel: View {
    let state: CompanionProjects.PreviewState
    let selected: CRProject?
    @State private var pageIndex = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch state {
            case .none:
                Text(selected == nil ? "Pick a project to see its pages." : "")
                    .font(.callout).foregroundStyle(.secondary)
            case .loading:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Asking CompanionRouting for the pages…") }
                    .font(.callout)
            case .unavailable(_, let why):
                Label(why, systemImage: "eye.slash").font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            case .ready(_, let preview):
                ready(preview)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.12)))
        .onChange(of: selected?.path) { pageIndex = 0 }
        .accessibilityIdentifier("cr-preview")
    }

    @ViewBuilder private func ready(_ preview: CRPreview) -> some View {
        Text(preview.name.isEmpty ? (selected?.name ?? "") : preview.name).font(.headline)
        HStack(spacing: 6) {
            let summary = preview.hardware + ["\(preview.pages.count) page\(preview.pages.count == 1 ? "" : "s")"]
            Text(summary.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            ForEach(Array(preview.groups.enumerated()), id: \.offset) { _, g in
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 2).fill(Color(crHex: g.color) ?? .gray).frame(width: 9, height: 9)
                    Text(g.name).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if preview.pages.isEmpty {
            Text("This project has no pages.").font(.callout).foregroundStyle(.secondary)
        } else {
            let index = min(pageIndex, preview.pages.count - 1)
            let page = preview.pages[index]
            CRPageGrid(page: page, labels: true)
                .aspectRatio(CGFloat(page.columns) / CGFloat(page.rows), contentMode: .fit)
            HStack {
                Button { pageIndex = max(0, index - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(index == 0)
                Spacer()
                Text("Page \(page.number)\(page.name.isEmpty ? "" : " · \(page.name)") (\(index + 1) of \(preview.pages.count))")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { pageIndex = min(preview.pages.count - 1, index + 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(index == preview.pages.count - 1)
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 6) {
                    ForEach(Array(preview.pages.enumerated()), id: \.offset) { i, p in
                        Button { pageIndex = i } label: {
                            VStack(spacing: 2) {
                                CRPageGrid(page: p, labels: false)
                                    .aspectRatio(CGFloat(p.columns) / CGFloat(p.rows), contentMode: .fit)
                                Text("\(p.number)").font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(3)
                            .overlay(RoundedRectangle(cornerRadius: 5)
                                .stroke(i == index ? Color.cyan : Color.white.opacity(0.15), lineWidth: i == index ? 2 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

/// One Companion page as a grid of buttons.
struct CRPageGrid: View {
    let page: CRPreview.Page
    let labels: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width / CGFloat(max(page.columns, 1))
            let h = geo.size.height / CGFloat(max(page.rows, 1))
            ZStack(alignment: .topLeading) {
                Color.black
                ForEach(Array(page.buttons.enumerated()), id: \.offset) { _, b in
                    if b.row < page.rows, b.column < page.columns {
                        let bg = Color(crHex: b.color) ?? Color(white: 0.12)
                        ZStack {
                            Rectangle().fill(bg)
                            if labels {
                                Text(b.text)
                                    .font(.system(size: max(7, min(h * 0.3, 15))))
                                    .foregroundStyle(Color(crHex: b.textColor) ?? .white)
                                    .multilineTextAlignment(.center)
                                    .minimumScaleFactor(0.4)
                                    .padding(2)
                            }
                        }
                        .frame(width: w - 1, height: h - 1)
                        .offset(x: CGFloat(b.column) * w, y: CGFloat(b.row) * h)
                        .help(b.text)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

extension Color {
    /// "#rrggbb" or "rrggbb"; nil otherwise.
    init?(crHex: String?) {
        guard var s = crHex?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }
}
