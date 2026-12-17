import AppKit
import SwiftUI

public struct SettingsView: View {
    @State private var draft: SettingsDraft
    @State private var saveError: String?
    private let onSave: (Settings) -> String?
    private let onDismiss: () -> Void

    public init(settings: Settings, onSave: @escaping (Settings) -> String?, onDismiss: @escaping () -> Void) {
        _draft = State(initialValue: SettingsDraft(settings))
        self.onSave = onSave
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let validation = Result { try draft.validated() }
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Etch 设置").font(.system(size: 21, weight: .bold, design: .rounded))
                    VStack(spacing: 0) {
                        row("keyboard", "截图快捷键") {
                            TextField("例如 Alt+Space", text: $draft.value.hotkey)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 168)
                                .accessibilityLabel("全局快捷键")
                            Text(HotKeyManager.displayName(draft.value.hotkey))
                                .font(.system(size: 12, weight: .medium))
                                .frame(minWidth: 54, maxWidth: 92).lineLimit(1)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 6))
                        }
                        Divider()
                        row("folder", "保存位置") {
                            Text((draft.value.downloadDir as NSString).abbreviatingWithTildeInPath)
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                                .help(draft.value.downloadDir)
                            Button("更改…", action: chooseDirectory)
                        }
                        Divider()
                        row("text.viewfinder", "本地文字识别", detail: "在截图和钉图上拖选中英文，按 ⌘C 复制") {
                            Toggle("启用本地文字识别", isOn: $draft.value.ocrEnabled)
                                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 16).etchSurface()
                    palette
                }
                .padding(.horizontal, EtchDesign.inset)
                .padding(.top, 10).padding(.bottom, 16)
            }
            Divider()
            HStack(spacing: 10) {
                if case .failure(let error) = validation {
                    errorLabel(error.localizedDescription)
                } else if let saveError {
                    errorLabel(saveError)
                }
                Spacer(minLength: 0)
                Button("取消", action: onDismiss).keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard let value = try? validation.get() else { return }
                    saveError = onSave(value)
                    if saveError == nil { onDismiss() }
                }
                .disabled((try? validation.get()) == nil)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, EtchDesign.inset).frame(height: 60)
        }
        .frame(idealWidth: 552, idealHeight: 490)
        .background(Color(nsColor: EtchDesign.workspace).ignoresSafeArea())
        .onChange(of: draft) { _ in saveError = nil }
    }

    private func row<Content: View>(_ icon: String, _ title: String, detail: String? = nil,
                                    @ViewBuilder trailing: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 19)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }.fixedSize()
            Spacer(minLength: 4)
            trailing()
        }.frame(height: detail == nil ? 51 : 62)
    }

    private var palette: some View {
        let colors = draft.palette ?? []
        return VStack(alignment: .leading, spacing: EtchDesign.gap) {
            HStack {
                Text("标注色板").font(.headline)
                Text("点按设为首选色").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("恢复默认") { draft.resetPalette() }.buttonStyle(.link).font(.callout)
            }
            HStack(spacing: colors.count > 14 ? 4 : 10) {
                ForEach(Array(colors.prefix(Settings.maxPresetCount).enumerated()), id: \.offset) { index, color in
                    Button { draft.prefer(index) } label: {
                        Circle().fill(Color(cgColor: color.cgColor))
                            .overlay(Circle().strokeBorder(.primary.opacity(0.2), lineWidth: 0.5))
                            .padding(3)
                            .overlay(Circle().strokeBorder(index == 0 ? Color.accentColor : .clear, lineWidth: 1.5))
                            .frame(width: colors.count > 14 ? 22 : 28)
                    }
                    .buttonStyle(EtchCardStyle())
                    .help("\(color.hex) · 点按设为首选色，右键移除")
                    .accessibilityLabel((index == 0 ? "首选色 " : "设为首选色 ") + color.hex)
                    .contextMenu {
                        Button("移除 \(color.hex)", role: .destructive) { draft.remove(index) }
                            .disabled(colors.count == 1)
                    }
                }
            }.frame(height: 28)
            TextField("十六进制颜色，用逗号分隔", text: $draft.paletteText, axis: .vertical)
                .lineLimit(2...3)
                .font(.system(size: 12, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("色板十六进制颜色")
        }
        .padding(16).etchSurface()
    }

    private func errorLabel(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.circle")
            .font(.caption).foregroundStyle(.red).lineLimit(2).help(text)
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: draft.value.downloadDir, isDirectory: true)
        if panel.runModal() == .OK, let path = panel.url?.path {
            draft.value.downloadDir = path
        }
    }
}
