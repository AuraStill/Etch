import AppKit

final class EditorAnnotationOverlayView: NSView {
    weak var canvas: EditorCanvasView?

    /// AnnotationRenderer and EditorCanvasView both use top-left coordinates.
    /// The overlay must use that same orientation or a drag preview is drawn
    /// away from the pointer even when imagePoint conversion is correct.
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        canvas?.drawAnnotations(in: dirtyRect)
    }
}
