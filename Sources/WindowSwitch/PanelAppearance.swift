// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import AppKit

enum PanelColors {
    // Resolve the backdrop in the same appearance as the text, even when the
    // panel has been cached across a theme change. Leave some tint at 85%.
    static func backdrop(strength: CGFloat) -> NSColor {
        guard strength > 0 else { return .windowBackgroundColor }
        return NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let minimumTint: CGFloat = dark ? 0.31 : 0.23
            return NSColor(white: dark ? 0.035 : 0.985, alpha: 1 - strength * (1 - minimumTint))
        }
    }

    static let title = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black
    }
    static let detail = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.90)
            : NSColor.black.withAlphaComponent(0.82)
    }
    static let emphasis = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.91, green: 0.95, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.02, green: 0.08, blue: 0.28, alpha: 1)
    }
    static let matchBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.18, green: 0.30, blue: 0.72, alpha: 0.72)
            : NSColor(srgbRed: 0.73, green: 0.83, blue: 1, alpha: 0.80)
    }
}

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
        surface.fill = PanelColors.backdrop(strength: strength)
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
            glass.wantsLayer = true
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

    func detach() {
        lens.layer?.removeAnimation(forKey: "listChange")
        lens.layer?.removeAnimation(forKey: "stretch")
        lens.removeFromSuperview()
    }

    // A replacement list may start at a different scroll offset. Keep the glass in
    // viewport coordinates, including its current shape if the user reverses mid-flight.
    func visibleFrame(in table: NSTableView) -> NSRect? {
        guard lens.superview === table else { return nil }
        let frame = lens.layer?.presentation()?.frame ?? lens.frame
        let viewport = table.visibleRect
        guard viewport.intersects(frame) else { return nil }
        return frame.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
    }

    func transition(in table: NSTableView, from previous: NSRect?, loading: Bool) {
        let viewport = table.visibleRect
        guard viewport.width > 8, viewport.height > 8 else {
            update(in: table, animated: false)
            return
        }
        let target: NSRect
        if loading {
            // The empty table still fills its clip view. Wrap the spinner and message
            // without keeping a stale, selectable result in the data source.
            let width = min(272, viewport.width - 8)
            let height = min(94, viewport.height - 8)
            target = NSRect(x: viewport.midX - width / 2, y: viewport.midY - height / 2, width: width, height: height)
        } else if table.selectedRow >= 0, table.selectedRow < table.numberOfRows {
            target = table.rect(ofRow: table.selectedRow).insetBy(dx: 4, dy: 2)
        } else {
            detach()
            return
        }
        if lens.superview !== table { table.addSubview(lens, positioned: .below, relativeTo: nil) }
        lens.layer?.removeAnimation(forKey: "stretch")
        lens.frame = target
        guard let layer = lens.layer else { return }
        let start = previous?.offsetBy(dx: viewport.minX, dy: viewport.minY)
            ?? target.insetBy(dx: target.width * 0.22, dy: target.height * 0.16)

        // Only deform the material. The table and its hit targets are already in
        // their final positions, even when both lists select their first row.
        func shape(_ rect: NSRect) -> NSValue {
            let x = rect.minX - target.minX + layer.anchorPoint.x * (rect.width - target.width)
            let y = rect.minY - target.minY + layer.anchorPoint.y * (rect.height - target.height)
            let offset = CATransform3DMakeTranslation(x, y, 0)
            return NSValue(caTransform3D: CATransform3DScale(offset, rect.width / target.width, rect.height / target.height, 1))
        }
        let width = (start.width + target.width) * 0.4
        let height = (start.height + target.height) * 0.58
        let middle = NSRect(x: target.midX - width / 2, y: (start.midY + target.midY - height) / 2,
                            width: width, height: height)
        let settle = target.insetBy(dx: 0, dy: target.height * 0.035)
        let motion = CAKeyframeAnimation(keyPath: "transform")
        motion.values = [start, middle, settle, target].map(shape)
        motion.keyTimes = [0, 0.32, 0.75, 1]
        motion.duration = 0.24
        motion.calculationMode = .cubic
        layer.add(motion, forKey: "listChange")
    }

    func update(in table: NSTableView, animated: Bool) {
        lens.layer?.removeAnimation(forKey: "listChange")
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
