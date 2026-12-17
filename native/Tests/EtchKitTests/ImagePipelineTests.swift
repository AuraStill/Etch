import AppKit
import ImageIO
import XCTest
@testable import EtchKit

@MainActor
final class ImagePipelineTests: AppKitTestCase {
    private func pattern() throws -> EtchImage {
        var pixels = Data()
        for y in 0..<18 {
            for x in 0..<23 { pixels.append(contentsOf: [UInt8(x * 11), UInt8(y * 13), 127, 255]) }
        }
        return try XCTUnwrap(EtchImage(rgba: pixels, width: 23, height: 18))
    }

    private func decoded(_ data: Data) throws -> Data {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return try XCTUnwrap(NativeImage.pixelData(from: image))
    }

    func testFastCropPreservesRowsAndOutwardRounding() throws {
        let original = try pattern()
        let external = EtchImage(cgImage: original.cgImage, rgba: Data(), width: 23, height: 18)
        for rect in [
            CaptureRect(x: 4.1, y: 1.5, w: 11.6, h: 12.9),
            CaptureRect(x: -3, y: -3, w: 12, h: 13),
            CaptureRect(x: 17.6, y: 14.3, w: 12, h: 13),
            CaptureRect(x: 0, y: 0, w: 23, h: 18),
        ] {
            let crop = try NativeImage.cropWithBounds(original, rect: rect)
            let reference = try NativeImage.cropWithBounds(external, rect: rect)
            XCTAssertEqual(crop.pixels, reference.pixels)
            XCTAssertEqual(crop.image.rgba, reference.image.rgba)
            if crop.pixels.size == original.pixelSize { XCTAssertTrue(crop.image.cgImage === original.cgImage) }
        }
        XCTAssertThrowsError(try NativeImage.safeCrop(original, rect: .init(x: 24, y: 0, w: 10, h: 10)))
    }

    func testOpaqueClipboardAndImageIOFallbacks() throws {
        let original = try pattern()
        let payload = try NativeImage.makePasteboardPayload(original)
        XCTAssertEqual(payload.png, RustClipboard.png(original))
        XCTAssertEqual(try decoded(payload.png), original.rgba)
        XCTAssertEqual(try decoded(payload.tiff), original.rgba)
        let external = EtchImage(cgImage: original.cgImage, rgba: Data(), width: 23, height: 18)
        XCTAssertNil(RustClipboard.png(external))
        XCTAssertEqual(try decoded(NativeImage.makePasteboardPayload(external).png), original.rgba)
        var pixels = original.rgba
        pixels.replaceSubrange(0..<4, with: [64, 32, 16, 128])
        let translucent = try XCTUnwrap(EtchImage(rgba: pixels, width: 23, height: 18))
        XCTAssertNil(RustClipboard.png(translucent))
        XCTAssertEqual(try decoded(NativeImage.makePasteboardPayload(translucent).png), pixels)
    }

    func testParallelClipboardPreservesBothFormats() throws {
        var pixels = Data(repeating: 255, count: 1024 * 1024 * 4)
        pixels[0] = 17
        pixels[pixels.count - 2] = 73
        let image = try XCTUnwrap(EtchImage(rgba: pixels, width: 1024, height: 1024))
        let payload = try NativeImage.makePasteboardPayload(image)
        XCTAssertEqual(try decoded(payload.png), pixels)
        XCTAssertEqual(try decoded(payload.tiff), pixels)
    }

    func testCopyPreparesWithoutDiskAndArchivesDeliveredPNG() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = try pattern()
        let output = try EditorOutput.prepare(.copy, source: source,
            document: AnnotationDocument(imageW: source.width, imageH: source.height),
            historyDirectory: root, recognizeText: { _ in nil })
        guard case .clipboard(let image, let payload) = output else { return XCTFail("Missing clipboard data") }
        XCTAssertFalse(files.fileExists(atPath: root.path))
        let history = HistoryStore(directory: root)
        try await history.archiveCopy(image, png: payload.png)
        let entry = try XCTUnwrap(history.list().first)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: entry.imagePath)), payload.png)
        XCTAssertTrue(files.fileExists(atPath: entry.thumbPath))
        XCTAssertEqual(try history.load(id: entry.id).rgba, source.rgba)
    }

    func testCopyArchiveFailureLeavesNoStagedFiles() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try Data("invalid".utf8).write(to: root.appendingPathComponent("index.json"))
        let history = HistoryStore(directory: root)
        let image = try pattern()
        let payload = try NativeImage.makePasteboardPayload(image)
        do {
            try await history.archiveCopy(image, png: payload.png)
            XCTFail("Expected broken history index to reject the archive")
        } catch {
            XCTAssertTrue(history.list().isEmpty)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path), ["index.json"])
            XCTAssertEqual(try decoded(payload.png), image.rgba)
        }
    }
}
