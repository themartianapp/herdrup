import Foundation

/// Which error state a guest share enters when loading its listing fails.
///
/// A signed-out HerdrUp account is its own state (`.signedOut`), never "Can't reach"
/// (`.failed`): the machine itself is fine, and the UI offers Sign in instead of a
/// per-share error card.
public enum GuestShareFailureState: Equatable, Sendable {
    /// The share needs a signed-in HerdrUp account and this device is signed out.
    case signedOut
    /// The host asked for the HerdrUp account while this device is already signed in
    /// (for example, a share saved locally without its account flag). Offer Try again
    /// instead of telling a signed-in user they are signed out.
    case accountCheckFailed
    /// The host is offline.
    case offline
    /// Access was revoked or this device was removed from the share.
    case lost
    /// Any other relay, transport, or host failure.
    case failed

    /// Classifies an error thrown while loading a guest share.
    public static func classify(_ error: Error, accountSignedIn: Bool = false) -> GuestShareFailureState {
        if case AccountError.signedOut = error { return .signedOut }
        if case AccountStatementFailure.signedOut = error { return .signedOut }
        guard let guest = GuestError.classify(error) else { return .failed }
        switch guest {
        case .accountStatement(.signedOut):
            return .signedOut
        case .refused(.accountRequired):
            return accountSignedIn ? .accountCheckFailed : .signedOut
        case .hostOffline:
            return .offline
        default:
            return guest.isAccessLost ? .lost : .failed
        }
    }
}

/// Partitions a shared machine's shares for the guest machine home: shares that stay
/// visible as normal rows vs. shares that need a signed-in HerdrUp account and collapse
/// into ONE machine-level "You're signed out" notice.
public struct SharedMachineHomePartition: Equatable, Sendable {
    /// Opened shares on this machine that render normally (device-only shares, peers
    /// currently holding an open pane, or all shares when signed in).
    public let activePeers: [GuestAccess]
    /// Opened shares on this machine that currently need the user to sign in.
    public let signedOutPeers: [GuestAccess]
    /// Unopened account-synced shares on this machine that render as rows (empty when signed out).
    public let activeSynced: [AccountShare]
    /// Unopened account-synced shares on this machine waiting on sign-in.
    public let signedOutSynced: [AccountShare]

    /// True when at least one share on this machine needs a signed-in HerdrUp account,
    /// so the machine home renders ONE signed-out notice for all of them.
    public var showsSignedOutNotice: Bool {
        !signedOutPeers.isEmpty || !signedOutSynced.isEmpty
    }

    public init(peers: [GuestAccess], synced: [AccountShare] = [], accountSignedIn: Bool,
                signedOutPeerIDs: Set<GuestAccess.ID> = [],
                heldPeerIDs: Set<GuestAccess.ID> = []) {
        var active: [GuestAccess] = []
        var signedOut: [GuestAccess] = []
        for peer in peers {
            let needsSignIn = !accountSignedIn && (peer.accountBound || signedOutPeerIDs.contains(peer.id))
            if needsSignIn && !heldPeerIDs.contains(peer.id) {
                signedOut.append(peer)
            } else {
                active.append(peer)
            }
        }
        self.activePeers = active
        self.signedOutPeers = signedOut
        if accountSignedIn {
            self.activeSynced = synced
            self.signedOutSynced = []
        } else {
            self.activeSynced = []
            self.signedOutSynced = synced
        }
    }
}
