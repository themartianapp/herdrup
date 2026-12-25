import Foundation

/// Which error state a guest share enters when loading its listing fails.
///
/// A signed-out HerdrUp account is its own state (`.signedOut`), never "Can't reach"
/// (`.failed`): the machine itself is fine, and the UI offers Sign in instead of a
/// per-share error card.
public enum GuestShareFailureState: Equatable, Sendable {
    /// The share needs a signed-in HerdrUp account.
    case signedOut
    /// The host is offline.
    case offline
    /// Access was revoked or this device was removed from the share.
    case lost
    /// Any other relay, transport, or host failure.
    case failed

    /// Classifies an error thrown while loading a guest share.
    public static func classify(_ error: Error) -> GuestShareFailureState {
        if case AccountError.signedOut = error { return .signedOut }
        if case AccountStatementFailure.signedOut = error { return .signedOut }
        guard let guest = GuestError.classify(error) else { return .failed }
        switch guest {
        case .accountStatement(.signedOut), .refused(.accountRequired):
            return .signedOut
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
    /// Machine identity: host id plus host public key (display labels are not unique).
    public struct MachineKey: Hashable, Sendable {
        public let hostID: String
        public let hostPublicKey: Data

        public init(hostID: String, hostPublicKey: Data) {
            self.hostID = hostID
            self.hostPublicKey = hostPublicKey
        }

        public init(_ endpoint: RelayEndpoint) {
            self.hostID = endpoint.hostID
            self.hostPublicKey = endpoint.hostPublicKey
        }
    }

    /// One machine's grouped partition.
    public struct MachineGroup: Equatable, Sendable {
        public let machine: MachineKey
        public let partition: SharedMachineHomePartition

        public init(machine: MachineKey, partition: SharedMachineHomePartition) {
            self.machine = machine
            self.partition = partition
        }
    }

    /// Opened shares on this machine that render normally (device-only shares, or all
    /// shares when signed in).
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
                signedOutPeerIDs: Set<GuestAccess.ID> = []) {
        var active: [GuestAccess] = []
        var signedOut: [GuestAccess] = []
        for peer in peers {
            if (!accountSignedIn && peer.accountBound) || signedOutPeerIDs.contains(peer.id) {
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

    /// Groups shares across one or more machines by `(hostID, hostPublicKey)` in first-seen
    /// order and partitions each machine independently.
    public static func groupByMachine(
        peers: [GuestAccess],
        synced: [AccountShare] = [],
        accountSignedIn: Bool,
        signedOutPeerIDs: Set<GuestAccess.ID> = []
    ) -> [MachineGroup] {
        var order: [MachineKey] = []
        var peersByMachine: [MachineKey: [GuestAccess]] = [:]
        var syncedByMachine: [MachineKey: [AccountShare]] = [:]

        for peer in peers {
            let key = MachineKey(peer.endpoint)
            if peersByMachine[key] == nil && syncedByMachine[key] == nil {
                order.append(key)
            }
            peersByMachine[key, default: []].append(peer)
        }
        for share in synced {
            let key = MachineKey(share.endpoint)
            if peersByMachine[key] == nil && syncedByMachine[key] == nil {
                order.append(key)
            }
            syncedByMachine[key, default: []].append(share)
        }

        return order.map { key in
            MachineGroup(
                machine: key,
                partition: SharedMachineHomePartition(
                    peers: peersByMachine[key] ?? [],
                    synced: syncedByMachine[key] ?? [],
                    accountSignedIn: accountSignedIn,
                    signedOutPeerIDs: signedOutPeerIDs
                )
            )
        }
    }
}
