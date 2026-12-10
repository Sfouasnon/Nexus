import Foundation
import Network

public enum HyperDeckConnectionState: Equatable, Sendable {
    case offline
    case connecting
    /// TCP is up and the deck greeted with `500 connection info`.
    case connected
    /// The deck answered `120 connection failed`, usually because its client limit is reached.
    /// The client retries slowly so it never fights REDConductor or Companion for a slot.
    case refused
}

public enum HyperDeckClientError: Error, Equatable, Sendable {
    /// The deck answered with a 1xx code.
    case failed(code: Int, text: String)
    case offline
    case timedOut
    /// The connection closed before the reply arrived.
    case connectionLost
}

public struct HyperDeckClientConfiguration: Equatable, Sendable {
    public var port: UInt16 = 9993
    public var reconnectAutomatically = true
    /// Seconds between pings. The deck's watchdog is set to three times this, so a
    /// client that vanishes frees its slot on the deck within that time.
    public var pingInterval: TimeInterval = 5
    public var commandTimeout: TimeInterval = 5
    /// Send `remote: override: true` after connecting. Off by default: a deck whose
    /// remote control was disabled on purpose answers `111`, and the app says so.
    public var overrideDisabledRemote = false
    public var notifyTopics: [HyperDeckCommand.NotifyTopic] = [
        .transport, .slot, .remote, .configuration, .displayTimecode, .clips,
    ]

    public init() {}
}

/// Reconnect delays. A refused connection (client limit) waits longer, because
/// another controller holds the slot and hammering the deck would not free it.
struct HyperDeckReconnectBackoff: Equatable, Sendable {
    static let delays: [TimeInterval] = [1, 2, 4, 8, 12]
    static let refusedDelay: TimeInterval = 30

    private(set) var attempt = 0

    mutating func nextDelay(refused: Bool) -> TimeInterval {
        defer { attempt += 1 }
        if refused { return Self.refusedDelay }
        return Self.delays[min(attempt, Self.delays.count - 1)]
    }

    mutating func reset() { attempt = 0 }
}

/// Owns one long-lived TCP connection to one HyperDeck.
///
/// - Every command gets exactly one reply: the deck answers commands in order, so
///   each 1xx/2xx response completes the oldest pending command. 5xx messages are
///   asynchronous and go to `messageHandler` instead.
/// - All Network.framework and parser state is confined to `queue`. Handlers are
///   called on that queue; the store hops to the main actor.
public final class HyperDeckClient: @unchecked Sendable {
    public typealias Completion = @Sendable (Result<HyperDeckResponse, HyperDeckClientError>) -> Void
    public typealias StateHandler = @Sendable (HyperDeckConnectionState) -> Void
    public typealias MessageHandler = @Sendable (HyperDeckResponse) -> Void
    public typealias ErrorHandler = @Sendable (String) -> Void

    private struct Pending {
        var command: HyperDeckCommand
        var completion: Completion?
        var sentAt: Date
    }

    private let queue: DispatchQueue
    private let stateHandler: StateHandler
    private let messageHandler: MessageHandler
    private let errorHandler: ErrorHandler

    private var configuration = HyperDeckClientConfiguration()
    private var host = ""
    private var connection: NWConnection?
    private var generation: UUID?
    private var parser = HyperDeckProtocolParser()
    private var greeted = false
    private var refused = false
    private var manuallyDisconnected = true
    private var backoff = HyperDeckReconnectBackoff()
    private var reconnectWorkItem: DispatchWorkItem?
    private var pingTimer: DispatchSourceTimer?
    private var lastReceive = Date.distantPast
    private var pending: [Pending] = []
    private var unsentBeforeGreeting: [Pending] = []

    public init(
        label: String = "hyperdeck",
        stateHandler: @escaping StateHandler,
        messageHandler: @escaping MessageHandler,
        errorHandler: @escaping ErrorHandler
    ) {
        queue = DispatchQueue(label: "com.hyperdeckcntrl.client.\(label)")
        self.stateHandler = stateHandler
        self.messageHandler = messageHandler
        self.errorHandler = errorHandler
    }

    public func connect(host: String, configuration: HyperDeckClientConfiguration = .init()) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async { [self] in
            self.host = trimmed
            self.configuration = configuration
            manuallyDisconnected = false
            backoff.reset()
            cancelReconnect()
            stopConnection(failPendingWith: .connectionLost)
            begin()
        }
    }

    public func disconnect() {
        queue.async { [self] in
            manuallyDisconnected = true
            cancelReconnect()
            stopConnection(failPendingWith: .offline)
            stateHandler(.offline)
        }
    }

    /// Sends a command. The completion receives the deck's reply, or why there was none.
    /// Commands sent while connecting wait for the deck's greeting.
    public func send(_ command: HyperDeckCommand, completion: Completion? = nil) {
        queue.async { [self] in
            let item = Pending(command: command, completion: completion, sentAt: Date())
            guard connection != nil, !manuallyDisconnected else {
                completion?(.failure(.offline))
                return
            }
            if greeted {
                write(item)
            } else {
                unsentBeforeGreeting.append(item)
            }
        }
    }

    // MARK: Connection

    private func begin() {
        guard !manuallyDisconnected, !host.isEmpty,
              let port = NWEndpoint.Port(rawValue: configuration.port) else { return }
        parser.reset()
        greeted = false
        refused = false
        let id = UUID()
        generation = id
        stateHandler(.connecting)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in self?.handle(state, id) }
        connection.start(queue: queue)
    }

    private func handle(_ state: NWConnection.State, _ id: UUID) {
        guard id == generation else { return }
        switch state {
        case .ready:
            lastReceive = Date()
            receive(id)
            // Not "connected" until the deck greets: a deck at its client limit
            // accepts TCP and then answers 120.
        case .waiting(let error):
            lost(id, Self.unreachable(host, error))
        case .failed(let error):
            lost(id, "Connection failed: \(error)")
        case .cancelled, .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    /// macOS Local Network privacy shows up as "network is down" / "no route to host"
    /// for a deck on the Mac's own subnet, even though the deck answers ping. Say so.
    static func unreachable(_ host: String, _ error: NWError) -> String {
        if case let .posix(code) = error, code == .ENETDOWN || code == .EHOSTUNREACH {
            return "Can't reach \(host) (\(code == .ENETDOWN ? "network is down" : "no route to host")). "
                + "If the deck answers ping, macOS is blocking this app: allow it in System Settings › "
                + "Privacy & Security › Local Network."
        }
        return "Can't reach \(host): \(error)"
    }

    private func receive(_ id: UUID) {
        guard id == generation, let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, id == self.generation else { return }
            if let data, !data.isEmpty {
                self.lastReceive = Date()
                for event in self.parser.feed(data) { self.handle(event) }
            }
            guard id == self.generation else { return }
            if let error {
                self.lost(id, "Connection lost: \(error)")
            } else if complete {
                for event in self.parser.finish() { self.handle(event) }
                self.lost(id, self.refused ? "Deck refused the connection (client limit reached)"
                                           : "The deck closed the connection")
            } else {
                self.receive(id)
            }
        }
    }

    private func handle(_ event: HyperDeckParserEvent) {
        switch event {
        case .malformed(let line):
            errorHandler("Unreadable line from deck: \(line)")
        case .response(let response):
            if response.code == HyperDeckCode.connectionFailed && !greeted {
                refused = true
                stateHandler(.refused)
                errorHandler("Deck refused the connection (120): its client limit is reached")
                return
            }
            if response.code == HyperDeckCode.connectionInfo {
                messageHandler(response)
                if !greeted { didGreet() }
                return
            }
            if response.category == .asynchronous {
                messageHandler(response)
                return
            }
            if response.code == HyperDeckCode.deckRebooting {
                errorHandler("Deck is rebooting after a configuration change")
            }
            guard !pending.isEmpty else {
                messageHandler(response)
                return
            }
            let item = pending.removeFirst()
            if response.code == HyperDeckCode.timelineEmpty,
               item.command.wireText == HyperDeckCommand.clipsGet.wireText {
                // Real decks answer `clips get` on an empty timeline with 107 instead of
                // an empty list. Report it as an empty clip list so the old one is cleared.
                let empty = HyperDeckResponse(code: HyperDeckCode.clipsInfo, text: "clips info",
                                              fields: [HyperDeckField("clip count", "0")])
                item.completion?(.success(empty))
                messageHandler(empty)
                return
            }
            if response.category == .failure {
                item.completion?(.failure(.failed(code: response.code, text: response.text)))
            } else {
                item.completion?(.success(response))
            }
            // Successful replies to queries (208, 202, ...) also update state.
            if response.category == .success, response.code != HyperDeckCode.ok {
                messageHandler(response)
            }
        }
    }

    private func didGreet() {
        greeted = true
        backoff.reset()
        stateHandler(.connected)
        var setup: [HyperDeckCommand] = []
        if configuration.overrideDisabledRemote { setup.append(.remoteOverride(true)) }
        setup.append(.notify(configuration.notifyTopics))
        setup.append(.watchdog(seconds: Int((configuration.pingInterval * 3).rounded(.up))))
        setup += [.deviceInfo, .remoteInfo, .transportInfo, .slotInfo(), .clipsGet, .configurationInfo]
        for command in setup {
            write(Pending(command: command, completion: { [weak self] result in
                if case .failure(let error) = result { self?.errorHandler("\(command.name) failed: \(error)") }
            }, sentAt: Date()))
        }
        let queued = unsentBeforeGreeting
        unsentBeforeGreeting = []
        queued.forEach(write)
        startPing()
    }

    private func write(_ item: Pending) {
        guard let connection, let id = generation else {
            item.completion?(.failure(.offline))
            return
        }
        var item = item
        item.sentAt = Date()
        pending.append(item)
        connection.send(content: item.command.wireData, completion: .contentProcessed { [weak self] error in
            guard let self, let error, id == self.generation else { return }
            self.lost(id, "Send failed: \(error)")
        })
    }

    private func startPing() {
        stopPing()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = configuration.pingInterval
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(250))
        let id = generation
        timer.setEventHandler { [weak self] in
            guard let self, let id, id == self.generation else { return }
            let now = Date()
            if let oldest = self.pending.first, now.timeIntervalSince(oldest.sentAt) > self.configuration.commandTimeout {
                self.lost(id, "Deck stopped answering (\(oldest.command.name))")
                return
            }
            if now.timeIntervalSince(self.lastReceive) > interval * 3 {
                self.lost(id, "Deck stopped responding")
                return
            }
            // `transport info` doubles as the ping and keeps timecode live during play.
            self.write(Pending(command: .transportInfo, completion: nil, sentAt: now))
        }
        pingTimer = timer
        timer.resume()
    }

    private func stopPing() {
        pingTimer?.setEventHandler {}
        pingTimer?.cancel()
        pingTimer = nil
    }

    private func lost(_ id: UUID, _ message: String) {
        guard id == generation else { return }
        let wasRefused = refused
        errorHandler(message)
        stopConnection(failPendingWith: .connectionLost)
        stateHandler(wasRefused ? .refused : .offline)
        if !manuallyDisconnected, configuration.reconnectAutomatically { scheduleReconnect(refused: wasRefused) }
    }

    private func scheduleReconnect(refused: Bool) {
        guard reconnectWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWorkItem = nil
            self.begin()
        }
        reconnectWorkItem = work
        queue.asyncAfter(deadline: .now() + backoff.nextDelay(refused: refused), execute: work)
    }

    private func cancelReconnect() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    private func stopConnection(failPendingWith error: HyperDeckClientError) {
        stopPing()
        let old = connection
        connection = nil
        generation = nil
        greeted = false
        parser.reset()
        old?.stateUpdateHandler = nil
        old?.cancel()
        let failed = pending + unsentBeforeGreeting
        pending = []
        unsentBeforeGreeting = []
        for item in failed { item.completion?(.failure(error)) }
    }
}
