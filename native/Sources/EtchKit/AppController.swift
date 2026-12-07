import AppKit
import SwiftUI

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

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var homeWindowController: HomeWindowController?
    private var editorWindowController: EditorWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var quickPreviewController: PinWindowController?
    private var quickPreviewWorkItem: DispatchWorkItem?
    private var restoreHomeAfterCapture = false
    private var scrollSessionActive = false
    private var scrollAutoScrolling = false
    private var historyImageTask: Task<Void, Never>?
    private let delayedCapture = DelayedCaptureController()
    private let scrollHUD = ScrollHUDController()

    public override init() {
        super.init()
        configureMainMenu()
        NativeImage.startExternalApplicationTracking()
        configureCapture()
        configureStatusItem()
        registerHotKey()
    }

    public func applicationDidFinishLaunching() {
        PerformanceProbe.mark("app_launch")
        showHome()
        PerformanceProbe.mark("home_ready")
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
        quickPreviewWorkItem?.cancel()
        scrollSessionActive = false
        scrollAutoScrolling = false
        updateStatusItemForScrollCapture(active: false)
        captureCoordinator.cancelScrollCapture()
        scrollHUD.hide()
        HotKeyManager.shared.unregister()
    }

    @objc public func showHome() {
        guard !captureCoordinator.isActive else { return }
        if let editorWindowController {
            editorWindowController.focus()
            return
        }
        let controller = homeWindowController ?? makeHomeController()
        homeWindowController = controller
        controller.window?.alphaValue = 1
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
            self?.endScrollIndicatorState()
            self?.scrollHUD.hide()
            self?.returnFromCapture()
        }
        captureCoordinator.onScrollSessionStarted = { [weak self] pid, rect in
            self?.scrollSessionActive = true
            self?.scrollAutoScrolling = false
            self?.updateStatusItemForScrollCapture(active: true)
            self?.scrollHUD.show(targetPID: pid, selectionRect: rect)
        }
        captureCoordinator.onScrollSessionFinishing = { [weak self] in
            self?.scrollHUD.markFinishing()
        }
        captureCoordinator.onScrollProgress = { [weak self] accepted, fallback in
            self?.scrollHUD.updateProgress(accepted: accepted, fallback: fallback)
        }
        captureCoordinator.onScrollPreview = { [weak self] image, outputHeight in
            self?.scrollHUD.updatePreview(image, outputHeight: outputHeight)
        }
        captureCoordinator.onScrollActivity = { [weak self] in
            self?.scrollHUD.markScrollActivity()
        }
        captureCoordinator.onAutoScrollChanged = { [weak self] isAutoScrolling in
            self?.scrollAutoScrolling = isAutoScrolling
            self?.scrollHUD.setAutoScrolling(isAutoScrolling)
        }
        captureCoordinator.onScrollNotice = { [weak self] message, warning in
            self?.scrollHUD.updateNotice(message, warning: warning)
        }
        captureCoordinator.onError = { [weak self] error in
            self?.endScrollIndicatorState()
            self?.scrollHUD.hide()
            self?.presentError(error)
            self?.showHome()
        }
        captureCoordinator.onComplete = { [weak self] output in
            let fromScroll = self?.scrollSessionActive ?? false
            self?.endScrollIndicatorState()
            self?.scrollHUD.hide()
            self?.openEditor(output, fromScrollCapture: fromScroll)
        }
    }

    private func openEditor(_ output: CaptureOutput, fromScrollCapture: Bool = false) {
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
            controller.onClose = { [weak self] in
                self?.editorWindowController = nil
                self?.returnFromCapture()
            }
            editorWindowController = controller
            controller.onQuickPreview = { [weak self] image in
                self?.showQuickPreview(image)
            }
            controller.show()
            if fromScrollCapture, output.warning == nil {
                controller.showCompletionFeedback(
                    "长截图已完成（\(output.image.width) × \(output.image.height)）"
                )
            }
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
                    self.presentError(error)
                }
            }
        )
        let controller = HomeWindowController(homeView: view)
        controller.onClose = { [weak self] in
            self?.historyImageTask?.cancel()
            self?.homeWindowController = nil
        }
        return controller
    }

    private func openHistory(_ id: UUID) {
        guard canStartCapture() else { return }
        loadHistoryImage(id) { [weak self] image in
            guard let self else { return }
            self.restoreHomeAfterCapture = true
            self.hideHomeForCapture()
            self.openEditor(CaptureOutput(image: image, warning: nil))
        }
    }

    private func pinLatestScreenshot() {
        guard let entry = historyStore.list().first else { return }
        loadHistoryImage(entry.id) { image in
            let pin = PinWindowController(image: image)
            PinWindowController.retain(pin)
            pin.show()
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
            do { completion(try result.get()) } catch { self.presentError(error) }
        }
    }

    private func showQuickPreview(_ image: EtchImage) {
        quickPreviewWorkItem?.cancel()
        quickPreviewWorkItem = nil
        quickPreviewController?.close()
        quickPreviewController = nil

        let scale = min(1, 360 / CGFloat(image.width), 240 / CGFloat(image.height))
        let targetWidth = max(1, UInt32((CGFloat(image.width) * scale).rounded()))
        let targetHeight = max(1, UInt32((CGFloat(image.height) * scale).rounded()))
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let thumbnail = NativeImage.resized(
                image,
                width: targetWidth,
                height: targetHeight
            ) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.presentQuickPreview(thumbnail)
            }
        }
    }

    private func presentQuickPreview(_ thumbnail: EtchImage) {
        let preview = PinWindowController(image: thumbnail)
        PinWindowController.retain(preview)
        quickPreviewController = preview
        preview.show()
        if let window = preview.window,
           let visible = NativeImage.screenUnderMouse()?.visibleFrame {
            window.setFrameOrigin(
                NSPoint(
                    x: visible.maxX - window.frame.width - 24,
                    y: visible.minY + 24
                )
            )
        }
        let work = DispatchWorkItem { [weak self, weak preview] in
            preview?.close()
            if self?.quickPreviewController === preview {
                self?.quickPreviewController = nil
            }
        }
        quickPreviewWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: work)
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
            return error.localizedDescription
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

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            // Use the same source image as the home header so the 18pt menu-bar
            // rendering does not depend on an ICNS representation or crop it.
            let icon = Bundle.main.url(
                forResource: "etch-app-mark",
                withExtension: "png",
                subdirectory: "ReferenceAssets"
            ).flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage ?? NSImage()
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = false
            button.image = icon
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "Etch 截图"
        }
        let menu = NSMenu()
        menu.delegate = self
        rebuildStatusMenu(menu, scrollActive: false, captureActive: false, autoScrolling: false)
        item.menu = menu
        statusMenu = menu
        statusItem = item
    }

    private func endScrollIndicatorState() {
        scrollSessionActive = false
        scrollAutoScrolling = false
        updateStatusItemForScrollCapture(active: false)
    }

    func updateStatusItemForScrollCapture(active: Bool) {
        guard let item = statusItem else { return }
        if active {
            item.length = NSStatusItem.variableLength
            item.button?.title = " 长截图"
            item.button?.toolTip = "Etch · 正在滚动长截图（点按菜单可完成或取消）"
        } else {
            item.length = NSStatusItem.squareLength
            item.button?.title = ""
            item.button?.toolTip = "Etch 截图"
        }
    }

    func rebuildStatusMenu(
        _ menu: NSMenu,
        scrollActive: Bool,
        captureActive: Bool,
        autoScrolling: Bool
    ) {
        menu.removeAllItems()
        if scrollActive {
            let status = NSMenuItem(title: "● 正在滚动长截图", action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            menu.addItem(.separator())
            menu.addItem(menuItem("完成长截图", action: #selector(finishActiveScrollCapture)))
            menu.addItem(menuItem(
                autoScrolling ? "停止自动滚动" : "开启自动滚动",
                action: #selector(toggleActiveAutoScroll)
            ))
            menu.addItem(menuItem("取消长截图", action: #selector(cancelActiveCapture)))
            menu.addItem(.separator())
            menu.addItem(menuItem("完全退出", action: #selector(quit)))
            return
        }
        if captureActive {
            let status = NSMenuItem(title: "正在选区截图…", action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            menu.addItem(.separator())
            menu.addItem(menuItem("取消当前截图", action: #selector(cancelActiveCapture)))
            menu.addItem(.separator())
            menu.addItem(menuItem("完全退出", action: #selector(quit)))
            return
        }
        menu.addItem(menuItem("打开 Etch", action: #selector(showHome)))
        menu.addItem(menuItem("截图", action: #selector(captureNormal)))
        menu.addItem(menuItem("延迟 3 秒截图", action: #selector(captureDelayed)))
        menu.addItem(menuItem("滚动长截图", action: #selector(captureScroll)))
        menu.addItem(.separator())
        menu.addItem(menuItem("设置…", action: #selector(showSettings)))
        menu.addItem(.separator())
        menu.addItem(menuItem("完全退出", action: #selector(quit)))
    }

    @objc private func finishActiveScrollCapture() {
        captureCoordinator.finishScrollCapture()
    }

    @objc private func toggleActiveAutoScroll() {
        captureCoordinator.toggleAutoScroll()
    }

    @objc private func cancelActiveCapture() {
        captureCoordinator.cancelScrollCapture()
    }

    private func configureMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "Etch")
        let settingsItem = menuItem("设置…", action: #selector(showSettings))
        settingsItem.keyEquivalent = ","
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "隐藏 Etch",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let quitItem = NSMenuItem(
            title: "完全退出 Etch",
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(
            withTitle: "撤销",
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        let redo = NSMenuItem(
            title: "重做",
            action: Selector(("redo:")),
            keyEquivalent: "z"
        )
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: "剪切",
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        editMenu.addItem(
            withTitle: "复制",
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        editMenu.addItem(
            withTitle: "粘贴",
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        editMenu.addItem(
            withTitle: "全选",
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editMenuItem.submenu = editMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(
            withTitle: "最小化",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: "关闭",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        windowMenuItem.submenu = windowMenu
        NSApplication.shared.mainMenu = mainMenu
    }

    private func menuItem(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func presentError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Etch 操作失败"
        alert.informativeText = error.localizedDescription
        if error.localizedDescription.contains("屏幕录制权限") {
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "关闭")
            if alert.runModal() == .alertFirstButtonReturn {
                NativeImage.openPermissionSettings()
            }
        } else {
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }

    private func hideHomeForCapture() {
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

extension AppController: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        rebuildStatusMenu(
            menu,
            scrollActive: scrollSessionActive || captureCoordinator.isScrollCaptureActive,
            captureActive: captureCoordinator.isActive,
            autoScrolling: scrollAutoScrolling
        )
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
