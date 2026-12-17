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

@MainActor
final class HomePresentation: ObservableObject {
    @Published var active = false
    @Published private(set) var pinnedID: UUID?
    private weak var pin: PinWindowController?

    func showPin(_ image: EtchImage, id: UUID, selectText: Bool) {
        let panel = PinWindowController(image: image, selectText: selectText)
        panel.onClose = { [weak self, weak panel] in
            guard let self, self.pin === panel else { return }
            self.pinnedID = nil
            self.pin = nil
        }
        pin = panel
        pinnedID = id
        PinWindowController.retain(panel)
        panel.show()
    }

    func unpin() {
        pin?.close()
    }
}

/// A crop of the illustration is a preview, never an insertion in the three-file archive.
struct HomePreview: Identifiable {
    let id = UUID()
    let date = Date()
    let image: EtchImage
}

struct HomeLayout {
    let width: CGFloat
    let height: CGFloat
    init(width: CGFloat, height: CGFloat) {
        self.width = min(width, 900)
        self.height = min(height, 628, max(410, self.width * 0.82))
    }
    var inset: CGFloat { min(30, width * 0.0385) }
    var gap: CGFloat { min(16, width * 0.0185) }
    var albumChrome: CGFloat { 38 + 5 + 20 }
    var thumbnail: CGSize {
        let w = (width - 2 * (inset + gap)) / 3
        // Keep the three commands reachable in a wide, short window.
        return CGSize(width: w, height: min(w / 2.07, height * 0.21, height - albumChrome - 276))
    }
    var stage: CGFloat { height - thumbnail.height - albumChrome }
    var panelWidth: CGFloat { max(192, width * 0.35) }
    var seaWidth: CGFloat { min(width * 0.68, stage * 1.55) }
    var buttonHeight: CGFloat { min(50, max(34, stage * 0.125)) }
    var flightOrigin: CGSize {
        CGSize(width: width - seaWidth * 0.44 - inset - thumbnail.width / 2,
               height: -stage * 0.52 - 43 - thumbnail.height / 2)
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
    private let onOpenPreview: ((EtchImage) -> Void)?
    private let selectText: Bool
    @ObservedObject var presentation = HomePresentation()
    @StateObject private var recent: RecentCaptures
    @State private var deletion: HistoryEntry?
    @State private var preview: HomePreview?
    @State private var insertion: UUID?
    @State private var hovered: CaptureCommand?
    @State private var focused: CaptureCommand?
    @State private var selection: CGRect?
    @State private var preferences = false
    @State private var completed = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("home.abyss.motion") private var motion: Bool?
    @AppStorage("home.abyss.scanlines") private var scanLines = true

    public init(
        history: HistoryStore,
        captureHotKey: String,
        onCapture: @escaping () -> Void,
        onScrollCapture: @escaping () -> Void,
        onDelayedCapture: @escaping () -> Void,
        onPinLatest: @escaping () -> Void,
        onSettings: @escaping () -> Void,
        onOpenHistory: @escaping (UUID) -> Void,
        onDeleteHistory: @escaping (UUID) -> Void,
        onOpenPreview: ((EtchImage) -> Void)? = nil,
        selectText: Bool = false,
        insertedID: UUID? = nil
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
        self.onOpenPreview = onOpenPreview
        self.selectText = selectText
        _recent = StateObject(wrappedValue: RecentCaptures(history))
        _insertion = State(initialValue: insertedID)
    }

    private var wantsMotion: Bool { motion ?? !reduceMotion }
    private var animated: Bool { wantsMotion && !lowPower && presentation.active }
    private var mode: CaptureCommand? { hovered ?? focused }
    private var latest: UUID? { preview?.id ?? recent.entries.first?.id }
    private var pinned: Bool { latest != nil && latest == presentation.pinnedID }

    public var body: some View {
        GeometryReader { proxy in
            let layout = HomeLayout(width: proxy.size.width, height: proxy.size.height)
            VStack(spacing: 0) {
                stage(layout)
                album(layout)
            }
            .frame(width: layout.width, height: layout.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) { settingsButton }
        }
        .frame(minWidth: 480, idealWidth: 708, minHeight: 410, idealHeight: 510)
        .background(Abyss.black)
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear { recent.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: .etchHistoryChanged)) { note in
            if note.object as? HistoryStore === history { recent.refresh() }
        }
        .task(id: recent.entries.map(\.id)) { await recent.loadPreviews() }
        .task(id: insertion) {
            guard let insertion, insertion == latest else { completed = false; return }
            completed = true
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            completed = false
            self.insertion = nil
        }
        .alert("删除这张历史截图？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { entry in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { onDeleteHistory(entry.id) }
        } message: { _ in
            Text("已导出到文件夹的图片会保留。")
        }
    }

    private var settingsButton: some View {
        HStack(spacing: 9) {
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Text("v" + version).font(.system(size: 11, design: .monospaced)).foregroundStyle(Abyss.dim)
            }
            Button {
                preferences.toggle()
            } label: {
                EtchIcon.settings.view(19).foregroundStyle(Abyss.pale)
                    .frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设置")
            .help("外观与设置（⌘,）")
            .popover(isPresented: $preferences, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 13) {
                    Text("外观设置").font(.headline)
                    Toggle("水母与命令动效", isOn: Binding(
                        get: { wantsMotion }, set: { motion = $0 }
                    ))
                    Toggle("扫描线", isOn: $scanLines)
                    if lowPower && wantsMotion {
                        Text("低电量模式已暂停动效").font(.caption).foregroundStyle(Abyss.dim)
                    }
                    if motion != nil {
                        Button("恢复跟随系统", action: { motion = nil }).buttonStyle(.link)
                    }
                    Divider()
                    Button {
                        preferences = false
                        onSettings()
                    } label: {
                        HStack { Text("全部设置…"); Spacer(); Text("⌘,").foregroundStyle(Abyss.dim) }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .toggleStyle(.switch).controlSize(.small).tint(Abyss.mint)
                .padding(18).frame(width: 218)
            }
        }
        .padding(.trailing, 14).padding(.top, 7)
    }

    private func stage(_ layout: HomeLayout) -> some View {
        ZStack(alignment: .trailing) {
            AbyssScene(mode: mode, animated: animated, scanLines: scanLines, captured: { image in
                let sample = HomePreview(image: image)
                preview = sample
                insertion = sample.id
            }, selection: $selection)
            .frame(width: layout.seaWidth)
            .overlay(alignment: .bottom) {
                if completed {
                    Label { Text(preview == nil ? "已添加到最近截图" : "已生成临时预览") } icon: { EtchIcon.check.view(14) }
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .foregroundStyle(Abyss.pale).background(Abyss.black.opacity(0.91), in: Capsule())
                        .overlay(Capsule().strokeBorder(Abyss.mint.opacity(0.35)))
                        .padding(.bottom, 32).allowsHitTesting(false)
                }
            }
            .animation(animated ? .easeOut(duration: 0.2) : nil, value: completed)

            VStack(alignment: .leading, spacing: 0) {
                if let mark = Abyss.mark {
                    Image(decorative: mark, scale: 1).resizable().interpolation(.high)
                        .frame(width: layout.stage * 0.48, height: layout.stage * 0.122)
                        .shadow(color: Abyss.mint.opacity(0.24), radius: 6)
                        .accessibilityLabel("Etch")
                }
                Spacer(minLength: 3)
                TerminalConsole(mode: mode, animated: animated, selection: selection, completed: completed)
                    .frame(height: min(80, layout.stage * 0.209))
                Spacer(minLength: 4)
                VStack(spacing: layout.stage < 310 ? 6 : 8) {
                    command(.area, key: HotKeyManager.displayName(captureHotKey), action: onCapture)
                        .frame(height: layout.buttonHeight + 5)
                    command(.scroll, key: "S", action: onScrollCapture).frame(height: layout.buttonHeight)
                    command(.delay, key: "D", action: onDelayedCapture).frame(height: layout.buttonHeight)
                }
            }
            .frame(width: layout.panelWidth)
            .padding(.leading, layout.inset)
            .padding(.top, max(40, layout.stage * 0.132)).padding(.bottom, layout.stage * 0.048)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: layout.stage)
    }

    private func command(_ command: CaptureCommand, key: String, action: @escaping () -> Void) -> some View {
        CommandButton(mode: command, shortcut: key, highlighted: mode == command,
                      animated: animated, action: action) { enabled in
            if enabled { focused = command } else if focused == command { focused = nil }
        }
        .onHover { over in
            if over { hovered = command } else if hovered == command { hovered = nil }
        }
    }

    private func album(_ layout: HomeLayout) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 10) {
                Text("最近截图").font(.system(size: 15, weight: .semibold))
                HStack(spacing: 3) {
                    ForEach(0..<HistoryStore.limit, id: \.self) { slot in
                        Rectangle().fill(Abyss.mint.opacity(slot < recent.entries.count + (preview == nil ? 0 : 1) ? 1 : 0.22))
                            .frame(width: 4, height: 11).rotationEffect(.degrees(14))
                    }
                }.accessibilityHidden(true)
                Spacer()
                Button {
                    if pinned { presentation.unpin() }
                    else if let preview {
                        presentation.showPin(preview.image, id: preview.id, selectText: selectText)
                    } else { onPinLatest() }
                } label: {
                    Label { Text(pinned ? "取消钉图" : "钉住最新截图") } icon: {
                        (pinned ? EtchIcon.unpin : .pin).view(16)
                    }
                        .font(.system(size: 12, weight: .medium)).frame(height: 32)
                }
                .buttonStyle(.plain).foregroundStyle(pinned ? Abyss.mint : Abyss.dim)
                .disabled(latest == nil)
                .help("让最新截图始终显示在其他窗口上方")
            }
            .frame(height: 38)
            if latest == nil {
                VStack(spacing: 7) {
                    EtchIcon.history.view(25).foregroundStyle(Abyss.pale)
                    Text("最近三张截图会显示在这里").font(.system(size: 13))
                }
                .foregroundStyle(Abyss.dim).frame(maxWidth: .infinity)
                .frame(height: layout.thumbnail.height)
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Abyss.mint.opacity(0.21),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
            } else {
                HStack(spacing: layout.gap) {
                    if let preview {
                        AlbumTile(date: preview.date, thumbnail: Image(decorative: preview.image.cgImage, scale: 1), animated: animated,
                                  temporary: true, open: { onOpenPreview?(preview.image) },
                                  remove: { self.preview = nil; insertion = nil })
                            .frame(width: layout.thumbnail.width, height: layout.thumbnail.height)
                            .modifier(Arrival(origin: layout.flightOrigin, play: animated && preview.id == insertion))
                            .id(preview.id).zIndex(1)
                    }
                    ForEach(recent.entries.prefix(HistoryStore.limit - (preview == nil ? 0 : 1))) { entry in
                        let thumbnail = recent.thumbnails[entry.id]
                        AlbumTile(date: Date(timeIntervalSince1970: Double(entry.createdAt) / 1000),
                                  thumbnail: thumbnail.map { Image(nsImage: $0) }, animated: animated, temporary: false,
                                  open: { onOpenHistory(entry.id) }, remove: { deletion = entry })
                            .frame(width: layout.thumbnail.width, height: layout.thumbnail.height)
                            .modifier(Arrival(origin: layout.flightOrigin,
                                play: animated && entry.id == insertion && thumbnail != nil))
                            .help("重新编辑  \(entry.width) × \(entry.height)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, layout.inset).padding(.bottom, 20)
    }
}

private struct Arrival: ViewModifier {
    let origin: CGSize
    let play: Bool
    @State private var flying = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(flying ? 0.87 : 1)
            .opacity(flying ? 0.28 : 1)
            .offset(flying ? origin : .zero)
            .task(id: play) {
                guard play else { flying = false; return }
                flying = true
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                withAnimation(.timingCurve(0.19, 0.84, 0.23, 1, duration: 0.51)) { flying = false }
            }
    }
}

private struct AlbumTile: View {
    let date: Date
    let thumbnail: Image?
    let animated: Bool
    let temporary: Bool
    let open: () -> Void
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: open) {
            GeometryReader { proxy in
                ZStack(alignment: .bottomLeading) {
                    Color.white.opacity(0.045)
                    if let thumbnail {
                        thumbnail.resizable().scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .scaleEffect(hovering && animated ? 1.04 : 1)
                    } else {
                        EtchIcon.photo.view(20).foregroundStyle(Abyss.dim)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    LinearGradient(colors: [.clear, .black.opacity(0.69)], startPoint: .center, endPoint: .bottom)
                    HStack {
                        Text(date, format: .dateTime.hour().minute()).monospacedDigit()
                        if temporary { Text("临时") }
                    }
                    .font(.system(size: 11, weight: .medium)).shadow(radius: 2)
                    .padding(.leading, 10).padding(.bottom, 8)
                }.foregroundStyle(.white)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(hovering ? Abyss.mint : .white.opacity(0.15), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(EtchCardStyle(animated: animated))
        .accessibilityLabel(temporary ? "编辑临时预览" : "编辑截图 \(date.formatted())")
        .overlay(alignment: .topTrailing) {
            Button(action: remove) {
                (temporary ? EtchIcon.close : .trash).view(15).foregroundStyle(.white)
                    .frame(width: 26, height: 26).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).padding(5)
                .opacity(hovering || temporary ? 1 : 0)
                .accessibilityLabel(temporary ? "关闭临时预览" : "从历史记录删除")
        }
        .onHover { hovering = $0 }
        .animation(animated ? .easeOut(duration: 0.18) : nil, value: hovering)
    }
}
