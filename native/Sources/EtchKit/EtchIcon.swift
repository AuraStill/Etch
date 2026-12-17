import AppKit
import SwiftUI

/// AppKit and SwiftUI share the same 24-unit artwork. Only the alpha channel
/// carries ink, so menus can invert it for dark backgrounds and selection.
enum EtchIcon: CaseIterable {
    case jellyfish, area, scroll, delay, settings, power
    case history, photo, pin, unpin, trash, keyboard, folder, ocr
    case select, rect, arrow, pen, marker, text, note, step, mosaic, highlight
    case sliders, undo, redo, zoomOut, zoomIn, fit, minus, plus, copy, save
    case close, check, play, stop, recording, busy, warning, info

    // Reuse the template at each control's fixed point size. AppKit handles
    // the backing scale and tint when a window moves between displays.
    @MainActor private static var templates: [Self: [CGFloat: NSImage]] = [:]

    @MainActor func image(_ size: CGFloat = 16) -> NSImage {
        if let cached = Self.templates[self]?[size] { return cached }
        let dimensions = NSSize(width: size, height: size)
        let image = NSImage(size: dimensions, flipped: true) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.scaleBy(x: bounds.width / 24, y: bounds.height / 24)
            context.setStrokeColor(CGColor(gray: 0, alpha: 1))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.setLineWidth(size <= 16 ? 2.25 : 2)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            draw(in: context)
            return true
        }
        image.isTemplate = true
        Self.templates[self, default: [:]][size] = image
        return image
    }

    @MainActor func view(_ size: CGFloat) -> some View {
        Image(nsImage: image(size)).renderingMode(.template)
            .frame(width: size, height: size).accessibilityHidden(true)
    }

    private func draw(in c: CGContext) {
        func line(_ points: (CGFloat, CGFloat)...) {
            c.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
            c.strokePath()
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, radius: CGFloat = 2, fill: Bool = false) {
            c.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h),
                             cornerWidth: radius, cornerHeight: radius, transform: nil))
            c.drawPath(using: fill ? .fill : .stroke)
        }
        func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
            c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        func corners(_ length: CGFloat) {
            c.saveGState()
            c.translateBy(x: 12, y: 12)
            for _ in 0..<4 {
                line((-10 + length, -10), (-10, -10), (-10, -10 + length))
                c.rotate(by: .pi / 2)
            }
            c.restoreGState()
        }
        switch self {
        case .jellyfish:
            // At menu-bar size there is room for three distinct trailing arms.
            c.setLineWidth(2)
            corners(3)
            c.translateBy(x: 12.7, y: 11.5)
            c.rotate(by: 0.24)
            c.addArc(center: .zero, radius: 6.3, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
            c.fillPath()
            c.setLineWidth(2.3)
            for x: CGFloat in [-4.2, 0, 4.2] {
                c.move(to: CGPoint(x: x, y: 2.5))
                c.addCurve(to: CGPoint(x: x - 0.4, y: x == 0 ? 7.8 : 6),
                           control1: CGPoint(x: x + 1, y: 4), control2: CGPoint(x: x - 1.2, y: 5))
                c.strokePath()
            }
        case .area:
            corners(5)
            line((12, 8), (12, 16))
            line((8, 12), (16, 12))
        case .scroll:
            box(4.5, 2, 15, 20, radius: 2.5)
            line((9, 10), (12, 7), (15, 10))
            line((9, 14), (12, 17), (15, 14))
        case .delay:
            c.strokeEllipse(in: CGRect(x: 3.5, y: 5, width: 17, height: 17))
            line((9, 2), (15, 2))
            line((12, 2), (12, 5))
            line((12, 9), (12, 13.5), (15, 15))
            line((18, 7), (20, 5))
        case .settings:
            c.translateBy(x: 12, y: 12)
            c.strokeEllipse(in: CGRect(x: -3.2, y: -3.2, width: 6.4, height: 6.4))
            for index in 0..<8 {
                let angle = CGFloat(index) * .pi / 4
                for (offset, radius): (CGFloat, CGFloat) in [(-0.25, 8), (-0.16, 10.3), (0.16, 10.3), (0.25, 8)] {
                    let point = CGPoint(x: cos(angle + offset) * radius, y: sin(angle + offset) * radius)
                    if c.isPathEmpty { c.move(to: point) } else { c.addLine(to: point) }
                }
            }
            c.closePath()
            c.strokePath()
        case .power:
            line((12, 2), (12, 11))
            c.addArc(center: CGPoint(x: 12, y: 12), radius: 9, startAngle: -.pi / 3.5,
                     endAngle: .pi + .pi / 3.5, clockwise: false)
            c.strokePath()
        case .history, .photo:
            if self == .history {
                line((2, 15), (2, 5), (4, 3), (16, 3))
                c.translateBy(x: 4, y: 4)
                c.scaleBy(x: 0.84, y: 0.84)
            }
            box(2, 4, 20, 16)
            dot(7.5, 9, 1.65)
            line((3, 18), (9, 13), (12, 15.5), (17, 10.5), (22, 15))
        case .pin, .unpin:
            if self == .unpin { line((3, 3), (21, 21)) }
            c.translateBy(x: 12, y: 12)
            c.rotate(by: .pi / 5)
            line((-6, -9), (6, -9))
            line((-4, -9), (-4, -3), (-7, 1), (-7, 2), (7, 2), (7, 1), (4, -3), (4, -9))
            line((0, 2), (0, 11))
        case .trash:
            line((3, 6), (21, 6))
            line((8, 6), (9, 3), (15, 3), (16, 6))
            line((5, 6), (6, 21), (18, 21), (19, 6))
            for x: CGFloat in [10, 14] { line((x, 10), (x, 17)) }
        case .keyboard:
            box(2, 5, 20, 14)
            for x: CGFloat in [6, 10, 14, 18] {
                dot(x, 9, 1.2)
                dot(x, 12, 1.2)
            }
            line((8, 15.5), (16, 15.5))
        case .folder:
            line((2, 20), (2, 4), (9, 4), (12, 7), (22, 7), (22, 20), (2, 20))
            line((2, 10.5), (22, 10.5))
        case .ocr:
            corners(4)
            line((7, 8), (17, 8))
            line((7, 12), (17, 12))
            line((7, 16), (13, 16))
        case .select:
            c.addLines(between: [CGPoint(x: 4, y: 2), CGPoint(x: 21, y: 13), CGPoint(x: 14, y: 14),
                                 CGPoint(x: 18, y: 20), CGPoint(x: 14, y: 22), CGPoint(x: 10, y: 16),
                                 CGPoint(x: 6, y: 21)])
            c.fillPath()
        case .rect:
            box(2.5, 4.5, 19, 15, radius: 1.5)
        case .arrow:
            line((4, 20), (20, 4))
            line((9, 4), (20, 4), (20, 15))
        case .pen:
            line((3, 21), (4, 15), (17, 2), (22, 7), (9, 20), (3, 21))
            line((14, 5), (19, 10))
        case .marker:
            line((14, 2), (6, 10), (6, 14), (10, 18), (14, 18), (22, 10), (14, 2))
            line((7, 9), (15, 17))
            line((6, 14), (2, 19), (7, 19), (9, 17))
            line((13, 21.5), (21, 21.5))
        case .text:
            line((4, 8), (4, 4), (20, 4), (20, 8))
            line((12, 4), (12, 20))
            line((8, 20), (16, 20))
        case .note:
            box(2, 3, 20, 14, radius: 3)
            line((7, 17), (7, 22), (13, 17))
            line((7, 8), (17, 8))
            line((7, 12), (13, 12))
        case .step:
            c.strokeEllipse(in: CGRect(x: 2, y: 2, width: 20, height: 20))
            line((9.5, 10), (12.5, 7.5), (12.5, 16.5))
            line((10, 16.5), (15, 16.5))
        case .mosaic:
            for row in 0..<3 {
                for column in 0..<3 {
                    let x = CGFloat(column * 7 + 2), y = CGFloat(row * 7 + 2)
                    if (row + column).isMultiple(of: 2) {
                        box(x, y, 6, 6, radius: 1, fill: true)
                    } else {
                        box(x + 1, y + 1, 4, 4, radius: 0.5, fill: true)
                    }
                }
            }
        case .highlight:
            c.setLineDash(phase: 0, lengths: [.pi * 0.94, .pi * 0.94])
            c.strokeEllipse(in: CGRect(x: 2.6, y: 2.6, width: 18.8, height: 18.8))
        case .sliders:
            for (x, y): (CGFloat, CGFloat) in [(8, 5), (16, 12), (8, 19)] {
                line((2, y), (x - 2, y))
                line((x + 2, y), (22, y))
                c.strokeEllipse(in: CGRect(x: x - 2.3, y: y - 2.3, width: 4.6, height: 4.6))
            }
        case .undo, .redo:
            if self == .redo {
                c.translateBy(x: 24, y: 0)
                c.scaleBy(x: -1, y: 1)
            }
            line((9, 3), (3, 8.5), (9, 14))
            c.move(to: CGPoint(x: 3, y: 8.5))
            c.addArc(tangent1End: CGPoint(x: 21, y: 8.5), tangent2End: CGPoint(x: 21, y: 20), radius: 9)
            c.addLine(to: CGPoint(x: 21, y: 20))
            c.strokePath()
        case .zoomOut, .zoomIn:
            c.strokeEllipse(in: CGRect(x: 2, y: 2, width: 15.5, height: 15.5))
            line((15.5, 15.5), (22, 22))
            line((6.5, 9.75), (13, 9.75))
            if self == .zoomIn { line((9.75, 6.5), (9.75, 13)) }
        case .fit:
            line((3, 10), (3, 3), (10, 3))
            line((3, 3), (10, 10))
            line((21, 14), (21, 21), (14, 21))
            line((21, 21), (14, 14))
        case .minus, .plus:
            line((4, 12), (20, 12))
            if self == .plus { line((12, 4), (12, 20)) }
        case .copy:
            box(8, 8, 13, 14)
            line((4, 16), (3, 16), (3, 4), (5, 2), (16, 2), (16, 4))
        case .save:
            line((3, 15), (3, 21), (21, 21), (21, 15))
            line((12, 2), (12, 15))
            line((6, 9), (12, 15), (18, 9))
        case .close:
            line((5, 5), (19, 19))
            line((19, 5), (5, 19))
        case .check:
            line((3, 12), (9, 18), (21, 5))
        case .play:
            c.addLines(between: [CGPoint(x: 5, y: 2), CGPoint(x: 22, y: 12), CGPoint(x: 5, y: 22)])
            c.fillPath()
        case .stop:
            box(3, 3, 18, 18, radius: 3, fill: true)
        case .recording:
            dot(12, 12, 7)
        case .busy:
            line((5, 3), (19, 3), (19, 6), (5, 18), (5, 21), (19, 21), (19, 18), (5, 6), (5, 3))
        case .warning:
            line((12, 2.5), (22, 21), (2, 21), (12, 2.5))
            line((12, 10), (12, 14))
            dot(12, 17.5, 1.3)
        case .info:
            c.strokeEllipse(in: CGRect(x: 2, y: 2, width: 20, height: 20))
            dot(12, 7.5, 1.5)
            line((11, 11), (12, 11), (12, 17))
        }
    }
}
