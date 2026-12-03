import AppKit
import Foundation

final class AnnotationTextView: NSTextView {
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSave: (() -> Void)?
    var onAdjustFontSize: ((CGFloat) -> Void)?
    var onResetFontSize: (() -> Void)?
    var placeholder = "输入文字…"

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 16),
            .foregroundColor: (textColor ?? .labelColor).withAlphaComponent(0.55),
            .paragraphStyle: paragraph,
        ]
        let originX = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        let originY = textContainerInset.height
        let drawRect = CGRect(
            x: originX,
            y: originY,
            width: max(0, bounds.width - originX * 2),
            height: max(0, bounds.height - originY * 2)
        )
        NSString(string: placeholder).draw(
            with: drawRect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attributes
        )
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            // If an IME composition is active, let Escape cancel the composition first.
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            onCancel?()
            return
        }
        if event.modifierFlags.contains(.command) {
            if event.keyCode == 36 || event.keyCode == 76 {
                onFinish?()
                return
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "s":
                onSave?()
                return
            case "=", "+":
                onAdjustFontSize?(2)
                return
            case "-":
                onAdjustFontSize?(-2)
                return
            case "0":
                onResetFontSize?()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }
}

/// Non-focus-stealing button so clicking A− / A+ keeps the text caret active.
private final class InlineFormatButton: NSButton {
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point)
    }
}

/// Compact frosted glass pill shown above/below a Note or Text box during live editing.
private final class InlineTextFormatBar: NSVisualEffectView {
    var onDecreaseSize: (() -> Void)?
    var onIncreaseSize: (() -> Void)?
    var onResetSize: (() -> Void)?
    var onDone: (() -> Void)?

    private let sizeLabel = NSTextField(labelWithString: "19px")

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let minus = makeButton(title: "A−", help: "缩小字号（⌘−）", action: #selector(handleDecrease))
        let plus = makeButton(title: "A+", help: "增大字号（⌘+）", action: #selector(handleIncrease))

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sizeLabel.textColor = .white.withAlphaComponent(0.9)
        sizeLabel.alignment = .center
        sizeLabel.toolTip = "点击恢复默认字号（⌘0）"
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false
        sizeLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true
        let resetClick = NSClickGestureRecognizer(target: self, action: #selector(handleReset))
        sizeLabel.addGestureRecognizer(resetClick)

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 14).isActive = true

        let done = makeButton(title: "完成", help: "完成编辑（⌘↩）", action: #selector(handleDone), accented: true)

        [minus, sizeLabel, plus, divider, done].forEach(stack.addArrangedSubview)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(fontSize: CGFloat) {
        sizeLabel.stringValue = "\(Int(fontSize.rounded()))px"
    }

    func position(around targetFrame: CGRect, in containerBounds: CGRect) {
        layoutSubtreeIfNeeded()
        let size = fittingSize
        let margin: CGFloat = 8
        let gap: CGFloat = 6
        var y = targetFrame.minY - size.height - gap
        if y < margin {
            y = targetFrame.maxY + gap
        }
        if y + size.height > containerBounds.maxY - margin {
            y = max(margin, containerBounds.maxY - size.height - margin)
        }
        let x = min(
            max(margin, targetFrame.minX),
            max(margin, containerBounds.maxX - size.width - margin)
        )
        frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func makeButton(
        title: String,
        help: String,
        action: Selector,
        accented: Bool = false
    ) -> NSButton {
        let button = InlineFormatButton(title: title, target: self, action: action)
        button.refusesFirstResponder = true
        button.isBordered = false
        button.wantsLayer = true
        button.font = .systemFont(ofSize: 11, weight: .semibold)
        button.contentTintColor = .white
        button.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
        )
        button.layer?.cornerRadius = 6
        button.layer?.backgroundColor = accented
            ? NSColor.controlAccentColor.cgColor
            : NSColor.white.withAlphaComponent(0.12).cgColor
        button.toolTip = help
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: accented ? 40 : 28).isActive = true
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return button
    }

    @objc private func handleDecrease() { onDecreaseSize?() }
    @objc private func handleIncrease() { onIncreaseSize?() }
    @objc private func handleReset() { onResetSize?() }
    @objc private func handleDone() { onDone?() }
}

public final class EditorCanvasView: NSView, NSTextViewDelegate {
    public let image: EtchImage
    public let documentHandle: RustDocument
    public private(set) var document: AnnotationDocument
    public var tool: EtchTool = .select {
        didSet { window?.invalidateCursorRects(for: self); invalidateCanvas() }
    }
    public var color: EtchColor = .red {
        didSet { invalidateCanvas() }
    }
    private var toolStyles: [EtchTool: AnnotationStyle] = [:]
    public private(set) var selectedID: UUID? {
        didSet { if oldValue != selectedID { onChange?() } }
    }
    var styleTarget: Annotation? {
        document.items.first { $0.id == selectedID && (tool == .select || tool == $0.kind) }
    }
    var styleKind: EtchTool { styleTarget?.kind ?? tool }
    var currentStyle: AnnotationStyle {
        styleTarget.map(AnnotationStyle.init) ?? drawingStyle(for: tool)
    }
    private func drawingStyle(for kind: EtchTool) -> AnnotationStyle {
        toolStyles[kind] ?? AnnotationStyle(kind: kind, color: color)
    }
    func previewStyle(_ style: AnnotationStyle) {
        guard var item = styleTarget else { return }
        style.apply(to: &item)
        preview = item
        invalidateCanvas()
    }
    func setStyle(_ style: AnnotationStyle) {
        preview = nil
        guard finishTextEditing() else { return }
        let kind = styleKind
        if var item = styleTarget {
            let original = item
            style.apply(to: &item)
            if item != original {
                do { try documentHandle.update(item) } catch { onError?(error); return }
            }
        }
        if kind == .select { color = style.color }
        else { toolStyles[kind] = style }
        reloadDocument()
    }
    public var onChange: (() -> Void)?
    public var onError: ((Error) -> Void)?
    public var onCopy: (() -> Void)?
    public var onSave: (() -> Void)?
    public var onDiscard: (() -> Void)?
    public var onZoomChanged: ((CGFloat) -> Void)?

    private enum DragMode {
        case none
        case drawing(start: CGPoint)
        case moving(original: Annotation, start: CGPoint, didDrag: Bool)
        case resizing(original: Annotation, handle: ResizeHandle)
        case drawingLive
        case panning(start: CGPoint, originalPan: CGPoint)
    }

    private enum ResizeHandle: Equatable {
        case northWest, north, northEast, east, southEast, south, southWest, west

        var movesLeft: Bool { self == .northWest || self == .southWest || self == .west }
        var movesRight: Bool { self == .northEast || self == .southEast || self == .east }
        var movesTop: Bool { self == .northWest || self == .northEast || self == .north }
        var movesBottom: Bool { self == .southWest || self == .southEast || self == .south }
    }

    private var draggedCallout = false
    private var dragMode: DragMode = .none
    private var preview: Annotation?
    private var editingID: UUID?
    private var editingWasNew = false
    private var editingDraft: Annotation?
    private var textView: AnnotationTextView?
    private var formatBar: InlineTextFormatBar?
    /// The only coordinate conversion state used by pointer handling and
    /// rendering. It is refreshed during layout and immediately before input
    /// conversion so Auto Layout and zoom changes cannot leave a stale map.
    private var imageLayout = ImageLayout(imageWidth: 1, imageHeight: 1, in: .zero)
    private let viewport: ImageViewportState
    private var isSpacePressed = false
    private var resignKeyObserver: NSObjectProtocol?
    private let baseImageView: EditorBaseImageView
    private let annotationView: EditorAnnotationOverlayView

    public init(image: EtchImage, documentHandle: RustDocument, document: AnnotationDocument) {
        self.image = image
        self.baseImageView = EditorBaseImageView(image: image.cgImage)
        self.annotationView = EditorAnnotationOverlayView()
        self.documentHandle = documentHandle
        self.document = document
        self.viewport = ImageViewportState(
            imageSize: CGSize(
                width: CGFloat(image.width),
                height: CGFloat(image.height)
            ),
            inset: ImageZoomGeometry.editorInset
        )
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(baseImageView, positioned: .below, relativeTo: nil)
        annotationView.canvas = self
        addSubview(annotationView, positioned: .above, relativeTo: baseImageView)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [
                    .activeInKeyWindow,
                    .inVisibleRect,
                    .mouseMoved,
                    .mouseEnteredAndExited,
                    .cursorUpdate,
                ],
                owner: self
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
        }
    }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.underPageBackgroundColor.setFill()
        dirtyRect.fill()
        synchronizeImageLayout()
    }

    public override func layout() {
        super.layout()
        synchronizeImageLayout()
    }

    private func synchronizeImageLayout() {
        let nextLayout = ImageLayout(
            imageWidth: document.imageW,
            imageHeight: document.imageH,
            in: bounds,
            zoom: viewport.zoom,
            panOffset: viewport.panOffset
        )
        baseImageView.update(imageRect: nextLayout.rect, viewport: bounds)
        annotationView.frame = bounds
        guard imageLayout != nextLayout else { return }
        imageLayout = nextLayout
        if let textView, let item = activeEditingAnnotation() {
            layoutCalloutEditor(textView, for: item)
            repositionFormatBar(for: item, editor: textView)
        }
    }

    func drawAnnotations(in dirtyRect: NSRect) {
        imageLayout = AnnotationRenderer.draw(
            image: image,
            document: document,
            in: bounds,
            zoom: viewport.zoom,
            panOffset: viewport.panOffset,
            selectedID: selectedID,
            preview: preview,
            editingID: editingID,
            drawImage: false
        )
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard bounds.width > 0, bounds.height > 0 else { return }
        viewport.setPan(viewport.panOffset, in: bounds)
        synchronizeImageLayout()
        reportZoom()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidateCanvas()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        if let window {
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.releaseSpacePan()
            }
        }
        reportZoom()
    }

    private func releaseSpacePan() {
        guard isSpacePressed else { return }
        isSpacePressed = false
        window?.invalidateCursorRects(for: self)
        if let location = window?.mouseLocationOutsideOfEventStream {
            let point = imageLayout.imagePoint(convert(location, from: nil))
            updateCursor(at: point)
        } else {
            (tool == .select ? NSCursor.arrow : NSCursor.crosshair).set()
        }
    }

    public var displayedZoomPercent: Int {
        viewport.displayedZoomPercent(in: bounds)
    }

    public override func resetCursorRects() {
        let cursor: NSCursor = isSpacePressed
            ? .openHand
            : (tool == .select ? .arrow : .crosshair)
        addCursorRect(bounds, cursor: cursor)
    }

    public override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: imagePoint(for: event))
        super.cursorUpdate(with: event)
    }

    public override func mouseMoved(with event: NSEvent) {
        updateCursor(at: imagePoint(for: event))
        super.mouseMoved(with: event)
    }

    public override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
        super.mouseExited(with: event)
    }

    public override func mouseDown(with event: NSEvent) {
        if isSpacePressed {
            dragMode = .panning(
                start: convert(event.locationInWindow, from: nil),
                originalPan: viewport.panOffset
            )
            NSCursor.closedHand.set()
            window?.makeFirstResponder(self)
            return
        }
        let point = imagePoint(for: event)
        guard point.x >= 0, point.y >= 0,
              point.x <= CGFloat(document.imageW), point.y <= CGFloat(document.imageH)
        else { return }
        guard finishTextEditing() else { return }
        draggedCallout = false
        let hit = annotationHitTest(point)
        if event.clickCount == 2, tool == .select,
           let hit,
           [EtchTool.text, .note].contains(hit.kind) {
            selectedID = hit.id
            beginEditing(hit, isNew: false)
            return
        }

        // Text is an anchored tool. Clicking existing text should select it
        // for editing instead of silently creating a second empty annotation.
        if tool == .text,
           let hit,
           hit.kind == .text {
            selectedID = hit.id
            beginEditing(hit, isNew: false)
            return
        }

        switch tool {
        case .select:
            selectedID = hit?.id
            if let hit, let handle = resizeHandle(for: hit, at: point) {
                dragMode = .resizing(original: hit, handle: handle)
            } else if let hit {
                dragMode = .moving(original: hit, start: point, didDrag: false)
            } else {
                dragMode = .none
            }
        default:
            dragMode = .drawing(start: point)
            preview = makeAnnotation(kind: tool, start: point, end: point)
        }
        invalidateCanvas()
        window?.makeFirstResponder(self)
    }

    public override func mouseDragged(with event: NSEvent) {
        let point = clampedImagePoint(for: event)
        switch dragMode {
        case .drawing(let start):
            if tool == .note || tool == .step,
                movedPastDragThreshold(point, from: start, kind: tool)
            {
                draggedCallout = true
            }
            preview = makeAnnotation(kind: tool, start: start, end: point)
            invalidateCanvas()
        case .moving(let original, let start, let didDrag):
            if didDrag || movedPastDragThreshold(point, from: start, kind: original.kind) {
                dragMode = .moving(original: original, start: start, didDrag: true)
                preview = movedAnnotation(original, from: start, to: point)
                invalidateCanvas()
            }
        case .resizing(let original, let handle):
            preview = resize(original, handle: handle, to: point)
            invalidateCanvas()
        case .drawingLive:
            if var preview, preview.kind == .pen || preview.kind == .marker {
                preview.points?.append(EtchPoint(point))
                self.preview = preview
            }
            invalidateCanvas()
        case .panning(let start, let originalPan):
            let current = convert(event.locationInWindow, from: nil)
            viewport.setPan(
                CGPoint(
                    x: originalPan.x + current.x - start.x,
                    y: originalPan.y + current.y - start.y
                ),
                in: bounds
            )
            invalidateCanvas()
        case .none:
            break
        }
        if case .drawing(let start) = dragMode,
           (tool == .pen || tool == .marker),
            preview != nil,
            hypot(point.x - start.x, point.y - start.y) >= 1
        {
            dragMode = .drawingLive
        }
    }

    public override func mouseUp(with event: NSEvent) {
        defer {
            dragMode = .none
            preview = nil
            invalidateCanvas()
        }
        switch dragMode {
        case .drawing(let start):
            let end = clampedImagePoint(for: event)
            finishDrawing(from: start, to: end)
        case .drawingLive:
            if var preview {
                let end = EtchPoint(clampedImagePoint(for: event))
                if preview.points?.last != end { preview.points?.append(end) }
                commitSafely(preview, editText: false)
            }
        case .moving(let original, let start, let didDrag):
            let end = clampedImagePoint(for: event)
            do {
                if didDrag || movedPastDragThreshold(end, from: start, kind: original.kind) {
                    let moved = movedAnnotation(original, from: start, to: end)
                    guard moved != original else { return }
                    try documentHandle.update(moved)
                } else if tool == .select, badgeContains(start, item: original), badgeContains(end, item: original) {
                    try documentHandle.resequenceStep(original.id)
                } else if tool == .select, original.kind == .step, event.clickCount == 2 {
                    beginEditing(original, isNew: false)
                    return
                } else {
                    return
                }
                reloadDocument()
            } catch {
                onError?(error)
            }
        case .resizing:
            guard let preview else { return }
            do {
                try documentHandle.update(preview)
                reloadDocument()
            } catch {
                onError?(error)
            }
        case .panning:
            NSCursor.openHand.set()
        case .none:
            break
        }
    }

    private func finishDrawing(from start: CGPoint, to end: CGPoint) {
        switch tool {
        case .text:
            commitSafely(makeAnnotation(kind: .text, start: start, end: end), editText: true)
        case .step, .note:
            if draggedCallout, start == end { return }
            if tool == .step, start == end, let hit = annotationHitTest(start, kind: .step) {
                do {
                    try documentHandle.resequenceStep(hit.id)
                    selectedID = hit.id
                    reloadDocument()
                } catch {
                    onError?(error)
                }
                return
            }
            commitSafely(makeAnnotation(kind: tool, start: start, end: end), editText: true)
        default:
            guard hypot(end.x - start.x, end.y - start.y) >= 4 else { return }
            commitSafely(makeAnnotation(kind: tool, start: start, end: end), editText: false)
        }
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 {
            if let selectedID {
                do {
                    try documentHandle.remove(selectedID)
                    self.selectedID = nil
                    reloadDocument()
                } catch {
                    onError?(error)
                }
            }
            return
        }
        if event.keyCode == 53 {
            onDiscard?()
            return
        }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z" where event.modifierFlags.contains(.shift):
                redo()
                return
            case "z":
                undo()
                return
            case "c":
                onCopy?()
                return
            case "s":
                onSave?()
                return
            case "w":
                onDiscard?()
                return
            case "=", "+":
                zoomIn()
                return
            case "-":
                zoomOut()
                return
            case "0":
                zoomToFit()
                return
            default:
                break
            }
        }
        if event.keyCode == 49 {
            isSpacePressed = true
            window?.invalidateCursorRects(for: self)
            NSCursor.openHand.set()
            return
        }
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let key = event.charactersIgnoringModifiers?.lowercased(),
           let tool = EtchTool.allCases.first(where: { $0.keyEquivalent == key }) {
            updateTool(tool)
            return
        }
        super.keyDown(with: event)
    }

    public override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            releaseSpacePan()
            return
        }
        super.keyUp(with: event)
    }

    public override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.command) {
            let factor = ImageZoomGeometry.scrollZoomFactor(
                deltaY: event.scrollingDeltaY,
                hasPreciseDeltas: event.hasPreciseScrollingDeltas
            )
            viewport.zoom(by: factor, anchoring: point, in: bounds)
            invalidateCanvas()
            reportZoom()
            return
        }
        guard viewport.zoom > ImageZoomGeometry.minimumZoom else {
            super.scrollWheel(with: event)
            return
        }
        viewport.pan(
            by: CGPoint(
                x: -event.scrollingDeltaX,
                y: -event.scrollingDeltaY
            ),
            in: bounds
        )
        invalidateCanvas()
    }

    public override func magnify(with event: NSEvent) {
        viewport.zoom(
            by: max(0.2, 1 + event.magnification),
            anchoring: convert(event.locationInWindow, from: nil),
            in: bounds
        )
        invalidateCanvas()
        reportZoom()
    }

    public func zoomIn() {
        viewport.zoom(
            by: ImageZoomGeometry.zoomStep,
            anchoring: viewportCenter,
            in: bounds
        )
        invalidateCanvas()
        reportZoom()
    }

    public func zoomOut() {
        viewport.zoom(
            by: 1 / ImageZoomGeometry.zoomStep,
            anchoring: viewportCenter,
            in: bounds
        )
        invalidateCanvas()
        reportZoom()
    }

    public func zoomToFit() {
        _ = viewport.zoomToFit()
        invalidateCanvas()
        reportZoom()
    }

    public func updateTool(_ tool: EtchTool) {
        guard finishTextEditing() else { return }
        if self.tool != tool { selectedID = nil }
        self.tool = tool
        onChange?()
    }

    private var viewportCenter: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.midY)
    }

    private func reportZoom() {
        onZoomChanged?(
            CGFloat(viewport.displayedZoomPercent(in: bounds))
        )
    }

    private func invalidateCanvas() {
        needsDisplay = true
        annotationView.needsDisplay = true
    }

    public func undo() {
        do {
            if try documentHandle.undo() {
                selectedID = nil
                reloadDocument()
            }
        } catch {
            onError?(error)
        }
    }

    public func redo() {
        do {
            if try documentHandle.redo() {
                selectedID = nil
                reloadDocument()
            }
        } catch {
            onError?(error)
        }
    }

    @objc public func undo(_ sender: Any?) {
        undo()
    }

    @objc public func redo(_ sender: Any?) {
        redo()
    }

    @objc public func copy(_ sender: Any?) {
        onCopy?()
    }

    @objc public func save(_ sender: Any?) {
        onSave?()
    }

    public func changeAllColors(_ color: EtchColor) {
        do {
            try documentHandle.changeAllColors(color)
            reloadDocument()
        } catch {
            onError?(error)
        }
    }

    public func renderedImage() throws -> EtchImage {
        try AnnotationRenderer.rasterize(image: image, document: outputDocument())
    }

    func outputDocument() throws -> AnnotationDocument {
        try commitTextEditing()
        return document
    }

    private func reloadDocument() {
        do {
            document = try documentHandle.snapshot()
            invalidateCanvas()
            onChange?()
        } catch {
            onError?(error)
        }
    }

    private func commit(_ annotation: Annotation, editText: Bool) throws {
        try documentHandle.add(annotation)
        selectedID = annotation.id
        document = try documentHandle.snapshot()
        invalidateCanvas()
        onChange?()
        if editText,
           let committed = document.items.first(where: { $0.id == annotation.id }) {
            beginEditing(committed, isNew: true)
        }
    }

    private func commitSafely(_ annotation: Annotation, editText: Bool) {
        do {
            try commit(annotation, editText: editText)
        } catch {
            onError?(error)
        }
    }

    private func badgeContains(_ point: CGPoint, item: Annotation) -> Bool {
        guard item.kind == .step, let center = item.circleCenter?.cgPoint else { return false }
        return hypot(point.x - center.x, point.y - center.y) <= (item.radius ?? 12)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let textView, hit === textView, (tool == .select || tool == .step) {
            let local = convert(point, from: superview)
            if document.items.contains(where: { badgeContains(imageLayout.imagePoint(local), item: $0) }) {
                return self
            }
        }
        return hit
    }

    func annotationHitTest(_ point: CGPoint, kind: EtchTool? = nil) -> Annotation? {
        let tolerance = max(2, 9 / max(imageLayout.scale, 0.001))
        let ordered = document.items.sorted { $0.common.z > $1.common.z }
        if kind == nil || kind == .step,
            let badge = ordered.first(where: { badgeContains(point, item: $0) })
        {
            return badge
        }
        return ordered.first { annotation in
            guard kind == nil || kind == annotation.kind else { return false }
            switch annotation.kind {
            case .pen, .marker, .arrow:
                let points = annotation.points ?? [annotation.from, annotation.to].compactMap { $0 }
                let reach = tolerance + (annotation.stroke ?? 3) / 2
                return zip(points, points.dropFirst()).contains { a, b in
                    let dx = b.x - a.x
                    let dy = b.y - a.y
                    let projection = (point.x - a.x) * dx + (point.y - a.y) * dy
                    let t = min(1, max(0, projection / max(0.001, dx * dx + dy * dy)))
                    return hypot(point.x - a.x - t * dx, point.y - a.y - t * dy) <= reach
                }
            case .step:
                return AnnotationRenderer.stepContains(point, annotation: annotation, layout: imageLayout)
            default:
                return annotation.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
            }
        }
    }

    private func imagePoint(for event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        synchronizeImageLayout()
        return imageLayout.imagePoint(point)
    }

    private func clampedImagePoint(for event: NSEvent) -> CGPoint {
        let point = imagePoint(for: event)
        return CGPoint(
            x: min(max(0, point.x), CGFloat(document.imageW)),
            y: min(max(0, point.y), CGFloat(document.imageH))
        )
    }

    private func makeAnnotation(
        kind: EtchTool,
        start: CGPoint,
        end: CGPoint
    ) -> Annotation {
        let rect = normalized(start: start, end: end)
        let style = drawingStyle(for: kind)
        let common = AnnotationCommon(color: style.color, opacity: kind == .highlight || kind == .mosaic ? 1 : style.opacity)
        switch kind {
        case .rect:
            return Annotation(
                kind: .rect,
                common: common,
                rect: EtchRect(rect),
                stroke: style.size
            )
        case .arrow:
            return Annotation(
                kind: .arrow,
                common: common,
                from: EtchPoint(end),
                to: EtchPoint(start),
                stroke: style.size
            )
        case .pen, .marker:
            return Annotation(
                kind: kind,
                common: common,
                stroke: style.size,
                points: [EtchPoint(start), EtchPoint(end)]
            )
        case .text:
            return Annotation(
                kind: .text,
                common: common,
                text: "",
                fontSize: style.size,
                anchor: EtchPoint(start)
            )
        case .note:
            let width = CGFloat(document.imageW)
            let connector: CGPoint
            if start == end {
                let shift: CGFloat = start.x < width / 2 ? 30 : -30
                connector = CGPoint(x: min(width, max(0, end.x + shift)), y: end.y)
            } else {
                connector = end
            }
            let box = noteBox(tip: start, connector: connector)
            return Annotation(
                kind: .note,
                common: common,
                rect: EtchRect(box),
                arrowTip: EtchPoint(start),
                textAnchor: EtchPoint(
                    x: box.minX + min(14, box.width / 4),
                    y: box.minY + min(12, box.height / 4)
                ),
                text: "",
                fontSize: style.size,
                lineEnd: EtchPoint(connector)
            )
        case .step:
            let width = CGFloat(document.imageW), height = CGFloat(document.imageH)
            let center = start == end
                ? CGPoint(x: min(width, max(0, end.x + (end.x < width / 2 ? 54 : -54))), y: end.y)
                : end
            let gap = style.size / 2 + 8
            let right = center.x + gap
            let textX = width - right >= 120 ? right : max(0, center.x - gap - 160)
            let textAnchor = CGPoint(x: textX, y: min(max(0, center.y - 10), max(0, height - 25)))
            return Annotation(
                kind: .step,
                common: common,
                textAnchor: EtchPoint(textAnchor),
                text: "",
                fontSize: 15,
                circleCenter: EtchPoint(center),
                radius: style.size / 2,
                lineEnd: EtchPoint(start),
                order: UInt32(document.items.filter { $0.kind == .step }.count + 1),
                seq: 0
            )
        case .highlight:
            return Annotation(
                kind: .highlight,
                common: common,
                areas: [EtchRect(rect)],
                maskOpacity: style.opacity
            )
        case .mosaic:
            return Annotation(
                kind: .mosaic,
                common: common,
                rect: EtchRect(rect),
                block: UInt32(style.size.rounded())
            )
        case .select:
            return Annotation(kind: .select, common: common)
        }
    }

    /// Attach the box at the mouse-up point, choosing a free side at image edges.
    private func noteBox(tip: CGPoint, connector end: CGPoint) -> CGRect {
        let width = CGFloat(document.imageW), height = CGFloat(document.imageH)
        let w = min(252, width), h = min(96, height)
        let x = min(max(0, end.x - w / 2), width - w)
        let y = min(max(0, end.y - h / 2), height - h)
        let dx = end.x - tip.x, dy = end.y - tip.y
        let candidates: [(CGRect, CGFloat)] = [
            (CGRect(x: end.x, y: y, width: w, height: h), dx),
            (CGRect(x: end.x - w, y: y, width: w, height: h), -dx),
            (CGRect(x: x, y: end.y, width: w, height: h), dy),
            (CGRect(x: x, y: end.y - h, width: w, height: h), -dy)
        ]
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // At a corner a clipped outward box may be empty. Prefer a readable
        // box that leaves the tip exposed before considering the inward side.
        let boxes = candidates.map { ($0.0.intersection(bounds), $0.1) }
        let readable = boxes.filter { $0.0.width >= min(w, 80) && $0.0.height >= min(h, 42) }
        let clear = readable.filter { !$0.0.insetBy(dx: 0.01, dy: 0.01).contains(tip) }
        return (clear.isEmpty ? readable : clear).max {
            if $0.1 == $1.1 { return $0.0.width * $0.0.height < $1.0.width * $1.0.height }
            return $0.1 < $1.1
        }?.0 ?? CGRect(x: x, y: y, width: w, height: h)
    }

    private func normalized(start: CGPoint, end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    private func movedPastDragThreshold(_ point: CGPoint, from start: CGPoint, kind: EtchTool) -> Bool {
        let distance = hypot(point.x - start.x, point.y - start.y)
        return kind == .step ? distance * imageLayout.scale >= 4 : distance >= 2
    }

    private func movedAnnotation(_ annotation: Annotation, from start: CGPoint, to point: CGPoint) -> Annotation {
        var bounds = annotation.bounds
        if annotation.kind == .note, let tip = annotation.arrowTip?.cgPoint {
            bounds = bounds.union(CGRect(origin: tip, size: .zero))
        }
        if annotation.kind == .step, let center = annotation.circleCenter?.cgPoint {
            // The step's hit region includes padding. Only its stored anchors constrain movement.
            bounds = [annotation.lineEnd, annotation.textAnchor].compactMap { $0?.cgPoint }
                .reduce(CGRect(origin: center, size: .zero)) { bounds, anchor in
                    bounds.union(CGRect(origin: anchor, size: .zero))
                }
        }
        let limitedX = min(
            max(point.x - start.x, -bounds.minX),
            CGFloat(document.imageW) - bounds.maxX
        )
        let limitedY = min(
            max(point.y - start.y, -bounds.minY),
            CGFloat(document.imageH) - bounds.maxY
        )
        return annotation.translated(dx: limitedX, dy: limitedY)
    }

    private func resizeHandle(
        for annotation: Annotation,
        at point: CGPoint
    ) -> ResizeHandle? {
        guard [EtchTool.rect, .mosaic, .note, .highlight].contains(annotation.kind) else {
            return nil
        }
        let rect = annotation.bounds
        let tolerance = max(2, 9 / max(imageLayout.scale, 0.001))
        let left = abs(point.x - rect.minX) <= tolerance
        let right = abs(point.x - rect.maxX) <= tolerance
        let top = abs(point.y - rect.minY) <= tolerance
        let bottom = abs(point.y - rect.maxY) <= tolerance
        guard rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else {
            return nil
        }
        if top && left { return .northWest }
        if top && right { return .northEast }
        if bottom && left { return .southWest }
        if bottom && right { return .southEast }
        if top { return .north }
        if bottom { return .south }
        if left { return .west }
        if right { return .east }
        return nil
    }

    private func resize(
        _ annotation: Annotation,
        handle: ResizeHandle,
        to point: CGPoint
    ) -> Annotation {
        var copy = annotation
        let original = annotation.bounds
        var left = original.minX
        var top = original.minY
        var right = original.maxX
        var bottom = original.maxY
        let minimum: CGFloat = 12
        if handle.movesLeft { left = min(max(0, point.x), right - minimum) }
        if handle.movesRight {
            right = max(min(CGFloat(document.imageW), point.x), left + minimum)
        }
        if handle.movesTop { top = min(max(0, point.y), bottom - minimum) }
        if handle.movesBottom {
            bottom = max(min(CGFloat(document.imageH), point.y), top + minimum)
        }
        let resizedRect = CGRect(
            x: left,
            y: top,
            width: right - left,
            height: bottom - top
        )
        let rect = EtchRect(resizedRect)
        switch annotation.kind {
        case .rect, .mosaic:
            copy.rect = rect
        case .note:
            copy.rect = rect
            if let oldRect = annotation.rect?.cgRect {
                let sx = oldRect.width > 0 ? resizedRect.width / oldRect.width : 1
                let sy = oldRect.height > 0 ? resizedRect.height / oldRect.height : 1
                if let connector = annotation.lineEnd?.cgPoint {
                    copy.lineEnd = EtchPoint(
                        x: resizedRect.minX + (connector.x - oldRect.minX) * sx,
                        y: resizedRect.minY + (connector.y - oldRect.minY) * sy
                    )
                }
                if let anchor = annotation.textAnchor?.cgPoint {
                    copy.textAnchor = EtchPoint(
                        x: resizedRect.minX + (anchor.x - oldRect.minX) * sx,
                        y: resizedRect.minY + (anchor.y - oldRect.minY) * sy
                    )
                }
            }
        case .highlight:
            guard let oldBounds = annotation.areas?.dropFirst().reduce(
                annotation.areas?.first?.cgRect ?? .zero,
                { $0.union($1.cgRect) }
            ), oldBounds.width > 0, oldBounds.height > 0 else { break }
            let sx = resizedRect.width / oldBounds.width
            let sy = resizedRect.height / oldBounds.height
            copy.areas = (annotation.areas ?? []).map { area in
                EtchRect(
                    x: resizedRect.minX + (area.x - oldBounds.minX) * sx,
                    y: resizedRect.minY + (area.y - oldBounds.minY) * sy,
                    w: area.w * sx,
                    h: area.h * sy
                )
            }
        default:
            break
        }
        return copy
    }

    private func activeEditingAnnotation() -> Annotation? {
        if let editingDraft { return editingDraft }
        guard let editingID else { return nil }
        return document.items.first(where: { $0.id == editingID })
    }

    private func beginEditing(_ annotation: Annotation, isNew: Bool) {
        guard finishTextEditing() else { return }
        editingID = annotation.id
        editingWasNew = isNew
        editingDraft = annotation
        synchronizeImageLayout()
        let editor = AnnotationTextView(frame: .zero)
        editor.string = annotation.text ?? ""
        if annotation.kind == .note || annotation.kind == .step {
            editor.drawsBackground = false
            editor.focusRingType = .none
            editor.isVerticallyResizable = false
            editor.textContainerInset = .zero
            editor.textContainer?.lineFragmentPadding = 0
            editor.textColor = annotation.kind == .note ? .white : NSColor(cgColor: annotation.common.color.cgColor)
            editor.insertionPointColor = editor.textColor ?? .labelColor
            editor.placeholder = annotation.kind == .note
                ? "输入备注…（⌘↩ 完成 · ⌘± 调字号）"
                : "步骤说明…"
            layoutCalloutEditor(editor, for: annotation)
        } else {
            let display = imageLayout.point(annotation.anchor?.cgPoint ?? .zero)
            let x = min(max(8, display.x), max(8, bounds.width - 140))
            let y = min(max(8, display.y), max(8, bounds.height - 84))
            editor.frame = CGRect(x: x, y: y, width: min(380, max(140, bounds.width - x - 12)), height: 76)
            editor.font = .boldSystemFont(ofSize: max(14, (annotation.fontSize ?? 20) * imageLayout.scale))
            editor.textColor = .white
            editor.insertionPointColor = .white
            editor.placeholder = "输入文字…（⌘↩ 完成 · ⌘± 调字号）"
            editor.wantsLayer = true
            editor.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.94).cgColor
            editor.layer?.cornerRadius = 11
            editor.layer?.borderWidth = 1.25
            editor.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor
            editor.backgroundColor = .clear
            editor.textContainerInset = CGSize(width: 12, height: 10)
        }
        editor.isEditable = true
        editor.isSelectable = true
        editor.allowsUndo = true
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.delegate = self
        editor.onFinish = { [weak self] in _ = self?.finishTextEditing() }
        editor.onSave = { [weak self] in self?.onSave?() }
        editor.onAdjustFontSize = { [weak self] delta in self?.adjustEditingFontSize(by: delta) }
        editor.onResetFontSize = { [weak self] in self?.resetEditingFontSize() }
        editor.onCancel = { [weak self] in
            guard let self else { return }
            do {
                if self.editingWasNew, let id = self.editingID {
                    try self.documentHandle.remove(id)
                    self.reloadDocument()
                }
                self.closeTextEditor()
            } catch {
                self.onError?(error)
            }
        }
        addSubview(editor)
        textView = editor
        if annotation.kind == .note || annotation.kind == .text {
            let bar = InlineTextFormatBar(frame: .zero)
            bar.update(fontSize: annotation.fontSize ?? (annotation.kind == .note ? 19 : 20))
            bar.onDecreaseSize = { [weak self] in self?.adjustEditingFontSize(by: -2) }
            bar.onIncreaseSize = { [weak self] in self?.adjustEditingFontSize(by: 2) }
            bar.onResetSize = { [weak self] in self?.resetEditingFontSize() }
            bar.onDone = { [weak self] in _ = self?.finishTextEditing() }
            addSubview(bar)
            formatBar = bar
            repositionFormatBar(for: annotation, editor: editor)
        }
        invalidateCanvas()
        window?.makeFirstResponder(editor)
    }

    private func adjustEditingFontSize(by delta: CGFloat) {
        guard var item = activeEditingAnnotation(),
              let editor = textView,
              item.kind == .note || item.kind == .text
        else { return }
        let fallback: CGFloat = item.kind == .note ? 19 : 20
        let next = min(72, max(10, (item.fontSize ?? fallback) + delta))
        applyEditingFontSize(next, to: &item, editor: editor)
    }

    private func resetEditingFontSize() {
        guard var item = activeEditingAnnotation(),
              let editor = textView,
              item.kind == .note || item.kind == .text
        else { return }
        let defaultSize = AnnotationStyle(kind: item.kind, color: item.common.color).size
        applyEditingFontSize(defaultSize, to: &item, editor: editor)
    }

    private func applyEditingFontSize(_ size: CGFloat, to item: inout Annotation, editor: AnnotationTextView) {
        item.fontSize = size
        var remembered = drawingStyle(for: item.kind)
        remembered.size = size
        toolStyles[item.kind] = remembered
        editingDraft = item
        if item.kind == .note {
            growNoteBoxIfNeeded(&item, editor: editor)
            editingDraft = item
            preview = item
            layoutCalloutEditor(editor, for: item)
        } else {
            editor.font = .boldSystemFont(ofSize: max(12, size * imageLayout.scale))
        }
        formatBar?.update(fontSize: size)
        repositionFormatBar(for: item, editor: editor)
        invalidateCanvas()
    }

    private func repositionFormatBar(for item: Annotation, editor: AnnotationTextView) {
        guard let formatBar else { return }
        let anchorFrame: CGRect
        if item.kind == .note, let box = item.rect?.cgRect {
            anchorFrame = imageLayout.rect(box)
        } else {
            anchorFrame = editor.frame
        }
        formatBar.position(around: anchorFrame, in: bounds)
    }

    private func growNoteBoxIfNeeded(_ item: inout Annotation, editor: AnnotationTextView) {
        guard item.kind == .note,
              let rect = item.rect?.cgRect,
              let anchor = item.textAnchor?.cgPoint,
              let manager = editor.layoutManager,
              let container = editor.textContainer,
              imageLayout.scale > 0
        else { return }
        let font = NSFont.boldSystemFont(ofSize: max(1, (item.fontSize ?? 19) * imageLayout.scale))
        if editor.font != font { editor.font = font }
        let imageBounds = CGRect(origin: .zero, size: image.pixelSize)
        let textFrame = imageLayout.rect(AnnotationRenderer.calloutTextFrame(item, inside: imageBounds))
        guard textFrame.width > 12 else { return }
        container.widthTracksTextView = false
        container.containerSize = CGSize(width: textFrame.width, height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let usedHeight = manager.usedRect(for: container).height / imageLayout.scale
        let topPad = max(0, anchor.y - rect.minY)
        let bottomPad = min(topPad, max(8, rect.height * 0.25))
        let requiredHeight = ceil(topPad + usedHeight + bottomPad + 4)
        let maxAvailableHeight = CGFloat(document.imageH) - rect.minY
        if requiredHeight > rect.height && maxAvailableHeight > rect.height {
            let grown = min(requiredHeight, maxAvailableHeight)
            item.rect = EtchRect(x: rect.minX, y: rect.minY, w: rect.width, h: grown)
        }
    }

    private func layoutCalloutEditor(_ editor: AnnotationTextView, for item: Annotation) {
        guard item.kind == .note || item.kind == .step else { return }
        let imageBounds = CGRect(origin: .zero, size: image.pixelSize)
        var frame = imageLayout.rect(AnnotationRenderer.calloutTextFrame(item, inside: imageBounds))
        guard !frame.isEmpty else { editor.frame = .zero; return }
        let fallbackSize: CGFloat = item.kind == .note ? 19 : 15
        let font = NSFont.boldSystemFont(ofSize: max(1, (item.fontSize ?? fallbackSize) * imageLayout.scale))
        if editor.font != font { editor.font = font }
        if item.kind == .step, let manager = editor.layoutManager, let container = editor.textContainer {
            container.widthTracksTextView = false
            container.containerSize = CGSize(width: frame.width, height: .greatestFiniteMagnitude)
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            // Keep the unused space beside a short caption available for the next drag.
            let textWidth = editor.string.isEmpty
                ? (editor.placeholder as NSString).size(withAttributes: [.font: font]).width
                : used.width
            frame.size.width = min(frame.width, ceil(textWidth) + 8)
            frame.size.height = min(frame.height, ceil(max(manager.defaultLineHeight(for: font), used.height) + 1))
        }
        if editor.frame != frame { editor.frame = frame }
    }

    public func textDidChange(_ notification: Notification) {
        guard let editor = textView, notification.object as? NSTextView === editor,
              var item = activeEditingAnnotation() else { return }
        if item.kind == .step {
            layoutCalloutEditor(editor, for: item)
        } else if item.kind == .note {
            let oldRect = item.rect
            growNoteBoxIfNeeded(&item, editor: editor)
            if item.rect != oldRect {
                editingDraft = item
                preview = item
                layoutCalloutEditor(editor, for: item)
                repositionFormatBar(for: item, editor: editor)
                invalidateCanvas()
            }
        }
    }

    private func updateCursor(at point: CGPoint) {
        if isSpacePressed {
            NSCursor.openHand.set()
            return
        }
        if tool != .select {
            NSCursor.crosshair.set()
            return
        }
        guard let hit = annotationHitTest(point) else {
            NSCursor.arrow.set()
            return
        }
        if badgeContains(point, item: hit) {
            NSCursor.pointingHand.set()
        } else if let handle = resizeHandle(for: hit, at: point) {
            switch handle {
            case .northWest, .southEast, .northEast, .southWest:
                NSCursor.crosshair.set()
            case .north, .south:
                NSCursor.resizeUpDown.set()
            case .east, .west:
                NSCursor.resizeLeftRight.set()
            }
        } else {
            NSCursor.openHand.set()
        }
    }

    private func finishTextEditing() -> Bool {
        do {
            try commitTextEditing()
            return true
        } catch {
            onError?(error)
            return false
        }
    }

    private func commitTextEditing() throws {
        guard let editor = textView, let editingID else { return }
        guard let original = document.items.first(where: { $0.id == editingID }) else {
            closeTextEditor()
            return
        }
        var annotation = editingDraft ?? original
        if editor.hasMarkedText() { editor.unmarkText() }
        let isEmpty = editor.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if editingWasNew && isEmpty && annotation.kind != .step {
            try documentHandle.remove(editingID)
        } else {
            annotation.text = editor.string
            if annotation != original {
                try documentHandle.update(annotation)
            }
        }
        closeTextEditor()
        reloadDocument()
    }

    private func closeTextEditor() {
        let editor = textView
        let bar = formatBar
        textView = nil
        formatBar = nil
        editingID = nil
        editingWasNew = false
        editingDraft = nil
        preview = nil
        bar?.removeFromSuperview()
        editor?.removeFromSuperview()
        invalidateCanvas()
        window?.makeFirstResponder(self)
    }

    public func textDidEndEditing(_ notification: Notification) {
        guard let editor = notification.object as? NSTextView, editor === textView else { return }
        _ = finishTextEditing()
    }
}
