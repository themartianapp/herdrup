import Foundation

/// Decides whether `SharedMachineHomeView` shows the one-share home or the machine's list of
/// shares, holding back a switch triggered by a background account sync while a share has an
/// open pane or an in-flight folder notification (#1395, #1410, #1411).
public struct SharedMachineHomeSwitch: Equatable, Sendable {
    /// Which home `SharedMachineHomeView` renders.
    public enum Home: Equatable, Sendable {
        case single(GuestAccess.ID)
        case list
    }

    private enum HoldKind: Equatable, Sendable {
        case single
        case list
    }

    /// Active holds keyed by share ID so closing one share's pane on the machine list never
    /// clears another share's protection (#1411).
    private var holds: [GuestAccess.ID: HoldKind] = [:]

    public init() {}

    /// Whether a share's home must stay mounted across a background sync: true while its pane
    /// is open or a tapped folder notification is waiting for its roster (#1410).
    public static func shareHoldsHome(showingPane: Bool, folderNavigation: GuestFolderNavigation) -> Bool {
        showingPane || folderNavigation.pendingRoute != nil
    }

    /// Records whether `share` currently holds the home it was opened in.
    /// Closing a share clears only that share's hold, leaving any other share's hold intact.
    public mutating func setHold(_ active: Bool, for share: GuestAccess.ID, inSingleHome: Bool) {
        if active {
            holds[share] = inSingleHome ? .single : .list
        } else {
            holds.removeValue(forKey: share)
        }
    }

    /// The home to show for the machine's current live `peers` and unopened `syncedCount`.
    /// When any live peer holds its home, that home stays mounted; otherwise a single live
    /// peer with no unopened synced shares uses the one-share home, and anything else uses
    /// the machine list.
    public func home(peers: [GuestAccess.ID], syncedCount: Int) -> Home {
        for peer in peers {
            if let kind = holds[peer] {
                switch kind {
                case .single: return .single(peer)
                case .list: return .list
                }
            }
        }
        if peers.count == 1 && syncedCount == 0, let only = peers.first {
            return .single(only)
        }
        return .list
    }

    /// Convenience for callers holding `[GuestAccess]`: returns the share shown as the whole
    /// home, or `nil` for the machine's list of shares.
    public func singleHome(peers: [GuestAccess], syncedCount: Int) -> GuestAccess? {
        guard case .single(let id) = home(peers: peers.map(\.id), syncedCount: syncedCount) else {
            return nil
        }
        return peers.first { $0.id == id }
    }
}
