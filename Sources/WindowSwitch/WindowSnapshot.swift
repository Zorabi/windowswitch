// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import WindowFocus

/// Only on-screen windows need descriptions. Their order is front to back.
struct ScreenWindow {
    let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let layer: Int
    let alpha: Double

    init?(_ row: [String: Any]) {
        guard (row[kCGWindowIsOnscreen as String] as? Bool) != false,
              let number = row[kCGWindowNumber as String] as? NSNumber,
              let owner = row[kCGWindowOwnerPID as String] as? NSNumber,
              let rect = row[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary) else { return nil }
        id = number.uint32Value
        pid = owner.int32Value
        self.bounds = bounds
        layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        alpha = (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
    }

    // Include confirmation dialogs and other uncached windows when checking Cmd+W.
    var blocksAutomaticReturn: Bool { alpha > 0.05 && bounds.width >= 70 && bounds.height >= 70 }

    static func screenName(for window: CGRect, screens: [(String, CGRect)]) -> String? {
        var best: (name: String, area: CGFloat)?
        for (name, frame) in screens {
            let overlap = frame.intersection(window)
            let area = overlap.width * overlap.height
            if !overlap.isEmpty && area > (best?.area ?? 0) { best = (name, area) }
        }
        return best?.name
    }

    static func read() -> [ScreenWindow]? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]]
        return rows?.compactMap(ScreenWindow.init)
    }
}

struct WindowSnapshot {
    let sampledAt: TimeInterval
    let visible: [ScreenWindow]
    // A failed lookup must not turn every cached window into a reopen action.
    let liveIDs: Set<CGWindowID>?

    static func read(afterClosing source: WindowItem? = nil) -> WindowSnapshot? {
        let start = ProcessInfo.processInfo.systemUptime
        guard let visible = ScreenWindow.read() else { return nil }
        var count = 0
        var ids = WSCopyWindowIDs(&count).map { buffer in
            defer { free(buffer) }
            return Set(UnsafeBufferPointer(start: buffer, count: count))
        }
        // AppKit may retain the number of a closed NSWindow. Only discard it
        // on an explicit invalid-element result, never on an AX timeout.
        if let source, let id = source.windowID, let element = source.element,
           ids?.contains(id) == true, !visible.contains(where: { $0.id == id }),
           !source.minimized, !source.application.isHidden {
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
                ids?.remove(id)
            }
        }
        return WindowSnapshot(sampledAt: start, visible: visible, liveIDs: ids)
    }

    func frontWindow(pid: pid_t, among items: [WindowItem]) -> WindowItem? {
        for window in visible where window.pid == pid {
            if let item = items.first(where: { $0.pid == pid && $0.windowID == window.id }) { return item }
        }
        return nil
    }

    /// Preserve the slot of a closed last window, including named primary
    /// windows whose application may still have other, independent windows.
    func reconcile(_ items: [WindowItem]) -> [WindowItem] {
        guard let liveIDs else { return items }
        let live = items.filter { item in
            item.isLocalSettings || item.isApplicationEntry || item.windowID.map(liveIDs.contains) != false ||
                item.minimized || item.application.isHidden
        }
        guard live.count != items.count else { return items }
        let liveKeys = Set(live.map(\.key))
        let byPID = Dictionary(grouping: live.filter { !$0.isApplicationEntry }, by: \.pid)
        var seen = Set<String>()
        return items.compactMap { old in
            let item: WindowItem
            if liveKeys.contains(old.key) { item = old }
            else {
                guard !old.application.isTerminated, old.isPrimaryWindow || old.policy.primaryWindowTitles.isEmpty,
                      old.policy.shouldIncludeApplicationEntry(isRegular: old.application.activationPolicy == .regular,
                          windowTitles: (byPID[old.pid] ?? []).map(\.title)) else { return nil }
                item = old.applicationReopenEntry
            }
            return seen.insert(item.key).inserted ? item : nil
        }
    }
}

extension AutomaticReturnPolicy {
    /// nil means the source still has a visible window, including unsaved-work sheets.
    static func visibleTargets(afterClosing source: pid_t, in windows: [ScreenWindow]) -> Set<CGWindowID>? {
        var ids = Set<CGWindowID>()
        for window in windows where window.blocksAutomaticReturn {
            if window.pid == source { return nil }
            ids.insert(window.id)
        }
        return ids
    }
}
