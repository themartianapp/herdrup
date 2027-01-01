import Foundation
import HerdrKit

/// Makes, lists and ends share links, live (`ShareLinks`) or mocked. The router holds it.
protocol ShareBackend: Sendable {
    func create(_ request: ShareLinkRequest,
                chat: @Sendable () async throws -> GuestInviteCreated) async throws -> ShareLinkMade
    func discard(_ made: ShareLinkMade,
                 cancelChat: @Sendable (_ inviteID: String) async throws -> Void) async -> [String]
    func list() async throws -> [SharedLink]
    /// Without it `list` has only what was shared on this device.
    func isSignedIn() async -> Bool
    func agentNames(of link: SharedLink) async -> [String]?
    func stop(id: String, machines: [McpConnectionMachine]) async throws
}

extension ShareLinks: ShareBackend {}

/// Makes one share for the open sheet. The work outlives the sheet: a link that is ready only
/// after the sheet closed was never seen, so it is taken back whole. What cannot be taken back
/// stays listed in Settings → Shared.
@MainActor
final class ShareLinkMaker: ObservableObject {
    @Published private(set) var creating = false
    @Published private(set) var made: ShareLinkMade?
    @Published private(set) var failure: String?
    /// Set by the sheet as it appears and closes.
    var closed = false

    func create(_ request: ShareLinkRequest, client: HerdrClient, machine: String?,
                chat: @escaping @Sendable () async throws -> GuestInviteCreated) {
        guard !creating else { return }
        creating = true
        failure = nil
        Task {
            defer { creating = false }
            let shares = McpConnectRouter.shared.shares
            do {
                let link = try await shares.create(request, chat: chat)
                guard closed else {
                    made = link
                    return
                }
                _ = await shares.discard(link) { id in
                    try await client.guestCancelInvite(id, machine: machine)
                }
            } catch {
                let refused = error as? ShareLinkFailure
                failure = [GuestAdminError.message(refused?.cause ?? error, agentName: request.what), refused?.leftover]
                    .compactMap { $0 }.joined(separator: " ")
            }
        }
    }
}

#if DEBUG
/// Share links for UI tests (`HERDR_MOCK_SHARE_LINKS`, see `GuestShareMock`). Without it the
/// app reads as signed out: links are for the browser only and no AI app is listed.
actor ShareLinkMock: ShareBackend {
    /// `HERDR_MOCK_SHARE_LINKS` is set, so links work in AI apps too.
    nonisolated let offered: Bool
    /// `stop-fails-once`: the first AI app stopped answers with an error.
    private var stopFails: Bool
    private var links: [SharedLink] = []

    static func fromEnvironment() -> ShareLinkMock { ShareLinkMock(environment: UITestConfig.environment) }

    private init(environment: [String: String]) {
        let mode = environment["HERDR_MOCK_SHARE_LINKS"]
        offered = mode != nil
        stopFails = mode == "stop-fails-once"
        guard mode != nil else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let day: Int64 = 86_400_000
        let machine = McpConnectionMachine(hostID: "host-studio", machineLabel: GuestShareMock.machineLabel,
                                           grantID: "grant-studio", agentCount: 1)
        if environment["HERDR_MOCK_ACCOUNT_PEOPLE"] == "1" {
            links = [
                SharedLink(id: "app-nike", name: "Nike", open: false, known: true, clientName: "Claude",
                           agents: ["llm-opt"], machines: [machine], guestInviteID: "inv-nike",
                           createdMs: nowMs - 2 * day, lastUsedMs: nowMs - 3_600_000),
                SharedLink(id: "app-sam", name: "sam", open: false, known: false, clientName: "ChatGPT",
                           machines: [machine], createdMs: nowMs - day),
            ]
        }
        if environment["HERDR_MOCK_GUEST_INVITE"] == "1" {
            links.append(SharedLink(id: "app-inv-sam", name: "sam", open: true, known: true, agents: ["llm-opt"],
                                    machines: [machine], guestInviteID: "inv-sam", createdMs: nowMs - 60_000,
                                    expiresMs: nowMs + 7 * day))
        }
    }

    func isSignedIn() -> Bool { offered }

    func create(_ request: ShareLinkRequest,
                chat: @Sendable () async throws -> GuestInviteCreated) async throws -> ShareLinkMade {
        let created: GuestInviteCreated
        do { created = try await chat() } catch { throw ShareLinkFailure(cause: error, leftover: nil) }
        guard offered else {
            return ShareLinkMade(created: created, url: created.shareableWebURL, reason: .signedOut)
        }
        let id = "app-\(created.invite.inviteID)"
        links.append(SharedLink(
            id: id, name: request.name, open: true, known: true, agents: request.agentNames,
            machines: [McpConnectionMachine(hostID: "host-studio", machineLabel: request.machineLabel,
                                            grantID: "grant-\(id)", agentCount: request.terminalIDs.count)],
            guestInviteID: created.invite.inviteID, createdMs: Int64(clamping: created.invite.createdMs ?? 0),
            expiresMs: created.invite.expiresMs.map { Int64(clamping: $0) }))
        let url = "\(McpConnectModel.gatewayOrigin)/i/\(String(repeating: "m", count: 43))/\(String(repeating: "c", count: 34))"
        return ShareLinkMade(created: created, url: url, reason: nil, appID: id)
    }

    func discard(_ made: ShareLinkMade,
                 cancelChat: @Sendable (_ inviteID: String) async throws -> Void) async -> [String] {
        links.removeAll { $0.id == made.appID }
        try? await cancelChat(made.created.invite.inviteID)
        return []
    }

    func list() async throws -> [SharedLink] { links }

    func agentNames(of link: SharedLink) async -> [String]? { link.agents.isEmpty ? ["llm-opt"] : link.agents }

    func stop(id: String, machines: [McpConnectionMachine]) async throws {
        if stopFails {
            stopFails = false
            throw McpGatewayError.message("Couldn't revoke access on \(GuestShareMock.machineLabel) (timed out)")
        }
        links.removeAll { $0.id == id }
    }
}
#endif
