import Foundation
import Network

/// Loopback-only test listener shared by the page and live-browser suites.
final class LoopbackSinkServer: @unchecked Sendable {
    enum ProtocolKind { case tcp, udp }
    enum StartupError: Error { case timedOut, missingPort }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "herdr.test.sink")
    private let lock = NSLock()
    private var recordedHits: [String] = []
    private var connections: [NWConnection] = []
    private var stopped = false
    private(set) var port: UInt16 = 0

    init(protocolKind: ProtocolKind) throws {
        let params: NWParameters = protocolKind == .tcp ? .tcp : .udp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.handle(connection, protocolKind: protocolKind)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else {
            stop()
            throw StartupError.timedOut
        }
        if case .failed(let error) = listener.state {
            stop()
            throw error
        }
        guard let boundPort = listener.port?.rawValue, boundPort > 0 else {
            stop()
            throw StartupError.missingPort
        }
        port = boundPort
    }

    var hits: [String] { lock.withLock { recordedHits } }

    func stop() {
        listener.cancel()
        let pending = lock.withLock {
            stopped = true
            defer { connections.removeAll() }
            return connections
        }
        for connection in pending { connection.cancel() }
    }

    private func record(_ entry: String) {
        lock.withLock { recordedHits.append(entry) }
    }

    private func handle(_ connection: NWConnection, protocolKind: ProtocolKind) {
        let accepted = lock.withLock {
            guard !stopped else { return false }
            connections.append(connection)
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.start(queue: queue)
        if protocolKind == .udp {
            connection.receiveMessage { [weak self] data, _, _, _ in
                self?.record("UDP:\(data?.count ?? 0)B")
                connection.cancel()
            }
        } else {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
                let line = data.flatMap { String(data: $0, encoding: .utf8) }?
                    .split(separator: "\r\n", maxSplits: 1).first.map(String.init)
                self?.record(line ?? "TCP:\(data?.count ?? 0)B")
                let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\nOK".utf8)
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
