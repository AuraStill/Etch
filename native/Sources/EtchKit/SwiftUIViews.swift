import AppKit
import SwiftUI

public final class HomeWindowController: NSWindowController, NSWindowDelegate {
    public var onClose: (() -> Void)?

    public init(homeView: HomeView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 708, height: 510),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Etch"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 410)
        window.contentViewController = NSHostingController(rootView: homeView)
        window.setContentSize(NSSize(width: 708, height: 510))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        if let window { EtchDesign.reveal(window, activate: true) }
    }

    public func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}

public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let onClose: () -> Void

    public init(
        settings: Settings,
        onSave: @escaping (Settings) -> String?,
        onClose: @escaping () -> Void
    ) {
        self.onClose = onClose
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 552, height: 490),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Etch 设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: SettingsView(
                settings: settings,
                onSave: onSave,
                onDismiss: { [weak window] in window?.close() }
            )
        )
        window.setContentSize(NSSize(width: 552, height: 490))
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        if let window { EtchDesign.reveal(window, activate: true) }
    }

    public func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

public extension Notification.Name {
    static let etchHistoryChanged = Notification.Name("EtchHistoryChanged")
}
