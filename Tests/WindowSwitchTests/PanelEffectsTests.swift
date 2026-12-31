// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import XCTest
@testable import WindowSwitch

final class PanelEffectsTests: XCTestCase {
    private func appearance(_ transparency: Int, glass: Bool = true) throws -> PanelAppearance {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(glass, forKey: PanelAppearance.glassKey)
        prefs.set(transparency, forKey: PanelAppearance.transparencyKey)
        return PanelAppearance(defaults: prefs)
    }

    func testGlassRespectsSystemAndPanelOverrides() throws {
        let enabled = try appearance(85)
        XCTAssertEqual(enabled.glassStrength(reduceTransparency: false), 1)
        XCTAssertEqual(try appearance(60).glassStrength(reduceTransparency: false), 60.0 / 85)
        XCTAssertEqual(enabled.glassStrength(reduceTransparency: true), 0)
        XCTAssertEqual(try appearance(0).glassStrength(reduceTransparency: false), 0)
        XCTAssertEqual(try appearance(85, glass: false).glassStrength(reduceTransparency: false), 0)
    }

    @MainActor
    func testSurfaceStillFillsResizedPanelAfterSwitchingMaterials() async throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 700, height: 548)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        let background = PanelBackground(frame: frame)
        panel.contentView = background
        for transparency in [85, 0, 60, 0] {
            background.apply(try appearance(transparency), to: panel)
            let enabled = transparency > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            XCTAssertEqual(background.usesGlass, enabled)
            XCTAssertEqual(panel.isOpaque, !enabled)
            for height: CGFloat in [300, 548] {
                let size = NSSize(width: 700, height: height)
                panel.setContentSize(size)
                background.layoutSubtreeIfNeeded()
                XCTAssertEqual(background.surface.bounds.size, size)
            }
        }
    }

    private final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 3 }
    }

    @MainActor
    func testSingleGlassSelectionFollowsRowAndClearsWithResults() async throws {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { throw XCTSkip("Native glass requires macOS 26") }
        _ = NSApplication.shared
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 676, height: 198))
        table.addTableColumn(NSTableColumn(identifier: .init("window")))
        table.rowHeight = 64
        table.intercellSpacing = NSSize(width: 0, height: 2)
        let rows = Rows()
        defer { withExtendedLifetime(rows) {} }
        table.dataSource = rows
        table.reloadData()
        let selection = try XCTUnwrap(GlassSelection())
        var previous: NSGlassEffectView?
        for row in [0, 1, 2, 0] {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            selection.update(in: table, animated: false)
            let lenses = table.subviews.compactMap { $0 as? NSGlassEffectView }
            XCTAssertEqual(lenses.count, 1)
            let lens = try XCTUnwrap(lenses.first)
            if let previous { XCTAssertTrue(lens === previous) }
            XCTAssertEqual(lens.frame, table.rect(ofRow: row).insetBy(dx: 4, dy: 2))
            previous = lens
        }
        table.deselectAll(nil)
        selection.update(in: table, animated: false)
        XCTAssertNil(previous?.superview)
        #else
        throw XCTSkip("Native glass requires the macOS 26 SDK")
        #endif
    }

    @MainActor
    func testIconSelectedBeforeLayoutStaysCenteredAndResetsForReuse() async {
        _ = NSApplication.shared
        let icon = PanelIcon(frame: .zero)
        icon.magnify(true, animated: false)
        icon.setFrameSize(NSSize(width: PanelIcon.side, height: PanelIcon.side))
        XCTAssertEqual(icon.image.frame, icon.bounds.insetBy(dx: 1, dy: 1))
        icon.magnify(false, animated: false)
        XCTAssertEqual(icon.image.frame, icon.bounds.insetBy(dx: 6, dy: 6))
    }
}
