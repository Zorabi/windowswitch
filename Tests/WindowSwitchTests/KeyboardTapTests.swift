// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import XCTest
import CoreGraphics
@testable import WindowSwitch

final class KeyboardTapTests: XCTestCase {
    func testRecordingInterceptsSystemCommandTabWithoutStartingSwitchSession() {
        let tap = KeyboardTap()
        tap.shortcut = .standard
        var recordedCode: Int64?
        tap.onRecord = { code, _, _ in recordedCode = code }
        XCTAssertTrue(tap.receive(.keyDown, event(48, .maskCommand)) == nil)
        XCTAssertEqual(recordedCode, 48)
        XCTAssertFalse(tap.switching)
    }
    private func event(_ code: Int64, _ flags: CGEventFlags) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
        event.flags = flags
        return event
    }

    func testCloseShortcutWaitsForWReleaseWhilePassingOriginalEventsThrough() {
        let tap = KeyboardTap()
        tap.shortcut = .standard
        tap.searchShortcut = .searchStandard
        var closes = 0
        tap.onCloseShortcut = {
            XCTAssertTrue(tap.isCloseKeyHeld)
            closes += 1
        }
        let down = event(13, .maskCommand)
        XCTAssertTrue(tap.receive(.keyDown, down)?.takeUnretainedValue() === down)
        XCTAssertTrue(tap.isCloseKeyHeld)
        let repeated = event(13, .maskCommand)
        repeated.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertTrue(tap.receive(.keyDown, repeated)?.takeUnretainedValue() === repeated)
        XCTAssertEqual(closes, 1)
        XCTAssertTrue(tap.isCloseKeyHeld)
        _ = tap.receive(.flagsChanged, event(55, []))
        XCTAssertTrue(tap.isCloseKeyHeld)
        let up = event(13, [])
        XCTAssertTrue(tap.receive(.keyUp, up)?.takeUnretainedValue() === up)
        XCTAssertFalse(tap.isCloseKeyHeld)
        XCTAssertEqual(closes, 1)
    }

    func testCloseHandoffWaitsForCommandReleaseAndSettling() {
        var state = CloseShortcutReleaseState()
        XCTAssertFalse(state.permitsHandoff(at: 100))
        state.update(type: .keyDown, code: 13, flags: .maskCommand, at: 1)
        state.update(type: .keyUp, code: 13, flags: .maskCommand, at: 1.02)
        XCTAssertFalse(state.permitsHandoff(at: 2))
        state.update(type: .flagsChanged, code: 55, flags: [], at: 2)
        XCTAssertFalse(state.permitsHandoff(at: 2.1))
        XCTAssertTrue(state.permitsHandoff(at: 2.13))
        state.update(type: .flagsChanged, code: 55, flags: .maskCommand, at: 2.14)
        XCTAssertFalse(state.permitsHandoff(at: 3))
    }

    func testCloseHandoffAlsoWaitsWhenCommandIsReleasedBeforeW() {
        var state = CloseShortcutReleaseState()
        state.update(type: .keyDown, code: 13, flags: .maskCommand, at: 1)
        state.update(type: .flagsChanged, code: 55, flags: [], at: 1.01)
        XCTAssertFalse(state.permitsHandoff(at: 2))
        state.update(type: .keyUp, code: 13, flags: [], at: 2)
        XCTAssertFalse(state.permitsHandoff(at: 2.1))
        XCTAssertTrue(state.permitsHandoff(at: 2.13))
    }

    func testStoppingClearsHeldCloseKey() {
        let tap = KeyboardTap()
        tap.shortcut = .standard
        tap.searchShortcut = .searchStandard
        _ = tap.receive(.keyDown, event(13, .maskCommand))
        XCTAssertTrue(tap.isCloseKeyHeld)
        tap.stop()
        XCTAssertFalse(tap.isCloseKeyHeld)
    }

    func testDefaultDoesNotInterceptSystemCommandTab() {
        let tap = KeyboardTap()
        tap.shortcut = .standard
        XCTAssertTrue(tap.receive(.keyDown, event(48, .maskCommand)) != nil)
        XCTAssertFalse(tap.switching)
    }

    func testOptionTabStartsAndModifierReleaseCommitsExactlyOnce() {
        let tap = KeyboardTap()
        tap.commitOnRelease = true
        tap.shortcut = .standard
        var next = 0
        var committed = 0
        tap.onAction = { action in
            switch action { case .next: next += 1; case .commit: committed += 1; default: break }
        }
        XCTAssertTrue(tap.receive(.keyDown, event(48, .maskAlternate)) == nil)
        XCTAssertTrue(tap.switching)
        _ = tap.receive(.flagsChanged, event(58, []))
        _ = tap.receive(.flagsChanged, event(58, []))
        XCTAssertEqual(next, 1)
        XCTAssertEqual(committed, 1)
        XCTAssertFalse(tap.switching)
    }

    func testSwitchAndCommitUseTheirOwnEventTimestamps() {
        let tap = KeyboardTap()
        tap.commitOnRelease = true
        tap.shortcut = .standard
        tap.searchShortcut = .searchStandard
        var times = [TimeInterval]()
        tap.onAction = { _ in if let time = tap.eventTime { times.append(time) } }
        let down = event(48, .maskAlternate), release = event(58, [])
        down.timestamp = 1_000_000_000
        release.timestamp = 1_125_000_000
        _ = tap.receive(.keyDown, down)
        _ = tap.receive(.flagsChanged, release)
        XCTAssertEqual(times, [1, 1.125])
    }

    func testPreviewHandlesArrowsAndPinningWithoutAKeyWindow() {
        let tap = KeyboardTap()
        tap.commitOnRelease = true
        tap.shortcut = .standard
        tap.searchShortcut = .searchStandard
        var steps = [Bool](), pinned = 0, commits = 0
        tap.onAction = {
            switch $0 {
            case .next(let reverse): steps.append(reverse)
            case .openSearch: pinned += 1
            case .commit: commits += 1
            default: XCTFail("Unexpected action")
            }
        }
        _ = tap.receive(.keyDown, event(48, .maskAlternate))
        tap.panelPresented = true
        XCTAssertNil(tap.receive(.keyDown, event(126, .maskAlternate)))
        XCTAssertNil(tap.receive(.keyDown, event(125, .maskAlternate)))
        XCTAssertNil(tap.receive(.keyDown, event(3, .maskAlternate)))
        _ = tap.receive(.flagsChanged, event(58, []))
        XCTAssertEqual(steps, [false, true, false])
        XCTAssertEqual(pinned, 1)
        XCTAssertEqual(commits, 0)
    }

    func testReverseSelectionKeepsSessionUntilBaseModifierReleased() {
        let tap = KeyboardTap()
        tap.commitOnRelease = true
        tap.shortcut = .standard
        var reverse: Bool?
        var commits = 0
        tap.onAction = { action in
            if case .next(let value) = action { reverse = value }
            if case .commit = action { commits += 1 }
        }
        XCTAssertTrue(tap.receive(.keyDown, event(48, [.maskAlternate, .maskShift])) == nil)
        XCTAssertEqual(reverse, true)
        _ = tap.receive(.flagsChanged, event(56, .maskAlternate))
        XCTAssertTrue(tap.switching)
        XCTAssertEqual(commits, 0)
        _ = tap.receive(.flagsChanged, event(58, []))
        XCTAssertEqual(commits, 1)
    }

    func testEscapeCancelsWithoutLaterCommit() {
        let tap = KeyboardTap()
        tap.commitOnRelease = true
        tap.shortcut = .standard
        var cancelled = 0
        var committed = 0
        tap.onAction = { action in
            if case .cancel = action { cancelled += 1 }
            if case .commit = action { committed += 1 }
        }
        _ = tap.receive(.keyDown, event(48, .maskAlternate))
        XCTAssertTrue(tap.receive(.keyDown, event(53, .maskAlternate)) == nil)
        _ = tap.receive(.flagsChanged, event(58, []))
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(committed, 0)
    }

    func testCustomShortcutDoesNotKeepInterceptingDefault() {
        let tap = KeyboardTap()
        tap.shortcut = SwitchShortcut(keyCode: 40, modifiers: [.maskControl, .maskCommand], keyName: "K")
        XCTAssertTrue(tap.receive(.keyDown, event(48, .maskAlternate)) != nil)
        XCTAssertTrue(tap.receive(.keyDown, event(40, .maskCommand)) != nil)
        XCTAssertTrue(tap.receive(.keyDown, event(40, [.maskControl, .maskCommand])) == nil)
        XCTAssertTrue(tap.switching)
    }

    func testExtraUnrelatedModifiersAndRegularTypingPassThrough() {
        let tap = KeyboardTap()
        tap.shortcut = .standard
        XCTAssertTrue(tap.receive(.keyDown, event(48, [.maskAlternate, .maskControl])) != nil)
        XCTAssertTrue(tap.receive(.keyDown, event(0, [])) != nil)
        XCTAssertFalse(tap.switching)
    }
}
