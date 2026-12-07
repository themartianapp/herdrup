import Foundation
import HerdrKit
import Network

extension Notification.Name {
    /// Posted on the main queue when `NWPathMonitor` observes a network path
    /// transition after startup (Wi-Fi ↔ cellular, VPN/Tailscale interface change,
    /// or connectivity drop/restoration) so the root lifecycle owner runs one
    /// transport liveness probe immediately instead of waiting for 50–60 s timeouts.
    static let herdrNetworkPathChanged = Notification.Name("herdr.networkPathChanged")
    /// Posted on the main queue by `RootView` ONLY after a transport liveness probe
    /// actually dropped a dead/half-open SSH connection, so mounted foreground panes
    /// reset and reopen `PaneInputChannel` on the fresh connection (never killing a
    /// healthy channel or reopening against an old dead client).
    static let herdrTransportDropped = Notification.Name("herdr.transportDropped")
}

/// The App-side context `TypingLatencyRecorder` attributes keys to: the machine the app
/// is connected to (its saved nickname when there is one) and the network the phone is on.
///
/// The network comes from one `NWPathMonitor` started on first use. A path change while a
/// terminal is open is forwarded to the recorder so keys typed after a Wi-Fi → cellular
/// handover are counted under cellular, AND notifies active SSH transports/input channels
/// so dead half-open sockets are detected and replaced immediately.
final class TypingLatencyContext: @unchecked Sendable {
    static let shared = TypingLatencyContext()

    private struct PathSignature: Equatable {
        let status: NWPath.Status
        let network: String
        let interfaces: [String]
    }

    private let lock = NSLock()
    private let monitor = NWPathMonitor()
    private var _hostLabel = "unknown host"
    private var _network = "other"
    private var lastSignature: PathSignature?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }
        monitor.start(queue: DispatchQueue(label: "herdrup.typing-latency.path", qos: .utility))
    }

    /// The machine following terminal streams belong to.
    var hostLabel: String {
        lock.lock(); defer { lock.unlock() }
        return _hostLabel
    }

    /// "Wi-Fi", "cellular", "wired" or "other".
    var network: String {
        lock.lock(); defer { lock.unlock() }
        return _network
    }

    /// The app connected to `host` (the SSH address the transport reports to the recorder),
    /// shown as `label`.
    func connected(host: String, label: String) {
        lock.lock()
        _hostLabel = label
        lock.unlock()
        TypingLatencyRecorder.shared.setLabel(label, forHost: host)
    }

    private func handlePathUpdate(_ path: NWPath) {
        let network = Self.label(for: path)
        let signature = PathSignature(
            status: path.status,
            network: network,
            interfaces: path.availableInterfaces.map(\.name).sorted()
        )
        let (networkChanged, pathTransitioned): (Bool, Bool) = {
            lock.lock()
            defer { lock.unlock() }
            let prevNetwork = _network
            _network = network
            let prevSig = lastSignature
            lastSignature = signature
            let netChanged = prevNetwork != network
            let transitioned = prevSig != nil && prevSig != signature
            return (netChanged, transitioned)
        }()
        if networkChanged { TypingLatencyRecorder.shared.setNetwork(network) }
        if pathTransitioned {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .herdrNetworkPathChanged, object: nil)
            }
        }
    }

    private static func label(for path: NWPath) -> String {
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        return "other"
    }
}
