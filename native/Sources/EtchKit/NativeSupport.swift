import AppKit
import CEtchNativeSupport
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import os

public enum NativeCaptureError: LocalizedError {
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .failed(let message): message
        }
    }
}

public struct NativePasteboardPayload: Sendable {
    public let png: Data
    public let tiff: Data

    public init(png: Data, tiff: Data) {
        self.png = png
        self.tiff = tiff
    }
}

private func nativeError(_ value: UnsafeMutablePointer<CChar>?) -> String {
    guard let value else { return "原生操作失败" }
    defer { etch_capture_error_free(value) }
    return String(cString: value)
}

extension CGColorSpace {
    static let etchDeviceRGB = CGColorSpaceCreateDeviceRGB()
}

extension CGBitmapInfo {
    static let etchRGBA = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
    )
}

public enum NativeImage {
    public static func prewarmCapture() {
        guard #available(macOS 15.2, *), preflightPermission() else { return }
        _ = try? capture(rect: CGRect(x: 0, y: 0, width: 8, height: 8))
    }

    public static func capture(rect: CGRect) throws -> EtchImage {
        try captureResult(fallbackOnUnsupported: { try legacyCapture(rect: rect) }) { result in
            etch_capture_rect_rgba(
                rect.origin.x,
                rect.origin.y,
                rect.width,
                rect.height,
                result
            )
        }
    }

    static func captureBelowWindow(
        rect: CGRect,
        windowNumber: Int
    ) throws -> EtchImage {
        try captureResult { result in
            etch_capture_rect_below_window_rgba(
                rect.origin.x,
                rect.origin.y,
                rect.width,
                rect.height,
                UInt32(max(0, windowNumber)),
                result
            )
        }
    }

    static func captureProbe(rect: CGRect) throws -> EtchImage {
        try captureResult { result in
            etch_capture_rect_live_rgba(
                rect.origin.x,
                rect.origin.y,
                rect.width,
                rect.height,
                result
            )
        }
    }

    static func captureExcludingOwnWindows(rect: CGRect) throws -> EtchImage {
        let anchor = etch_top_own_window_id()
        return try captureResult { result in
            etch_capture_rect_below_window_rgba(
                rect.origin.x,
                rect.origin.y,
                rect.width,
                rect.height,
                anchor,
                result
            )
        }
    }

    static func captureWindow(_ windowID: UInt32, rect: CGRect) throws -> EtchImage {
        try captureResult { result in
            etch_capture_rect_window_rgba(
                windowID,
                rect.origin.x,
                rect.origin.y,
                rect.width,
                rect.height,
                result
            )
        }
    }

    private static func captureResult(
        fallbackOnUnsupported: (() throws -> EtchImage)? = nil,
        _ invoke: (UnsafeMutablePointer<EtchCaptureResult>) -> Int32
    ) throws -> EtchImage {
        var result = EtchCaptureResult()
        let status = invoke(&result)
        guard status == 0, let pixels = result.pixels else {
            let message = nativeError(result.error)
            result.error = nil
            etch_capture_result_free(&result)
            if status == -2, let fallbackOnUnsupported {
                return try fallbackOnUnsupported()
            }
            throw NativeCaptureError.failed(message)
        }
        return try image(from: result, pixels: pixels)
    }

    static func captureSignature(rect: CGRect) throws -> UInt64 {
        var signature: UInt64 = 0
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_capture_region_signature(
            rect.origin.x,
            rect.origin.y,
            rect.width,
            rect.height,
            &signature,
            &error
        )
        if status != 0 {
            throw NativeCaptureError.failed(nativeError(error))
        }
        return signature
    }

    static func signature(of image: EtchImage) -> UInt64 {
        let width = 32
        let height = 32
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace.etchDeviceRGB,
                bitmapInfo: CGBitmapInfo.etchRGBA.rawValue
            ) else { return }
            context.interpolationQuality = .low
            context.draw(
                image.cgImage,
                in: CGRect(
                    x: 0,
                    y: 0,
                    width: CGFloat(width),
                    height: CGFloat(height)
                )
            )
        }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in pixels {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    static func resized(
        _ image: EtchImage,
        width: UInt32,
        height: UInt32
    ) -> EtchImage? {
        guard width > 0, height > 0 else { return nil }
        if image.width == width, image.height == height {
            return image
        }
        guard let layout = RGBALayout(width: Int(width), height: Int(height)) else { return nil }
        var data = Data(count: layout.byteCount)
        let drew = data.withUnsafeMutableBytes {
            (raw: UnsafeMutableRawBufferPointer) -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: Int(width),
                height: Int(height),
                bitsPerComponent: 8,
                bytesPerRow: layout.rowBytes,
                space: CGColorSpace.etchDeviceRGB,
                bitmapInfo: CGBitmapInfo.etchRGBA.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .high
            context.setBlendMode(.copy)
            context.draw(
                image.cgImage,
                in: CGRect(
                    x: 0,
                    y: 0,
                    width: CGFloat(width),
                    height: CGFloat(height)
                )
            )
            return true
        }
        guard drew else { return nil }
        return RustStitcher.makeImage(
            data: data,
            width: width,
            height: height
        )
    }

    public static func displayImage(
        _ image: CGImage,
        maxDimension: Int = 2048
    ) -> CGImage {
        guard maxDimension > 0,
              max(image.width, image.height) > maxDimension
        else { return image }
        let scale = CGFloat(maxDimension)
            / CGFloat(max(image.width, image.height))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace.etchDeviceRGB,
            bitmapInfo: CGBitmapInfo.etchRGBA.rawValue
        ) else { return image }
        context.interpolationQuality = .high
        context.setBlendMode(.copy)
        context.draw(
            image,
            in: CGRect(x: 0, y: 0, width: width, height: height)
        )
        return context.makeImage() ?? image
    }

    private static func image(
        from result: EtchCaptureResult,
        pixels: UnsafeMutablePointer<UInt8>
    ) throws -> EtchImage {
        let data = Data(
            bytesNoCopy: pixels,
            count: result.length,
            deallocator: .free
        )
        let width = result.width
        let height = result.height
        var released = result
        released.pixels = nil
        released.length = 0
        etch_capture_result_free(&released)
        guard let image = RustStitcher.makeImage(
            data: data,
            width: width,
            height: height
        ) else {
            throw NativeCaptureError.failed("无法创建截图图像")
        }
        return image
    }

    public static func writePNG(_ image: EtchImage, to path: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let status = image.rgba.withUnsafeBytes { raw in
            path.withCString {
                etch_image_write_rgba_png(
                    $0,
                    raw.bindMemory(to: UInt8.self).baseAddress,
                    raw.count,
                    image.width,
                    image.height,
                    &error
                )
            }
        }
        if status != 0 {
            throw NativeCaptureError.failed(nativeError(error))
        }
    }

    public static func copyToPasteboard(_ image: EtchImage) throws {
        var error: UnsafeMutablePointer<CChar>?
        let status = image.rgba.withUnsafeBytes { raw in
            etch_image_copy_rgba_to_pasteboard(
                raw.bindMemory(to: UInt8.self).baseAddress,
                raw.count,
                image.width,
                image.height,
                &error
            )
        }
        if status != 0 {
            throw NativeCaptureError.failed(nativeError(error))
        }
    }

    public static func makePasteboardPayload(
        _ image: EtchImage
    ) throws -> NativePasteboardPayload {
        // A 4K TIFF alone is ~32 MiB. Overlap the two independent codecs
        // for typical screen captures, but cap peak memory on long scrolls.
        let bytes = image.rgba.count
        guard image.hasCanonicalPixels, (4 * 1024 * 1024...40 * 1024 * 1024).contains(bytes) else {
            return try NativePasteboardPayload(
                png: clipboardPNG(image), tiff: encodedData(image.cgImage, type: "public.tiff")
            )
        }
        let results = OSAllocatedUnfairLock(initialState: (
            png: Result<Data, Error>?.none, tiff: Result<Data, Error>?.none
        ))
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            if index == 0 {
                let png = Result { try clipboardPNG(image) }
                results.withLock { $0.png = png }
            } else {
                let tiff = Result { try encodedData(image.cgImage, type: "public.tiff") }
                results.withLock { $0.tiff = tiff }
            }
        }
        guard case let (png?, tiff?) = results.withLock({ $0 }) else {
            throw NativeCaptureError.failed("无法编码剪贴板图像")
        }
        return try NativePasteboardPayload(png: png.get(), tiff: tiff.get())
    }

    private static func clipboardPNG(_ image: EtchImage) throws -> Data {
        try RustClipboard.png(image) ?? encodedData(image.cgImage, type: "public.png")
    }

    public static func writeToPasteboard(
        _ payload: NativePasteboardPayload
    ) throws {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setData(payload.png, forType: .png),
              pasteboard.setData(payload.tiff, forType: .tiff)
        else {
            throw NativeCaptureError.failed("无法写入系统剪贴板")
        }
    }

    private static func encodedData(
        _ image: CGImage,
        type: String
    ) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            type as CFString,
            1,
            nil
        ) else {
            throw NativeCaptureError.failed("无法创建图像编码器")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NativeCaptureError.failed("无法编码剪贴板图像")
        }
        return data as Data
    }

    public static func pixelData(from image: CGImage) -> Data? {
        let width = image.width
        let height = image.height
        guard let layout = RGBALayout(width: width, height: height) else { return nil }
        var data = Data(count: layout.byteCount)
        let created = data.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace.etchDeviceRGB,
                bitmapInfo: CGBitmapInfo.etchRGBA.rawValue
            ) else { return false }
            context.setBlendMode(.copy)
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: width, height: height)
            )
            return true
        }
        return created ? data : nil
    }

    public static func safeCrop(_ image: EtchImage, rect: CaptureRect) throws -> EtchImage {
        try cropWithBounds(image, rect: rect).image
    }

    static func cropWithBounds(
        _ image: EtchImage, rect: CaptureRect
    ) throws -> (image: EtchImage, pixels: CGRect) {
        guard rect.isValid else {
            throw NativeCaptureError.failed("截图区域太小")
        }
        let bounds = CGRect(origin: .zero, size: image.pixelSize)
        let clipped = bounds.intersection(rect.cgRect)
        guard !clipped.isNull, !clipped.isEmpty else {
            throw NativeCaptureError.failed("截图区域超出图像范围")
        }
        let crop = clipped.integral.intersection(bounds)
        if image.hasCanonicalPixels {
            if crop == bounds { return (image, crop) }
            // Copy complete rows straight from the frozen raster. The cropped
            // image must not keep an entire display alive in the editor.
            let width = Int(crop.width), height = Int(crop.height)
            let stride = Int(image.width) * 4
            let start = Int(crop.minY) * stride + Int(crop.minX) * 4
            let row = width * 4
            var data = Data(count: row * height)
            try data.withUnsafeMutableBytes { destination in
                try image.rgba.withUnsafeBytes { source in
                    guard let dst = destination.baseAddress, let src = source.baseAddress,
                          start + (height - 1) * stride + row <= source.count
                    else { throw NativeCaptureError.failed("截图像素范围无效") }
                    for y in 0..<height {
                        memcpy(dst + y * row, src + start + y * stride, row)
                    }
                }
            }
            guard let image = EtchImage(rgba: data, width: UInt32(width), height: UInt32(height))
            else { throw NativeCaptureError.failed("无法裁切截图") }
            return (image, crop)
        }
        guard let cropped = image.cgImage.cropping(to: crop),
              let data = pixelData(from: cropped),
              let result = RustStitcher.makeImage(
                data: data,
                width: UInt32(cropped.width),
                height: UInt32(cropped.height)
              )
        else {
            throw NativeCaptureError.failed("无法裁切截图")
        }
        return (result, crop)
    }

    public static func preflightPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public static func openPermissionSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    public static func startExternalApplicationTracking() {
        _ = etch_external_app_tracker_start()
    }

    public static func previousApplicationPID() -> pid_t? {
        let candidates = [
            etch_frontmost_external_window_pid(),
            etch_last_external_app_pid_read(),
        ]
        return candidates.first(where: { $0 > 0 })
    }

    public static func applicationPID(at point: CGPoint) -> pid_t? {
        let pid = etch_window_owner_pid_at_point(point.x, point.y)
        return pid > 0 ? pid : nil
    }

    public static func windowID(at point: CGPoint) -> UInt32? {
        let windowID = etch_window_id_at_point(point.x, point.y)
        return windowID > 0 ? windowID : nil
    }

    static func captureTarget(
        at point: CGPoint,
        preferredPID: pid_t?
    ) -> (pid: pid_t, windowID: UInt32)? {
        var pid: Int32 = 0
        var windowID: UInt32 = 0
        guard etch_capture_target_at_point(
            point.x,
            point.y,
            preferredPID ?? 0,
            &pid,
            &windowID
        ) == 1,
              pid > 0, windowID > 0
        else { return nil }
        return (pid: pid_t(pid), windowID: windowID)
    }

    @MainActor public static func activate(application pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.unhide()
        if #available(macOS 14.0, *) {
            NSApplication.shared.yieldActivation(to: app)
            app.activate(from: .current, options: [.activateAllWindows])
        } else {
            app.activate(options: [.activateAllWindows])
        }
    }

    private static func legacyCapture(rect: CGRect) throws -> EtchImage {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("etch-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = [
            "-x",
            "-R",
            "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))",
            url.path,
        ]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let data = pixelData(from: image),
              let result = RustStitcher.makeImage(
                data: data,
                width: UInt32(image.width),
                height: UInt32(image.height)
              )
        else {
            throw NativeCaptureError.failed("无法完成截图，请检查屏幕录制权限")
        }
        return result
    }

    public static func moveCursor(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
    }

    static func screenUnderMouse() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(location, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    public static func quartzRect(fromAppKit rect: CGRect) -> CGRect {
        flippedDesktopRect(rect)
    }

    static func appKitRect(fromQuartz rect: CGRect) -> CGRect {
        flippedDesktopRect(rect)
    }

    private static func flippedDesktopRect(_ rect: CGRect) -> CGRect {
        // The primary display defines the global origin in both coordinate systems.
        let referenceMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(
            x: rect.minX,
            y: referenceMaxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func startScrollMonitor(within rect: CGRect) -> Bool {
        etch_scroll_monitor_set_region(
            rect.origin.x,
            rect.origin.y,
            rect.width,
            rect.height
        )
        return etch_scroll_monitor_start() == 0
    }

    public static func stopScrollMonitor() {
        etch_scroll_monitor_stop()
    }

    public static func scrollEventCount() -> UInt64 {
        etch_scroll_event_count_read()
    }

    public static func scrollDistancePoints() -> Double {
        Double(etch_scroll_distance_millipoints_read()) / 1_000
    }

    @MainActor static func requestScrollAccessibility() -> Bool {
        etch_request_scroll_accessibility()
    }

    public static func resetScrollMonitor() {
        etch_scroll_monitor_reset()
    }
}

@MainActor
public final class NativeOverlay {
    public enum Action: Int32, Sendable {
        case cancel = 0
        case confirm = 1
        case scroll = 2
    }

    public typealias ActionHandler = (Action, CaptureRect) -> Void

    private let window: NSWindow
    private var handler: ActionHandler?
    private let initialScrollIntent: Bool
    private var installed = false

    // etch_capture.m renders the snapshot into sRGB pixels. Give the
    // overlay and its image the same explicit profile so Core Animation
    // doesn't convert the entire display on the main thread at commit.
    private static func background(_ image: EtchImage) -> CGImage {
        guard image.hasCanonicalPixels, let srgb = CGColorSpace(name: CGColorSpace.sRGB) else {
            return image.cgImage
        }
        return image.cgImage.copy(colorSpace: srgb) ?? image.cgImage
    }

    public convenience init(
        window: NSWindow,
        image: EtchImage?,
        scrollIntent: Bool,
        handler: @escaping ActionHandler
    ) throws {
        try self.init(window: window, image: image, scrollIntent: scrollIntent)
        present(scrollIntent: scrollIntent, handler: handler)
    }

    init(window: NSWindow, image: EtchImage?, scrollIntent: Bool) throws {
        self.window = window
        initialScrollIntent = scrollIntent
        var error: UnsafeMutablePointer<CChar>?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: EtchOverlayActionCallback = {
            action, x, y, width, height, opaque in
            guard let opaque else { return }
            let overlay = Unmanaged<NativeOverlay>
                .fromOpaque(opaque)
                .takeUnretainedValue()
            let resolved = Action(rawValue: action) ?? .cancel
            DispatchQueue.main.async {
                overlay.handler?(
                    resolved,
                    CaptureRect(x: x, y: y, w: width, h: height)
                )
            }
        }
        window.colorSpace = .sRGB
        let status = etch_overlay_install(
            Unmanaged.passUnretained(window).toOpaque(), image.map(Self.background),
            scrollIntent, callback, context, &error
        )
        guard status == 0 else {
            throw NativeCaptureError.failed(nativeError(error))
        }
        installed = true
    }

    func present(scrollIntent: Bool, handler: @escaping ActionHandler) {
        self.handler = handler
        if initialScrollIntent != scrollIntent {
            etch_overlay_set_scroll_intent(Unmanaged.passUnretained(window).toOpaque(), scrollIntent)
        }
        window.makeKeyAndOrderFront(nil)
    }

    #if compiler(>=6.2)
    isolated deinit { dismiss() }
    #else
    deinit {
        if installed {
            etch_overlay_dismiss(Unmanaged.passUnretained(window).toOpaque())
        }
    }
    #endif

    public func dismiss() {
        guard installed else { return }
        etch_overlay_dismiss(Unmanaged.passUnretained(window).toOpaque())
        installed = false
    }

    public func updateImage(_ image: EtchImage) throws {
        guard installed else { throw NativeCaptureError.failed("截图会话已结束") }
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_overlay_set_image(
            Unmanaged.passUnretained(window).toOpaque(), Self.background(image), &error
        )
        guard status == 0 else {
            throw NativeCaptureError.failed(nativeError(error))
        }
    }
}

private final class ScrollFrameSink: Sendable {
    let receive: @Sendable (UnsafeMutablePointer<UInt8>, Int, UInt32, UInt32) -> Void
    let onStopped: (@MainActor @Sendable (Int32, String?) -> Void)?

    init(
        receive: @escaping @Sendable (UnsafeMutablePointer<UInt8>, Int, UInt32, UInt32) -> Void,
        onStopped: (@MainActor @Sendable (Int32, String?) -> Void)?
    ) {
        self.receive = receive
        self.onStopped = onStopped
    }
}

// Immutable owner. Native stop disables callbacks and drains the serial
// queue before the last reference to the Swift sink can be released.
public final class NativeScrollStream: @unchecked Sendable {
    private let handle: OpaquePointer
    private let sink: ScrollFrameSink

    public init(
        windowID: UInt32,
        rect: CGRect,
        fps: UInt32 = 30,
        receive: @escaping @Sendable (UnsafeMutablePointer<UInt8>, Int, UInt32, UInt32) -> Void,
        onStopped: (@MainActor @Sendable (Int32, String?) -> Void)? = nil
    ) throws {
        let sink = ScrollFrameSink(receive: receive, onStopped: onStopped)
        var error: UnsafeMutablePointer<CChar>?
        let context = Unmanaged.passUnretained(sink).toOpaque()
        guard let handle = etch_scroll_stream_start_window(
            windowID,
            rect.origin.x,
            rect.origin.y,
            rect.width,
            rect.height,
            fps,
            { pixels, length, width, height, context in
                guard let pixels, let context else { return }
                let sink = Unmanaged<ScrollFrameSink>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                sink.receive(pixels, length, width, height)
            },
            { errorCode, message, context in
                guard let context else { return }
                let sink = Unmanaged<ScrollFrameSink>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                guard let onStopped = sink.onStopped else { return }
                let description = message.map(String.init(cString:))
                // Must dispatch asynchronously: native side invokes this callback
                // under _callback_lock, so re-entering etch_scroll_stream_stop
                // synchronously would deadlock.
                DispatchQueue.main.async {
                    onStopped(errorCode, description)
                }
            },
            context,
            &error
        ) else {
            throw NativeCaptureError.failed(nativeError(error))
        }
        self.handle = handle
        self.sink = sink
    }

    deinit {
        etch_scroll_stream_stop(handle)
    }
}
