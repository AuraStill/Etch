import AppKit

/// Manages the floating HUD displayed during a scroll-capture session.
@MainActor
final class ScrollHUDController: NSObject {
    var onToggleAutoScroll: (() -> Void)?
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?

    private var panel: NSPanel?
    private var selectionBorderWindow: NSWindow?
    private weak var view: ScrollHUDView?
    private(set) var state = ScrollPresentation()

    func show(targetPID: pid_t?, selectionRect: CGRect) {
        hide()
        NSApplication.shared.unhideWithoutActivation()
        let targetName = targetPID.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "页面"
        let selection = NativeImage.appKitRect(fromQuartz: selectionRect)
        let screens = NSScreen.screens
        let screen = screens.first { $0.frame.contains(CGPoint(x: selection.midX, y: selection.midY)) }
            ?? NativeImage.screenUnderMouse()
        let visible = screen?.visibleFrame ?? CGRect(origin: .zero, size: ScrollHUDLayout.fullSize)
        let placement = ScrollHUDLayout.place(
            selection: selection,
            visible: visible,
            otherDisplays: screens.filter { $0 != screen }.map(\.visibleFrame)
        )

        state.start()
        let panel = NSPanel(
            contentRect: placement.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        // Do NOT set sharingType = .none: Etch's own ScreenCaptureKit pipelines
        // already exclude this process or capture only the target window, while
        // .none hides the HUD completely over remote desktop / screen sharing.
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = ScrollHUDView(size: placement.frame.size, showsPreview: placement.showsPreview, targetName: targetName)
        root.auto.target = self
        root.auto.action = #selector(handleToggleAutoScroll)
        root.done.target = self
        root.done.action = #selector(handleFinish)
        root.cancel.target = self
        root.cancel.action = #selector(handleCancel)
        root.render(state, previous: ScrollPresentation())
        view = root
        panel.contentView = root
        panel.setFrame(placement.frame, display: false)
        showSelectionBorder(around: selection)
        EtchDesign.reveal(panel, activate: false)
        self.panel = panel
    }

    func hide() {
        selectionBorderWindow?.close()
        selectionBorderWindow = nil
        panel?.close()
        panel = nil
        view = nil
        state = ScrollPresentation()
    }

    private func send(_ event: ScrollPresentation.Event) {
        let old = state
        state.receive(event)
        if old != state { view?.render(state, previous: old) }
    }

    func markFinishing() { send(.finish) }
    func markScrollActivity() { send(.activity) }
    func setAutoScrolling(_ active: Bool) { send(.automatic(active)) }
    func updateNotice(_ message: String, warning: Bool) { send(.notice(message, warning: warning)) }
    func updateProgress(accepted: Int, fallback: Int) { send(.progress(accepted: accepted, fallback: fallback)) }
    func updatePreview(_ image: EtchImage, outputHeight: UInt32) {
        guard case .capturing = state.phase else { return }
        view?.updateImage(image)
        send(.height(outputHeight))
    }

    private func showSelectionBorder(around selection: CGRect) {
        guard selection.width >= 2, selection.height >= 2 else { return }
        // Draw the active-capture outline strictly outside the capture rect so
        // it never covers captured pixels on any fallback capture path.
        let margin: CGFloat = 4
        let borderFrame = selection.insetBy(dx: -margin, dy: -margin)
        let window = NSWindow(
            contentRect: borderFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let borderView = ScrollRegionBorderView(
            frame: NSRect(origin: .zero, size: borderFrame.size)
        )
        window.contentView = borderView
        window.setFrame(borderFrame, display: true)
        window.orderFrontRegardless()
        selectionBorderWindow = window
    }

    @objc private func handleToggleAutoScroll() { onToggleAutoScroll?() }
    @objc private func handleFinish() { onFinish?() }
    @objc private func handleCancel() { onCancel?() }
}

private final class ScrollRegionBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let outer = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 4, yRadius: 4)
        outer.lineWidth = 2.5
        NSColor(srgbRed: 0.10, green: 0.54, blue: 1.0, alpha: 0.92).setStroke()
        outer.stroke()

        let inner = NSBezierPath(roundedRect: bounds.insetBy(dx: 3.0, dy: 3.0), xRadius: 3, yRadius: 3)
        inner.lineWidth = 1.0
        NSColor.white.withAlphaComponent(0.72).setStroke()
        inner.stroke()
    }
}
