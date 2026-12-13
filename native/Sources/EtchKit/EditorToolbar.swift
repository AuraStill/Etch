import AppKit

extension EtchTool {
    static let toolbarOrder: [Self] = [
        .select, .rect, .arrow, .pen, .marker, .text, .note, .step, .mosaic, .highlight,
    ]

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .note: "text.bubble"
        case .step: "number.circle"
        case .rect: "rectangle"
        case .arrow: "arrow.up.right"
        case .text: "textformat"
        case .highlight: "circle.dashed"
        case .marker: "highlighter"
        case .mosaic: "square.grid.3x3.fill"
        case .pen: "pencil"
        }
    }

    var help: String {
        switch self {
        case .arrow: "箭头  A · 从箭头尖端拖到线尾"
        case .note: "备注  N · 拖出备注框，⌘± 实时调字号，可连续标注"
        case .step: "步骤  S · 拖出编号，单击编号改号，可连续标注"
        default: "\(displayName)  \(keyEquivalent.uppercased())"
        }
    }
}

struct EditorToolbarLayout: Equatable {
    enum Group { case drawing, menu, style, history, viewport }
    let visible: Set<Group>

    init(width: CGFloat, ocrEnabled: Bool) {
        // Reclaim the OCR slot and its adjacent gap when the feature is off.
        switch width + (ocrEnabled ? 0 : 35) {
        case 940...: visible = [.drawing, .style, .history, .viewport]
        case 800...: visible = [.drawing, .style, .menu]
        case 720...: visible = [.menu, .style, .history, .viewport]
        case 580...: visible = [.menu, .style, .history]
        default: visible = [.menu, .style]
        }
    }
}

/// Presentation layer for drawing, viewport and output commands. It owns no
/// persistence, image processing, pasteboard or application window lifecycle.
@MainActor
final class EditorToolbar: NSResponder {
    var onOutput: ((EditorOutputAction) -> Void)?
    var onSave: (() -> Void)?
    var onDiscard: (() -> Void)?
    private let canvas: EditorCanvasView
    private let preferences: Settings
    let view = EtchPanelView(withinWindow: true)
    private let hoverHint = ToolbarHoverHint()
    private var hoverControls: [NSControl] = []
    private weak var hoveredControl: NSControl?
    private var toolButtons: [EtchTool: EtchActionButton] = [:]
    private var compactToolItems: [EtchTool: NSMenuItem] = [:]
    private var groups: [(EditorToolbarLayout.Group, [NSView])] = []
    private var layout: EditorToolbarLayout?
    private var previousColor: EtchColor?
    private var previousTool: EtchTool?
    private var compactColors: NSMenuItem?
    private var menuWidth: NSLayoutConstraint?
    private var compactToolsButton: NSPopUpButton?
    private var styleButton: NSButton?
    private(set) var stylePopover: NSPopover?
    private var styleMenuItem: NSMenuItem?
    private var colorButton: NSPopUpButton?
    private var outputControls: [NSControl] = []
    private weak var discardButton: NSButton?

    init(canvas: EditorCanvasView, preferences: Settings) {
        self.canvas = canvas
        self.preferences = preferences
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func install(in content: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        view.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self,
            userInfo: nil
        ))

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        let compact = makeCompactToolsButton()
        compactToolsButton = compact
        menuWidth = compact.widthAnchor.constraint(equalToConstant: 82)
        menuWidth?.isActive = true
        compact.heightAnchor.constraint(equalToConstant: 32).isActive = true
        groups = [
            (.drawing, [makeDrawingRow(), separator()]),
            (.menu, [compact, separator()]),
            (.style, [makeStyleRow(), separator()]),
            (.history, [makeHistoryRow(), separator()]),
            (.viewport, [makeZoomRow(), separator()]),
        ]
        for (_, views) in groups { views.forEach(stack.addArrangedSubview) }
        stack.addArrangedSubview(makeOutputRow())
        resize(to: content.bounds.width)

        let toolbarTrailing = stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10)
        toolbarTrailing.priority = .defaultHigh
        let toolbarMinLeading = view.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 14)
        let toolbarMaxTrailing = view.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            toolbarMinLeading,
            toolbarMaxTrailing,
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            view.heightAnchor.constraint(equalToConstant: 50),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            toolbarTrailing,
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        content.addSubview(hoverHint)
        hoverHint.isHidden = true

        canvas.onChange = { [weak self] in self?.updateToolSelection() }
        updateToolSelection()
    }

    private func makeDrawingRow() -> NSStackView {
        let toolsRow = makeRow(spacing: 2)
        for tool in EtchTool.toolbarOrder {
            let button = makeButton(
                title: tool.displayName,
                symbol: tool.symbol,
                action: #selector(selectTool(_:))
            )
            button.tag = EtchTool.allCases.firstIndex(of: tool) ?? 0
            button.setAccessibilityHelp(tool.help)
            toolButtons[tool] = button
            toolsRow.addArrangedSubview(button)
        }
        return toolsRow
    }

    private func makeStyleRow() -> NSStackView {
        let styleRow = makeRow(spacing: 4)
        let color = NSPopUpButton(frame: .zero, pullsDown: false)
        color.setAccessibilityLabel("标注颜色")
        color.setAccessibilityHelp("标注颜色 · 切换画笔/标注色")
        color.bezelStyle = .texturedRounded
        color.controlSize = .small
        hoverControls.append(color)
        color.target = self
        color.action = #selector(selectColor(_:))
        color.translatesAutoresizingMaskIntoConstraints = false
        color.widthAnchor.constraint(equalToConstant: 48).isActive = true
        color.heightAnchor.constraint(equalToConstant: 32).isActive = true
        color.imagePosition = .imageOnly
        color.menu?.autoenablesItems = false
        for (index, preset) in preferences.colorPresets.enumerated() {
            color.addItem(withTitle: preset.hex)
            color.lastItem?.tag = index
            color.lastItem?.image = makeSwatchImage(for: preset)
        }
        colorButton = color
        if let first = preferences.colorPresets.first { canvas.color = first }
        styleRow.addArrangedSubview(color)

        let style = makeButton(
            title: "样式",
            symbol: "slider.horizontal.3",
            action: #selector(showStyle),
            help: "调整样式（颜色 / 不透明度 / 字号线宽）· 右键全部换色"
        )
        styleButton = style
        styleRow.addArrangedSubview(style)
        let bulk = NSMenuItem(title: "全部标注换成此颜色", action: #selector(changeAllColors), keyEquivalent: "")
        bulk.target = self
        let contextMenu = NSMenu()
        contextMenu.addItem(bulk)
        style.menu = contextMenu
        return styleRow
    }

    private func makeHistoryRow() -> NSStackView {
        let historyRow = makeRow(spacing: 2)
        historyRow.addArrangedSubview(makeButton(
            title: "撤销",
            symbol: "arrow.uturn.backward",
            action: #selector(undo),
            help: "撤销（⌘Z）"
        ))
        historyRow.addArrangedSubview(makeButton(
            title: "重做",
            symbol: "arrow.uturn.forward",
            action: #selector(redo),
            help: "重做（⇧⌘Z）"
        ))
        return historyRow
    }

    private func makeZoomRow() -> NSStackView {
        let viewportRow = makeRow(spacing: 1)
        viewportRow.addArrangedSubview(makeButton(
            title: "缩小",
            symbol: "minus.magnifyingglass",
            action: #selector(zoomOut),
            help: "缩小（⌘− / ⌘滚轮 / 捏合）",
            width: 28
        ))
        let zoom = NSTextField(labelWithString: "100%")
        zoom.setAccessibilityLabel("当前缩放比例")
        zoom.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        zoom.alignment = .center
        zoom.textColor = .secondaryLabelColor
        zoom.toolTip = "点击适应窗口（⌘0）"
        zoom.translatesAutoresizingMaskIntoConstraints = false
        zoom.widthAnchor.constraint(equalToConstant: 46).isActive = true
        let fitClick = NSClickGestureRecognizer(target: self, action: #selector(zoomToFit))
        zoom.addGestureRecognizer(fitClick)
        viewportRow.addArrangedSubview(zoom)
        viewportRow.addArrangedSubview(makeButton(
            title: "放大",
            symbol: "plus.magnifyingglass",
            action: #selector(zoomIn),
            help: "放大（⌘+ / ⌘滚轮 / 捏合）",
            width: 28
        ))
        viewportRow.addArrangedSubview(makeButton(
            title: "适应窗口",
            symbol: "arrow.down.right.and.arrow.up.left",
            action: #selector(zoomToFit),
            help: "适应窗口（⌘0）",
            width: 28
        ))
        canvas.onZoomChanged = { [weak zoom] percent in
            zoom?.stringValue = "\(Int(percent.rounded()))%"
        }
        zoom.stringValue = "\(canvas.displayedZoomPercent)%"
        return viewportRow
    }

    private func makeOutputRow() -> NSStackView {
        let outputRow = makeRow(spacing: 5)
        outputRow.addArrangedSubview(makeButton(
            title: "钉图",
            symbol: "pin",
            action: #selector(pinImage),
            help: "钉在屏幕上"
        ))
        if preferences.ocrEnabled {
            outputRow.addArrangedSubview(makeButton(
                title: "识别文字",
                symbol: "text.viewfinder",
                action: #selector(recognizeText),
                help: "识别图中文字（本地离线 OCR）"
            ))
        }
        let copy = makeButton(
            title: "复制",
            symbol: "doc.on.doc",
            action: #selector(copyImage),
            help: "复制到剪贴板（⌘C）",
            showsTitle: true,
            primaryAccent: true
        )
        outputRow.addArrangedSubview(copy)

        outputRow.addArrangedSubview(makeButton(
            title: "保存",
            symbol: "square.and.arrow.down",
            action: #selector(saveImage),
            help: "保存为 PNG（⌘S）",
            showsTitle: true
        ))
        let discard = makeButton(
            title: "丢弃",
            symbol: "xmark",
            action: #selector(discard),
            help: "丢弃并关闭（Esc）",
            width: 28
        )
        outputControls = outputRow.arrangedSubviews.compactMap { $0 as? NSControl }
        discard.style = .destructive
        discardButton = discard
        outputRow.addArrangedSubview(discard)
        return outputRow
    }

    private func makeSwatchImage(for color: EtchColor) -> NSImage {
        NSImage(size: NSSize(width: 14, height: 14), flipped: false) { _ in
            let swatch = NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 12, height: 12))
            NSColor(cgColor: color.cgColor)?.setFill()
            swatch.fill()
            NSColor.separatorColor.setStroke()
            swatch.lineWidth = 1
            swatch.stroke()
            return true
        }
    }

    private func makeRow(spacing: CGFloat) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = spacing
        return row
    }

    private func makeButton(
        title: String,
        symbol: String,
        action: Selector,
        help: String? = nil,
        showsTitle: Bool = false,
        primaryAccent: Bool = false,
        width: CGFloat? = nil
    ) -> EtchActionButton {
        let button = EtchActionButton(
            image: NSImage(
                systemSymbolName: symbol,
                accessibilityDescription: title
            )?.withSymbolConfiguration(.init(pointSize: showsTitle ? 12 : 14, weight: .medium)) ?? NSImage(),
            target: self,
            action: action
        )
        button.setAccessibilityLabel(title)
        button.controlSize = .small
        button.title = showsTitle ? title : ""
        button.font = .systemFont(ofSize: 12, weight: .semibold)
        button.imagePosition = showsTitle ? .imageLeft : .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.style = primaryAccent ? .primary : (showsTitle ? .secondary : .plain)
        button.setAccessibilityHelp(help ?? title)
        hoverControls.append(button)
        button.translatesAutoresizingMaskIntoConstraints = false
        let resolvedWidth = width ?? (showsTitle ? 66 : 30)
        button.widthAnchor.constraint(equalToConstant: resolvedWidth).isActive = true
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return button
    }

    override func mouseMoved(with event: NSEvent) { updateHoverHint(at: event.locationInWindow) }
    override func mouseEntered(with event: NSEvent) { updateHoverHint(at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { updateHoverHint(at: event.locationInWindow) }

    func updateHoverHint(at location: CGPoint) {
        guard
            view.bounds.contains(view.convert(location, from: nil)),
            let content = view.superview,
            let control = hoverControls.first(where: { control in
                !control.isHiddenOrHasHiddenAncestor
                    && control.bounds.intersection(control.visibleRect)
                        .contains(control.convert(location, from: nil))
            }),
            let name = control.accessibilityHelp() ?? control.accessibilityLabel()
        else {
            hideHoverHint()
            return
        }
        guard hoveredControl !== control || hoverHint.labelText != name else { return }
        hoveredControl = control
        hoverHint.show(name, above: view, centeredOn: control, in: content)
    }

    func hideHoverHint() {
        guard hoveredControl != nil else { return }
        hoveredControl = nil
        hoverHint.isHidden = true
    }

    private func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        line.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return line
    }

    private func makeCompactToolsButton() -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: true)
        popup.bezelStyle = .texturedRounded
        popup.controlSize = .small
        popup.setAccessibilityLabel("标注和画布工具")
        popup.setAccessibilityHelp("标注和画布工具")
        hoverControls.append(popup)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "工具", action: nil, keyEquivalent: "")
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        for tool in EtchTool.toolbarOrder {
            let entry = item(tool.displayName, #selector(selectCompactTool(_:)))
            entry.tag = EtchTool.allCases.firstIndex(of: tool) ?? 0
            entry.image = NSImage(systemSymbolName: tool.symbol, accessibilityDescription: nil)
            entry.toolTip = tool.help
            compactToolItems[tool] = entry
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let colors = NSMenu()
        for (index, preset) in preferences.colorPresets.enumerated() {
            let entry = item(preset.hex, #selector(selectCompactColor(_:)))
            entry.tag = index
            entry.image = makeSwatchImage(for: preset)
            colors.addItem(entry)
        }
        let colorMenu = NSMenuItem(title: "颜色", action: nil, keyEquivalent: "")
        colorMenu.submenu = colors
        compactColors = colorMenu
        menu.addItem(colorMenu)
        let style = item("标注样式…", #selector(showStyle))
        styleMenuItem = style
        menu.addItem(style)
        menu.addItem(item("全部换色", #selector(changeAllColors)))
        menu.addItem(.separator())
        menu.addItem(item("撤销", #selector(undo)))
        menu.addItem(item("重做", #selector(redo)))
        menu.addItem(item("放大", #selector(zoomIn)))
        menu.addItem(item("缩小", #selector(zoomOut)))
        menu.addItem(item("适应窗口", #selector(zoomToFit)))
        popup.menu = menu
        popup.selectItem(at: 0)
        return popup
    }

    func resize(to width: CGFloat) {
        hideHoverHint()
        let next = EditorToolbarLayout(width: width, ocrEnabled: preferences.ocrEnabled)
        guard layout != next else { return }
        stylePopover?.close()
        layout = next
        let hasTools = next.visible.contains(.drawing)
        menuWidth?.constant = hasTools ? 64 : 82
        compactToolItems.values.forEach { $0.isHidden = hasTools }
        updateMenuTitle()
        for (group, views) in groups {
            let hidden = !next.visible.contains(group)
            for view in views where view.isHidden != hidden { view.isHidden = hidden }
        }
    }

    func close() {
        stylePopover?.close()
        stylePopover = nil
        hideHoverHint()
    }

    @objc private func selectTool(_ sender: NSButton) {
        selectTool(at: sender.tag)
    }

    @objc private func selectCompactTool(_ sender: NSMenuItem) {
        selectTool(at: sender.tag)
    }

    private func selectTool(at index: Int) {
        guard EtchTool.allCases.indices.contains(index) else { return }
        canvas.updateTool(EtchTool.allCases[index])
    }

    private func updateToolSelection() {
        let kind = canvas.styleKind
        styleButton?.isEnabled = kind != .select
        styleMenuItem?.isEnabled = kind != .select
        let hasInk = kind != .mosaic && kind != .highlight
        colorButton?.isEnabled = hasInk
        compactColors?.isEnabled = hasInk
        let current = canvas.currentStyle.color
        let preset = preferences.colorPresets.firstIndex(of: current)
        if let colorButton, previousColor != current || colorButton.selectedItem?.title != current.hex {
            previousColor = current
            colorButton.setAccessibilityValue(current.hex)
            if let custom = colorButton.menu?.item(withTag: -1) { colorButton.menu?.removeItem(custom) }
            if let preset {
                colorButton.selectItem(at: preset)
            } else {
                let custom = NSMenuItem(title: current.hex, action: nil, keyEquivalent: "")
                custom.tag = -1
                custom.image = makeSwatchImage(for: current)
                colorButton.menu?.addItem(custom)
                colorButton.select(custom)
            }
        }
        for entry in compactColors?.submenu?.items ?? [] { entry.state = entry.tag == preset ? .on : .off }
        styleButton?.setAccessibilityHelp(kind == .select ? "样式 · 先选择标注或绘图工具" : "调整" + kind.displayName + "样式")
        guard previousTool != canvas.tool else { return }
        previousTool = canvas.tool
        updateMenuTitle()
        for (tool, button) in toolButtons {
            let selected = tool == canvas.tool
            button.selected = selected
            button.setAccessibilityValue(selected ? "已选择" : "未选择")
            compactToolItems[tool]?.state = selected ? .on : .off
        }
    }

    private func updateMenuTitle() {
        guard let layout, layout.visible.contains(.menu),
              let first = compactToolsButton?.menu?.items.first else { return }
        let hasTools = layout.visible.contains(.drawing)
        let title = hasTools ? "更多" : canvas.tool.displayName
        guard first.title != title else { return }
        first.title = title
        first.image = hasTools ? nil : NSImage(systemSymbolName: canvas.tool.symbol, accessibilityDescription: nil)
        compactToolsButton?.setAccessibilityValue(title)
    }

    @objc private func selectColor(_ sender: NSPopUpButton) {
        if let index = sender.selectedItem?.tag { selectColor(at: index) }
    }

    @objc private func selectCompactColor(_ sender: NSMenuItem) {
        selectColor(at: sender.tag)
    }

    private func selectColor(at index: Int) {
        guard preferences.colorPresets.indices.contains(index) else { return }
        var style = canvas.currentStyle
        style.color = preferences.colorPresets[index]
        canvas.setStyle(style)
        if canvas.currentStyle.color != style.color { updateToolSelection() }
    }

    @objc private func changeAllColors() {
        canvas.changeAllColors(canvas.currentStyle.color)
    }

    @objc private func showStyle() {
        guard canvas.styleKind != .select,
              let anchor = styleButton else { return }
        stylePopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = AnnotationStyleInspector(
            kind: canvas.styleKind, style: canvas.currentStyle, selected: canvas.styleTarget != nil,
            presets: preferences.colorPresets
        ) { [weak self] style, commit in
            if commit { self?.canvas.setStyle(style) } else { self?.canvas.previewStyle(style) }
        }
        stylePopover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    @objc private func undo() { canvas.undo() }
    @objc private func redo() { canvas.redo() }
    @objc private func zoomIn() { canvas.zoomIn() }
    @objc private func zoomOut() { canvas.zoomOut() }
    @objc private func zoomToFit() { canvas.zoomToFit() }

    @objc private func copyImage() { onOutput?(.copy) }
    @objc private func saveImage() { onSave?() }
    @objc private func pinImage() { onOutput?(.pin) }
    @objc private func recognizeText() { onOutput?(.recognizeText) }
    @objc private func discard() { onDiscard?() }

    func setBusy(_ isBusy: Bool) {
        outputControls.forEach { $0.isEnabled = !isBusy }
        discardButton?.setAccessibilityHelp(isBusy ? "取消处理" : "丢弃并关闭（Esc）")
        discardButton?.setAccessibilityLabel(isBusy ? "取消处理" : "丢弃")
    }
}

/// A sibling of the toolbar so its rounded, clipped background never clips the hint.
private final class ToolbarHoverHint: NSView {
    private let label = NSTextField(labelWithString: "")
    var labelText: String { label.stringValue }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.96).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.25
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .white
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ text: String, above toolbar: NSView, centeredOn control: NSView, in content: NSView) {
        label.stringValue = text
        label.sizeToFit()
        let width = min(content.bounds.width - 12, label.frame.width + 20)
        let center = control.convert(control.bounds, to: content).midX
        frame = CGRect(
            x: min(max(6, center - width / 2), content.bounds.maxX - width - 6),
            y: toolbar.frame.maxY + 6,
            width: width,
            height: label.frame.height + 10
        )
        label.setFrameOrigin(CGPoint(x: 10, y: 5))
        isHidden = false
    }
}
