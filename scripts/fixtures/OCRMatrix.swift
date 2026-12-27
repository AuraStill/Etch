// Compare code paths with known, generated text. Output contains metrics only.
import AppKit
import Foundation

struct Line: Decodable { let text: String; let bounds: CGRect }
struct Scene {
    let width, height, size, y: Int
    let dark: Bool
    init(_ w: Int, _ h: Int, _ font: Int, _ top: Int, dark: Bool = false) {
        width = w; height = h; size = font; y = top; self.dark = dark
    }
    func draw() throws -> Data {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width*4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let base = ctx.data else { throw CocoaError(.coderInvalidValue) }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (dark ? NSColor.black : NSColor.white).setFill()
        CGRect(x: 0, y: 0, width: width, height: height).fill()
        let style: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: CGFloat(size)), .foregroundColor: dark ? NSColor.white : NSColor.black]
        let text = "Etch 2026" as NSString
        let bounds = text.size(withAttributes:style)
        precondition(bounds.width < CGFloat(width))
        text.draw(at: CGPoint(x:(CGFloat(width)-bounds.width)/2,y:CGFloat(height-y)-bounds.height),
                  withAttributes:style)
        return Data(bytes:base,count:width*height*4)
    }
}
let cases = [
    Scene(980,225,64,50), Scene(180,26,16,2), Scene(85,18,12,1),
    Scene(136,18,13,1,dark:true), Scene(220,36,22,3), Scene(180,48,26,5),
    Scene(1920,1080,14,700), Scene(3840,1380,16,1088), Scene(5120,1024,15,48,dark:true),
    Scene(1300,2480,42,1078), Scene(1300,1133,32,1090), Scene(700,1380,20,1098),
    Scene(2560,1600,22,1350), Scene(460,68,27,10,dark:true), Scene(720,8600,20,7679),
    Scene(1280,1024,15,48,dark:true), Scene(1920,1024,15,48,dark:true),
    Scene(2560,1024,15,48,dark:true), Scene(3840,1024,15,48,dark:true),
    Scene(5120,1024,15,48), Scene(6016,1024,15,48,dark:true),
    Scene(5120,1024,24,48,dark:true), Scene(5120,1024,15,512,dark:true),
    Scene(6400,1380,15,1096,dark:true), Scene(8192,1100,15,48)
]
let check = CommandLine.arguments.contains("--check")
var failed = false
let helpers = CommandLine.arguments.dropFirst().filter { $0 != "--check" }.map { String($0) }
guard !helpers.isEmpty else { exit(2) }
print("case,helper,width,height,font,top,dark,exit,hits,elapsed_ms")
for (index,scene) in cases.enumerated() {
    let pixels = try scene.draw()
    for k in helpers.indices {
        let i = (k+index)%helpers.count
        let process = Process()
        process.executableURL = URL(fileURLWithPath:helpers[i])
        process.environment = ProcessInfo.processInfo.environment.merging(["ETCH_OCR_LAYOUT":"1"]){_,v in v}
        process.arguments = [String(scene.width),String(scene.height)]
        let input = Pipe(), output = Pipe()
        process.standardInput = input; process.standardOutput = output
        let before = DispatchTime.now().uptimeNanoseconds
        try process.run()
        let timer = DispatchWorkItem { [weak process] in
            if let process, process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline:.now()+60,execute:timer)
        try input.fileHandleForWriting.write(contentsOf:pixels)
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timer.cancel()
        let ms = Double(DispatchTime.now().uptimeNanoseconds-before)/1e6
        let lines = (try? JSONDecoder().decode([Line].self,from:data)) ?? []
        let hits = lines.filter {
            $0.text.contains("2026") && abs($0.bounds.midX - CGFloat(scene.width)/2) < CGFloat(scene.size)*2
                && abs($0.bounds.midY - CGFloat(scene.y)) < CGFloat(scene.size)*1.5
        }.count
        if process.terminationStatus != 0 || hits != 1 || lines.count != 1 { failed = true }
        print("\(index),\(i),\(scene.width),\(scene.height),\(scene.size),\(scene.y),\(scene.dark),\(process.terminationStatus),\(hits),\(ms)")
        fflush(stdout)
    }
}

if check && failed { exit(1) }
