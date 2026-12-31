// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import XCTest
@testable import WindowSwitch

final class SearchAndGroupingTests: XCTestCase {
    private func window(_ name: String, _ title: String, id: UInt32, pid: Int32 = 12) -> WindowItem {
        WindowItem(key: "w\(id)", pid: pid, windowID: id, application: .current,
                   element: AXUIElementCreateApplication(pid), appName: name, title: title, minimized: false,
                   size: CGSize(width: 980, height: 570))
    }

    func testWordsCanMatchInDifferentFieldsAndInEitherOrder() throws {
        let index = WindowSearch()
        let title = "🌍 研发看板 · 数据报表"
        let a = try XCTUnwrap(index.match(.init(" 报表   saFaRi "), title: title, detail: "Safari"))
        XCTAssertEqual((title as NSString).substring(with: try XCTUnwrap(a.title.first)), "报表")
        XCTAssertEqual(a.detail, [NSRange(location: 0, length: 6)])
        XCTAssertEqual(index.match(.init("Safari\t报表"), title: title, detail: "Safari"), a)
        XCTAssertNil(index.match(.init("Chrome 报表"), title: title, detail: "Safari"))
        XCTAssertNotNil(index.match(.init("cafe"), title: "Café", detail: "编辑器"))
        XCTAssertNotNil(index.match(.init(" \t "), title: title, detail: "Safari"))
    }

    func testPinyinSyllablesAndInitialsUseSourceRanges() throws {
        var index = WindowSearch()
        let title = "📁 微信小程序 · 更新"
        index.prepare([title, "重庆银行", "微信"])
        for query in ["xiaochengxu", "XCX"] {
            let result = try XCTUnwrap(index.match(.init(query), title: title, detail: "微信"))
            XCTAssertEqual((title as NSString).substring(with: try XCTUnwrap(result.title.first)), "小程序")
        }
        XCTAssertNotNil(index.match(.init("wx xcx"), title: title, detail: "微信"))
        XCTAssertNotNil(index.match(.init("chongqing"), title: "重庆银行", detail: ""))
        index.prepare(["微信"])
        XCTAssertNil(index.match(.init("xcx"), title: title, detail: "微信"))
    }

    func testRankingUsesExactThenPrefixThenSubstringThenPinyinAndPreservesTies() {
        let items = ["日志 wx", "wx 文件", "wx", "备份 wx", "微信"].enumerated().map {
            window("资料", $0.element, id: UInt32($0.offset))
        }
        var index = WindowSearch()
        index.prepare(["微信"])
        let entries = SwitcherEntry.windows(items)
        let result = SwitcherList(entries: entries, query: "wx", index: index, grouped: false, collapsed: [])
        XCTAssertEqual(result.rows.map(\.key), ["w2", "w1", "w0", "w3", "w4"])
        let quick = SwitcherList(entries: entries, query: "", index: index, grouped: false, collapsed: ["pid:12"])
        XCTAssertEqual(quick.rows.map(\.key), items.map(\.key))
    }

    func testExactMultiwordTitleOutranksPartialTitle() {
        let entries = SwitcherEntry.windows([window("编辑器", "Work plan 2", id: 1), window("编辑器", "Work Plan", id: 2)])
        let list = SwitcherList(entries: entries, query: " work  plan ", index: .init(), grouped: false, collapsed: [])
        XCTAssertEqual(list.rows.map(\.key), ["w2", "w1"])
    }

    func testGroupsFoldWithoutChangingCountsAndNavigationSkipsExpandedHeaders() throws {
        let items = [window("编辑器", "A", id: 1), window("编辑器", "B", id: 2)]
        let entries = SwitcherEntry.windows(items)
        let id = entries[0].group
        let open = SwitcherList(entries: entries, query: "", index: .init(), grouped: true, collapsed: [])
        XCTAssertEqual(open.rows.map(\.key), ["group:" + id, "w1", "w2"])
        XCTAssertEqual(open.selection(preserving: nil, fallback: 0), 1)
        XCTAssertEqual(open.selection(preserving: "w2", fallback: 0), 2)
        XCTAssertEqual(open.next(from: -1, reverse: true), 2)
        XCTAssertEqual(open.next(from: -1, reverse: false), 1)
        XCTAssertEqual(open.next(from: 1, reverse: true), 2)
        XCTAssertEqual(open.next(from: 2, reverse: false), 1)
        let closed = SwitcherList(entries: entries, query: "", index: .init(), grouped: true, collapsed: [id])
        XCTAssertEqual(closed.count, 2)
        XCTAssertEqual(closed.rows.count, 1)
        XCTAssertEqual(closed.next(from: 0, reverse: false), 0)
        let filtered = SwitcherList(entries: entries, query: "C", index: .init(), grouped: true, collapsed: [])
        XCTAssertNil(filtered.selection(preserving: "w2", fallback: 0))
        XCTAssertNil(filtered.next(from: -1, reverse: true))
    }

    func testSameTitleWindowsStayDistinctAndHaveExtraContext() {
        var one = window("测试", "同一文件", id: 41)
        var two = window("测试", "同一文件", id: 42)
        let entries = SwitcherEntry.windows([one, two])
        XCTAssertNotEqual(entries[0].detail, entries[1].detail)
        XCTAssertEqual(SwitcherEntry.windows([one]).first?.detail, "测试")
        one.screenName = "主屏幕"
        two.screenName = "副屏幕"
        let screens = SwitcherEntry.windows([one, two])
        XCTAssertTrue(screens[0].detail.contains("主屏幕"))
        XCTAssertTrue(screens[1].detail.contains("副屏幕"))
        XCTAssertFalse(screens[0].detail.contains("#"))
    }

    func testDisplayHintsCannotChangeApplicationRankOrMatch() {
        let items = [window("Safari", "报表", id: 4), window("Safari", "报表", id: 5), window("Safari", "收件箱", id: 6)]
        let entries = SwitcherEntry.windows(items)
        let result = SwitcherList(entries: entries, query: "Safari", index: .init(), grouped: false, collapsed: [])
        XCTAssertEqual(result.rows.map(\.key), items.map(\.key))
        XCTAssertEqual(SwitcherList(entries: entries, query: "980", index: .init(), grouped: false, collapsed: []).count, 0)
    }

    func testSpanningWindowUsesLargestIntersection() {
        let screens = [("left", CGRect(x: -800, y: 0, width: 800, height: 500)),
                       ("right", CGRect(x: 0, y: 0, width: 1300, height: 900))]
        XCTAssertEqual(ScreenWindow.screenName(for: CGRect(x: -200, y: 100, width: 950, height: 300), screens: screens), "right")
        XCTAssertNil(ScreenWindow.screenName(for: CGRect(x: -1600, y: 100, width: 200, height: 100), screens: screens))
    }
}
