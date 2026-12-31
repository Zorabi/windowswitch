// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit

struct SwitcherEntry {
    enum Target {
        case window(WindowItem)
        case tab(BrowserTab)
    }

    var target: Target
    let key: String
    let application: NSRunningApplication
    let title: String
    let detail: String
    let searchableDetail: String
    let badge: String
    let appName: String
    let group: String
    var match = SearchMatch()

    init(_ item: WindowItem, suffix: String = "") {
        target = .window(item)
        key = item.key
        application = item.application
        appName = item.appName
        group = item.application.bundleIdentifier ?? "pid:\(item.pid)"
        title = item.title
        searchableDetail = item.isApplicationEntry && !item.isLocalSettings ? item.policy.applicationEntryDetail : item.appName
        detail = searchableDetail + suffix
        badge = item.isApplicationEntry ? "重新打开" : (item.minimized ? "已最小化" : "")
    }

    init(_ tab: BrowserTab) {
        target = .tab(tab)
        key = tab.key
        application = tab.application
        appName = tab.browser.name
        group = tab.browser.rawValue
        title = tab.title
        detail = tab.detail
        searchableDetail = detail
        badge = "标签页"
    }

    static func windows(_ items: [WindowItem]) -> [SwitcherEntry] {
        // Only repeat titles need extra context. Never merge two different AX targets.
        struct Label: Hashable { let app: String; let title: String }
        let duplicates = Dictionary(grouping: items.indices.filter { !items[$0].isApplicationEntry }) {
            Label(app: items[$0].appName, title: items[$0].title)
        }.values.filter { $0.count > 1 }
        var suffixes = [Int: String]()
        for peers in duplicates {
            let descriptions = peers.map { index -> String in
                let item = items[index]
                var parts: [String] = []
                if let screen = item.screenName { parts.append(screen) }
                if item.size.width > 0, item.size.height > 0 {
                    parts.append("\(Int(item.size.width)) × \(Int(item.size.height))")
                }
                return parts.joined(separator: " · ")
            }
            let counts = Dictionary(grouping: descriptions, by: { $0 }).mapValues(\.count)
            for (position, index) in peers.enumerated() {
                let description = descriptions[position]
                var suffix = description.isEmpty ? "" : " · " + description
                if counts[description, default: 0] > 1 {
                    suffix += " · " + (items[index].windowID.map { "#\($0)" } ?? "窗口 \(position + 1)")
                }
                suffixes[index] = suffix
            }
        }
        return items.indices.map { SwitcherEntry(items[$0], suffix: suffixes[$0] ?? "") }
    }
}

enum SwitcherRow {
    case header(id: String, name: String, count: Int, collapsed: Bool)
    case entry(SwitcherEntry)

    var key: String {
        switch self {
        case .header(let id, _, _, _): return "group:" + id
        case .entry(let entry): return entry.key
        }
    }

    var group: String {
        switch self {
        case .header(let id, _, _, _): return id
        case .entry(let entry): return entry.group
        }
    }

    var height: CGFloat {
        if case .header = self { return 34 }
        return 64
    }

    var isNavigationTarget: Bool {
        if case .header(_, _, _, let collapsed) = self { return collapsed }
        return true
    }

    func sameAppearance(as other: SwitcherRow) -> Bool {
        switch (self, other) {
        case (.header(let id, let name, let count, let collapsed), .header(let id2, let name2, let count2, let collapsed2)):
            return id == id2 && name == name2 && count == count2 && collapsed == collapsed2
        case (.entry(let a), .entry(let b)):
            return a.key == b.key && a.title == b.title && a.detail == b.detail && a.badge == b.badge && a.match == b.match
        default: return false
        }
    }
}

struct SwitcherList {
    var rows: [SwitcherRow] = []
    var count = 0

    init(entries: [SwitcherEntry], query: String, index: WindowSearch, grouped: Bool, collapsed: Set<String>) {
        let terms = WindowSearch.Query(query)
        let matches: [SwitcherEntry]
        if terms.words.isEmpty { matches = entries }
        else {
            matches = entries.compactMap { entry -> SwitcherEntry? in
                guard let match = index.match(terms, title: entry.title, detail: entry.searchableDetail) else { return nil }
                var result = entry
                result.match = match
                return result
            }.sorted { $0.match.rank < $1.match.rank }
        }
        count = matches.count
        guard grouped else { rows = matches.map(SwitcherRow.entry); return }
        var groups = Dictionary(grouping: matches, by: \.group)
        for entry in matches {
            guard let members = groups.removeValue(forKey: entry.group) else { continue }
            let folded = collapsed.contains(entry.group)
            rows.append(.header(id: entry.group, name: entry.appName, count: members.count, collapsed: folded))
            if !folded { rows += members.map(SwitcherRow.entry) }
        }
    }

    func selection(preserving key: String?, fallback index: Int) -> Int? {
        guard !rows.isEmpty else { return nil }
        if let key, let position = rows.firstIndex(where: { $0.key == key && $0.isNavigationTarget }) { return position }
        let start = min(max(index, 0), rows.count - 1)
        return rows[start...].firstIndex(where: \.isNavigationTarget) ?? rows.firstIndex(where: \.isNavigationTarget)
    }

    func next(from selected: Int, reverse: Bool) -> Int? {
        guard !rows.isEmpty else { return nil }
        guard rows.indices.contains(selected) else {
            return reverse ? rows.lastIndex(where: \.isNavigationTarget) : rows.firstIndex(where: \.isNavigationTarget)
        }
        for distance in 1...rows.count {
            let i = (selected + (reverse ? -distance : distance) + rows.count) % rows.count
            if rows[i].isNavigationTarget { return i }
        }
        return nil
    }
}
