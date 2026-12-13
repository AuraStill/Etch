import AppKit

/// Editor and pinned windows share exactly the same pixel mapping. Crop from
/// the original at high magnification without creating an image-sized view.
@MainActor
final class ImageTileRenderer {
    private let image: CGImage
    private lazy var overview = NativeImage.displayImage(image)

    init(image: CGImage) { self.image = image }

    func draw(in imageRect: CGRect, dirtyRect: CGRect, backingScale: CGFloat) {
        let visible = imageRect.intersection(dirtyRect)
        guard !visible.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        // Use the overview only while it can supply one pixel per backing pixel.
        let source = max(imageRect.width, imageRect.height) * backingScale <= 2048 ? overview : image
        let sx = CGFloat(source.width) / imageRect.width
        let sy = CGFloat(source.height) / imageRect.height
        let sourceRect = CGRect(x: (visible.minX - imageRect.minX) * sx,
                                y: (visible.minY - imageRect.minY) * sy,
                                width: visible.width * sx, height: visible.height * sy)
            .integral.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard let tile = source.cropping(to: sourceRect) else { return }
        let destination = CGRect(x: imageRect.minX + sourceRect.minX / sx,
                                 y: imageRect.minY + sourceRect.minY / sy,
                                 width: sourceRect.width / sx, height: sourceRect.height / sy)
        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: destination.minX, y: destination.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(tile, in: CGRect(origin: .zero, size: destination.size))
        context.restoreGState()
    }
}
