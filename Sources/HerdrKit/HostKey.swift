import Foundation

/// A stable per-host bucket key for scoping app-side state to one SSH connection.
public enum HostKey {
    /// `host:port`, with the host lowercased and stripped of brackets + trailing dots so common
    /// spellings of the same box share one bucket. This is NOT the pin-grade IPv6 canonicalization the
    /// host-key policy uses — a rare IPv6 re-spelling here only splits a cosmetic bucket,
    /// never a security boundary, so the cheaper normalization is deliberate.
    public static func canonical(host: String, port: UInt16) -> String {
        var h = host.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        h = h.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        return "\(h):\(port)"
    }
}
