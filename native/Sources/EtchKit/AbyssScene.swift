import AppKit
import AVFoundation
import SwiftUI

/// The release bundle and the SwiftPM test executable have different resource roots.
enum AbyssArt {
    static func url(_ name: String, _ ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Abyss") { return url }
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        return Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Abyss")
    }

    static func image(_ name: String) -> CGImage? {
        guard let url = url(name, "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

enum CaptureCommand: CaseIterable {
    case area, scroll, delay

    var title: String {
        switch self {
        case .area: "框选截图"
        case .scroll: "滚动长截图"
        case .delay: "延迟 3 秒截图"
        }
    }

    var command: String {
        switch self {
        case .area: "etch capture --region"
        case .scroll: "etch capture --scroll"
        case .delay: "etch capture -t 3"
        }
    }

    var icon: EtchIcon {
        switch self {
        case .area: .area
        case .scroll: .scroll
        case .delay: .delay
        }
    }

    var key: KeyEquivalent {
        switch self {
        case .area: .return
        case .scroll: "s"
        case .delay: "d"
        }
    }

    var region: CGRect {
        switch self {
        case .area: CGRect(x: 0.179, y: 0.107, width: 0.723, height: 0.756)
        case .scroll: CGRect(x: 0.315, y: 0.086, width: 0.514, height: 0.83)
        case .delay: CGRect(x: 0.248, y: 0.104, width: 0.59, height: 0.64)
        }
    }
}

/// All distances use the top-left origin of the artwork, independent of display scale.
enum AbyssRegion {
    static let idle = CGRect(x: 0.235, y: 0.133, width: 0.64, height: 0.697)

    static func drag(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let rect = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
            .standardized.intersection(CGRect(origin: .zero, size: size))
        guard !rect.isEmpty else { return nil }
        return rect.applying(CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height))
    }

    static func pixels(_ region: CGRect, in size: CGSize) -> CGRect {
        region.applying(CGAffineTransform(scaleX: size.width, y: size.height))
            .integral.intersection(CGRect(origin: .zero, size: size))
    }

    static func crop(_ image: CGImage, to region: CGRect) -> EtchImage? {
        let bounds = pixels(region, in: CGSize(width: image.width, height: image.height))
        guard !bounds.isEmpty, let part = image.cropping(to: bounds),
              let data = NativeImage.pixelData(from: part) else { return nil }
        return RustStitcher.makeImage(data: data, width: UInt32(part.width), height: UInt32(part.height))
    }
}

/// Only a visible, active home window plays the silent eight-second loop. SwiftUI
/// never receives per-frame updates. Extract a single decoded frame on demand.
@MainActor
final class AbyssPlayback: ObservableObject {
    let poster = AbyssArt.image("poster")
    private(set) var player: AVQueuePlayer?
    private var loop: AVPlayerLooper?
    private var extraction: Task<Void, Never>?

    func update(playing: Bool) {
        guard playing else {
            player?.pause()
            return
        }
        if player == nil, let url = AbyssArt.url("abyss", "mov") {
            let queue = AVQueuePlayer()
            queue.isMuted = true
            queue.preventsDisplaySleepDuringVideoPlayback = false
            loop = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
            player = queue
        }
        player?.play()
    }

    func stop() {
        extraction?.cancel()
        extraction = nil
        player?.pause()
        loop?.disableLooping()
        player?.removeAllItems()
        player = nil
        loop = nil
    }

    func capture(_ region: CGRect, completion: @escaping (EtchImage) -> Void) {
        extraction?.cancel()
        let item = player?.currentItem
        let time = item?.currentTime() ?? .zero
        let source = item?.asset
        extraction = Task { [poster] in
            var frame = poster
            if let source, time.isNumeric {
                let generator = AVAssetImageGenerator(asset: source)
                generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
                generator.requestedTimeToleranceAfter = .zero
                if let result = try? await generator.image(at: time) { frame = result.image }
            }
            guard !Task.isCancelled, let frame else { return }
            let result = await Task.detached(priority: .userInitiated) {
                AbyssRegion.crop(frame, to: region)
            }.value
            if !Task.isCancelled, let result { completion(result) }
        }
    }
}

private final class AbyssSurface: NSView {
    let video = AVPlayerLayer()
    weak var playback: AbyssPlayback?
    var running = false {
        didSet {
            guard oldValue != running else { return }
            playback?.update(playing: running)
            video.player = playback?.player
        }
    }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = bounds
        CATransaction.commit()
    }
}

private struct AbyssVideo: NSViewRepresentable {
    let playback: AbyssPlayback
    let running: Bool

    func makeNSView(context: Context) -> AbyssSurface {
        let view = AbyssSurface()
        view.playback = playback
        view.wantsLayer = true
        view.layer?.contents = playback.poster
        view.layer?.contentsGravity = .resize
        view.video.videoGravity = .resize
        view.layer?.addSublayer(view.video)
        return view
    }

    func updateNSView(_ view: AbyssSurface, context: Context) {
        view.running = running
    }

    static func dismantleNSView(_ view: AbyssSurface, coordinator: ()) {
        view.video.player = nil
        view.playback?.stop()
    }
}

/// Own the pointer sequence so a drag in the scene cannot move the window.
private struct RegionInput: NSViewRepresentable {
    let onDrag: (CGRect?) -> Void
    let onEnd: (CGRect?) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.input = self }

    final class Surface: NSView {
        var input: RegionInput?
        private var start: CGPoint?
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .crosshair)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            start = convert(event.locationInWindow, from: nil)
        }

        override func mouseDragged(with event: NSEvent) {
            if let start {
                input?.onDrag(AbyssRegion.drag(from: start, to: convert(event.locationInWindow, from: nil), in: bounds.size))
            }
        }

        override func mouseUp(with event: NSEvent) {
            guard let start else { return }
            self.start = nil
            input?.onEnd(AbyssRegion.drag(from: start, to: convert(event.locationInWindow, from: nil), in: bounds.size))
        }

        override func cancelOperation(_ sender: Any?) {
            start = nil
            input?.onEnd(nil)
        }
    }
}

private struct Reticle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let length = min(16, min(rect.width, rect.height) / 3)
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                path.move(to: CGPoint(x: x + (x == rect.minX ? length : -length), y: y))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x, y: y + (y == rect.minY ? length : -length)))
            }
        }
        return path
    }
}

struct AbyssScene: View {
    let mode: CaptureCommand?
    let animated: Bool
    let scanLines: Bool
    let captured: (EtchImage) -> Void
    @Binding var selection: CGRect?
    @StateObject private var playback = AbyssPlayback()
    @State private var hovering = false
    @State private var progress: CGFloat = 0
    @State private var flash = false

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let rect = AbyssRegion.pixels(selection ?? mode?.region ?? AbyssRegion.idle, in: size)
            ZStack {
                AbyssVideo(playback: playback, running: animated && selection == nil)
                if scanLines {
                    Canvas { context, size in
                        var pattern = Path()
                        for y in stride(from: 2.0, to: size.height, by: 3) {
                            pattern.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
                        }
                        context.fill(pattern, with: .color(.black.opacity(0.15)))
                    }
                }
                LinearGradient(stops: [.init(color: .clear, location: 0.88),
                                       .init(color: Abyss.black, location: 1)], startPoint: .top, endPoint: .bottom)
                if selection != nil {
                    Path { path in
                        path.addRect(CGRect(origin: .zero, size: size))
                        path.addRect(rect)
                    }.fill(.black.opacity(0.4), style: FillStyle(eoFill: true))
                }
                finder
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .animation(animated && selection == nil ? .easeOut(duration: 0.36) : nil, value: rect)
                RadialGradient(colors: [Abyss.mint.opacity(flash ? 0.38 : 0), .clear],
                               center: .center, startRadius: 0, endRadius: size.width / 2)
                    .allowsHitTesting(false)
            }
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.17)],
                                 startPoint: .leading, endPoint: .trailing))
            .allowsHitTesting(false)
            .overlay {
                RegionInput(onDrag: { selection = $0 }, onEnd: { rect in
                    defer { selection = nil }
                    guard let rect, rect.width > 0.055, rect.height > 0.06 else { return }
                    playback.capture(rect) { image in
                        captured(image)
                        if animated { flash = true }
                    }
                })
                .onHover { hovering = $0 }
            }
            .task(id: flash) {
                guard flash else { return }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                withAnimation(.easeOut(duration: 0.38)) { flash = false }
            }
            .task(id: animated ? mode : nil) {
                progress = 0
                guard let mode, animated else { return }
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                withAnimation(.easeInOut(duration: mode == .scroll ? 1.23 : 0.55)) { progress = 1 }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("水母动画")
            .accessibilityHint("在画面内拖动可创建临时截图")
        }
        .clipped()
    }

    private var finder: some View {
        ZStack(alignment: .bottomTrailing) {
            if selection != nil {
                Rectangle().stroke(Abyss.pale, style: .init(lineWidth: 1, dash: [4, 4]))
            } else if mode != nil && animated {
                GeometryReader { proxy in
                    LinearGradient(colors: [.clear, Abyss.mint.opacity(0.24)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 36)
                        .overlay(alignment: .bottom) { Rectangle().fill(Abyss.pale).frame(height: 1) }
                        .offset(y: progress * proxy.size.height - 36)
                }.clipped()
            }
            Reticle().stroke(Abyss.pale, lineWidth: 2).shadow(color: Abyss.mint.opacity(0.52), radius: 4)
            if !hovering && selection == nil {
                EtchIcon.select.view(24).foregroundStyle(.white)
                    .shadow(color: .black, radius: 2).offset(x: 12, y: 15)
            }
        }
    }
}
