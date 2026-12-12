import XCTest
@testable import AgentActivityState

/// The first tests this repo has for anything outside Sources/HerdrKit.
///
/// A review measured why they were needed: while these types were nested inside the
/// ActivityKit-importing file they were untestable on Linux, and this repo has no app-side
/// unit bundle, so changing one line in LiveActivityController reintroduced a shipped
/// lock-screen defect in full and survived all 434 tests AND the UI receipt, because
/// XCUITest cannot see a Live Activity.
final class AgentActivityStateTests: XCTestCase {

    private func decode(_ json: String) throws -> AgentActivityState {
        try JSONDecoder().decode(AgentActivityState.self, from: Data(json.utf8))
    }

    // MARK: - additive-FIELD tolerance

    /// A payload from a build that predates the additive activity metadata must still
    /// decode. Codable synthesis throws `keyNotFound`; ActivityKit then drops the
    /// activity, so every optional field is decoded with `decodeIfPresent`.
    func testAnOldPayloadWithoutAdditiveMetadataStillDecodes() throws {
        let s = try decode(#"{"headline":"jarvis","status":"needsYou","needsYouCount":2,"workingCount":1,"totalCount":9}"#)
        XCTAssertEqual(s.unconfirmedCount, 0)
        XCTAssertEqual(s.needsYouCount, 2)
        XCTAssertEqual(s.status, .needsYou)
        XCTAssertNil(s.workingSince, "an absent workingSince is legitimately nil, not an error")
        XCTAssertNil(s.blockedSince)
        XCTAssertNil(s.question)
        XCTAssertNil(s.defaultAnswer)
        XCTAssertNil(s.agentID)
        XCTAssertNil(s.updatedAt)
        XCTAssertTrue(s.rows.isEmpty, "an old payload predating rows must decode to an empty row list")
    }

    /// The tolerance is scoped to documented additive metadata. A genuinely malformed
    /// core payload must still fail loudly rather than decoding into a plausible zero.
    ///
    /// `status` IS IN THIS LOOP DELIBERATELY, and it is the subtle member. This type treats
    /// an ABSENT status and an UNRECOGNISED status differently on purpose: an unrecognised
    /// word falls back to `needsYou` (see the additive-ENUM-CASE test below, because a new
    /// writer may ship a bucket this reader has never heard of), while an absent key is
    /// malformed and must throw. A review found the loop omitting it, and the mutant that
    /// exploits the omission — `decodeIfPresent(String.self, forKey: .status) ?? "needsYou"`
    /// — survived all 441 tests while COLLAPSING that distinction, decoding a status-less
    /// payload into the maximally attention-grabbing bucket. Tolerating an unknown value is
    /// not the same as inventing a missing one.
    func testAMissingRequiredKeyStillThrows() throws {
        for missing in ["headline", "status", "needsYouCount", "workingCount", "totalCount"] {
            var obj: [String: Any] = ["headline": "a", "status": "idle", "needsYouCount": 0,
                                      "workingCount": 0, "totalCount": 3]
            obj.removeValue(forKey: missing)
            let data = try JSONSerialization.data(withJSONObject: obj)
            XCTAssertThrowsError(try JSONDecoder().decode(AgentActivityState.self, from: data),
                                 "a payload missing \(missing) must not decode")
        }
        // And a wrong TYPE is still an error, not a coerced value. `status` is checked here
        // too: a non-string status is malformed input, NOT an unrecognised bucket, so the
        // enum fallback must not launder it into needsYou either.
        XCTAssertThrowsError(try decode(#"{"headline":"a","status":"idle","needsYouCount":"two","workingCount":0,"totalCount":3}"#))
        XCTAssertThrowsError(try decode(#"{"headline":"a","status":42,"needsYouCount":0,"workingCount":0,"totalCount":3}"#),
                             "a non-string status is malformed, not an unknown bucket")
    }

    // MARK: - additive-ENUM-CASE tolerance

    /// An unrecognised status word must not make the whole activity undecodable, which is
    /// the same drop-the-activity outcome as a missing key. It falls back to needsYou,
    /// matching HerdrKit's rule that something uninterpretable SURFACES rather than sinking:
    /// a wrongly attention-grabbing lock screen is recoverable, a dropped activity is not.
    func testAnUnknownStatusWordFallsBackInsteadOfThrowing() throws {
        let s = try decode(#"{"headline":"a","status":"wat","needsYouCount":1,"workingCount":0,"totalCount":3}"#)
        XCTAssertEqual(s.status, .needsYou, "an unknown bucket must surface, not sink")
        XCTAssertEqual(s.needsYouCount, 1, "the rest of the payload still decodes")
    }

    /// Every known word still maps to itself, so the fallback above cannot be hiding a
    /// broken mapping.
    func testEveryKnownStatusWordRoundTrips() throws {
        for (word, expected) in [("needsYou", AgentActivityStatus.needsYou), ("working", .working),
                                 ("idle", .idle), ("stopped", .stopped)] {
            let s = try decode(#"{"headline":"a","status":"\#(word)","needsYouCount":0,"workingCount":0,"totalCount":1}"#)
            XCTAssertEqual(s.status, expected, "status \(word) must map to itself")
        }
    }

    /// Encoding is still synthesized, so a state this build writes must be readable by it.
    func testRoundTripThroughEncodeAndDecode() throws {
        let original = AgentActivityState(
            headline: "jarvis",
            status: .needsYou,
            needsYouCount: 2,
            unconfirmedCount: 1,
            workingCount: 3,
            totalCount: 9,
            workingSince: nil,
            blockedSince: 1_788_200_000,
            question: "Run migration on prod db?",
            defaultAnswer: "yes",
            agentID: "pane:7",
            updatedAt: 1_788_200_012
        )
        let back = try JSONDecoder().decode(
            AgentActivityState.self,
            from: try JSONEncoder().encode(original)
        )
        XCTAssertEqual(back, original)
    }

    func testActivityDeepLinkRoundTripsOpaquePaneIdentity() {
        let paneID = "pg:one/two #3"
        let url = AgentActivityDeepLink.url(agentID: paneID)
        XCTAssertEqual(url.scheme, "herdrup")
        XCTAssertEqual(url.host, "agent")
        XCTAssertEqual(AgentActivityDeepLink.agentID(from: url), paneID)
        XCTAssertNil(AgentActivityDeepLink.agentID(from: AgentActivityDeepLink.url(agentID: nil)))
    }

    // MARK: - summary wording

    /// The wording table. Duplicated on purpose in HerdrKit's AgentList tests, because the
    /// widget target cannot see HerdrKit and HerdrKit cannot see this target without putting
    /// these symbols in the app binary twice. If you change one table, change both.
    func testSummaryQualifiesUnconfirmedCounts() {
        func line(needsYou: Int, unconfirmed: Int, working: Int = 0,
                  status: AgentActivityStatus = .idle) -> String {
            AgentActivitySummary.line(.init(headline: "a", status: status, needsYouCount: needsYou,
                                            unconfirmedCount: unconfirmed, workingCount: working,
                                            totalCount: 9, workingSince: nil))
        }
        XCTAssertEqual(line(needsYou: 1, unconfirmed: 0), "1 need you")
        XCTAssertEqual(line(needsYou: 1, unconfirmed: 1), "1 may need you",
                       "all unconfirmed means the whole claim is a maybe")
        XCTAssertEqual(line(needsYou: 5, unconfirmed: 5), "5 may need you")
        XCTAssertEqual(line(needsYou: 2, unconfirmed: 1), "2 need you · 1 stale",
                       "mixed: lead with the fact, then name the doubt")
        // Falls through only when nothing is waiting.
        XCTAssertEqual(line(needsYou: 0, unconfirmed: 0, working: 2), "2 working")
        XCTAssertEqual(line(needsYou: 0, unconfirmed: 0, working: 0, status: .stopped), "Stopped")
    }

    /// An unconfirmed count exceeding the waiting count is nonsense the surfaces should
    /// survive rather than crash on, so pin the branch it lands in.
    func testAnOverlargeUnconfirmedCountStillReadsAsAMaybe() {
        let s = AgentActivityState(headline: "a", status: .needsYou, needsYouCount: 1,
                                   unconfirmedCount: 4, workingCount: 0, totalCount: 1,
                                   workingSince: nil)
        XCTAssertEqual(AgentActivitySummary.line(s), "1 may need you")
    }

    /// The hollow-mark rule, which decides whether the Dynamic Island and lock screen state
    /// mark is drawn filled (a fact) or hollow (a maybe). It used to live in a private
    /// extension inside HerdrWidgets, where nothing can execute it.
    func testTheMarkIsHollowOnlyWhenEveryWaitingAgentIsUnconfirmed() {
        func mark(needsYou: Int, unconfirmed: Int) -> Bool {
            AgentActivityState(headline: "a", status: .needsYou, needsYouCount: needsYou,
                               unconfirmedCount: unconfirmed, workingCount: 0, totalCount: 9,
                               workingSince: nil).markIsUnconfirmed
        }
        XCTAssertTrue(mark(needsYou: 1, unconfirmed: 1))
        XCTAssertTrue(mark(needsYou: 2, unconfirmed: 2))
        XCTAssertFalse(mark(needsYou: 2, unconfirmed: 1),
                       "one confirmed agent waiting is a fact, so the mark stays filled")
        XCTAssertFalse(mark(needsYou: 0, unconfirmed: 0),
                       "nothing waiting cannot be an unconfirmed claim")
        XCTAssertFalse(mark(needsYou: 0, unconfirmed: 3),
                       "a stale count with nothing waiting must not hollow the mark")
    }

    func testQuietHeadlineDoesNotHideStoppedAgentsOrConnecting() {
        var state = AgentActivityState(
            headline: "index-rebuild", status: .working, needsYouCount: 0,
            workingCount: 7, totalCount: 31, workingSince: nil)
        XCTAssertEqual(state.presentationHeadline, "Nothing needs you")

        state.status = .stopped
        state.headline = "crashed-build"
        XCTAssertEqual(state.presentationHeadline, "crashed-build")

        state.status = .idle
        state.totalCount = 0
        state.headline = "Connecting…"
        XCTAssertEqual(state.presentationHeadline, "Connecting…")
    }

    /// The stale variant of this test is deliberately gone with the code it covered:
    /// nothing supplies a stale date, so the hedged headline could not render on a
    /// device. A test that pins unreachable behaviour reports coverage it does not have.
    func testDemandKeepsTheAgentNameAsTheHeadline() {
        let state = AgentActivityState(
            headline: "prod-deploy", status: .needsYou, needsYouCount: 23,
            workingCount: 7, totalCount: 31, workingSince: nil)
        XCTAssertEqual(state.presentationHeadline, "prod-deploy")
    }

    // MARK: - roster rows & backward compatibility

    func testRoundTripWithFiveRosterRowsPreservesEveryField() throws {
        let rows = [
            AgentActivityRow(id: "w1:p1", name: "conductor456", harness: "opus", context: "HQ conductor", status: .needsYou, unconfirmed: false, since: 1_788_199_800),
            AgentActivityRow(id: "w1:p2", name: "mac-studio/build", harness: "codex", context: "herdrup", status: .needsYou, unconfirmed: true),
            AgentActivityRow(id: "w1:p3", name: "flaky-e2e", harness: nil, context: "ci-runner", status: .stopped, unconfirmed: false),
            AgentActivityRow(id: "w1:p4", name: "door-2", harness: "sonnet", context: "hq-ext-plugin", status: .working, unconfirmed: false),
            AgentActivityRow(id: "w1:p5", name: "docs-sweep", harness: nil, context: nil, status: .idle, unconfirmed: false),
        ]
        let original = AgentActivityState(
            headline: "conductor456",
            status: .needsYou,
            needsYouCount: 2,
            unconfirmedCount: 1,
            workingCount: 1,
            totalCount: 5,
            workingSince: nil,
            blockedSince: 1_788_200_000,
            question: "Approve deploy?",
            agentID: "w1:p1",
            updatedAt: 1_788_200_050,
            rows: rows
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AgentActivityState.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.rows.count, 5)
    }

    func testRowOptionalFieldsDefaultCleanlyAndUnknownRowStatusFallsBackToNeedsYou() throws {
        let json = #"""
        {
          "headline": "remote-agent",
          "status": "needsYou",
          "needsYouCount": 1,
          "workingCount": 0,
          "totalCount": 1,
          "rows": [
            { "id": "p1", "name": "remote-agent", "status": "future_state" }
          ]
        }
        """#
        let state = try decode(json)
        XCTAssertEqual(state.rows.count, 1)
        let row = try XCTUnwrap(state.rows.first)
        XCTAssertEqual(row.id, "p1")
        XCTAssertEqual(row.name, "remote-agent")
        XCTAssertNil(row.harness)
        XCTAssertNil(row.context)
        XCTAssertEqual(row.status, .needsYou, "unknown row status must surface as needsYou instead of dropping the activity")
        XCTAssertFalse(row.unconfirmed)
        XCTAssertNil(row.since, "a row from a payload predating per-row times shows no timer")
    }

    func testRowMissingRequiredKeysStillThrows() throws {
        for missing in ["id", "name", "status"] {
            var row: [String: Any] = ["id": "p1", "name": "agent", "status": "working"]
            row.removeValue(forKey: missing)
            let payload: [String: Any] = [
                "headline": "agent",
                "status": "working",
                "needsYouCount": 0,
                "workingCount": 1,
                "totalCount": 1,
                "rows": [row],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            XCTAssertThrowsError(try JSONDecoder().decode(AgentActivityState.self, from: data),
                                 "a row missing \(missing) must fail decoding")
        }
    }

    func testBannerHeaderWordingCoversEveryFleetState() {
        func header(
            headline: String = "agent",
            status: AgentActivityStatus = .idle,
            needsYou: Int = 0,
            unconfirmed: Int = 0,
            working: Int = 0,
            total: Int = 5
        ) -> String {
            AgentActivitySummary.bannerHeader(AgentActivityState(
                headline: headline, status: status, needsYouCount: needsYou,
                unconfirmedCount: unconfirmed, workingCount: working,
                totalCount: total, workingSince: nil
            ))
        }
        XCTAssertEqual(header(status: .needsYou, needsYou: 3, working: 7, total: 18), "3 need you")
        XCTAssertEqual(header(status: .needsYou, needsYou: 2, unconfirmed: 1, working: 4, total: 9), "2 need you · 1 stale")
        XCTAssertEqual(header(status: .needsYou, needsYou: 3, unconfirmed: 3, working: 0, total: 3), "3 may need you")
        XCTAssertEqual(header(status: .working, working: 1, total: 1), "1 active agent")
        XCTAssertEqual(header(status: .working, working: 22, total: 22), "22 active agents")
        XCTAssertEqual(header(status: .stopped, total: 2), "Stopped")
        XCTAssertEqual(header(status: .idle, total: 1), "All clear · 1 agent")
        XCTAssertEqual(header(status: .idle, total: 12), "All clear · 12 agents")
        XCTAssertEqual(header(headline: "Connecting…", status: .idle, total: 0), "Connecting…")
    }

    func testFiveLongRowsEncodeWellUnderTwoKilobytes() throws {
        let rows = (1...5).map { idx in
            AgentActivityRow(
                id: "machine-alias-01/w\(idx):p\(idx)",
                name: String(repeating: "a", count: 36),
                harness: String(repeating: "h", count: 16),
                context: String(repeating: "c", count: 24),
                status: .working,
                unconfirmed: true
            )
        }
        let state = AgentActivityState(
            headline: String(repeating: "a", count: 36),
            status: .needsYou,
            needsYouCount: 5,
            unconfirmedCount: 2,
            workingCount: 17,
            totalCount: 22,
            workingSince: 1_788_200_000,
            blockedSince: 1_788_200_100,
            question: "Run database migration on production cluster?",
            agentID: "machine-alias-01/w1:p1",
            updatedAt: 1_788_200_200,
            rows: rows
        )
        let data = try JSONEncoder().encode(state)
        XCTAssertLessThan(data.count, 2048,
                          "encoded state with 5 max-length rows (\(data.count) bytes) must stay well under 2 KB (APNs cap is 4 KB)")
    }

    // MARK: - row age (herdrup #1108, #1111)

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func row(_ status: AgentActivityStatus = .needsYou, since: Double?) -> AgentActivityRow {
        AgentActivityRow(id: "p1", name: "worker", status: status, since: since)
    }

    /// A host clock ahead of the phone must not hand the system timer a future start, which
    /// it would count DOWN to zero before counting up.
    func testARowStartLaterThanNowTicksFromNow() {
        XCTAssertEqual(row(since: now.timeIntervalSince1970 + 90).age(now: now), .ticking(since: now))
        XCTAssertEqual(row(.working, since: now.timeIntervalSince1970 - 90).age(now: now),
                       .ticking(since: now.addingTimeInterval(-90)))
    }

    /// From a day on, a capped day count, so the label never outgrows the timer column.
    func testADayOrMoreIsABoundedDayCount() {
        XCTAssertEqual(row(since: now.timeIntervalSince1970 - 86_399).age(now: now),
                       .ticking(since: now.addingTimeInterval(-86_399)))
        XCTAssertEqual(row(since: now.timeIntervalSince1970 - 86_400 * 3 - 5).age(now: now), .days(3))
        XCTAssertEqual(row(since: 1).age(now: Date(timeIntervalSince1970: 1e300)),
                       .days(AgentActivityRowAge.maxDays))
    }

    /// The decoder accepts any finite Double. A decoded `since` that is no real instant
    /// shows no time and must not trap converting a day count to `Int`.
    func testADecodedOutOfRangeSinceShowsNoTimeAndDoesNotTrap() throws {
        let decoded = try JSONDecoder().decode(
            AgentActivityRow.self,
            from: Data(#"{"id":"p1","name":"worker","status":"needsYou","since":-1e30}"#.utf8))
        XCTAssertNil(decoded.age(now: now))
        XCTAssertNil(row(since: 0).age(now: now))
        XCTAssertNil(row(since: .infinity).age(now: now))
        XCTAssertNil(row(since: .nan).age(now: now))
        XCTAssertEqual(row(since: 1e30).age(now: now), .ticking(since: now))
    }

    /// Idle and stopped rows show no time, and neither does a payload without `since`.
    func testOnlyWaitingAndWorkingRowsShowAnAge() {
        let since = now.timeIntervalSince1970 - 60
        XCTAssertNil(row(.idle, since: since).age(now: now))
        XCTAssertNil(row(.stopped, since: since).age(now: now))
        XCTAssertNil(row(since: nil).age(now: now))
    }
}
