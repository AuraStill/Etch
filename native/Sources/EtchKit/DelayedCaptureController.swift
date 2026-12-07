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

        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 214, height: 54))
        root.material = .hudWindow
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 16
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let badge = NSTextField(labelWithString: "\(remainingSeconds)")
        badge.font = .monospacedDigitSystemFont(ofSize: 15, weight: .bold)
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        badge.layer?.cornerRadius = 14
        badge.frame = NSRect(x: 12, y: 13, width: 28, height: 28)
        root.addSubview(badge)

        let label = NSTextField(labelWithString: "秒后开始截图")
        label.textColor = .white
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.alignment = .left
        label.frame = NSRect(x: 48, y: 17, width: 102, height: 20)
        root.addSubview(label)

        let cancel = NSButton(title: "取消", target: self, action: #selector(handleCancel))
        cancel.bezelStyle = .texturedRounded
        cancel.controlSize = .small
        cancel.contentTintColor = .white
        cancel.frame = NSRect(x: 154, y: 13, width: 48, height: 28)
        root.addSubview(cancel)

        panel.contentView = root
        let screen = NativeImage.screenUnderMouse()?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: screen.midX - 107, y: screen.maxY - 94))
        panel.orderFrontRegardless()
        self.panel = panel

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] activeTimer in
            Task { @MainActor [weak self] in
                guard let self, self.timer === activeTimer else {
                    activeTimer.invalidate()
                    return
                }
                self.remainingSeconds -= 1
                if self.remainingSeconds > 0 {
                    badge.stringValue = "\(self.remainingSeconds)"
                } else {
                    badge.stringValue = "✓"
                    label.stringValue = "开始截图"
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

    @objc private func handleCancel() {
        clear()
        onCancel?()
    }
}
