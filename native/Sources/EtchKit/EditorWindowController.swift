import AppKit
import Foundation

/// 原生截图标注编辑器窗口控制器。
///
/// 管理自适应底栏（940px 以上展开为居中悬浮毛玻璃胶囊，窄窗折叠为工具菜单）、
/// 悬浮提示条、样式弹窗、独立 OCR 结果窗以及基于 `EditorOutput` 的可取消异步输出任务。
public final class EditorWindowController: NSWindowController, NSWindowDelegate {
    /// Ergonomic mainstream macOS screenshot tool order:
    /// Select → Drawing primitives → Text & Callouts → Privacy & Emphasis.
    private static let toolbarTools: [EtchTool] = [
        .select,
        .rect, .arrow, .pen, .marker,
        .text, .note, .step,
        .mosaic, .highlight,
    ]
    private static let compactBreakpoint: CGFloat = 940

    private let capture: EditorCapture
    private let settings: SettingsStore
    private let history: HistoryStore
    private let canvas: EditorCanvasView
    private let toolbar = NSVisualEffectView()
    private let hoverHint = ToolbarHoverHint()
    private var hoverControls: [NSControl] = []
    private weak var hoveredControl: NSControl?
    private var toolButtons: [EtchTool: NSButton] = [:]
    private var compactToolItems: [EtchTool: NSMenuItem] = [:]
    private var fullToolbarViews: [NSView] = []
    private var compactColors: NSMenuItem?
    private var compactToolsButton: NSPopUpButton?
    private var styleButton: NSButton?
    private(set) var stylePopover: NSPopover?
    private var styleMenuItem: NSMenuItem?
    private var colorButton: NSPopUpButton?
    private var zoomLabel: NSTextField?
    private var feedbackContainer: NSView?
    private(set) var ocrPanel: NSPanel?
    private var recognizedText: String?
    private let recognizeTextInImage: @Sendable (EtchImage) throws -> String?
    private let copyRecognizedText: (String) throws -> Void
    private var outputJob: (id: UUID, task: Task<EditorOutput, Error>)?
    private var outputControls: [NSControl] = []
    private weak var copyButton: NSButton?
    private weak var discardButton: NSButton?
    private var isFinishing = false
    public var onClose: (() -> Void)?
    public var onQuickPreview: ((EtchImage) -> Void)?

    public init(
        capture: EditorCapture,
        settings: SettingsStore,
        history: HistoryStore,
        recognizeText: @escaping @Sendable (EtchImage) throws -> String? = { try OCREngine.recognize($0) },
        copyRecognizedText: @escaping (String) throws -> Void = { text in
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(text, forType: .string) else {
                throw NativeCaptureError.failed("无法写入系统剪贴板")
            }
        }
    ) throws {
        self.capture = capture
        self.settings = settings
        self.history = history
        recognizeTextInImage = recognizeText
        self.copyRecognizedText = copyRecognizedText
        let document = try RustDocument(
            width: capture.document.imageW,
            height: capture.document.imageH
        )
        let synced = try document.snapshot()
        self.canvas = EditorCanvasView(
            image: capture.image,
            documentHandle: document,
            document: synced
        )
        let visible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1120, height: 780)
        let window = EditorWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: min(1140, visible.width),
                height: min(780, visible.height - 30)
            ),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.acceptsMouseMovedEvents = true
        window.title = "Etch · 截图标注"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 400)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .underPageBackgroundColor
        window.center()
        super.init(window: window)
        window.delegate = self
        window.onPointerMoved = { [weak self] in self?.updateHoverHint(at: $0) }
        buildInterface()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        focus()
        window?.makeFirstResponder(canvas)
    }

    func showCompletionFeedback(_ message: String) {
        showFeedback(message, error: false, duration: 2.8)
    }

    func focus() {
        if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        window?.deminiaturize(nil)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func explainCaptureBlocked() {
        focus()
        showFeedback("请先完成或关闭当前截图，再开始新的截图。", error: false)
    }

    private func buildInterface() {
        guard let window, let content = window.contentView else { return }
        content.wantsLayer = true

        canvas.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(canvas)
        let canvasTop: NSLayoutYAxisAnchor
        if let warning = capture.warning {
            let bannerHost = NSVisualEffectView()
            bannerHost.material = .headerView
            bannerHost.blendingMode = .withinWindow
            bannerHost.state = .active
            bannerHost.wantsLayer = true
            bannerHost.layer?.cornerRadius = 10
            bannerHost.layer?.borderWidth = 1
            bannerHost.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            bannerHost.translatesAutoresizingMaskIntoConstraints = false

            let banner = NSTextField(wrappingLabelWithString: warning)
            banner.font = .systemFont(ofSize: 12, weight: .medium)
            banner.textColor = .secondaryLabelColor
            banner.translatesAutoresizingMaskIntoConstraints = false
            bannerHost.addSubview(banner)
            content.addSubview(bannerHost)
            NSLayoutConstraint.activate([
                bannerHost.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
                bannerHost.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
                bannerHost.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
                banner.topAnchor.constraint(equalTo: bannerHost.topAnchor, constant: 7),
                banner.bottomAnchor.constraint(equalTo: bannerHost.bottomAnchor, constant: -7),
                banner.leadingAnchor.constraint(equalTo: bannerHost.leadingAnchor, constant: 12),
                banner.trailingAnchor.constraint(equalTo: bannerHost.trailingAnchor, constant: -12),
            ])
            canvasTop = bannerHost.bottomAnchor
        } else {
            canvasTop = content.topAnchor
        }

        // Floating macOS translucent glass dock pill (CleanShot X / Shottr style).
        toolbar.material = .hudWindow
        toolbar.blendingMode = .withinWindow
        toolbar.state = .active
        toolbar.wantsLayer = true
        toolbar.layer?.cornerRadius = 16
        toolbar.layer?.masksToBounds = true
        toolbar.layer?.borderWidth = 1
        toolbar.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        toolbar.layer?.shadowColor = NSColor.black.cgColor
        toolbar.layer?.shadowOpacity = 0.22
        toolbar.layer?.shadowRadius = 22
        toolbar.layer?.shadowOffset = CGSize(width: 0, height: -6)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(toolbar)
        toolbar.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self,
            userInfo: nil
        ))

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(stack)

        // Zone 1: Core Annotation Tools (mainstream ergonomic order)
        let toolsRow = makeRow(spacing: 2)
        for tool in Self.toolbarTools {
            let button = makeButton(
                title: tool.displayName,
                symbol: symbol(for: tool),
                action: #selector(selectTool(_:))
            )
            button.tag = EtchTool.allCases.firstIndex(of: tool) ?? 0
            button.setAccessibilityHelp(toolHelp(for: tool))
            toolButtons[tool] = button
            toolsRow.addArrangedSubview(button)
        }

        // Zone 2: Color Swatch + Style Popover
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
        color.widthAnchor.constraint(equalToConstant: 76).isActive = true
        color.heightAnchor.constraint(equalToConstant: 32).isActive = true
        color.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        for (index, preset) in settings.settings.colorPresets.enumerated() {
            color.addItem(withTitle: preset.hex)
            color.lastItem?.tag = index
            color.lastItem?.image = makeSwatchImage(for: preset)
        }
        colorButton = color
        selectColor(at: 0)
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

        // Zone 3: Undo / Redo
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

        // Zone 4: Compact Zoom Controls
        let viewportRow = makeRow(spacing: 1)
        viewportRow.addArrangedSubview(makeButton(
            title: "缩小",
            symbol: "minus.magnifyingglass",
            action: #selector(zoomOut),
            help: "缩小（⌘− / ⌘滚轮 / 捏合）",
            width: 30
        ))
        let zoom = NSTextField(labelWithString: "100%")
        zoom.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        zoom.alignment = .center
        zoom.textColor = .secondaryLabelColor
        zoom.toolTip = "点击适应窗口（⌘0）"
        zoom.translatesAutoresizingMaskIntoConstraints = false
        zoom.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let fitClick = NSClickGestureRecognizer(target: self, action: #selector(zoomToFit))
        zoom.addGestureRecognizer(fitClick)
        zoomLabel = zoom
        viewportRow.addArrangedSubview(zoom)
        viewportRow.addArrangedSubview(makeButton(
            title: "放大",
            symbol: "plus.magnifyingglass",
            action: #selector(zoomIn),
            help: "放大（⌘+ / ⌘滚轮 / 捏合）",
            width: 30
        ))
        viewportRow.addArrangedSubview(makeButton(
            title: "适应窗口",
            symbol: "arrow.down.right.and.arrow.up.left",
            action: #selector(zoomToFit),
            help: "适应窗口（⌘0）",
            width: 30
        ))

        // Zone 5: Output Actions (Utility icons + Prominent Copy & Save + Discard)
        let outputRow = makeRow(spacing: 5)
        outputRow.addArrangedSubview(makeButton(
            title: "钉图",
            symbol: "pin",
            action: #selector(pinImage),
            help: "钉在屏幕上"
        ))
        if settings.settings.ocrEnabled {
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
        copyButton = copy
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
            width: 30
        )
        outputControls = outputRow.arrangedSubviews.compactMap { $0 as? NSControl }
        discardButton = discard
        outputRow.addArrangedSubview(discard)

        let compact = makeCompactToolsButton()
        compactToolsButton = compact
        stack.addArrangedSubview(compact)
        fullToolbarViews = [
            toolsRow, separator(),
            styleRow, separator(),
            historyRow, separator(),
            viewportRow, separator(),
        ]
        fullToolbarViews.forEach(stack.addArrangedSubview)
        stack.addArrangedSubview(outputRow)

        let toolbarTrailing = stack.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -10)
        toolbarTrailing.priority = .defaultHigh
        let toolbarMinLeading = toolbar.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 14)
        let toolbarMaxTrailing = toolbar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: canvasTop),
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -12),
            toolbar.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            toolbarMinLeading,
            toolbarMaxTrailing,
            toolbar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            toolbar.heightAnchor.constraint(equalToConstant: 52),
            stack.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 10),
            toolbarTrailing,
            stack.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
        ])

        content.addSubview(hoverHint)
        hoverHint.isHidden = true

        canvas.onError = { [weak self] error in
            self?.showFeedback(error.localizedDescription, error: true)
        }
        canvas.onChange = { [weak self] in
            self?.updateToolSelection()
        }
        canvas.onZoomChanged = { [weak self] percent in
            self?.zoomLabel?.stringValue = "\(Int(percent.rounded()))%"
        }
        canvas.onCopy = { [weak self] in self?.copyImage() }
        canvas.onSave = { [weak self] in self?.saveImage() }
        canvas.onDiscard = { [weak self] in self?.discard() }
        zoom.stringValue = "\(canvas.displayedZoomPercent)%"
        updateToolbarLayout()
        updateToolSelection()
    }

    private func toolHelp(for tool: EtchTool) -> String {
        switch tool {
        case .arrow: "箭头  A · 从箭头尖端拖到线尾"
        case .note: "备注  N · 拖出备注框，⌘± 实时调字号，可连续标注"
        case .step: "步骤  S · 拖出编号，单击编号改号，可连续标注"
        default: "\(tool.displayName)  \(tool.keyEquivalent.uppercased())"
        }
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
    ) -> NSButton {
        let button = NSButton(
            image: NSImage(
                systemSymbolName: symbol,
                accessibilityDescription: title
            ) ?? NSImage(),
            target: self,
            action: action
        )
        button.setAccessibilityLabel(title)
        button.bezelStyle = .texturedRounded
        button.controlSize = .small
        button.title = showsTitle ? title : ""
        button.font = .systemFont(ofSize: 12, weight: .semibold)
        button.imagePosition = showsTitle ? .imageLeading : .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.bezelColor = primaryAccent ? .controlAccentColor : nil
        button.contentTintColor = primaryAccent ? .white : .secondaryLabelColor
        button.setAccessibilityHelp(help ?? title)
        hoverControls.append(button)
        button.translatesAutoresizingMaskIntoConstraints = false
        let resolvedWidth = width ?? (showsTitle ? 62 : 32)
        button.widthAnchor.constraint(equalToConstant: resolvedWidth).isActive = true
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return button
    }

    public override func mouseMoved(with event: NSEvent) { updateHoverHint(at: event.locationInWindow) }
    public override func mouseEntered(with event: NSEvent) { updateHoverHint(at: event.locationInWindow) }
    public override func mouseExited(with event: NSEvent) { updateHoverHint(at: event.locationInWindow) }

    private func updateHoverHint(at location: CGPoint) {
        guard
            toolbar.bounds.contains(toolbar.convert(location, from: nil)),
            let content = window?.contentView,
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
        hoverHint.show(name, above: toolbar, centeredOn: control, in: content)
    }

    private func hideHoverHint() {
        guard hoveredControl != nil else { return }
        hoveredControl = nil
        hoverHint.isHidden = true
    }

    public func windowDidResignKey(_ notification: Notification) { hideHoverHint() }

    private func separator() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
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
        menu.addItem(withTitle: "工具", action: nil, keyEquivalent: "")
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        for tool in Self.toolbarTools {
            let entry = item(tool.displayName, #selector(selectCompactTool(_:)))
            entry.tag = EtchTool.allCases.firstIndex(of: tool) ?? 0
            compactToolItems[tool] = entry
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let colors = NSMenu()
        for (index, preset) in settings.settings.colorPresets.enumerated() {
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

    private func updateToolbarLayout() {
        hideHoverHint()
        let compact = (window?.contentView?.bounds.width ?? 1140) < Self.compactBreakpoint
        compactToolsButton?.isHidden = !compact
        fullToolbarViews.forEach { $0.isHidden = compact }
    }

    public func windowDidResize(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        updateToolbarLayout()
    }

    private func symbol(for tool: EtchTool) -> String {
        switch tool {
        case .select: "cursorarrow"
        case .note: "text.bubble"
        case .step: "number.circle"
        case .rect: "rectangle"
        case .arrow: "arrow.up.right"
        case .text: "text.cursor"
        case .highlight: "light.max"
        case .marker: "highlighter"
        case .mosaic: "square.grid.3x3.fill"
        case .pen: "pencil"
        }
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
        updateToolSelection()
    }

    private func updateToolSelection() {
        let kind = canvas.styleKind
        styleButton?.isEnabled = kind != .select
        styleMenuItem?.isEnabled = kind != .select
        let hasInk = kind != .mosaic && kind != .highlight
        colorButton?.isEnabled = hasInk
        compactColors?.isEnabled = hasInk
        let current = canvas.currentStyle.color
        let preset = settings.settings.colorPresets.firstIndex(of: current)
        if let colorButton {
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
        for (tool, button) in toolButtons {
            let selected = tool == canvas.tool
            button.bezelColor = selected ? .controlAccentColor : nil
            button.contentTintColor = selected ? .white : .secondaryLabelColor
            compactToolItems[tool]?.state = selected ? .on : .off
        }
    }

    @objc private func selectColor(_ sender: NSPopUpButton) {
        selectColor(at: max(0, sender.indexOfSelectedItem))
    }

    @objc private func selectCompactColor(_ sender: NSMenuItem) {
        selectColor(at: sender.tag)
    }

    private func selectColor(at index: Int) {
        guard settings.settings.colorPresets.indices.contains(index) else { return }
        var style = canvas.currentStyle
        style.color = settings.settings.colorPresets[index]
        canvas.setStyle(style)
        colorButton?.selectItem(at: index)
    }

    @objc private func changeAllColors() {
        canvas.changeAllColors(canvas.currentStyle.color)
    }

    @objc private func showStyle() {
        guard canvas.styleKind != .select,
              let anchor = compactToolsButton?.isHidden == false ? compactToolsButton as NSView? : styleButton else { return }
        stylePopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = AnnotationStyleInspector(
            kind: canvas.styleKind, style: canvas.currentStyle, selected: canvas.styleTarget != nil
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

    @objc private func copyImage() { startOutput(.copy) }
    @objc private func saveImage() { startOutput(.save(directory: settings.settings.downloadDir)) }
    @objc private func pinImage() { startOutput(.pin) }
    @objc private func recognizeText() { startOutput(.recognizeText) }

    private func startOutput(_ action: EditorOutputAction) {
        guard outputJob == nil, !isFinishing else { return }
        let document: AnnotationDocument
        do {
            document = try canvas.outputDocument()
        } catch {
            showFeedback(error.localizedDescription, error: true)
            return
        }
        if case .copy = action { PerformanceProbe.mark("clipboard_begin") }
        if case .recognizeText = action { ocrPanel?.close() }
        showFeedback(action.progressMessage, error: false, duration: nil)
        updateOutputControls(isBusy: true)

        let id = UUID()
        let image = capture.image
        let directory = history.directory
        let recognize = recognizeTextInImage
        let task = Task.detached(priority: .userInitiated) {
            try EditorOutput.prepare(
                action, source: image, document: document,
                historyDirectory: directory, recognizeText: recognize
            )
        }
        outputJob = (id, task)
        Task { [weak self] in
            let result = await task.result
            guard let self, self.outputJob?.id == id, !self.isFinishing else {
                if case .success(let output) = result { output.discard() }
                return
            }
            self.outputJob = nil
            self.updateOutputControls(isBusy: false)
            if task.isCancelled {
                if case .success(let output) = result { output.discard() }
                self.showFeedback("已取消处理", error: false)
                return
            }
            do {
                try self.deliverOutput(result.get())
            } catch {
                self.showFeedback(error.localizedDescription, error: true)
            }
        }
    }

    private func updateOutputControls(isBusy: Bool) {
        outputControls.forEach { $0.isEnabled = !isBusy }
        copyButton?.bezelColor = isBusy ? nil : .controlAccentColor
        discardButton?.setAccessibilityHelp(isBusy ? "取消处理" : "丢弃")
        discardButton?.setAccessibilityLabel(isBusy ? "取消处理" : "丢弃")
    }

    private func deliverOutput(_ output: EditorOutput) throws {
        switch output {
        case .text(let text):
            guard let text else {
                showFeedback("这张截图中未识别到文字。", error: false)
                return
            }
            feedbackContainer?.removeFromSuperview()
            feedbackContainer = nil
            presentOCR(text)
        case .image(let delivery, let archive):
            let message: String
            do {
                message = try deliverImage(delivery)
            } catch {
                output.discard()
                throw error
            }
            do {
                try history.addPrepared(archive.get())
                finish(after: message)
            } catch {
                showFeedback("\(message) · 历史记录保存失败：\(error.localizedDescription)", error: true)
            }
        }
    }

    private func deliverImage(_ delivery: EditorOutput.Delivery) throws -> String {
        switch delivery {
        case .copy(let image, let payload):
            try NativeImage.writeToPasteboard(payload)
            PerformanceProbe.mark("clipboard_ready")
            onQuickPreview?(image)
            return "已复制到剪贴板"
        case .save(let png):
            let url = try png.commit()
            return "已保存到 \(url.lastPathComponent)"
        case .pin(let image):
            let pin = PinWindowController(image: image)
            PinWindowController.retain(pin)
            pin.show()
            return "已钉在屏幕"
        }
    }

    @objc private func discard() {
        guard !isFinishing else { return }
        if let outputJob {
            outputJob.task.cancel()
            showFeedback("正在取消处理…", error: false, duration: nil)
        } else {
            finish(after: nil)
        }
    }

    private func finish(after message: String?) {
        isFinishing = true
        if let message {
            showFeedback(message, error: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (message == nil ? 0 : 0.45)) {
            self.close()
        }
    }

    private func presentOCR(_ text: String) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "识别文字"
        panel.titlebarAppearsTransparent = true
        panel.hidesOnDeactivate = false

        let content = NSVisualEffectView()
        content.material = .underWindowBackground
        content.blendingMode = .behindWindow
        content.state = .active

        let scroll = NSTextView.scrollableTextView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        if let textView = scroll.documentView as? NSTextView {
            textView.string = text
            textView.isEditable = false
            textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            textView.textContainerInset = NSSize(width: 10, height: 10)
        }

        let countLabel = NSTextField(labelWithString: "共 \(text.count) 个字符")
        countLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        let copy = NSButton(title: "复制文字", target: self, action: #selector(copyOCRText))
        copy.bezelStyle = .rounded
        copy.bezelColor = .controlAccentColor
        copy.keyEquivalent = "\r"
        copy.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(scroll)
        content.addSubview(countLabel)
        content.addSubview(copy)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: copy.topAnchor, constant: -12),
            countLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            countLabel.centerYAnchor.constraint(equalTo: copy.centerYAnchor),
            copy.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            copy.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        recognizedText = text
        ocrPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func copyOCRText(_ sender: NSButton) {
        guard let recognizedText else { return }
        do {
            try copyRecognizedText(recognizedText)
            sender.title = "已复制"
        } catch {
            let alert = NSAlert(error: error)
            if let ocrPanel { alert.beginSheetModal(for: ocrPanel) }
        }
    }

    private func showFeedback(_ message: String, error: Bool, duration: TimeInterval? = 2.4) {
        guard let content = window?.contentView else { return }
        feedbackContainer?.removeFromSuperview()

        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.backgroundColor = (
            error
                ? NSColor.systemRed.withAlphaComponent(0.92)
                : NSColor(calibratedWhite: 0.09, alpha: 0.94)
        ).cgColor
        pill.layer?.cornerRadius = 15
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        pill.layer?.shadowColor = NSColor.black.cgColor
        pill.layer?.shadowOpacity = 0.24
        pill.layer?.shadowRadius = 12
        pill.layer?.shadowOffset = CGSize(width: 0, height: -3)
        pill.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)
        content.addSubview(pill)

        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            pill.bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -16),
            pill.heightAnchor.constraint(equalToConstant: 30),
            pill.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -40),
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -14),
            label.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        feedbackContainer = pill
        if let duration {
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self, weak pill] in
                guard let pill else { return }
                pill.removeFromSuperview()
                if self?.feedbackContainer === pill {
                    self?.feedbackContainer = nil
                }
            }
        }
    }

    public func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === ocrPanel {
            ocrPanel = nil
            recognizedText = nil
            return
        }
        isFinishing = true
        outputJob?.task.cancel()
        outputJob = nil
        stylePopover?.close()
        stylePopover = nil
        ocrPanel?.close()
        canvas.removeFromSuperview()
        onClose?()
    }
}

/// Nested controls can consume mouseMoved before it reaches the toolbar's responder.
private final class EditorWindow: NSWindow {
    var onPointerMoved: ((CGPoint) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .mouseMoved { onPointerMoved?(event.locationInWindow) }
        super.sendEvent(event)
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
