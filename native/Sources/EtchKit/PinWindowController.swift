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
    private lazy var renderer = ImageTileRenderer(image: image.cgImage)
    private var layout = ImageLayout(imageWidth: 1, imageHeight: 1, in: .zero)
    let imageText = ImageTextSelection()
    private var windowDrag: FloatingWindowDragState?
    private weak var zoomLabel: NSTextField?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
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
        imageText.onChange = { [weak self] in self?.needsDisplay = true }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseMoved, .cursorUpdate], owner: self))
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

        let controls = EtchPanelView(withinWindow: true, radius: 15)
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)
        let center = controls.centerXAnchor.constraint(equalTo: centerXAnchor)
        center.priority = .defaultHigh
        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            close.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            center,
            controls.leadingAnchor.constraint(greaterThanOrEqualTo: close.trailingAnchor, constant: 6),
            controls.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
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
        label.textColor = .labelColor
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
        button.contentTintColor = symbol == "xmark" ? .white : .labelColor
        button.toolTip = help
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return button
    }

    override func draw(_ dirtyRect: NSRect) {
        EtchDesign.workspace.setFill()
        dirtyRect.fill()
        layout = viewport.layout(in: bounds)
        renderer.draw(in: layout.rect, dirtyRect: bounds.intersection(dirtyRect),
                      backingScale: window?.backingScaleFactor ?? 1)
        imageText.draw(in: layout, dirty: dirtyRect)
        NSColor.separatorColor.setStroke()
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

    private func imagePoint(_ event: NSEvent) -> CGPoint {
        viewport.layout(in: bounds).imagePoint(convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        (imageText.contains(imagePoint(event)) ? NSCursor.iBeam : NSCursor.openHand).set()
    }

    override func cursorUpdate(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        imageText.clear()
        if !event.modifierFlags.contains(.option), imageText.ready,
           imageText.begin(at: imagePoint(event), clicks: event.clickCount) { return }
        if event.clickCount == 2 {
            zoomToFit()
            return
        }
        guard let window else { return }
        beginWindowDrag(at: window.convertPoint(
            toScreen: event.locationInWindow
        ))
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        if imageText.drag(to: imagePoint(event)) { return }
        guard let window else { return }
        updateWindowDrag(to: window.convertPoint(
            toScreen: event.locationInWindow
        ))
    }

    override func mouseUp(with event: NSEvent) {
        imageText.end()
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

    override func selectAll(_ sender: Any?) { imageText.selectAll() }

    @objc func copy(_ sender: Any?) {
        guard let text = imageText.selectedText else { return }
        let board = NSPasteboard.general
        board.clearContents()
        if !board.setString(text, forType: .string) { NSSound.beep() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if !imageText.hasSelection { imageText.begin(at: imagePoint(event), clicks: 2) }
        guard imageText.hasSelection else { return nil }
        return imageText.copyMenu(target: self, copy: #selector(copy(_:)))
    }

    func handleKeyEvent(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            if imageText.clear() { return true }
            onClose?()
            return true
        }
        guard event.modifierFlags.contains(.command) else { return false }
        switch event.charactersIgnoringModifiers {
        case "a" where imageText.ready:
            selectAll(nil)
            return true
        case "c" where imageText.hasSelection:
            copy(nil)
            return true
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
    private let selectText: Bool

    public static func retain(_ value: PinWindowController) {
        guard !retained.contains(where: { $0 === value }) else { return }
        retained.append(value)
    }

    public init(image: EtchImage, selectText: Bool = false) {
        self.selectText = selectText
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
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.becomesKeyOnlyIfNeeded = false
        window.minSize = NSSize(width: 204, height: 120)
        let pinCanvas = PinCanvasView(image: image)
        canvas = pinCanvas
        window.contentView = pinCanvas
        window.center()
        super.init(window: window)
        window.delegate = self
        window.keyHandler = { [weak pinCanvas] event in
            pinCanvas?.handleKeyEvent(event) ?? false
        }
        window.onEscape = { [weak window, weak pinCanvas] in
            if pinCanvas?.imageText.clear() != true { window?.close() }
        }
        pinCanvas.onClose = { [weak window] in window?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        if let window { EtchDesign.reveal(window, activate: true) }
        window?.makeFirstResponder(canvas)
        if selectText { canvas.imageText.start(canvas.image) }
    }

    public func windowWillClose(_ notification: Notification) {
        canvas.imageText.stop()
        Self.retained.removeAll { $0 === self }
    }
}
