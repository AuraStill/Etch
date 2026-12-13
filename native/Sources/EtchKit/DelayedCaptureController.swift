import AppKit

/// Manages the floating translucent glass countdown HUD before a delayed screenshot begins.
@MainActor
final class DelayedCaptureController: NSObject {
    var onFire: (() -> Void)?
    var onCancel: (() -> Void)?

    var isActive: Bool { timer != nil }

    private var panel: NSPanel?
    private var timer: Timer?
    private var remainingSeconds = 3

    func start(seconds: Int = 3) {
        guard timer == nil else { return }
        remainingSeconds = max(1, seconds)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 214, height: 54),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = EtchPanelView(frame: NSRect(x: 0, y: 0, width: 214, height: 54))

        let badge = NSTextField(labelWithString: "\(remainingSeconds)")
        badge.font = .monospacedDigitSystemFont(ofSize: 15, weight: .bold)
        badge.textColor = .white
        badge.alignment = .center
        let circle = NSView(frame: NSRect(x: 12, y: 13, width: 28, height: 28))
        circle.wantsLayer = true
        circle.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        circle.layer?.cornerRadius = 14
        let height = ceil(badge.intrinsicContentSize.height)
        badge.frame = NSRect(x: 0, y: floor((28 - height) / 2), width: 28, height: height)
        circle.addSubview(badge)
        root.addSubview(circle)

        let label = NSTextField(labelWithString: "秒后开始截图")
        label.textColor = .labelColor
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.alignment = .left
        label.frame = NSRect(x: 48, y: 17, width: 102, height: 20)
        root.addSubview(label)

        let cancel = EtchActionButton(title: "取消", target: self, action: #selector(self.cancel))
        cancel.style = .secondary
        cancel.controlSize = .small
        cancel.frame = NSRect(x: 154, y: 13, width: 48, height: 28)
        root.addSubview(cancel)

        panel.contentView = root
        let screen = NativeImage.screenUnderMouse()?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: screen.midX - 107, y: screen.maxY - 94))
        EtchDesign.reveal(panel, activate: false)
        self.panel = panel

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] activeTimer in
            // This timer is installed on the main run loop. Process the tick
            // synchronously so cancellation cannot enqueue a stale countdown.
            guard activeTimer.isValid, let self else {
                activeTimer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                self.remainingSeconds -= 1
                if self.remainingSeconds > 0 {
                    badge.stringValue = "\(self.remainingSeconds)"
                } else {
                    self.clear()
                    self.onFire?()
                }
            }
        }
    }

    func clear() {
        timer?.invalidate()
        timer = nil
        panel?.close()
        panel = nil
    }

    @objc func cancel() {
        guard isActive else { return }
        clear()
        onCancel?()
    }
}
