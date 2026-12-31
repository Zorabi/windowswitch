// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import Carbon

enum TabBrowser: String, CaseIterable {
    case safari = "com.apple.Safari"
    case chrome = "com.google.Chrome"
    case edge = "com.microsoft.edgemac"

    var name: String {
        switch self {
        case .safari: return "Safari"
        case .chrome: return "Google Chrome"
        case .edge: return "Microsoft Edge"
        }
    }

    var preference: String { "tabSearch." + rawValue }
    var enabled: Bool { UserDefaults.standard.bool(forKey: preference) }
    var allowed: Bool { enabled && ApplicationFilters.shared.mode(for: rawValue) != .hidden }
}

struct BrowserTab {
    struct Identity: Equatable {
        let id: String?
        let title: String
        let url: String

        /// Safari has no stable tab ID. Never select an unrelated page by its old index.
        func position(in tabs: [Identity], previous: Int) -> Int? {
            if let id { return tabs.firstIndex { $0.id == id } }
            guard !url.isEmpty || !title.isEmpty else { return nil }
            if tabs.indices.contains(previous), tabs[previous] == self { return previous }
            let matches = tabs.indices.filter { tabs[$0] == self }
            return matches.count == 1 ? matches.first : nil
        }

        var domain: String {
            URL(string: url)?.host ?? ""
        }
    }
    let browser: TabBrowser
    let application: NSRunningApplication
    let windowID: String
    let position: Int
    let identity: Identity
    func replacement(in results: [BrowserTab]) -> BrowserTab? {
        let sameWindow = results.filter {
            $0.browser == browser && $0.application.processIdentifier == application.processIdentifier && $0.windowID == windowID
        }
        guard let updated = identity.position(in: sameWindow.map(\.identity), previous: position) else { return nil }
        return sameWindow[updated]
    }

    var key: String { "tab:\(application.processIdentifier):\(windowID):\(identity.id ?? String(position))" }
    var title: String { identity.title.isEmpty ? (identity.domain.isEmpty ? "无标题标签页" : identity.domain) : identity.title }
    var detail: String { identity.domain.isEmpty ? browser.name : browser.name + " · " + identity.domain }
}

enum TabError: Error {
    case denied, unavailable, changed, cancelled
    var message: String {
        switch self {
        case .denied: return "请在系统设置的「隐私与安全性 → 自动化」允许窗序访问浏览器。"
        case .unavailable: return "浏览器未响应，请稍后再试。"
        case .changed: return "窗口或标签页已变化，请刷新后重新选择。"
        case .cancelled: return ""
        }
    }
}

/// Address a running PID directly, without launching a browser or constructing executable scripts.
struct BrowserEvents {
    typealias Descriptor = NSAppleEventDescriptor
    let browser: TabBrowser
    let pid: pid_t
    let send: (Descriptor) throws -> Descriptor

    init(browser: TabBrowser, pid: pid_t, send: @escaping (Descriptor) throws -> Descriptor) {
        self.browser = browser
        self.pid = pid
        self.send = send
    }

    init(browser: TabBrowser, app: NSRunningApplication, operation: DispatchWorkItem) {
        self.init(browser: browser, pid: app.processIdentifier) { event in
            guard !operation.isCancelled, !app.isTerminated, app.bundleIdentifier == browser.rawValue else {
                throw TabError.cancelled
            }
            return try event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord], timeout: 2)
        }
    }

    static func code(_ string: String) -> UInt32 {
        precondition(string.utf8.count == 4)
        return string.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func failure(_ status: Int) -> TabError {
        switch status {
        case -1743, -1744: return .denied
        case -1728, -1719, -600: return .changed
        default: return .unavailable
        }
    }

    private func object(_ kind: String, form: String, data: Descriptor, in parent: Descriptor = .null()) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: Self.code(kind)), forKeyword: Self.code("want"))
        record.setDescriptor(Descriptor(enumCode: Self.code(form)), forKeyword: Self.code("form"))
        record.setDescriptor(data, forKeyword: Self.code("seld"))
        record.setDescriptor(parent, forKeyword: Self.code("from"))
        guard let spec = record.coerce(toDescriptorType: Self.code("obj ")) else { throw TabError.unavailable }
        return spec
    }

    private func all(_ kind: String, in parent: Descriptor = .null()) throws -> Descriptor {
        guard let ordinal = Descriptor(descriptorType: Self.code("abso"), data: Descriptor(enumCode: Self.code("all ")).data)
        else { throw TabError.unavailable }
        return try object(kind, form: "indx", data: ordinal, in: parent)
    }

    private func property(_ name: String, of parent: Descriptor) throws -> Descriptor {
        try object("prop", form: "prop", data: Descriptor(typeCode: Self.code(name)), in: parent)
    }

    @discardableResult
    private func request(_ spec: Descriptor, value: Descriptor? = nil) throws -> Descriptor {
        let event = Descriptor(eventClass: Self.code("core"), eventID: Self.code(value == nil ? "getd" : "setd"),
                               targetDescriptor: Descriptor(processIdentifier: pid),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(spec, forKeyword: Self.code("----"))
        if let value { event.setParam(value, forKeyword: Self.code("data")) }
        let reply: Descriptor
        do { reply = try send(event) }
        catch let error as TabError { throw error }
        catch { throw Self.failure((error as NSError).code) }
        let status = reply.paramDescriptor(forKeyword: Self.code("errn"))?.int32Value ?? 0
        guard status == 0 else { throw Self.failure(Int(status)) }
        if value != nil { return .null() }
        guard let result = reply.paramDescriptor(forKeyword: Self.code("----")) else { throw TabError.unavailable }
        return result
    }

    private func values(_ propertyName: String, of collection: Descriptor) throws -> [Descriptor] {
        let result = try request(property(propertyName, of: collection))
        guard result.descriptorType == Self.code("list") else { throw TabError.unavailable }
        return try (0..<result.numberOfItems).map { offset in
            guard let item = result.atIndex(offset + 1) else { throw TabError.unavailable }
            return item
        }
    }

    private var tabClass: String { browser == .safari ? "bTab" : "CrTb" }

    func windows() throws -> [(String, Descriptor)] {
        try values("ID  ", of: all("cwin")).compactMap { id in
            guard let key = id.stringValue, !key.isEmpty else { return nil }
            return (key, try object("cwin", form: "ID  ", data: id))
        }
    }

    private func tabIDs(_ tabs: Descriptor) throws -> [String] {
        try values("ID  ", of: tabs).map {
            guard let id = $0.stringValue, !id.isEmpty else { throw TabError.changed }
            return id
        }
    }

    func identities(in window: Descriptor) throws -> [BrowserTab.Identity] {
        let tabs = try all(tabClass, in: window)
        // These are separate Apple events. A reorder can preserve the count but pair
        // a title with a different ID, so check the order around the metadata read.
        let ids = browser == .safari ? nil : try tabIDs(tabs)
        let titles = try values("pnam", of: tabs)
        let urls = try values(browser == .safari ? "pURL" : "URL ", of: tabs)
        guard titles.count == urls.count else { throw TabError.changed }
        if let ids {
            guard ids.count == titles.count, try tabIDs(tabs) == ids else { throw TabError.changed }
        }
        return titles.indices.map { index in
            BrowserTab.Identity(id: ids?[index], title: titles[index].stringValue ?? "", url: urls[index].stringValue ?? "")
        }
    }

    func select(_ tab: BrowserTab) throws {
        guard tab.browser == browser, tab.application.processIdentifier == pid,
              let window = try windows().first(where: { $0.0 == tab.windowID })?.1 else { throw TabError.changed }
        let position: Int?
        if browser == .safari {
            position = tab.identity.position(in: try identities(in: window), previous: tab.position)
        } else {
            // On Chromium the ID survives navigation. Read it immediately before the write.
            guard let id = tab.identity.id else { throw TabError.changed }
            position = try tabIDs(all(tabClass, in: window)).firstIndex(of: id)
        }
        guard let position, let index = Int32(exactly: position + 1) else { throw TabError.changed }
        let number = Descriptor(int32: index)
        if browser == .safari {
            let target = try object(tabClass, form: "indx", data: number, in: window)
            let active = try property("cTab", of: window)
            try request(active, value: target)
            let url = try request(property("pURL", of: active)).stringValue ?? ""
            let title = try request(property("pnam", of: active)).stringValue ?? ""
            guard url == tab.identity.url, title == tab.identity.title else { throw TabError.changed }
        } else {
            try request(property("acTI", of: window), value: number)
            let active = try property("acTa", of: window)
            guard try request(property("ID  ", of: active)).stringValue == tab.identity.id else { throw TabError.changed }
        }
        if try request(property("pmnd", of: window)).booleanValue {
            try request(property("pmnd", of: window), value: Descriptor(boolean: false))
        }
        try request(property("pidx", of: window), value: Descriptor(int32: 1))
    }
}

protocol BrowserTabProviding: AnyObject {
    func cancel()
    func load(completion: @escaping ([BrowserTab], WindowSearch, String?) -> Void)
    func focus(_ tab: BrowserTab, completion: @escaping (String?) -> Void)
}

final class BrowserTabService: BrowserTabProviding {
    private let queue = DispatchQueue(label: "dongx.windowswitch.tabs", qos: .userInitiated)
    private var operation: DispatchWorkItem?

    func cancel() {
        operation?.cancel()
        operation = nil
    }

    func load(completion: @escaping ([BrowserTab], WindowSearch, String?) -> Void) {
        cancel()
        let apps = TabBrowser.allCases.filter(\.allowed).flatMap { kind in
            NSRunningApplication.runningApplications(withBundleIdentifier: kind.rawValue)
                .filter { !$0.isTerminated && $0.processIdentifier > 0 }.map { (kind, $0) }
        }
        let token = DispatchWorkItem {}
        operation = token
        queue.async {
            var items = [BrowserTab]()
            var issue: String?
            for (kind, app) in apps {
                guard !token.isCancelled else { return }
                let client = BrowserEvents(browser: kind, app: app, operation: token)
                do {
                    for (id, window) in try client.windows() {
                        do {
                            for (offset, tab) in try client.identities(in: window).enumerated() {
                                items.append(BrowserTab(browser: kind, application: app, windowID: id, position: offset, identity: tab))
                            }
                        } catch TabError.changed {
                            // A closed window should not hide another window's tabs.
                            issue = kind.name + " · " + TabError.changed.message
                        }
                    }
                } catch TabError.cancelled {
                    if token.isCancelled { return }
                    issue = kind.name + " · " + TabError.changed.message
                } catch {
                    issue = kind.name + " · " + ((error as? TabError) ?? .unavailable).message
                }
            }
            guard !token.isCancelled else { return }
            var index = WindowSearch()
            index.prepare(Set(items.flatMap { [$0.title, $0.detail] }))
            DispatchQueue.main.async { [items, issue, index] in
                guard !token.isCancelled else { return }
                let included = Set(TabBrowser.allCases.filter(\.allowed))
                completion(items.filter { !$0.application.isTerminated && included.contains($0.browser) }, index,
                           apps.isEmpty ? "请先打开已启用的浏览器，并检查应用过滤设置。" : issue)
            }
        }
    }

    func focus(_ tab: BrowserTab, completion: @escaping (String?) -> Void) {
        cancel()
        let app = tab.application
        guard tab.browser.allowed, app.bundleIdentifier == tab.browser.rawValue, !app.isTerminated else {
            completion(TabError.changed.message)
            return
        }
        let token = DispatchWorkItem {}
        operation = token
        queue.async {
            let events = BrowserEvents(browser: tab.browser, app: app, operation: token)
            do {
                try events.select(tab)
                DispatchQueue.main.async {
                    guard !token.isCancelled else { return }
                    guard !app.isTerminated, app.activate(options: []) else {
                        completion(TabError.unavailable.message)
                        return
                    }
                    completion(nil)
                }
            } catch {
                let message = ((error as? TabError) ?? .unavailable).message
                DispatchQueue.main.async { if !token.isCancelled { completion(message) } }
            }
        }
    }
}
