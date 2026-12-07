import AppKit
import SwiftUI

private final class HomeViewModel: ObservableObject {
    @Published var recent: [HistoryEntry]
    @Published var thumbnails: [UUID: NSImage] = [:]

    @MainActor init(history: HistoryStore) {
        recent = history.list()
    }
}

struct VisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    init(
        material: NSVisualEffectView.Material = .underWindowBackground,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    ) {
        self.material = material
        self.blendingMode = blendingMode
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

private struct PressableCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .brightness(configuration.isPressed ? -0.04 : 0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

private struct SecondaryActionCard: View {
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(hovering ? 0.22 : 0.14))
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .offset(x: hovering ? 2 : 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        hovering ? tint.opacity(0.45) : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(hovering ? 0.10 : 0.04), radius: hovering ? 10 : 5, y: 2)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressableCardStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: hovering)
    }
}

private struct HistoryThumbnailCard: View {
    let entry: HistoryEntry
    let thumbnail: NSImage?
    let onOpen: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onOpen) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .padding(4)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 98)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hovering ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.06),
                            lineWidth: hovering ? 1.5 : 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(PressableCardStyle())
            .accessibilityLabel("打开截图，\(entry.width) × \(entry.height)")

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Date(timeIntervalSince1970: Double(entry.createdAt) / 1000), style: .time)
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.primary)
                    Text("\(entry.width) × \(entry.height)")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 2)
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(hovering ? Color.red.opacity(0.85) : .secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(hovering ? Color.red.opacity(0.10) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除这张截图")
                .help("删除这张历史截图")
            }
            .padding(.horizontal, 2)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    hovering ? Color.primary.opacity(0.16) : Color.primary.opacity(0.07),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(hovering ? 0.10 : 0.04), radius: hovering ? 10 : 4, y: 2)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: hovering)
    }
}

public struct HomeView: View {
    let history: HistoryStore
    let captureHotKey: String
    let onCapture: () -> Void
    let onScrollCapture: () -> Void
    let onDelayedCapture: () -> Void
    let onPinLatest: () -> Void
    let onSettings: () -> Void
    let onOpenHistory: (UUID) -> Void
    let onDeleteHistory: (UUID) -> Void

    @StateObject private var model: HomeViewModel
    @State private var heroHovering = false
    @State private var settingsHovering = false

    public init(
        history: HistoryStore,
        captureHotKey: String,
        onCapture: @escaping () -> Void,
        onScrollCapture: @escaping () -> Void,
        onDelayedCapture: @escaping () -> Void,
        onPinLatest: @escaping () -> Void,
        onSettings: @escaping () -> Void,
        onOpenHistory: @escaping (UUID) -> Void,
        onDeleteHistory: @escaping (UUID) -> Void
    ) {
        self.history = history
        self.captureHotKey = captureHotKey
        self.onCapture = onCapture
        self.onScrollCapture = onScrollCapture
        self.onDelayedCapture = onDelayedCapture
        self.onPinLatest = onPinLatest
        self.onSettings = onSettings
        self.onOpenHistory = onOpenHistory
        self.onDeleteHistory = onDeleteHistory
        self._model = StateObject(wrappedValue: HomeViewModel(history: history))
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerBar
                captureHeroSection
                recentSection
            }
            .padding(.horizontal, 26)
            .padding(.top, 30)
            .padding(.bottom, 24)
        }
        .frame(
            minWidth: 480, idealWidth: 720, maxWidth: .infinity,
            minHeight: 380, idealHeight: 500, maxHeight: .infinity
        )
        .background(VisualEffectBackdrop(material: .underWindowBackground))
        .onReceive(NotificationCenter.default.publisher(for: .etchHistoryChanged, object: history)) { _ in
            model.recent = history.list()
        }
        .task(id: model.recent.map(\.id)) {
            let entries = model.recent
            let ids = Set(entries.map(\.id))
            model.thumbnails = model.thumbnails.filter { ids.contains($0.key) }
            for entry in entries where model.thumbnails[entry.id] == nil {
                guard !Task.isCancelled else { return }
                let cgImage = await Task.detached(priority: .utility) {
                    HistoryStore.thumbnailCGImage(at: entry.thumbPath)
                }.value
                guard !Task.isCancelled else { return }
                if let cgImage {
                    model.thumbnails[entry.id] = NSImage(cgImage: cgImage, size: .zero)
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 42, height: 42)
                .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("Etch")
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                    Text(
                        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                            ?? "2.0.2"
                    )
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(0.07))
                        )
                }
                Text("原生 macOS 截图、标注与长截图工作台")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(action: onSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(settingsHovering ? .primary : .secondary)
                    .frame(width: 34, height: 34)
                    .background(
                        Circle()
                            .fill(.regularMaterial)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                Color.primary.opacity(settingsHovering ? 0.20 : 0.08),
                                lineWidth: 1
                            )
                    )
            }
            .buttonStyle(PressableCardStyle())
            .onHover { settingsHovering = $0 }
            .accessibilityLabel("设置")
            .help("设置（⌘,）")
        }
    }

    private var captureHeroSection: some View {
        VStack(spacing: 12) {
            Button(action: onCapture) {
                HStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(.white.opacity(0.16))
                        Image(systemName: "viewfinder")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 44, height: 44)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("框选截图")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                        Text("快速框选屏幕区域，立即标注、复制、保存或钉图")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.78))
                    }

                    Spacer()

                    Text(HotKeyManager.displayName(captureHotKey))
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(.white.opacity(0.18))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(.white.opacity(0.24), lineWidth: 1)
                        )
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 15)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.34, blue: 0.56),
                            Color(red: 0.10, green: 0.43, blue: 0.48),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(heroHovering ? 0.40 : 0.24), .white.opacity(0.05)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                )
                .shadow(
                    color: Color(red: 0.08, green: 0.30, blue: 0.46).opacity(heroHovering ? 0.34 : 0.22),
                    radius: heroHovering ? 16 : 10,
                    y: heroHovering ? 6 : 4
                )
                .brightness(heroHovering ? 0.04 : 0)
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(PressableCardStyle())
            .onHover { heroHovering = $0 }
            .animation(.easeOut(duration: 0.16), value: heroHovering)
            .accessibilityLabel("框选截图")

            HStack(spacing: 12) {
                SecondaryActionCard(
                    title: "滚动长截图",
                    subtitle: "智能对齐与自动滚动拼接",
                    icon: "arrow.down.to.line",
                    tint: Color(red: 0.16, green: 0.62, blue: 0.54),
                    action: onScrollCapture
                )
                SecondaryActionCard(
                    title: "延迟 3 秒截图",
                    subtitle: "预留时间展开菜单或弹窗",
                    icon: "timer",
                    tint: Color(red: 0.88, green: 0.52, blue: 0.18),
                    action: onDelayedCapture
                )
            }
        }
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Text("最近截图")
                    .font(.system(size: 14, weight: .semibold))
                if !model.recent.isEmpty {
                    Text("\(model.recent.count)/\(HistoryStore.limit)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Spacer()
                Button(action: onPinLatest) {
                    Label("钉住最新截图", systemImage: "pin")
                        .font(.system(size: 12, weight: .medium))
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(model.recent.isEmpty)
                .help("将最新截图固定在其他窗口上方")
            }

            if model.recent.isEmpty {
                VStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(0.05))
                            .frame(width: 42, height: 42)
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Text("暂无最近截图")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("复制、保存或钉图后，最近三张截图会保留在这里方便二次编辑。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.vertical, 24)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.regularMaterial.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            Color.primary.opacity(0.10),
                            style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                        )
                )
            } else {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                    spacing: 12
                ) {
                    ForEach(model.recent) { entry in
                        HistoryThumbnailCard(
                            entry: entry,
                            thumbnail: model.thumbnails[entry.id],
                            onOpen: { onOpenHistory(entry.id) },
                            onDelete: { onDeleteHistory(entry.id) }
                        )
                    }
                }
            }
        }
    }
}
