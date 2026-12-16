import Foundation
import Network

/// Surface protocol v2 transport: newline-delimited JSON on one loopback port (default
/// 9993). Every client gets `hello`, then the current snapshot, then every new snapshot.
///
/// Runs entirely on the main queue, the same thread as SurfaceEngine, so there is no
/// hopping. Binds 127.0.0.1 only: the plant has no authentication, so a control port on
/// the production network would let anyone re-route it.
final class SurfaceServer {
    static let defaultPort: UInt16 = 9993

    enum Status: Equatable {
        case stopped
        case starting
        case running(UInt16)
        case failed(String)
    }

    private let engine: SurfaceEngine
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var broadcastScheduled = false
    private(set) var status: Status = .stopped
    var onStatus: (Status) -> Void = { _ in }
    var onClientCount: (Int) -> Void = { _ in }

    private final class Client {
        let connection: NWConnection
        var buffer = Data()
        /// Set once hello and the first snapshot are queued; broadcasts skip clients before that,
        /// so hello is always the first line a client sees.
        var ready = false
        init(_ c: NWConnection) { connection = c }
    }

    init(engine: SurfaceEngine) {
        self.engine = engine
    }

    var clientCount: Int { clients.count }

    func start(port: UInt16 = SurfaceServer.defaultPort) {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            setStatus(.failed("port \(port) is not valid"))
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options { tcp.noDelay = true }
        let l: NWListener
        do { l = try NWListener(using: params) } catch {
            setStatus(.failed("can't listen on 127.0.0.1:\(port): \(error)"))
            return
        }
        l.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready: self?.setStatus(.running(port))
            case .failed(let e): self?.setStatus(.failed("127.0.0.1:\(port): \(e)")); self?.stop()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener = l
        setStatus(.starting)
        l.start(queue: .main)
    }

    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for c in clients.values {
            c.connection.stateUpdateHandler = nil
            c.connection.cancel()
        }
        clients.removeAll()
        onClientCount(0)
        if case .failed = status {} else { setStatus(.stopped) }
    }

    /// Sends the current snapshot to every client, coalescing bursts (spec §7: within 100 ms).
    func scheduleBroadcast() {
        guard !broadcastScheduled else { return }
        broadcastScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self else { return }
            self.broadcastScheduled = false
            let frame = Self.frame(self.engine.snapshotMessage())
            for c in self.clients.values where c.ready { c.connection.send(content: frame, completion: .idempotent) }
        }
    }

    private func setStatus(_ s: Status) {
        status = s
        onStatus(s)
    }

    private func accept(_ connection: NWConnection) {
        // Belt and braces with the loopback bind.
        if case let .hostPort(host, _) = connection.endpoint {
            let h = "\(host)"
            if !(h == "127.0.0.1" || h == "::1" || h.hasPrefix("127.") || h == "localhost") {
                connection.cancel()
                return
            }
        }
        let client = Client(connection)
        let key = ObjectIdentifier(client)
        clients[key] = client
        connection.stateUpdateHandler = { [weak self, weak client] st in
            guard let self, let client else { return }
            switch st {
            case .ready:
                self.send(self.engine.hello(), to: client)
                self.send(self.engine.snapshotMessage(), to: client)
                client.ready = true
                self.onClientCount(self.clients.count)
            case .failed, .cancelled:
                self.drop(key)
            default:
                break
            }
        }
        connection.start(queue: .main)
        receive(key)
    }

    private func drop(_ key: ObjectIdentifier) {
        guard let c = clients.removeValue(forKey: key) else { return }
        c.connection.stateUpdateHandler = nil
        c.connection.cancel()
        onClientCount(clients.count)
    }

    private func receive(_ key: ObjectIdentifier) {
        guard let client = clients[key] else { return }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self, let client = self.clients[key] else { return }
            if let data, !data.isEmpty {
                client.buffer.append(data)
                while let nl = client.buffer.firstIndex(of: 0x0A) {
                    let line = client.buffer[client.buffer.startIndex..<nl]
                    client.buffer.removeSubrange(client.buffer.startIndex...nl)
                    self.handle(Data(line), from: client)
                }
                if client.buffer.count > 1 << 20 { self.drop(key); return }   // a line that never ends
            }
            if done || error != nil { self.drop(key); return }
            self.receive(key)
        }
    }

    private func handle(_ line: Data, from client: Client) {
        guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: line), let msg = obj as? [String: Any] else {
            send(["type": "ack", "id": "", "ok": false,
                  "refusal": SurfaceEngine.refusal("invalid", "not a JSON object")], to: client)
            return
        }
        let reply: ([String: Any]) -> Void = { [weak self, weak client] m in
            // Async, so a route that confirms at once still reports after its ack.
            DispatchQueue.main.async {
                guard let self, let client else { return }
                self.send(m, to: client)
            }
        }
        if let ack = engine.handle(msg, surface: msg["surface"] as? String, reply: reply) { send(ack, to: client) }
    }

    private func send(_ obj: [String: Any], to client: Client) {
        client.connection.send(content: Self.frame(obj), completion: .idempotent)
    }

    private static func frame(_ obj: [String: Any]) -> Data {
        Data((SurfaceEngine.encode(obj) + "\n").utf8)
    }
}
