import Foundation
import Observation

/// One HyperDeck tab in Nexus. Wraps HyperDeck CNTRL's `DeckStore` (Sources/HyperDeck/Kit)
/// and keeps the tab's name, address and record lock in the same UserDefaults suite the old
/// Nexus deck panel used, so saved decks carry over.
@MainActor @Observable
final class HyperDeckSession: Identifiable {
    let id: String
    let deck: DeckStore
    @ObservationIgnored private let defaults: UserDefaults

    init(id: String, number: Int, demo: Bool) {
        self.id = id
        defaults = UserDefaults(suiteName: "com.local.nexus-control.hyperdeck.\(id)")!
        let name = defaults.string(forKey: "name") ?? "HyperDeck \(number)"
        let host = defaults.string(forKey: "host") ?? ""
        if demo {
            deck = DeckStore.demo(name: name, host: host.isEmpty ? "172.20.114.18\(3 + number)" : host)
        } else {
            // Each connection takes one of the deck's client slots on TCP 9993, which
            // REDConductor and Companion also need. So a deck connects at launch only if it
            // was connected (Connect pressed) and not Disconnected since, like the ATEM and
            // Videohub tabs.
            deck = DeckStore(name: name, host: host, recordLocked: defaults.bool(forKey: "recordLocked"))
            if defaults.bool(forKey: "autoConnect"), !host.trimmingCharacters(in: .whitespaces).isEmpty {
                deck.connect()
            }
        }
    }

    var name: String { deck.name }
    var host: String { deck.host }

    /// Tab and log status. "Connected" and "Demo" colour the tab dot.
    var statusText: String {
        if deck.isDemo { return "Demo" }
        switch deck.connection {
        case .connected: return "Connected"
        case .connecting: return "Connecting"
        case .refused: return "Refused"
        case .offline: return "Offline"
        }
    }

    /// The deck's latest error or refusal, for the troubleshooting log.
    var message: String { deck.lastError ?? "" }

    /// Called by the deck view after the name, address or record lock changes.
    func save() {
        defaults.set(deck.name, forKey: "name")
        defaults.set(deck.host, forKey: "host")
        defaults.set(deck.recordLocked, forKey: "recordLocked")
    }

    func disconnect() { deck.disconnect() }

    /// Remembers Connect (true) or Disconnect (false) for the next launch.
    func setAutoConnect(_ on: Bool) { defaults.set(on, forKey: "autoConnect") }
}
