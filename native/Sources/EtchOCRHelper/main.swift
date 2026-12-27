import EtchText
import CoreText
import Foundation
import ImageIO
import Vision
import CoreML

let arguments = CommandLine.arguments
guard (arguments.count == 3 || arguments.count == 4),
      let width = UInt32(arguments[1]),
      let height = UInt32(arguments[2]),
      width > 0,
      height > 0
else {
    fputs("invalid OCR dimensions\n", stderr)
    exit(2)
}

let (pixelCount, pixelOverflow) = Int(width).multipliedReportingOverflow(by: Int(height))
let (expectedBytes, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
guard !pixelOverflow, !byteOverflow, expectedBytes > 0 else {
    fputs("OCR dimensions overflow\n", stderr)
    exit(2)
}

let input: Data
if arguments.count == 4 {
    do {
        input = try Data(
            contentsOf: URL(fileURLWithPath: arguments[3]),
            options: .mappedIfSafe
        )
    } catch {
        fputs("unable to read OCR buffer (\((error as NSError).code))\n", stderr)
        exit(3)
    }
} else {
    input = FileHandle.standardInput.readDataToEndOfFile()
}

guard input.count == expectedBytes,
      let provider = CGDataProvider(data: input as CFData),
      let image = CGImage(
          width: Int(width),
          height: Int(height),
          bitsPerComponent: 8,
          bitsPerPixel: 32,
          bytesPerRow: Int(width) * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo(
              rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                  | CGBitmapInfo.byteOrder32Big.rawValue
          ),
          provider: provider,
          decode: nil,
          shouldInterpolate: false,
          intent: .defaultIntent
      )
else {
    fputs("invalid OCR image\n", stderr)
    exit(3)
}

// Vision supplies word/line bounds. Core Text apportions those bounds to
// graphemes, so e.g. a narrow "i" and a wide Chinese character are selectable.
func insertionStops(for text: String, in box: CGRect) -> [CGFloat] {
    let font = CTFontCreateUIFontForLanguage(.system, 24, nil) ?? CTFontCreateWithName("Helvetica" as CFString, 24, nil)
    let key = NSAttributedString.Key(kCTFontAttributeName as String)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [key: font]))
    let width = max(1, CTLineGetTypographicBounds(line, nil, nil, nil))
    var stops = [box.minX]
    var index = 0
    for character in text.dropLast() {
        index += character.utf16.count
        let offset = CTLineGetOffsetForStringIndex(line, index, nil)
        stops.append(box.minX + box.width * offset / width)
    }
    stops.append(box.maxX)
    // Some ligatures share offsets. A complete, strictly ordered set of
    // boundaries is more important than exact metrics for those characters.
    if !zip(stops, stops.dropFirst()).allSatisfy(<) {
        let count = stops.count - 1
        return (0...count).map { box.minX + box.width * CGFloat($0) / CGFloat(count) }
    }
    return stops
}

// A failed Vision request can hold stale observations. Always create a new
// handler and request before retrying, and never re-emit completed tiles.
func scan(_ tile: CGImage, fallback: Bool) throws -> [VNRecognizedTextObservation] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    request.automaticallyDetectsLanguage = false
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.003
    if fallback {
        if #available(macOS 14, *) {
            if let devices = try? request.supportedComputeStageDevices,
               let cpu = devices[.main]?.first(where: {
                   if case .cpu = $0 { return true }
                   return false
               }) {
                request.setComputeDevice(cpu, for: .main)
            }
        } else {
            request.usesCPUOnly = true
        }
    }
    try VNImageRequestHandler(cgImage: tile, options: [:]).perform([request])
    return request.results ?? []
}

// VNImageRequestHandler.perform can return false without an NSError.
// Swift then bridges it to this domain instead of VNErrorDomain.
func failedWithoutDetails(_ error: NSError) -> Bool {
    error.domain == "Foundation._GenericObjCError" && error.code == 0
}

func recoverable(_ error: NSError) -> Bool {
    if failedWithoutDetails(error) { return true }
    guard error.domain == VNErrorDomain else { return false }
    #if compiler(>=6.4)
    if #available(macOS 27, *), error.code == VNErrorCode.resourceUnavailable.rawValue {
        return true
    }
    #endif
    let transient: [VNErrorCode] = [.operationFailed, .internalError, .dataUnavailable, .timeout, .unknownError]
    return transient.contains { $0.rawValue == error.code }
}

func observations(_ tile: CGImage) throws -> [VNRecognizedTextObservation] {
    do {
        return try autoreleasepool { try scan(tile, fallback: false) }
    } catch let error as NSError where recoverable(error) {
        return try scan(tile, fallback: true)
    }
}

// Context matters to Vision's detector. On wide screens an otherwise valid
// band can yield no observations for small type near the edge. Retry only
// *empty* wide bands. Keep context on both sides of the horizontal cut,
// skip constant stripes and translate boxes before applying vertical seams.
func scanRegion(in image: CGImage, region: CGRect, refocus: Bool = true) throws -> [RecognizedLine] {
    guard let tile = image.cropping(to: region) else { throw CocoaError(.fileReadCorruptFile) }
    var lines: [RecognizedLine] = []
    for observation in try observations(tile) {
        guard let candidate = observation.topCandidates(1).first else { continue }
        let text = RecognizedLine.supportedText(candidate.string)
        guard !text.isEmpty else { continue }
        let box = observation.boundingBox
        let rect = CGRect(x: region.minX + box.minX * region.width,
                          y: region.minY + (1 - box.maxY) * region.height,
                          width: box.width * region.width, height: box.height * region.height)
            .intersection(region)
        guard !rect.isNull, rect.width > 0, rect.height > 0 else { continue }
        lines.append(RecognizedLine(text: text, bounds: rect, stops: insertionStops(for: text, in: rect)))
    }
    guard lines.isEmpty, refocus, tile.width >= 2048 else { return lines }
    // Trim blank rows only during recovery. On sparse bands this avoids
    // submitting many identical rows to the detector a second time.
    let rows = input.withUnsafeBytes { raw -> Range<Int> in
        var top = Int(region.minY)
        var bottom = Int(region.maxY)
        guard let base = raw.baseAddress else { return top..<bottom }
        let stride = image.width * 4
        func solid(_ row: Int) -> Bool {
            let p = base.advanced(by: row * stride)
            return memcmp(p, p.advanced(by: 4), stride - 4) == 0
        }
        while top < bottom && solid(top) { top += 1 }
        while bottom > top && solid(bottom - 1) { bottom -= 1 }
        return max(top - 64, Int(region.minY))..<min(bottom + 64, Int(region.maxY))
    }
    let step = 1280
    let margin = 256
    for start in stride(from: 0, to: tile.width, by: step) {
        let left = max(0, start - margin)
        let right = min(tile.width, start + step + margin)
        let flat = input.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let rowBytes = image.width * 4
            let first = base.advanced(by: rows.lowerBound * rowBytes + left * 4)
            let bytes = (right - left) * 4
            if memcmp(first, first.advanced(by: 4), bytes - 4) != 0 { return false }
            return (1..<rows.count).allSatisfy { memcmp(first, first.advanced(by: $0 * rowBytes), bytes) == 0 }
        }
        if flat { continue }
        let crop = CGRect(x: left, y: rows.lowerBound, width: right - left, height: rows.count)
        let candidates = try autoreleasepool { try scanRegion(in: image, region: crop, refocus: false) }
        for line in candidates {
            let rect = line.bounds
            guard rect.midX >= CGFloat(start - 16), rect.midX < CGFloat(start + step + 16) else { continue }
            if rect.midX < CGFloat(start + 16),
               lines.contains(where: { overlaps(rect, $0.bounds) }) { continue }
            lines.append(line)
        }
    }
    return lines
}

func overlaps(_ rect: CGRect, _ other: CGRect) -> Bool {
    let common = rect.intersection(other)
    return !common.isNull && common.height > 0.5 * min(rect.height, other.height)
        && common.width > 0.5 * min(rect.width, other.width)
}

func recognize(_ image: CGImage) throws -> [RecognizedLine] {
    // Keep more than one line of context on either side of a tile boundary.
    // Overlap the acceptance bands too: Vision may move the same midpoint
    // by a few pixels when the crop changes.
    let step = 1100
    let margin = 128
    var results: [RecognizedLine] = []
    var seam: [CGRect] = []
    for start in stride(from: 0, to: image.height, by: step) {
        var nextSeam: [CGRect] = []
        try autoreleasepool {
            let origin = max(0, start - margin)
            let end = min(image.height, start + step + margin)
            // A flat RGBA tile cannot contain text. Skip Vision entirely, even
            // for an all-white document or a fully redacted region. The input
            // layout was checked above and includes the overlapping seam.
            let uniform = input.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                let rowBytes = image.width * 4
                let first = base.advanced(by: origin * rowBytes)
                return memcmp(first, first.advanced(by: 4), (end - origin) * rowBytes - 4) == 0
            }
            if uniform { return }
            let region = CGRect(x: 0, y: origin, width: image.width, height: end - origin)
            for line in try scanRegion(in: image, region: region) {
                let rect = line.bounds
                guard rect.midY >= CGFloat(start - 32), rect.midY < CGFloat(start + step + 32) else { continue }
                if rect.midY < CGFloat(start + 32), seam.contains(where: { overlaps(rect, $0) }) { continue }
                if rect.midY >= CGFloat(start + step - 64) { nextSeam.append(rect) }
                results.append(line)
            }
        }
        seam = nextSeam
        if start + step + 32 >= image.height { break }
    }
    return RecognizedLine.readingOrder(results)
}

do {
    let lines = try recognize(image)
    guard !lines.isEmpty else { exit(4) }
    let data = ProcessInfo.processInfo.environment["ETCH_OCR_LAYOUT"] == "1"
        ? try JSONEncoder().encode(lines)
        : Data(lines.map(\.text).joined(separator: "\n").utf8)
    FileHandle.standardOutput.write(data)
} catch {
    fputs("Vision failure (\((error as NSError).code))\n", stderr)
    if failedWithoutDetails(error as NSError) { exit(7) }
    exit(recoverable(error as NSError) ? 5 : 6)
}
