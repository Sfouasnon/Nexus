import Foundation
import Observation

/// The decks this app controls, saved between launches.
@MainActor @Observable
public final class DeckLibrary {
    public private(set) var decks: [DeckStore] = []

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private var isDemo = false

    struct Saved: Codable, Equatable {
        var id: UUID
        var name: String
        var host: String
        var recordLocked: Bool
    }

    public init(defaults: UserDefaults = .standard, key: String = "hyperdeckcntrl.decks") {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode([Saved].self, from: data) {
            decks = saved.map { DeckStore(id: $0.id, name: $0.name, host: $0.host, recordLocked: $0.recordLocked) }
        }
    }

    @discardableResult
    public func add(name: String? = nil, host: String = "") -> DeckStore {
        let deck = DeckStore(name: name ?? "HyperDeck \(decks.count + 1)", host: host)
        decks.append(deck)
        save()
        return deck
    }

    public func remove(_ deck: DeckStore) {
        deck.disconnect()
        decks.removeAll { $0.id == deck.id }
        save()
    }

    /// Connects every deck that has an address. Used on launch.
    public func connectAll() {
        for deck in decks where !deck.host.trimmingCharacters(in: .whitespaces).isEmpty { deck.connect() }
    }

    public func disconnectAll() {
        decks.forEach { $0.disconnect() }
    }

    /// Two sample decks, nothing saved or sent. HyperDeck 2 is recording from another client.
    public static func demo() -> DeckLibrary {
        let library = DeckLibrary(defaults: UserDefaults(suiteName: "hyperdeckcntrl.demo") ?? .standard, key: "demo")
        library.isDemo = true
        library.decks = [
            DeckStore.demo(name: "HyperDeck 1", host: "172.20.114.184"),
            DeckStore.demo(name: "HyperDeck 2", host: "172.20.114.185", recordingElsewhere: true),
        ]
        return library
    }

    public func save() {
        guard !isDemo else { return }
        let saved = decks.map { Saved(id: $0.id, name: $0.name, host: $0.host, recordLocked: $0.recordLocked) }
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: key) }
    }
}
