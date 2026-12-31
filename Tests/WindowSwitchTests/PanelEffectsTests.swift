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
    func testCachedGlassColorsKeepOppositeForegroundAndBackdropAcrossThemes() async throws {
        _ = NSApplication.shared
        let strongest = PanelColors.backdrop(strength: 1)
        let standard = PanelColors.backdrop(strength: 60.0 / 85)
        for name: NSAppearance.Name in [.aqua, .darkAqua, .vibrantLight, .vibrantDark, .aqua] {
            let theme = try XCTUnwrap(NSAppearance(named: name))
            let dark = name == .darkAqua || name == .vibrantDark
            theme.performAsCurrentDrawingAppearance {
                guard let tint = strongest.usingColorSpace(.sRGB), let base = standard.usingColorSpace(.sRGB)
                else { return XCTFail("Could not resolve glass colors") }
                XCTAssertGreaterThan(tint.alphaComponent, 0.2)
                XCTAssertLessThan(tint.alphaComponent, base.alphaComponent)
                XCTAssertEqual(tint.greenComponent < 0.5, dark)
                for color in [PanelColors.title, PanelColors.detail, PanelColors.emphasis] {
                    guard let ink = color.usingColorSpace(.sRGB) else { return XCTFail("Could not resolve text color") }
                    XCTAssertEqual(ink.greenComponent > 0.5, dark)
                    XCTAssertGreaterThan(ink.alphaComponent, 0.8)
                }
            }
        }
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

    @MainActor
    private final class Rows: NSObject, NSTableViewDataSource {
        let panel: NSPanel
        let table: NSTableView
        var count = 3

        init(height: CGFloat = 198) {
            _ = NSApplication.shared
            let frame = NSRect(x: 0, y: 0, width: 676, height: height)
            panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            table = NSTableView(frame: frame)
            super.init()
            let column = NSTableColumn(identifier: .init("window"))
            column.width = frame.width
            table.addTableColumn(column)
            table.headerView = nil
            table.rowHeight = 64
            table.intercellSpacing = NSSize(width: 0, height: 2)
            table.dataSource = self
            let scroll = NSScrollView(frame: frame)
            scroll.documentView = table
            panel.contentView = scroll
            table.reloadData()
            scroll.layoutSubtreeIfNeeded()
        }

        func numberOfRows(in tableView: NSTableView) -> Int { count }
    }

    @MainActor
    func testSingleGlassSelectionFollowsRowAndClearsWithResults() async throws {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { throw XCTSkip("Native glass requires macOS 26") }
        let rows = Rows()
        defer { withExtendedLifetime(rows) {} }
        let table = rows.table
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
    func testListChangeKeepsOneGlassViewThroughLoadingAndReturningToTheSameRow() async throws {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { throw XCTSkip("Native glass requires macOS 26") }
        let rows = Rows()
        defer { withExtendedLifetime(rows) {} }
        let table = rows.table
        let selection = try XCTUnwrap(GlassSelection())
        table.selectRowIndexes([0], byExtendingSelection: false)
        selection.update(in: table, animated: false)
        let lens = try XCTUnwrap(table.subviews.first { $0 is NSGlassEffectView })
        _ = try XCTUnwrap(lens.layer)
        let origin = try XCTUnwrap(selection.visibleFrame(in: table))

        rows.count = 0
        table.reloadData()
        table.deselectAll(nil)
        selection.transition(in: table, from: origin, loading: true)
        XCTAssertEqual(table.selectedRow, -1)
        XCTAssertTrue(lens.superview === table)
        XCTAssertEqual(lens.frame.midY, table.visibleRect.midY)
        XCTAssertLessThan(lens.frame.width, origin.width)
        XCTAssertNotNil(lens.layer?.animation(forKey: "listChange"))

        rows.count = 3
        table.reloadData()
        table.selectRowIndexes([0], byExtendingSelection: false)
        selection.transition(in: table, from: selection.visibleFrame(in: table), loading: false)
        XCTAssertEqual(lens.frame, table.rect(ofRow: 0).insetBy(dx: 4, dy: 2))
        lens.layer?.removeAnimation(forKey: "listChange")
        selection.transition(in: table, from: origin, loading: false)
        XCTAssertNotNil(lens.layer?.animation(forKey: "listChange"))
        XCTAssertEqual(table.subviews.filter { $0 is NSGlassEffectView }.count, 1)

        table.selectRowIndexes([1], byExtendingSelection: false)
        selection.update(in: table, animated: false)
        XCTAssertNil(lens.layer?.animation(forKey: "listChange"))
        XCTAssertEqual(lens.frame, table.rect(ofRow: 1).insetBy(dx: 4, dy: 2))
        table.deselectAll(nil)
        selection.transition(in: table, from: origin, loading: false)
        XCTAssertNil(lens.superview)
        #else
        throw XCTSkip("Native glass requires the macOS 26 SDK")
        #endif
    }

    @MainActor
    func testListChangeUsesViewportCoordinatesAfterScrolling() async throws {
        #if compiler(>=6.2)
        guard #available(macOS 26.0, *) else { throw XCTSkip("Native glass requires macOS 26") }
        let rows = Rows(height: 100)
        defer { withExtendedLifetime(rows) {} }
        let table = rows.table
        let selection = try XCTUnwrap(GlassSelection())
        table.selectRowIndexes([2], byExtendingSelection: false)
        table.scrollRowToVisible(2)
        selection.update(in: table, animated: false)
        let offset = table.visibleRect.minY
        XCTAssertGreaterThan(offset, 0)
        let rect = try XCTUnwrap(selection.visibleFrame(in: table))
        XCTAssertEqual(rect.midY, table.rect(ofRow: 2).midY - offset)
        table.scrollRowToVisible(0)
        XCTAssertNil(selection.visibleFrame(in: table))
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
