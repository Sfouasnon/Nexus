import AppKit
import Observation

/// App side of CompanionRouting project loading (board #21, Phase 1). See CompanionRouting.swift.
@MainActor @Observable
final class CompanionProjects {
    enum Phase: Equatable {
        case idle
        case loading(String)
        case done(String)
        case failed(String)
    }

    private(set) var projects: [CRProject] = []
    private(set) var listError: String?
    private(set) var listing = false
    private(set) var phase: Phase = .idle
    /// The selected project's pages, for checking before a load.
    enum PreviewState: Equatable {
        case none
        case loading(String)
        case ready(String, CRPreview)
        case unavailable(String, String)
    }
    private(set) var preview: PreviewState = .none
    /// What is on ShowConsole's own Stream Decks and iPads. nil: no ShowConsole surfaces
    /// (an older build, or not answering), so Push to surfaces stays hidden.
    private(set) var deck: CRDeckStatus?
    /// Bumped when the link changes, so the sheet re-reads it.
    private(set) var linkToken = 0

    @ObservationIgnored private let isLiveCheck: () -> Bool
    @ObservationIgnored private let showID: () -> String?
    @ObservationIgnored private let links: CRLinkStore
    @ObservationIgnored private let defaults: UserDefaults

    init(isLive: @escaping () -> Bool, showID: @escaping () -> String?,
         links: CRLinkStore? = nil,
         defaults: UserDefaults = .standard) {
        self.isLiveCheck = isLive
        self.showID = showID
        self.links = links ?? CRLinkStore(url: SurfaceController.supportDir.appendingPathComponent("companion-links.json"))
        self.defaults = defaults
    }

    var endpoints: CREndpoints { CREndpoints.from(defaults) }
    var isLive: Bool { isLiveCheck() }

    /// The Stream Deck v2 project that's open (or was last), else "default".
    var show: String {
        if let id = showID(), !id.isEmpty { return id }
        if let id = defaults.string(forKey: "nexus.surface.project"), !id.isEmpty { return id }
        return "default"
    }

    var linked: CRLinkStore.Link? {
        _ = linkToken
        return links.link(for: show)
    }

    var busy: Bool { if case .loading = phase { true } else { false } }

    func setAddresses(companionRouting: String, companion: String) {
        defaults.set(companionRouting.trimmingCharacters(in: .whitespaces), forKey: "nexus.companionRouting.url")
        defaults.set(companion.trimmingCharacters(in: .whitespaces), forKey: "nexus.companion.address")
        refresh()
    }

    func refresh() {
        listing = true
        preview = .none
        let client = CRClient(endpoints: endpoints)
        Task {
            do {
                let list = try await client.listProjects()
                projects = list
                listError = list.isEmpty ? "CompanionRouting has no saved projects." : nil
            } catch {
                projects = []
                listError = "\(error)"
            }
            listing = false
        }
        refreshDeck()
    }

    func refreshDeck() {
        let client = CRClient(endpoints: endpoints)
        Task { deck = try? await client.deckStatus() }
    }

    /// Puts the project on ShowConsole's Stream Decks and iPads, replacing what is there.
    /// Companion isn't touched. Refused while Show Is Live: ShowConsole doesn't refuse it,
    /// and the surfaces drop out briefly while the project changes.
    func pushToSurfaces(_ project: CRProject) {
        guard !busy else { return }
        guard !isLive else {
            phase = .failed("Show Is Live is on, so nothing was pushed to the surfaces. Turn it off first.")
            return
        }
        let client = CRClient(endpoints: endpoints)
        let replaced = deck?.buildName
        phase = .loading("Pushing \(project.name) to the Stream Decks and iPads…")
        NexusLog.shared.info("ShowConsole: push to surfaces \(project.path), replacing \(replaced ?? "nothing")")
        let path = project.path
        let name = project.name
        Task {
            do {
                let result = try await client.pushToSurfaces(
                    path: path,
                    isLive: { await MainActor.run { [weak self] in self?.isLive ?? true } })
                if result.pushed {
                    var text = "\(result.name) is on ShowConsole's Stream Decks and iPads"
                    if let replaced, replaced != result.name { text += " in place of \(replaced). To undo, push \(replaced) again" }
                    phase = .done(text + ".")
                } else {
                    phase = .done("\(result.name) was already on the surfaces, so nothing changed.")
                }
                NexusLog.shared.info("ShowConsole: pushed \(path) (changed: \(result.pushed))")
            } catch {
                phase = .failed("\(name) wasn't pushed. \(error)")
                NexusLog.shared.warn("ShowConsole: push failed for \(path): \(error)")
            }
            refreshDeck()
        }
    }

    /// Records that this show uses the project's file. Nexus keeps the path, never a copy.
    func link(_ project: CRProject) {
        do {
            try links.setLink(.init(path: project.path, name: project.name,
                                    linkedAt: ISO8601DateFormatter().string(from: Date())), for: show)
            linkToken &+= 1
            NexusLog.shared.info("CompanionRouting: show \(show) linked to \(project.path)")
        } catch {
            phase = .failed("Couldn't save the link: \(error.localizedDescription)")
        }
    }

    func unlink() {
        try? links.setLink(nil, for: show)
        linkToken &+= 1
    }

    /// Default path: CompanionRouting opens the project on its Layout page for review.
    func openInCompanionRouting(_ project: CRProject) {
        link(project)
        let url = endpoints.openInBrowserURL(path: project.path)
        NexusLog.shared.info("CompanionRouting: opening \(url.absoluteString)")
        if NSWorkspace.shared.open(url) {
            phase = .done("Opened \(project.name) in CompanionRouting. Check the Layout page there, then press Send everything.")
        } else {
            phase = .failed("Couldn't open \(url.absoluteString) in the browser.")
        }
    }

    /// Last-minute path: straight to Companion, no review. Refused while Show Is Live.
    func loadAsIs(_ project: CRProject) {
        guard !busy else { return }
        guard !isLive else {
            phase = .failed(CRError.showLive.description)
            return
        }
        link(project)
        let client = CRClient(endpoints: endpoints)
        let companion = endpoints.companion
        phase = .loading("Loading \(project.name) into Companion…")
        NexusLog.shared.info("CompanionRouting: load as is \(project.path) -> Companion \(companion)")
        let path = project.path
        let name = project.name
        Task {
            do {
                let result = try await client.loadAsIs(
                    path: path,
                    isLive: { await MainActor.run { [weak self] in self?.isLive ?? true } })
                var text = "\(result.name) is loaded in Companion"
                text += result.companionVersion.map { " \($0)" } ?? ""
                text += " at \(companion)."
                if let page = result.firstPage { text += " Its pages start at \(page)." }
                if let backup = result.backup {
                    text += " Companion's previous setup was saved as \"\(backup)\"; Put back what was there in CompanionRouting undoes the load."
                }
                phase = .done(text)
                NexusLog.shared.info("CompanionRouting: loaded \(path), backup \(result.backup ?? "none")")
            } catch {
                phase = .failed("\(name) wasn't loaded. \(error)")
                NexusLog.shared.warn("CompanionRouting: load failed for \(path): \(error)")
            }
        }
    }

    func clearPhase() { if !busy { phase = .idle } }

    /// Asks CompanionRouting for the project's pages. Nothing goes to Companion.
    func loadPreview(_ project: CRProject?) {
        guard let project else { preview = .none; return }
        if case .ready(let p, _) = preview, p == project.path { return }
        if case .loading(let p) = preview, p == project.path { return }
        preview = .loading(project.path)
        let client = CRClient(endpoints: endpoints)
        let path = project.path
        Task {
            let next: PreviewState
            do {
                next = .ready(path, try await client.preview(path: path))
            } catch CRError.refused(404, _) {
                next = .unavailable(path, "CompanionRouting at \(client.endpoints.base.absoluteString) answered \"not found\" for /api/nexus/preview, so it doesn't offer a preview yet (it needs CompanionRouting 1b24d97 or later). Open in CompanionRouting shows the pages there.")
            } catch CRError.refused(400, let why) {
                next = .unavailable(path, "CompanionRouting couldn't preview this project: \(why)")
            } catch {
                next = .unavailable(path, "No preview: \(error)")
            }
            // Keep only the answer for what is still selected.
            if case .loading(let p) = preview, p == path { preview = next }
        }
    }
}
