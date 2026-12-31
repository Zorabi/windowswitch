// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit

struct PanelAppearance: Equatable {
    static let glassKey = "panelGlass"
    static let transparencyKey = "panelTransparency"
    static let magnifyKey = "panelMagnifies"
    let glass: Bool
    let transparency: Int
    let magnify: Bool

    init(defaults: UserDefaults = .standard) {
        glass = defaults.bool(forKey: Self.glassKey)
        transparency = min(85, max(0, defaults.object(forKey: Self.transparencyKey) as? Int ?? 60))
        magnify = defaults.object(forKey: Self.magnifyKey) as? Bool ?? true
    }
}

/// Keep AppKit's window silhouette and text opacity. Only the backing material changes.
final class PanelBackground: NSView {
    let surface = SurfaceView()
    private var glass: NSView?
    private var lastTransparency: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        surface.radius = 0
        surface.fill = .windowBackgroundColor
        ProductStyle.pin(surface, in: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(_ options: PanelAppearance, to panel: NSPanel) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let transparency = options.glass && !reduce ? options.transparency : 0
        guard lastTransparency != transparency else { return }
        lastTransparency = transparency
        if transparency > 0, glass == nil {
            let backdrop = makeBackdrop()
            addSubview(backdrop, positioned: .below, relativeTo: surface)
            backdrop.frame = bounds
            backdrop.autoresizingMask = [.width, .height]
            glass = backdrop
        }
        if transparency == 0 { glass?.removeFromSuperview(); glass = nil }
        panel.isOpaque = transparency == 0
        panel.backgroundColor = transparency == 0 ? .windowBackgroundColor : .clear
        surface.radius = transparency == 0 ? 0 : 18
        surface.fill = NSColor.windowBackgroundColor.withAlphaComponent(1 - CGFloat(transparency) / 100)
        surface.needsDisplay = true
    }

    private func makeBackdrop() -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 18
            glass.contentView = NSView()
            return glass
        }
        #endif
        let blur = NSVisualEffectView()
        blur.blendingMode = .behindWindow
        blur.material = .popover
        blur.state = .active
        return blur
    }
}

final class PanelIcon: NSView {
    let image = NSImageView()
    private var magnified = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.frame = NSRect(x: 6, y: 6, width: 34, height: 34)
        addSubview(image)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func magnify(_ enabled: Bool, animated: Bool = true) {
        guard enabled != magnified else { return }
        magnified = enabled
        let target = bounds.insetBy(dx: enabled ? 1 : 6, dy: enabled ? 1 : 6)
        if !animated { image.frame = target; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            image.animator().frame = target
        }
    }
}
