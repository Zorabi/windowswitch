// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit
import WindowFocus

private final class SwitchPanel: NSPanel {
    var onClose: (() -> Void)?
    override func performClose(_ sender: Any?) { onClose?() }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class WindowTable: NSTableView {
    var onMouseSelection: (() -> Void)?
    private(set) var glassSelection: GlassSelection?
    private weak var pointerRow: WindowRow?
    private weak var enlargedIcon: PanelIcon?
    private var keyboardPointerLocation: NSPoint?
    var magnifies = false

    func hover(_ row: WindowRow, event: NSEvent) {
        guard row !== pointerRow else { return }
        // The list can scroll under a stationary pointer during a keyboard switch.
        if event.type == .mouseEntered, let location = keyboardPointerLocation,
           location == event.locationInWindow { return }
        keyboardPointerLocation = nil
        pointerRow?.hovered = false
        pointerRow = row
        row.hovered = true
        updateIcon(animated: true)
    }

    func leave(_ row: WindowRow, animated: Bool = true) {
        guard pointerRow === row else { return }
        pointerRow = nil
        row.hovered = false
        updateIcon(animated: animated)
    }

    func followSelection(animated: Bool) {
        keyboardPointerLocation = window?.mouseLocationOutsideOfEventStream
        pointerRow?.hovered = false
        pointerRow = nil
        updateIcon(animated: animated)
    }

    func updateIcon(animated: Bool) {
        var target: PanelIcon?
        if magnifies {
            target = pointerRow?.icon
            if target == nil, selectedRow >= 0, selectedRow < numberOfRows {
                target = (view(atColumn: 0, row: selectedRow, makeIfNecessary: false) as? WindowCell)?.icon
            }
        }
        if enlargedIcon !== target {
            enlargedIcon?.magnify(false, animated: animated)
            enlargedIcon = target
        }
        target?.magnify(true, animated: animated)
    }

    func useGlass(_ enabled: Bool) {
        let previous = glassSelection
        if enabled {
            if glassSelection == nil { glassSelection = GlassSelection() }
            glassSelection?.setInteractionEnabled(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        } else {
            glassSelection?.detach()
            glassSelection = nil
        }
        if previous !== glassSelection {
            enumerateAvailableRowViews { view, _ in view.needsDisplay = true }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = frame.width != newSize.width
        super.setFrameSize(newSize)
        if resized { glassSelection?.update(in: self, animated: false) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let hit = row(at: convert(event.locationInWindow, from: nil))
        super.mouseDown(with: event)
        if hit >= 0, hit == selectedRow { onMouseSelection?() }
    }
}

private final class WindowRow: NSTableRowView {
    weak var table: WindowTable?
    private var tracking: NSTrackingArea?
    var hovered = false { didSet { needsDisplay = true } }
    var icon: PanelIcon? { (view(atColumn: 0) as? WindowCell)?.icon }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { table?.hover(self, event: event) }
    override func mouseMoved(with event: NSEvent) { table?.hover(self, event: event) }
    override func mouseExited(with event: NSEvent) { table?.leave(self) }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { table?.leave(self, animated: false) }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if hovered, !isSelected {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 2), xRadius: 10, yRadius: 10).fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard table?.glassSelection == nil else { return }
        ProductStyle.accent.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 2), xRadius: 10, yRadius: 10).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

private final class GroupCell: NSTableCellView {
    private let arrow = ProductStyle.symbol("chevron.down", size: 11, color: .secondaryLabelColor)
    private let name = ProductStyle.label("", size: 12, weight: .semibold, color: .secondaryLabelColor)
    private let count = ProductStyle.label("", size: 11, weight: .medium, color: .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.maximumNumberOfLines = 1
        name.lineBreakMode = .byTruncatingTail
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = ProductStyle.stack([arrow, name, count], vertical: false, spacing: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            arrow.widthAnchor.constraint(equalToConstant: 14),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(name: String, count: Int, collapsed: Bool) {
        arrow.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)
        self.name.stringValue = name
        self.count.stringValue = "\(count)"
        setAccessibilityLabel("\(name)，\(count) 项，" + (collapsed ? "已收起" : "已展开"))
    }
}

private final class WindowCell: NSTableCellView {
    let icon = PanelIcon()
    let title = ProductStyle.label("", size: 14, weight: .medium)
    let detail = ProductStyle.label("", size: 12, color: .secondaryLabelColor)
    let badge = ProductStyle.label("", size: 10, weight: .medium, color: .secondaryLabelColor)
    override init(frame: NSRect) {
        super.init(frame: frame)
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        detail.lineBreakMode = .byTruncatingTail
        detail.maximumNumberOfLines = 1
        badge.alignment = .right
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        textField = title
        imageView = icon.image
        for view in [icon, title, detail, badge] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: PanelIcon.side), icon.heightAnchor.constraint(equalToConstant: PanelIcon.side),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            title.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -12),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -12),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class SwitcherPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate {
    var onSelect: ((WindowItem) -> Void)?
    var onTabFocused: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSearch: (() -> Void)?
    var onWillActivate: (() -> Void)?
    var onDidHide: (() -> Void)?
    let panel: NSPanel
    private let heading = NSTextField(labelWithString: "切换窗口")
    private let searchSurface = SurfaceView()
    private let search = SearchField()
    private let clearSearch = ProductButton("", kind: .quiet)
    private let table = WindowTable()
    private let count = ProductStyle.label("", size: 12, color: .secondaryLabelColor)
    private let footer = ProductStyle.label("", size: 11, color: .secondaryLabelColor)
    private let empty = ProductStyle.label("", size: 14, weight: .medium, color: .secondaryLabelColor)
    private let emptyDetail = ProductStyle.label("", size: 12, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    private var emptyStack: NSStackView!
    private var all: [WindowItem] = []
    private let background = PanelBackground()
    private let section = ProductStyle.label("按最近使用排序", size: 11, weight: .medium, color: .secondaryLabelColor)
    private let groupButton = ProductButton("按应用分组", kind: .quiet)
    private let tabButton = ProductButton("浏览器标签", kind: .quiet)
    private let browser: BrowserTabProviding
    private var list = SwitcherList(entries: [], query: "", index: WindowSearch(), grouped: false, collapsed: [])
    private var windows: [SwitcherEntry] = []
    private var tabs: [SwitcherEntry] = []
    private var windowIndex = WindowSearch()
    private var tabIndex = WindowSearch()
    private let indexing = DispatchQueue(label: "dongx.windowswitch.search", qos: .userInitiated)
    private var pendingIndex: UUID?
    private var pinned = false
    private var showTabs = false
    private var tabLoadID: UUID?
    private var tabsLoading: Bool { tabLoadID != nil }
    private var updatingResults = false
    private var animatedHeight: CGFloat?
    private var tabMessage: String?
    private var savedWindowKey: String?
    private var savedWindowGroups = Set<String>()
    private var collapsed = Set<String>()
    private var grouped = UserDefaults.standard.bool(forKey: "groupSearchResults")
    private var selectedRow: SwitcherRow? {
        list.rows.indices.contains(table.selectedRow) ? list.rows[table.selectedRow] : nil
    }
    private var localMonitor: Any?
    private var outsideClickMonitor: Any?
    private var loading = false
    private var closing = false
    private var presentationID = UUID()
    private var previousApplication: NSRunningApplication?
    var selected: WindowItem? {
        if case .entry(let entry) = selectedRow, case .window(let item) = entry.target { return item }
        return nil
    }

    init(browser: BrowserTabProviding = BrowserTabService()) {
        self.browser = browser
        panel = SwitchPanel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 548), styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = "窗序 · 窗口切换"
        panel.level = .floating
        panel.animationBehavior = .none
        panel.isOpaque = true
        panel.backgroundColor = .windowBackgroundColor
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(type)?.isHidden = true
        }
        (panel as? SwitchPanel)?.onClose = { [weak self] in self?.onCancel?() }
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.contentView = background
        let material = background.surface
        background.apply(PanelAppearance(), to: panel)
        let brand = ProductStyle.symbol("rectangle.on.rectangle", size: 16)
        brand.widthAnchor.constraint(equalToConstant: 20).isActive = true
        brand.heightAnchor.constraint(equalToConstant: 20).isActive = true
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        let header = ProductStyle.stack([brand, heading], vertical: false, spacing: 8)
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.alignment = .right
        count.maximumNumberOfLines = 1
        count.lineBreakMode = .byTruncatingTail
        search.placeholderAttributedString = NSAttributedString(string: "搜索窗口或应用", attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.secondaryLabelColor
        ])
        search.setAccessibilityLabel("搜索窗口或应用")
        search.focusRingType = .none
        search.onMouseFocus = { [weak self] in
            guard let self else { return }
            if !self.panel.isKeyWindow || !NSApp.isActive { self.focusSearch() }
            else { self.pinSearch() }
        }
        search.isBezeled = false
        search.drawsBackground = false
        search.font = .systemFont(ofSize: 15)
        search.controlSize = .regular
        search.isBordered = false
        search.isEditable = true
        search.isSelectable = true
        search.usesSingleLineMode = true
        search.lineBreakMode = .byTruncatingTail
        (search.cell as? NSTextFieldCell)?.isScrollable = true
        search.delegate = self
        searchSurface.radius = 10
        searchSurface.fill = NSColor.labelColor.withAlphaComponent(0.055)
        let magnifier = ProductStyle.symbol("magnifyingglass", size: 17, color: .secondaryLabelColor)
        clearSearch.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)
        clearSearch.contentTintColor = .secondaryLabelColor
        clearSearch.setAccessibilityLabel("清空搜索")
        clearSearch.onPress = { [weak self] in
            guard let self else { return }
            self.search.stringValue = ""
            self.focusSearch()
            self.queryChanged()
        }
        for view in [magnifier, search, clearSearch] {
            view.translatesAutoresizingMaskIntoConstraints = false
            searchSurface.addSubview(view)
        }
        NSLayoutConstraint.activate([
            magnifier.leadingAnchor.constraint(equalTo: searchSurface.leadingAnchor, constant: 15),
            magnifier.centerYAnchor.constraint(equalTo: searchSurface.centerYAnchor),
            magnifier.widthAnchor.constraint(equalToConstant: 18),
            magnifier.heightAnchor.constraint(equalToConstant: 18),
            search.leadingAnchor.constraint(equalTo: magnifier.trailingAnchor, constant: 11),
            search.trailingAnchor.constraint(equalTo: clearSearch.leadingAnchor, constant: -8),
            search.topAnchor.constraint(equalTo: searchSurface.topAnchor),
            search.bottomAnchor.constraint(equalTo: searchSurface.bottomAnchor),
            clearSearch.trailingAnchor.constraint(equalTo: searchSurface.trailingAnchor, constant: -10),
            clearSearch.centerYAnchor.constraint(equalTo: searchSurface.centerYAnchor),
            clearSearch.widthAnchor.constraint(equalToConstant: 26),
            clearSearch.heightAnchor.constraint(equalToConstant: 26)
        ])
        for button in [groupButton, tabButton] {
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            button.isHidden = true
        }
        groupButton.toolTip = "切换应用分组 (⌘G)"
        groupButton.onPress = { [weak self] in self?.toggleGrouping() }
        tabButton.toolTip = "切换窗口与浏览器标签页 (⌘T)"
        tabButton.onPress = { [weak self] in self?.toggleTabs() }
        let actions = ProductStyle.stack([tabButton, groupButton], vertical: false, spacing: 6)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("window")))
        table.headerView = nil
        table.rowHeight = 64
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.focusRingType = .none
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.onMouseSelection = { [weak self] in self?.commit() }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel("可切换的窗口，按最近使用排序")
        scroll.documentView = table
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        empty.alignment = .center
        emptyDetail.alignment = .center
        emptyStack = ProductStyle.stack([spinner, empty, emptyDetail], spacing: 10)
        emptyStack.alignment = .centerX
        let separator = NSBox()
        separator.boxType = .separator
        for view in [header, count, actions, searchSurface, section, scroll, separator, footer, emptyStack!] {
            view.translatesAutoresizingMaskIntoConstraints = false
            material.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 26),
            header.topAnchor.constraint(equalTo: material.topAnchor, constant: 20),
            count.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -26),
            header.heightAnchor.constraint(equalToConstant: 28),
            header.trailingAnchor.constraint(lessThanOrEqualTo: count.leadingAnchor, constant: -24),
            count.widthAnchor.constraint(greaterThanOrEqualToConstant: 60),
            actions.trailingAnchor.constraint(equalTo: count.leadingAnchor, constant: -12),
            actions.leadingAnchor.constraint(greaterThanOrEqualTo: header.trailingAnchor, constant: 12),
            actions.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            count.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            searchSurface.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 24),
            searchSurface.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -24),
            searchSurface.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            searchSurface.heightAnchor.constraint(equalToConstant: 46),
            section.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            section.topAnchor.constraint(equalTo: searchSurface.bottomAnchor, constant: 16),
            scroll.topAnchor.constraint(equalTo: section.bottomAnchor, constant: 7),
            scroll.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: separator.topAnchor, constant: -10),
            separator.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 24),
            separator.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -24),
            separator.bottomAnchor.constraint(equalTo: material.bottomAnchor, constant: -46),
            footer.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: count.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: material.bottomAnchor, constant: -17),
            emptyStack.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyStack.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -40)
        ])
    }

    func show(_ items: [WindowItem], index: Int, searching: Bool, shortcut: String, commitOnRelease: Bool = false, loading: Bool = false) {
        let wasVisible = panel.isVisible && !closing
        presentationID = UUID()
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        self.loading = loading
        if !wasVisible {
            let front = NSWorkspace.shared.frontmostApplication
            previousApplication = front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front
            let appearance = PanelAppearance()
            table.magnifies = appearance.magnify && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            background.apply(appearance, to: panel)
            table.useGlass(background.usesGlass)
            pinned = searching
            savedWindowKey = nil
            savedWindowGroups.removeAll()
            collapsed.removeAll()
            search.stringValue = ""
        } else if searching { pinned = true }
        updateControls()
        all = items
        windows = SwitcherEntry.windows(items)
        applyFilter(index: index)
        if pinned { prepareWindowIndex() }
        footer.stringValue = pinned
            ? "直接键入搜索    Tab / ↑ ↓ 选择    ↩ 切换    Esc 取消"
            : (commitOnRelease
                ? "\(shortcut) 选择 · 松开切换    F / 空格 固定搜索    Esc 取消"
                : "按住修饰键时 F / 空格 固定搜索    Tab / ↑ ↓ 选择    ↩ 切换    Esc 取消")
        if !wasVisible, let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.midY - panel.frame.height / 2 + 25))
        }
        closing = false
        if searching || !commitOnRelease {
            activateSearchPanel()
        } else {
            // The event tap already handles navigation and modifier release.
            // A preview needs neither key-window ownership nor a field editor.
            panel.initialFirstResponder = table
            // AppKit can retain the previous editor across orderOut. End it
            // so the first click reaches the search field and pins the panel.
            if search.currentEditor() != nil { panel.makeFirstResponder(table); updateCaret() }
            panel.orderFrontRegardless()
            if outsideClickMonitor == nil {
                outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                    matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
                ) { [weak self] _ in
                    guard let self, self.outsideClickMonitor != nil, !self.closing else { return }
                    self.onCancel?()
                }
            }
        }
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self else { return event }
                if event.type != .keyDown {
                    if self.outsideClickMonitor != nil, event.window !== self.panel { self.onCancel?() }
                    return event
                }
                guard event.window === self.panel else { return event }
                if event.keyCode == 3, event.modifierFlags.contains(.command),
                   event.modifierFlags.intersection([.control, .shift]).isEmpty {
                    self.focusSearch(selectAll: true)
                    return nil
                }
                if (self.search.currentEditor() as? NSTextView)?.hasMarkedText() == true { return event }
                if self.pinned, event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command {
                    switch event.keyCode {
                    case 5: self.toggleGrouping(); return nil
                    case 17 where !self.tabButton.isHidden: self.toggleTabs(); return nil
                    case 15 where self.showTabs: self.loadTabs(); return nil
                    case 33 where self.grouped, 30 where self.grouped:
                        if let row = self.selectedRow { self.setCollapsed(event.keyCode == 33, group: row.group) }
                        return nil
                    default: break
                    }
                }
                switch event.keyCode {
                case 53: self.onCancel?(); return nil
                case 36: self.commit(); return nil
                case 48:
                    if event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                        self.step(reverse: event.modifierFlags.contains(.shift)); return nil
                    }
                    return event
                case 125: self.step(reverse: false); return nil
                case 126: self.step(reverse: true); return nil
                default: return event
                }
            }
        }
    }

    func updateItems(_ items: [WindowItem]) {
        guard panel.isVisible, !closing else { return }
        var selectedKey = showTabs ? savedWindowKey : selectedRow?.key
        let refreshed = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var usedKeys = Set<String>()
        // Refresh metadata and remove closed entries without changing this
        // session's navigation order. A closed window and its application entry
        // occupy the same slot; distinct live windows still use exact IDs.
        let existing = all.compactMap { old -> WindowItem? in
            let replacement = refreshed[old.key] ?? items.first {
                $0.canReplaceInSwitcher(old) && !usedKeys.contains($0.key)
            }
            guard let replacement, usedKeys.insert(replacement.key).inserted else { return nil }
            if selectedKey == old.key { selectedKey = replacement.key }
            return replacement
        }
        all = existing + items.filter { !usedKeys.contains($0.key) }
        let updated = SwitcherEntry.windows(all)
        let same = windows.elementsEqual(updated) { a, b in
            a.key == b.key && a.title == b.title && a.detail == b.detail && a.badge == b.badge
        }
        windows = updated
        if showTabs { savedWindowKey = selectedKey }
        else if !same { applyFilter(index: max(0, table.selectedRow), preserving: selectedKey) }
        else {
            // A fresh AX reference can replace a visually identical row.
            let byKey = Dictionary(windows.map { ($0.key, $0.target) }, uniquingKeysWith: { first, _ in first })
            for i in list.rows.indices {
                if case .entry(var entry) = list.rows[i], let newTarget = byKey[entry.key] {
                    entry.target = newTarget
                    list.rows[i] = .entry(entry)
                }
            }
        }
        if !same && pinned { prepareWindowIndex() }
    }

    func focusSearch(selectAll: Bool = false) {
        pinSearch()
        activateSearchPanel()
        if selectAll { search.currentEditor()?.selectAll(nil) }
    }

    private func activateSearchPanel() {
        stopMonitoringOutsideClicks()
        onWillActivate?()
        NSApp.activate(ignoringOtherApps: true)
        panel.initialFirstResponder = search
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(search)
        updateCaret()
    }

    private func stopMonitoringOutsideClicks() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    private func updateCaret() {
        let editor = search.currentEditor() as? NSTextView
        editor?.insertionPointColor = ProductStyle.accent
        searchSurface.fill = editor == nil ? NSColor.labelColor.withAlphaComponent(0.055)
                                          : ProductStyle.accent.withAlphaComponent(0.085)
        searchSurface.needsDisplay = true
    }

    func controlTextDidEndEditing(_ notification: Notification) { updateCaret() }

    func controlTextDidBeginEditing(_ notification: Notification) { updateCaret() }

    func enterSearch(with event: NSEvent) {
        focusSearch()
        // Use the native field editor to preserve input-method composition.
        (search.currentEditor() as? NSTextView)?.keyDown(with: event)
    }

    private func pinSearch() {
        onSearch?()
        guard !pinned else { return }
        pinned = true
        updateControls()
        prepareWindowIndex()
        if grouped { applyFilter(index: 0, preserving: selectedRow?.key) }
        footer.stringValue = "直接键入搜索    Tab / ↑ ↓ 选择    ↩ 切换    Esc 取消"
    }

    private func prepareWindowIndex() {
        let texts = Set(windows.flatMap { [$0.title, $0.searchableDetail] })
        let task = UUID()
        pendingIndex = task
        let previous = windowIndex
        indexing.async { [weak self] in
            var index = previous
            index.prepare(texts)
            DispatchQueue.main.async { [weak self, index] in
                guard let self, self.pendingIndex == task else { return }
                self.windowIndex = index
                if self.panel.isVisible, !self.closing, !self.showTabs, !self.search.stringValue.isEmpty {
                    self.applyFilter(index: 0, preserving: self.selectedRow?.key)
                }
            }
        }
    }

    private func updateControls() {
        groupButton.isHidden = !pinned
        groupButton.selected = grouped
        tabButton.isHidden = !pinned || !TabBrowser.allCases.contains(where: \.enabled)
        tabButton.title = showTabs ? "返回窗口" : "浏览器标签"
        tabButton.selected = showTabs
        tabButton.isEnabled = !loading
        heading.stringValue = showTabs ? "切换标签页" : "切换窗口"
        table.setAccessibilityLabel(showTabs ? "浏览器标签页" : "可切换的窗口")
        let prompt = showTabs ? "搜索网页标题、域名或浏览器" : "搜索窗口或应用"
        search.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.secondaryLabelColor
        ])
        search.setAccessibilityLabel(prompt)
    }

    private func toggleGrouping() {
        guard pinned else { return }
        grouped.toggle()
        UserDefaults.standard.set(grouped, forKey: "groupSearchResults")
        updateControls()
        applyFilter(index: 0, preserving: selectedRow?.key)
        panel.makeFirstResponder(search)
    }

    private func setCollapsed(_ fold: Bool, group: String) {
        guard collapsed.contains(group) != fold else { return }
        if fold { collapsed.insert(group) } else { collapsed.remove(group) }
        let row = list.rows.firstIndex { $0.group == group } ?? 0
        applyFilter(index: row)
        panel.makeFirstResponder(search)
    }

    private func toggleTabs() {
        guard pinned, !loading else { return }
        if showTabs {
            leaveTabs()
            updateControls()
            applyFilter(index: 0, preserving: savedWindowKey, switchingLists: true)
            footer.stringValue = "直接键入搜索    Tab / ↑ ↓ 选择    ↩ 切换    Esc 取消"
        } else {
            savedWindowKey = selectedRow?.key
            savedWindowGroups = collapsed
            collapsed.removeAll()
            showTabs = true
            updateControls()
            loadTabs()
        }
        panel.makeFirstResponder(search)
    }

    private func leaveTabs() {
        guard showTabs else { return }
        collapsed = savedWindowGroups
        savedWindowGroups.removeAll()
        tabLoadID = nil
        browser.cancel()
        tabs.removeAll()
        tabIndex = WindowSearch()
        tabMessage = nil
        showTabs = false
    }

    private func loadTabs() {
        guard showTabs else { return }
        let previous = selectedRow
        let request = UUID()
        tabLoadID = request
        tabs.removeAll()
        tabMessage = nil
        applyFilter(index: 0, switchingLists: true)
        footer.stringValue = "⌘T 返回窗口    ⌘R 刷新    ↩ 切换    Esc 取消"
        browser.load { [weak self] results, index, issue in
            guard let self, self.tabLoadID == request, self.showTabs, !self.closing else { return }
            self.tabLoadID = nil
            self.tabMessage = issue
            self.tabs = results.map(SwitcherEntry.init)
            self.tabIndex = index
            if let issue { self.footer.stringValue = issue + "    ⌘R 刷新" }
            var key = previous?.key
            if case .entry(let entry) = previous, case .tab(let tab) = entry.target {
                key = tab.replacement(in: results)?.key
            }
            self.applyFilter(index: 0, preserving: key, switchingLists: true)
        }
    }

    /// Remove the panel immediately; defer presentation cleanup until the target fronts.
    /// The bounded lease also covers unavailable, cancelled, or slow targets.
    func beginFocusHandoff(onRelease: ((String) -> Void)? = nil) -> () -> Void {
        guard panel.isVisible else { return {} }
        closing = true
        table.followSelection(animated: false)
        spinner.stopAnimation(nil)
        stopMonitoringOutsideClicks()
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        let id = presentationID
        let release: (String) -> Void = { [weak self] reason in
            guard let self, self.presentationID == id, self.closing else { return }
            onRelease?(reason)
            self.hide()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { release("lease_timeout") }
        return { release("target_fronted") }
    }

    func hide(restoreFocus: Bool = false) {
        presentationID = UUID()
        closing = true
        table.followSelection(animated: false)
        if showTabs {
            leaveTabs()
            list = SwitcherList(entries: [], query: "", index: WindowSearch(), grouped: false, collapsed: [])
            table.reloadData()
        }
        spinner.stopAnimation(nil)
        stopMonitoringOutsideClicks()
        if panel.isVisible { panel.orderOut(nil) }
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        if restoreFocus, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier,
           let previousApplication, !previousApplication.isTerminated {
            _ = WSActivateFrontWindowOnly(previousApplication.processIdentifier)
        }
        previousApplication = nil
        onDidHide?()
    }

    func step(reverse: Bool) {
        guard let row = list.next(from: table.selectedRow, reverse: reverse) else { return }
        if table.selectedRow == row { table.followSelection(animated: true) }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updatingResults else { return }
        let animated = panel.isVisible && !closing
        table.followSelection(animated: animated)
        table.glassSelection?.update(in: table, animated: animated)
    }

    func commit() {
        guard let row = selectedRow, !loading, !closing, !tabsLoading else { return }
        switch row {
        case .header(let group, _, _, let folded): setCollapsed(!folded, group: group)
        case .entry(let entry):
            switch entry.target {
            case .window(let item): onSelect?(item)
            case .tab(let tab):
                footer.stringValue = "正在切换标签页…"
                browser.focus(tab) { [weak self] error in
                    guard let self, self.showTabs, !self.closing else { return }
                    if let error { self.footer.stringValue = error + "    ⌘R 刷新" }
                    else { self.onTabFocused?() }
                }
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        pinSearch()
        queryChanged()
    }

    private func queryChanged() {
        savedWindowGroups.removeAll()
        collapsed.removeAll()
        applyFilter(index: 0)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === search, !textView.hasMarkedText() else { return false }
        switch NSStringFromSelector(selector) {
        case "insertTab:", "moveDown:": step(reverse: false)
        case "insertBacktab:", "moveUp:": step(reverse: true)
        case "insertNewline:": commit()
        case "cancelOperation:": onCancel?()
        default: return false
        }
        return true
    }
    func windowDidResignKey(_ notification: Notification) { if !closing { onCancel?() } }

    private func resizePanel(to height: CGFloat, animated: Bool) {
        let frame = panel.frame
        guard frame.height != height || animatedHeight != nil else { return }
        let target = NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        if !animated, animatedHeight == nil {
            panel.setFrame(target, display: panel.isVisible)
            return
        }
        // Retarget the animator even for immediate edits. A direct setFrame would
        // otherwise be overwritten on the next tick of an interrupted transition.
        if animated, animatedHeight == height { return }
        animatedHeight = animated ? height : nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.22 : 0
            panel.animator().setFrame(target, display: panel.isVisible)
        } completionHandler: { [weak self] in
            if self?.animatedHeight == height { self?.animatedHeight = nil }
        }
    }

    private func applyFilter(index: Int, preserving key: String? = nil, switchingLists: Bool = false) {
        clearSearch.isHidden = search.stringValue.isEmpty
        // A query typed during the request will be applied to its eventual results.
        if tabsLoading && !switchingLists { return }
        let glass = switchingLists && panel.isVisible && !closing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? table.glassSelection : nil
        let start = glass?.visibleFrame(in: table)
        updatingResults = true
        defer { updatingResults = false }
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let order = query.isEmpty ? (showTabs ? "已打开的标签页" : "按最近使用排序") : "按匹配程度排序"
        let caption = pinned && grouped ? "按应用分组    ⌘[ 收起    ⌘] 展开" : order
        if section.stringValue != caption { section.stringValue = caption }
        let previous = list
        list = SwitcherList(entries: showTabs ? tabs : windows, query: query, index: showTabs ? tabIndex : windowIndex,
                            grouped: pinned && grouped, collapsed: collapsed)
        if previous.rows.elementsEqual(list.rows, by: { $0.key == $1.key }) {
            let changed = IndexSet(list.rows.indices.filter { !list.rows[$0].sameAppearance(as: previous.rows[$0]) })
            if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0)) }
        } else { table.reloadData() }
        let contentHeight = list.rows.reduce(CGFloat(206)) { $0 + $1.height + 2 }
        let height: CGFloat = loading ? 548 : max(300, min(548, contentHeight))
        resizePanel(to: tabsLoading ? panel.frame.height : height, animated: glass != nil && !tabsLoading)
        count.stringValue = loading || tabsLoading ? "读取中" : "共 \(list.count) 项"
        emptyStack.isHidden = !list.rows.isEmpty
        if loading || tabsLoading {
            spinner.startAnimation(nil)
            empty.stringValue = showTabs ? "正在读取标签页" : "正在整理窗口"
            emptyDetail.stringValue = showTabs ? "首次使用时请允许浏览器自动化访问。" : "马上就好…"
        } else {
            spinner.stopAnimation(nil)
            empty.stringValue = showTabs ? "没有匹配的标签页" : (query.isEmpty ? "暂无可切换的窗口" : "没有匹配的窗口")
            emptyDetail.stringValue = showTabs ? (tabMessage ?? "试试其他关键词，或按 ⌘R 刷新。")
                : (query.isEmpty ? "打开一个应用窗口，然后再试一次。" : "试试应用名称、标题或拼音首字母。")
        }
        if let row = list.selection(preserving: key, fallback: index) {
            if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            table.scrollRowToVisible(row)
        } else { table.deselectAll(nil) }
        table.followSelection(animated: false)
        if let glass {
            background.layoutSubtreeIfNeeded()
            glass.transition(in: table, from: start, loading: tabsLoading)
            let reveal = CABasicAnimation(keyPath: "opacity")
            reveal.fromValue = 0
            reveal.toValue = 1
            reveal.duration = 0.14
            if list.rows.isEmpty {
                emptyStack.layer?.add(reveal, forKey: "reveal")
            } else {
                table.enumerateAvailableRowViews { view, _ in view.layer?.add(reveal, forKey: "reveal") }
            }
        } else {
            table.glassSelection?.update(in: table, animated: false)
        }
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        if row == table.selectedRow { table.updateIcon(animated: false) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { list.rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        list.rows.indices.contains(row) ? list.rows[row].height : 64
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = WindowRow()
        view.table = table
        return view
    }

    private func highlight(_ field: NSTextField, text: String, ranges: [NSRange]) {
        if ranges.isEmpty { field.stringValue = text; return }
        let value = NSMutableAttributedString(string: text, attributes: [
            .font: field.font ?? NSFont.systemFont(ofSize: 14), .foregroundColor: field.textColor ?? .labelColor
        ])
        for range in ranges { value.addAttribute(.foregroundColor, value: ProductStyle.accent, range: range) }
        field.attributedStringValue = value
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard list.rows.indices.contains(row) else { return nil }
        switch list.rows[row] {
        case .header(_, let name, let count, let collapsed):
            let identifier = NSUserInterfaceItemIdentifier("GroupCell")
            let header = tableView.makeView(withIdentifier: identifier, owner: self) as? GroupCell ?? GroupCell(frame: .zero)
            header.identifier = identifier
            header.update(name: name, count: count, collapsed: collapsed)
            return header
        case .entry(let item):
            let identifier = NSUserInterfaceItemIdentifier("WindowCell")
            let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? WindowCell ?? WindowCell(frame: .zero)
            cell.identifier = identifier
            cell.icon.magnify(false, animated: false)
            cell.icon.image.image = item.application.icon
            highlight(cell.title, text: item.title, ranges: item.match.title)
            highlight(cell.detail, text: item.detail, ranges: item.match.detail)
            cell.badge.stringValue = item.badge
            cell.setAccessibilityLabel("\(item.title)，\(item.detail)，\(item.badge)")
            return cell
        }
    }
}
