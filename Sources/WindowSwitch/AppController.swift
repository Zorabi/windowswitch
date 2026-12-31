// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import ApplicationServices

final class AppController: NSObject {
    private let catalog = WindowCatalog()
    private let keyboard = KeyboardTap()
    private let switcher = SwitcherPanel()
    private var statusItem: NSStatusItem!
    private var preferences: PreferencesWindow?
    private var recordingSearchShortcut = false
    private var recorder: Any?
    private var timer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var refreshPolicy = RefreshPolicy()
    private var refreshPending = false
    private var session: UUID?
    private var sessionSourcePID: pid_t?
    private var loading = false
    private var searchPinned = false
    private var pendingCommitAt: TimeInterval?
    private var panelLatency: TimeInterval?
    private var pendingSteps = 0
    private var paused = UserDefaults.standard.bool(forKey: "switchingPaused")
    private var trusted = false
    private var sampledInitialFocus = false
    private var lastSwitchError: String?
    private var actionReceivedAt: TimeInterval?
    private var cachedItems: [WindowItem] = []
    private var snapshot: WindowSnapshot?
    private let snapshotQueue = DispatchQueue(label: "dongx.windowswitch.metadata", qos: .userInitiated)
    private var metadataInFlight = false
    private var displayRecency = WindowRecency()
    private var observedFocus: [pid_t: (key: String, date: Date)] = [:]
    private var scanInFlight = false
    private var activationRefresh: DispatchWorkItem?
    private var lastScan = Date.distantPast
    private var scanWaiters: [([WindowItem]) -> Void] = []
    private struct CloseWindowHandoff {
        let id = UUID()
        let source: NSRunningApplication
        let windowID: CGWindowID
        let previousPID: pid_t?
        let startedAt = ProcessInfo.processInfo.systemUptime
        var targetPID: pid_t?
        var checkedClosedWindow = false
    }
    private var closeWindowHandoff: CloseWindowHandoff?
    private var activationHistory = ApplicationActivationHistory()
    private let closeDiagnosticQueue = DispatchQueue(label: "dongx.windowswitch.close-diagnostics", qos: .utility)

    func start() {
        PreferencesWindow.applyAppearance()
        _ = SwitchStatistics.shared
        if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let image = NSImage(contentsOf: icon) {
            NSApp.applicationIconImage = image
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "窗序")
        catalog.onWindowListChanged = { [weak self] in self?.scheduleActivationRefresh() }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didWakeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in self?.scheduleActivationRefresh() })
        }
        catalog.onWindowFocused = { [weak self] item, date in
            self?.recordDisplayUse(item, at: date)
        }
        keyboard.onAction = { [weak self] action in
            let receivedAt = self?.keyboard.eventTime ?? ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async {
                guard let self else { return }
                self.actionReceivedAt = receivedAt
                defer { self.actionReceivedAt = nil }
                self.handle(action)
            }
        }
        keyboard.onCloseShortcut = { [weak self] in self?.prepareCloseWindowHandoff() }
        switcher.onWillActivate = { [weak self] in self?.preferences?.suspendIfInBackground() }
        switcher.onDidHide = { [weak self] in self?.preferences?.restoreAfterSwitcher() }
        switcher.onSelect = { [weak self] item in self?.focus(item) }
        switcher.onTabFocused = { [weak self] in self?.cancel(restoreFocus: false) }
        switcher.onCancel = { [weak self] in self?.cancel() }
        switcher.onSearch = { [weak self] in
            guard let self else { return }
            let wasPreview = !self.searchPinned && self.keyboard.commitOnRelease && !self.loading
            self.searchPinned = true
            self.pendingCommitAt = nil
            self.keyboard.pinSearch()
            if wasPreview, let id = self.session {
                self.refreshWindowSnapshot(force: true) { [weak self] items in
                    guard let self, self.session == id else { return }
                    self.switcher.updateItems(items)
                }
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.trusted else { return }
            if let handoff = self.closeWindowHandoff,
               let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
               pid != handoff.source.processIdentifier, pid != handoff.targetPID {
                self.cancelCloseWindowHandoff()
            }
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
               pid != NSRunningApplication.current.processIdentifier || self.preferences?.window?.isKeyWindow == true {
                self.activationHistory.record(pid: pid)
            }
            if let app = NSWorkspace.shared.frontmostApplication,
               app.processIdentifier != NSRunningApplication.current.processIdentifier {
                self.displayRecency.recordApplication(pid: app.processIdentifier, at: Date())
            }
            self.recordForegroundWindowUse()
            self.catalog.noteFocusedWindow()
            // Opening our own search panel already requested a fresh catalog.
            if self.session == nil || !NSApp.isActive { self.scheduleActivationRefresh() }
            if !self.switcher.panel.isVisible { self.preferences?.restoreAfterSwitcher() }
        }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            guard self.cachedItems.contains(where: { $0.pid == pid }) || self.observedFocus[pid] != nil else { return }
            self.cachedItems.removeAll { $0.pid == pid }
            self.observedFocus.removeValue(forKey: pid)
            if self.closeWindowHandoff?.source.processIdentifier == pid || self.closeWindowHandoff?.targetPID == pid {
                self.cancelCloseWindowHandoff()
            }
            // Even a held-key session must drop an exited application immediately.
            if self.switcher.panel.isVisible { self.switcher.updateItems(self.immediateWindowItems()) }
            self.refreshWindowSnapshot(force: true)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkPermission() }
        checkPermission()
        updateMenu()
        UserDefaults.standard.removeObject(forKey: "showSettingsOnLaunch")
        if !trusted { showPreferences() }
    }

    func stop() {
        activationRefresh?.cancel()
        cancelCloseWindowHandoff()
        catalog.cancelPendingFocus()
        keyboard.stop()
        timer?.invalidate()
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        if let terminationObserver { NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver) }
        if let recorder { NSEvent.removeMonitor(recorder) }
    }

    private func checkPermission() {
        trusted = AXIsProcessTrusted()
        var ready = false
        if trusted, recorder != nil {
            ready = true
        } else if trusted, !paused {
            if !sampledInitialFocus {
                catalog.noteFocusedWindow()
                sampledInitialFocus = true
            }
            ready = keyboard.start()
        } else {
            keyboard.stop()
            if !trusted { cancel() }
        }
        if trusted, session == nil, recorder == nil { refreshWindowSnapshot(force: refreshPending) }
        preferences?.update(trusted: trusted, enabled: !paused, ready: ready, shortcut: keyboard.shortcut.label, searchShortcut: keyboard.searchShortcut.label, commitOnRelease: keyboard.commitOnRelease)
    }

    private func handle(_ action: KeyboardTap.Action) {
        guard trusted, !paused, recorder == nil else { return }
        // Explicit switching takes priority over a pending automatic return.
        cancelCloseWindowHandoff()
        switch action {
        case .next(let reverse):
            if session != nil {
                if loading { pendingSteps += reverse ? -1 : 1 }
                else { switcher.step(reverse: reverse) }
                return
            }
            catalog.cancelPendingFocus()
            recordForegroundWindowUse()
            catalog.noteFocusedWindow()
            let id = UUID()
            sessionSourcePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            session = id
            keyboard.panelPresented = true
            searchPinned = false
            pendingCommitAt = nil
            pendingSteps = reverse ? -1 : 1
            let immediate = immediateWindowItems()
            loading = cachedItems.isEmpty
            let index = initialSelectionIndex(in: immediate, steps: pendingSteps)
            switcher.show(immediate, index: index, searching: false, shortcut: keyboard.shortcut.label,
                          commitOnRelease: keyboard.commitOnRelease, loading: loading)
            panelLatency = actionReceivedAt.map { ProcessInfo.processInfo.systemUptime - $0 }
            if !loading, keyboard.commitOnRelease {
                // Even a background query can wait on the same WindowServer
                // transaction as orderFront/orderOut. Skip it for quick switches.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.session == id, !self.searchPinned else { return }
                    self.refreshWindowMetadata()
                }
                return
            }
            refreshWindowSnapshot(force: true) { [weak self] items in
                guard let self, self.session == id else { return }
                if !self.loading {
                    // Keep the held-key session stable. Rebuilding its table can
                    // delay a queued modifier release; the next session uses the new cache.
                    if self.searchPinned || !self.keyboard.commitOnRelease {
                        self.switcher.updateItems(items)
                    }
                    return
                }
                self.loading = false
                guard !items.isEmpty else {
                    self.cancel()
                    return
                }
                let index = self.searchPinned ? 0 : self.initialSelectionIndex(in: items, steps: self.pendingSteps)
                if self.pendingCommitAt != nil { self.focus(items[index]) }
                else { self.switcher.show(items, index: index, searching: self.searchPinned, shortcut: self.keyboard.shortcut.label, commitOnRelease: self.keyboard.commitOnRelease) }
            }
        case .openSearch:
            searchWindows()
        case .search(let event):
            guard session != nil else { return }
            switcher.enterSearch(with: event)
        case .commit:
            guard session != nil else { return }
            if loading { pendingCommitAt = actionReceivedAt ?? ProcessInfo.processInfo.systemUptime }
            else if keyboard.commitOnRelease, !searchPinned, switcher.selected == nil { cancel() }
            else { switcher.commit() }
        case .cancel: cancel()
        }
    }

    private func cancel(restoreFocus: Bool = true, keepPanelForHandoff: Bool = false) {
        cancelCloseWindowHandoff()
        catalog.cancelPendingFocus()
        session = nil
        sessionSourcePID = nil
        panelLatency = nil
        scanWaiters.removeAll()
        keyboard.panelPresented = false
        loading = false
        pendingCommitAt = nil
        searchPinned = false
        keyboard.finish()
        if !keepPanelForHandoff { switcher.hide(restoreFocus: restoreFocus) }
    }

    private func cancelCloseWindowHandoff() {
        if closeWindowHandoff?.targetPID != nil { catalog.cancelPendingFocus() }
        closeWindowHandoff = nil
    }

    private func prepareCloseWindowHandoff() {
        guard trusted, !paused, recorder == nil, session == nil, !switcher.panel.isVisible,
              let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        if let bundleID = app.bundleIdentifier, ApplicationFilters.shared.mode(for: bundleID) == .hidden { return }
        cancelCloseWindowHandoff()
        displayRecency.recordApplication(pid: app.processIdentifier, at: Date())
        // The event tap must pass Cmd+W on without waiting for WindowServer.
        let pid = app.processIdentifier
        guard let windowID = cachedForegroundWindow(pid: pid)?.windowID ??
                snapshot?.visible.first(where: { $0.pid == pid && $0.blocksAutomaticReturn })?.id else { return }
        // The AX focused-window notification may be absent or arrive after the
        // window disappears. Preserve its use before forwarding the close key.
        if let item = cachedItems.first(where: { $0.pid == app.processIdentifier && $0.windowID == windowID }) {
            let usedAt = Date()
            recordDisplayUse(item, at: usedAt)
            catalog.noteWindowUse(item, at: usedAt)
        }
        let previousPID = activationHistory.currentPID == app.processIdentifier ? activationHistory.previousPID : nil
        let handoff = CloseWindowHandoff(source: app, windowID: windowID, previousPID: previousPID)
        closeWindowHandoff = handoff
        scheduleCloseCheck(handoff.id)
    }

    private func scheduleCloseCheck(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.returnFocusAfterClose(id)
        }
    }

    private func currentCloseHandoff(_ id: UUID) -> CloseWindowHandoff? {
        guard let handoff = closeWindowHandoff, handoff.id == id, handoff.targetPID == nil else { return nil }
        guard trusted, !paused, recorder == nil, session == nil, !switcher.panel.isVisible,
              ProcessInfo.processInfo.systemUptime - handoff.startedAt < 0.6,
              !handoff.source.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == handoff.source.processIdentifier else {
            cancelCloseWindowHandoff()
            return nil
        }
        return handoff
    }

    private func returnFocusAfterClose(_ id: UUID) {
        guard currentCloseHandoff(id) != nil else { return }
        // No window query while the original shortcut is still held. Only one
        // check is outstanding and a later switch invalidates its result.
        guard keyboard.canReturnAfterClose else { scheduleCloseCheck(id); return }
        snapshotQueue.async { [weak self] in
            let visible = ScreenWindow.read()
            DispatchQueue.main.async { [weak self] in
                guard let self, let handoff = self.currentCloseHandoff(id) else { return }
                guard self.keyboard.canReturnAfterClose, let visible else {
                    self.scheduleCloseCheck(id)
                    return
                }
                let pid = handoff.source.processIdentifier
                if !handoff.checkedClosedWindow, !visible.contains(where: { $0.id == handoff.windowID }) {
                    self.closeWindowHandoff?.checkedClosedWindow = true
                    let source = self.cachedItems.first { $0.pid == pid && $0.windowID == handoff.windowID }
                    self.refreshWindowMetadata(afterClosing: source)
                }
                guard let ids = AutomaticReturnPolicy.visibleTargets(afterClosing: pid, in: visible) else {
                    self.scheduleCloseCheck(id)
                    return
                }
                self.completeCloseHandoff(handoff, visibleIDs: ids)
            }
        }
    }

    private func completeCloseHandoff(_ handoff: CloseWindowHandoff, visibleIDs: Set<CGWindowID>) {
        let id = handoff.id
        let items = immediateWindowItems()
        let candidates = items.filter {
            $0.pid != handoff.source.processIdentifier && $0.canRepresentForegroundWindow &&
            !$0.minimized && !$0.application.isHidden &&
            $0.windowID.map(visibleIDs.contains) == true
        }
        guard let targetPID = AutomaticReturnPolicy.targetPID(previousPID: handoff.previousPID,
            eligiblePIDs: candidates.map(\.pid), excludedFallbackPID: NSRunningApplication.current.processIdentifier),
              let target = candidates.first(where: { $0.pid == targetPID && $0.key == observedFocus[targetPID]?.key }) ??
                candidates.first(where: { $0.pid == targetPID }) else {
            cancelCloseWindowHandoff()
            return
        }
        if target.isLocalSettings, let preferences {
            recordCloseHandoff(handoff, target: target, phase: "return_to_previous_application")
            closeWindowHandoff = nil
            let startedAt = ProcessInfo.processInfo.systemUptime
            preferences.present()
            DispatchQueue.main.async { [weak preferences] in
                let confirmed = preferences?.window?.isKeyWindow == true && NSApp.isActive
                SwitchStatistics.shared.record(origin: .automaticReturn, isReopen: false,
                    outcome: confirmed ? "confirmed" : "local_settings_unconfirmed",
                    milliseconds: (ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            }
            return
        }
        closeWindowHandoff?.targetPID = target.pid
        recordCloseHandoff(handoff, target: target, phase: "activation_requested")
        let finish = { [weak self] in
            guard self?.closeWindowHandoff?.id == id else { return }
            self?.recordCloseHandoff(handoff, target: target, phase: "completed")
            self?.closeWindowHandoff = nil
        }
        catalog.focus(target, origin: .automaticReturn) { _ in finish() }
    }

    private func recordCloseHandoff(_ handoff: CloseWindowHandoff, target: WindowItem, phase: String) {
        let snapshot: [String: Any] = [
            "recordedAt": ISO8601DateFormatter().string(from: Date()),
            "phase": phase, "uptime": ProcessInfo.processInfo.systemUptime,
            "startedAt": handoff.startedAt, "previousPID": handoff.previousPID ?? 0,
            "sourcePID": handoff.source.processIdentifier,
            "sourceBundleID": handoff.source.bundleIdentifier ?? "",
            "sourceWindowID": handoff.windowID, "targetPID": target.pid,
            "targetBundleID": target.application.bundleIdentifier ?? "",
            "targetWindowID": target.windowID ?? 0, "keyEvents": keyboard.closeShortcutEvents
        ]
        closeDiagnosticQueue.async {
            guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first?.appendingPathComponent("dongx.windowswitch") else { return }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: directory.appendingPathComponent("last-close-handoff.json"), options: .atomic)
            } catch { /* Diagnostics must not affect window focus. */ }
        }
    }

    private func localSettingsItems() -> [WindowItem] {
        let app = NSRunningApplication.current
        guard let preferences, preferences.hasOpenSettings, let window = preferences.window else {
            return [WindowItem(key: "local:settings", pid: app.processIdentifier, windowID: nil,
                application: app, element: nil, appName: "窗序", title: "窗序 · 设置",
                minimized: false, size: .zero, isLocalSettingsReopen: true)]
        }
        return [WindowItem(key: "local:settings", pid: app.processIdentifier,
            windowID: window.windowNumber > 0 ? CGWindowID(window.windowNumber) : nil,
            application: app, element: nil, appName: "窗序", title: "窗序 · 设置",
            minimized: window.isMiniaturized, size: window.frame.size)]
    }

    private func focus(_ item: WindowItem) {
        guard ApplicationFilters.shared.allows(item) else { cancel(); return }
        let requestedAt = pendingCommitAt ?? actionReceivedAt ?? ProcessInfo.processInfo.systemUptime
        let latency = panelLatency
        cancel(restoreFocus: false, keepPanelForHandoff: !item.isLocalSettings)
        if item.isLocalSettings {
            preferences?.window?.deminiaturize(nil)
            showPreferences()
            return
        }
        let releasePanel = switcher.beginFocusHandoff { [weak self] reason in
            self?.catalog.notePanelRelease(reason)
        }
        catalog.focus(item, requestedAt: requestedAt, panelLatency: latency, onFronted: releasePanel) { [weak self] error in
            releasePanel()
            guard let self, self.session == nil else { return }
            if let error { self.showResult(error) }
            else {
                self.lastSwitchError = nil
                self.statusItem.button?.toolTip = "窗序"
                self.preferences?.showFeedback("")
                self.updateMenu()
            }
            if !self.switcher.panel.isVisible { self.preferences?.restoreAfterSwitcher() }
        }
    }

    private func showResult(_ message: String) {
        // A failed or unconfirmed focus must not activate our own settings window.
        lastSwitchError = message
        statusItem.button?.toolTip = "窗序：" + message
        preferences?.showFeedback(message)
        updateMenu()
    }

    @objc func searchWindows() {
        guard trusted else { showPreferences(); return }
        if session != nil {
            switcher.focusSearch(selectAll: true)
            return
        }
        cancel()
        keyboard.pinSearch()
        let id = UUID()
        sessionSourcePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        session = id
        keyboard.panelPresented = true
        pendingCommitAt = nil
        searchPinned = true
        recordForegroundWindowUse()
        catalog.noteFocusedWindow()
        let immediate = immediateWindowItems()
        loading = cachedItems.isEmpty
        switcher.show(immediate, index: 0, searching: true, shortcut: keyboard.shortcut.label,
                      commitOnRelease: keyboard.commitOnRelease, loading: loading)
        panelLatency = actionReceivedAt.map { ProcessInfo.processInfo.systemUptime - $0 }
        refreshWindowSnapshot(force: true) { [weak self] items in
            guard let self, self.session == id else { return }
            if self.loading {
                self.loading = false
                self.switcher.show(items, index: 0, searching: true, shortcut: self.keyboard.shortcut.label, commitOnRelease: self.keyboard.commitOnRelease)
            } else { self.switcher.updateItems(items) }
        }
    }

    private func scheduleActivationRefresh() {
        activationRefresh?.cancel()
        guard trusted else { return }
        let refresh = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.scanInFlight || (self.session != nil && !self.searchPinned) {
                self.refreshPending = true
                return
            }
            if let active = self.session {
                self.refreshWindowSnapshot(force: true) { [weak self] items in
                    guard let self, self.session == active, self.searchPinned, !self.loading else { return }
                    self.switcher.updateItems(items)
                }
            } else { self.refreshWindowSnapshot(force: true) }
        }
        activationRefresh = refresh
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: refresh)
    }

    private func refreshWindowMetadata(afterClosing source: WindowItem? = nil) {
        let requestedSession = session
        if source == nil {
            guard !metadataInFlight else { return }
            metadataInFlight = true
        }
        snapshotQueue.async { [weak self] in
            let snapshot = WindowSnapshot.read(afterClosing: source)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if source == nil { self.metadataInFlight = false }
                guard let snapshot, self.acceptSnapshot(snapshot) else { return }
                let items = snapshot.reconcile(self.cachedItems)
                guard !items.elementsEqual(self.cachedItems, by: { $0.key == $1.key }) else { return }
                self.cachedItems = items
                if let requestedSession, self.session == requestedSession, !self.loading {
                    self.switcher.updateItems(self.immediateWindowItems())
                }
            }
        }
    }

    // A slow AX scan can finish after a more recent close or switch.
    private func acceptSnapshot(_ fresh: WindowSnapshot) -> Bool {
        if let snapshot, snapshot.sampledAt > fresh.sampledAt { return false }
        snapshot = fresh
        return true
    }

    /// Main-thread cache delivery. Only one expensive AX scan may be outstanding.
    private func refreshWindowSnapshot(force: Bool = false, completion: (([WindowItem]) -> Void)? = nil) {
        guard trusted else { return }
        if let completion { scanWaiters.append(completion) }
        guard !scanInFlight else { return }
        guard force || Date().timeIntervalSince(lastScan) >= refreshPolicy.interval else { return }
        refreshPending = false
        scanInFlight = true
        catalog.load(additionalItems: localSettingsItems()) { [weak self] items, snapshot, reliable in
            guard let self else { return }
            let livePIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
            var items = items.filter { livePIDs.contains($0.pid) && !$0.application.isTerminated }
            if NSScreen.screens.count > 1, let snapshot {
                let screens = NSScreen.screens.compactMap { screen -> (String, CGRect)? in
                    guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                    return (screen.localizedName, CGDisplayBounds(id.uint32Value))
                }
                let visible = Dictionary(snapshot.visible.map { ($0.id, $0) }, uniquingKeysWith: { front, _ in front })
                for index in items.indices {
                    guard let id = items[index].windowID, let window = visible[id], window.pid == items[index].pid else { continue }
                    items[index].screenName = ScreenWindow.screenName(for: window.bounds, screens: screens)
                }
            }
            let stable = self.cachedItems.elementsEqual(items) {
                $0.key == $1.key && $0.title == $1.title && $0.minimized == $1.minimized &&
                    $0.size == $1.size && $0.screenName == $1.screenName
            }
            self.refreshPolicy.didScan(unchanged: stable, reliable: reliable)
            if let snapshot, !self.acceptSnapshot(snapshot), let newer = self.snapshot {
                self.cachedItems = newer.reconcile(items)
            } else {
                self.cachedItems = items
            }
            self.displayRecency.retain(windowKeys: Set(self.cachedItems.map(\.key)), pids: livePIDs)
            self.observedFocus = self.observedFocus.filter { livePIDs.contains($0.key) }
            self.lastScan = Date()
            self.scanInFlight = false
            if self.refreshPending { self.scheduleActivationRefresh() }
            let waiters = self.scanWaiters
            self.scanWaiters.removeAll()
            if !waiters.isEmpty {
                let visible = self.immediateWindowItems()
                waiters.forEach { $0(visible) }
            }
        }
    }

    /// The keyboard path only reads cached items and the current MRU history.
    private func immediateWindowItems() -> [WindowItem] {
        guard !cachedItems.isEmpty else { return [] }
        let settings = localSettingsItems().first
        var items = cachedItems.compactMap { item -> WindowItem? in
            if item.isLocalSettings { return settings }
            return item.application.isTerminated ? nil : item
        }
        if let settings, !items.contains(where: \.isLocalSettings) { items.append(settings) }
        let counts = Dictionary(grouping: items.filter { !$0.isApplicationEntry }, by: \.pid).mapValues(\.count)
        items = items.map { item in
            let date = displayRecency.date(key: item.key, pid: item.pid, isApplication: item.isApplicationEntry,
                prefersPrimary: item.isPrimaryWindow, observedAt: item.lastUsedAt,
                isOnlyWindow: !item.isApplicationEntry && counts[item.pid] == 1)
            return (item, date)
        }.sorted { $0.1 > $1.1 }.map(\.0)
        if let foregroundPID = sessionSourcePID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier {
            let frontID = snapshot?.frontWindow(pid: foregroundPID, among: items)?.windowID
            let observedIndex = observedFocus[foregroundPID].flatMap { focus in
                items.firstIndex {
                    $0.pid == foregroundPID && $0.key == focus.key &&
                    $0.canRepresentForegroundWindow
                }
            }
            // An application can remain the foreground process briefly after Cmd+W.
            // Reopen actions keep their MRU rank instead of being fronted.
            let index = observedIndex ?? items.firstIndex(where: {
                $0.pid == foregroundPID && $0.canRepresentForegroundWindow &&
                (frontID == nil || $0.windowID == frontID)
            })
            if let index { items.insert(items.remove(at: index), at: 0) }
        }
        return ApplicationFilters.shared.visibleItems(items)
    }

    private func recordDisplayUse(_ item: WindowItem, at date: Date) {
        guard !item.application.isTerminated else { return }
        displayRecency.recordWindow(key: item.key, pid: item.pid, isPrimary: item.isPrimaryWindow, at: date)
        if date >= (observedFocus[item.pid]?.date ?? .distantPast) {
            observedFocus[item.pid] = (item.key, date)
        }
        // Delivery reconciles and sorts the cache when needed. Focus notifications
        // only update history, so window scanning cannot delay the panel handoff.
    }

    private func cachedForegroundWindow(pid: pid_t) -> WindowItem? {
        if let observed = observedFocus[pid],
           let item = cachedItems.first(where: { $0.pid == pid && $0.key == observed.key &&
               $0.canRepresentForegroundWindow && !$0.minimized }) { return item }
        return snapshot?.frontWindow(pid: pid, among: cachedItems)
    }

    private func recordForegroundWindowUse() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              let item = cachedForegroundWindow(pid: app.processIdentifier),
              catalog.shouldRecordWindowUse(item) else { return }
        recordDisplayUse(item, at: Date())
    }

    private func initialSelectionIndex(in items: [WindowItem], steps: Int) -> Int {
        guard !items.isEmpty else { return 0 }
        // If the current application was filtered out, the most recent eligible
        // window is already the first alternative; do not skip it.
        let hasCurrentWindow = items.first?.pid == sessionSourcePID && items.first?.canRepresentForegroundWindow == true
        let offset = hasCurrentWindow || steps <= 0 ? steps : steps - 1
        return ((offset % items.count) + items.count) % items.count
    }

    @objc private func togglePause() {
        setEnabled(paused)
    }

    private func setEnabled(_ enabled: Bool) {
        paused = !enabled
        UserDefaults.standard.set(paused, forKey: "switchingPaused")
        cancel()
        checkPermission()
        updateMenu()
    }

    private func updateMenu() {
        let menu = NSMenu()
        let heading = NSMenuItem(title: "窗序 · \(keyboard.shortcut.label)", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        if let lastSwitchError {
            let error = NSMenuItem(title: "上次切换：" + lastSwitchError, action: nil, keyEquivalent: "")
            error.isEnabled = false
            menu.addItem(error)
            menu.addItem(.separator())
        }
        for (title, action) in [("搜索窗口…", #selector(searchWindows)), ("设置…", #selector(showPreferences)), (paused ? "恢复快捷键" : "暂停快捷键", #selector(togglePause))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出窗序", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
    }

    @objc func showPreferences() {
        catalog.cancelPendingFocus()
        if session != nil || switcher.panel.isVisible { cancel(restoreFocus: false) }
        if preferences == nil {
            let settings = PreferencesWindow()
            settings.onFiltersChanged = { [weak self] in
                guard let self else { return }
                self.switcher.updateItems(self.immediateWindowItems())
            }
            settings.onClearShortcut = { [weak self] in self?.clearShortcut(search: false) }
            settings.onClearSearchShortcut = { [weak self] in self?.clearShortcut(search: true) }
            settings.onFocused = { [weak self] in
                guard let self else { return }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == NSRunningApplication.current.processIdentifier {
                    self.activationHistory.record(pid: NSRunningApplication.current.processIdentifier)
                }
                self.catalog.noteLocalWindowUse(key: "local:settings", pid: NSRunningApplication.current.processIdentifier)
                if let item = self.localSettingsItems().first { self.recordDisplayUse(item, at: Date()) }
            }
            settings.onRecord = { [weak self] in self?.recordShortcut() }
            settings.onRecordSearch = { [weak self] in self?.recordShortcut(search: true) }
            settings.onResetSearchShortcut = { [weak self] in
                guard let self else { return }
                self.finishRecording()
                guard !self.sameShortcut(self.keyboard.shortcut, .searchStandard) else {
                    self.preferences?.showFeedback("默认搜索快捷键已被切换快捷键使用，请先调整切换快捷键。")
                    return
                }
                self.keyboard.searchShortcut = .searchStandard
                self.keyboard.searchShortcut.save(prefix: "search")
                self.checkPermission()
                self.updateMenu()
            }
            settings.onResetShortcut = { [weak self] in
                guard let self else { return }
                self.finishRecording()
                guard !self.sameShortcut(self.keyboard.searchShortcut, .standard) else {
                    self.preferences?.showFeedback("默认切换快捷键已被搜索快捷键使用，请先调整搜索快捷键。")
                    return
                }
                self.keyboard.shortcut = .standard
                self.keyboard.shortcut.save()
                self.checkPermission()
                self.updateMenu()
            }
            settings.onCommitModeChange = { [weak self] value in
                self?.keyboard.commitOnRelease = value
                UserDefaults.standard.set(value, forKey: "commitOnRelease")
                self?.checkPermission()
            }
            settings.onPermission = { [weak self] in self?.requestPermission() }
            settings.onSearch = { [weak self] in self?.searchWindows() }
            settings.onEnabledChange = { [weak self] in self?.setEnabled($0) }
            settings.onEndRecording = { [weak self] in self?.finishRecording() }
            preferences = settings
        }
        checkPermission()
        preferences?.present()
    }

    @objc func closeCurrentWindow() {
        guard NSApp.isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == NSRunningApplication.current.processIdentifier,
              let keyWindow = NSApp.keyWindow else { return }
        if keyWindow === switcher.panel, session != nil {
            cancel()
        } else if let settings = preferences?.window {
            if let sheet = settings.attachedSheet, keyWindow === sheet {
                settings.endSheet(sheet, returnCode: .cancel)
            } else if keyWindow === settings, settings.attachedSheet == nil {
                settings.performClose(nil)
            }
        }
    }

    @objc func showSettingsSection(_ sender: NSMenuItem) {
        showPreferences()
        preferences?.showSection(sender.tag)
    }

    @objc func showAbout() {
        showPreferences()
        preferences?.showAbout()
    }

    @objc private func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func recordShortcut(search: Bool = false) {
        guard recorder == nil else { return }
        recordingSearchShortcut = search
        cancel()
        preferences?.setRecording(true, search: search)
        // Keep an active tap while recording, so reserved system combinations
        // such as Command-Tab can be recorded instead of reaching the Dock.
        _ = keyboard.start()
        keyboard.onRecord = { [weak self] code, flags, name in
            DispatchQueue.main.async { self?.acceptShortcut(code: code, flags: flags, name: name) }
        }
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard event.window === self.preferences?.window else { return event }
            let native = event.modifierFlags.intersection([.command, .option, .control, .shift])
            var flags: CGEventFlags = []
            if native.contains(.command) { flags.insert(.maskCommand) }
            if native.contains(.option) { flags.insert(.maskAlternate) }
            if native.contains(.control) { flags.insert(.maskControl) }
            if native.contains(.shift) { flags.insert(.maskShift) }
            self.acceptShortcut(code: Int64(event.keyCode), flags: flags, name: event.charactersIgnoringModifiers)
            return nil
        }
    }

    private func acceptShortcut(code: Int64, flags: CGEventFlags, name: String?) {
        guard recorder != nil else { return }
        if code == 53 { finishRecording(); return }
        let flags = flags.intersection(SwitchShortcut.relevant)
        guard !flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty else {
            preferences?.setRecording(true, search: recordingSearchShortcut, hint: "请同时按住 Option、Command 或 Control。")
            return
        }
        let names: [Int64: String] = [48: "Tab", 49: "Space", 36: "Return", 50: "`", 123: "←", 124: "→", 125: "↓", 126: "↑"]
        let shortcut = SwitchShortcut(keyCode: code, modifiers: flags, keyName: names[code] ?? name?.uppercased() ?? "Key \(code)")
        let other = recordingSearchShortcut ? keyboard.shortcut : keyboard.searchShortcut
        guard !sameShortcut(shortcut, other) else {
            preferences?.setRecording(true, search: recordingSearchShortcut, hint: "切换与搜索需要使用不同的快捷键。")
            return
        }
        if recordingSearchShortcut {
            keyboard.searchShortcut = shortcut
            shortcut.save(prefix: "search")
        } else {
            keyboard.shortcut = shortcut
            shortcut.save()
        }
        finishRecording()
    }

    private func clearShortcut(search: Bool) {
        finishRecording()
        cancel()
        if search {
            keyboard.searchShortcut = .unassigned
            keyboard.searchShortcut.save(prefix: "search")
        } else {
            keyboard.shortcut = .unassigned
            keyboard.shortcut.save()
        }
        checkPermission()
        updateMenu()
    }

    private func sameShortcut(_ a: SwitchShortcut, _ b: SwitchShortcut) -> Bool {
        // Shift is reserved for reverse switching, so that variant also conflicts.
        a.isAssigned && b.isAssigned && a.keyCode == b.keyCode && a.modifiers.subtracting(.maskShift) == b.modifiers.subtracting(.maskShift)
    }

    private func finishRecording() {
        guard recorder != nil || keyboard.onRecord != nil else { return }
        if let recorder { NSEvent.removeMonitor(recorder) }
        recorder = nil
        keyboard.onRecord = nil
        preferences?.setRecording(false, search: recordingSearchShortcut)
        checkPermission()
        updateMenu()
    }

}
