import AppKit
import EtchText

/// Recognition runs in a short-lived process. Only the text and its geometry
/// return to the editor. Pixel buffers never travel through the output pipe.
public enum OCREngine {
    public static func recognize(_ image: EtchImage) throws -> String? {
        let lines = try analyze(image, process: Process())
        return lines.isEmpty ? nil : lines.map(\.text).joined(separator: "\n")
    }

    static func start(_ image: EtchImage) -> Task<[RecognizedLine], Error> {
        Task.detached(priority: .utility) {
            let process = Process()
            return try await withTaskCancellationHandler {
                try analyze(image, process: process)
            } onCancel: {
                if process.isRunning { process.terminate() }
            }
        }
    }

    private static func analyze(_ image: EtchImage, process: Process) throws -> [RecognizedLine] {
        try Task.checkCancellation()
        let helper = try helperURL()
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("etch-ocr-\(UUID().uuidString)")
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let pixels = directory.appendingPathComponent("pixels.rgba")
        try image.rgba.write(to: pixels)
        let output = Pipe()
        process.executableURL = helper
        process.arguments = [String(image.width), String(image.height), pixels.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["ETCH_OCR_LAYOUT": "1"]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        if Task.isCancelled && process.isRunning { process.terminate() }
        let timeout = DispatchWorkItem { [weak process] in
            if let process, process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try Task.checkCancellation()
        if process.terminationReason == .exit, process.terminationStatus == 4 { return [] }
        if process.terminationReason == .exit, process.terminationStatus == 7 {
            throw NativeCaptureError.failed("系统文字识别服务未返回结果，请稍后重试或检查运行环境。")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let lines = try? JSONDecoder().decode([RecognizedLine].self, from: data),
              lines.allSatisfy({ line in
                  // Allow subpixel rounding at the outer edges of a Vision observation.
                  line.isValid && line.bounds.minX >= -1 && line.bounds.minY >= -1 &&
                  line.bounds.maxX <= CGFloat(image.width) + 1 && line.bounds.maxY <= CGFloat(image.height) + 1
              })
        else { throw NativeCaptureError.failed("文字识别失败，请重试。") }
        return lines
    }

    private static func helperURL() throws -> URL {
        let override = ProcessInfo.processInfo.environment["ETCH_OCR_HELPER_PATH"]
        let url = override.map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/EtchOCRHelper")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw NativeCaptureError.failed("文字识别不可用，请重新安装 Etch。")
        }
        return url
    }
}
