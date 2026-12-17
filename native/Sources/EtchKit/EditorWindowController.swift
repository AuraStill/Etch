import AppKit
import Foundation

/// Owns the editor session and commits prepared output only while it is current.
public final class EditorWindowController: NSWindowController, NSWindowDelegate {
    private let capture: EditorCapture
    private let settings: SettingsStore
    private let history: HistoryStore
    private let canvas: EditorCanvasView
    private let toolbar: EditorToolbar
    var stylePopover: NSPopover? { toolbar.stylePopover }
    private var feedbackContainer: NSView?
    private weak var selectionNotice: NSView?
    private var ocrController: OCRResultController?
    var ocrPanel: NSPanel? { ocrController?.window as? NSPanel }
    private let recognizeTextInImage: @Sendable (EtchImage) throws -> String?
    private let usesImageText: Bool
    private let copyRecognizedText: (String) throws -> Void
    private var outputJob: (id: UUID, task: Task<EditorOutput, Error>)?
    private var isFinishing = false
    private var archivingCopy = false
    public var onClose: (() -> Void)?
    public var onQuickPreview: ((EtchImage) -> Void)?

    public init(
        capture: EditorCapture,
        settings: SettingsStore,
        history: HistoryStore,
        recognizeText: (@Sendable (EtchImage) throws -> String?)? = nil,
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
        usesImageText = settings.settings.ocrEnabled && recognizeText == nil
        if let recognizeText {
            recognizeTextInImage = recognizeText
        } else {
            recognizeTextInImage = { try OCREngine.recognize($0) }
        }
        self.copyRecognizedText = copyRecognizedText
        let document = try RustDocument(
            width: capture.document.imageW,
            height: capture.document.imageH
        )
        let synced = try document.snapshot()
        let canvas = EditorCanvasView(
            image: capture.image,
            documentHandle: document,
            document: synced
        )
        self.canvas = canvas
        toolbar = EditorToolbar(canvas: canvas, preferences: settings.settings)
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
        window.backgroundColor = EtchDesign.workspace
        window.center()
        super.init(window: window)
        window.delegate = self
        window.onPointerMoved = { [weak toolbar] in toolbar?.updateHoverHint(at: $0) }
        buildInterface()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        focus()
        window?.makeFirstResponder(canvas)
        if usesImageText { canvas.imageText.start(capture.image) }
    }

    func focus() {
        if let window { EtchDesign.reveal(window, activate: true) }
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
            let bannerHost = EtchPanelView(withinWindow: true, radius: EtchDesign.controlRadius)
            bannerHost.translatesAutoresizingMaskIntoConstraints = false

            let banner = NSTextField(wrappingLabelWithString: warning)
            banner.font = .systemFont(ofSize: 12, weight: .medium)
            banner.textColor = .labelColor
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

        toolbar.install(in: content)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: canvasTop),
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: toolbar.view.topAnchor, constant: -10),
        ])
        toolbar.onOutput = { [weak self] in self?.startOutput($0) }
        toolbar.onSave = { [weak self] in self?.saveImage() }
        toolbar.onDiscard = { [weak self] in self?.discard() }
        canvas.onError = { [weak self] _ in
            self?.showFeedback("无法完成标注，请检查位置和内容。", error: true)
        }
        canvas.onCopy = { [weak self] in self?.copyImage() }
        canvas.imageText.onWaitingForText = { [weak self] waiting in
            self?.updateSelectionNotice(waiting: waiting)
        }
        canvas.onCopyText = { [weak self] text in
            guard let self, !self.isFinishing, self.window?.isKeyWindow == true else { return }
            do { try self.copyRecognizedText(text) }
            catch { self.showFeedback("无法复制文字，请重试。", error: true) }
        }
        canvas.onSave = { [weak self] in self?.saveImage() }
        canvas.onDiscard = { [weak self] in self?.discard() }
    }

    // Stay quiet during background recognition. Show a hint only when a
    // completed selection gesture has been waiting for a perceptible delay.
    private func updateSelectionNotice(waiting: Bool) {
        guard waiting else {
            if let selectionNotice, feedbackContainer === selectionNotice {
                selectionNotice.removeFromSuperview()
                feedbackContainer = nil
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.canvas.imageText.pendingSelection, self.outputJob == nil,
                  !self.isFinishing, self.feedbackContainer == nil else { return }
            self.showFeedback(EditorOutputAction.recognizeText.progressMessage, error: false, duration: nil)
            self.selectionNotice = self.feedbackContainer
        }
    }

    public func windowDidResize(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        toolbar.resize(to: window.contentView?.bounds.width ?? window.frame.width)
    }

    public func windowDidResignKey(_ notification: Notification) { toolbar.hideHoverHint() }

    private func copyImage() { startOutput(.copy) }
    private func saveImage() { startOutput(.save(directory: settings.settings.downloadDir)) }

    private func startOutput(_ action: EditorOutputAction) {
        guard outputJob == nil, !isFinishing, !archivingCopy else { return }
        let document: AnnotationDocument
        do {
            document = try canvas.outputDocument()
        } catch {
            showFeedback("请检查标注位置和内容后重试。", error: true)
            return
        }
        if case .copy = action { PerformanceProbe.mark("clipboard_begin") }
        if case .recognizeText = action {
            ocrPanel?.close()
            if document.items.isEmpty, canvas.imageText.ready {
                showText(canvas.imageText.allText)
                return
            }
        }
        toolbar.setBusy(true)

        let id = UUID()
        let image = capture.image
        let directory = history.directory
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.outputJob?.id == id, !self.isFinishing else { return }
            self.showFeedback(action.progressMessage, error: false, duration: nil)
        }
        let recognize = recognizeTextInImage
        let pendingText = document.items.isEmpty ? canvas.imageText.recognition : nil
        let task = Task.detached(priority: .userInitiated) {
            if case .recognizeText = action, let pendingText {
                let lines = try await pendingText.value
                try Task.checkCancellation()
                return EditorOutput.text(lines.isEmpty ? nil : lines.map(\.text).joined(separator: "\n"))
            }
            return try EditorOutput.prepare(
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
            self.toolbar.setBusy(false)
            if task.isCancelled {
                if case .success(let output) = result { output.discard() }
                self.showFeedback("已取消处理", error: false)
                return
            }
            do {
                try self.deliverOutput(result.get(), snapshot: document)
            } catch {
                self.showFeedback(action.failureMessage, error: true)
            }
        }
    }

    private func deliverOutput(_ output: EditorOutput, snapshot: AnnotationDocument) throws {
        switch output {
        case .text(let text):
            guard canvas.matchesExport(snapshot) else {
                showFeedback("图片已更改，请重新识别。", error: false)
                return
            }
            showText(text)
        case .clipboard(let image, let payload):
            try NativeImage.writeToPasteboard(payload)
            PerformanceProbe.mark("clipboard_ready")
            archivingCopy = true
            toolbar.setBusy(true)
            onQuickPreview?(image)
            showFeedback("已复制到剪贴板", error: false)
            Task { [weak self, history, png = payload.png] in
                let archived: Bool
                do {
                    try await history.archiveCopy(image, png: png)
                    archived = true
                } catch {
                    archived = false
                }
                guard let self, !self.isFinishing else { return }
                self.archivingCopy = false
                self.toolbar.setBusy(false)
                if archived {
                    self.finish(after: nil, snapshot: snapshot, delay: 0.45)
                } else {
                    self.showFeedback("已复制到剪贴板，但未能保存到历史记录。", error: true)
                }
            }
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
                finish(after: message, snapshot: snapshot)
            } catch {
                showFeedback("\(message)，但未能保存到历史记录。", error: true)
            }
        }
    }

    private func showText(_ text: String?) {
        guard let text else {
            showFeedback("未识别到文字", error: false)
            return
        }
        feedbackContainer?.removeFromSuperview()
        feedbackContainer = nil
        let controller = OCRResultController(text: text, copy: copyRecognizedText)
        controller.onClose = { [weak self] in self?.ocrController = nil }
        ocrController = controller
        controller.show()
    }

    private func deliverImage(_ delivery: EditorOutput.Delivery) throws -> String {
        switch delivery {
        case .save(let png):
            let url = try png.commit()
            return "已保存到 \(url.lastPathComponent)"
        case .pin(let image):
            let pin = PinWindowController(image: image, selectText: settings.settings.ocrEnabled)
            PinWindowController.retain(pin)
            pin.show()
            return "已钉在屏幕"
        }
    }

    private func discard() {
        guard !isFinishing else { return }
        if let outputJob {
            outputJob.task.cancel()
            showFeedback("正在取消处理…", error: false, duration: nil)
        } else {
            finish(after: nil)
        }
    }

    private func finish(
        after message: String?, snapshot: AnnotationDocument? = nil, delay: TimeInterval? = nil
    ) {
        if let snapshot, !canvas.matchesExport(snapshot) {
            showFeedback("已导出上一版，新增修改仍在编辑器中", error: false)
            return
        }
        isFinishing = true
        if let message {
            showFeedback(message, error: false)
        }
        let closeDelay = delay ?? (message == nil ? 0 : 0.45)
        DispatchQueue.main.asyncAfter(deadline: .now() + closeDelay) { [weak self] in
            guard let self else { return }
            if let snapshot, !self.canvas.matchesExport(snapshot) {
                self.isFinishing = false
                self.showFeedback("已导出上一版，新增修改仍在编辑器中", error: false)
                return
            }
            self.close()
        }
    }

    private func showFeedback(_ message: String, error: Bool, duration: TimeInterval? = 2.4) {
        guard let content = window?.contentView else { return }
        feedbackContainer?.removeFromSuperview()

        let pill = EditorNotice(message: message, error: error, busy: duration == nil)
        pill.present(in: content, above: toolbar.view)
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
        isFinishing = true
        outputJob?.task.cancel()
        outputJob = nil
        canvas.imageText.stop()
        toolbar.close()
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
