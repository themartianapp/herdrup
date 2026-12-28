import Foundation
import HerdrKit
import Network

/// In-process `127.0.0.1` loopback HTTP/1.1 + WebSocket (RFC 6455) bridge for one Live Browser tab (`SPEC-step3-4` §3.3, §8.8, §9.11).
///
/// Security invariants:
/// - Binds strictly to `127.0.0.1` on an ephemeral port (`0`), so two tabs on `127.0.0.1`
///   always get distinct ports and distinct `HttpOnly; SameSite=Strict` cookie names.
/// - Enforces `SiteLoopbackPolicy` on every HTTP request and WebSocket upgrade (exact
///   `Host: 127.0.0.1:<port>`, no `*.localhost`, rejects `Sec-Fetch-Site: cross-site`,
///   rejects foreign `Origin`, one-time start URL minting the cookie once).
/// - Proxies HTTP requests via `SiteProxyClient.siteHTTPStream` (raw bytes, never decompressed,
///   streaming responses >1 MiB and SSE).
/// - Proxies WebSocket upgrades via `SiteProxyClient.siteWSOpen` (`site.ws.open`) over a duplex
///   channel with RFC 6455 framing, client masking enforcement, fragment reassembly, and 4 MiB limit.
/// - Surfaces `external_redirect` through `onExternalRedirect` instead of proxying it.
/// - Monitors `NWPathMonitor` for network switches (`herdrup#1554`): drops stale upstream
///   sessions and restarts the loopback listener if iOS suspended it.
final class SiteLoopbackBridge: @unchecked Sendable {
    static let defaultMaxConcurrentConnections = 32
    static let defaultMaxTotalInFlightRequestBytes = 32 * 1024 * 1024
    static let defaultHeaderReadTimeout: DispatchTimeInterval = .seconds(5)
    static let defaultBodyReadIdleTimeout: DispatchTimeInterval = .seconds(15)

    private let queue = DispatchQueue(label: "herdr.site.loopback.bridge")
    private let lock = NSLock()

    private let client: any SiteProxyClient
    private let paneID: String
    private var siteID: String
    private var upstreamPort: Int?
    private let maxConcurrentConnections: Int
    private let maxTotalInFlightRequestBytes: Int
    private let headerReadTimeout: DispatchTimeInterval
    private let bodyReadIdleTimeout: DispatchTimeInterval
    private var listener: NWListener?
    private var pathMonitor: NWPathMonitor?
    private var lastInterfaceSignature: String?
    private var policy: SiteLoopbackPolicy?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var connectionTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var connectionReservedBytes: [ObjectIdentifier: Int] = [:]
    private var totalInFlightRequestBytes: Int = 0
    private var stopped = false

    /// Called on an arbitrary queue when the upstream site returns a cross-origin redirect.
    var onExternalRedirect: (@Sendable (URL) -> Void)?
    /// Called when the upstream local site stops or refuses connections (`site_not_found`, `site_closed`, `site_upstream_failed`).
    var onSiteStopped: (@Sendable (_ code: String) -> Void)?
    /// Called when the device switches networks so the browser tab can refresh its site list / reload.
    var onNetworkSwitched: (@Sendable () -> Void)?

    init(
        client: any SiteProxyClient,
        paneID: String,
        siteID: String,
        upstreamPort: Int? = nil,
        maxConcurrentConnections: Int = SiteLoopbackBridge.defaultMaxConcurrentConnections,
        maxTotalInFlightRequestBytes: Int = SiteLoopbackBridge.defaultMaxTotalInFlightRequestBytes,
        headerReadTimeout: DispatchTimeInterval = SiteLoopbackBridge.defaultHeaderReadTimeout,
        bodyReadIdleTimeout: DispatchTimeInterval = SiteLoopbackBridge.defaultBodyReadIdleTimeout
    ) {
        self.client = client
        self.paneID = paneID
        self.siteID = siteID
        self.upstreamPort = upstreamPort
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.maxTotalInFlightRequestBytes = max(1, maxTotalInFlightRequestBytes)
        self.headerReadTimeout = headerReadTimeout
        self.bodyReadIdleTimeout = bodyReadIdleTimeout
    }

    var boundPort: UInt16? {
        lock.withLock { policy?.boundPort }
    }

    var currentCookieName: String? {
        lock.withLock { policy?.cookieName }
    }

    /// Starts the `127.0.0.1:<ephemeral>` listener and returns the one-time start URL
    /// that mints this tab's `HttpOnly; SameSite=Strict` cookie and redirects to `initialPath`.
    func start(initialPath: String = "/") throws -> URL {
        lock.lock()
        if stopped {
            lock.unlock()
            throw BridgeError.stopped
        }
        lock.unlock()

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let newListener = try NWListener(using: params)

        let ready = DispatchSemaphore(value: 0)
        let startErrorBox = LockedBox<Error?>(nil)

        newListener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let err):
                startErrorBox.set(err)
                ready.signal()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        newListener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else {
            newListener.cancel()
            throw BridgeError.listenTimedOut
        }
        if let err = startErrorBox.get() {
            newListener.cancel()
            throw err
        }
        guard let port = newListener.port?.rawValue, port > 0 else {
            newListener.cancel()
            throw BridgeError.noPortAssigned
        }

        let newPolicy = SiteLoopbackPolicy(boundPort: port)
        let startURL = newPolicy.oneTimeStartURL(redirectTo: initialPath)

        lock.withLock {
            self.listener = newListener
            self.policy = newPolicy
        }

        startPathMonitorIfNeeded()
        return startURL
    }

    /// Updates the upstream `siteID` (e.g. after a dev server restarted on the agent's machine).
    func updateSiteID(_ newSiteID: String, upstreamPort: Int? = nil) {
        lock.withLock {
            self.siteID = newSiteID
            if let upstreamPort {
                self.upstreamPort = upstreamPort
            }
        }
    }

    /// Stops the loopback listener, cancels every active stream/connection, and closes the
    /// upstream tunnels on the herdr server.
    func stop(closeUpstream: Bool = true) {
        let (oldListener, oldMonitor, conns, tasks, timers, pane, site) = lock.withLock { () -> (NWListener?, NWPathMonitor?, [NWConnection], [Task<Void, Never>], [DispatchWorkItem], String, String) in
            stopped = true
            let l = listener
            listener = nil
            let m = pathMonitor
            pathMonitor = nil
            let c = Array(activeConnections.values)
            activeConnections.removeAll()
            let t = Array(activeTasks.values)
            activeTasks.removeAll()
            let tm = Array(connectionTimers.values)
            connectionTimers.removeAll()
            connectionReservedBytes.removeAll()
            totalInFlightRequestBytes = 0
            return (l, m, c, t, tm, paneID, siteID)
        }
        oldMonitor?.cancel()
        oldListener?.cancel()
        for tm in timers { tm.cancel() }
        for t in tasks { t.cancel() }
        for c in conns { c.cancel() }
        if closeUpstream {
            let client = self.client
            Task.detached(priority: .utility) {
                _ = try? await client.siteClose(paneID: pane, siteID: site)
            }
        }
    }

    deinit {
        stop(closeUpstream: false)
    }

    // MARK: - Network Switch Resilience (`herdrup#1554`)

    private func startPathMonitorIfNeeded() {
        let alreadyRunning = lock.withLock { pathMonitor != nil }
        guard !alreadyRunning else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let signature = path.availableInterfaces.map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
                + "|status=\(path.status)"
            let changed: Bool = self.lock.withLock {
                guard !self.stopped else { return false }
                if let previous = self.lastInterfaceSignature, previous != signature, path.status == .satisfied {
                    self.lastInterfaceSignature = signature
                    return true
                }
                self.lastInterfaceSignature = signature
                return false
            }
            guard changed else { return }
            let client = self.client
            let notify = self.onNetworkSwitched
            Task.detached(priority: .userInitiated) {
                await client.dropReusedSessionForNetworkSwitch()
                notify?()
            }
        }
        lock.withLock { pathMonitor = monitor }
        monitor.start(queue: queue)
    }

    // MARK: - HTTP/1.1 Connection Handling

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let shouldHandle = lock.withLock { () -> Bool in
            guard !stopped, activeConnections.count < maxConcurrentConnections else { return false }
            activeConnections[id] = connection
            return true
        }
        guard shouldHandle else {
            connection.cancel()
            return
        }

        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.cleanupConnection(id)
            } else if case .failed = state {
                self?.cleanupConnection(id)
            }
        }
        connection.start(queue: queue)
        armTimeout(for: id, connection: connection, after: headerReadTimeout)
        readRequest(from: connection, id: id, buffer: Data())
    }

    private func armTimeout(for id: ObjectIdentifier, connection: NWConnection, after interval: DispatchTimeInterval) {
        let item = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.sendSimpleResponse(connection, status: 408, reason: "Request Timeout", body: "Request timed out")
        }
        let previous = lock.withLock { () -> DispatchWorkItem? in
            let prev = connectionTimers[id]
            guard activeConnections[id] != nil else { return prev }
            connectionTimers[id] = item
            return prev
        }
        previous?.cancel()
        queue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    private func cancelTimeout(for id: ObjectIdentifier) {
        let previous = lock.withLock { connectionTimers.removeValue(forKey: id) }
        previous?.cancel()
    }

    private func tryReserveInFlightBytes(_ bytes: Int, for id: ObjectIdentifier) -> Bool {
        guard bytes > 0 else { return true }
        return lock.withLock {
            guard activeConnections[id] != nil else { return false }
            guard totalInFlightRequestBytes + bytes <= maxTotalInFlightRequestBytes else { return false }
            totalInFlightRequestBytes += bytes
            connectionReservedBytes[id, default: 0] += bytes
            return true
        }
    }

    private func cleanupConnection(_ id: ObjectIdentifier) {
        let (task, timer) = lock.withLock { () -> (Task<Void, Never>?, DispatchWorkItem?) in
            activeConnections.removeValue(forKey: id)
            if let reserved = connectionReservedBytes.removeValue(forKey: id) {
                totalInFlightRequestBytes = max(0, totalInFlightRequestBytes - reserved)
            }
            return (activeTasks.removeValue(forKey: id), connectionTimers.removeValue(forKey: id))
        }
        timer?.cancel()
        task?.cancel()
    }

    private static let maxHeaderBytes = 64 * 1024
    private static let maxRequestBodyBytes = 10 * 1024 * 1024

    private func readRequest(from connection: NWConnection, id: ObjectIdentifier, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var nextBuffer = buffer
            if let chunk { nextBuffer.append(chunk) }

            let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            if let headerRange = nextBuffer.range(of: headerDelimiter) {
                self.cancelTimeout(for: id)
                let headerData = nextBuffer[..<headerRange.lowerBound]
                let bodyRemainder = Data(nextBuffer[headerRange.upperBound...])
                let parsed: SiteLoopbackPolicy.ParsedHTTPHead
                switch SiteLoopbackPolicy.parseHTTPHead(headerData) {
                case .ok(let head):
                    parsed = head
                case .notImplemented(let msg):
                    self.sendSimpleResponse(connection, status: 501, reason: "Not Implemented", body: msg)
                    return
                case .badRequest(let msg):
                    self.sendSimpleResponse(connection, status: 400, reason: "Bad Request", body: msg)
                    return
                }
                if WebSocketHandshake.isUpgradeRequest(method: parsed.method, headers: parsed.headers) {
                    self.handleParsedRequest(
                        connection: connection,
                        id: id,
                        head: parsed,
                        body: Data(),
                        trailingBytes: bodyRemainder
                    )
                    return
                }
                let contentLength = parsed.contentLength
                if contentLength > Self.maxRequestBodyBytes {
                    self.sendSimpleResponse(connection, status: 413, reason: "Payload Too Large", body: "Request body too large")
                    return
                }
                guard self.tryReserveInFlightBytes(contentLength, for: id) else {
                    self.sendSimpleResponse(connection, status: 503, reason: "Service Unavailable", body: "Too many in-flight request bytes")
                    return
                }
                if bodyRemainder.count >= contentLength {
                    let body = bodyRemainder.prefix(contentLength)
                    self.handleParsedRequest(connection: connection, id: id, head: parsed, body: Data(body), trailingBytes: Data())
                } else if isComplete {
                    self.handleParsedRequest(connection: connection, id: id, head: parsed, body: bodyRemainder, trailingBytes: Data())
                } else {
                    self.armTimeout(for: id, connection: connection, after: self.bodyReadIdleTimeout)
                    self.readBody(from: connection, id: id, head: parsed, body: bodyRemainder, expected: contentLength)
                }
                return
            }

            if nextBuffer.count > Self.maxHeaderBytes || isComplete {
                self.cancelTimeout(for: id)
                self.sendSimpleResponse(connection, status: 400, reason: "Bad Request", body: "Malformed headers")
                return
            }
            self.readRequest(from: connection, id: id, buffer: nextBuffer)
        }
    }

    private func readBody(
        from connection: NWConnection,
        id: ObjectIdentifier,
        head: SiteLoopbackPolicy.ParsedHTTPHead,
        body: Data,
        expected: Int
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                self.cancelTimeout(for: id)
                connection.cancel()
                return
            }
            var next = body
            if let chunk, !chunk.isEmpty {
                next.append(chunk)
                self.armTimeout(for: id, connection: connection, after: self.bodyReadIdleTimeout)
            }
            if next.count >= expected || isComplete {
                self.cancelTimeout(for: id)
                self.handleParsedRequest(connection: connection, id: id, head: head, body: Data(next.prefix(expected)), trailingBytes: Data())
            } else {
                self.readBody(from: connection, id: id, head: head, body: next, expected: expected)
            }
        }
    }

    private func handleParsedRequest(
        connection: NWConnection,
        id: ObjectIdentifier,
        head: SiteLoopbackPolicy.ParsedHTTPHead,
        body: Data,
        trailingBytes: Data
    ) {
        let decision: SiteLoopbackPolicy.Decision = lock.withLock {
            guard var currentPolicy = policy else {
                return .deny(status: 503, reason: "bridge stopped")
            }
            let d = currentPolicy.evaluate(path: head.path, headers: head.headers)
            policy = currentPolicy
            return d
        }

        switch decision {
        case .deny(let status, let reason):
            sendSimpleResponse(connection, status: status, reason: status == 403 ? "Forbidden" : "Error", body: reason)
            return

        case .issueCookieAndRedirect(let setCookie, let location):
            var response = "HTTP/1.1 302 Found\r\n"
            response += "Location: \(location)\r\n"
            response += "Set-Cookie: \(setCookie)\r\n"
            for (k, v) in SiteLoopbackPolicy.securityResponseHeaders {
                response += "\(k): \(v)\r\n"
            }
            response += "Cache-Control: no-store\r\n"
            response += "Content-Length: 0\r\n"
            response += "Connection: close\r\n\r\n"
            sendAndClose(connection, data: Data(response.utf8))
            return

        case .allow:
            break
        }

        // WebSocket upgrade (`site.ws.open`) uses the exact same Host/Origin/Sec-Fetch-Site/cookie gate above.
        if WebSocketHandshake.isUpgradeRequest(method: head.method, headers: head.headers) {
            handleWebSocketUpgrade(connection: connection, id: id, head: head, trailingBytes: trailingBytes)
            return
        }

        // Forward to herdr `site.http.stream` (raw bytes, never decompressed).
        let (pane, site, bridgePort, upPort) = lock.withLock { (paneID, siteID, policy?.boundPort, upstreamPort) }
        let forwardedHeaders = SiteLoopbackPolicy.filteredUpstreamHeaders(
            head.headers,
            bridgePort: bridgePort,
            upstreamPort: upPort
        )
        let bodyBase64 = body.isEmpty ? nil : body.base64EncodedString()
        let client = self.client
        let externalRedirectHandler = self.onExternalRedirect
        let siteStoppedHandler = self.onSiteStopped

        let task = Task { [weak self] in
            defer { self?.cleanupConnection(id) }
            let stream = client.siteHTTPStream(
                paneID: pane,
                siteID: site,
                method: head.method,
                path: head.path,
                headers: forwardedHeaders,
                bodyBase64: bodyBase64,
                maxBodyBytes: nil,
                download: false
            )
            var sentHeaders = false
            var responseAllowsBody = true
            do {
                for try await event in stream {
                    if Task.isCancelled { break }
                    switch event {
                    case .opened(let status, let headers, let externalRedirect):
                        if let externalRedirect {
                            if let safeURL = SiteLoopbackPolicy.validatedExternalRedirectURL(externalRedirect) {
                                externalRedirectHandler?(safeURL)
                                self?.sendSimpleResponse(
                                    connection,
                                    status: 200,
                                    reason: "OK",
                                    contentType: "text/html; charset=utf-8",
                                    body: Self.externalRedirectNoticeHTML(
                                        target: SiteLoopbackPolicy.externalRedirectDisplayLabel(safeURL)
                                    )
                                )
                            } else {
                                self?.sendSimpleResponse(
                                    connection,
                                    status: 400,
                                    reason: "Bad Request",
                                    body: "Blocked redirect to unsupported address scheme."
                                )
                            }
                            return
                        }
                        responseAllowsBody = SiteLoopbackPolicy.responseHasBody(status: status, method: head.method)
                        let headerBlock = SiteLoopbackPolicy.buildChunkedResponseHead(
                            status: status,
                            headers: headers,
                            method: head.method
                        )
                        sentHeaders = true
                        try await Self.sendAsync(connection, data: headerBlock)

                    case .chunk(let data):
                        guard sentHeaders, responseAllowsBody, !data.isEmpty else { continue }
                        let frame = Self.chunkFrame(data)
                        try await Self.sendAsync(connection, data: frame)

                    case .end:
                        if sentHeaders && responseAllowsBody {
                            try await Self.sendAsync(connection, data: Data("0\r\n\r\n".utf8))
                        }
                        connection.cancel()
                        return

                    case .error(let code, let message):
                        if !sentHeaders {
                            if SiteLoopbackPolicy.isSiteStoppedErrorCode(code) {
                                siteStoppedHandler?(code)
                            }
                            self?.sendSimpleResponse(connection, status: 502, reason: "Bad Gateway", body: message)
                        } else {
                            connection.cancel()
                        }
                        return

                    case .unknown:
                        break
                    }
                }
                if sentHeaders {
                    if responseAllowsBody {
                        try? await Self.sendAsync(connection, data: Data("0\r\n\r\n".utf8))
                    }
                } else {
                    self?.sendSimpleResponse(connection, status: 502, reason: "Bad Gateway", body: "Site closed before responding.")
                }
                connection.cancel()
            } catch {
                if !sentHeaders {
                    if let apiErr = error as? APIError, SiteLoopbackPolicy.isSiteStoppedErrorCode(apiErr.code) {
                        siteStoppedHandler?(apiErr.code)
                    }
                    self?.sendSimpleResponse(connection, status: 502, reason: "Bad Gateway", body: error.localizedDescription)
                } else {
                    connection.cancel()
                }
            }
        }
        lock.withLock { activeTasks[id] = task }
    }

    // MARK: - WebSocket Upgrade Handling (RFC 6455 <-> `site.ws.open`)

    private func handleWebSocketUpgrade(
        connection: NWConnection,
        id: ObjectIdentifier,
        head: SiteLoopbackPolicy.ParsedHTTPHead,
        trailingBytes: Data
    ) {
        let clientReq: WebSocketHandshake.ClientRequest
        switch WebSocketHandshake.parseClientRequest(method: head.method, headers: head.headers) {
        case .success(let req):
            clientReq = req
        case .failure(.unsupportedVersion):
            var resp = "HTTP/1.1 426 Upgrade Required\r\n"
            resp += "Sec-WebSocket-Version: 13\r\n"
            resp += "Content-Length: 0\r\n"
            for (k, v) in SiteLoopbackPolicy.securityResponseHeaders {
                resp += "\(k): \(v)\r\n"
            }
            resp += "Connection: close\r\n\r\n"
            sendAndClose(connection, data: Data(resp.utf8))
            return
        case .failure:
            sendSimpleResponse(connection, status: 400, reason: "Bad Request", body: "Invalid WebSocket handshake")
            return
        }

        let (pane, site, bridgePort, upPort) = lock.withLock { (paneID, siteID, policy?.boundPort, upstreamPort) }
        let forwardedHeaders = SiteLoopbackPolicy.filteredUpstreamHeaders(
            head.headers,
            bridgePort: bridgePort,
            upstreamPort: upPort
        )
        let client = self.client

        let task = Task { [weak self] in
            defer { self?.cleanupConnection(id) }
            guard let wsConn = await client.siteWSOpen(
                paneID: pane,
                siteID: site,
                path: head.path,
                headers: forwardedHeaders,
                subprotocols: clientReq.subprotocols
            ) else {
                self?.sendSimpleResponse(
                    connection,
                    status: 502,
                    reason: "Bad Gateway",
                    body: "WebSocket live reload is not available on this connection."
                )
                return
            }

            let opened: SiteWSOpened
            do {
                opened = try await wsConn.start()
            } catch {
                await wsConn.close()
                self?.sendSimpleResponse(
                    connection,
                    status: 502,
                    reason: "Bad Gateway",
                    body: error.localizedDescription
                )
                return
            }

            let acceptKey = WebSocketHandshake.acceptKey(for: clientReq.key)
            let responseHead = WebSocketHandshake.buildServerResponse(
                acceptKey: acceptKey,
                protocolName: opened.protocolName,
                extraHeaders: opened.headers.map { ($0.name, $0.value) }
            )
            do {
                try await Self.sendAsync(connection, data: responseHead)
            } catch {
                await wsConn.close()
                connection.cancel()
                return
            }

            await withTaskGroup(of: Void.self) { group in
                // Upstream (`site.ws.open`) -> Loopback client (unmasked RFC 6455 frames).
                group.addTask {
                    for await frame in wsConn.incoming {
                        if Task.isCancelled { break }
                        let encoded: Data
                        var shouldClose = false
                        switch frame {
                        case .text(let s):
                            encoded = WebSocketFrameEncoder.encode(.text(s), masked: false)
                        case .binary(let d):
                            encoded = WebSocketFrameEncoder.encode(.binary(d), masked: false)
                        case .ping(let d):
                            encoded = WebSocketFrameEncoder.encode(.ping(d ?? Data()), masked: false)
                        case .pong(let d):
                            encoded = WebSocketFrameEncoder.encode(.pong(d ?? Data()), masked: false)
                        case .close(let code, let reason):
                            let wireCode: UInt16?
                            if let code, code >= 0, code <= Int(UInt16.max), WebSocketCloseCode.isValidWireCode(UInt16(code)) {
                                wireCode = UInt16(code)
                            } else {
                                wireCode = code == nil ? nil : WebSocketCloseCode.normal
                            }
                            encoded = WebSocketFrameEncoder.encode(.close(code: wireCode, reason: reason ?? ""), masked: false)
                            shouldClose = true
                        case .error:
                            encoded = WebSocketFrameEncoder.encode(
                                .close(code: WebSocketCloseCode.internalError, reason: "site closed"),
                                masked: false
                            )
                            shouldClose = true
                        }
                        do {
                            try await Self.sendAsync(connection, data: encoded)
                        } catch {
                            break
                        }
                        if shouldClose { break }
                    }
                }

                // Loopback client (masked RFC 6455 frames) -> Upstream (`site.ws.open`).
                group.addTask {
                    var decoder = WebSocketFrameDecoder(
                        requireMasked: true,
                        maxFrameBytes: WebSocketCodec.maxFrameBytes
                    )
                    if !trailingBytes.isEmpty {
                        decoder.append(trailingBytes)
                    }

                    func drainDecoded() async throws -> Bool {
                        while let msg = try decoder.nextMessage() {
                            switch msg {
                            case .text(let s):
                                try await wsConn.send(.text(s))
                            case .binary(let d):
                                try await wsConn.send(.binary(d))
                            case .ping(let d):
                                try await wsConn.send(.ping(d.isEmpty ? nil : d))
                            case .pong(let d):
                                try await wsConn.send(.pong(d.isEmpty ? nil : d))
                            case .close(let code, let reason):
                                try? await wsConn.send(.close(code: code.map(Int.init), reason: reason.isEmpty ? nil : reason))
                                let reply = WebSocketFrameEncoder.encode(.close(code: code ?? WebSocketCloseCode.normal, reason: ""), masked: false)
                                try? await Self.sendAsync(connection, data: reply)
                                return true
                            }
                        }
                        return false
                    }

                    do {
                        if try await drainDecoded() { return }
                        while !Task.isCancelled {
                            guard let chunk = try await Self.receiveAsync(connection) else {
                                break
                            }
                            if !chunk.isEmpty {
                                decoder.append(chunk)
                                if try await drainDecoded() { return }
                            }
                        }
                    } catch let codecError as WebSocketCodecError {
                        let code = codecError.closeCode
                        let closeFrame = WebSocketFrameEncoder.encode(.close(code: code, reason: ""), masked: false)
                        try? await Self.sendAsync(connection, data: closeFrame)
                        try? await wsConn.send(.close(code: Int(code), reason: nil))
                    } catch {
                        // Connection closed or upstream failed.
                    }
                }

                await group.next()
                group.cancelAll()
            }

            await wsConn.close()
            connection.cancel()
        }
        lock.withLock { activeTasks[id] = task }
    }

    // MARK: - HTTP Serialization Helpers

    private static func chunkFrame(_ data: Data) -> Data {
        var out = Data(String(format: "%x\r\n", data.count).utf8)
        out.append(data)
        out.append(Data("\r\n".utf8))
        return out
    }

    private static func sendAsync(_ connection: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }

    private static func receiveAsync(_ connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { chunk, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let chunk, !chunk.isEmpty {
                    cont.resume(returning: chunk)
                } else if isComplete {
                    cont.resume(returning: nil)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    private func sendSimpleResponse(
        _ connection: NWConnection,
        status: Int,
        reason: String,
        contentType: String = "text/plain; charset=utf-8",
        body: String
    ) {
        let bodyData = Data(body.utf8)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(bodyData.count)\r\n"
        for (k, v) in SiteLoopbackPolicy.securityResponseHeaders {
            head += "\(k): \(v)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var full = Data(head.utf8)
        full.append(bodyData)
        sendAndClose(connection, data: full)
    }

    private func sendAndClose(_ connection: NWConnection, data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func externalRedirectNoticeHTML(target: String) -> String {
        let escaped = target
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>
          body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;
               font:15px -apple-system,system-ui,sans-serif;text-align:center;padding:24px;
               background:#13162A;color:#EEF0F7}
          p{max-width:26em;line-height:1.5;color:#99A0BC}
          code{color:#EEF0F7;word-break:break-all}
        </style>
        <div>
          <p>This site redirected outside the agent's machine and wasn't followed automatically:</p>
          <p><code>\(escaped)</code></p>
        </div>
        """
    }

    enum BridgeError: Error, LocalizedError {
        case stopped
        case listenTimedOut
        case noPortAssigned

        var errorDescription: String? {
            switch self {
            case .stopped: return "The local site bridge was closed."
            case .listenTimedOut: return "Couldn't start the local site bridge in time."
            case .noPortAssigned: return "Couldn't bind a local port for the site bridge."
            }
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}
