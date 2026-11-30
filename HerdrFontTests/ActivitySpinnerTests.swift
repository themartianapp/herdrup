import XCTest
import SwiftUI
@testable import Herdr

/// The spinner ring (`Spinner`, drawn by `ActivitySpinner` and `TurningRing` too) turns only where
/// it can be seen: an off-screen place (`statusMotion` off) and UI tests that hold motion still
/// leave it at rest. Reduce Motion slows it and never stops it: a still ring reads as stuck.
final class ActivitySpinnerTests: XCTestCase {
    func testItTurnsOnScreenWithMotion() {
        XCTAssertTrue(Spinner.turns(statusMotion: true, testsHoldStill: false))
    }

    func testReduceMotionSlowsItWithoutStoppingIt() {
        XCTAssertEqual(Spinner.period(reduceMotion: false), 0.8)
        XCTAssertEqual(Spinner.period(reduceMotion: true), 2.4)
        XCTAssertGreaterThan(Spinner.period(reduceMotion: true), Spinner.period(reduceMotion: false),
                             "Reduce Motion turns the ring more slowly")
    }

    func testItHoldsStillOffScreenAndInStillUITests() {
        XCTAssertFalse(Spinner.turns(statusMotion: false, testsHoldStill: false),
                       "a hidden spinner must not drive an animation")
        XCTAssertFalse(Spinner.turns(statusMotion: true, testsHoldStill: true),
                       "UI tests with animations off must reach idle")
    }

    /// The skeleton's pulse stops under Reduce Motion (the shapes stay drawn), off screen and in
    /// still UI tests.
    func testSkeletonPulsesOnlyWithMotion() {
        XCTAssertTrue(Skeleton<EmptyView>.pulses(statusMotion: true, reduceMotion: false, testsHoldStill: false))
        XCTAssertFalse(Skeleton<EmptyView>.pulses(statusMotion: true, reduceMotion: true, testsHoldStill: false))
        XCTAssertFalse(Skeleton<EmptyView>.pulses(statusMotion: false, reduceMotion: false, testsHoldStill: false))
        XCTAssertFalse(Skeleton<EmptyView>.pulses(statusMotion: true, reduceMotion: false, testsHoldStill: true))
    }
}
