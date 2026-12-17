import AppKit

/// 应用顶层编排控制器（主线程运行）。
///
/// 负责菜单栏图标、全局快捷键、首页/设置/编辑器窗口生命周期，以及将采集事件转发给
/// `CaptureCoordinator`、`ScrollHUDController` 与 `DelayedCaptureController`。
@MainActor
public final class AppController: NSObject {
    private let paths = EtchPaths()
    private lazy var settingsStore = SettingsStore(path: paths.settings)
    private lazy var historyStore = HistoryStore(directory: paths.history)
    private let captureCoordinator = CaptureCoordinator()

    private let menus = AppMenus()
    private let quickPreview = QuickPreviewController()
    private var homeWindowController: HomeWindowController?
    private var editorWindowController: EditorWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var restoreHomeAfterCapture = false
    private var newCaptureID: UUID?
    private var historyImageTask: Task<Void, Never>?
    private let delayedCapture = DelayedCaptureController()
    private let scrollHUD = ScrollHUDController()

    public override init() {
        super.init()
        menus.install { [weak self] action in self?.perform(action) } state: { [weak self] in
            self?.menuState ?? .idle
        }
        NativeImage.startExternalApplicationTracking()
        configureCapture()
        registerHotKey()
    }

    public func applicationDidFinishLaunching() {
        PerformanceProbe.mark("app_launch")
        showHome()
        PerformanceProbe.mark("home_ready")
        DispatchQueue.main.async { [weak self] in
            self?.captureCoordinator.prepareOverlayWindow()
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed() -> Bool {
        false
    }

    public func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        showHome()
        return true
    }

    public func applicationShouldTerminate() -> NSApplication.TerminateReply {
        .terminateNow
    }

    public func prepareForTermination() {
        delayedCapture.clear()
        historyImageTask?.cancel()
        quickPreview.cancel()
        restoreHomeAfterCapture = false
        menus.uninstall()
        captureCoordinator.cancelScrollCapture()
        scrollHUD.hide()
        HotKeyManager.shared.unregister()
    }

    @objc public func showHome() {
        guard !captureCoordinator.isActive, !delayedCapture.isActive else { return }
        if let editorWindowController {
            editorWindowController.focus()
            return
        }
        let controller = homeWindowController ?? makeHomeController()
        homeWindowController = controller
        controller.show()
    }

    @objc public func captureNormal() {
        capture(.normal)
    }

    @objc public func captureScroll() {
        capture(.scroll)
    }

    @objc public func captureDelayed() {
        startCountdown(fromHome: false)
    }

    private func startCountdown(fromHome: Bool) {
        guard !delayedCapture.isActive, canStartCapture() else { return }
        restoreHomeAfterCapture = fromHome || homeWindowController?.window?.isKeyWindow == true
        hideHomeForCapture()
        delayedCapture.start()
    }

    @objc public func showSettings() {
        if let settingsWindowController {
            settingsWindowController.show()
            return
        }
        let controller = SettingsWindowController(
            settings: settingsStore.settings,
            onSave: { [weak self] value in
                guard let self else { return "Etch 已退出" }
                return self.applySettings(value)
            },
            onClose: { [weak self] in
                self?.settingsWindowController = nil
                self?.showHome()
            }
        )
        settingsWindowController = controller
        controller.show()
    }

    @objc public func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func capture(_ intent: CaptureIntent, fromHome: Bool = false) {
        guard canStartCapture() else { return }
        if !delayedCapture.isActive {
            restoreHomeAfterCapture = fromHome || homeWindowController?.window?.isKeyWindow == true
        }
        delayedCapture.clear()
        captureCoordinator.begin(intent)
    }

    private func returnFromCapture() {
        if restoreHomeAfterCapture { showHome() }
        restoreHomeAfterCapture = false
    }

    private func canStartCapture() -> Bool {
        if let editorWindowController {
            editorWindowController.explainCaptureBlocked()
            return false
        }
        return !captureCoordinator.isActive
    }

    private func configureCapture() {
        delayedCapture.onFire = { [weak self] in
            self?.captureCoordinator.begin(.normal)
        }
        delayedCapture.onCancel = { [weak self] in
            self?.returnFromCapture()
        }
        scrollHUD.onToggleAutoScroll = { [weak self] in
            self?.captureCoordinator.toggleAutoScroll()
        }
        scrollHUD.onFinish = { [weak self] in
            self?.captureCoordinator.finishScrollCapture()
        }
        scrollHUD.onCancel = { [weak self] in
            self?.captureCoordinator.cancelScrollCapture()
        }
        captureCoordinator.onWillCapture = { [weak self] in
            self?.hideHomeForCapture()
        }
        captureCoordinator.onCancel = { [weak self] in
            self?.endScrollPresentation()
            self?.returnFromCapture()
        }
        captureCoordinator.onScrollSessionStarted = { [weak self] pid, rect in
            guard let self else { return }
            self.scrollHUD.show(targetPID: pid, selectionRect: rect)
            self.menus.showIndicator(self.scrollHUD.state.phase)
        }
        captureCoordinator.onScrollSessionFinishing = { [weak self] in
            guard let self else { return }
            self.scrollHUD.markFinishing()
            self.menus.showIndicator(self.scrollHUD.state.phase)
        }
        captureCoordinator.onScrollProgress = { [weak self] accepted, fallback in
            self?.scrollHUD.updateProgress(accepted: accepted, fallback: fallback)
        }
        captureCoordinator.onScrollPreview = { [weak self] image, extendingUp in
            self?.scrollHUD.updatePreview(image, extendingUp: extendingUp)
        }
        captureCoordinator.onScrollActivity = { [weak self] in
            self?.scrollHUD.markScrollActivity()
        }
        captureCoordinator.onAutoScrollChanged = { [weak self] isAutoScrolling in
            self?.scrollHUD.setAutoScrolling(isAutoScrolling)
        }
        captureCoordinator.onScrollNotice = { [weak self] message, warning in
            self?.scrollHUD.updateNotice(message, warning: warning)
        }
        captureCoordinator.onError = { [weak self] error in
            self?.endScrollPresentation()
            self?.presentError(error)
            self?.showHome()
        }
        captureCoordinator.onComplete = { [weak self] output in
            guard let self else { return }
            self.endScrollPresentation()
            self.openEditor(output)
        }
    }

    private func openEditor(_ output: CaptureOutput) {
        do {
            let controller = try EditorWindowController(
                capture: EditorCapture(
                    document: AnnotationDocument(imageW: output.image.width, imageH: output.image.height),
                    image: output.image,
                    warning: output.warning
                ),
                settings: settingsStore,
                history: historyStore
            )
            let previousID = historyStore.list().first?.id
            controller.onClose = { [weak self] in
                if let newest = self?.historyStore.list().first?.id, newest != previousID {
                    self?.newCaptureID = newest
                }
                self?.editorWindowController = nil
                self?.returnFromCapture()
            }
            editorWindowController = controller
            controller.onQuickPreview = { [weak self] image in
                self?.quickPreview.show(image)
            }
            controller.show()
            PerformanceProbe.mark("editor_ready")
        } catch {
            presentError(error)
            showHome()
        }
    }

    private func makeHomeController() -> HomeWindowController {
        let view = HomeView(
            history: historyStore,
            captureHotKey: settingsStore.settings.hotkey,
            onCapture: { [weak self] in self?.capture(.normal, fromHome: true) },
            onScrollCapture: { [weak self] in self?.capture(.scroll, fromHome: true) },
            onDelayedCapture: { [weak self] in self?.startCountdown(fromHome: true) },
            onPinLatest: { [weak self] in self?.pinLatestScreenshot() },
            onSettings: { [weak self] in self?.showSettings() },
            onOpenHistory: { [weak self] id in self?.openHistory(id) },
            onDeleteHistory: { [weak self] id in
                guard let self else { return }
                do {
                    try self.historyStore.remove(id: id)
                } catch {
                    self.presentError(error, fallback: "无法删除这张截图，请重试。")
                }
            },
            onOpenPreview: { [weak self] image in self?.editFromHome(image) },
            selectText: settingsStore.settings.ocrEnabled,
            insertedID: newCaptureID
        )
        newCaptureID = nil
        let controller = HomeWindowController(homeView: view)
        controller.onClose = { [weak self] in
            self?.historyImageTask?.cancel()
            self?.homeWindowController = nil
        }
        return controller
    }

    private func openHistory(_ id: UUID) {
        guard canStartCapture() else { return }
        loadHistoryImage(id) { [weak self] image in self?.editFromHome(image) }
    }

    private func editFromHome(_ image: EtchImage) {
        guard canStartCapture(), !delayedCapture.isActive else { return }
        restoreHomeAfterCapture = true
        hideHomeForCapture()
        openEditor(CaptureOutput(image: image, warning: nil))
    }

    private func pinLatestScreenshot() {
        guard let entry = historyStore.list().first else { return }
        let selectText = settingsStore.settings.ocrEnabled
        loadHistoryImage(entry.id) { [weak self] image in
            self?.homeWindowController?.presentation.showPin(image, id: entry.id, selectText: selectText)
        }
    }

    private func loadHistoryImage(_ id: UUID, completion: @escaping (EtchImage) -> Void) {
        guard let entry = historyStore.list().first(where: { $0.id == id }) else { return }
        historyImageTask?.cancel()
        historyImageTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try HistoryStore.loadImage(entry) }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.historyImageTask = nil
            guard self.historyStore.list().contains(where: { $0.id == id }) else { return }
            do { completion(try result.get()) } catch { self.presentError(error, fallback: "无法打开这张截图，原图可能已被移除。") }
        }
    }

    private func applySettings(_ value: Settings) -> String? {
        do {
            if value.hotkey == settingsStore.settings.hotkey {
                try settingsStore.save(value)
            } else {
                try HotKeyManager.shared.register(value.hotkey) {
                    _ = try settingsStore.save(value)
                }
            }
            homeWindowController?.close()
            homeWindowController = nil
            return nil
        } catch {
            return error is HotKeyError || error is PreferenceError ? error.localizedDescription : "无法保存设置，请重试。"
        }
    }

    private func registerHotKey() {
        HotKeyManager.shared.onPress = { [weak self] in
            if ProcessInfo.processInfo.environment["ETCH_SCROLL_HOTKEY"] == "1" {
                self?.captureScroll()
            } else {
                self?.captureNormal()
            }
        }
        do {
            try HotKeyManager.shared.register(settingsStore.settings.hotkey)
        } catch {
            presentError(error)
        }
    }

    private var menuState: AppMenus.State {
        switch scrollHUD.state.phase {
        case .finishing: return .finishing
        case .capturing(let automatic): return .scrolling(automatic: automatic)
        case .idle:
            if delayedCapture.isActive { return .countdown }
            return captureCoordinator.isActive ? .selecting : .idle
        }
    }

    private func endScrollPresentation() {
        scrollHUD.hide()
        menus.showIndicator(.idle)
    }

    private func perform(_ command: AppMenus.Command) {
        switch command {
        case .home: showHome()
        case .normal: captureNormal()
        case .delayed: captureDelayed()
        case .scroll: captureScroll()
        case .settings: showSettings()
        case .finish: captureCoordinator.finishScrollCapture()
        case .toggle: captureCoordinator.toggleAutoScroll()
        case .cancel:
            if delayedCapture.isActive { delayedCapture.cancel() }
            else { captureCoordinator.cancelScrollCapture() }
        case .quit: quit()
        }
    }

    private func presentError(_ error: Error, fallback: String = "无法完成截图，请重新选择区域后再试。") {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let permission = error.localizedDescription.contains("屏幕录制权限")
        if permission {
            alert.messageText = "需要屏幕录制权限"
            alert.informativeText = "请在系统设置中允许 Etch 录制屏幕，然后重新打开 Etch。"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "关闭")
            if alert.runModal() == .alertFirstButtonReturn {
                NativeImage.openPermissionSettings()
            }
        } else {
            alert.messageText = error is HotKeyError ? error.localizedDescription : fallback
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }

    private func hideHomeForCapture() {
        quickPreview.cancel()
        historyImageTask?.cancel()
        historyImageTask = nil
        guard let window = homeWindowController?.window else { return }
        window.alphaValue = 0
        window.orderOut(nil)
        homeWindowController = nil
        if #unavailable(macOS 15.2) {
            // Older launch paths cannot exclude this process from the capture.
            NSApplication.shared.hide(nil)
        }
    }
}

public final class EtchApplicationDelegate: NSObject, NSApplicationDelegate {
    private var controller: AppController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = AppController()
        self.controller = controller
        NSApplication.shared.setActivationPolicy(.accessory)
        controller.applicationDidFinishLaunching()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        controller?.applicationShouldTerminateAfterLastWindowClosed() ?? false
    }

    public func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        controller?.applicationShouldHandleReopen(sender, hasVisibleWindows: flag) ?? true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        controller?.prepareForTermination()
    }

    public func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        controller?.applicationShouldTerminate() ?? .terminateNow
    }
}
