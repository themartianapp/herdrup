import Foundation

/// Chooses the initial harness kind for the New agent sheet when the user has
/// not picked one yet.
///
/// Order of preference:
/// 1. `last` if it is still offered in `offered`.
/// 2. `"omp"` if it is offered in `offered`.
/// 3. `current` if it is still offered in `offered`, else the first kind in `offered` (or `current`).
public enum NewAgentDefaultKind {
    public static let preferred = "omp"

    public static func pick(offered: [String], last: String?, current: String = "claude") -> String {
        if let last, offered.contains(last) {
            return last
        }
        if offered.contains(preferred) {
            return preferred
        }
        if offered.contains(current) {
            return current
        }
        return offered.first ?? current
    }
}
