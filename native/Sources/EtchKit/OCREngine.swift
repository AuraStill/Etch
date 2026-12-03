import AppKit
import Foundation

/// 本地离线 OCR 调度器：将原始 RGBA 像素写入临时文件并唤起独立短生命周期子进程
/// `EtchOCRHelper`（通过 `.mappedIfSafe` 内存映射读取并调用 Apple Vision），
/// 使主进程在非 OCR 期间保持 0 MB Vision 内存占用。
public enum OCREngine {
    public static func recognize(_ image: EtchImage) throws -> String? {
        let helper = try helperURL()
        // Pass large uncompressed RGBA frames via a temporary file so the
        // helper can memory-map pixels without pipe deadlocks or buffer copies.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("etch-ocr-\(UUID().uuidString).rgba")
        try image.rgba.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let process = Process()
        let output = Pipe()
        process.executableURL = helper
        process.arguments = [
            String(image.width),
            String(image.height),
            tempURL.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let value = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationReason == .exit, process.terminationStatus == 4 {
            return nil
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let text = String(data: value, encoding: .utf8)
        else {
            throw NativeCaptureError.failed("本地文字识别失败，请重试。")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private static func helperURL() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["ETCH_OCR_HELPER_PATH"] {
            let url = URL(fileURLWithPath: override)
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw NativeCaptureError.failed("OCR helper 不可执行")
            }
            return url
        }
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/EtchOCRHelper")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw NativeCaptureError.failed("OCR helper 未安装")
        }
        return url
    }
}
