import EtchText
import CoreText
import Foundation
import ImageIO
import Vision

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
        fputs("unable to read OCR buffer: \(error.localizedDescription)\n", stderr)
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

func recognize(_ image: CGImage) throws -> [RecognizedLine] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    request.automaticallyDetectsLanguage = false
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.003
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
            let region = CGRect(x: 0, y: origin, width: image.width, height: end - origin)
            guard let tile = image.cropping(to: region) else { throw CocoaError(.fileReadCorruptFile) }
            try VNImageRequestHandler(cgImage: tile, options: [:]).perform([request])
            for observation in request.results ?? [] {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let text = RecognizedLine.supportedText(candidate.string)
                guard !text.isEmpty else { continue }
                let box = observation.boundingBox
                let rect = CGRect(x: box.minX * region.width, y: region.minY + (1 - box.maxY) * region.height,
                                  width: box.width * region.width, height: box.height * region.height)
                    .intersection(region)
                guard !rect.isNull, rect.midY >= CGFloat(start - 32), rect.midY < CGFloat(start + step + 32),
                      rect.width > 0, rect.height > 0 else { continue }
                if rect.midY < CGFloat(start + 32), seam.contains(where: { other in
                    let common = rect.intersection(other)
                    return !common.isNull && common.height > 0.5 * min(rect.height, other.height)
                        && common.width > 0.5 * min(rect.width, other.width)
                }) { continue }
                if rect.midY >= CGFloat(start + step - 64) { nextSeam.append(rect) }
                results.append(RecognizedLine(text: text, bounds: rect, stops: insertionStops(for: text, in: rect)))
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
    fputs("\(error.localizedDescription)\n", stderr)
    exit(5)
}
