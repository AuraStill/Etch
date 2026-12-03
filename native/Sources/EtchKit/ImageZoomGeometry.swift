import CoreGraphics
import Foundation

enum ImageZoomGeometry {
    static let minimumZoom: CGFloat = 1
    static let preferredMaximumZoom: CGFloat = 8
    static let hardMaximumZoom: CGFloat = 32
    static let editorInset: CGFloat = 22
    static let zoomStep: CGFloat = 1.25

    static func fittedScale(
        imageSize: CGSize,
        viewportSize: CGSize,
        inset: CGFloat
    ) -> CGFloat {
        let availableWidth = max(0, viewportSize.width - inset * 2)
        let availableHeight = max(0, viewportSize.height - inset * 2)
        guard imageSize.width > 0, imageSize.height > 0,
              availableWidth > 0, availableHeight > 0
        else {
            return 0
        }
        return min(
            1,
            availableWidth / imageSize.width,
            availableHeight / imageSize.height
        )
    }

    /// Zoom is relative to the fitted image. Long captures therefore need a
    /// larger ceiling than ordinary screenshots to reach a readable scale.
    static func maximumZoom(fittedScale: CGFloat) -> CGFloat {
        guard fittedScale.isFinite, fittedScale > 0 else {
            return preferredMaximumZoom
        }
        return min(
            hardMaximumZoom,
            max(preferredMaximumZoom, 1 / fittedScale)
        )
    }

    static func clampedZoom(
        _ value: CGFloat,
        fittedScale: CGFloat = 1
    ) -> CGFloat {
        guard value.isFinite else { return minimumZoom }
        return min(
            max(value, minimumZoom),
            maximumZoom(fittedScale: fittedScale)
        )
    }

    static func scrollZoomFactor(
        deltaY: CGFloat,
        hasPreciseDeltas: Bool
    ) -> CGFloat {
        guard deltaY.isFinite else { return 1 }
        let sensitivity: CGFloat = hasPreciseDeltas ? 0.01 : 0.08
        return exp(-deltaY * sensitivity)
    }

    static func panOffset(
        anchoring imagePoint: CGPoint,
        at viewPoint: CGPoint,
        imageSize: CGSize,
        viewportSize: CGSize,
        inset: CGFloat = editorInset,
        zoom: CGFloat
    ) -> CGPoint {
        let fittedScale = fittedScale(
            imageSize: imageSize,
            viewportSize: viewportSize,
            inset: inset
        )
        let scale = fittedScale * clampedZoom(
            zoom,
            fittedScale: fittedScale
        )
        let scaledSize = CGSize(
            width: imageSize.width * scale,
            height: imageSize.height * scale
        )
        let centeredOrigin = CGPoint(
            x: (viewportSize.width - scaledSize.width) / 2,
            y: (viewportSize.height - scaledSize.height) / 2
        )
        let desiredOrigin = CGPoint(
            x: viewPoint.x - imagePoint.x * scale,
            y: viewPoint.y - imagePoint.y * scale
        )
        let raw = CGPoint(
            x: desiredOrigin.x - centeredOrigin.x,
            y: desiredOrigin.y - centeredOrigin.y
        )
        let limitX = max(0, (scaledSize.width - viewportSize.width + inset * 2) / 2)
        let limitY = max(0, (scaledSize.height - viewportSize.height + inset * 2) / 2)
        return CGPoint(
            x: min(max(raw.x, -limitX), limitX),
            y: min(max(raw.y, -limitY), limitY)
        )
    }

    static func clampedPan(
        _ pan: CGPoint,
        imageSize: CGSize,
        viewportSize: CGSize,
        inset: CGFloat = editorInset,
        zoom: CGFloat
    ) -> CGPoint {
        panOffset(
            anchoring: CGPoint(x: imageSize.width / 2, y: imageSize.height / 2),
            at: CGPoint(
                x: viewportSize.width / 2 + pan.x,
                y: viewportSize.height / 2 + pan.y
            ),
            imageSize: imageSize,
            viewportSize: viewportSize,
            inset: inset,
            zoom: zoom
        )
    }
}

/// Shared viewport state for every image surface that supports zooming.
/// Drawing code supplies its current bounds; gesture code only changes zoom or
/// pan, which keeps annotation editing and pinned windows consistent.
final class ImageViewportState {
    let imageSize: CGSize
    let inset: CGFloat
    private(set) var zoom: CGFloat = ImageZoomGeometry.minimumZoom
    private(set) var panOffset: CGPoint = .zero

    init(imageSize: CGSize, inset: CGFloat) {
        self.imageSize = imageSize
        self.inset = inset
    }

    func layout(in bounds: CGRect) -> ImageLayout {
        ImageLayout(
            imageWidth: UInt32(max(0, imageSize.width.rounded())),
            imageHeight: UInt32(max(0, imageSize.height.rounded())),
            in: bounds,
            inset: inset,
            zoom: zoom,
            panOffset: panOffset
        )
    }

    func displayedZoomPercent(in bounds: CGRect) -> Int {
        Int(max(0, (layout(in: bounds).scale * 100).rounded()))
    }

    @discardableResult
    func setZoom(
        _ value: CGFloat,
        anchoring point: CGPoint,
        in bounds: CGRect
    ) -> Bool {
        let current = layout(in: bounds)
        guard current.rect.width > 0 else { return false }
        let fit = ImageZoomGeometry.fittedScale(
            imageSize: imageSize,
            viewportSize: bounds.size,
            inset: inset
        )
        let next = ImageZoomGeometry.clampedZoom(value, fittedScale: fit)
        guard abs(next - zoom) > 0.0001 else { return false }

        if next <= ImageZoomGeometry.minimumZoom + 0.0001 {
            zoom = ImageZoomGeometry.minimumZoom
            panOffset = .zero
        } else {
            let anchor = current.imagePoint(point)
            panOffset = ImageZoomGeometry.panOffset(
                anchoring: anchor,
                at: point,
                imageSize: imageSize,
                viewportSize: bounds.size,
                inset: inset,
                zoom: next
            )
            zoom = next
        }
        return true
    }

    @discardableResult
    func zoom(by factor: CGFloat, anchoring point: CGPoint, in bounds: CGRect) -> Bool {
        guard factor.isFinite, factor > 0 else { return false }
        return setZoom(zoom * factor, anchoring: point, in: bounds)
    }

    @discardableResult
    func setPan(_ value: CGPoint, in bounds: CGRect) -> Bool {
        let next = ImageZoomGeometry.clampedPan(
            value,
            imageSize: imageSize,
            viewportSize: bounds.size,
            inset: inset,
            zoom: zoom
        )
        guard hypot(next.x - panOffset.x, next.y - panOffset.y) > 0.0001 else {
            return false
        }
        panOffset = next
        return true
    }

    @discardableResult
    func pan(by delta: CGPoint, in bounds: CGRect) -> Bool {
        setPan(
            CGPoint(
                x: panOffset.x + delta.x,
                y: panOffset.y + delta.y
            ),
            in: bounds
        )
    }

    func zoomToFit() -> Bool {
        guard zoom != ImageZoomGeometry.minimumZoom || panOffset != .zero else {
            return false
        }
        zoom = ImageZoomGeometry.minimumZoom
        panOffset = .zero
        return true
    }
}
