// Build with benchmark-native.sh. No screen capture or general pasteboard access.
import AppKit
import QuartzCore

extension Bundle { static var module: Bundle { .main } }

let roundID = CommandLine.arguments[1]
let samples = Int(CommandLine.arguments[2])!
let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let version = CommandLine.arguments[3]
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

func tick() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func record(_ fixture: String, _ stage: String, _ i: Int, _ start: UInt64, _ end: UInt64, bytes: Int = 0) {
    guard i >= 0 else { return }
    print([version, roundID, fixture, stage, String(i), String(Double(end - start) / 1e6), String(bytes)].joined(separator: ","))
}

func image(_ bytes: Data, _ width: Int, _ height: Int) -> EtchImage {
    RustStitcher.makeImage(data: bytes, width: UInt32(width), height: UInt32(height))!
}

func fixtures() throws {
    let width = 1920, height = 4320
    var rows = Data(count: width * height * 4)
    rows.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo.etchRGBA.rawValue)!
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 2, y: -2)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 960, height: 2160).fill()
        let items = ["桌面截图和标注的比较方法", "Measuring input latency on high-density displays",
                     "时间、帧率和像素尺寸", "滚动方向改变时如何校验重叠区域", "A short guide to comparing image buffers",
                     "核对文字、线条和边界", "高分屏上的预览与拖选", "测试数据与观察结果"]
        var y = 15, n = 1
        while y < 2160 {
            let title = String(format: "%02d   %@", n, items[n % 8])
            (title as NSString).draw(at: NSPoint(x: 40, y: y), withAttributes: [
                .font: NSFont.boldSystemFont(ofSize: 24),
                .foregroundColor: NSColor(srgbRed: 0.03, green: 0.24, blue: 0.4, alpha: 1)])
            y += 42
            for i in 0..<(2 + (n * 7) % 4) {
                let t = i + n * 3
                let text = "\(items[t % 8])   ·   \(t)  /  112    \(items[(t*5+2) % 8])    \(1080+13*t) × \(640+9*n) px"
                (text as NSString).draw(at: NSPoint(x: 40, y: y), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black])
                y += 27
            }
            y += 22
            n += 1
        }
        context.flush()
    }
    try rows.write(to: directory.appendingPathComponent("page.rgba"))
    var text = Data()
    for y in 0..<2160 {
        for row in [y, y + 2160] {
            text.append(rows[(row * 7680)..<((row + 1) * 7680)])
        }
    }
    try text.write(to: directory.appendingPathComponent("text.rgba"))
    var gradient = Data(count: rows.count)
    gradient.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
        for y in 0..<2160 {
            for x in 0..<3840 {
                let u = Double(x) / 3840, v = Double(y) / 2160
                let a = sin(5*u + 6*v + sin(v*20 + u*3)), b = cos(4*v + 3*u + sin(u*14 + v*8))
                let offset = (y * 3840 + x) * 4
                bytes[offset] = UInt8(127 + 91*a + 30*b)
                bytes[offset+1] = UInt8(127 + 42*a - 79*b)
                bytes[offset+2] = UInt8(122 + 85*sin(v*7 + u*10) + 20*b)
                bytes[offset+3] = 255
            }
        }
    }
    try gradient.write(to: directory.appendingPathComponent("gradient.rgba"))
}

@MainActor
func clipboard(_ source: EtchImage, _ name: String) throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    var document = AnnotationDocument(imageW: source.width, imageH: source.height)
    if name == "annotated" {
        document.items = [
            Annotation(kind: .rect, common: .init(z: 1, color: .red),
                       rect: EtchRect(x: 125, y: 145, w: 920, h: 185), stroke: 6),
            Annotation(kind: .text, common: .init(z: 2, color: .blue), text: "复核文字和边界",
                       fontSize: 32, anchor: EtchPoint(x: 1200, y: 200)),
            Annotation(kind: .mosaic, common: .init(z: 3, color: .blue),
                       rect: EtchRect(x: 430, y: 870, w: 320, h: 160), block: 14)
        ]
    }
    for i in -3..<samples {
        try autoreleasepool {
            let start = tick()
            let output = try EditorOutput.prepare(.copy, source: source, document: document,
                                                  historyDirectory: directory, recognizeText: { _ in nil })
            let ready = tick()
            defer { output.discard() }
            #if BASELINE
            guard case .image(.copy(let raster, let payload), .success) = output else { fatalError() }
            #else
            guard case .clipboard(let raster, let payload) = output else { fatalError() }
            #endif
            board.clearContents()
            precondition(board.setData(payload.png, forType: .png))
            precondition(board.setData(payload.tiff, forType: .tiff))
            let written = tick()
            record(name, "prepare", i, start, ready, bytes: payload.png.count)
            record(name, "pasteboard", i, start, written)
            #if !BASELINE
            let archive = try HistoryStore.prepare(raster, in: directory) { try payload.png.write(to: $0) }
            archive.discard()
            #endif
            if i == 0 {
                precondition(board.data(forType: .png) == payload.png && board.data(forType: .tiff) == payload.tiff)
                for data in [payload.png, payload.tiff] {
                    let decoder = CGImageSourceCreateWithData(data as CFData, nil)!
                    let decoded = CGImageSourceCreateImageAtIndex(decoder, 0, nil)!
                    precondition(NativeImage.pixelData(from: decoded) == raster.rgba, "Roundtrip mismatch")
                }
            }
            guard document.items.isEmpty else { return }
            let t = tick()
            let png = try NativeImage.benchmarkPNG(source)
            record(name, "png", i, t, tick(), bytes: png.count)
        }
    }
}

final class BenchmarkPanel: NSPanel {
    override func makeKeyAndOrderFront(_ sender: Any?) { orderFrontRegardless() }
}

@MainActor
func overlay(_ source: EtchImage) throws {
    let frame = CGRect(x: -30000, y: -30000, width: 1920, height: 1080)
    let window = BenchmarkPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    window.ignoresMouseEvents = true
    window.hasShadow = false
    window.isOpaque = false
    window.backgroundColor = .clear
    window.isReleasedWhenClosed = false
    let overlay = try NativeOverlay(window: window, image: nil, scrollIntent: false) { _, _ in }
    defer { overlay.dismiss(); window.orderOut(nil) }
    let content = window.contentView!, view = content.subviews.first!
    func display() {
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        CATransaction.flush()
    }
    display()
    fputs("Overlay backing scale \(window.backingScaleFactor), size \(view.bounds.size)\n", stderr)
    for i in -3..<samples {
        // Each snapshot gets a fresh CGImage and provider, as in production.
        var pixels = source.rgba
        pixels[0] = UInt8(truncatingIfNeeded: i) // force a new allocation and contents
        let fresh = image(pixels, 3840, 2160)
        let start = tick()
        try overlay.updateImage(fresh)
        let installed = tick()
        display()
        let drawn = tick()
        record("text", "install", i, start, installed)
        record("text", "firstDraw", i, start, drawn)
    }
    func event(_ type: NSEvent.EventType, _ x: Int, _ y: Int) -> NSEvent {
        let position = view.convert(NSPoint(x: x, y: y), to: nil)
        return NSEvent.mouseEvent(with: type, location: position, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                  clickCount: 1, pressure: 1)!
    }
    view.mouseDown(with: event(.leftMouseDown, 90, 90))
    display()
    for i in -6..<(samples * 4) {
        autoreleasepool {
            let drag = event(.leftMouseDragged, 1080 + i * 5 % 700, 730 + i * 3 % 250)
            let start = tick()
            view.mouseDragged(with: drag)
            let layerDirty = view.layer?.needsDisplay() ?? false
            display()
            let end = tick()
            #if BASELINE
            precondition(layerDirty)
            #else
            precondition(!layerDirty)
            #endif
            precondition(view.layer?.needsDisplay() == false)
            record("text", "drag", i, start, end)
        }
    }
}

func crops(_ source: EtchImage) throws {
    for i in -4..<(samples * 2) {
        try autoreleasepool {
            for (name, rect) in [("crop", CaptureRect(x: 307, y: 415, w: 1920, h: 1080)),
                                 ("whole", CaptureRect(x: 0, y: 0, w: 3840, h: 2160))] {
                let start = tick()
                let result = try NativeImage.safeCrop(source, rect: rect)
                record("text", name, i, start, tick(), bytes: result.rgba.count)
                if i == 0 { precondition(NativeImage.pixelData(from: result.cgImage) == result.rgba) }
            }
        }
    }
}

func scroll() throws {
    let rows = try Data(contentsOf: directory.appendingPathComponent("page.rgba"))
    let frames = (0...12).map { offset -> EtchImage in
        let start = offset * 210 * 7680
        return image(rows.subdata(in: start..<(start + 1080 * 7680)), 1920, 1080)
    }
    for mixed in [false, true] {
        for i in -2..<samples {
            try autoreleasepool {
                let stitcher = try RustStitcher(image: frames[0])
                for j in 1...12 {
                    let begin = tick()
                    let status = try stitcher.matchFrame(frames[j])
                    let end = tick()
                    precondition(status == .pending || status == .appended)
                    if mixed {
                        let repeated = try stitcher.matchFrame(frames[j])
                        let done = tick()
                        precondition(repeated == .unchanged || repeated == .pending)
                        record("page", "repeated", i, end, done)
                        record("page", "pair", i, begin, done)
                    } else {
                        record("page", "moving", i, begin, end)
                    }
                }
                let result = try stitcher.finish()
                precondition(result.height == 3600 && result.rgba == rows.prefix(3600 * 7680))
            }
        }
    }
}

// Stop before the scheduled snapshot. Only the synchronous window/input
// setup is timed, excluding permission, display discovery and pixel capture.
@MainActor
func beginCapture() {
    let frame = CGRect(x: -30000, y: -30000, width: 1920, height: 1080)
    for i in -3..<samples {
        autoreleasepool {
            let coordinator = CaptureCoordinator(ensurePermission: { true }, displayUnderMouse: {
                .init(appKitFrame: frame, quartzFrame: frame)
            }) { _, _ in fatalError("Unexpected capture") }
            #if !BASELINE
            coordinator.prepareOverlayWindow()
            #endif
            let start = tick()
            coordinator.begin(.normal)
            let end = tick()
            precondition(coordinator.isActive && coordinator.overlayWindow?.isVisible == true)
            coordinator.cancelScrollCapture()
            record("window", "begin", i, start, end)
        }
    }
}

if roundID == "fixtures" { try fixtures(); exit(0) }
let source = image(try Data(contentsOf: directory.appendingPathComponent("text.rgba")), 3840, 2160)
let alternate = image(try Data(contentsOf: directory.appendingPathComponent("gradient.rgba")), 3840, 2160)
try MainActor.assumeIsolated {
    beginCapture()
    try overlay(source)
    try crops(source)
    try scroll()
    try clipboard(source, "text")
    try clipboard(alternate, "gradient")
    try clipboard(source, "annotated")
}
