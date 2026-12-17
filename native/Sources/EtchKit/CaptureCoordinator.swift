import AppKit
import Foundation

public enum CaptureIntent: Sendable {
    case normal
    case scroll
}

public struct CaptureOutput: @unchecked Sendable {
    public let image: EtchImage
    public let warning: String?
}

private final class OverlayWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 截图采集流程协调器：负责屏幕权限校验、即时弹出选区覆盖层、抓取覆盖层下方冻结画面，
/// 并在用户确认后分发至普通裁切输出或 `ScrollCaptureSession` 滚动长截图会话。
@MainActor
public final class CaptureCoordinator {
    struct DisplayGeometry: Sendable {
        let appKitFrame: CGRect
        let quartzFrame: CGRect

        /// Project the actual clipped raster edges, including partial points.
        /// Computing each edge independently keeps the far edge on the display.
        func selection(_ pixels: CGRect, in raster: CGSize) -> CGRect {
            let x = { (p: CGFloat) in self.quartzFrame.minX + p / raster.width * self.quartzFrame.width }
            let y = { (p: CGFloat) in self.quartzFrame.minY + p / raster.height * self.quartzFrame.height }
            return CGRect(x: x(pixels.minX), y: y(pixels.minY),
                          width: x(pixels.maxX) - x(pixels.minX),
                          height: y(pixels.maxY) - y(pixels.minY))
        }
    }

    public var onWillCapture: (() -> Void)?
    public var onCancel: (() -> Void)?
    public var onScrollSessionStarted: ((pid_t?, CGRect) -> Void)?
    public var onScrollSessionFinishing: (() -> Void)?
    public var onScrollProgress: ((Int, Int) -> Void)?
    public var onScrollActivity: (() -> Void)?
    public var onScrollPreview: ((EtchImage, Bool) -> Void)?
    public var onAutoScrollChanged: ((Bool) -> Void)?
    public var onScrollNotice: ((String, Bool) -> Void)?
    public var onError: ((Error) -> Void)?
    public var onComplete: ((CaptureOutput) -> Void)?
    public var isActive: Bool { captureID != nil }
    public var isScrollCaptureActive: Bool { scrollSession != nil }

    private let ensurePermission: () -> Bool
    private let displayUnderMouse: () -> DisplayGeometry?
    private let captureSnapshot: @Sendable (CGRect, Int) throws -> EtchImage
    private var captureID: UUID?
    private var intent: CaptureIntent = .normal
    private var display: DisplayGeometry?
    private var screenImage: EtchImage?
    private(set) var overlayWindow: NSPanel?
    private var overlay: NativeOverlay?
    private var previousPID: pid_t?
    private var scrollSession: ScrollCaptureSession?
    private var pendingAction: (NativeOverlay.Action, CaptureRect)?

    public convenience init() {
        self.init(
            ensurePermission: { NativeImage.preflightPermission() || NativeImage.requestPermission() },
            displayUnderMouse: Self.displayAtPointer,
            captureSnapshot: { rect, windowNumber in
                guard windowNumber > 0 else {
                    throw NativeCaptureError.failed("无法创建截图覆盖层")
                }
                return try NativeImage.captureBelowWindow(rect: rect, windowNumber: windowNumber)
            }
        )
    }

    init(
        ensurePermission: @escaping () -> Bool,
        displayUnderMouse: @escaping () -> DisplayGeometry?,
        captureSnapshot: @escaping @Sendable (CGRect, Int) throws -> EtchImage
    ) {
        self.ensurePermission = ensurePermission
        self.displayUnderMouse = displayUnderMouse
        self.captureSnapshot = captureSnapshot
    }

    public func begin(_ intent: CaptureIntent) {
        guard !isActive else { return }
        PerformanceProbe.mark("capture_begin")
        guard ensurePermission() else {
            onError?(NativeCaptureError.failed(
                "缺少屏幕录制权限。请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中允许 Etch，然后重新启动应用。"
            ))
            return
        }
        guard let target = displayUnderMouse() else {
            onError?(NativeCaptureError.failed("未找到可用显示器"))
            return
        }
        let captureID = UUID()
        self.captureID = captureID
        self.intent = intent
        display = target
        previousPID = NativeImage.previousApplicationPID()
        onWillCapture?()
        // Present an immediate event window. The WindowServer snapshot below
        // this exact window is independent of ScreenCaptureKit's shareable-
        // content query, so mouse selection never waits for stream setup or a
        // first-run direct-capture consent sheet.
        presentOverlay(frame: target.appKitFrame, captureID: captureID)
        guard self.captureID == captureID else { return }
        PerformanceProbe.mark("overlay_presented")
        guard let windowNumber = overlayWindow?.windowNumber else {
            fail(NativeCaptureError.failed("无法创建截图覆盖层"))
            return
        }

        let capture: @Sendable () -> Void = { [weak self, captureSnapshot] in
            PerformanceProbe.mark("capture_request")
            let result = Result {
                try captureSnapshot(target.quartzFrame, windowNumber)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.captureID == captureID, let overlay = self.overlay else {
                    return
                }
                switch result {
                case .success(let image):
                    PerformanceProbe.mark("capture_image_ready")
                    self.screenImage = image
                    do {
                        if self.pendingAction?.0 != .confirm {
                            try overlay.updateImage(image)
                            PerformanceProbe.mark("overlay_image_installed")
                        }
                    } catch {
                        self.fail(error)
                        return
                    }
                    if let pending = self.pendingAction {
                        self.pendingAction = nil
                        self.handle(pending.0, rect: pending.1)
                    }
                case .failure(let error):
                    self.fail(error)
                }
            }
        }
        // Let AppKit commit the hide/order transition, then wait one display
        // frame before asking WindowServer for pixels below the overlay.
        // This keeps the input window responsive without a fixed 40 ms stall.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.captureID == captureID else { return }
            self.overlayWindow?.displayIfNeeded()
            CATransaction.flush()
            DispatchQueue.global(qos: .userInitiated)
                .asyncAfter(deadline: .now() + (1.0 / 60.0), execute: capture)
        }
    }

    // Build the controls in a hidden panel. There is no snapshot or input
    // handler until begin() grants the capture a fresh session identity.
    @discardableResult
    func prepareOverlayWindow() -> NSPanel {
        let window = captureWindow(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
        if !isActive, overlay == nil {
            overlay = try? NativeOverlay(window: window, image: nil, scrollIntent: false)
        }
        return window
    }

    private func captureWindow(frame: CGRect) -> NSPanel {
        if let overlayWindow { return overlayWindow }
        let window = OverlayWindow(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        overlayWindow = window
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = false
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        if window.contentView == nil {
            let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
            content.wantsLayer = true
            content.layer?.backgroundColor = NSColor.clear.cgColor
            window.contentView = content
        }
        return window
    }

    private func presentOverlay(frame: CGRect, captureID: UUID) {
        NSApplication.shared.unhideWithoutActivation()
        let window = captureWindow(frame: frame)
        window.setFrame(frame, display: false)
        do {
            // Launch may still be in progress, or prewarming may have failed.
            let view = try overlay ?? NativeOverlay(window: window, image: nil, scrollIntent: intent == .scroll)
            overlay = view
            view.present(scrollIntent: intent == .scroll) { [weak self] action, rect in
                guard let self, self.captureID == captureID else { return }
                self.handle(action, rect: rect)
            }
        } catch {
            fail(error)
        }
    }

    private func handle(_ action: NativeOverlay.Action, rect: CaptureRect) {
        switch action {
        case .cancel:
            let restorePID = previousPID
            resetCapture()
            if let restorePID {
                NativeImage.activate(application: restorePID)
            }
            onCancel?()
        case .confirm, .scroll:
            guard scrollSession == nil else { return }
            guard screenImage != nil else {
                pendingAction = (action, rect)
                return
            }
            if action == .confirm {
                completeNormal(rect)
            } else {
                completeScroll(rect)
            }
        }
    }

    private func completeNormal(_ rect: CaptureRect) {
        PerformanceProbe.mark("selection_confirmed")
        guard let image = screenImage, let display else {
            fail(NativeCaptureError.failed("截图会话已结束"))
            return
        }
        let pixels = pixelSelection(rect, image: image, display: display)
        do {
            let cropped = try NativeImage.safeCrop(image, rect: pixels)
            complete(with: CaptureOutput(image: cropped, warning: nil))
        } catch {
            fail(error)
        }
    }

    private func completeScroll(_ rect: CaptureRect) {
        guard let captureID, let image = screenImage, let display else {
            fail(NativeCaptureError.failed("截图会话已结束"))
            return
        }
        let pixels = pixelSelection(rect, image: image, display: display)
        do {
            let (initial, crop) = try NativeImage.cropWithBounds(image, rect: pixels)
            let quartzRect = display.selection(crop, in: image.pixelSize)
            let targetPoint = CGPoint(
                x: quartzRect.midX,
                y: quartzRect.midY
            )
            // Resolve the PID and window from the same front-to-back window
            // snapshot. Separate lookups could wait for a different app and
            // capture a tooltip or floating panel instead of the selected page.
            let target = NativeImage.captureTarget(
                at: targetPoint,
                preferredPID: previousPID
            )
            let targetWindowID = target?.windowID
            let targetPID = target?.pid ?? previousPID
            let session = try ScrollCaptureSession(
                initial: initial,
                globalRect: quartzRect,
                previousPID: targetPID,
                targetWindowID: targetWindowID
            ) { [weak self] accepted, fallbackFrames in
                self?.onScrollProgress?(accepted, fallbackFrames)
            } activity: { [weak self] in
                self?.onScrollActivity?()
            } preview: { [weak self] image, extendingUp in
                self?.onScrollPreview?(image, extendingUp)
            } autoScrollChanged: { [weak self] isAutoScrolling in
                self?.onAutoScrollChanged?(isAutoScrolling)
            } notice: { [weak self] message, warning in
                self?.onScrollNotice?(message, warning)
            } ready: { [weak self, targetPID] in
                guard let self, self.captureID == captureID else { return }
                // Restore the target without a second activation under Stage Manager.
                NSApplication.shared.hide(nil)
                NativeImage.moveCursor(to: targetPoint)
                self.dismissOverlay()
                self.screenImage = nil
                self.onScrollSessionStarted?(targetPID, quartzRect)
            } finishing: { [weak self] in
                guard let self, self.captureID == captureID else { return }
                self.onScrollSessionFinishing?()
            } completion: { [weak self] result in
                guard let self, self.captureID == captureID else { return }
                switch result {
                case .success(let output):
                    self.complete(with: output)
                case .failure(let error):
                    self.fail(error)
                }
            }
            scrollSession = session
            session.start()
        } catch {
            fail(error)
        }
    }

    private func complete(with output: CaptureOutput) {
        resetCapture()
        PerformanceProbe.mark("capture_complete")
        onComplete?(output)
    }

    private func pixelSelection(
        _ rect: CaptureRect,
        image: EtchImage,
        display: DisplayGeometry
    ) -> CaptureRect {
        let logicalSize = overlayLogicalSize(fallback: display.appKitFrame.size)
        let scaleX = CGFloat(image.width) / max(logicalSize.width, 1)
        let scaleY = CGFloat(image.height) / max(logicalSize.height, 1)
        return CaptureRect(
            x: rect.x * scaleX,
            y: rect.y * scaleY,
            w: rect.w * scaleX,
            h: rect.h * scaleY
        )
    }

    private func overlayLogicalSize(fallback: CGSize) -> CGSize {
        guard let size = overlayWindow?.contentView?.bounds.size,
              size.width > 0, size.height > 0
        else {
            return fallback
        }
        return size
    }

    private func dismissOverlay() {
        overlay?.dismiss()
        overlay = nil
        overlayWindow?.orderOut(nil)
    }

    private func resetCapture() {
        captureID = nil
        scrollSession?.cancel()
        scrollSession = nil
        dismissOverlay()
        pendingAction = nil
        screenImage = nil
        display = nil
        previousPID = nil
        // Discard the previous view and its image. Only the panel is reused.
        DispatchQueue.main.async { [weak self] in
            self?.prepareOverlayWindow()
        }
    }

    private func fail(_ error: Error) {
        resetCapture()
        onError?(error)
    }

    private static func displayAtPointer() -> DisplayGeometry? {
        guard let frame = NativeImage.screenUnderMouse()?.frame else { return nil }
        return DisplayGeometry(appKitFrame: frame, quartzFrame: NativeImage.quartzRect(fromAppKit: frame))
    }

    public func toggleAutoScroll() {
        scrollSession?.toggleAutoScroll()
    }

    public func finishScrollCapture() {
        scrollSession?.finishFromUser()
    }

    public func cancelScrollCapture() {
        guard isActive else { return }
        resetCapture()
        onCancel?()
    }
}
