import AppKit
import EtchText
import XCTest
@testable import EtchKit

@MainActor
final class ImageTextTests: AppKitTestCase {
    private func line(_ text: String, x: CGFloat = 10, y: CGFloat = 20) -> RecognizedLine {
        let stops = (0...text.count).map { x + 10 * CGFloat($0) }
        return RecognizedLine(text: text, bounds: CGRect(x: x, y: y, width: CGFloat(text.count) * 10, height: 16),
                              stops: stops)
    }

    func testMixedLanguageFilterAndPunctuation() {
        XCTAssertEqual(RecognizedLine.supportedText("  中文（測試）＋ ABC, #123.45!  "), "中文（測試）＋ ABC, #123.45!")
        XCTAssertEqual(RecognizedLine.supportedText("9🙂  Тест  7"), "9 7")
        XCTAssertEqual(RecognizedLine.supportedText("こんにちはあいう"), "")
    }

    func testMixedLanguageReverseDragAndLineOrder() {
        let selection = ImageTextSelection()
        selection.install(RecognizedLine.readingOrder([line("Next 42!", y: 62), line("中文，Test")]))
        XCTAssertFalse(selection.begin(at: CGPoint(x: 300, y: 300), clicks: 1))
        XCTAssertTrue(selection.begin(at: CGPoint(x: 80, y: 68), clicks: 1))
        XCTAssertTrue(selection.drag(to: CGPoint(x: 20, y: 28)))
        selection.end()
        XCTAssertEqual(selection.selectedText, "文，Test\nNext 42")
        XCTAssertTrue(selection.clear())
        XCTAssertNil(selection.selectedText)
        selection.begin(at: CGPoint(x: 55, y: 26), clicks: 2)
        XCTAssertEqual(selection.selectedText, "Test")
        selection.begin(at: CGPoint(x: 70, y: 68), clicks: 3)
        XCTAssertEqual(selection.selectedText, "Next 42!")
    }

    func testCancellingAnEarlySelectionDropsItsCopyRequest() {
        let selection = ImageTextSelection()
        var waiting = [Bool]()
        selection.onWaitingForText = { waiting.append($0) }
        let work = Task<[RecognizedLine], Error> { [line("123")] }
        selection.observe(work)
        XCTAssertTrue(selection.begin(at: CGPoint(x: 14, y: 23), clicks: 1))
        XCTAssertTrue(selection.drag(to: CGPoint(x: 41, y: 23)))
        selection.end()
        XCTAssertTrue(selection.copyIfSelected { _ in XCTFail("Cancelled gesture copied text") })
        XCTAssertTrue(selection.clear())
        XCTAssertEqual(waiting, [true, false])
        XCTAssertFalse(selection.copyIfSelected { _ in XCTFail("Unexpected copy") })
        selection.selectAll()
        XCTAssertTrue(selection.copyIfSelected { _ in XCTFail("Closed editor copied text") })
        selection.stop()
        XCTAssertTrue(work.isCancelled)
        XCTAssertFalse(selection.pendingSelection)
        XCTAssertEqual(waiting, [true, false, true, false])
    }

    func testSelectionExcludesRedactedLinesAndResetsOnStop() {
        let selection = ImageTextSelection()
        selection.install([line("A"), line("秘密：123456", y: 60), line("B", y: 95)])
        selection.selectAll()
        selection.excluded = [CGRect(x: 42, y: 60, width: 18, height: 16)]
        XCTAssertNil(selection.selectedText)
        XCTAssertFalse(selection.contains(CGPoint(x: 20, y: 65)))
        selection.selectAll()
        XCTAssertEqual(selection.selectedText, "A\nB")
        selection.stop()
        XCTAssertNil(selection.allText)
        XCTAssertFalse(selection.ready)
    }

    func testProportionalGlyphsAndZoomedCoordinates() {
        let line = RecognizedLine(text: "i中8", bounds: CGRect(x: 40, y: 200, width: 40, height: 22),
                                  stops: [40, 44, 68, 80])
        let selection = ImageTextSelection()
        selection.install([line])
        let layout = ImageLayout(imageWidth: 240, imageHeight: 600,
                                 in: CGRect(x: 0, y: 0, width: 450, height: 350),
                                 zoom: 3, panOffset: CGPoint(x: 16, y: -20))
        let start = layout.point(CGPoint(x: 44, y: 202))
        let end = layout.point(CGPoint(x: 68, y: 202))
        selection.begin(at: layout.imagePoint(start), clicks: 1)
        selection.drag(to: layout.imagePoint(end))
        selection.end()
        XCTAssertEqual(selection.selectedText, "中")
    }

    func testVisionRecognizesOfflineBilingualImageAndTileBoundary() throws {
        guard ProcessInfo.processInfo.environment["ETCH_OCR_HELPER_PATH"] != nil else {
            throw XCTSkip("Run with the built OCR helper and local Vision access")
        }
        let w = 1300, h = 2480
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSColor.white.setFill()
        CGRect(x: 0, y: 0, width: w, height: h).fill()
        let data = try XCTUnwrap(ctx.data)
        func snapshot() throws -> EtchImage {
            try XCTUnwrap(RustStitcher.makeImage(data: Data(bytes: data, count: w * h * 4), width: UInt32(w), height: UInt32(h)))
        }
        XCTAssertNil(try OCREngine.recognize(snapshot()))
        for (y, text) in [(50,"Hello Etch! Test 2026, order #123.45"), (160,"中文测试，订单号：123456。"),
                          (1078,"繁體中文，測試文字。"), (2178,"Second page 543210"), (2350,"最后一行，测试成功！")] {
            (text as NSString).draw(at: CGPoint(x: 65, y: h - y - 42),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 42), .foregroundColor: NSColor.black])
        }
        let image = try snapshot()
        let recognized = try XCTUnwrap(OCREngine.recognize(image))
        XCTAssertTrue(recognized.contains("Hello"), recognized)
        XCTAssertTrue(recognized.contains("123.45"), recognized)
        XCTAssertTrue(recognized.contains("中文测试"), recognized)
        XCTAssertTrue(recognized.contains("123456"), recognized)
        XCTAssertEqual(recognized.components(separatedBy: "繁體中文").count, 2, recognized)
        XCTAssertEqual(recognized.components(separatedBy: "543210").count, 2, recognized)
        XCTAssertTrue(recognized.contains("最后一行"), recognized)
        let selection = ImageTextSelection()
        selection.start(image)
        defer { selection.stop() }
        var copied: String?
        XCTAssertTrue(selection.begin(at: CGPoint(x: 70, y: 180), clicks: 1))
        XCTAssertTrue(selection.drag(to: CGPoint(x: 710, y: 180)))
        selection.end()
        XCTAssertTrue(selection.copyIfSelected { copied = $0 })
        XCTAssertNil(copied)
        let deadline = Date().addingTimeInterval(60)
        while !selection.ready, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        XCTAssertTrue(copied?.contains("123456") == true)
        XCTAssertTrue(selection.begin(at: CGPoint(x: 85, y: 180), clicks: 3))
        XCTAssertTrue(selection.selectedText?.contains("123456") == true)
    }
}
