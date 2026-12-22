import Foundation
import Testing
@testable import HerdrKit

@Suite("SideTerminalKeyRouter")
struct SideTerminalKeyRouterTests {
    private let router = SideTerminalKeyRouter()

    private func decodeAgent(_ json: String) throws -> AgentInfo {
        try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    @Test("selected shell receives Escape, Enter, and raw sequences instead of the agent")
    func selectedShellRoutesToShellOnly() throws {
        let agent = try decodeAgent(#"{"pane_id":"w9:p1","agent":"omp","agent_status":"idle"}"#)
        let target = router.target(
            selectedShellPaneID: "w9:p21",
            resolvedShellPaneID: "w9:p21",
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: agent,
            actsAsGuest: false
        )
        #expect(target == .shell(paneID: "w9:p21"))
        #expect(router.isInputEnabled(target: target, agentInputBusy: true))
        #expect(router.jumpTarget(for: target) == .shell(paneID: "w9:p21"))
        #expect(router.plan(.named("Escape"), target: target, agentInputBusy: true) == .rawText(pane: "w9:p21", "\u{1b}"))
        #expect(router.plan(.named("Enter"), target: target, agentInputBusy: true) == .rawText(pane: "w9:p21", "\r"))
        #expect(router.plan(.rawSequence("\u{1b}[1;5H"), target: target) == .rawText(pane: "w9:p21", "\u{1b}[1;5H"))
        #expect(router.plan(.rawSequence("\u{03}"), target: target) == .rawText(pane: "w9:p21", "\u{03}"))
    }

    @Test("disappeared or exited shell disables the row and never falls back to the agent")
    func missingOrExitedShellNeverFallsBackToAgent() throws {
        let agent = try decodeAgent(#"{"pane_id":"w9:p1","agent":"omp","agent_status":"idle"}"#)
        let missing = router.target(
            selectedShellPaneID: "w9:p21",
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: agent,
            actsAsGuest: false
        )
        #expect(missing == .unavailable)
        #expect(!router.isInputEnabled(target: missing, agentInputBusy: false))
        #expect(router.jumpTarget(for: missing) == nil)
        if case .refused = router.plan(.named("Enter"), target: missing) {
            // expected
        } else {
            Issue.record("Missing shell must refuse keys instead of falling back to the agent")
        }

        let exited = router.target(
            selectedShellPaneID: "w9:p21",
            resolvedShellPaneID: "w9:p21",
            shellExited: true,
            agentPaneID: "w9:p1",
            agent: agent,
            actsAsGuest: false
        )
        #expect(exited == .unavailable)
        #expect(!router.isInputEnabled(target: exited, agentInputBusy: false))
        #expect(router.jumpTarget(for: exited) == nil)
    }

    @Test("agent pane routes active agent via agent.send_keys and blocked agent via raw bytes")
    func agentPaneRoutesLikeTerminalTab() throws {
        let idle = try decodeAgent(#"{"pane_id":"w9:p1","agent":"omp","agent_status":"idle"}"#)
        let idleTarget = router.target(
            selectedShellPaneID: nil,
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: idle,
            actsAsGuest: false
        )
        #expect(idleTarget == .agent(paneID: "w9:p1", mode: .intent))
        #expect(router.plan(.named("Enter"), target: idleTarget) == .keys(pane: "w9:p1", ["Enter"]))
        #expect(router.plan(.named("Escape"), target: idleTarget) == .keys(pane: "w9:p1", ["Escape"]))
        #expect(router.jumpTarget(for: idleTarget) == .agent)

        // Side terminal drives the terminal, not the chat composer: a blocked agent uses rawKeys.
        let blocked = try decodeAgent(#"{"pane_id":"w9:p1","agent":"omp","agent_status":"blocked"}"#)
        let blockedTarget = router.target(
            selectedShellPaneID: nil,
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: blocked,
            actsAsGuest: false
        )
        #expect(blockedTarget == .agent(paneID: "w9:p1", mode: .rawKeys))
        #expect(router.plan(.named("Enter"), target: blockedTarget) == .rawText(pane: "w9:p1", "\r"))
    }

    @Test("guest, archived, hibernated, or busy agent disables input appropriately")
    func disabledStatesRespectPermissionsAndBusy() throws {
        let idle = try decodeAgent(#"{"pane_id":"w9:p1","agent":"omp","agent_status":"idle"}"#)
        let guestTarget = router.target(
            selectedShellPaneID: nil,
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: idle,
            actsAsGuest: true
        )
        #expect(guestTarget == .unavailable)
        #expect(!router.isInputEnabled(target: guestTarget, agentInputBusy: false))

        let archived = try decodeAgent(#"{"pane_id":"w9:p1","agent":"omp","archived":{"by":"owner"}}"#)
        let archivedTarget = router.target(
            selectedShellPaneID: nil,
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: archived,
            actsAsGuest: false
        )
        #expect(archivedTarget == .unavailable)

        let hibernated = try decodeAgent(#"{"pane_id":"w9:p1","agent":"omp","hibernated":true}"#)
        let hibernatedTarget = router.target(
            selectedShellPaneID: nil,
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: hibernated,
            actsAsGuest: false
        )
        #expect(hibernatedTarget == .unavailable)

        let busyTarget = router.target(
            selectedShellPaneID: nil,
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: idle,
            actsAsGuest: false
        )
        #expect(!router.isInputEnabled(target: busyTarget, agentInputBusy: true))
        #expect(router.jumpTarget(for: busyTarget) == .agent)
    }
}
