import CEtchCore
import CoreGraphics
import Foundation

public enum RustCoreError: LocalizedError {
    case invalidHandle
    case failure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHandle: "Rust 核心句柄无效"
        case .failure(let message): message
        }
    }
}

private func consumeError(_ pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> String {
    guard let pointer, let value = pointer.pointee else {
        return "Rust 核心操作失败"
    }
    defer { etch_core_string_free(value) }
    return String(cString: value)
}

public final class RustDocument {
    private var handle: OpaquePointer?

    public init(width: UInt32, height: UInt32) throws {
        guard width > 0, height > 0 else {
            throw RustCoreError.failure("图像尺寸不能为零")
        }
        var error: UnsafeMutablePointer<CChar>?
        handle = etch_core_document_create(width, height, &error)
        if handle == nil {
            throw RustCoreError.failure(consumeError(&error))
        }
    }

    deinit {
        if let handle {
            etch_core_document_free(handle)
        }
    }

    public func snapshot() throws -> AnnotationDocument {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        guard let value = etch_core_document_json(handle, &error) else {
            throw RustCoreError.failure(consumeError(&error))
        }
        defer { etch_core_string_free(value) }
        let data = Data(bytes: value, count: strlen(value))
        return try JSONDecoder().decode(AnnotationDocument.self, from: data)
    }

    public func add(_ annotation: Annotation) throws {
        let data = try JSONEncoder().encode(annotation)
        try invokeJSON(data) { bytes, length, error in
            etch_core_document_add(handle, bytes, length, error)
        }
    }

    public func update(_ annotation: Annotation) throws {
        let data = try JSONEncoder().encode(annotation)
        try invokeJSON(data) { bytes, length, error in
            etch_core_document_update(handle, bytes, length, error)
        }
    }

    public func remove(_ id: UUID) throws {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = id.uuidString.withCString {
            etch_core_document_remove(handle, $0, &error)
        }
        try requireSuccess(status, error: &error)
    }

    public func changeAllColors(_ color: EtchColor) throws {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_core_document_change_color(
            handle,
            color.r,
            color.g,
            color.b,
            color.a,
            &error
        )
        try requireSuccess(status, error: &error)
    }

    @discardableResult
    public func undo() throws -> Bool {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_core_document_undo(handle, &error)
        if status < 0 {
            throw RustCoreError.failure(consumeError(&error))
        }
        return status == 1
    }

    @discardableResult
    public func redo() throws -> Bool {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_core_document_redo(handle, &error)
        if status < 0 {
            throw RustCoreError.failure(consumeError(&error))
        }
        return status == 1
    }

    public func resequenceStep(_ id: UUID) throws {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = id.uuidString.withCString {
            etch_core_document_resequence_step(handle, $0, &error)
        }
        try requireSuccess(status, error: &error)
    }

    private func invokeJSON(
        _ data: Data,
        body: (
            UnsafePointer<UInt8>,
            Int,
            UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
        ) -> Int32
    ) throws {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = try data.withUnsafeBytes { raw -> Int32 in
            guard let baseAddress = raw.bindMemory(to: UInt8.self).baseAddress, !raw.isEmpty else {
                throw RustCoreError.failure("JSON 输入为空")
            }
            return body(baseAddress, raw.count, &error)
        }
        _ = handle
        try requireSuccess(status, error: &error)
    }

    private func requireSuccess(
        _ status: Int32,
        error: inout UnsafeMutablePointer<CChar>?
    ) throws {
        if status != 0 {
            throw RustCoreError.failure(consumeError(&error))
        }
    }
}

public final class RustStitcher {
    enum FrameMatch: Int32 {
        case unchanged = 0
        case appended = 1
        case reanchored = 2
        case pending = 3
    }

    private var handle: OpaquePointer?

    public init(image: EtchImage) throws {
        var error: UnsafeMutablePointer<CChar>?
        handle = image.rgba.withUnsafeBytes { raw in
            etch_core_stitcher_create(
                image.width,
                image.height,
                raw.bindMemory(to: UInt8.self).baseAddress,
                raw.count,
                &error
            )
        }
        if handle == nil {
            throw RustCoreError.failure(consumeError(&error))
        }
    }

    deinit {
        if let handle {
            etch_core_stitcher_free(handle)
        }
    }

    @discardableResult
    public func push(_ image: EtchImage) throws -> Bool {
        try matchFrame(image) == .appended
    }

    func matchFrame(_ image: EtchImage) throws -> FrameMatch {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = image.rgba.withUnsafeBytes { raw in
            etch_core_stitcher_push(
                handle,
                raw.bindMemory(to: UInt8.self).baseAddress,
                raw.count,
                image.width,
                image.height,
                &error
            )
        }
        guard let match = FrameMatch(rawValue: status) else {
            throw RustCoreError.failure(consumeError(&error))
        }
        return match
    }

    public func finish() throws -> EtchImage {
        guard let handle else { throw RustCoreError.invalidHandle }
        var buffer = EtchNativeBuffer()
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_core_stitcher_finish(handle, &buffer, &error)
        guard status == 0, buffer.data != nil else {
            throw RustCoreError.failure(consumeError(&error))
        }
        return try makeImage(from: buffer)
    }

    func preview(maxWidth: UInt32, maxHeight: UInt32) throws -> EtchImage {
        guard let handle else { throw RustCoreError.invalidHandle }
        var buffer = EtchNativeBuffer()
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_core_stitcher_preview(
            handle,
            maxWidth,
            maxHeight,
            &buffer,
            &error
        )
        guard status == 0, buffer.data != nil else {
            throw RustCoreError.failure(consumeError(&error))
        }
        return try makeImage(from: buffer)
    }

    func setExpectedDelta(_ signedDelta: Int32) throws {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = etch_core_stitcher_set_expected_delta(
            handle,
            signedDelta,
            &error
        )
        if status != 0 {
            throw RustCoreError.failure(consumeError(&error))
        }
    }

    @discardableResult
    func resync(_ image: EtchImage) throws -> Bool {
        guard let handle else { throw RustCoreError.invalidHandle }
        var error: UnsafeMutablePointer<CChar>?
        let status = image.rgba.withUnsafeBytes { raw in
            etch_core_stitcher_resync(
                handle,
                raw.bindMemory(to: UInt8.self).baseAddress,
                raw.count,
                image.width,
                image.height,
                &error
            )
        }
        if status < 0 {
            throw RustCoreError.failure(consumeError(&error))
        }
        return status == 1
    }

    @discardableResult
    func appendWithDelta(_ image: EtchImage, delta: Int) throws -> Bool {
        guard let handle else { throw RustCoreError.invalidHandle }
        guard delta > 0, delta <= Int(UInt32.max) else { return false }
        var error: UnsafeMutablePointer<CChar>?
        let status = image.rgba.withUnsafeBytes { raw in
            etch_core_stitcher_append_with_delta(
                handle,
                raw.bindMemory(to: UInt8.self).baseAddress,
                raw.count,
                image.width,
                image.height,
                UInt32(delta),
                &error
            )
        }
        if status < 0 {
            throw RustCoreError.failure(consumeError(&error))
        }
        return status == 1
    }

    var outputHeight: UInt32 {
        guard let handle else { return 0 }
        return etch_core_stitcher_output_height(handle)
    }

    var reachedOutputLimit: Bool {
        guard let handle else { return false }
        return etch_core_stitcher_reached_output_limit(handle) == 1
    }

    private func makeImage(from buffer: EtchNativeBuffer) throws -> EtchImage {
        guard let pointer = buffer.data else {
            throw RustCoreError.failure("Rust 图像缓冲为空")
        }
        let owner = RustBufferOwner(buffer)
        let data = Data(
            bytesNoCopy: pointer,
            count: buffer.length,
            deallocator: .custom { _, _ in
                // Data owns the Rust allocation until EtchImage and its
                // CGDataProvider are released. This avoids duplicating a
                // potentially multi-megapixel final image.
                withExtendedLifetime(owner) {}
            }
        )
        guard let image = Self.makeImage(
            data: data,
            width: buffer.width,
            height: buffer.height
        ) else {
            throw RustCoreError.failure("无法创建拼接结果图像")
        }
        return image
    }

    var resynchronizationCount: UInt32 {
        guard let handle else { return 0 }
        return etch_core_stitcher_resync_count(handle)
    }

    var matchedFrameCount: UInt32 {
        guard let handle else { return 0 }
        return etch_core_stitcher_matched_frame_count(handle)
    }

    var lastMatch: (delta: UInt32, score: Float)? {
        guard let handle else { return nil }
        var delta: UInt32 = 0
        var score: Float = 0
        guard etch_core_stitcher_last_match(handle, &delta, &score) == 0 else {
            return nil
        }
        return (delta, score)
    }

    public static func makeImage(data: Data, width: UInt32, height: UInt32) -> EtchImage? {
        guard width > 0, height > 0 else {
            return nil
        }
        let (pixelCount, pixelOverflow) = Int(width).multipliedReportingOverflow(by: Int(height))
        let (expectedBytes, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        let (bytesPerRow, rowOverflow) = Int(width).multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow, !rowOverflow, data.count == expectedBytes else {
            return nil
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        guard let image = CGImage(
            width: Int(width),
            height: Int(height),
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpace.etchDeviceRGB,
            bitmapInfo: CGBitmapInfo.etchRGBA,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return nil }
        return EtchImage(cgImage: image, rgba: data, width: width, height: height)
    }
}

private final class RustBufferOwner {
    private var buffer: EtchNativeBuffer

    init(_ buffer: EtchNativeBuffer) {
        self.buffer = buffer
    }

    deinit {
        etch_core_buffer_free(&buffer)
    }
}
