import AppKit

/// A new copy or capture invalidates both the resize result and its close timer.
@MainActor
final class QuickPreviewController {
    private var current: PinWindowController?
    private var work: Task<Void, Never>?

    func cancel() {
        work?.cancel()
        work = nil
        current?.close()
        current = nil
    }

    func show(_ image: EtchImage) {
        cancel()
        let scale = min(1, 360 / CGFloat(image.width), 240 / CGFloat(image.height))
        let targetWidth = max(1, UInt32((CGFloat(image.width) * scale).rounded()))
        let targetHeight = max(1, UInt32((CGFloat(image.height) * scale).rounded()))
        work = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                NativeImage.resized(image, width: targetWidth, height: targetHeight)
            }.value
            guard !Task.isCancelled, let thumbnail = result else { return }
            self?.presentQuickPreview(thumbnail)
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    private func presentQuickPreview(_ thumbnail: EtchImage) {
        let preview = PinWindowController(image: thumbnail)
        current = preview
        if let window = preview.window,
           let visible = NativeImage.screenUnderMouse()?.visibleFrame {
            window.setFrameOrigin(
                NSPoint(
                    x: visible.maxX - window.frame.width - 24,
                    y: visible.minY + 24
                )
            )
        }
        if let window = preview.window { EtchDesign.reveal(window, activate: false) }
    }
}
