import CoreGraphics
import Foundation

/// A stream or a snapshot may use a different pixel density. Only a uniform
/// scale plus rounding of the raster edges can describe the same viewport.
enum ScrollViewport {
    static func normalized(_ image: EtchImage, to initial: EtchImage) -> EtchImage? {
        if image.width == initial.width, image.height == initial.height { return image }
        let width = Double(initial.width), height = Double(initial.height)
        let w = Double(image.width), h = Double(image.height)
        guard min(w, h, width, height) > 0,
              abs(w * height - h * width) <= max(w + h, width + height)
        else { return nil }
        return NativeImage.resized(image, width: initial.width, height: initial.height)
    }
}

struct ScrollCaptureQueuedFrame {
    let image: EtchImage
    let sequence: UInt64
    let receivedAt: Date
}

/// Retains intermediate views while the matcher is busy. A burst of wheel
/// events can cross an entire viewport before the next commit gets CPU time.
struct ScrollFrameBuffer {
    private var samples: [ScrollCaptureQueuedFrame] = []

    var count: Int { samples.count }

    // The producer has already filtered unchanged signatures. Even two
    // consecutive display refreshes can span more than one viewport.
    mutating func observe(_ frame: ScrollCaptureQueuedFrame) {
        let capacity = min(6, 32 * 1024 * 1024 / max(1, frame.image.rgba.count))
        guard capacity > 0 else { return }
        if samples.count >= capacity {
            if capacity == 1 { return }
            samples = samples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
        }
        samples.append(frame)
    }

    mutating func drain(through frame: ScrollCaptureQueuedFrame) -> [ScrollCaptureQueuedFrame] {
        let batch = samples.filter { $0.sequence < frame.sequence } + [frame]
        samples.removeAll(keepingCapacity: true)
        return batch
    }
}

struct ScrollCaptureCompletionStability {
    static let requiredStableSamples = 2

    private var lastSignature: UInt64?
    private var stableSamples = 0

    mutating func observe(signature: UInt64) -> Bool {
        if signature == lastSignature {
            stableSamples += 1
        } else {
            lastSignature = signature
            stableSamples = 0
        }
        return stableSamples >= Self.requiredStableSamples
    }
}

/// Confined to the capture worker. Vision can supply a candidate only when
/// Rust lacks a position. The last committed image always matches its anchor.
final class ScrollFrameMatcher {
    typealias Estimate = (CGImage, CGImage, Int?) -> Int?
    let stitcher: RustStitcher
    private let estimate: Estimate
    private var anchor: EtchImage
    private(set) var unresolved = false
    private(set) var visionDelta: Int?

    init(initial: EtchImage, estimate: @escaping Estimate = ScrollCaptureVisionAlignment.verticalDelta) throws {
        stitcher = try RustStitcher(image: initial)
        anchor = initial
        self.estimate = estimate
    }

    func match(_ frame: EtchImage, expected: Int32 = 0) throws -> RustStitcher.FrameMatch {
        visionDelta = nil
        guard !stitcher.reachedOutputLimit else { return .unchanged }
        // After a jump even a return to this exact viewport is significant.
        if !unresolved, anchor.rgba == frame.rgba { return .unchanged }
        try stitcher.setExpectedDelta(expected)
        let result = try stitcher.matchFrame(frame)
        switch result {
        case .unmatched, .lostOverlap:
            unresolved = true
            let direction = stitcher.extendingUp ? -1 : 1
            let prior = stitcher.matchedFrameCount == 0 || expected == 0 ? nil : direction * abs(Int(expected))
            guard let delta = estimate(anchor.cgImage, frame.cgImage, prior),
                  try stitcher.appendWithDelta(frame, delta: delta)
            else { return result }
            visionDelta = delta
        case .unchanged, .pending:
            unresolved = false
            return result
        case .appended:
            break
        }
        unresolved = false
        anchor = frame
        return .appended
    }
}
