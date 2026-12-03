import AppKit

final class EditorBaseImageView: NSView {
    private let image: CGImage
    private lazy var overview = NativeImage.displayImage(image)
    private(set) var imageRect: CGRect = .zero

    override var isFlipped: Bool { true }

    init(image: CGImage) {
        self.image = image
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(imageRect: CGRect, viewport: CGRect) {
        if frame != viewport { frame = viewport }
        guard self.imageRect != imageRect else { return }
        self.imageRect = imageRect
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let visible = imageRect.intersection(bounds).intersection(dirtyRect)
        guard !visible.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        // Use the overview only while it can supply one pixel per backing pixel.
        let backingScale = window?.backingScaleFactor ?? 1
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
        context.setShadow(
            offset: CGSize(width: 0, height: -6),
            blur: 22,
            color: NSColor.black.withAlphaComponent(0.24).cgColor
        )
        context.setFillColor(NSColor.black.withAlphaComponent(0.01).cgColor)
        context.fill(imageRect)
        context.restoreGState()

        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: destination.minX, y: destination.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(tile, in: CGRect(origin: .zero, size: destination.size))
        context.restoreGState()
        NSColor.separatorColor.withAlphaComponent(0.55).setStroke()
        let border = NSBezierPath(rect: imageRect.insetBy(dx: -0.5, dy: -0.5))
        border.lineWidth = 1
        border.stroke()
    }
}
