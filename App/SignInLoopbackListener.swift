import Foundation
import HerdrKit
import Network

/// Takes the one request with which a sign-in page returns to this device, on
/// `127.0.0.1:<port>` only. `AgentSignInReturn` decides which request that is; everything else
/// gets an error and the wait goes on. After the one it closes by itself.
final class SignInLoopbackListener: @unchecked Sendable {
    private static let maxConnections = 8
    private static let readSeconds = 10.0

    private let queue = DispatchQueue(label: "herdr.signin.loopback")
    private let port: UInt16
    private let rules: AgentSignInReturn
    /// Called once, on `queue`, with the full address the page returned to.
    private let onReturn: @Sendable (String) -> Void

    // Touched on `queue` only.
    private var listener: NWListener?
    private var starting: CheckedContinuation<Void, Never>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var finished = false

    init(callback: AgentSignIn.Callback, page: URL, onReturn: @escaping @Sendable (String) -> Void) {
        port = callback.port
        rules = AgentSignInReturn(callback, page: page)
        self.onReturn = onReturn
    }

    deinit { listener?.cancel() }

    /// Returns when the port is open, or cannot be opened. The latter is no failure: on the
    /// machine omp runs on, omp itself holds the port and takes the return.
    func start() async {
        await withCheckedContinuation { continuation in
            queue.async { self.open(continuation) }
        }
    }

    func stop() {
        queue.async { self.close() }
    }

    private func open(_ continuation: CheckedContinuation<Void, Never>) {
        let parameters = NWParameters.tcp
        // A second try within a minute must get the port again.
        parameters.allowLocalEndpointReuse = true
        guard !finished, let endpoint = NWEndpoint.Port(rawValue: port) else { return continuation.resume() }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpoint)
        guard let listener = try? NWListener(using: parameters) else { return continuation.resume() }
        self.listener = listener
        starting = continuation
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready, .failed, .waiting, .cancelled: self?.settleStart()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            self.serve(connection)
        }
        listener.start(queue: queue)
    }

    private func settleStart() {
        starting?.resume()
        starting = nil
    }

    private func close() {
        finished = true
        settleStart()
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections = [:]
    }

    private func serve(_ connection: NWConnection) {
        guard !finished, connections.count < Self.maxConnections else { return connection.cancel() }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections[id] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.readSeconds) { [weak connection] in connection?.cancel() }
        read(connection, head: Data())
    }

    private func read(_ connection: NWConnection, head: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return connection.cancel() }
            var head = head
            if let data { head.append(data) }
            if let end = head.range(of: Data("\r\n\r\n".utf8)) {
                let text = String(decoding: head[..<end.lowerBound], as: UTF8.self)
                self.answer(self.rules.answer(to: text), on: connection)
            } else if isComplete || error != nil || head.count > AgentSignInReturn.maxHeadBytes {
                self.answer(.refuse(status: 400), on: connection)
            } else {
                self.read(connection, head: head)
            }
        }
    }

    private func answer(_ answer: AgentSignInReturn.Answer, on connection: NWConnection) {
        // From here on no other request is taken.
        if case .accept = answer { finished = true }
        connection.send(content: AgentSignInReturn.response(to: answer), contentContext: .finalMessage,
                        isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard case .accept(let address) = answer, let self else { return connection.cancel() }
            self.close()
            self.onReturn(address)
        })
    }
}
