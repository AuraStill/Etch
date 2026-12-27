// Synthetic Vision soak test. Only result codes and durations go to stdout.
import AppKit
import Foundation

func fixture() throws -> Data {
    let (w, h) = (1300, 2480)
    guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
        bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
        let pixels = bitmap.data else { throw CocoaError(.coderInvalidValue) }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
    NSColor.white.setFill()
    CGRect(x: 0, y: 0, width: w, height: h).fill()
    for (y, text) in [(50,"Hello Etch! Test 2026, order #123.45"), (160,"中文测试，订单号：123456。"),
                      (1078,"繁體中文，測試文字。"), (2178,"Second page 543210"), (2350,"最后一行，测试成功！")] {
        (text as NSString).draw(at: CGPoint(x: 65, y: h - y - 42),
                                withAttributes: [.font: NSFont.systemFont(ofSize: 42),
                                                 .foregroundColor: NSColor.black])
    }
    return Data(bytes: pixels, count: w * h * 4)
}
struct Observation: Decodable { let text: String }
let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2, let rounds = Int(args[0]), rounds > 0 else { exit(2) }
let helpers = Array(args.dropFirst())
let pixels = try fixture()
var failed = false
print("round,helper,exit,valid,bytes,elapsed_ms")
for round in 1...rounds {
    for offset in helpers.indices {
        let index = (offset + round - 1) % helpers.count
        let child = Process()
        child.executableURL = URL(fileURLWithPath: helpers[index])
        child.arguments = ["1300", "2480"]
        child.environment = ProcessInfo.processInfo.environment.merging(["ETCH_OCR_LAYOUT":"1"]) { _, new in new }
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        let start = DispatchTime.now().uptimeNanoseconds
        try child.run()
        let timeout = DispatchWorkItem { [weak child] in
            if let child, child.isRunning { child.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
        try input.fileHandleForWriting.write(contentsOf: pixels)
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        timeout.cancel()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        let result = (try? JSONDecoder().decode([Observation].self, from: data)) ?? []
        let text = result.map(\.text).joined(separator:"\n")
        let ok = child.terminationStatus == 0 && ["Hello","123.45","中文测试","123456","繁體中文","543210","最后一行"]
            .allSatisfy { text.components(separatedBy:$0).count == 2 }
        print("\(round),\(index),\(child.terminationStatus),\(ok),\(data.count),\(elapsed)")
        fflush(stdout)
        failed = failed || !ok
    }
}
if failed {exit(1)}
