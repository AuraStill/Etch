import AppKit
import SwiftUI

/// Values shared by the SwiftUI windows and native capture surfaces, in points.
enum EtchDesign {
    static let gap: CGFloat = 12
    static let inset: CGFloat = 24
    static let controlRadius: CGFloat = 9
    static let panelRadius: CGFloat = 16
    static let caption: CGFloat = 12
    static let heading: CGFloat = 15
    static let transition: TimeInterval = 0.15

    static let mint = NSColor(srgbRed: 0.385, green: 1, blue: 0.67, alpha: 1)
    static let accent = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? mint
            : NSColor(srgbRed: 0, green: 0.39, blue: 0.28, alpha: 1)
    }
    static let caution = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.78, blue: 0.45, alpha: 1)
            : NSColor(srgbRed: 0.56, green: 0.24, blue: 0, alpha: 1)
    }
    static let primaryFill = NSColor(srgbRed: 0, green: 0.45, blue: 0.32, alpha: 1)
    static let workspace = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.106, green: 0.115, blue: 0.127, alpha: 1)
            : NSColor(srgbRed: 0.959, green: 0.963, blue: 0.968, alpha: 1)
    }
    static let surface = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.157, green: 0.17, blue: 0.183, alpha: 1)
            : .white
    }

    @MainActor static func reveal(_ window: NSWindow, activate: Bool) {
        let fade = !window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.alphaValue = fade ? 0 : 1
        if activate {
            if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
        if fade {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = transition
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.animator().alphaValue = 1
            }
        }
    }
}

struct EtchCardStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var animated: Bool?

    func makeBody(configuration: Configuration) -> some View {
        let animate = animated ?? !reduceMotion
        return configuration.label
            .scaleEffect(configuration.isPressed && animate ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(animate ? .easeOut(duration: 0.1) : nil, value: configuration.isPressed)
    }
}

extension View {
    func etchSurface(highlight: Bool = false, radius: CGFloat = EtchDesign.panelRadius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Color(nsColor: EtchDesign.surface), in: shape)
            .overlay(shape.strokeBorder(highlight ? Color.accentColor : Color(nsColor: .separatorColor),
                                        lineWidth: highlight ? 1.5 : 0.5))
            .shadow(color: .black.opacity(highlight ? 0.09 : 0.035), radius: highlight ? 6 : 2, y: 2)
            .contentShape(shape)
    }
}

/// AppKit controls draw dynamic colors in the current appearance. Avoid caching
/// resolved CGColors when a window moves between light and dark appearances.
class EtchPanelView: NSVisualEffectView {
    init(frame: NSRect = .zero, withinWindow: Bool = false, radius: CGFloat = EtchDesign.panelRadius) {
        super.init(frame: frame)
        material = withinWindow ? .popover : .underWindowBackground
        blendingMode = withinWindow ? .withinWindow : .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        refreshBorder()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBorder()
    }

    private func refreshBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

class EtchActionButton: NSButton {
    enum Style { case plain, secondary, primary, caution, destructive }
    var style: Style = .plain { didSet { refresh() } }
    var selected = false { didSet { if selected != oldValue { refresh() } } }
    private var hovered = false
    private var area: NSTrackingArea?

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        area = tracking
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh() }

    private func refresh() {
        isBordered = false
        bezelColor = style == .primary ? EtchDesign.primaryFill : nil
        if style == .primary {
            contentTintColor = .white
        } else if style == .caution {
            contentTintColor = EtchDesign.caution
        } else if selected {
            contentTintColor = EtchDesign.accent
        } else {
            contentTintColor = style == .destructive && hovered ? .systemRed : .labelColor
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = isEnabled && (hovered || isHighlighted)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: EtchDesign.controlRadius, yRadius: EtchDesign.controlRadius)
        if style == .primary {
            EtchDesign.primaryFill.withAlphaComponent(isEnabled ? 1 : 0.36).setFill()
            path.fill()
        }
        if selected || active || style == .secondary || style == .caution {
            let tint: NSColor = selected ? EtchDesign.accent : (style == .destructive ? .systemRed : .labelColor)
            let alpha: CGFloat = selected ? 0.17 : (active ? 0.11 : 0.06)
            tint.withAlphaComponent(isHighlighted ? 0.23 : alpha).setFill()
            path.fill()
        }
        if selected {
            EtchDesign.accent.withAlphaComponent(0.68).setStroke()
            path.stroke()
        }
        // AppKit positions a borderless button's image at the leading edge.
        // Give the cell just the space needed by its icon and title.
        if let image, let cell, !title.isEmpty {
            let width = ceil(image.size.width + attributedTitle.size().width + 7)
            cell.draw(withFrame: bounds.insetBy(dx: max(0, floor((bounds.width - width) / 2)), dy: 0), in: self)
        } else {
            super.draw(dirtyRect)
        }
    }
}
