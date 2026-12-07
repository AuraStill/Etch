import AppKit

/// Manages the floating HUD displayed during a scroll-capture session.
@MainActor
final class ScrollHUDController: NSObject {
    var onToggleAutoScroll: (() -> Void)?
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?

    private var panel: NSPanel?
    private var selectionBorderWindow: NSWindow?
    private weak var statusLabel: NSTextField?
    private weak var noticeLabel: NSTextField?
    private weak var previewView: NSImageView?
    private weak var autoScrollButton: NSButton?
    private weak var doneButton: NSButton?
    private weak var cancelButton: NSButton?
    private var targetName = "页面"
    private var stickyWarning: String?
    private var isAutoScrolling = false
    private var hasActivity = false
    private var isFinishing = false

    func show(targetPID: pid_t?, selectionRect: CGRect) {
        hide()
        NSApplication.shared.unhideWithoutActivation()
        if let targetPID,
           let application = NSRunningApplication(processIdentifier: targetPID),
           let name = application.localizedName {
            targetName = name
        } else {
            targetName = "页面"
        }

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

        isAutoScrolling = false
        hasActivity = false
        isFinishing = false
        let width = placement.frame.width
        let height = placement.frame.height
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

        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.material = .hudWindow
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 18
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let liveDot = NSView(frame: NSRect(x: 16, y: height - 31, width: 8, height: 8))
        liveDot.wantsLayer = true
        liveDot.layer?.cornerRadius = 4
        liveDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        root.addSubview(liveDot)

        let label = NSTextField(labelWithString: "\(targetName) · 准备长截图")
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = .white
        label.frame = NSRect(x: 32, y: height - 36, width: width - 44, height: 20)
        root.addSubview(label)
        statusLabel = label

        let notice = NSTextField(wrappingLabelWithString: "滚动选区中的内容，或使用自动滚动。")
        notice.font = .systemFont(ofSize: 11)
        notice.textColor = .white.withAlphaComponent(0.84)
        notice.maximumNumberOfLines = 3
        notice.frame = NSRect(x: 14, y: 51, width: width - 28, height: 42)
        root.addSubview(notice)
        noticeLabel = notice

        let preview = NSImageView(
            frame: NSRect(x: 12, y: 104, width: width - 24, height: max(0, height - 155))
        )
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.imageAlignment = .alignCenter
        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        preview.layer?.cornerRadius = 12
        preview.layer?.masksToBounds = true
        preview.layer?.borderWidth = 1
        preview.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        preview.isHidden = !placement.showsPreview
        root.addSubview(preview)
        previewView = preview

        let auto = makeButton(title: "自动滚动", symbol: "play.fill", action: #selector(handleToggleAutoScroll))
        auto.frame = NSRect(x: 12, y: 13, width: 112, height: 32)
        root.addSubview(auto)
        autoScrollButton = auto

        let done = makeButton(
            title: "完成",
            symbol: "checkmark",
            action: #selector(handleFinish),
            accented: true
        )
        done.frame = NSRect(x: 132, y: 13, width: 72, height: 32)
        root.addSubview(done)
        doneButton = done

        let cancel = makeButton(title: "取消", symbol: "xmark", action: #selector(handleCancel))
        cancel.frame = NSRect(x: 212, y: 13, width: 68, height: 32)
        root.addSubview(cancel)
        cancelButton = cancel

        panel.contentView = root
        panel.setFrame(placement.frame, display: false)
        showSelectionBorder(around: selection)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        selectionBorderWindow?.close()
        selectionBorderWindow = nil
        panel?.close()
        panel = nil
        statusLabel = nil
        previewView = nil
        autoScrollButton = nil
        doneButton = nil
        cancelButton = nil
        noticeLabel = nil
        stickyWarning = nil
        isAutoScrolling = false
        hasActivity = false
        isFinishing = false
    }

    func markFinishing() {
        isFinishing = true
        statusLabel?.stringValue = "\(targetName) · 正在整理长截图…"
        noticeLabel?.stringValue = "正在等待页面停止并整理长图…"
        autoScrollButton?.isEnabled = false
        doneButton?.isEnabled = false
        cancelButton?.isEnabled = false
    }

    func updateProgress(accepted: Int, fallback: Int) {
        guard !isFinishing else { return }
        if accepted > 0 {
            statusLabel?.stringValue = "\(targetName) · 已拼接 \(accepted) 帧"
        } else if hasActivity {
            statusLabel?.stringValue = "\(targetName) · 已检测到滚动，正在对齐"
        } else if fallback > 0 {
            statusLabel?.stringValue = "\(targetName) · 兼容采集"
        } else {
            statusLabel?.stringValue = "\(targetName) · 等待滚动"
        }
    }

    func updatePreview(_ image: EtchImage, outputHeight: UInt32) {
        previewView?.image = NSImage(
            cgImage: image.cgImage,
            size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height))
        )
        guard !isFinishing else { return }
        statusLabel?.stringValue = "\(targetName) · \(outputHeight) px"
    }

    func markScrollActivity() {
        hasActivity = true
        guard !isFinishing else { return }
        statusLabel?.stringValue = "\(targetName) · 已检测到滚动，正在对齐"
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

    func setAutoScrolling(_ active: Bool) {
        isAutoScrolling = active
        autoScrollButton?.title = active ? "停止滚动" : "自动滚动"
        autoScrollButton?.bezelColor = active ? .systemOrange : nil
        autoScrollButton?.image = NSImage(
            systemSymbolName: active ? "stop.fill" : "play.fill",
            accessibilityDescription: active ? "停止自动滚动" : "自动滚动"
        )
    }

    func updateNotice(_ message: String, warning: Bool) {
        if warning { stickyWarning = message }
        let notice = stickyWarning ?? message
        noticeLabel?.stringValue = notice
        noticeLabel?.toolTip = notice
    }

    private func makeButton(
        title: String,
        symbol: String,
        action: Selector,
        accented: Bool = false
    ) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .texturedRounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11.5, weight: .semibold)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.bezelColor = accented ? .controlAccentColor : nil
        button.contentTintColor = .white
        return button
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
