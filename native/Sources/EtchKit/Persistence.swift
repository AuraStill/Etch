import AppKit
import CoreGraphics
import Foundation
import ImageIO

public struct EtchPaths: Sendable {
    public let applicationSupport: URL
    public let cache: URL
    public let settings: URL
    public let history: URL

    public init(fileManager: FileManager = .default) {
        let supportBase = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let cacheBase = fileManager.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches", isDirectory: true)
        let support = supportBase.appendingPathComponent("com.etch.screenshot", isDirectory: true)
        let cache = cacheBase.appendingPathComponent("com.etch.screenshot", isDirectory: true)
        self.applicationSupport = support
        self.cache = cache
        self.settings = support.appendingPathComponent("settings.json")
        self.history = support.appendingPathComponent("history", isDirectory: true)
        try? fileManager.createDirectory(at: support, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: cache, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: history, withIntermediateDirectories: true)
    }
}

public final class SettingsStore {
    private let path: URL
    private(set) public var settings: Settings

    public init(path: URL) {
        self.path = path
        let original = Self.readSettings(at: path)
        var value = original ?? Settings()
        let current = Settings()
        if value.hotkeyRevision < current.hotkeyRevision {
            let oldDefaults = ["Ctrl+A", "Command+Shift+2", "Control+Alt+A"]
            if oldDefaults.contains(where: {
                $0.caseInsensitiveCompare(value.hotkey) == .orderedSame
            }) {
                value.hotkey = current.hotkey
            }
            value.hotkeyRevision = current.hotkeyRevision
        }
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(
            atPath: value.downloadDir,
            isDirectory: &isDirectory
        ) || !isDirectory.boolValue {
            value.downloadDir = current.downloadDir
        }
        if (try? HotKeyManager.parse(value.hotkey)) == nil { value.hotkey = current.hotkey }
        self.settings = value
        if original != value { _ = try? save(value) }
    }

    private static func readSettings(at path: URL) -> Settings? {
        guard let data = try? Data(contentsOf: path) else { return nil }
        if let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            return decoded
        }
        let backup = path.appendingPathExtension("broken")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: path, to: backup)
        return nil
    }

    @discardableResult
    public func save(_ value: Settings) throws -> Settings {
        guard !value.hotkey.trimmingCharacters(in: .whitespaces).isEmpty,
              value.hotkey.count <= 80
        else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        guard !value.colorPresets.isEmpty, value.colorPresets.count <= 18 else {
            throw NSError(
                domain: "Etch.Settings",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "预设颜色数量必须在 1–18 之间"]
            )
        }
        _ = try HotKeyManager.parse(value.hotkey)
        var seen = Set<String>()
        guard value.colorPresets.allSatisfy({ seen.insert($0.hex).inserted }) else {
            throw NSError(
                domain: "Etch.Settings",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "预设颜色不能重复"]
            )
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: value.downloadDir,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw NSError(
                domain: "Etch.Settings",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "保存目录不存在或不是文件夹"]
            )
        }
        let directory = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder.pretty.encode(value)
        try data.write(to: path, options: .atomic)
        settings = value
        return value
    }

}

@MainActor
public final class HistoryStore {
    public static let limit = 3

    private struct Index: Codable {
        var entries: [HistoryEntry]
    }

    let directory: URL
    private let indexURL: URL
    private let indexLoadError: Error?
    private var entries: [HistoryEntry]

    public init(directory: URL) {
        self.directory = directory
        indexURL = directory.appendingPathComponent("index.json")
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        var loaded: [HistoryEntry] = []
        var loadError: Error?
        if FileManager.default.fileExists(atPath: indexURL.path) {
            do {
                loaded = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL)).entries
            } catch {
                loadError = error
            }
        }
        indexLoadError = loadError
        loaded.removeAll {
            !FileManager.default.fileExists(atPath: $0.imagePath)
                || $0.width == 0
                || $0.height == 0
        }
        loaded.sort { $0.createdAt > $1.createdAt }
        self.entries = Array(loaded.prefix(Self.limit))
    }

    public func list() -> [HistoryEntry] {
        entries
    }

    nonisolated public static func thumbnailCGImage(at path: String) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(
            URL(fileURLWithPath: path) as CFURL,
            nil
        ) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    @discardableResult
    public func add(_ image: EtchImage) throws -> HistoryEntry {
        if let indexLoadError { throw indexLoadError }
        return try addPrepared(Self.prepare(image, in: directory))
    }

    struct PreparedEntry: Sendable {
        let entry: HistoryEntry

        func discard() {
            HistoryStore.removeFiles(for: entry)
        }
    }

    nonisolated static func prepare(
        _ image: EtchImage, in directory: URL, writeImage: ((URL) throws -> Void)? = nil
    ) throws -> PreparedEntry {
        let id = UUID()
        let imageURL = directory.appendingPathComponent("\(id.uuidString).png")
        let thumbURL = directory.appendingPathComponent("\(id.uuidString).thumb.png")
        let entry = HistoryEntry(
            id: id,
            imagePath: imageURL.path,
            thumbPath: thumbURL.path,
            createdAt: Int64(Date().timeIntervalSince1970 * 1000),
            width: image.width,
            height: image.height
        )
        do {
            if let writeImage {
                try writeImage(imageURL)
            } else {
                try NativeImage.writePNG(image, to: imageURL.path)
            }
            try writeThumbnail(image, to: thumbURL)
        } catch {
            removeFiles(for: entry)
            throw error
        }
        return PreparedEntry(entry: entry)
    }

    @discardableResult
    func addPrepared(_ prepared: PreparedEntry) throws -> HistoryEntry {
        do {
            if let indexLoadError { throw indexLoadError }
            let updated = Array(([prepared.entry] + entries).prefix(Self.limit))
            try commit(updated)
            return prepared.entry
        } catch {
            prepared.discard()
            throw error
        }
    }

    public func remove(id: UUID) throws {
        if let indexLoadError { throw indexLoadError }
        guard entries.contains(where: { $0.id == id }) else { return }
        try commit(entries.filter { $0.id != id })
    }

    public func load(id: UUID) throws -> EtchImage {
        guard let entry = entries.first(where: { $0.id == id }) else { throw CocoaError(.fileNoSuchFile) }
        return try Self.loadImage(entry)
    }

    nonisolated static func loadImage(_ entry: HistoryEntry) throws -> EtchImage {
        guard let source = CGImageSourceCreateWithURL(
                URL(fileURLWithPath: entry.imagePath) as CFURL,
                nil
              ),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let data = NativeImage.pixelData(from: image),
              let result = RustStitcher.makeImage(
                data: data,
                width: UInt32(image.width),
                height: UInt32(image.height)
              )
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result
    }

    private func commit(_ updated: [HistoryEntry]) throws {
        let data = try JSONEncoder.pretty.encode(Index(entries: updated))
        try data.write(to: indexURL, options: .atomic)
        let retainedIDs = Set(updated.map(\.id))
        let removed = entries.filter { !retainedIDs.contains($0.id) }
        entries = updated
        removed.forEach(Self.removeFiles)
        NotificationCenter.default.post(name: .etchHistoryChanged, object: self)
    }

    nonisolated private static func removeFiles(for entry: HistoryEntry) {
        try? FileManager.default.removeItem(atPath: entry.imagePath)
        try? FileManager.default.removeItem(atPath: entry.thumbPath)
    }

    nonisolated private static func writeThumbnail(_ image: EtchImage, to url: URL) throws {
        let maxWidth: CGFloat = 360
        let maxHeight: CGFloat = 240
        let scale = min(
            maxWidth / CGFloat(image.width),
            maxHeight / CGFloat(image.height),
            1
        )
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
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.interpolationQuality = .high
        context.draw(
            image.cgImage,
            in: CGRect(x: 0, y: 0, width: width, height: height)
        )
        guard let thumbnail = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                "public.png" as CFString,
                1,
                nil
              )
        else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

public enum ImageExport {
    struct PendingPNG: Sendable {
        let temporaryURL: URL
        let directory: String

        func commit() throws -> URL {
            let destination = try ImageExport.nextDownloadURL(in: directory)
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            return destination
        }

        func discard() {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }

    public static func nextDownloadURL(in directory: String) throws -> URL {
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        guard FileManager.default.fileExists(atPath: base.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stem = "Etch \(formatter.string(from: Date()))"
        for suffix in 0..<1000 {
            let name = suffix == 0 ? "\(stem).png" : "\(stem) (\(suffix)).png"
            let url = base.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    public static func save(_ image: EtchImage, to directory: String) throws -> URL {
        let staged = try prepare(image, in: directory)
        defer { staged.discard() }
        return try staged.commit()
    }

    static func prepare(_ image: EtchImage, in directory: String) throws -> PendingPNG {
        let temporaryURL = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent(".etch-\(UUID().uuidString).png")
        let staged = PendingPNG(temporaryURL: temporaryURL, directory: directory)
        do {
            try NativeImage.writePNG(image, to: temporaryURL.path)
            return staged
        } catch {
            staged.discard()
            throw error
        }
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
