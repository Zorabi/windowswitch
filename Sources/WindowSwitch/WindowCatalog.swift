// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import ApplicationServices
import Carbon
import WindowFocus

struct WindowItem {
    let key: String
    let pid: pid_t
    let windowID: CGWindowID?
    let application: NSRunningApplication
    let element: AXUIElement?
    let appName: String
    let title: String
    let minimized: Bool
    let size: CGSize
    var screenName: String?
    var isLocalSettingsReopen = false
    var lastUsedAt = Date.distantPast

    var isRunning: Bool {
        guard pid > 0, application.processIdentifier == pid, !application.isTerminated else { return false }
        if pid == ProcessInfo.processInfo.processIdentifier { return true }
        guard let current = NSRunningApplication(processIdentifier: pid), !current.isTerminated else { return false }
        if let previousLaunch = application.launchDate, let currentLaunch = current.launchDate {
            return previousLaunch == currentLaunch
        }
        return application.bundleIdentifier == current.bundleIdentifier
    }

    var isLocalSettings: Bool { key == "local:settings" }
    var policy: ApplicationWindowPolicy {
        ApplicationWindowPolicy.forApplication(bundleID: application.bundleIdentifier)
    }
    var isApplicationEntry: Bool { isLocalSettings ? isLocalSettingsReopen : element == nil }
    var isPrimaryWindow: Bool { policy.isPrimaryWindow(title: title, isApplicationEntry: isApplicationEntry) }
    var canRepresentForegroundWindow: Bool { !isApplicationEntry }

    var applicationReopenEntry: WindowItem {
        return WindowItem(key: "app:\(pid)", pid: pid, windowID: nil, application: application,
            element: nil, appName: appName, title: appName, minimized: false, size: .zero, lastUsedAt: lastUsedAt)
    }

    func canReplaceInSwitcher(_ old: WindowItem) -> Bool {
        guard pid == old.pid, isApplicationEntry != old.isApplicationEntry else { return false }
        // Named primary windows reopen independently of other windows. Default
        // application entries exist only when the last window has disappeared.
        if !policy.primaryWindowTitles.isEmpty { return isPrimaryWindow && old.isPrimaryWindow }
        return true
    }
}

enum AXRead {
    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    static func element(_ source: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = value(source, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        (value(element, attribute) as? NSNumber)?.boolValue
    }

    static func size(_ element: AXUIElement) -> CGSize? {
        guard let value = value(element, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cgSize, &result) else { return nil }
        return result
    }

    // Optional, read-only bridge between AX and CoreGraphics window identities.
    // Selection and focus still work using the AX element if this symbol is unavailable.
    private static let idFunction: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32).self)
    }()

    static func windowID(_ element: AXUIElement) -> CGWindowID? {
        var result: CGWindowID = 0
        guard idFunction?(element, &result) == 0, result != 0 else { return nil }
        return result
    }

    static func key(pid: pid_t, element: AXUIElement) -> String {
        if let id = windowID(element) { return "\(pid):\(id)" }
        return "\(pid):ax:\(CFHash(element))"
    }
}

final class WindowCatalog {
    var onWindowListChanged: (() -> Void)?
    private var scanDiagnostics = ScanDiagnostics()
    private var observedWindows: [String: AXUIElement] = [:]
    var onWindowFocused: ((WindowItem, Date) -> Void)?
    private let queue = DispatchQueue(label: "dongx.windowswitch.windows", qos: .userInitiated)
    private let windowCommandQueue = DispatchQueue(label: "dongx.windowswitch.window-commands", qos: .userInteractive)
    private let focusQueue = DispatchQueue(label: "dongx.windowswitch.focus", qos: .userInteractive)
    private let verificationQueue = DispatchQueue(label: "dongx.windowswitch.focus-verification", qos: .userInitiated)
    private var recency = WindowRecency()
    private var cached: [String: WindowItem] = [:]
    private var observers: [pid_t: AXObserver] = [:]
    // Accessed only on the main thread, along with focus request delivery.
    private var pendingReopenID: UUID?
    private var activeFocusRequest: WindowFocusRequest?

    private func windowTitle(_ title: String, application: NSRunningApplication, size: CGSize) -> String {
        guard title.isEmpty else { return title }
        let name = ApplicationWindowPolicy.forApplication(bundleID: application.bundleIdentifier).unnamedWindowName
        return "\(name) · \(Int(size.width)) × \(Int(size.height))"
    }

    private func remember(_ window: AXUIElement, application: NSRunningApplication) {
        let size = AXRead.size(window) ?? .zero
        guard size.width >= 70, size.height >= 70 else { return }
        let key = AXRead.key(pid: application.processIdentifier, element: window)
        let title = (AXRead.value(window, kAXTitleAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        cached[key] = WindowItem(key: key, pid: application.processIdentifier, windowID: AXRead.windowID(window),
            application: application, element: window, appName: application.localizedName ?? "应用",
            title: windowTitle(title, application: application, size: size),
            minimized: AXRead.bool(window, kAXMinimizedAttribute) == true, size: size)
    }

    private func observe(_ application: NSRunningApplication) {
        let pid = application.processIdentifier
        guard observers[pid] == nil else { return }
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let catalog = Unmanaged<WindowCatalog>.fromOpaque(context).takeUnretainedValue()
            catalog.noteWindowEvent(element, notification: notification as String)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let source = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(source, 0.25)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for notification in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification,
                             kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification] {
            _ = AXObserverAddNotification(observer, source, notification as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
    }

    // Application-wide destruction events also fire for ordinary controls and web content.
    // Register once per actual window, on the catalog queue.
    private func observeDestruction(of item: WindowItem) {
        guard let observer = observers[item.pid], let element = item.element else { return }
        if let previous = observedWindows[item.key], CFEqual(previous, element) { return }
        let result = AXObserverAddNotification(observer, element, kAXUIElementDestroyedNotification as CFString,
                                               Unmanaged.passUnretained(self).toOpaque())
        if result != .cannotComplete { observedWindows[item.key] = element }
    }

    private func noteWindowEvent(_ element: AXUIElement, notification: String) {
        if notification == kAXUIElementDestroyedNotification {
            queue.async { [self] in
                guard let key = observedWindows.first(where: { CFEqual($0.value, element) })?.key else { return }
                observedWindows.removeValue(forKey: key)
                if let cachedElement = cached[key]?.element, CFEqual(cachedElement, element) {
                    cached.removeValue(forKey: key)
                }
            }
            onWindowListChanged?()
            return
        }
        if [kAXWindowCreatedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification].contains(notification) {
            onWindowListChanged?()
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        let now = Date()
        let wasFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        let onlyTarget = activeFocusRequest?.isPending == true && activeFocusRequest?.pid == app.processIdentifier
        let expectedID = activeFocusRequest?.targetWindowID
        // Capture the element delivered by AX. Reading the frontmost application
        // later can lose a window when several windows are created in succession.
        queue.async { [self] in
            AXUIElementSetMessagingTimeout(element, 0.15)
            let role = AXRead.value(element, kAXRoleAttribute) as? String
            let isWindow = role == kAXWindowRole || role == kAXSheetRole
            let window = isWindow ? element : AXRead.element(element, kAXFocusedWindowAttribute)
            guard let window else { return }
            remember(window, application: app)
            if notification == kAXFocusedWindowChangedNotification, wasFrontmost {
                let key = AXRead.key(pid: app.processIdentifier, element: window)
                guard !onlyTarget || (expectedID != nil && cached[key]?.windowID == expectedID) else { return }
                recency.recordWindow(key: key, pid: app.processIdentifier,
                    isPrimary: cached[key]?.isPrimaryWindow == true, at: now)
                if let item = cached[key] { publishFocusedWindow(item, at: now) }
            }
        }
    }

    func shouldRecordWindowUse(_ item: WindowItem) -> Bool {
        guard let request = activeFocusRequest, request.isPending, request.pid == item.pid else { return true }
        // Activation can expose the old main window before the target is ready.
        // Verified focus and actual AX events publish their own timestamps.
        return false
    }

    private func publishFocusedWindow(_ item: WindowItem, at date: Date) {
        // UI MRU delivery must not wait behind another full catalog scan.
        DispatchQueue.main.async { [weak self] in self?.onWindowFocused?(item, date) }
    }

    func noteFocusedWindow() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        let now = Date()
        let onlyTarget = activeFocusRequest?.isPending == true && activeFocusRequest?.pid == app.processIdentifier
        let expectedID = activeFocusRequest?.targetWindowID
        queue.async { [self] in
            recency.recordApplication(pid: app.processIdentifier, at: now)
            let source = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(source, 0.15)
            if let window = AXRead.element(source, kAXFocusedWindowAttribute) {
                remember(window, application: app)
                let key = AXRead.key(pid: app.processIdentifier, element: window)
                if !onlyTarget || (expectedID != nil && cached[key]?.windowID == expectedID) {
                    recency.recordWindow(key: key, pid: app.processIdentifier, isPrimary: cached[key]?.isPrimaryWindow == true, at: now)
                    if let item = cached[key] { publishFocusedWindow(item, at: now) }
                }
            }
            observe(app)
        }
    }

    func noteWindowUse(_ item: WindowItem, at date: Date) {
        queue.async { [self] in
            recency.recordWindow(key: item.key, pid: item.pid, isPrimary: item.isPrimaryWindow, at: date)
        }
    }

    func noteLocalWindowUse(key: String, pid: pid_t) {
        let now = Date()
        queue.async { [self] in recency.recordWindow(key: key, pid: pid, isPrimary: false, at: now) }
    }

    func load(additionalItems: [WindowItem] = [], completion: @escaping ([WindowItem], WindowSnapshot?, Bool) -> Void) {
        queue.async { [self] in
            let apps = NSWorkspace.shared.runningApplications.filter { app in
                guard !app.isTerminated, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return false }
                let policy = ApplicationWindowPolicy.forApplication(bundleID: app.bundleIdentifier)
                return app.activationPolicy == .regular || policy.includesNonRegularApplication
            }
            let snapshot = WindowSnapshot.read()
            var reliable = snapshot?.liveIDs != nil
            let visible = snapshot?.visible ?? []
            let byPID = Dictionary(grouping: visible, by: \.pid)
            var order: [CGWindowID: Int] = [:]
            for (index, window) in visible.enumerated() { order[window.id] = index }
            var items: [WindowItem] = []
            var seen: Set<String> = []
            var diagnostics: [[String: Any]] = []
            for app in apps {
                observe(app)
                let policy = ApplicationWindowPolicy.forApplication(bundleID: app.bundleIdentifier)
                let source = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(source, policy.discoversAdditionalWindows ? 1.0 : 0.25)
                var raw: CFTypeRef?
                let readResult = AXUIElementCopyAttributeValue(source, kAXWindowsAttribute as CFString, &raw)
                if readResult != .success && readResult != .attributeUnsupported && readResult != .noValue &&
                    readResult != .notImplemented { reliable = false }
                let reportedWindows = raw as? [AXUIElement] ?? []
                var reportedKeys = Set(reportedWindows.map { AXRead.key(pid: app.processIdentifier, element: $0) })
                var windows = reportedWindows
                if policy.discoversAdditionalWindows {
                    // Some applications expose only their current window through AXWindows.
                    // Other top-level references still identify separate windows.
                    for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                        if let window = AXRead.element(source, attribute) {
                            windows.append(window)
                            reportedKeys.insert(AXRead.key(pid: app.processIdentifier, element: window))
                        }
                    }
                    let children = AXRead.value(source, kAXChildrenAttribute) as? [AXUIElement] ?? []
                    for child in children {
                        AXUIElementSetMessagingTimeout(child, 0.15)
                        let role = AXRead.value(child, kAXRoleAttribute) as? String
                        if role == kAXWindowRole || role == kAXSheetRole { windows.append(child) }
                    }
                    // Some independent-looking windows are exposed as sheets
                    // attached to a parent instead of appearing in AXWindows.
                    for window in windows {
                        AXUIElementSetMessagingTimeout(window, 0.25)
                        let children = AXRead.value(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
                        for child in children {
                            AXUIElementSetMessagingTimeout(child, 0.15)
                            if AXRead.value(child, kAXRoleAttribute) as? String == kAXSheetRole { windows.append(child) }
                        }
                    }
                }
                let before = items.count
                var windowDetails: [[String: Any]] = []
                var candidateKeys = Set<String>()
                for window in windows {
                    AXUIElementSetMessagingTimeout(window, 0.25)
                    let key = AXRead.key(pid: app.processIdentifier, element: window)
                    guard candidateKeys.insert(key).inserted else { continue }
                    AXUIElementSetMessagingTimeout(window, 0.25)
                    let role = AXRead.value(window, kAXRoleAttribute) as? String
                    let subrole = AXRead.value(window, kAXSubroleAttribute) as? String
                    let size = AXRead.size(window) ?? .zero
                    windowDetails.append(["role": role ?? "", "subrole": subrole ?? "", "width": size.width, "height": size.height, "id": AXRead.windowID(window) ?? 0])
                    let isIndependentSheet = policy.discoversAdditionalWindows &&
                        (role == kAXSheetRole) && AXRead.windowID(window) != nil
                    guard role == nil || role == kAXWindowRole || isIndependentSheet else { continue }
                    guard subrole != kAXFloatingWindowSubrole else { continue }
                    guard (size == .zero) || (size.width >= 70 && size.height >= 70) else { continue }
                    guard seen.insert(key).inserted else { continue }
                    let title = (AXRead.value(window, kAXTitleAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let item = WindowItem(
                        key: key, pid: app.processIdentifier, windowID: AXRead.windowID(window),
                        application: app, element: window, appName: app.localizedName ?? "应用",
                        title: windowTitle(title, application: app, size: size),
                        minimized: AXRead.bool(window, kAXMinimizedAttribute) == true, size: size
                    )
                    if !reportedKeys.contains(key),
                       !policy.retainsUnreportedWindow(isPrimary: item.isPrimaryWindow, isMinimized: item.minimized,
                           isApplicationHidden: app.isHidden,
                           isOnscreen: item.windowID.flatMap { order[$0] } != nil,
                           hasReliableWindowList: snapshot != nil && readResult == .success) { continue }
                    items.append(item)
                    cached[key] = item
                }
                for item in cached.values where item.pid == app.processIdentifier && !seen.contains(item.key) {
                    guard let element = item.element,
                          policy.retainsUnreportedWindow(isPrimary: item.isPrimaryWindow,
                              isMinimized: AXRead.bool(element, kAXMinimizedAttribute) == true,
                              isApplicationHidden: app.isHidden,
                              isOnscreen: item.windowID.flatMap { order[$0] } != nil,
                              hasReliableWindowList: snapshot != nil && readResult == .success),
                          item.windowID == AXRead.windowID(element),
                          item.windowID.map({ snapshot?.liveIDs?.contains($0) ?? true }) == true || AXRead.bool(element, kAXMinimizedAttribute) == true || app.isHidden else { continue }
                    items.append(item)
                    seen.insert(item.key)
                }
                diagnostics.append([
                    "bundleID": app.bundleIdentifier ?? "", "pid": app.processIdentifier,
                    "activationPolicy": app.activationPolicy.rawValue, "axError": readResult.rawValue,
                    "reportedWindows": reportedWindows.count, "candidateWindows": candidateKeys.count,
                    "listedWindows": items.count - before, "windows": windowDetails,
                    "systemWindows": (byPID[app.processIdentifier] ?? []).compactMap { window -> [String: Any]? in
                        guard window.bounds.width >= 70, window.bounds.height >= 70 else { return nil }
                        return ["id": window.id, "width": window.bounds.width,
                                "height": window.bounds.height, "layer": window.layer]
                    }
                ])
                let titles = items.filter { $0.pid == app.processIdentifier && $0.element != nil }.map(\.title)
                if ApplicationEntryPolicy.shouldInclude(bundleID: app.bundleIdentifier, isRegular: app.activationPolicy == .regular, windowTitles: titles) {
                    let name = app.localizedName ?? "应用"
                    items.append(WindowItem(key: "app:\(app.processIdentifier)", pid: app.processIdentifier,
                        windowID: nil, application: app, element: nil, appName: name,
                        title: name, minimized: false, size: .zero))
                }
            }
            for item in items { observeDestruction(of: item) }
            observedWindows = observedWindows.filter { seen.contains($0.key) }
            items.append(contentsOf: additionalItems)
            let livePIDs = Set(apps.map(\.processIdentifier) + additionalItems.map(\.pid))
            cached = cached.filter { livePIDs.contains($0.value.pid) }
            for (pid, observer) in observers where !livePIDs.contains(pid) {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                observers.removeValue(forKey: pid)
            }
            if let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("dongx.windowswitch") {
                do {
                    try scanDiagnostics.write(diagnostics, to: directory, now: ProcessInfo.processInfo.systemUptime)
                } catch { /* Diagnostics must never prevent window switching. */ }
            }
            let liveKeys = Set(items.map(\.key))
            recency.retain(windowKeys: liveKeys, pids: livePIDs)
            let windowCounts = Dictionary(grouping: items.filter { !$0.isApplicationEntry }, by: \.pid).mapValues(\.count)
            for index in items.indices {
                let item = items[index]
                items[index].lastUsedAt = recency.date(key: item.key, pid: item.pid,
                    isApplication: item.isApplicationEntry, prefersPrimary: item.isPrimaryWindow,
                    isOnlyWindow: !item.isApplicationEntry && windowCounts[item.pid] == 1)
            }
            items.sort { left, right in
                let leftDate = left.lastUsedAt
                let rightDate = right.lastUsedAt
                if leftDate != rightDate { return leftDate > rightDate }
                let leftOrder = left.windowID.flatMap { order[$0] } ?? Int.max
                let rightOrder = right.windowID.flatMap { order[$0] } ?? Int.max
                if leftOrder != rightOrder { return leftOrder < rightOrder }
                return left.key < right.key
            }
            DispatchQueue.main.async { completion(items, snapshot, reliable) }
        }
    }

    func cancelPendingFocus() {
        pendingReopenID = nil
        activeFocusRequest?.cancel()
        activeFocusRequest = nil
    }

    func notePanelRelease(_ reason: String) { activeFocusRequest?.mark("panel_" + reason) }

    private func reopenPrimaryWindow(_ item: WindowItem, request: WindowFocusRequest,
                                  onFronted: @escaping () -> Void, completion: @escaping (String?) -> Void) {
        guard let url = item.application.bundleURL else {
            request.finish("application_url_unavailable")
            completion("无法定位该应用，请从访达中打开。")
            return
        }
        let id = UUID()
        pendingReopenID = id
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        request.mark("reopen_requested")
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self, self.pendingReopenID == id, !request.isCancelled else { return }
                request.mark("reopen_returned")
                if let error {
                    self.pendingReopenID = nil
                    request.finish("reopen_failed")
                    completion("打开应用失败：\(error.localizedDescription)")
                } else {
                    self.waitForPrimaryWindow(item, requestID: id, request: request, attempt: 0, onFronted: onFronted, completion: completion)
                }
            }
        }
    }

    private func waitForPrimaryWindow(_ item: WindowItem, requestID: UUID, request: WindowFocusRequest, attempt: Int,
                                   onFronted: @escaping () -> Void, completion: @escaping (String?) -> Void) {
        guard pendingReopenID == requestID, !request.isCancelled else { return }
        guard !item.application.isTerminated else {
            pendingReopenID = nil
            request.finish("application_exited")
            completion("目标应用已经退出，请重新选择窗口。")
            return
        }
        focusQueue.async { [self] in
            guard !request.isCancelled else { return }
            let source = AXUIElementCreateApplication(item.pid)
            AXUIElementSetMessagingTimeout(source, 0.15)
            var windows = AXRead.value(source, kAXWindowsAttribute) as? [AXUIElement] ?? []
            for attribute in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                if let window = AXRead.element(source, attribute) { windows.append(window) }
            }
            windows.append(contentsOf: AXRead.value(source, kAXChildrenAttribute) as? [AXUIElement] ?? [])
            var found: WindowItem?
            var seen = Set<String>()
            for window in windows {
                guard !request.isCancelled else { return }
                AXUIElementSetMessagingTimeout(window, 0.15)
                let key = AXRead.key(pid: item.pid, element: window)
                guard seen.insert(key).inserted,
                      AXRead.value(window, kAXRoleAttribute) as? String == kAXWindowRole else { continue }
                let title = (AXRead.value(window, kAXTitleAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard item.policy.isPrimaryWindow(title: title) else { continue }
                found = WindowItem(key: key, pid: item.pid, windowID: AXRead.windowID(window),
                    application: item.application, element: window, appName: item.appName, title: title,
                    minimized: AXRead.bool(window, kAXMinimizedAttribute) == true, size: AXRead.size(window) ?? .zero)
                break
            }
            let target = found
            DispatchQueue.main.async { [self] in
                guard pendingReopenID == requestID, !request.isCancelled else { return }
                if let target {
                    request.updateTarget(target.windowID)
                    request.mark("reopen_main_found")
                    pendingReopenID = nil
                    if let window = target.element {
                        queue.async { [self] in remember(window, application: target.application) }
                        // Restored windows use the same policy as existing windows.
                        focusExistingWindow(target, selectedElement: window, request: request,
                                            onFronted: onFronted, completion: completion)
                    }
                } else if attempt < 12 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        self?.waitForPrimaryWindow(item, requestID: requestID, request: request, attempt: attempt + 1, onFronted: onFronted, completion: completion)
                    }
                } else {
                    pendingReopenID = nil
                    NSLog("Primary window unavailable after background reopen: pid=%d", item.pid)
                    request.finish("reopen_unconfirmed")
                    completion(nil)
                }
            }
        }
    }

    private func focusWindowByID(_ item: WindowItem, request: WindowFocusRequest,
                                   onFronted: @escaping () -> Void, completion: @escaping (String?) -> Void) {
        guard !request.isCancelled else { return }
        guard item.windowID != nil, !item.application.isTerminated else {
            request.finish("target_unavailable")
            completion("目标窗口不可用，请重新选择。")
            return
        }
        if item.minimized {
            focusQueue.async { [self] in
                guard !request.isCancelled else { return }
                request.mark("restore_started")
                let source = AXUIElementCreateApplication(item.pid)
                AXUIElementSetMessagingTimeout(source, 0.15)
                let candidates = AXRead.value(source, kAXWindowsAttribute) as? [AXUIElement] ?? []
                let current = candidates.first { AXRead.windowID($0) == item.windowID }
                let cached = item.element.flatMap { AXRead.windowID($0) == item.windowID ? $0 : nil }
                guard !request.isCancelled else { return }
                guard let window = current ?? cached else {
                    request.finish("restore_window_unavailable")
                    DispatchQueue.main.async { if !request.isCancelled { completion("目标窗口暂时不可用，请重新选择。") } }
                    return
                }
                AXUIElementSetMessagingTimeout(window, 0.15)
                let restored = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                request.mark("restore_returned", result: restored.rawValue)
                guard !request.isCancelled else { return }
                guard restored == .success else {
                    request.finish("restore_failed")
                    DispatchQueue.main.async { if !request.isCancelled { completion("目标应用未接受窗口恢复请求。") } }
                    return
                }
                activateWindowByID(item, request: request, onFronted: onFronted, completion: completion)
            }
        } else {
            activateWindowByID(item, request: request, onFronted: onFronted, completion: completion)
        }
    }

    private func activateWindowByID(_ item: WindowItem, request: WindowFocusRequest,
                                     onFronted: @escaping () -> Void, completion: @escaping (String?) -> Void) {
        request.mark("activation_queued")
        windowCommandQueue.async { [self] in
            guard !request.isCancelled else { return }
            guard !item.application.isTerminated, let id = item.windowID else {
                request.finish("target_unavailable")
                DispatchQueue.main.async { if !request.isCancelled { completion("目标窗口不可用，请重新选择。") } }
                return
            }
            guard request.beginActivation() else { return }
            let activation = WSActivateWindow(item.pid, id)
            request.mark("activation_returned", result: activation)
            guard !request.isCancelled else { return }
            guard activation == noErr else {
                request.finish("activation_failed")
                DispatchQueue.main.async { if !request.isCancelled { onFronted(); completion(nil) } }
                return
            }
            // This step transfers key focus; fronting by window ID alone does not.
            let key = WSMakeWindowKey(item.pid, id)
            request.mark("key_returned", result: key)
            guard !request.isCancelled else { return }
            DispatchQueue.main.async {
                guard !request.isCancelled else { return }
                request.mark("handoff_callback")
                onFronted()
                completion(nil)
            }
            guard key == noErr else { request.finish("key_unconfirmed"); return }
            focusQueue.async { [self] in
                // The app may have accepted the WindowServer requests while its
                // own key/main window still names the previous window. Complete the
                // app-internal raise before checking focus, as in AltTab's pipeline.
                raiseTargetWindow(item, request: request)
                scheduleFocusVerification(item, request: request)
            }
        }
    }

    private func raiseTargetWindow(_ item: WindowItem, request: WindowFocusRequest) {
        guard !request.isCancelled, request.activationAge < WindowFocusVerification.raiseDeadline,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == item.pid,
              let id = item.windowID else { return }
        request.mark("target_raise_started")
        var result: AXError = .invalidUIElement
        if let cached = item.element {
            AXUIElementSetMessagingTimeout(cached, 0.12)
            if AXRead.windowID(cached) == id, !request.isCancelled {
                result = AXUIElementPerformAction(cached, kAXRaiseAction as CFString)
                request.mark("cached_raise_returned", result: result.rawValue)
            }
        }
        // Rebind an invalid AX proxy by exact ID once. Never select another
        // window merely because it is the only window AX happens to expose.
        if result == .invalidUIElement, !request.isCancelled, request.activationAge < WindowFocusVerification.raiseDeadline {
            let source = AXUIElementCreateApplication(item.pid)
            AXUIElementSetMessagingTimeout(source, 0.12)
            let windows = AXRead.value(source, kAXWindowsAttribute) as? [AXUIElement] ?? []
            if let fresh = windows.first(where: { AXRead.windowID($0) == id }),
               !request.isCancelled, request.activationAge < WindowFocusVerification.raiseDeadline,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == item.pid {
                AXUIElementSetMessagingTimeout(fresh, 0.12)
                result = AXUIElementPerformAction(fresh, kAXRaiseAction as CFString)
                request.mark("fresh_raise_returned", result: result.rawValue)
                queue.async { [self] in remember(fresh, application: item.application) }
            }
        }
    }

    func focus(_ item: WindowItem, requestedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
               origin: WindowFocusOrigin = .switcher, panelLatency: TimeInterval? = nil,
               onFronted: @escaping () -> Void = {}, completion: @escaping (String?) -> Void) {
        cancelPendingFocus()
        // A reopen action restores a window of a running application. It must
        // never launch an application that exited after this list was captured.
        guard item.isRunning else {
            completion("目标应用已经退出，请重新选择。")
            return
        }
        let request = WindowFocusRequest(pid: item.pid, windowID: item.windowID, startedAt: requestedAt,
            diagnosticFile: item.policy.focusDiagnosticFile, origin: origin, isReopen: item.isApplicationEntry,
            panelLatency: panelLatency)
        activeFocusRequest = request
        guard let selectedElement = item.element else {
            if item.isPrimaryWindow {
                reopenPrimaryWindow(item, request: request, onFronted: onFronted, completion: completion)
                return
            }
            // This is an explicitly selected application entry, not a fallback
            // from a failed window focus. Closed main windows need a reopen event.
            guard let url = item.application.bundleURL else {
                request.finish("application_url_unavailable")
                completion("无法定位该应用，请从访达中打开。")
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            request.mark("application_reopen_requested")
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                DispatchQueue.main.async {
                    guard !request.isCancelled else { return }
                    request.finish(error == nil ? "application_opened" : "application_open_failed")
                    if error == nil {
                        let usedAt = Date()
                        self.publishFocusedWindow(item, at: usedAt)
                        self.queue.async { [self] in
                            self.recency.recordWindow(key: item.key, pid: item.pid, isPrimary: item.isPrimaryWindow, at: usedAt)
                        }
                    }
                    onFronted()
                    completion(error.map { "打开应用失败：\($0.localizedDescription)" })
                }
            }
            return
        }
        focusExistingWindow(item, selectedElement: selectedElement, request: request,
                            onFronted: onFronted, completion: completion)
    }

    /// A retained CG ID alone does not prove that a closed primary window can be raised.
    private func resolveUnavailablePrimaryWindow(_ item: WindowItem, request: WindowFocusRequest,
                                               onFronted: @escaping () -> Void, completion: @escaping (String?) -> Void) {
        focusQueue.async { [self] in
            guard !request.isCancelled else { return }
            let source = AXUIElementCreateApplication(item.pid)
            AXUIElementSetMessagingTimeout(source, 0.15)
            var raw: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(source, kAXWindowsAttribute as CFString, &raw)
            var windows = raw as? [AXUIElement] ?? []
            for attribute in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                if let window = AXRead.element(source, attribute) { windows.append(window) }
            }
            let stillReported = windows.contains { AXRead.windowID($0) == item.windowID }
            let isMinimized = item.element.flatMap { AXRead.bool($0, kAXMinimizedAttribute) } == true
            // Failed AX reads are inconclusive. Other Spaces still report their
            // live windows through AX and continue through normal activation.
            let shouldReopen = result == .success && !stillReported && !isMinimized && !item.application.isHidden
            guard !request.isCancelled else { return }
            if shouldReopen {
                DispatchQueue.main.async { [self] in
                    guard !request.isCancelled else { return }
                    request.markReopen()
                    reopenPrimaryWindow(item.applicationReopenEntry, request: request,
                                        onFronted: onFronted, completion: completion)
                }
            } else {
                DispatchQueue.main.async { [self] in
                    focusWindowByID(item, request: request, onFronted: onFronted, completion: completion)
                }
            }
        }
    }

    private func focusExistingWindow(_ item: WindowItem, selectedElement: AXUIElement,
                                     request: WindowFocusRequest, onFronted: @escaping () -> Void,
                                     completion: @escaping (String?) -> Void) {
        if item.policy.focusMethod == .windowID {
            if item.isPrimaryWindow, !item.minimized, !item.application.isHidden, let id = item.windowID {
                windowCommandQueue.async { [self] in
                    guard request.isPending else { return }
                    let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
                    guard request.isPending else { return }
                    if let rows, !rows.contains(where: { ($0[kCGWindowIsOnscreen as String] as? Bool) == true }) {
                        resolveUnavailablePrimaryWindow(item, request: request, onFronted: onFronted, completion: completion)
                    } else {
                        DispatchQueue.main.async { [self] in
                            focusWindowByID(item, request: request, onFronted: onFronted, completion: completion)
                        }
                    }
                }
            } else {
                focusWindowByID(item, request: request, onFronted: onFronted, completion: completion)
            }
            return
        }
        request.mark("legacy_queued")
        focusQueue.async { [self] in
            guard !request.isCancelled else { return }
            request.mark("legacy_started")
            guard !item.application.isTerminated else {
                request.finish("application_exited")
                DispatchQueue.main.async { if !request.isCancelled { completion("目标应用已经退出，请重新选择窗口。") } }
                return
            }
            let source = AXUIElementCreateApplication(item.pid)
            AXUIElementSetMessagingTimeout(source, 0.2)
            AXUIElementSetMessagingTimeout(selectedElement, 0.2)
            let target: AXUIElement?
            if let id = item.windowID, AXRead.windowID(selectedElement) == id,
               AXRead.value(selectedElement, kAXRoleAttribute) != nil {
                target = selectedElement
                request.mark("cached_target_resolved")
            } else {
                let windows = AXRead.value(source, kAXWindowsAttribute) as? [AXUIElement] ?? []
                target = windows.first { candidate in
                    if let id = item.windowID { return AXRead.windowID(candidate) == id }
                    return CFEqual(candidate, selectedElement)
                }
                request.mark("enumerated_target_resolved")
            }
            guard let window = target else {
                request.finish("window_closed")
                DispatchQueue.main.async { if !request.isCancelled { completion("目标窗口已经关闭，请重新选择。") } }
                return
            }
            guard !request.isCancelled else { return }
            AXUIElementSetMessagingTimeout(window, 0.2)
            if AXRead.bool(window, kAXMinimizedAttribute) == true {
                let restored = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                guard restored == .success else {
                    request.finish("restore_failed")
                    DispatchQueue.main.async { if !request.isCancelled { completion("目标应用未接受窗口恢复请求。") } }
                    return
                }
            }
            request.mark("restore_checked")
            guard !request.isCancelled else { return }
            // The default policy uses the standard AX focus path.
            let main = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            request.mark("main_returned", result: main.rawValue)
            guard !request.isCancelled else { return }
            let focused = AXUIElementSetAttributeValue(source, kAXFocusedWindowAttribute as CFString, window)
            request.mark("focused_returned", result: focused.rawValue)
            guard request.beginActivation() else { return }
            let activation = WSActivateFrontWindowOnly(item.pid)
            request.mark("legacy_activation_returned", result: activation)
            DispatchQueue.main.async {
                guard !request.isCancelled else { return }
                request.mark("handoff_callback")
                onFronted()
            }
            guard !request.isCancelled else { return }
            let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            request.mark("raise_returned", result: raised.rawValue)
            scheduleFocusVerification(item, request: request, window: window, activation: activation,
                                      completion: completion)
        }
    }

    private func focusedTarget(_ item: WindowItem, window: AXUIElement?,
                               request: WindowFocusRequest) -> AXUIElement? {
        let source = AXUIElementCreateApplication(item.pid)
        AXUIElementSetMessagingTimeout(source, 0.12)
        var actual = AXRead.element(source, kAXFocusedWindowAttribute)
        // Some apps only expose AXFocused on a window. A different focused
        // window reported by the application always takes precedence.
        if actual == nil, let window, AXRead.bool(window, kAXFocusedAttribute) == true {
            actual = window
        }
        let actualID = actual.flatMap(AXRead.windowID)
        request.mark("focus_observed", windowID: actualID ?? 0)
        if let id = item.windowID { return actualID == id ? actual : nil }
        guard let actual, let window, CFEqual(actual, window) else { return nil }
        return actual
    }

    /// Both activation paths release the panel immediately. Only verification waits
    /// for the previous application and WindowServer to finish ordering windows.
    private func scheduleFocusVerification(_ item: WindowItem, request: WindowFocusRequest,
                                           window: AXUIElement? = nil, activation: OSStatus = noErr,
                                           pass: WindowFocusVerification = .initial,
                                           completion: ((String?) -> Void)? = nil) {
        verificationQueue.asyncAfter(deadline: .now() + pass.delay) { [self] in
            guard request.isPending else { return }
            if item.policy.focusMethod == .windowID, request.activationAge >= WindowFocusVerification.verificationDeadline {
                request.finish("verification_expired")
                return
            }
            request.mark("verification_started")
            let target = focusedTarget(item, window: window, request: request)
            guard request.isPending else { return }
            let order = target == nil ? nil : item.windowID.map { WindowOrder.current(pid: item.pid, id: $0) }
            if order == .covered { request.mark("target_covered") }
            if order == .missing { request.mark("target_not_visible") }
            let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == item.pid
            guard request.isPending else { return }
            let action = pass.action(isFrontmost: frontmost, focused: activation == noErr && target != nil,
                                     order: order, age: request.activationAge)
            switch action {
            case .retry:
                request.mark("verification_retry_queued")
                scheduleFocusVerification(item, request: request, window: window, activation: activation,
                                          pass: .retry, completion: completion)
                return
            case .raise:
                // Use the freshly observed, exact AX target only. Never replay a
                // key event or reactivate an app after the user has switched away.
                if let target, let id = item.windowID, AXRead.windowID(target) == id,
                   !item.application.isTerminated, request.activationAge < WindowFocusVerification.raiseDeadline,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == item.pid, request.isPending {
                    AXUIElementSetMessagingTimeout(target, 0.12)
                    let raised = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
                    request.mark("occlusion_raise_returned", result: raised.rawValue)
                }
                scheduleFocusVerification(item, request: request, window: window, activation: activation,
                                          pass: .afterRaise, completion: completion)
                return
            case .confirm:
                let usedAt = Date()
                publishFocusedWindow(item, at: usedAt)
                noteWindowUse(item, at: usedAt)
                request.finish("confirmed")
            case .unconfirmed:
                if !frontmost { request.finish("foreground_changed") }
                else if order == .covered { request.finish("target_still_covered") }
                else if order == .missing { request.finish("target_not_visible") }
                else { request.finish(item.policy.focusMethod == .windowID ? "fronted_key_unconfirmed" : "legacy_unconfirmed") }
            }
            if let completion {
                DispatchQueue.main.async { if !request.isCancelled { completion(nil) } }
            }
        }
    }
}
