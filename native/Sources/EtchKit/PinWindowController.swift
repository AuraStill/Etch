import AppKit

struct FloatingWindowDragState {
    let startMouseLocation: CGPoint
    let startWindowOrigin: CGPoint

    func windowOrigin(at mouseLocation: CGPoint) -> CGPoint {
        CGPoint(
            x: startWindowOrigin.x + mouseLocation.x - startMouseLocation.x,
            y: startWindowOrigin.y + mouseLocation.y - startMouseLocation.y
        )
    }
}

private final class PinPanel: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyHandler?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        guard let onEscape else {
            super.cancelOperation(sender)
            return
        }
        onEscape()
    }
}

final class PinCanvasView: NSView {
    let image: EtchImage
    var onClose: (() -> Void)?

    private let viewport: ImageViewportState
    private lazy var overview = NativeImage.displayImage(image.cgImage)
    private var layout = ImageLayout(imageWidth: 1, imageHeight: 1, in: .zero)
    private var windowDrag: FloatingWindowDragState?
    private weak var zoomLabel: NSTextField?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(image: EtchImage) {
        self.image = image
        self.viewport = ImageViewportState(
            imageSize: CGSize(
                width: CGFloat(image.width),
                height: CGFloat(image.height)
            ),
            inset: 0
        )
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        buildChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildChrome() {
        let close = chromeButton(
            symbol: "xmark",
            help: "关闭钉图（Esc）",
            action: #selector(closePin)
        )
        close.setAccessibilityIdentifier("pin.close")
        close.wantsLayer = true
        close.layer?.backgroundColor =
            NSColor(calibratedWhite: 0.10, alpha: 0.68).cgColor
        close.layer?.cornerRadius = 14
        close.layer?.borderWidth = 1
        close.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        close.translatesAutoresizingMaskIntoConstraints = false
        addSubview(close)

        let controls = NSVisualEffectView()
        controls.material = .hudWindow
        controls.blendingMode = .withinWindow
        controls.state = .active
        controls.wantsLayer = true
        controls.layer?.cornerRadius = 15
        controls.layer?.masksToBounds = true
        controls.layer?.borderWidth = 1
        controls.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)
        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            close.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            controls.centerXAnchor.constraint(equalTo: centerXAnchor),
            controls.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            controls.heightAnchor.constraint(equalToConstant: 30),
        ])

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5)
        stack.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            stack.topAnchor.constraint(equalTo: controls.topAnchor),
            stack.bottomAnchor.constraint(equalTo: controls.bottomAnchor),
        ])
        stack.addArrangedSubview(chromeButton(
            symbol: "minus",
            help: "缩小（⌘−）",
            action: #selector(zoomOut)
        ))
        let label = NSTextField(labelWithString: "100%")
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: 46).isActive = true
        zoomLabel = label
        stack.addArrangedSubview(label)
        stack.addArrangedSubview(chromeButton(
            symbol: "plus",
            help: "放大（⌘+）",
            action: #selector(zoomIn)
        ))
        stack.addArrangedSubview(chromeButton(
            symbol: "arrow.down.right.and.arrow.up.left",
            help: "适应窗口（⌘0 / 双击图片）",
            action: #selector(zoomToFit)
        ))
    }

    private func chromeButton(
        symbol: String,
        help: String,
        action: Selector
    ) -> NSButton {
        let button = NSButton(
            image: NSImage(
                systemSymbolName: symbol,
                accessibilityDescription: help
            ) ?? NSImage(),
            target: self,
            action: action
        )
        button.isBordered = false
        button.contentTintColor = .white
        button.toolTip = help
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return button
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.08, alpha: 0.94).setFill()
        dirtyRect.fill()
        layout = viewport.layout(in: bounds)
        let visible = layout.rect.intersection(bounds).intersection(dirtyRect)
        guard !visible.isEmpty,
              layout.rect.width > 0, layout.rect.height > 0,
              let context = NSGraphicsContext.current?.cgContext
        else { return }
        let backingScale = window?.backingScaleFactor ?? 1
        let source = max(layout.rect.width, layout.rect.height) * backingScale <= 2048
            ? overview
            : image.cgImage
        let sx = CGFloat(source.width) / layout.rect.width
        let sy = CGFloat(source.height) / layout.rect.height
        let sourceRect = CGRect(
            x: (visible.minX - layout.rect.minX) * sx,
            y: (visible.minY - layout.rect.minY) * sy,
            width: visible.width * sx,
            height: visible.height * sy
        ).integral.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        if let tile = source.cropping(to: sourceRect) {
            let destination = CGRect(
                x: layout.rect.minX + sourceRect.minX / sx,
                y: layout.rect.minY + sourceRect.minY / sy,
                width: sourceRect.width / sx,
                height: sourceRect.height / sy
            )
            context.saveGState()
            context.interpolationQuality = .high
            context.translateBy(x: destination.minX, y: destination.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(tile, in: CGRect(origin: .zero, size: destination.size))
            context.restoreGState()
        }
        NSColor.white.withAlphaComponent(0.2).setStroke()
        let border = NSBezierPath(
            roundedRect: layout.rect,
            xRadius: 4,
            yRadius: 4
        )
        border.lineWidth = 1
        border.stroke()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard bounds.width > 0, bounds.height > 0 else { return }
        viewport.setPan(viewport.panOffset, in: bounds)
        reportZoom()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportZoom()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            zoomToFit()
            return
        }
        guard let window else { return }
        window.makeKey()
        beginWindowDrag(at: window.convertPoint(
            toScreen: event.locationInWindow
        ))
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        updateWindowDrag(to: window.convertPoint(
            toScreen: event.locationInWindow
        ))
    }

    override func mouseUp(with event: NSEvent) {
        endWindowDrag()
    }

    func beginWindowDrag(at screenPoint: CGPoint) {
        guard let window else { return }
        windowDrag = FloatingWindowDragState(
            startMouseLocation: screenPoint,
            startWindowOrigin: window.frame.origin
        )
    }

    func updateWindowDrag(to screenPoint: CGPoint) {
        guard let windowDrag, let window else { return }
        window.setFrameOrigin(
            windowDrag.windowOrigin(at: screenPoint)
        )
    }

    func endWindowDrag() {
        windowDrag = nil
        NSCursor.openHand.set()
    }

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.command) {
            viewport.zoom(
                by: ImageZoomGeometry.scrollZoomFactor(
                    deltaY: event.scrollingDeltaY,
                    hasPreciseDeltas: event.hasPreciseScrollingDeltas
                ),
                anchoring: point,
                in: bounds
            )
        } else if viewport.zoom > ImageZoomGeometry.minimumZoom {
            viewport.pan(
                by: CGPoint(
                    x: -event.scrollingDeltaX,
                    y: -event.scrollingDeltaY
                ),
                in: bounds
            )
        }
        refreshViewportDisplay()
    }

    override func magnify(with event: NSEvent) {
        viewport.zoom(
            by: max(0.2, 1 + event.magnification),
            anchoring: convert(event.locationInWindow, from: nil),
            in: bounds
        )
        refreshViewportDisplay()
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    func handleKeyEvent(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            onClose?()
            return true
        }
        guard event.modifierFlags.contains(.command) else { return false }
        switch event.charactersIgnoringModifiers {
        case "=", "+":
            zoomIn()
            return true
        case "-":
            zoomOut()
            return true
        case "0":
            zoomToFit()
            return true
        default:
            return false
        }
    }

    @objc private func closePin() {
        onClose?()
    }

    @objc func zoomIn() {
        viewport.zoom(
            by: ImageZoomGeometry.zoomStep,
            anchoring: viewportCenter,
            in: bounds
        )
        refreshViewportDisplay()
    }

    @objc func zoomOut() {
        viewport.zoom(
            by: 1 / ImageZoomGeometry.zoomStep,
            anchoring: viewportCenter,
            in: bounds
        )
        refreshViewportDisplay()
    }

    @objc func zoomToFit() {
        _ = viewport.zoomToFit()
        refreshViewportDisplay()
    }

    private var viewportCenter: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.midY)
    }

    private func refreshViewportDisplay() {
        needsDisplay = true
        reportZoom()
    }

    private func reportZoom() {
        zoomLabel?.stringValue =
            "\(viewport.displayedZoomPercent(in: bounds))%"
    }
}

public final class PinWindowController: NSWindowController, NSWindowDelegate {
    private static var retained: [PinWindowController] = []
    private let canvas: PinCanvasView

    public static func retain(_ value: PinWindowController) {
        guard !retained.contains(where: { $0 === value }) else { return }
        retained.append(value)
    }

    public init(image: EtchImage) {
        let visible = NativeImage.screenUnderMouse()?.visibleFrame ?? CGRect(
            x: 0,
            y: 0,
            width: 1200,
            height: 800
        )
        let maxSize = NSSize(
            width: min(980, visible.width * 0.76),
            height: min(720, visible.height * 0.76)
        )
        let scale = min(
            1,
            maxSize.width / CGFloat(image.width),
            maxSize.height / CGFloat(image.height)
        )
        let size = NSSize(
            width: max(220, CGFloat(image.width) * scale),
            height: max(160, CGFloat(image.height) * scale)
        )
        let window = PinPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.becomesKeyOnlyIfNeeded = false
        window.minSize = NSSize(width: 180, height: 120)
        let pinCanvas = PinCanvasView(image: image)
        canvas = pinCanvas
        window.contentView = pinCanvas
        window.center()
        super.init(window: window)
        window.delegate = self
        window.keyHandler = { [weak pinCanvas] event in
            pinCanvas?.handleKeyEvent(event) ?? false
        }
        window.onEscape = { [weak window] in window?.close() }
        pinCanvas.onClose = { [weak window] in window?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(canvas)
    }

    public func windowWillClose(_ notification: Notification) {
        Self.retained.removeAll { $0 === self }
    }
}
