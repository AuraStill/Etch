import AppKit
import SwiftUI

@MainActor
final class RecentCaptures: ObservableObject {
    @Published private(set) var entries: [HistoryEntry]
    @Published private(set) var thumbnails: [UUID: NSImage] = [:]
    @Published private(set) var unavailable: Set<UUID> = []
    private let history: HistoryStore

    init(_ history: HistoryStore) {
        self.history = history
        entries = history.list()
    }

    func refresh() {
        let latest = history.list()
        guard entries != latest else { return }
        let ids = Set(latest.map(\.id))
        thumbnails = thumbnails.filter { ids.contains($0.key) }
        unavailable.formIntersection(ids)
        entries = latest
    }

    func loadPreviews() async {
        for entry in entries where thumbnails[entry.id] == nil {
            guard !Task.isCancelled else { return }
            let image = await Task.detached(priority: .utility) {
                HistoryStore.thumbnailCGImage(at: entry.thumbPath)
            }.value
            guard !Task.isCancelled, entries.contains(entry) else { return }
            if let image {
                thumbnails[entry.id] = NSImage(cgImage: image, size: .zero)
                unavailable.remove(entry.id)
            } else {
                unavailable.insert(entry.id)
            }
        }
    }
}

public struct HomeView: View {
    private let history: HistoryStore
    private let captureHotKey: String
    private let onCapture: () -> Void
    private let onScrollCapture: () -> Void
    private let onDelayedCapture: () -> Void
    private let onPinLatest: () -> Void
    private let onSettings: () -> Void
    private let onOpenHistory: (UUID) -> Void
    private let onDeleteHistory: (UUID) -> Void
    @StateObject private var recent: RecentCaptures
    @State private var deletion: HistoryEntry?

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
        _recent = StateObject(wrappedValue: RecentCaptures(history))
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                VStack(spacing: EtchDesign.gap) {
                    CaptureButton(hotkey: captureHotKey, action: onCapture)
                    HStack(spacing: EtchDesign.gap) {
                        CaptureOption(title: "滚动长截图", detail: "拼接网页或文档", symbol: "arrow.down.to.line",
                                      tint: .teal, action: onScrollCapture)
                        CaptureOption(title: "延迟 3 秒截图", detail: "留出时间展开菜单", symbol: "timer",
                                      tint: .orange, action: onDelayedCapture)
                    }
                }
                historySection
            }
            .frame(maxWidth: 900)
            .padding(.horizontal, EtchDesign.inset)
            .padding(.top, 10)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 480, idealWidth: 708, minHeight: 360, idealHeight: 510)
        .background(Color(nsColor: EtchDesign.workspace).ignoresSafeArea())
        .onAppear { recent.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .etchHistoryChanged)) { note in
            if note.object as? HistoryStore === history { recent.refresh() }
        }
        .task(id: recent.entries.map(\.id)) { await recent.loadPreviews() }
        .alert("删除这张历史截图？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { entry in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { onDeleteHistory(entry.id) }
        } message: { _ in
            Text("已导出到文件夹的图片会保留。")
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
            Text("Etch").font(.system(size: 23, weight: .bold, design: .rounded))
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Text(version).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: onSettings) {
                Label("设置", systemImage: "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 10).frame(height: 30)
            }
            .buttonStyle(.borderless)
            .help("设置（⌘,）")
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("最近截图").font(.system(size: EtchDesign.heading, weight: .semibold))
                Text("\(recent.entries.count) / \(HistoryStore.limit)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button(action: onPinLatest) {
                    Label("钉住最新截图", systemImage: "pin")
                        .font(.system(size: EtchDesign.caption, weight: .medium))
                }
                .buttonStyle(.borderless)
                .disabled(recent.entries.isEmpty)
                .help("让最新截图始终显示在其他窗口上方")
            }
            .frame(height: 26)
            if recent.entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 25, weight: .light))
                    Text("复制、保存或钉图后，可以在这里重新编辑最近三张截图。")
                        .font(.callout)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).frame(height: 145)
                .etchSurface()
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: EtchDesign.gap),
                                         count: HistoryStore.limit)) {
                    ForEach(recent.entries) { entry in
                        HistoryCard(entry: entry, thumbnail: recent.thumbnails[entry.id],
                                    unavailable: recent.unavailable.contains(entry.id),
                                    open: { onOpenHistory(entry.id) }, delete: { deletion = entry })
                    }
                }
            }
        }
    }
}

private struct CaptureButton: View {
    let hotkey: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "viewfinder")
                    .font(.system(size: 30, weight: .medium))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("框选截图").font(.system(size: 20, weight: .semibold))
                        Text(HotKeyManager.displayName(hotkey))
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                    }
                    Text("拖动选择区域，再标注或导出")
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.86))
                }
                .lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
                SelectionIllustration(hovering: hovering && !reduceMotion)
                    .frame(maxWidth: 190).accessibilityHidden(true)
            }
            .padding(.horizontal, 24)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 106)
            .background(LinearGradient(colors: [Color(red: 0.07, green: 0.20, blue: 0.24),
                                                Color(red: 0.05, green: 0.38, blue: 0.4)],
                                       startPoint: .leading, endPoint: .trailing))
            .clipShape(RoundedRectangle(cornerRadius: EtchDesign.panelRadius, style: .continuous))
            .brightness(hovering ? 0.035 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(EtchCardStyle())
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: EtchDesign.transition), value: hovering)
        .accessibilityLabel("框选截图")
        .accessibilityHint(HotKeyManager.displayName(hotkey))
        .keyboardShortcut(.return, modifiers: [])
    }
}

/// A small vector scene that demonstrates dragging a region. No image decoding on launch.
private struct SelectionIllustration: View {
    let hovering: Bool

    var body: some View {
        ZStack {
            Canvas { context, size in
                let w = size.width, h = size.height
                for x in stride(from: CGFloat(5), to: w, by: 12) {
                    for y in stride(from: CGFloat(5), to: h, by: 12) {
                        context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)),
                                     with: .color(.white.opacity(0.19)))
                    }
                }
                let box = CGRect(x: w * 0.18, y: 20, width: w * 0.64, height: h - 40)
                context.fill(Path(box), with: .color(.mint.opacity(0.18)))
                context.fill(Path(ellipseIn: CGRect(x: box.midX + 5, y: 30, width: 17, height: 17)),
                             with: .color(Color(red: 1, green: 0.85, blue: 0.57)))
                for (peak, base, opacity) in [(0.3, 63.0, 0.42), (0.8, 75.0, 0.78)] {
                    var path = Path()
                    path.move(to: CGPoint(x: box.minX, y: base))
                    path.addCurve(to: CGPoint(x: box.maxX, y: base - 4),
                                  control1: CGPoint(x: box.minX + box.width * peak, y: base - 44),
                                  control2: CGPoint(x: box.midX, y: base + 22))
                    path.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
                    path.addLine(to: CGPoint(x: box.minX, y: box.maxY))
                    context.fill(path, with: .color(.mint.opacity(opacity)))
                }
                context.stroke(Path(box), with: .color(.white.opacity(0.88)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                for x in [box.minX, box.maxX] {
                    for y in [box.minY, box.maxY] {
                        context.fill(Path(roundedRect: CGRect(x: x - 3, y: y - 3, width: 6, height: 6), cornerRadius: 1),
                                     with: .color(.white))
                    }
                }
            }
            GeometryReader { proxy in
                Image(systemName: "cursorarrow")
                    .font(.system(size: 21, weight: .medium))
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .position(x: proxy.size.width * 0.82 + (hovering ? 2 : 9), y: hovering ? 84 : 91)
            }
        }
    }
}

private struct CaptureOption: View {
    let title: String
    let detail: String
    let symbol: String
    let tint: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 36)
                    .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(detail).font(.system(size: EtchDesign.caption)).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 15)
            .frame(maxWidth: .infinity).frame(height: 72)
            .etchSurface(highlight: hovering)
        }
        .buttonStyle(EtchCardStyle())
        .onHover { hovering = $0 }
    }
}

private struct HistoryCard: View {
    let entry: HistoryEntry
    let thumbnail: NSImage?
    let unavailable: Bool
    let open: () -> Void
    let delete: () -> Void
    @State private var hovering = false

    var body: some View {
        let date = Date(timeIntervalSince1970: Double(entry.createdAt) / 1000)
        let dimensions = "\(entry.width) × \(entry.height)"
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    Color.primary.opacity(0.05)
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().scaledToFit()
                    } else if unavailable {
                        Label("无预览", systemImage: "photo").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(height: 96)
                .clipShape(RoundedRectangle(cornerRadius: EtchDesign.controlRadius))
                VStack(alignment: .leading, spacing: 2) {
                    Text(date, format: .dateTime.month().day().hour().minute())
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                    Text(dimensions)
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.leading, 4).padding(.trailing, 25)
                .lineLimit(1).minimumScaleFactor(0.85)
            }
            .padding(7)
            .etchSurface(highlight: hovering, radius: 14)
        }
        .buttonStyle(EtchCardStyle())
        .help("重新编辑  \(dimensions)")
        .accessibilityLabel("打开截图，\(dimensions)")
        .onHover { hovering = $0 }
        .overlay(alignment: .bottomTrailing) {
            Button(action: delete) {
                Image(systemName: "trash").frame(width: 28, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .accessibilityLabel("删除这张截图").help("从历史记录删除")
            .padding(6)
        }
    }
}
