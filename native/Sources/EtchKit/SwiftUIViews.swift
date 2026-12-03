import AppKit
import SwiftUI

private final class SettingsViewModel: ObservableObject {
    @Published var hotkey: String
    @Published var downloadDirectory: String
    @Published var ocrEnabled: Bool
    @Published var presetText: String
    @Published var errorMessage: String?

    init(settings: Settings) {
        hotkey = settings.hotkey
        downloadDirectory = settings.downloadDir
        ocrEnabled = settings.ocrEnabled
        presetText = settings.colorPresets.map(\.hex).joined(separator: ", ")
    }
}

public struct SettingsView: View {
    @StateObject private var model: SettingsViewModel

    let onSave: (Settings) -> String?
    let onDismiss: () -> Void

    public init(
        settings: Settings,
        onSave: @escaping (Settings) -> String?,
        onDismiss: @escaping () -> Void
    ) {
        self.onSave = onSave
        self.onDismiss = onDismiss
        self._model = StateObject(wrappedValue: SettingsViewModel(settings: settings))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.15))
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Etch 设置")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                    Text("快捷键、导出位置、离线 OCR 与标注色板")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            Form {
                Section("截图") {
                    HStack(spacing: 10) {
                        TextField("全局快捷键", text: $model.hotkey, prompt: Text("例如 Alt+Space"))
                            .textFieldStyle(.roundedBorder)
                        Text(HotKeyManager.displayName(model.hotkey))
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.07))
                            )
                    }
                    HStack {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text(model.downloadDirectory)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("选择目录") {
                            chooseDirectory()
                        }
                    }
                }
                Section("本地能力") {
                    Toggle("启用本地 OCR（文字识别）", isOn: $model.ocrEnabled)
                    Text("仅在点击「识别文字」时以独立进程加载 Apple Vision，空闲不占内存且完全离线。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("标注颜色预设") {
                    TextField("十六进制颜色，以逗号分隔", text: $model.presetText)
                        .textFieldStyle(.roundedBorder)
                    let preview = parsedPresets
                    HStack(alignment: .center) {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 22, maximum: 26))],
                            alignment: .leading,
                            spacing: 6
                        ) {
                            ForEach(Array(preview.prefix(18).enumerated()), id: \.offset) { _, color in
                                Circle()
                                    .fill(Color(
                                        red: Double(color.r) / 255,
                                        green: Double(color.g) / 255,
                                        blue: Double(color.b) / 255
                                    ))
                                    .frame(width: 18, height: 18)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(.white.opacity(0.45), lineWidth: 1)
                                    )
                                    .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("恢复默认") {
                            model.presetText = EtchColor.defaults.map(\.hex).joined(separator: ", ")
                        }
                        .controlSize(.small)
                    }
                }
            }
            .formStyle(.grouped)

            if let errorMessage = model.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(errorMessage)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    let tokens = presetTokens
                    guard !tokens.isEmpty,
                          tokens.count == parsedPresets.count
                    else {
                        model.errorMessage = "颜色预设必须全部是有效的十六进制颜色"
                        return
                    }
                    let value = Settings(
                        hotkey: model.hotkey,
                        downloadDir: model.downloadDirectory,
                        colorPresets: parsedPresets,
                        ocrEnabled: model.ocrEnabled,
                        hotkeyRevision: 3
                    )
                    model.errorMessage = onSave(value)
                    if model.errorMessage == nil {
                        onDismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 26)
        .padding(.bottom, 20)
        .frame(width: 560, height: 515)
        .background(VisualEffectBackdrop(material: .underWindowBackground))
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let path = panel.url?.path {
            model.downloadDirectory = path
        }
    }

    private var presetTokens: [String] {
        model.presetText.split { $0 == "," || $0 == "，" }
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private var parsedPresets: [EtchColor] {
        presetTokens.compactMap(EtchColor.init(hex:))
    }
}

public final class HomeWindowController: NSWindowController, NSWindowDelegate {
    public var onClose: (() -> Void)?

    public init(homeView: HomeView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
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
        window.setContentSize(NSSize(width: 720, height: 500))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        window?.alphaValue = 1
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if #available(macOS 14.0, *) {
            NSApplication.shared.activate()
        } else {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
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
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 515),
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
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

public extension Notification.Name {
    static let etchHistoryChanged = Notification.Name("EtchHistoryChanged")
}
