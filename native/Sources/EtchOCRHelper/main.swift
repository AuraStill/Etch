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

let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = true
request.automaticallyDetectsLanguage = true

do {
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    let value = (request.results ?? []).compactMap {
        $0.topCandidates(1).first?.string
    }.joined(separator: "\n")
    guard !value.isEmpty else {
        fputs("no text\n", stderr)
        exit(4)
    }
    FileHandle.standardOutput.write(Data(value.utf8))
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(5)
}
