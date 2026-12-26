import Foundation

/// Decides whether `SharedMachineHomeView` shows the one-share home or the machine's list of
/// shares, holding back a switch triggered by a background account sync while a share has an
/// open pane or an in-flight folder notification (#1395, #1410, #1411).
public struct SharedMachineHomeSwitch: Equatable, Sendable {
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

    /// Share IDs currently holding a home mounted (an open pane or pending folder navigation).
    public var heldPeerIDs: Set<GuestAccess.ID> {
        Set(holds.keys)
    }

    /// Drops holds for shares that are no longer in `livePeers`, so a share removed while held
    /// does not re-apply a stale hold if it later returns (#1423).
    public mutating func prune(livePeers: [GuestAccess.ID]) {
        let live = Set(livePeers)
        holds = holds.filter { live.contains($0.key) }
    }

    /// The share ID to show as the one-share home, or `nil` for the machine's list of shares.
    /// When any live peer holds its home, that home stays mounted; otherwise a single live
    /// peer with no unopened synced shares uses the one-share home, and anything else uses
    /// the machine list.
    func singleHomeID(peers: [GuestAccess.ID], syncedCount: Int) -> GuestAccess.ID? {
        for peer in peers {
            if let kind = holds[peer] {
                switch kind {
                case .single: return peer
                case .list: return nil
                }
            }
        }
        if peers.count == 1 && syncedCount == 0, let only = peers.first {
            return only
        }
        return nil
    }

    /// The share shown as the whole home, or `nil` for the machine's list of shares.
    public func singleHome(peers: [GuestAccess], syncedCount: Int) -> GuestAccess? {
        guard let id = singleHomeID(peers: peers.map(\.id), syncedCount: syncedCount) else {
            return nil
        }
        return peers.first { $0.id == id }
    }
}
