import AppKit

/// Owns the menu-bar item and maps native actions to application intents.
/// Rebuilds from live state when opened, including a still-starting capture.
@MainActor
final class AppMenus: NSObject, NSMenuDelegate {
    enum Command { case home, normal, delayed, scroll, settings, finish, toggle, cancel, quit }
    enum State: Equatable { case idle, countdown, selecting, scrolling(automatic: Bool), finishing }

    private var statusItem: NSStatusItem?
    private var dispatch: ((Command) -> Void)?
    private var currentState: (() -> State)?

    func install(dispatch: @escaping (Command) -> Void, state: @escaping () -> State) {
        self.dispatch = dispatch
        currentState = state
        configureMainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = EtchIcon.jellyfish.image(18)
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "Etch 截图"
        }
        let menu = NSMenu()
        menu.delegate = self
        render(menu, state: state())
        item.menu = menu
        statusItem = item
    }

    func uninstall() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        dispatch = nil
        currentState = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        render(menu, state: currentState?() ?? .idle)
    }

    func showIndicator(_ phase: ScrollPresentation.Phase) {
        guard let item = statusItem else { return }
        item.length = phase == .idle ? NSStatusItem.squareLength : NSStatusItem.variableLength
        item.button?.title = phase == .idle ? "" : " 长截图"
        switch phase {
        case .idle: item.button?.toolTip = "Etch 截图"
        case .capturing: item.button?.toolTip = "Etch · 正在滚动长截图（点按菜单可完成或取消）"
        case .finishing: item.button?.toolTip = "Etch · 正在整理长截图…"
        }
    }

    func render(_ menu: NSMenu, state: State) {
        menu.removeAllItems()
        func status(_ title: String, _ icon: EtchIcon) {
            let label = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            label.image = icon.image()
            label.isEnabled = false
            menu.addItem(label)
            menu.addItem(.separator())
        }
        switch state {
        case .idle:
            menu.addItem(item("打开 Etch", .home, .jellyfish))
            menu.addItem(.separator())
            menu.addItem(item("截图", .normal, CaptureCommand.area.icon))
            menu.addItem(item("滚动长截图", .scroll, CaptureCommand.scroll.icon))
            menu.addItem(item("延迟 3 秒截图", .delayed, CaptureCommand.delay.icon))
            menu.addItem(.separator())
            menu.addItem(item("设置…", .settings, .settings))
        case .selecting, .countdown:
            status(state == .countdown ? "正在倒计时…" : "正在选区截图…", state == .countdown ? .delay : .area)
            menu.addItem(item("取消当前截图", .cancel, .close))
        case .scrolling(let automatic):
            status("正在滚动长截图", .recording)
            menu.addItem(item("完成长截图", .finish, .check))
            menu.addItem(item(automatic ? "停止自动滚动" : "开启自动滚动", .toggle,
                              automatic ? .stop : .play))
            menu.addItem(item("取消长截图", .cancel, .close))
        case .finishing: status("正在整理长截图…", .busy)
        }
        if state != .finishing { menu.addItem(.separator()) }
        menu.addItem(item("完全退出", .quit, .power))
    }

    private func item(_ title: String, _ command: Command, _ icon: EtchIcon) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(performCommand(_:)), keyEquivalent: "")
        item.representedObject = command
        item.target = self
        item.image = icon.image()
        return item
    }

    @objc private func performCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? Command else { return }
        dispatch?(command)
    }

    private func configureMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "Etch")
        let settingsItem = item("设置…", .settings, .settings)
        settingsItem.keyEquivalent = ","
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "隐藏 Etch",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let quitItem = item("完全退出 Etch", .quit, .power)
        quitItem.keyEquivalent = "q"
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
}
