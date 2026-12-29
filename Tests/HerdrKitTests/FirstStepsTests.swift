import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import HerdrKit

final class FirstStepsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "FirstStepsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private var _status: Int?

        init(status: Int?) { _status = status }

        var requests: [URLRequest] { lock.withLock { _requests } }
        var status: Int? {
            get { lock.withLock { _status } }
            set { lock.withLock { _status = newValue } }
        }

        var send: UsagePing.Send {
            { request in
                self.lock.withLock {
                    self._requests.append(request)
                    return self._status
                }
            }
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now: Date
        init(_ now: Date) { _now = now }
        var now: Date {
            get { lock.withLock { _now } }
            set { lock.withLock { _now = newValue } }
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_798_400_000)

    private func makeNewInstall(relay: Relay, clock: Clock) -> FirstSteps {
        XCTAssertTrue(FirstSteps.decideEligibility(hasPriorData: false, in: defaults, now: clock.now))
        return FirstSteps(defaults: defaults, now: { clock.now }, send: relay.send)
    }

    private func jsonObject(_ request: URLRequest) throws -> [String: Any] {
        let body = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    // MARK: Request & Body Schema

    func testRequestFormatAndAllSevenStepBodies() async throws {
        let clock = Clock(t0)
        let relay = Relay(status: 204)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        let id = Base64URL.encode(Data(repeating: 0xAB, count: 16))
        defaults.set(id, forKey: UsagePing.Key.install)

        let steps: [FirstSteps.Step] = [
            .opened,
            .connectTried,
            .connectFailed(.noAnswer),
            .connected(.ordinary),
            .agentSeen,
            .messageSent,
            .pushAllowed,
        ]
        for step in steps {
            let ok = await tracker.record(step, platform: .ios, version: "1.4.0", build: "231")
            XCTAssertTrue(ok, "expected 204 for \(step)")
        }

        XCTAssertEqual(relay.requests.count, 7)
        for request in relay.requests {
            XCTAssertEqual(request.url?.absoluteString, "https://guest.herdrup.themartian.app/v1/first-step")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.allHTTPHeaderFields?.count, 1)
        }

        let expected: [String] = [
            #"{"v":1,"install":"q6urq6urq6urq6urq6urqw","app":"ios","version":"1.4.0","build":"231","step":"opened"}"#,
            #"{"v":1,"install":"q6urq6urq6urq6urq6urqw","app":"ios","version":"1.4.0","build":"231","step":"connect_tried"}"#,
            #"{"v":1,"install":"q6urq6urq6urq6urq6urqw","app":"ios","version":"1.4.0","build":"231","step":"connect_failed","reason":"no_answer"}"#,
            #"{"v":1,"install":"q6urq6urq6urq6urq6urqw","app":"ios","version":"1.4.0","build":"231","step":"connected","herdr":"ordinary"}"#,
            #"{"v":1,"install":"q6urq6urq6urq6urq6urqw","app":"ios","version":"1.4.0","build":"231","step":"agent_seen"}"#,
            #"{"v":1,"install":"q6urq6urq6urq6urq6urqw","app":"ios","version":"1.4.0","build":"231","step":"message_sent"}"#,
            #"{"v":1,"install":"q6urq6urq6urq6urq6urqw","app":"ios","version":"1.4.0","build":"231","step":"push_allowed"}"#,
        ]
        for (req, want) in zip(relay.requests, expected) {
            let body = try XCTUnwrap(req.httpBody)
            XCTAssertEqual(String(decoding: body, as: UTF8.self), want)
            let obj = try jsonObject(req)
            let stepName = obj["step"] as? String
            if stepName == "connected" {
                XCTAssertNotNil(obj["herdr"])
                XCTAssertNil(obj["reason"])
            } else if stepName == "connect_failed" {
                XCTAssertNotNil(obj["reason"])
                XCTAssertNil(obj["herdr"])
            } else {
                XCTAssertNil(obj["herdr"])
                XCTAssertNil(obj["reason"])
            }
        }
    }

    func testBodyValidatesFieldsAndSupportsAllPlatformsAndKinds() throws {
        let id = Base64URL.encode(Data(repeating: 0, count: 16))
        for (platform, wire) in [(UsagePing.Platform.ios, "ios"), (.ipados, "ipados"), (.macosCatalyst, "macos-catalyst")] {
            let data = try XCTUnwrap(FirstSteps.body(install: id, platform: platform, version: "2.0", build: "9", step: .connected(.ours)))
            XCTAssertEqual(
                String(decoding: data, as: UTF8.self),
                #"{"v":1,"install":"AAAAAAAAAAAAAAAAAAAAAA","app":"\#(wire)","version":"2.0","build":"9","step":"connected","herdr":"ours"}"#
            )
        }
        XCTAssertNil(FirstSteps.body(install: "short", platform: .ios, version: "1.0", build: "1", step: .opened))
        XCTAssertNil(FirstSteps.body(install: id, platform: .ios, version: "1.0 beta", build: "1", step: .opened))
        XCTAssertNil(FirstSteps.body(install: id, platform: .ios, version: "1.0", build: "", step: .opened))
    }

    // MARK: New Installs Only (Updates & Undecided)

    func testUpdateWithExistingInstallIDIsNotNewAndSendsNothing() async {
        defaults.set(UsagePing.makeInstallID(), forKey: UsagePing.Key.install)
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        XCTAssertFalse(FirstSteps.decideEligibility(hasPriorData: false, in: defaults, now: clock.now))
        let tracker = FirstSteps(defaults: defaults, now: { clock.now }, send: relay.send)

        let count = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        let sent = await tracker.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(count, 0)
        XCTAssertFalse(sent)
        XCTAssertTrue(relay.requests.isEmpty)
    }

    func testUpdateWithSavedComputerOrPriorSettingIsNotNew() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        // Saved computer passed via hasPriorData
        XCTAssertFalse(FirstSteps.decideEligibility(hasPriorData: true, in: defaults, now: clock.now))
        let tracker = FirstSteps(defaults: defaults, now: { clock.now }, send: relay.send)
        let sent = await tracker.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(sent)
        XCTAssertTrue(relay.requests.isEmpty)

        // Prior setting key in UserDefaults
        let suite2 = "FirstStepsTests.priorSetting.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: suite2)!
        defer { defaults2.removePersistentDomain(forName: suite2) }
        defaults2.set(14.0, forKey: "terminal.fontSize")
        XCTAssertFalse(FirstSteps.decideEligibility(hasPriorData: false, in: defaults2, now: clock.now))
        let tracker2 = FirstSteps(defaults: defaults2, now: { clock.now }, send: relay.send)
        let sent2 = await tracker2.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(sent2)
        XCTAssertTrue(relay.requests.isEmpty)
    }

    func testUndecidedInstallSendsNothing() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        // decideEligibility never called
        let tracker = FirstSteps(defaults: defaults, now: { clock.now }, send: relay.send)
        let count = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(count, 0)
        XCTAssertTrue(relay.requests.isEmpty)
    }

    func testEligibilityDecisionIsPermanentAcrossLaterLaunches() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        // Brand-new install decided once
        XCTAssertTrue(FirstSteps.decideEligibility(hasPriorData: false, in: defaults, now: clock.now))
        // Later launch now has an install ID and saved computer: must STAY new
        defaults.set(UsagePing.makeInstallID(), forKey: UsagePing.Key.install)
        XCTAssertTrue(FirstSteps.decideEligibility(hasPriorData: true, in: defaults, now: clock.now + 3600))

        let tracker = FirstSteps(defaults: defaults, now: { clock.now + 3600 }, send: relay.send)
        let sent = await tracker.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(sent)
        XCTAssertEqual(relay.requests.count, 1)

        // Existing install stays existing even if prior data is later deleted
        let suite2 = "FirstStepsTests.existingPermanent.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: suite2)!
        defer { defaults2.removePersistentDomain(forName: suite2) }
        XCTAssertFalse(FirstSteps.decideEligibility(hasPriorData: true, in: defaults2, now: clock.now))
        XCTAssertFalse(FirstSteps.decideEligibility(hasPriorData: false, in: defaults2, now: clock.now + 3600))
    }

    // MARK: 14-Day Window & Clock Set Back

    func testStopsAfter14DaysAndClockSetBackDoesNotReopen() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        // Day 0 works
        let day0 = await tracker.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(day0)

        // Just before 14 days still works
        clock.now = t0.addingTimeInterval(FirstSteps.windowDuration - 60)
        let day13 = await tracker.record(.connectTried, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(day13)

        // At exactly 14 days: stops for good
        clock.now = t0.addingTimeInterval(FirstSteps.windowDuration)
        let day14 = await tracker.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(day14)
        XCTAssertEqual(relay.requests.count, 2)

        // Clock set back to day 1: must NOT reopen
        clock.now = t0.addingTimeInterval(86_400)
        let reopened = await tracker.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(reopened)
        XCTAssertEqual(relay.requests.count, 2)
    }

    func testClockSetBackBeforeStartDoesNotExtendWindow() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        // Advance to day 10, then set clock back to before t0
        clock.now = t0.addingTimeInterval(10 * 86_400)
        let day10 = await tracker.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(day10)

        clock.now = t0.addingTimeInterval(-5 * 86_400)
        let dayMinus5 = await tracker.record(.connectTried, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(dayMinus5)

        // Move to day 14 from original t0 -> expires
        clock.now = t0.addingTimeInterval(FirstSteps.windowDuration)
        let day14 = await tracker.record(.agentSeen, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(day14)
        XCTAssertEqual(relay.requests.count, 2)
    }

    // MARK: Once Each, 204 Only, Offline Catch-Up, Bounded Retries

    func testEachStepSentAtMostOnceAfter204() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        let first = await tracker.record(.agentSeen, platform: .ios, version: "1.4.0", build: "231")
        let second = await tracker.record(.agentSeen, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertEqual(relay.requests.count, 1)
    }

    func testOfflineStepsAreQueuedAndSentLaterWithin14Days() async throws {
        let relay = Relay(status: nil) // offline
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        let launch1 = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        let tried = await tracker.record(.connectTried, platform: .ios, version: "1.4.0", build: "231")
        let failed = await tracker.record(.connectFailed(.hostKey), platform: .ios, version: "1.4.0", build: "231")
        let connected = await tracker.record(.connected(.ordinary), platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(launch1, 0)
        XCTAssertFalse(tried)
        XCTAssertFalse(failed)
        XCTAssertFalse(connected)
        XCTAssertEqual(relay.requests.count, 4, "one attempt each while offline, no retry loop")

        // Next day, back online: foregrounded sends all 4 pending steps once
        clock.now = t0.addingTimeInterval(86_400)
        relay.status = 204
        let launch2 = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(launch2, 4)
        XCTAssertEqual(relay.requests.count, 8)

        let sentSteps = try Set(relay.requests.suffix(4).map { try XCTUnwrap(try jsonObject($0)["step"] as? String) })
        XCTAssertEqual(sentSteps, ["opened", "connect_tried", "connect_failed", "connected"])

        // Launch 3 sends nothing
        let launch3 = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(launch3, 0)
        XCTAssertEqual(relay.requests.count, 8)
    }

    func testNon204DoesNotMarkSentAndStopsAfterMaxAttempts() async {
        let relay = Relay(status: 500)
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        // 200 is not 204, so it must not be treated as accepted
        relay.status = 200
        let ok200 = await tracker.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(ok200)

        relay.status = 500
        for _ in 1..<FirstSteps.maxAttempts {
            let accepted = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
            XCTAssertEqual(accepted, 0)
        }
        XCTAssertEqual(relay.requests.count, FirstSteps.maxAttempts)

        // Exhausted: even if relay recovers to 204, no further attempts are made
        relay.status = 204
        let afterCap = await tracker.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        let flushed = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(afterCap)
        XCTAssertEqual(flushed, 0)
        XCTAssertEqual(relay.requests.count, FirstSteps.maxAttempts)
    }

    // MARK: connect_failed Rules

    func testConnectFailedIgnoredAfterConnected() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        let connected = await tracker.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")
        let failedLater = await tracker.record(.connectFailed(.noAnswer), platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(connected)
        XCTAssertFalse(failedLater)
        XCTAssertEqual(relay.requests.count, 1)
    }

    func testConnectFailedKeepsFirstReasonOnly() async throws {
        let relay = Relay(status: nil) // offline
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        _ = await tracker.record(.connectFailed(.herdrMissing), platform: .ios, version: "1.4.0", build: "231")
        for _ in 0...FirstSteps.maxAttempts {
            _ = await tracker.record(.connectFailed(.loginRefused), platform: .ios, version: "1.4.0", build: "231")
        }
        XCTAssertEqual(relay.requests.count, 1, "polling must not spend the retry budget")
        relay.status = 204
        let accepted = await tracker.flushPending(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(accepted, 1)
        let obj = try jsonObject(try XCTUnwrap(relay.requests.last))
        XCTAssertEqual(obj["step"] as? String, "connect_failed")
        XCTAssertEqual(obj["reason"] as? String, "herdr_missing")
    }

    // MARK: Switch Off / On

    func testSwitchOffStoresNothingAndOnSendsOnlyLaterSteps() async throws {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        // First step sent while on
        let opened = await tracker.record(.opened, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(opened)
        let firstID = try XCTUnwrap(defaults.string(forKey: UsagePing.Key.install))

        // Queue one step offline, then turn switch off: pending must be cleared
        relay.status = nil
        _ = await tracker.record(.connectTried, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertNotNil(defaults.data(forKey: FirstSteps.Key.pending))

        UsagePing.setEnabled(false, in: defaults)
        XCTAssertNil(defaults.data(forKey: FirstSteps.Key.pending), "turning switch off clears pending steps")

        // While off, steps are neither stored nor sent
        relay.status = 204
        let whileOff = await tracker.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")
        XCTAssertFalse(whileOff)
        XCTAssertNil(defaults.data(forKey: FirstSteps.Key.pending))
        XCTAssertEqual(relay.requests.count, 2)

        // Turn switch back on: previously skipped steps are NOT sent
        UsagePing.setEnabled(true, in: defaults)
        let secondID = try XCTUnwrap(defaults.string(forKey: UsagePing.Key.install))
        XCTAssertNotEqual(secondID, firstID)
        let flushed = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(flushed, 0, "opened already sent; steps from while-off were not stored")
        XCTAssertEqual(relay.requests.count, 2)

        // A new step after switching back on IS sent with the new install ID
        let later = await tracker.record(.messageSent, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(later)
        let body = try jsonObject(try XCTUnwrap(relay.requests.last))
        XCTAssertEqual(body["step"] as? String, "message_sent")
        XCTAssertEqual(body["install"] as? String, secondID)
    }

    // MARK: Demo

    func testDemoNeverStoresOrSendsSteps() async {
        let relay = Relay(status: 204)
        let clock = Clock(t0)
        let tracker = makeNewInstall(relay: relay, clock: clock)

        let steps: [FirstSteps.Step] = [
            .opened, .connectTried, .connectFailed(.noAnswer),
            .connected(.ours), .agentSeen, .messageSent, .pushAllowed,
        ]
        for step in steps {
            let sent = await tracker.record(step, isDemo: true, platform: .ios, version: "1.4.0", build: "231")
            XCTAssertFalse(sent)
        }
        XCTAssertTrue(relay.requests.isEmpty)
        XCTAssertNil(defaults.data(forKey: FirstSteps.Key.pending))
        XCTAssertNil(defaults.stringArray(forKey: FirstSteps.Key.sent))

        // HerdrClient exposes isDemo for DemoTransport
        let demoClient = HerdrClient(transport: DemoTransport())
        XCTAssertTrue(demoClient.isDemo)
    }

    // MARK: Error Mapping

    func testFailureReasonMappingFromExistingErrors() {
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.connectTimedOut(host: "h", onTailnet: false)), .noAnswer)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.requestTimedOut(host: "h")), .noAnswer)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.connectFailed(path: "p", errno: 61)), .noAnswer)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.closedBeforeResponse), .noAnswer)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.daemonUnavailable(host: "h")), .noAnswer)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.authenticationFailed(host: "h")), .loginRefused)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.passwordAuthUnsupported(host: "h")), .loginRefused)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.hostKeyRejected(host: "h", fingerprint: "fp")), .hostKey)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.herdrNotInstalled(host: "h")), .herdrMissing)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.herdrIncompatible(host: "h")), .herdrTooOld)
        XCTAssertEqual(FirstSteps.FailureReason(error: TransportError.bridgeFailed(stderr: "x")), .other)

        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.noHostKeyToPin), .hostKey)
        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.couldNotPinHostKey), .hostKey)
        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.pairing(.unreachable("h"))), .noAnswer)
        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.pairing(.refused("r"))), .loginRefused)
        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.pairing(.unverifiedReply)), .hostKey)
        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.pairing(.unsupportedVersion(9))), .herdrTooOld)
        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.pairing(.notAPairingCode)), .other)
        XCTAssertEqual(FirstSteps.FailureReason(error: PairingCoordinator.Failure.pairedButCouldNotSave), .other)

        XCTAssertEqual(FirstSteps.FailureReason(error: URLError(.timedOut)), .noAnswer)
        XCTAssertEqual(FirstSteps.FailureReason(error: URLError(.badURL)), .other)
    }

    // MARK: Concurrent Sends & Multi-Pass Flush

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var enterWaiter: CheckedContinuation<Void, Never>?
        private var released = false
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func arriveAndWait() async {
            lock.withLock {
                entered = true
                if let waiter = enterWaiter {
                    enterWaiter = nil
                    waiter.resume()
                }
            }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResume = lock.withLock { () -> Bool in
                    if released { return true }
                    releaseWaiter = cont
                    return false
                }
                if shouldResume { cont.resume() }
            }
        }

        func waitUntilArrived() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let already = lock.withLock { () -> Bool in
                    if entered { return true }
                    enterWaiter = cont
                    return false
                }
                if already { cont.resume() }
            }
        }

        func release() {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                released = true
                let w = releaseWaiter
                releaseWaiter = nil
                return w
            }
            waiter?.resume()
        }
    }

    private final class StepBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [String] = []
        func append(_ item: String) { lock.withLock { _items.append(item) } }
        var items: [String] { lock.withLock { _items } }
    }

    func testStepRecordedWhileFirstSendIsInFlightBothArrive() async throws {
        let clock = Clock(t0)
        XCTAssertTrue(FirstSteps.decideEligibility(hasPriorData: false, in: defaults, now: clock.now))

        let gate = Gate()
        let received = StepBox()
        let tracker = FirstSteps(defaults: defaults, now: { clock.now }) { request in
            let step = request.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .flatMap { $0["step"] as? String } ?? ""
            received.append(step)
            if step == "connected" {
                await gate.arriveAndWait()
            }
            return 204
        }

        let first = Task {
            await tracker.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")
        }
        await gate.waitUntilArrived()

        // Second step recorded while the first answer is still in flight.
        let secondOk = await tracker.record(.agentSeen, platform: .ios, version: "1.4.0", build: "231")
        gate.release()
        let firstOk = await first.value

        XCTAssertTrue(firstOk)
        XCTAssertTrue(secondOk)
        let sent = received.items
        XCTAssertEqual(Set(sent), ["connected", "agent_seen"])
        XCTAssertEqual(sent.count, 2)
        XCTAssertNil(defaults.data(forKey: FirstSteps.Key.pending))
    }

    func testFlushPendingRunsAnotherPassForNewStepWithoutRetryingFailedStep() async throws {
        let clock = Clock(t0)
        XCTAssertTrue(FirstSteps.decideEligibility(hasPriorData: false, in: defaults, now: clock.now))

        // Queue connect_tried and connected while offline.
        let offline = FirstSteps(defaults: defaults, now: { clock.now }) { _ in nil }
        _ = await offline.record(.connectTried, platform: .ios, version: "1.4.0", build: "231")
        _ = await offline.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")

        let gate = Gate()
        let received = StepBox()
        let tracker = FirstSteps(defaults: defaults, now: { clock.now }) { request in
            let step = request.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .flatMap { $0["step"] as? String } ?? ""
            received.append(step)
            if step == "connect_tried" { return 500 }
            if step == "connected" {
                await gate.arriveAndWait()
            }
            return 204
        }

        let flushTask = Task {
            await tracker.flushPending(platform: .ios, version: "1.4.0", build: "231")
        }
        await gate.waitUntilArrived()

        // While `connected` is in flight, foregrounded() enqueues `opened` and calls flushPending,
        // which returns immediately because a flush is already running.
        let nestedCount = await tracker.foregrounded(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(nestedCount, 0)

        gate.release()
        let accepted = await flushTask.value

        XCTAssertEqual(accepted, 2, "connected and the newly queued opened should both be accepted")
        let attempts = received.items
        XCTAssertEqual(attempts.filter { $0 == "connect_tried" }.count, 1,
                       "a step that failed in this run must not be retried in the same run")
        XCTAssertEqual(attempts.filter { $0 == "connected" }.count, 1)
        XCTAssertEqual(attempts.filter { $0 == "opened" }.count, 1)
        XCTAssertEqual(Set(defaults.stringArray(forKey: FirstSteps.Key.sent) ?? []),
                       ["connected", "opened"])
    }

    func testTurningOffAndOnDuringSendCannotReplayAnOldFailure() async {
        let clock = Clock(t0)
        XCTAssertTrue(FirstSteps.decideEligibility(hasPriorData: false, in: defaults, now: clock.now))
        let gate = Gate()
        let tracker = FirstSteps(defaults: defaults, now: { clock.now }) { _ in
            await gate.arriveAndWait()
            return nil
        }
        let pending = Task {
            await tracker.record(.connectTried, platform: .ios, version: "1.4.0", build: "231")
        }
        await gate.waitUntilArrived()
        UsagePing.setEnabled(false, in: defaults)
        UsagePing.setEnabled(true, in: defaults)
        gate.release()
        _ = await pending.value

        let relay = Relay(status: 204)
        let reopened = FirstSteps(defaults: defaults, now: { clock.now }, send: relay.send)
        let replayed = await reopened.flushPending(platform: .ios, version: "1.4.0", build: "231")
        XCTAssertEqual(replayed, 0)
        XCTAssertTrue(relay.requests.isEmpty)
        let later = await reopened.record(.connectTried, platform: .ios, version: "1.4.0", build: "231")
        XCTAssertTrue(later)
    }

    func testTurningSwitchOffMidFlushStopsRemainingSteps() async {
        let clock = Clock(t0)
        XCTAssertTrue(FirstSteps.decideEligibility(hasPriorData: false, in: defaults, now: clock.now))

        let offline = FirstSteps(defaults: defaults, now: { clock.now }) { _ in nil }
        _ = await offline.record(.connected(.ours), platform: .ios, version: "1.4.0", build: "231")
        _ = await offline.record(.agentSeen, platform: .ios, version: "1.4.0", build: "231")

        let gate = Gate()
        let received = StepBox()
        let tracker = FirstSteps(defaults: defaults, now: { clock.now }) { request in
            let step = request.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .flatMap { $0["step"] as? String } ?? ""
            received.append(step)
            if step == "agent_seen" {
                await gate.arriveAndWait()
            }
            return 204
        }

        let flushTask = Task {
            await tracker.flushPending(platform: .ios, version: "1.4.0", build: "231")
        }
        await gate.waitUntilArrived()

        // Turn the switch off while the first step is in flight.
        UsagePing.setEnabled(false, in: defaults)
        gate.release()
        let accepted = await flushTask.value

        XCTAssertEqual(accepted, 0)
        XCTAssertEqual(received.items, ["agent_seen"],
                       "connected must not be sent after the switch is turned off")
        XCTAssertNil(defaults.data(forKey: FirstSteps.Key.pending))
    }
}
