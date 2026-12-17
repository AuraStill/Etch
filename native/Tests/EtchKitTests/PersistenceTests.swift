import Foundation
import XCTest
@testable import EtchKit

@MainActor
final class PersistenceTests: XCTestCase {
    func testSettingsMigrationAndValidation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("settings.json")
        let old = Settings(
            hotkey: "Command+Shift+2",
            downloadDir: directory.path,
            hotkeyRevision: 1
        )
        try JSONEncoder().encode(old).write(to: path)

        let store = SettingsStore(path: path)
        XCTAssertEqual(store.settings.hotkey, "Alt+Space")
        XCTAssertEqual(store.settings.hotkeyRevision, 3)
        XCTAssertThrowsError(
            try store.save(
                Settings(
                    hotkey: "",
                    downloadDir: directory.path
                )
            )
        )
    }

    func testUnreadableSettingsJSONReplacesThePreviousBackup() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let path = directory.appendingPathComponent("settings.json")
        let backup = path.appendingPathExtension("broken")
        let malformed = Data("{".utf8)
        try malformed.write(to: path)
        try Data("old backup".utf8).write(to: backup)

        let store = SettingsStore(path: path)
        XCTAssertEqual(try Data(contentsOf: backup), malformed)
        let restored = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: path))
        XCTAssertEqual(restored, store.settings)
        XCTAssertEqual(restored.hotkey, Settings().hotkey)
    }

    func testFailedSettingsBackupDoesNotOverwriteSourceOrDeleteExistingDirectory() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let settings = root.appendingPathComponent("settings.json")
        let backup = settings.appendingPathExtension("broken")
        try files.createDirectory(at: backup, withIntermediateDirectories: true)
        let marker = backup.appendingPathComponent("existing")
        let malformed = Data("{".utf8)
        try malformed.write(to: settings)
        try Data("keep".utf8).write(to: marker)
        _ = SettingsStore(path: settings)
        XCTAssertEqual(try Data(contentsOf: settings), malformed)
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
    }

    func testHistoryRejectsReplacedImageWithDifferentDimensions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = HistoryStore(directory: root)
        let original = try XCTUnwrap(RustStitcher.makeImage(data: Data(count: 400), width: 10, height: 10))
        let entry = try history.add(original)
        let replacement = try XCTUnwrap(RustStitcher.makeImage(data: Data(count: 400), width: 20, height: 5))
        try NativeImage.writePNG(replacement, to: entry.imagePath)
        XCTAssertThrowsError(try history.load(id: entry.id))
        XCTAssertEqual(history.list().count, 1)
    }

    func testHistoryNeverRemovesUnrelatedFilesFromAnInvalidIndex() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("history")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let unrelated = root.appendingPathComponent("keep.txt")
        try Data("preserve".utf8).write(to: unrelated)
        let id = UUID()
        let invalid = HistoryEntry(id: id, imagePath: unrelated.path, thumbPath: unrelated.path,
                                   createdAt: 100, width: 12, height: 20)
        try JSONEncoder().encode(["entries": [invalid]]).write(to: directory.appendingPathComponent("index.json"))
        let store = HistoryStore(directory: directory)
        XCTAssertTrue(store.list().isEmpty)
        try store.remove(id: id)
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
    }

    func testMissingThumbnailFallsBackToBoundedOriginal() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let store = HistoryStore(directory: directory)
        let image = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 255, count: 32 * 800 * 4), width: 32, height: 800
        ))
        let entry = try store.add(image)
        try files.removeItem(atPath: entry.thumbPath)
        let thumb = try XCTUnwrap(HistoryStore.thumbnailCGImage(at: entry.thumbPath))
        XCTAssertLessThanOrEqual(thumb.height, 360)
        XCTAssertGreaterThan(thumb.width, 0)
    }

    func testHistoryKeepsThreeAndRemovesOldFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory)
        var entries: [HistoryEntry] = []
        for value in 0..<4 {
            var data = Data()
            for _ in 0..<(24 * 16) {
                data.append(UInt8(value * 20))
                data.append(30)
                data.append(40)
                data.append(255)
            }
            let image = RustStitcher.makeImage(data: data, width: 24, height: 16)!
            entries.append(try store.add(image))
        }
        XCTAssertEqual(store.list().count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entries[0].imagePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: entries[3].imagePath))
        XCTAssertNotNil(HistoryStore.thumbnailCGImage(at: entries[3].thumbPath))
    }

    func testFailedHistoryCommitKeepsPreviousImagesAndCanBeRetried() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = HistoryStore(directory: directory)
        defer { try? files.removeItem(at: directory) }
        let image = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 255, count: 24 * 16 * 4), width: 24, height: 16
        ))
        let previous = try (0..<3).map { _ in try store.add(image) }
        let index = directory.appendingPathComponent("index.json")
        let backup = directory.appendingPathComponent("index.backup")
        try files.moveItem(at: index, to: backup)
        try files.createDirectory(at: index, withIntermediateDirectories: false)
        let filesBeforeFailure = Set(try files.contentsOfDirectory(atPath: directory.path))

        XCTAssertThrowsError(try store.add(image))
        XCTAssertThrowsError(try store.remove(id: previous[0].id))
        XCTAssertEqual(store.list().map(\.id), previous.reversed().map(\.id))
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: directory.path)), filesBeforeFailure)

        try files.removeItem(at: index)
        try files.moveItem(at: backup, to: index)
        let newest = try store.add(image)
        let reloaded = HistoryStore(directory: directory)
        XCTAssertEqual(reloaded.list().map(\.id), [newest.id, previous[2].id, previous[1].id])
        XCTAssertFalse(files.fileExists(atPath: previous[0].imagePath))
        try reloaded.remove(id: previous[1].id)
        XCTAssertFalse(files.fileExists(atPath: previous[1].thumbPath))
        XCTAssertEqual(HistoryStore(directory: directory).list().map(\.id), [newest.id, previous[2].id])
    }

    func testUnreadableHistoryIndexIsPreserved() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let index = directory.appendingPathComponent("index.json")
        let corrupt = Data("incomplete index".utf8)
        try corrupt.write(to: index)
        let store = HistoryStore(directory: directory)
        let image = try XCTUnwrap(RustStitcher.makeImage(data: Data(repeating: 255, count: 4), width: 1, height: 1))
        XCTAssertThrowsError(try store.add(image))
        XCTAssertEqual(try Data(contentsOf: index), corrupt)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path), ["index.json"])
    }

    func testShortcutStillFiresAfterConflictAndSettingsWriteFailure() throws {
        var registered: [UInt32: UInt32] = [:]
        let manager = HotKeyManager { keyCode, _, id, value in
            guard keyCode != 28 else { throw HotKeyError.alreadyRegistered(value) }
            registered[id] = keyCode
            return { registered.removeValue(forKey: id) }
        }
        var triggered = 0
        manager.onPress = { triggered += 1 }
        try manager.register("Alt+Space")
        let original = try XCTUnwrap(registered.keys.first)
        try manager.register("⌥Space")
        XCTAssertEqual(registered, [original: 49])

        XCTAssertThrowsError(try manager.register("Command+8"))
        XCTAssertThrowsError(try manager.register("Command+7") {
            XCTAssertEqual(registered.count, 2)
            throw CocoaError(.fileWriteNoPermission)
        })
        XCTAssertEqual(manager.current, "⌥Space")
        XCTAssertEqual(registered, [original: 49])
        manager.deliverPress(id: original)

        try manager.register("Command+7")
        let replacement = try XCTUnwrap(registered.keys.first)
        XCTAssertNotEqual(replacement, original)
        manager.deliverPress(id: original)
        manager.deliverPress(id: replacement)
        XCTAssertEqual(triggered, 2)
    }

    func testColorHexRoundTrip() {
        XCTAssertEqual(EtchColor(hex: "#FF7A00"), EtchColor(r: 255, g: 122, b: 0))
        XCTAssertNil(EtchColor(hex: "not-a-color"))
    }

    func testGlobalHotKeyParserAcceptsSupportedShortcuts() throws {
        let space = try HotKeyManager.parse("Alt+Space")
        XCTAssertEqual(space.keyCode, 49)
        XCTAssertNotEqual(space.modifiers, 0)

        let commandShift = try HotKeyManager.parse("Command+Shift+2")
        XCTAssertEqual(commandShift.keyCode, 19)
        XCTAssertNotEqual(commandShift.modifiers, 0)
        XCTAssertThrowsError(try HotKeyManager.parse("Unknown+Key"))
        XCTAssertThrowsError(try HotKeyManager.parse("a"))
        XCTAssertThrowsError(try HotKeyManager.parse("Space"))
    }

    func testImageIOPNGWriteAndAtomicOverwriteLeaveNoTempFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("etch-png-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let target = directory.appendingPathComponent("capture.png")
        let firstPixels = Data([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255])
        let first = try XCTUnwrap(RustStitcher.makeImage(data: firstPixels, width: 2, height: 2))
        try NativeImage.writePNG(first, to: target.path)

        let secondPixels = Data([10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255, 100, 110, 120, 255])
        let second = try XCTUnwrap(RustStitcher.makeImage(data: secondPixels, width: 2, height: 2))
        try NativeImage.writePNG(second, to: target.path)

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files, ["capture.png"])

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(target as CFURL, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.width, 2)
        XCTAssertEqual(decoded.height, 2)
        let roundTrip = try XCTUnwrap(NativeImage.pixelData(from: decoded))
        XCTAssertEqual(roundTrip, secondPixels)
    }
}
