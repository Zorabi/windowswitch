// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import CoreGraphics
import XCTest
@testable import WindowSwitch

final class WindowFocusVerificationTests: XCTestCase {
    private func row(_ id: CGWindowID, pid: pid_t = 10, x: Double = 0, width: Double = 240,
                     layer: Int = 0, alpha: Double = 1, visible: Bool = true) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowBounds as String: CGRect(x: x, y: 10, width: width, height: 160).dictionaryRepresentation,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowIsOnscreen as String: visible
        ]
    }

    private func order(_ rows: [[String: Any]]) -> WindowOrder {
        WindowOrder.observe(pid: 10, id: 2, in: rows)
    }

    func testOverlappingWindowAboveTargetCountsForSameAndDifferentApplications() {
        let target = row(2, x: 100)
        for pid: pid_t in [10, 20] {
            let other = row(1, pid: pid)
            XCTAssertEqual(order([other, target]), .covered)
            XCTAssertEqual(order([target, other]), .clear)
        }
    }

    func testNonOverlappingAndHelperWindowsAreIgnored() {
        XCTAssertEqual(order([
            row(1, x: -240), row(3, x: 400), row(4, layer: 3),
            row(5, alpha: 0), row(6, visible: false), row(7, width: 50), row(2)
        ]), .clear)
    }

    func testMissingHiddenOrReusedTargetIDDoesNotProveFrontOrder() {
        XCTAssertEqual(order([row(1)]), .missing)
        XCTAssertEqual(order([row(2, pid: 20)]), .missing)
        XCTAssertEqual(order([row(2, visible: false)]), .missing)
        XCTAssertEqual(order([row(2, alpha: 0)]), .missing)
    }

    func testFocusedButCoveredTargetNeedsOneRaiseAndFreshEvidence() {
        let initial = WindowFocusVerification.initial
        let afterRaise = WindowFocusVerification.afterRaise
        let covered = order([row(1), row(2)])
        XCTAssertEqual(initial.action(isFrontmost: true, focused: true, order: covered, age: 0.1), .raise)
        XCTAssertEqual(afterRaise.action(isFrontmost: true, focused: true, order: covered, age: 0.15), .unconfirmed)
        XCTAssertEqual(afterRaise.action(isFrontmost: true, focused: true, order: .missing, age: 0.15), .unconfirmed)
        XCTAssertEqual(afterRaise.action(isFrontmost: true, focused: true, order: .clear, age: 0.15), .confirm)
        XCTAssertEqual(afterRaise.action(isFrontmost: true, focused: false, order: .clear, age: 0.15), .unconfirmed)
    }

    func testOnlyTheCurrentlyFocusedTargetCanBeRaisedDuringHandoff() {
        let retry = WindowFocusVerification.retry
        XCTAssertEqual(retry.action(isFrontmost: false, focused: true, order: .covered, age: 0.2), .unconfirmed)
        XCTAssertEqual(retry.action(isFrontmost: true, focused: false, order: .covered, age: 0.2), .unconfirmed)
        XCTAssertEqual(retry.action(isFrontmost: true, focused: true, order: .covered, age: 0.35), .unconfirmed)
        XCTAssertEqual(retry.action(isFrontmost: true, focused: true, order: .covered, age: 0.2), .raise)
    }

    func testSlowReopenDoesNotUseUpTheActivationBudget() {
        let request = WindowFocusRequest(pid: 10, windowID: nil,
            startedAt: ProcessInfo.processInfo.systemUptime - 2, diagnosticFile: "unused.json",
            origin: .switcher, isReopen: true)
        request.updateTarget(2)
        XCTAssertTrue(request.beginActivation())
        XCTAssertFalse(request.beginActivation(), "A retry must not restart the deadline")
        XCTAssertGreaterThan(request.age, WindowFocusVerification.verificationDeadline)
        XCTAssertEqual(WindowFocusVerification.initial.action(isFrontmost: true, focused: true,
            order: .covered, age: request.activationAge), .raise)
    }

    func testWindowAppearingLateGetsOneRecheckAndAXOnlyTargetsStillWork() {
        let initial = WindowFocusVerification.initial
        XCTAssertEqual(initial.action(isFrontmost: true, focused: true, order: .missing, age: 0.1), .retry)
        XCTAssertEqual(WindowFocusVerification.retry.action(isFrontmost: true, focused: true,
                                                            order: .missing, age: 0.2), .unconfirmed)
        XCTAssertEqual(initial.action(isFrontmost: true, focused: true, order: nil, age: 0.1), .confirm)
        XCTAssertEqual(initial.action(isFrontmost: false, focused: false, order: nil, age: 0.6), .unconfirmed)
    }
}
