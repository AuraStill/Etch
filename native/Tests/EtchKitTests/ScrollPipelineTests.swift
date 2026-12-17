import CEtchNativeSupport
import XCTest
@testable import EtchKit

@MainActor
final class ScrollPipelineTests: XCTestCase {
    private func image(_ w: Int, _ h: Int, offset: Int = 0) throws -> EtchImage {
        var pixels = Data(capacity: w * h * 4)
        for y in offset..<(offset + h) {
            let value = UInt32(y) &* 0x9e3779b9
            for x in 0..<w {
                let n = value ^ (UInt32(x) &* 0x85ebca77)
                pixels.append(contentsOf: [UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 16),
                                           UInt8(truncatingIfNeeded: n >> 24), 255])
            }
        }
        return try XCTUnwrap(RustStitcher.makeImage(data: pixels, width: UInt32(w), height: UInt32(h)))
    }

    func testSelectionRoundTripsAcrossDisplayOriginsOrientationsAndDensities() {
        for display in [
            CGRect(x: 0, y: 0, width: 1600, height: 900),
            CGRect(x: -900, y: -370, width: 900, height: 1600),
            CGRect(x: 1600, y: 210, width: 900, height: 1600),
            CGRect(x: 0, y: -900, width: 1600, height: 900)
        ] {
            let geometry = CaptureCoordinator.DisplayGeometry(appKitFrame: display, quartzFrame: display)
            for scale: CGFloat in [1, 1.25, 1.5, 2, 3] {
                let raster = CGSize(width: display.width * scale, height: display.height * scale)
                for crop in [CGRect(origin: .zero, size: raster),
                             CGRect(x: 5, y: 13, width: 793, height: 211),
                             CGRect(x: raster.width - 77, y: raster.height - 37, width: 77, height: 37)] {
                    let selection = geometry.selection(crop, in: raster)
                    var output = EtchCaptureGeometry()
                    XCTAssertTrue(etch_capture_geometry(display, selection, scale, &output))
                    XCTAssertEqual(output.sourceRect.minX * scale, crop.minX, accuracy: 0.0001)
                    XCTAssertEqual(output.sourceRect.minY * scale, crop.minY, accuracy: 0.0001)
                    XCTAssertEqual(output.width, UInt32(crop.width))
                    XCTAssertEqual(output.height, UInt32(crop.height))
                }
            }
        }
    }

    func testInvalidGeometryCannotSelectAnAdjacentDisplay() {
        let display = CGRect(x: -900, y: -370, width: 900, height: 1600)
        var output = EtchCaptureGeometry()
        for rect in [CGRect.zero, display.offsetBy(dx: 1, dy: 0), display.offsetBy(dx: 0, dy: -1),
                     CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1),
                     CGRect(x: -30, y: 0, width: -20, height: 30)] {
            XCTAssertFalse(etch_capture_geometry(display, rect, 2, &output))
        }
        for scale: Double in [0, -1, .nan, .infinity, .greatestFiniteMagnitude] {
            XCTAssertFalse(etch_capture_geometry(display, display, scale, &output))
        }
    }

    func testDensityChangesAndRoundingAreSafeButRotationIsNotStretched() throws {
        let original = try image(160, 96)
        for source in [try image(80, 48), try image(161, 95), try image(240, 144)] {
            let normalized = try XCTUnwrap(ScrollViewport.normalized(source, to: original))
            XCTAssertEqual(normalized.pixelSize, original.pixelSize)
        }
        XCTAssertNil(ScrollViewport.normalized(try image(96, 160), to: original))
        XCTAssertNil(ScrollViewport.normalized(try image(160, 112), to: original))
    }

    func testFinishingImmediatelyAfterOneJumpKeepsThePendingTailAndWarns() throws {
        let matcher = try ScrollFrameMatcher(initial: image(96, 144)) { _, _, _ in nil }
        XCTAssertEqual(try matcher.match(image(96, 144, offset: 50)), .pending)
        XCTAssertEqual(try matcher.match(image(96, 144, offset: 600)), .unmatched)
        XCTAssertTrue(matcher.unresolved)
        XCTAssertEqual(try matcher.stitcher.finish().rgba, try image(96, 194).rgba)
        XCTAssertNotNil(ScrollCaptureSession.resolvedWarning(
            initial: nil, matchedFrames: 1, resynchronizations: 0, unresolvedTail: matcher.unresolved
        ))
    }

    func testOnlyUnlocatedFramesUseVisionAndReturningToAnchorResolvesGap() throws {
        for sign in [1, -1] {
            var attempts = 0
            let frame = { (y: Int) in try self.image(96, 144, offset: 200 + sign * y) }
            let matcher = try ScrollFrameMatcher(initial: frame(0)) { _, _, _ in
                attempts += 1
                return sign * 28  // A bad proposal must not overwrite the anchor.
            }
            XCTAssertEqual(try matcher.match(frame(46)), .pending)
            XCTAssertEqual(try matcher.match(frame(92)), .appended)
            XCTAssertEqual(try matcher.match(frame(46)), .unchanged)
            XCTAssertEqual(try matcher.match(frame(92)), .unchanged)
            XCTAssertEqual(attempts, 0)
            for expected: RustStitcher.FrameMatch in [.unmatched, .unmatched, .lostOverlap] {
                XCTAssertEqual(try matcher.match(image(96, 144, offset: 900)), expected)
            }
            XCTAssertEqual(attempts, 3)
            XCTAssertEqual(matcher.stitcher.resynchronizationCount, 1)
            XCTAssertEqual(try matcher.match(frame(92)), .unchanged)
            XCTAssertEqual(matcher.stitcher.resynchronizationCount, 0)
            XCTAssertEqual(try matcher.stitcher.finish().rgba, try image(96, 236, offset: sign > 0 ? 200 : 108).rgba)
        }
    }
}
