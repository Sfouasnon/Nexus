import Foundation
import Network
import Observation
import dnssd

/// Finds HyperDecks on the local network over Bonjour.
///
/// HyperDecks advertise their control port as `_hyperdeck_ctrl._tcp` (the same service
/// Companion's HyperDeck module looks for). Discovery only fills in names and addresses:
/// control still goes over TCP 9993 through `HyperDeckClient`, and a deck can always be
/// added by IP when Bonjour doesn't reach it (another subnet, multicast blocked).
///
/// Addresses are resolved with the system's DNS-SD resolver (service -> host name ->
/// IPv4), which sends nothing to the deck, so it never takes one of its TCP slots. A
/// UDP-path lookup was tried first and never resolved the rig's decks on another subnet.
@MainActor @Observable
public final class DeckBrowser {
    nonisolated public static let serviceType = "_hyperdeck_ctrl._tcp"

    public struct Found: Identifiable, Hashable, Sendable {
        /// The Bonjour service name, usually the deck's name or model.
        public let name: String
        /// IPv4 address, once resolved.
        public var host: String?
        public var port: UInt16?
        public var id: String { name }

        public init(name: String, host: String? = nil, port: UInt16? = nil) {
            self.name = name
            self.host = host
            self.port = port
        }
    }

    public private(set) var found: [Found] = []
    public private(set) var isBrowsing = false
    /// Why browsing isn't working, e.g. local network access was refused.
    public private(set) var problem: String?

    @ObservationIgnored private let serviceType: String
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var resolvers: [String: Resolution] = [:]
    @ObservationIgnored private var isDemo = false

    public init(serviceType: String = DeckBrowser.serviceType) {
        self.serviceType = serviceType
    }

    public func start() {
        guard browser == nil, !isDemo else { return }
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: "local."), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.browserState(state) }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.update(results) }
        }
        self.browser = browser
        isBrowsing = true
        browser.start(queue: .main)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        resolvers.values.forEach { $0.cancel() }
        resolvers.removeAll()
        isBrowsing = false
    }

    /// Decks found on the network that aren't in `library` yet (matched by address).
    public func notYetAdded(to library: DeckLibrary) -> [Found] {
        let known = Set(library.decks.map { $0.host.trimmingCharacters(in: .whitespaces) })
        return found.filter { $0.host.map { !known.contains($0) } ?? true }
    }

    // MARK: - Browsing

    private func browserState(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            problem = nil
        case .waiting(let error), .failed(let error):
            problem = Self.describe(error)
            if case .failed = state {
                browser = nil
                isBrowsing = false
            }
        case .cancelled:
            isBrowsing = false
        default:
            break
        }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var next: [Found] = []
        var live = Set<String>()
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            live.insert(name)
            let previous = found.first { $0.name == name }
            next.append(previous ?? Found(name: name))
            if previous?.host == nil, resolvers[name] == nil {
                resolve(name: name, type: type, domain: domain)
            }
        }
        for (name, connection) in resolvers where !live.contains(name) {
            connection.cancel()
            resolvers[name] = nil
        }
        found = next.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func resolve(name: String, type: String, domain: String) {
        let resolution = Resolution(name: name, browser: self)
        let context = Unmanaged.passUnretained(resolution).toOpaque()
        var ref: DNSServiceRef?
        let error = DNSServiceResolve(&ref, 0, 0, name, type, domain, { _, _, _, code, _, hostTarget, port, _, _, context in
            guard code == 0, let context, let hostTarget else { return }
            let resolution = Unmanaged<Resolution>.fromOpaque(context).takeUnretainedValue()
            let host = String(cString: hostTarget)
            let port = UInt16(bigEndian: port)
            MainActor.assumeIsolated {
                resolution.browser?.resolved(name: resolution.name, hostTarget: host, port: port)
            }
        }, context)
        guard error == 0, let ref else { return }
        resolution.ref = ref
        resolvers[name] = resolution
        DNSServiceSetDispatchQueue(ref, .main)
    }

    private func resolved(name: String, hostTarget: String, port: UInt16) {
        resolvers[name]?.cancel()
        resolvers[name] = nil
        // getaddrinfo can block on a cold cache; keep it off the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let host = Self.ipv4(for: hostTarget) ?? Self.withoutTrailingDot(hostTarget)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.setAddress(name: name, host: host, port: port) }
            }
        }
    }

    private func setAddress(name: String, host: String, port: UInt16) {
        guard let index = found.firstIndex(where: { $0.name == name }) else { return }
        found[index].host = host
        found[index].port = port
    }

    /// The first IPv4 address for a host name such as `hyprdk1.local.`.
    nonisolated static func ipv4(for hostName: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostName, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        guard let address = first.pointee.ai_addr else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
            var inAddress = pointer.pointee.sin_addr
            _ = inet_ntop(AF_INET, &inAddress, &buffer, socklen_t(INET_ADDRSTRLEN))
        }
        let text = String(cString: buffer)
        return text.isEmpty ? nil : text
    }

    nonisolated static func withoutTrailingDot(_ host: String) -> String {
        host.hasSuffix(".") ? String(host.dropLast()) : host
    }

    static func describe(_ error: NWError) -> String {
        if case let .dns(code) = error, code == -65555 { // kDNSServiceErr_NoAuth
            return "Local network access is off for this app. Turn it on in System Settings › Privacy & Security › Local Network, or add decks by IP."
        }
        return "Can't search the network for HyperDecks (\(error)). Decks can still be added by IP."
    }
}

/// One DNS-SD resolve in flight. Its reference must be deallocated to stop it.
private final class Resolution {
    let name: String
    weak var browser: DeckBrowser?
    var ref: DNSServiceRef?

    init(name: String, browser: DeckBrowser) {
        self.name = name
        self.browser = browser
    }

    func cancel() {
        if let ref { DNSServiceRefDeallocate(ref) }
        ref = nil
    }
}

// MARK: - Demo

extension DeckBrowser {
    /// A browser that shows `found` and never touches the network.
    public static func demo(_ found: [Found]) -> DeckBrowser {
        let browser = DeckBrowser()
        browser.isDemo = true
        browser.found = found
        browser.isBrowsing = true
        return browser
    }
}
