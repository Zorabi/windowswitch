// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import XCTest
@testable import WindowSwitch

final class WindowSnapshotTests: XCTestCase {
    private func item(_ id: CGWindowID?, app: NSRunningApplication = .current, minimized: Bool = false) -> WindowItem {
        let pid = app.processIdentifier
        let key = id.map { "\(pid):\($0)" } ?? "ax-only"
        return WindowItem(key: key, pid: pid, windowID: id, application: app,
            element: AXUIElementCreateApplication(pid), appName: "测试", title: "窗口", minimized: minimized, size: .zero)
    }

    private func window(_ id: CGWindowID, pid: pid_t, alpha: Double = 1, width: CGFloat = 240) throws -> ScreenWindow {
        try XCTUnwrap(ScreenWindow([
            kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
            kCGWindowAlpha as String: alpha, kCGWindowLayer as String: 0,
            kCGWindowBounds as String: CGRect(x: 0, y: 0, width: width, height: 180).dictionaryRepresentation
        ]))
    }

    func testOffscreenAndAXOnlyWindowsStayInSwitcher() {
        let items = [item(1), item(2, minimized: true), item(nil)]
        let snapshot = WindowSnapshot(sampledAt: 1, visible: [], liveIDs: [1])
        XCTAssertEqual(snapshot.reconcile(items).map(\.key), items.map(\.key))
    }

    func testUnknownIDListNeverTurnsWindowsIntoReopenActions() {
        let items = [item(1), item(2)]
        let snapshot = WindowSnapshot(sampledAt: 1, visible: [], liveIDs: nil)
        XCTAssertEqual(snapshot.reconcile(items).map(\.key), items.map(\.key))
    }

    func testOnlyLastClosedWindowBecomesASingleReopenEntry() throws {
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular && !$0.isHidden && !$0.isTerminated &&
            ApplicationWindowPolicy.forApplication(bundleID: $0.bundleIdentifier).primaryWindowTitles.isEmpty
        }) else { throw XCTSkip("Requires a visible regular macOS application") }
        let first = item(1, app: app), second = item(2, app: app)
        let remaining = WindowSnapshot(sampledAt: 1, visible: [], liveIDs: [2])
        XCTAssertEqual(remaining.reconcile([first, second]).map(\.key), [second.key])
        let closed = WindowSnapshot(sampledAt: 2, visible: [], liveIDs: [])
        let entries = closed.reconcile([first, second])
        XCTAssertEqual(entries.map(\.key), [first.applicationReopenEntry.key])
        XCTAssertTrue(try XCTUnwrap(entries.first).isApplicationEntry)
    }

    func testFrontWindowUsesBothOwnerAndOrder() throws {
        let items = [item(1), item(2)]
        let pid = items[0].pid
        let visible = try [window(1, pid: pid + 1), window(3, pid: pid), window(2, pid: pid), window(1, pid: pid)]
        let snapshot = WindowSnapshot(sampledAt: 1, visible: visible, liveIDs: [1, 2, 3])
        XCTAssertEqual(snapshot.frontWindow(pid: pid, among: items)?.key, items[1].key)
    }

    func testUncachedSaveSheetOrRemainingWindowBlocksReturn() throws {
        let target = try window(1, pid: 20)
        let sheet = try window(2, pid: 10)
        XCTAssertNil(AutomaticReturnPolicy.visibleTargets(afterClosing: 10, in: [target, sheet]))
    }

    func testOffscreenDescriptionsCannotBlockAutomaticReturn() {
        XCTAssertNil(ScreenWindow([
            kCGWindowNumber as String: 1, kCGWindowOwnerPID as String: 20,
            kCGWindowIsOnscreen as String: false,
            kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 300, height: 120).dictionaryRepresentation
        ]))
    }

    func testOnlyVisibleReturnTargetsSurvive() throws {
        let visible = try [window(1, pid: 20), window(2, pid: 10, alpha: 0),
                           window(3, pid: 10, width: 40), window(4, pid: 30, alpha: 0)]
        XCTAssertEqual(AutomaticReturnPolicy.visibleTargets(afterClosing: 10, in: visible), [1])
    }
}
