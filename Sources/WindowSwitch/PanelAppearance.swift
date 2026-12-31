// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit

struct PanelAppearance: Equatable {
    static let glassKey = "panelGlass"
    static let transparencyKey = "panelTransparency"
    static let maximumTransparency = 85
    static let magnifyKey = "panelMagnifies"
    let glass: Bool
    let transparency: Int
    let magnify: Bool

    init(defaults: UserDefaults = .standard) {
        glass = defaults.bool(forKey: Self.glassKey)
        transparency = min(Self.maximumTransparency, max(0, defaults.object(forKey: Self.transparencyKey) as? Int ?? 60))
        magnify = defaults.object(forKey: Self.magnifyKey) as? Bool ?? true
    }

    func glassStrength(reduceTransparency: Bool) -> CGFloat {
        // At the top of the slider AppKit alone controls tint, refraction and contrast.
        glass && !reduceTransparency ? CGFloat(transparency) / CGFloat(Self.maximumTransparency) : 0
    }
}

/// The window and text remain fully opaque when transparency is reduced.
final class PanelBackground: NSView {
    private static let radius: CGFloat = 26
    let surface = SurfaceView()
    var usesGlass: Bool { backdrop != nil }
    private var backdrop: NSView?
    private var lastStrength: CGFloat?

    override init(frame: NSRect) {
        super.init(frame: frame)
        ProductStyle.pin(surface, in: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(_ options: PanelAppearance, to panel: NSPanel) {
        let workspace = NSWorkspace.shared
        let strength = options.glassStrength(reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency)
        let enabled = strength > 0
        if enabled != usesGlass {
            surface.removeFromSuperview()
            backdrop?.removeFromSuperview()
            backdrop = nil
            panel.isOpaque = !enabled
            panel.backgroundColor = enabled ? .clear : .windowBackgroundColor
            if enabled {
                let view = makeBackdrop()
                view.autoresizingMask = [.width, .height]
                addSubview(view)
                backdrop = view
            } else {
                ProductStyle.pin(surface, in: self)
            }
        }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *), let glass = backdrop as? NSGlassEffectView {
            glass.effectIsInteractive = !workspace.accessibilityDisplayShouldReduceMotion
        }
        #endif
        guard strength != lastStrength else { return }
        lastStrength = strength
        surface.radius = enabled ? Self.radius : 0
        surface.fill = NSColor.windowBackgroundColor.withAlphaComponent(1 - strength)
        surface.needsDisplay = true
    }

    private func makeBackdrop() -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.style = .regular
            glass.cornerRadius = Self.radius
            // Keep our constraints independent of the sizing policy AppKit applies to contentView.
            let content = NSView(frame: bounds)
            glass.contentView = content
            ProductStyle.pin(surface, in: content)
            return glass
        }
        #endif
        let blur = NSVisualEffectView(frame: bounds)
        blur.blendingMode = .behindWindow
        blur.material = .popover
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = Self.radius
        blur.layer?.masksToBounds = true
        ProductStyle.pin(surface, in: blur)
        return blur
    }
}

/// One native glass view follows the selection. The table keeps owning clicks and row navigation.
final class GlassSelection {
    private let lens: NSView

    init?() {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = 18
            glass.tintColor = ProductStyle.accent.withAlphaComponent(0.27)
            glass.autoresizingMask = [.width]
            glass.contentView = NSView()
            glass.setAccessibilityElement(false)
            lens = glass
            return
        }
        #endif
        return nil
    }

    func setInteractionEnabled(_ enabled: Bool) {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            (lens as? NSGlassEffectView)?.effectIsInteractive = enabled
        }
        #endif
    }

    func detach() { lens.removeFromSuperview() }

    func update(in table: NSTableView, animated: Bool) {
        let row = table.selectedRow
        guard row >= 0, row < table.numberOfRows else { detach(); return }
        let frame = table.rect(ofRow: row).insetBy(dx: 4, dy: 2)
        let previous = lens.frame
        let attached = lens.superview === table
        if !attached { table.addSubview(lens, positioned: .below, relativeTo: nil) }
        // Never float over unrelated results during filtering, grouping or wraparound.
        if animated, attached, previous.size == frame.size, previous.midY != frame.midY,
           abs(previous.midY - frame.midY) <= table.rowHeight + table.intercellSpacing.height + 1,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let duration = 0.155
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.21, 0.85, 0.25, 1.08)
                lens.animator().frame = frame
            }
            // Only the glass stretches. Icons, text and the target row stay in place.
            let stretch = CAKeyframeAnimation(keyPath: "transform.scale.y")
            stretch.values = [1, 1.15, 1]
            stretch.duration = duration
            stretch.calculationMode = .cubic
            lens.layer?.add(stretch, forKey: "stretch")
        } else {
            lens.layer?.removeAnimation(forKey: "stretch")
            lens.frame = frame
        }
    }
}

final class PanelIcon: NSView {
    // AppKit can select a recycled cell before it lays out the icon's container.
    static let side: CGFloat = 46
    private static let square = NSRect(x: 0, y: 0, width: side, height: side)
    let image = NSImageView()
    private var magnified = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.frame = Self.square.insetBy(dx: 6, dy: 6)
        addSubview(image)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func magnify(_ enabled: Bool, animated: Bool = true) {
        guard enabled != magnified else { return }
        magnified = enabled
        let inset: CGFloat = enabled ? 1 : 6
        let target = Self.square.insetBy(dx: inset, dy: inset)
        if !animated { image.frame = target; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            image.animator().frame = target
        }
    }
}
