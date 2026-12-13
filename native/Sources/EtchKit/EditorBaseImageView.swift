import AppKit

final class EditorBaseImageView: NSView {
    private let renderer: ImageTileRenderer
    private(set) var imageRect: CGRect = .zero

    override var isFlipped: Bool { true }

    init(image: CGImage) {
        renderer = ImageTileRenderer(image: image)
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
        guard imageRect.intersects(dirtyRect), let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -6),
            blur: 12,
            color: NSColor.black.withAlphaComponent(0.24).cgColor
        )
        // Keep translucent screenshot pixels intact while drawing the shadow.
        context.addRect(bounds)
        context.addRect(imageRect)
        context.clip(using: .evenOdd)
        context.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        context.fill(imageRect)
        context.restoreGState()

        renderer.draw(in: imageRect, dirtyRect: bounds.intersection(dirtyRect),
                      backingScale: window?.backingScaleFactor ?? 1)
        NSColor.separatorColor.setStroke()
        let border = NSBezierPath(rect: imageRect.insetBy(dx: -0.5, dy: -0.5))
        border.lineWidth = 0.5
        border.stroke()
    }
}
