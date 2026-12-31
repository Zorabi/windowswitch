// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import Carbon
import XCTest
@testable import WindowSwitch

final class BrowserTabsTests: XCTestCase {
    private typealias Descriptor = BrowserEvents.Descriptor
    private typealias Identity = BrowserTab.Identity
    private let code = BrowserEvents.code
    private let app = NSRunningApplication.current

    /// Exchange real descriptors with a local fixture. Do not contact any running browser.
    private func reply(_ value: Descriptor? = nil, error: Int32? = nil) -> Descriptor {
        let event = Descriptor(eventClass: code("aevt"), eventID: code("ansr"), targetDescriptor: nil,
                               returnID: -1, transactionID: 0)
        if let value { event.setParam(value, forKeyword: code("----")) }
        if let error { event.setParam(Descriptor(int32: error), forKeyword: code("errn")) }
        return event
    }

    private func list(_ values: [Descriptor]) -> Descriptor {
        let list = Descriptor.list()
        for value in values { list.insert(value, at: 0) }
        return list
    }

    private func field(_ value: Descriptor, _ name: String) throws -> Descriptor {
        let record = try XCTUnwrap(value.coerce(toDescriptorType: code("reco")))
        return try XCTUnwrap(record.forKeyword(code(name)))
    }

    private func property(_ event: Descriptor) throws -> UInt32 {
        let spec = try XCTUnwrap(event.paramDescriptor(forKeyword: code("----")))
        XCTAssertEqual(spec.descriptorType, code("obj "))
        XCTAssertEqual(try field(spec, "want").typeCodeValue, code("prop"))
        return try field(spec, "seld").typeCodeValue
    }

    private func client(_ browser: TabBrowser, send: @escaping (Descriptor) throws -> Descriptor) -> BrowserEvents {
        BrowserEvents(browser: browser, pid: app.processIdentifier, send: send)
    }

    func testTabSearchMatchesPageDomainBrowserAndPinyinWithoutExposingURLPath() {
        let identity = Identity(id: "6", title: "季度报表", url: "https://reports.example.com/secret-path?key=private")
        let tab = BrowserTab(browser: .chrome, application: app, windowID: "42", position: 0, identity: identity)
        XCTAssertEqual(tab.detail, "Google Chrome · reports.example.com")
        var search = WindowSearch()
        search.prepare([tab.title, tab.detail])
        let entry = SwitcherEntry(tab)
        let result = SwitcherList(entries: [entry], query: "example.com chrome jdbb", index: search, grouped: true, collapsed: [])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.rows.last?.key, tab.key)
        XCTAssertNil(search.match(.init("secret-path"), title: tab.title, detail: tab.detail))
    }

    func testSafariRelocationRequiresMatchingPageAndUnambiguousNewPosition() {
        let first = Identity(id: nil, title: "A", url: "https://example.com/a")
        let second = Identity(id: nil, title: "A", url: "https://example.com/b")
        XCTAssertEqual(first.position(in: [second, first], previous: 0), 1)
        XCTAssertNil(first.position(in: [second], previous: 0))
        XCTAssertNil(first.position(in: [second, first, first], previous: 0))
        XCTAssertNil(Identity(id: nil, title: "", url: "").position(in: [], previous: 0))
    }

    func testSafariUsesNumericWindowIDAndTabObjectAndRestoresMinimizedWindow() throws {
        let title = "一行\t\"含引号\"\n下一行"
        let url = "https://www.example.com/a?b=1"
        var writes = [UInt32]()
        let events = client(.safari) { [self] event in
            let key = try property(event)
            if event.eventID == code("getd") {
                if writes.first == code("cTab"), key == code("pURL") || key == code("pnam") {
                    let spec = try XCTUnwrap(event.paramDescriptor(forKeyword: code("----")))
                    XCTAssertEqual(try field(field(spec, "from"), "seld").typeCodeValue, code("cTab"))
                    return reply(Descriptor(string: key == code("pURL") ? url : title))
                }
                switch key {
                case code("ID  "): return reply(list([Descriptor(int32: 321)]))
                case code("pnam"): return reply(list([Descriptor(string: "B"), Descriptor(string: title)]))
                case code("pURL"): return reply(list([Descriptor(string: ""), Descriptor(string: url)]))
                case code("pmnd"): return reply(Descriptor(boolean: true))
                default: XCTFail("unexpected property \(key)"); throw TabError.unavailable
                }
            }
            let value = try XCTUnwrap(event.paramDescriptor(forKeyword: code("data")))
            writes.append(key)
            if key == code("cTab") {
                XCTAssertEqual(try field(value, "want").typeCodeValue, code("bTab"))
                XCTAssertEqual(try field(value, "seld").int32Value, 2)
                XCTAssertEqual(try field(field(value, "from"), "seld").int32Value, 321)
            } else if key == code("pmnd") { XCTAssertFalse(value.booleanValue) }
            else { XCTAssertEqual(value.int32Value, 1) }
            return reply()
        }
        let identity = Identity(id: nil, title: title, url: url)
        let tab = BrowserTab(browser: .safari, application: app, windowID: "321", position: 0, identity: identity)
        try events.select(tab)
        XCTAssertEqual(writes, ["cTab", "pmnd", "pidx"].map(code))
    }

    func testChromiumResolvesMovedIDAndRejectsClosedTabBeforeAnyWrite() throws {
        for browser in [TabBrowser.chrome, .edge] {
            var writes = [UInt32]()
            let events = client(browser) { [self] event in
                let key = try property(event)
                if event.eventID == code("getd") {
                    if key == code("pmnd") { return reply(Descriptor(boolean: false)) }
                    let spec = try XCTUnwrap(event.paramDescriptor(forKeyword: code("----")))
                    let parent = try field(spec, "from")
                    let type = try field(parent, "want").typeCodeValue
                    if type == code("cwin") { return reply(list([Descriptor(string: "win")])) }
                    if type == code("prop") {
                        XCTAssertEqual(try field(parent, "seld").typeCodeValue, code("acTa"))
                        return reply(Descriptor(string: "moved"))
                    }
                    XCTAssertEqual(type, code("CrTb"))
                    let values: [String]
                    switch key {
                    case code("pnam"): values = ["same", "same"]
                    case code("URL "): values = ["https://example.org", "https://example.org"]
                    case code("ID  "): values = ["other", "moved"]
                    default: throw TabError.unavailable
                    }
                    return reply(list(values.map(Descriptor.init(string:))))
                }
                writes.append(key)
                let value = try XCTUnwrap(event.paramDescriptor(forKeyword: code("data")))
                XCTAssertEqual(value.int32Value, key == code("acTI") ? 2 : 1)
                return reply()
            }
            func tab(_ id: String) -> BrowserTab {
                BrowserTab(browser: browser, application: app, windowID: "win", position: 0,
                           identity: Identity(id: id, title: "same", url: "https://example.org"))
            }
            XCTAssertThrowsError(try events.select(tab("closed"))) { XCTAssertEqual($0 as? TabError, .changed) }
            XCTAssertTrue(writes.isEmpty)
            try events.select(tab("moved"))
            XCTAssertEqual(writes, ["acTI", "pidx"].map(code))
        }
    }

    func testChromiumDoesNotMixLabelsWithIDsWhenTabsReorderDuringRead() throws {
        var reads = 0
        let events = client(.chrome) { [self] event in
            let values: [String]
            switch try property(event) {
            case code("ID  "):
                reads += 1
                values = reads == 1 ? ["first", "second"] : ["second", "first"]
            case code("pnam"): values = ["first title", "second title"]
            case code("URL "): values = ["https://one.example", "https://two.example"]
            default: throw TabError.unavailable
            }
            return reply(list(values.map(Descriptor.init(string:))))
        }
        XCTAssertThrowsError(try events.identities(in: .null())) { XCTAssertEqual($0 as? TabError, .changed) }
        let stable = try events.identities(in: .null())
        XCTAssertEqual(stable.first?.id, "second")
        XCTAssertEqual(stable.last?.domain, "two.example")
    }

    func testSafariRefreshTracksMovedTabInItsOwnWindow() {
        func tab(_ title: String, _ position: Int, window: String = "one") -> BrowserTab {
            BrowserTab(browser: .safari, application: app, windowID: window, position: position,
                       identity: Identity(id: nil, title: title, url: "https://example.com/" + title))
        }
        let selected = tab("search", 0)
        let other = tab("search", 0, window: "two")
        XCTAssertEqual(selected.replacement(in: [other, tab("start", 0), tab("search", 1)])?.position, 1)
        XCTAssertNil(selected.replacement(in: [other, tab("start", 0)]))
    }

    func testMismatchedPropertyCountsDoNotProduceMislabelledTabs() {
        let events = client(.safari) { [self] event in
            reply(list(try property(event) == code("pnam") ? [Descriptor(string: "one")] : []))
        }
        XCTAssertThrowsError(try events.identities(in: .null())) { XCTAssertEqual($0 as? TabError, .changed) }
    }

    func testAutomationDeniedAndCancellationAreHandledWithoutBrowserAccess() {
        let denied = client(.safari) { [self] _ in reply(error: -1743) }
        XCTAssertThrowsError(try denied.windows()) { XCTAssertEqual($0 as? TabError, .denied) }
        let failed = client(.edge) { _ in throw NSError(domain: NSOSStatusErrorDomain, code: -1743) }
        XCTAssertThrowsError(try failed.windows()) { XCTAssertEqual($0 as? TabError, .denied) }
        let token = DispatchWorkItem {}
        token.cancel()
        let cancelled = BrowserEvents(browser: .safari, app: app, operation: token)
        XCTAssertThrowsError(try cancelled.windows()) { XCTAssertEqual($0 as? TabError, .cancelled) }
    }
}
