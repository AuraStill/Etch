import AppKit
import CoreText
import Foundation

public struct ImageLayout: Equatable, Sendable {
    public let rect: CGRect
    public let scale: CGFloat

    public init(
        imageWidth: UInt32,
        imageHeight: UInt32,
        in bounds: CGRect,
        inset: CGFloat = 22,
        zoom: CGFloat = 1,
        panOffset: CGPoint = .zero
    ) {
        let available = bounds.insetBy(dx: inset, dy: inset)
        guard imageWidth > 0, imageHeight > 0,
              available.width > 0, available.height > 0
        else {
            rect = .zero
            scale = 1
            return
        }
        let imageSize = CGSize(
            width: CGFloat(imageWidth),
            height: CGFloat(imageHeight)
        )
        let fittedScale = ImageZoomGeometry.fittedScale(
            imageSize: imageSize,
            viewportSize: bounds.size,
            inset: inset
        )
        let zoom = ImageZoomGeometry.clampedZoom(
            zoom,
            fittedScale: fittedScale
        )
        scale = fittedScale * zoom
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        let pan = ImageZoomGeometry.clampedPan(
            panOffset,
            imageSize: imageSize,
            viewportSize: bounds.size,
            inset: inset,
            zoom: zoom
        )
        rect = CGRect(
            x: available.midX - width / 2 + pan.x,
            y: available.midY - height / 2 + pan.y,
            width: width,
            height: height
        )
    }

    public func point(_ value: CGPoint) -> CGPoint {
        CGPoint(
            x: rect.minX + value.x * scale,
            y: rect.minY + value.y * scale
        )
    }

    public func rect(_ value: CGRect) -> CGRect {
        CGRect(
            x: rect.minX + value.minX * scale,
            y: rect.minY + value.minY * scale,
            width: value.width * scale,
            height: value.height * scale
        )
    }

    public func imagePoint(_ value: CGPoint) -> CGPoint {
        CGPoint(
            x: (value.x - rect.minX) / scale,
            y: (value.y - rect.minY) / scale
        )
    }

    public func imageRect(_ value: CGRect) -> CGRect {
        CGRect(
            x: (value.minX - rect.minX) / scale,
            y: (value.minY - rect.minY) / scale,
            width: value.width / scale,
            height: value.height / scale
        )
    }
}

/// 标注渲染引擎：画布实时预览（`draw`）与导出光栅化（`rasterize`）共享同一套
/// CoreGraphics 绘制路径，确保编辑器所见与最终导出像素完全一致。
public enum AnnotationRenderer {
    public static func draw(
        image: EtchImage,
        displayImage: CGImage? = nil,
        document: AnnotationDocument,
        in bounds: CGRect,
        zoom: CGFloat = 1,
        panOffset: CGPoint = .zero,
        selectedID: UUID? = nil,
        preview: Annotation? = nil,
        editingID: UUID? = nil,
        drawImage: Bool = true
    ) -> ImageLayout {
        let layout = ImageLayout(
            imageWidth: document.imageW,
            imageHeight: document.imageH,
            in: bounds,
            zoom: zoom,
            panOffset: panOffset
        )
        guard layout.rect.width > 0, layout.rect.height > 0 else { return layout }
        if drawImage {
            let nsImage = NSImage(
                cgImage: displayImage ?? image.cgImage,
                size: layout.rect.size
            )
            if let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.setShadow(
                    offset: CGSize(width: 0, height: -8),
                    blur: 24,
                    color: NSColor.black.withAlphaComponent(0.2).cgColor
                )
                nsImage.draw(
                    in: layout.rect,
                    from: .zero,
                    operation: .copy,
                    fraction: 1,
                    respectFlipped: true,
                    hints: [.interpolation: NSImageInterpolation.high]
                )
                context.restoreGState()
            } else {
                nsImage.draw(
                    in: layout.rect,
                    from: .zero,
                    operation: .copy,
                    fraction: 1,
                    respectFlipped: true,
                    hints: [.interpolation: NSImageInterpolation.high]
                )
            }
            NSColor.separatorColor.withAlphaComponent(0.35).setStroke()
            let border = NSBezierPath(rect: layout.rect)
            border.lineWidth = 1
            border.stroke()
        }

        var items = drawingItems(document: document, preview: preview)
        // The native text view owns live glyphs until the edit is committed.
        if let editingID, let index = items.firstIndex(where: { $0.id == editingID }) {
            items[index].text = nil
        }
        if let context = NSGraphicsContext.current?.cgContext {
            drawAnnotations(items, image: image, in: layout.rect, context: context)
        }
        if let editingID,
           let item = items.first(where: { $0.id == editingID && $0.kind == .note }),
           let rect = item.rect?.cgRect {
            let box = layout.rect(rect).insetBy(dx: -1.5, dy: -1.5)
            let glow = NSBezierPath(roundedRect: box, xRadius: 11, yRadius: 11)
            glow.lineWidth = 2
            NSColor.controlAccentColor.withAlphaComponent(0.75).setStroke()
            glow.stroke()
        }
        if let selectedID, selectedID != editingID,
           let item = items.first(where: { $0.id == selectedID }) {
            if item.kind == .step, let center = item.circleCenter?.cgPoint {
                let radius = (item.radius ?? 12) * layout.scale + 2
                let point = layout.point(center)
                let ring = NSBezierPath(ovalIn: CGRect(x: point.x - radius, y: point.y - radius,
                                                       width: radius * 2, height: radius * 2))
                NSColor.controlAccentColor.setStroke()
                ring.lineWidth = 1.25
                ring.stroke()
                return layout
            }
            let box = layout.rect(item.kind == .note ? item.bounds : item.bounds.insetBy(dx: -3, dy: -3))
            if item.kind != .note {
                let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
                path.lineWidth = 1.25
                NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
                path.stroke()
            }
            guard [.rect, .mosaic, .note, .highlight].contains(item.kind) else {
                return layout
            }
            let points = [
                CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.midX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY),
                CGPoint(x: box.maxX, y: box.midY),
                CGPoint(x: box.maxX, y: box.maxY),
                CGPoint(x: box.midX, y: box.maxY),
                CGPoint(x: box.minX, y: box.maxY),
                CGPoint(x: box.minX, y: box.midY),
            ]
            for point in points {
                let handle = CGRect(
                    x: point.x - 4,
                    y: point.y - 4,
                    width: 8,
                    height: 8
                )
                NSColor.white.setFill()
                NSBezierPath(roundedRect: handle, xRadius: 2, yRadius: 2).fill()
                NSColor.controlAccentColor.setStroke()
                let outline = NSBezierPath(
                    roundedRect: handle,
                    xRadius: 2,
                    yRadius: 2
                )
                outline.lineWidth = 1.25
                outline.stroke()
            }
        }
        return layout
    }

    /// Orders annotations for live rendering and export. An edit preview has
    /// the same ID as its committed item, so replace it before z-order sorting.
    static func drawingItems(
        document: AnnotationDocument,
        preview: Annotation?
    ) -> [Annotation] {
        var items = document.items
        if let preview {
            if let index = items.firstIndex(where: { $0.id == preview.id }) {
                items[index] = preview
            } else {
                items.append(preview)
            }
        }
        // The normal append-only order is already sorted. Avoid copying
        // large pen paths on every redraw of a zoomed canvas.
        if zip(items, items.dropFirst()).allSatisfy({ $0.common.z <= $1.common.z }) {
            return items
        }
        return items.sorted { $0.common.z < $1.common.z }
    }

    public static func rasterize(
        image: EtchImage,
        document: AnnotationDocument
    ) throws -> EtchImage {
        guard !document.items.isEmpty else { return image }
        let width = Int(image.width)
        let height = Int(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let layout = RGBALayout(width: width, height: height),
              layout.byteCount == image.rgba.count else {
            throw NativeCaptureError.failed("标注图像的像素尺寸无效")
        }
        var pixels = Data(count: layout.byteCount)
        let rendered = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: layout.rowBytes,
                space: CGColorSpace.etchDeviceRGB,
                bitmapInfo: CGBitmapInfo.etchRGBA.rawValue
            ) else { return false }
            context.setBlendMode(.copy)
            context.draw(image.cgImage, in: bounds)
            context.setBlendMode(.normal)
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            drawAnnotations(drawingItems(document: document, preview: nil), image: image, in: bounds, context: context)
            return true
        }
        guard rendered, let result = RustStitcher.makeImage(data: pixels, width: image.width, height: image.height) else {
            throw CocoaError(.featureUnsupported)
        }
        return result
    }

    static func drawAnnotations(
        _ items: [Annotation],
        image: EtchImage,
        in rect: CGRect,
        context: CGContext
    ) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / CGFloat(image.width), y: rect.height / CGFloat(image.height))
        for item in items {
            context.saveGState()
            drawAnnotation(item, image: image, context: context)
            context.restoreGState()
        }
    }

    private static func textFrame(at point: CGPoint, size: CGFloat, inside bounds: CGRect) -> CGRect {
        CGRect(origin: point, size: CGSize(width: 520, height: max(size * 2, 240))).intersection(bounds)
    }

    static func calloutTextFrame(_ item: Annotation, inside bounds: CGRect) -> CGRect {
        guard let anchor = item.textAnchor?.cgPoint else { return .zero }
        if item.kind == .note, let box = item.rect?.cgRect {
            let clippedBox = box.intersection(bounds)
            let rightInset = min(max(0, anchor.x - box.minX), clippedBox.width * 0.25)
            let bottomInset = min(max(0, anchor.y - box.minY), clippedBox.height * 0.25)
            let usable = CGRect(
                x: clippedBox.minX,
                y: clippedBox.minY,
                width: max(0, clippedBox.width - rightInset),
                height: max(0, clippedBox.height - bottomInset)
            )
            return textFrame(at: anchor, size: item.fontSize ?? 19, inside: usable)
        }
        var frame = textFrame(at: anchor, size: item.fontSize ?? 15, inside: bounds)
        if let center = item.circleCenter?.cgPoint, anchor.x < center.x {
            frame.size.width = max(0, min(frame.width, center.x - (item.radius ?? 12) - 4 - anchor.x))
        }
        return frame
    }

    static func stepContains(_ imagePoint: CGPoint, annotation: Annotation, layout: ImageLayout) -> Bool {
        guard let circleCenter = annotation.circleCenter?.cgPoint else { return false }
        let point = layout.point(imagePoint)
        let center = layout.point(circleCenter)
        let tolerance: CGFloat = 9
        let radius = (annotation.radius ?? 12) * layout.scale
        if hypot(point.x - center.x, point.y - center.y) <= radius + tolerance {
            return true
        }
        if let lineEnd = annotation.lineEnd?.cgPoint {
            let end = layout.point(lineEnd)
            let dx = end.x - center.x
            let dy = end.y - center.y
            let lengthSquared = dx * dx + dy * dy
            if lengthSquared > 0 {
                let projection = ((point.x - center.x) * dx + (point.y - center.y) * dy) / lengthSquared
                let t = min(1, max(0, projection))
                if hypot(point.x - center.x - t * dx, point.y - center.y - t * dy) <= tolerance {
                    return true
                }
            }
        }
        guard let text = annotation.text, !text.isEmpty
        else { return false }
        let size = annotation.fontSize ?? 15
        let bounds = CGRect(origin: .zero, size: CGSize(
            width: layout.rect.width / layout.scale, height: layout.rect.height / layout.scale
        ))
        let frame = calloutTextFrame(annotation, inside: bounds)
        guard !frame.isEmpty else { return false }
        let framesetter = textFramesetter(text, size: size, color: annotation.common.color.cgColor)
        let measuredSize = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: 0), nil, frame.size, nil
        )
        let labelBounds = CGRect(origin: frame.origin, size: measuredSize).intersection(frame)
        return layout.rect(labelBounds).insetBy(dx: -tolerance, dy: -tolerance).contains(point)
    }

    private static func drawArrow(
        from: CGPoint, to: CGPoint, stroke: CGFloat, context: CGContext
    ) {
        let distance = hypot(to.x - from.x, to.y - from.y)
        guard distance > 0 else { return }
        context.setLineWidth(stroke)
        context.setLineCap(.round)
        context.move(to: from)
        context.addLine(to: to)
        context.strokePath()
        let angle = atan2(to.y - from.y, to.x - from.x)
        let head = min(distance, max(9, stroke * 3.6))
        context.move(to: to)
        for offset in [-CGFloat.pi / 6, CGFloat.pi / 6] {
            context.addLine(to: CGPoint(
                x: to.x - cos(angle + offset) * head,
                y: to.y - sin(angle + offset) * head
            ))
        }
        context.closePath()
        context.fillPath()
    }

    private static func drawAnnotation(
        _ item: Annotation,
        image: EtchImage,
        context: CGContext
    ) {
        let ink = item.common.color
        let color = ink.cgColor.copy(alpha: 1) ?? ink.cgColor
        let opacity = item.common.opacity * CGFloat(ink.a) / 255
        let grouped = opacity < 1 && item.kind != .mosaic
        if grouped {
            context.setAlpha(opacity)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer { if grouped { context.endTransparencyLayer() } }
        let bounds = CGRect(origin: .zero, size: image.pixelSize)
        context.setStrokeColor(color)
        context.setFillColor(color)
        switch item.kind {
        case .rect:
            guard let rect = item.rect?.cgRect else { return }
            context.setLineWidth(item.stroke ?? 3)
            context.stroke(rect)
        case .arrow:
            guard let from = item.from?.cgPoint, let to = item.to?.cgPoint else { return }
            drawArrow(from: from, to: to, stroke: item.stroke ?? 3, context: context)
        case .pen, .marker:
            guard let points = item.points, points.count > 1 else { return }
            context.setLineWidth(item.stroke ?? 3)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.move(to: points[0].cgPoint)
            for point in points.dropFirst() {
                context.addLine(to: point.cgPoint)
            }
            context.strokePath()
        case .highlight:
            let maskColor = CGColor(
                colorSpace: CGColorSpace.etchDeviceRGB,
                components: [0.04, 0.04, 0.04, item.maskOpacity ?? 0.48]
            ) ?? CGColor(gray: 0.04, alpha: item.maskOpacity ?? 0.48)
            context.setFillColor(maskColor)
            let full = CGRect(
                x: 0,
                y: 0,
                width: Int(image.width),
                height: Int(image.height)
            )
            for area in item.areas ?? [] {
                context.addRect(full)
                context.addRect(area.cgRect)
                context.clip(using: .evenOdd)
            }
            context.fill(full)
        case .mosaic:
            guard let rect = item.rect?.cgRect,
                  let crop = image.cgImage.cropping(to: rect)
            else { return }
            context.saveGState()
            context.addRect(rect)
            context.clip()
            context.interpolationQuality = .none
            let sampleWidth = max(1, Int(rect.width / CGFloat(max(2, item.block ?? 12))))
            let sampleHeight = max(1, Int(rect.height / CGFloat(max(2, item.block ?? 12))))
            if let small = CGContext(
                data: nil,
                width: sampleWidth,
                height: sampleHeight,
                bitsPerComponent: 8,
                bytesPerRow: sampleWidth * 4,
                space: CGColorSpace.etchDeviceRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                small.interpolationQuality = .low
                small.draw(
                    crop,
                    in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight)
                )
                if let image = small.makeImage() {
                    context.translateBy(x: rect.minX, y: rect.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                }
            }
            context.restoreGState()
        case .note:
            guard let rect = item.rect?.cgRect else { return }
            let radius: CGFloat = min(10, min(rect.width, rect.height) / 4)
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            let noteFill = CGColor(srgbRed: 0.08 + CGFloat(ink.r) / 255 * 0.09,
                                   green: 0.09 + CGFloat(ink.g) / 255 * 0.09,
                                   blue: 0.11 + CGFloat(ink.b) / 255 * 0.09, alpha: 0.94)
            context.setFillColor(noteFill)
            context.addPath(path)
            context.fillPath()
            if rect.width > 4 && rect.height > 4 {
                context.saveGState()
                context.addPath(path)
                context.clip()
                context.setStrokeColor(CGColor(gray: 1, alpha: 0.12))
                context.setLineWidth(1)
                context.move(to: CGPoint(x: rect.minX, y: rect.minY + 0.5))
                context.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + 0.5))
                context.strokePath()
                context.restoreGState()
            }
            context.addPath(path)
            context.setLineWidth(1.5)
            context.strokePath()
            if let tip = item.arrowTip?.cgPoint, item.lineEnd != nil || !rect.contains(tip) {
                context.setFillColor(color)
                let edge = item.lineEnd?.cgPoint ?? CGPoint(x: min(rect.maxX, max(rect.minX, tip.x)),
                                   y: min(rect.maxY, max(rect.minY, tip.y)))
                drawArrow(from: edge, to: tip, stroke: 1.5, context: context)
            }
            if let text = item.text {
                let size = item.fontSize ?? 19
                drawText(
                    text, in: calloutTextFrame(item, inside: bounds),
                    size: size, color: CGColor(gray: 1, alpha: 1), context: context
                )
            }
        case .step:
            guard let center = item.circleCenter?.cgPoint else { return }
            let radius = item.radius ?? 12
            if let end = item.lineEnd?.cgPoint {
                drawArrow(from: center, to: end, stroke: 1.5, context: context)
            }
            let badge = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.fillEllipse(in: badge)
            let number = "\(item.order ?? 1)"
            let numberSize = radius * (number.count > 2 ? 0.8 : 1)
            drawText(
                number, in: badge, size: numberSize, color: ink.contrastingLabel,
                centered: true, context: context
            )
            if let text = item.text {
                let size = item.fontSize ?? 15
                drawText(text, in: calloutTextFrame(item, inside: bounds), size: size, color: color, context: context)
            }
        case .text:
            if let anchor = item.anchor?.cgPoint {
                let size = item.fontSize ?? 18
                drawText(
                    item.text ?? "", in: textFrame(at: anchor, size: size, inside: bounds),
                    size: size, color: color, context: context
                )
            }
        case .select:
            break
        }
    }

    static func textSize(_ text: String, size: CGFloat) -> CGSize {
        let setter = textFramesetter(text, size: size, color: CGColor(gray: 0, alpha: 1))
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: 0, length: 0), nil, CGSize(width: 520, height: 240), nil)
        return CGSize(width: max(size, ceil(fit.width)), height: max(size, ceil(fit.height)))
    }

    private static func textFramesetter(
        _ text: String, size: CGFloat, color: CGColor
    ) -> CTFramesetter {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        return CTFramesetterCreateWithAttributedString(attributed)
    }

    private static func drawText(
        _ text: String, in frame: CGRect, size: CGFloat, color: CGColor,
        centered: Bool = false, context: CGContext
    ) {
        guard !text.isEmpty, !frame.isEmpty else { return }
        let framesetter = textFramesetter(text, size: size, color: color)
        var rect = frame
        if centered {
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter, CFRange(location: 0, length: 0), nil, frame.size, nil
            )
            rect.origin.x += max(0, (rect.width - measured.width) / 2)
            rect.origin.y += max(0, (rect.height - measured.height) / 2)
            rect.size.width = max(0, frame.maxX - rect.minX)
            rect.size.height = max(0, frame.maxY - rect.minY)
        }
        context.saveGState()
        context.clip(to: frame)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        let path = CGPath(rect: CGRect(origin: .zero, size: rect.size), transform: nil)
        let textFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(textFrame, context)
        context.restoreGState()
    }

}

public extension Annotation {
    var bounds: CGRect {
        switch kind {
        case .rect, .mosaic, .note:
            return rect?.cgRect ?? .zero
        case .arrow:
            guard let from = from?.cgPoint, let to = to?.cgPoint else { return .zero }
            return CGRect(
                x: min(from.x, to.x),
                y: min(from.y, to.y),
                width: abs(to.x - from.x),
                height: abs(to.y - from.y)
            ).insetBy(dx: -10, dy: -10)
        case .pen, .marker:
            let points = (points ?? []).map(\.cgPoint)
            guard let first = points.first else { return .zero }
            return points.dropFirst().reduce(
                CGRect(x: first.x, y: first.y, width: 1, height: 1)
            ) { result, point in
                result.union(CGRect(x: point.x, y: point.y, width: 1, height: 1))
            }.insetBy(dx: -10, dy: -10)
        case .text:
            guard let anchor = anchor?.cgPoint else { return .zero }
            return CGRect(origin: anchor, size: AnnotationRenderer.textSize(text ?? "", size: fontSize ?? 18))
        case .step:
            guard let center = circleCenter?.cgPoint else { return .zero }
            let radius = (radius ?? 12) + 14
            var hit = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            if let end = lineEnd?.cgPoint {
                hit = hit.union(
                    CGRect(x: end.x, y: end.y, width: 1, height: 1)
                        .insetBy(dx: -18, dy: -18)
                )
            }
            if let anchor = textAnchor?.cgPoint, let text, !text.isEmpty {
                let size = fontSize ?? 15
                hit = hit.union(CGRect(
                    x: anchor.x,
                    y: anchor.y,
                    width: max(36, CGFloat(text.count) * size * 0.58),
                    height: size * 1.7
                ).insetBy(dx: -8, dy: -8))
            }
            return hit
        case .highlight:
            return (areas ?? []).dropFirst().reduce(areas?.first?.cgRect ?? .zero) {
                $0.union($1.cgRect)
            }
        case .select:
            return .zero
        }
    }

    func translated(dx: CGFloat, dy: CGFloat) -> Annotation {
        var copy = self
        if let rect = copy.rect {
            copy.rect = EtchRect(
                x: rect.x + dx,
                y: rect.y + dy,
                w: rect.w,
                h: rect.h
            )
        }
        copy.anchor = copy.anchor.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.arrowTip = copy.arrowTip.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.textAnchor = copy.textAnchor.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.circleCenter = copy.circleCenter.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.lineEnd = copy.lineEnd.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.from = copy.from.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.to = copy.to.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.points = copy.points?.map {
            EtchPoint(x: $0.x + dx, y: $0.y + dy)
        }
        copy.areas = copy.areas?.map {
            EtchRect(x: $0.x + dx, y: $0.y + dy, w: $0.w, h: $0.h)
        }
        return copy
    }
}
