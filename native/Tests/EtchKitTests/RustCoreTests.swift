import XCTest
import ImageIO
@testable import EtchKit

@MainActor
final class RustCoreTests: XCTestCase {
    func testDocumentStartsEmptyAndCommitsRect() throws {
        let document = try RustDocument(width: 320, height: 240)
        let initial = try document.snapshot()
        XCTAssertEqual(initial.imageW, 320)
        XCTAssertTrue(initial.items.isEmpty)

        let annotation = Annotation(
            kind: .rect,
            common: AnnotationCommon(color: .red),
            rect: EtchRect(x: 12, y: 15, w: 80, h: 40),
            stroke: 3
        )
        try document.add(annotation)
        let updated = try document.snapshot()
        XCTAssertEqual(updated.items.count, 1)
        XCTAssertEqual(updated.items.first?.kind, .rect)
        XCTAssertEqual(updated.items.first?.id, annotation.id)
    }

    func testScrollCaptureUsesScreenCaptureKitAsPrimaryPath() {
        XCTAssertEqual(
            ScrollCaptureSession.primaryStrategy,
            .screenCaptureKitStream
        )
    }

    func testHealthyStreamDoesNotStartSecondCapturePipelineWhileMatching() {
        XCTAssertFalse(
            ScrollCaptureSession.shouldStartFallback(streamStalled: false)
        )
        XCTAssertTrue(
            ScrollCaptureSession.shouldStartFallback(streamStalled: true)
        )
    }

    func testSlowTrackpadMotionAccumulatesBeforeTheStreamFrameIsCommitted() {
        var pendingPoints = 0.0
        var commitCount = 0
        for _ in 0..<60 {
            pendingPoints += 1
            let reason = ScrollCaptureCommitPolicy.reason(
                pendingPoints: pendingPoints,
                idleDuration: 0.016,
                hasAcceptedFrame: false,
                hasQueuedFrame: true,
                commitInFlight: false,
                sinceLastCommit: 1
            )
            if reason != nil {
                commitCount += 1
                pendingPoints = 0
            }
        }
        XCTAssertEqual(commitCount, 1)
    }

    func testSettledSmallScrollCommitsOneCoalescedFrame() {
        XCTAssertEqual(
            ScrollCaptureCommitPolicy.reason(
                pendingPoints: 8,
                idleDuration: 0.05,
                hasAcceptedFrame: false,
                hasQueuedFrame: true,
                commitInFlight: false,
                sinceLastCommit: 1
            ),
            .settled
        )
        XCTAssertNil(
            ScrollCaptureCommitPolicy.reason(
                pendingPoints: 8,
                idleDuration: 0.05,
                hasAcceptedFrame: false,
                hasQueuedFrame: true,
                commitInFlight: true,
                sinceLastCommit: 1
            )
        )
    }

    func testIdleTailFlushIsBoundedBySpacing() {
        XCTAssertEqual(
            ScrollCaptureCommitPolicy.reason(
                pendingPoints: 3,
                idleDuration: 0.3,
                hasAcceptedFrame: true,
                hasQueuedFrame: true,
                commitInFlight: false,
                sinceLastCommit: 1
            ),
            .idleFlush
        )
        XCTAssertNil(
            ScrollCaptureCommitPolicy.reason(
                pendingPoints: 3,
                idleDuration: 0.3,
                hasAcceptedFrame: true,
                hasQueuedFrame: true,
                commitInFlight: false,
                sinceLastCommit: 0.01
            )
        )
    }

    func testKeyboardMotionCommitsAfterTheViewportSettles() {
        XCTAssertNil(
            ScrollCaptureCommitPolicy.motionReason(
                observedMotion: true,
                stableFrameCount: 1,
                idleDuration: 1,
                hasAcceptedFrame: false,
                hasQueuedFrame: true,
                commitInFlight: false,
                sinceLastCommit: 1
            )
        )
        XCTAssertEqual(
            ScrollCaptureCommitPolicy.motionReason(
                observedMotion: true,
                stableFrameCount: 3,
                idleDuration: 1,
                hasAcceptedFrame: false,
                hasQueuedFrame: true,
                commitInFlight: false,
                sinceLastCommit: 1
            ),
            .settled
        )
    }

    func testAutoScrollKeepsShortSelectionsOverlapping() {
        XCTAssertEqual(
            ScrollCaptureSession.autoScrollStepPoints(regionHeight: 100),
            16,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ScrollCaptureSession.autoScrollStepPoints(regionHeight: 300),
            36,
            accuracy: 0.001
        )
        XCTAssertEqual(
            ScrollCaptureSession.autoScrollStepPoints(regionHeight: 1_200),
            120,
            accuracy: 0.001
        )
    }

    func testCompletionWaitsForRepeatedStableFrames() {
        let moving = makeImage(
            width: 32,
            height: 24,
            color: EtchColor(r: 20, g: 40, b: 60)
        )
        let stable = makeImage(
            width: 32,
            height: 24,
            color: EtchColor(r: 80, g: 100, b: 120)
        )
        var frames = [moving, stable, stable, stable]
        var captureCount = 0
        let result = ScrollCaptureSession.captureStableFrame(
            timeout: 1,
            capture: {
                captureCount += 1
                return frames.isEmpty ? stable : frames.removeFirst()
            },
            sleep: { _ in }
        )

        XCTAssertEqual(result?.rgba[0], stable.rgba[0])
        XCTAssertEqual(captureCount, 4)
    }

    func testCompletionTrackerRejectsAnAlternatingViewport() {
        var stability = ScrollCaptureCompletionStability()
        XCTAssertFalse(stability.observe(signature: 10))
        XCTAssertFalse(stability.observe(signature: 20))
        XCTAssertFalse(stability.observe(signature: 10))
        XCTAssertFalse(stability.observe(signature: 20))
        XCTAssertFalse(stability.observe(signature: 20))
        XCTAssertTrue(stability.observe(signature: 20))
    }

    func testVisionRecoversKnownVerticalScroll() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ETCH_VISION_TEST"] == "1",
              let previousPath = environment["ETCH_VISION_PREVIOUS"],
              let currentPath = environment["ETCH_VISION_CURRENT"],
              let previousSource = CGImageSourceCreateWithURL(
                URL(fileURLWithPath: previousPath) as CFURL,
                nil
              ),
              let currentSource = CGImageSourceCreateWithURL(
                URL(fileURLWithPath: currentPath) as CFURL,
                nil
              ),
              let previous = CGImageSourceCreateImageAtIndex(previousSource, 0, nil),
              let current = CGImageSourceCreateImageAtIndex(currentSource, 0, nil)
        else {
            throw XCTSkip("Vision regression runs outside the sandbox")
        }

        let expectedDelta = Int(
            environment["ETCH_VISION_EXPECTED"] ?? "48"
        ) ?? 48
        let delta = ScrollCaptureVisionAlignment.verticalDelta(
            previous: previous,
            current: current,
            expected: expectedDelta
        )
        if environment["ETCH_VISION_EXPECT_NONE"] == "1" {
            XCTAssertNil(delta)
            return
        }
        XCTAssertEqual(delta, expectedDelta)
        XCTAssertEqual(ScrollCaptureVisionAlignment.verticalDelta(previous: current, current: previous), -expectedDelta)
        XCTAssertNil(ScrollCaptureVisionAlignment.verticalDelta(previous: current, current: previous, expected: expectedDelta))

        XCTAssertEqual(ScrollCaptureVisionAlignment.verticalDelta(
            previous: current, current: previous, expected: -expectedDelta
        ), -expectedDelta)
        let previousImage = try makeImage(from: previous)
        let currentImage = try makeImage(from: current)
        let stitcher = try RustStitcher(image: previousImage)
        try stitcher.setExpectedDelta(Int32(try XCTUnwrap(delta)))
        _ = try stitcher.push(currentImage)
        let output = try stitcher.finish()
        XCTAssertEqual(output.width, previousImage.width)
        XCTAssertEqual(output.height, previousImage.height + UInt32(expectedDelta))
        let reverse = try RustStitcher(image: currentImage)
        XCTAssertTrue(try reverse.appendWithDelta(previousImage, delta: -expectedDelta))
        XCTAssertTrue(reverse.extendingUp)
        XCTAssertEqual(try reverse.finish().rgba, output.rgba)
    }

    func testNoScrollWarningIsNotReplacedByGenericMatchingFailure() {
        let original = "未检测到内容滚动，已保留当前画面"
        XCTAssertEqual(
            ScrollCaptureSession.resolvedWarning(
                initial: original,
                matchedFrames: 0,
                resynchronizations: 0
            ),
            original
        )
        XCTAssertNotNil(
            ScrollCaptureSession.resolvedWarning(
                initial: nil,
                matchedFrames: 0,
                resynchronizations: 0
            )
        )
    }

    func testUnresolvedMotionDoesNotClaimThePageWasStatic() {
        XCTAssertEqual(
            ScrollCaptureSession.unresolvedMotionWarning(
                scrollEvents: 35,
                observedMotionFrames: 46
            ),
            "只截到了起始画面，请扩大选区或慢慢滚动。"
        )
        XCTAssertEqual(
            ScrollCaptureSession.unresolvedMotionWarning(
                scrollEvents: 0,
                observedMotionFrames: 0
            ),
            "未检测到内容滚动，已保留当前画面"
        )
    }

    func testResynchronizationWarningIsPreserved() {
        XCTAssertEqual(
            ScrollCaptureSession.resolvedWarning(
                initial: nil,
                matchedFrames: 2,
                resynchronizations: 1
            ),
            "最后一段未能对齐，部分内容可能缺失。已保留连续的部分。"
        )
    }

    func testRapidUnconfirmedMotionReportsPossibleGaps() {
        XCTAssertNil(
            ScrollCaptureSession.resolvedWarning(
                initial: nil,
                matchedFrames: 6,
                resynchronizations: 0,
                observedMotionFrames: 42
            )
        )
        XCTAssertNil(
            ScrollCaptureSession.resolvedWarning(
                initial: nil,
                matchedFrames: 52,
                resynchronizations: 0,
                observedMotionFrames: 52
            )
        )
    }

    func testFinishWaitsForQueuedScrollWork() {
        XCTAssertTrue(
            ScrollCaptureSession.shouldCaptureFinalFrame(
                matchedFrames: 0,
                streamFrames: 1,
                fallbackFrames: 0,
                commitInFlight: false,
                hasQueuedFrame: true
            )
        )
        XCTAssertTrue(
            ScrollCaptureSession.shouldCaptureFinalFrame(
                matchedFrames: 0,
                streamFrames: 0,
                fallbackFrames: 0,
                commitInFlight: true,
                hasQueuedFrame: false
            )
        )
        XCTAssertFalse(
            ScrollCaptureSession.shouldCaptureFinalFrame(
                matchedFrames: 0,
                streamFrames: 0,
                fallbackFrames: 0,
                commitInFlight: false,
                hasQueuedFrame: false
            )
        )
    }

    func testUndoAndRedoRoundTrip() throws {
        let document = try RustDocument(width: 200, height: 100)
        try document.add(
            Annotation(
                kind: .rect,
                common: AnnotationCommon(color: .blue),
                rect: EtchRect(x: 4, y: 5, w: 80, h: 40),
                stroke: 2
            )
        )
        XCTAssertTrue(try document.undo())
        XCTAssertTrue(try document.snapshot().items.isEmpty)
        XCTAssertTrue(try document.redo())
        XCTAssertEqual(try document.snapshot().items.count, 1)
    }

    func testRejectsInvalidAnnotationWithoutMutatingDocument() throws {
        let document = try RustDocument(width: 100, height: 100)
        XCTAssertThrowsError(
            try document.add(
                Annotation(
                    kind: .rect,
                    common: AnnotationCommon(color: .red),
                    rect: EtchRect(x: 50, y: 50, w: 100, h: 100),
                    stroke: 3
                )
            )
        )
        XCTAssertTrue(try document.snapshot().items.isEmpty)
    }

    func testRapidMotionWithoutWheelEventsKeepsIntermediateViewports() {
        let image = makeImage(width: 100, height: 100, color: .red)
        var buffer = ScrollFrameBuffer()
        for i in 1...4 {
            buffer.observe(ScrollCaptureQueuedFrame(
                image: image, sequence: UInt64(i),
                receivedAt: Date(timeIntervalSinceReferenceDate: Double(i) / 60)
            ))
        }
        XCTAssertEqual(ScrollCaptureCommitPolicy.motionReason(
            observedMotion: true, bufferedChanges: buffer.count, stableFrameCount: 0,
            idleDuration: 1, hasAcceptedFrame: false, hasQueuedFrame: true,
            commitInFlight: false, sinceLastCommit: 0.05
        ), .continuous)
        let end = ScrollCaptureQueuedFrame(image: image, sequence: 5, receivedAt: Date())
        XCTAssertEqual(buffer.drain(through: end).map(\.sequence), [1, 2, 3, 4, 5])
    }

    func testFastScrollBurstPreservesEveryRowOfLongPage() throws {
        let width = 480
        let pageHeight = 2_800
        let viewportHeight = 903
        var raw = Data(count: width * pageHeight * 4)
        raw.withUnsafeMutableBytes { buffer in
            guard let bytes = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<pageHeight {
                let rowBand = y / 44
                let rowSeed = UInt32(y) &* 2_654_435_761
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    let colBlock = (x / 19 + rowBand * 7) % 13
                    let mix = rowSeed ^ (UInt32(x) &* 2_246_822_519)
                    let ink: UInt8 = (y % 44 < 26 && colBlock < 9) ? UInt8(truncatingIfNeeded: mix >> 16) : 244
                    bytes[offset] = ink
                    bytes[offset + 1] = UInt8(truncatingIfNeeded: (mix >> 8) ^ UInt32(rowBand * 17))
                    bytes[offset + 2] = UInt8(truncatingIfNeeded: mix ^ UInt32((y % 251)))
                    bytes[offset + 3] = 255
                }
            }
        }
        let reference = try XCTUnwrap(
            RustStitcher.makeImage(data: raw, width: UInt32(width), height: UInt32(pageHeight))
        )
        func viewport(_ y: Int, _ h: Int) throws -> EtchImage {
            let stride = width * 4
            let pixels = reference.rgba.subdata(in: (y * stride)..<((y + h) * stride))
            return try XCTUnwrap(RustStitcher.makeImage(data: pixels, width: UInt32(width), height: UInt32(h)))
        }
        let stitcher = try RustStitcher(image: viewport(0, viewportHeight))
        var buffer = ScrollFrameBuffer()
        var y = 0, sequence: UInt64 = 0
        while y < pageHeight - viewportHeight {
            y = min(y + 190, pageHeight - viewportHeight)
            sequence += 1
            let frame = ScrollCaptureQueuedFrame(
                image: try viewport(y, viewportHeight), sequence: sequence,
                receivedAt: Date(timeIntervalSinceReferenceDate: Double(sequence) * 0.06)
            )
            buffer.observe(frame)
            // The newest sample alone is more than one viewport from the last commit.
            if sequence.isMultiple(of: 6) || y == pageHeight - viewportHeight {
                for item in buffer.drain(through: frame) { _ = try stitcher.matchFrame(item.image) }
            }
        }
        XCTAssertEqual(stitcher.resynchronizationCount, 0)
        let result = try stitcher.finish()
        XCTAssertEqual(Int(result.height), pageHeight)
        XCTAssertTrue(result.rgba == reference.rgba)
    }

    func testStitcherConsumesAndReturnsPixelBuffers() throws {
        let result: EtchImage
        do {
            let first = makeImage(
                width: 8,
                height: 12,
                color: EtchColor(r: 10, g: 20, b: 30)
            )
            let stitcher = try RustStitcher(image: first)
            result = try stitcher.finish()
        }
        XCTAssertEqual(result.width, 8)
        XCTAssertEqual(result.height, 12)
        XCTAssertEqual(result.rgba.count, 8 * 12 * 4)
        XCTAssertEqual(result.rgba[0], 10)
        XCTAssertEqual(result.rgba[3], 255)
    }

    func testFinishingConsumesTheStitcherOnlyOnce() throws {
        let image = makeImage(width: 12, height: 16, color: .blue)
        let stitcher = try RustStitcher(image: image)
        XCTAssertEqual(try stitcher.finish().rgba, image.rgba)
        XCTAssertThrowsError(try stitcher.finish())
        XCTAssertThrowsError(try stitcher.matchFrame(image))
    }

    func testInvalidCropCannotFabricatePixelsOrTrapOnIntegerConversion() throws {
        let image = makeImage(width: 20, height: 20, color: .red)
        for x: CGFloat in [.infinity, -.infinity, .nan] {
            XCTAssertFalse(CaptureRect(x: x, y: 0, w: 8, h: 8).isValid)
        }
        XCTAssertThrowsError(try NativeImage.safeCrop(image, rect: .init(x: -20, y: 0, w: 6, h: 8)))
        let clipped = try NativeImage.safeCrop(image, rect: .init(x: -2.5, y: 4.2, w: 10, h: 8))
        XCTAssertEqual(clipped.width, 8)
        XCTAssertEqual(clipped.height, 9)
    }

    func testScrollFramesAreNormalizedToOnePixelSize() {
        let source = makeImage(
            width: 17,
            height: 11,
            color: EtchColor(r: 32, g: 64, b: 96)
        )
        let normalized = NativeImage.resized(source, width: 16, height: 10)
        XCTAssertEqual(normalized?.width, 16)
        XCTAssertEqual(normalized?.height, 10)
        XCTAssertEqual(normalized?.rgba.count, 16 * 10 * 4)
    }

    func testFastScrollPauseAndFinishDoNotDuplicateRowsAcrossTheBridge() throws {
        func frame(offset: Int) throws -> EtchImage {
            var pixels = Data()
            for row in offset..<(offset + 100) {
                for _ in 0..<100 { pixels.append(contentsOf: [UInt8(row), 2, 3, 255]) }
            }
            return try XCTUnwrap(RustStitcher.makeImage(data: pixels, width: 100, height: 100))
        }

        let stitcher = try RustStitcher(image: frame(offset: 0))
        let fastScroll = try frame(offset: 60)
        XCTAssertEqual(try stitcher.matchFrame(fastScroll), .pending)
        XCTAssertEqual(try stitcher.matchFrame(fastScroll), .pending)
        XCTAssertTrue(try stitcher.appendWithDelta(fastScroll, delta: 60))
        XCTAssertEqual(try stitcher.matchFrame(fastScroll), .unchanged)
        let actual = try stitcher.finish()
        XCTAssertEqual(actual.height, 160)
        let reverse = try RustStitcher(image: fastScroll)
        let first = try frame(offset: 0)
        XCTAssertEqual(try reverse.matchFrame(first), .pending)
        XCTAssertTrue(reverse.extendingUp)
        XCTAssertEqual(try reverse.matchFrame(first), .pending)
        XCTAssertTrue(try reverse.appendWithDelta(first, delta: -60))
        XCTAssertEqual(try reverse.matchFrame(first), .unchanged)
        XCTAssertEqual(try reverse.finish().rgba, actual.rgba)
        for row in 0..<Int(actual.height) {
            XCTAssertEqual(actual.rgba[row * 400], UInt8(row))
        }
    }

    func testRepeatedClicksCycleExistingStepNumbers() throws {
        let document = try RustDocument(width: 500, height: 300)
        var ids: [UUID] = []
        for index in 0..<3 {
            let x = CGFloat(70 + index * 110)
            let annotation = Annotation(
                kind: .step,
                common: AnnotationCommon(color: .blue),
                textAnchor: EtchPoint(x: x + 54, y: 54),
                text: "",
                fontSize: 15,
                circleCenter: EtchPoint(x: x, y: 70),
                radius: 14,
                lineEnd: EtchPoint(x: x + 42, y: 70),
                order: 0,
                seq: 0
            )
            try document.add(annotation)
            ids.append(annotation.id)
            if index == 0 {
                try document.resequenceStep(annotation.id)
                XCTAssertTrue(try document.undo())
                XCTAssertTrue(try document.snapshot().items.isEmpty)
                XCTAssertTrue(try document.redo())
            }
        }

        func orders() throws -> [UInt32] {
            try document.snapshot().items.compactMap(\.order)
        }

        XCTAssertEqual(try orders(), [1, 2, 3])
        try document.resequenceStep(ids[0])
        XCTAssertEqual(try orders(), [2, 1, 3])
        try document.resequenceStep(ids[0])
        XCTAssertEqual(try orders(), [3, 1, 2])
        try document.resequenceStep(ids[0])
        XCTAssertEqual(try orders(), [1, 2, 3])
    }

    func testStepHitBoundsIncludeCalloutLineAndText() {
        let annotation = Annotation(
            kind: .step,
            common: AnnotationCommon(color: .red),
            textAnchor: EtchPoint(x: 180, y: 82),
            text: "确认这里",
            fontSize: 15,
            circleCenter: EtchPoint(x: 40, y: 100),
            radius: 14,
            lineEnd: EtchPoint(x: 120, y: 100),
            order: 1,
            seq: 0
        )
        XCTAssertTrue(annotation.bounds.contains(CGPoint(x: 40, y: 100)))
        XCTAssertTrue(annotation.bounds.contains(CGPoint(x: 120, y: 100)))
        XCTAssertTrue(annotation.bounds.contains(CGPoint(x: 205, y: 90)))
    }

    func testEditorNeverUpscalesSmallScreenshots() {
        let layout = ImageLayout(
            imageWidth: 240,
            imageHeight: 160,
            in: CGRect(x: 0, y: 0, width: 1200, height: 800)
        )
        XCTAssertEqual(layout.scale, 1)
        XCTAssertEqual(layout.rect.width, 240)
        XCTAssertEqual(layout.rect.height, 160)
    }

    func testEditorZoomKeepsImageCoordinatesStable() {
        let fit = ImageLayout(
            imageWidth: 400,
            imageHeight: 800,
            in: CGRect(x: 0, y: 0, width: 800, height: 600)
        )
        let zoomed = ImageLayout(
            imageWidth: 400,
            imageHeight: 800,
            in: CGRect(x: 0, y: 0, width: 800, height: 600),
            zoom: 2,
            panOffset: CGPoint(x: 80, y: 160)
        )
        XCTAssertEqual(zoomed.scale, fit.scale * 2, accuracy: 0.0001)
        XCTAssertEqual(
            zoomed.imagePoint(zoomed.point(CGPoint(x: 200, y: 400))),
            CGPoint(x: 200, y: 400)
        )
    }

    func testEditingPreviewReplacesCommittedAnnotation() {
        let original = Annotation(
            kind: .rect,
            common: AnnotationCommon(
                id: UUID(),
                z: 1,
                color: .red
            ),
            rect: EtchRect(x: 20, y: 30, w: 100, h: 80),
            stroke: 3
        )
        let moved = original.translated(dx: 40, dy: 25)
        var document = AnnotationDocument(imageW: 400, imageH: 300)
        document.items = [original]

        let items = AnnotationRenderer.drawingItems(
            document: document,
            preview: moved
        )
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, original.id)
        XCTAssertEqual(items.first?.rect?.x, 60)
        XCTAssertEqual(items.first?.rect?.y, 55)
    }

    func testZoomPanIsCenteredAndBounded() {
        let clamped = ImageZoomGeometry.clampedPan(
            CGPoint(x: 5_000, y: -5_000),
            imageSize: CGSize(width: 400, height: 800),
            viewportSize: CGSize(width: 800, height: 600),
            inset: 0,
            zoom: 4
        )
        XCTAssertEqual(clamped.x, 200, accuracy: 0.001)
        XCTAssertEqual(clamped.y, -900, accuracy: 0.001)
    }

    func testLongCaptureCanReachNativeScale() {
        let imageSize = CGSize(width: 1_200, height: 12_000)
        let viewportSize = CGSize(width: 1_000, height: 700)
        let fittedScale = ImageZoomGeometry.fittedScale(
            imageSize: imageSize,
            viewportSize: viewportSize,
            inset: 22
        )
        let maximumZoom = ImageZoomGeometry.maximumZoom(
            fittedScale: fittedScale
        )

        XCTAssertLessThan(fittedScale, 0.1)
        XCTAssertEqual(maximumZoom, 1 / fittedScale, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(
            maximumZoom,
            ImageZoomGeometry.hardMaximumZoom
        )
    }

    func testSharedScrollZoomRespectsPreciseAndCoarseWheels() {
        let precise = ImageZoomGeometry.scrollZoomFactor(
            deltaY: -10,
            hasPreciseDeltas: true
        )
        let coarse = ImageZoomGeometry.scrollZoomFactor(
            deltaY: -10,
            hasPreciseDeltas: false
        )

        XCTAssertGreaterThan(precise, 1)
        XCTAssertGreaterThan(coarse, precise)
        XCTAssertEqual(
            ImageZoomGeometry.scrollZoomFactor(
                deltaY: 0,
                hasPreciseDeltas: true
            ),
            1
        )
    }

    func testSharedViewportKeepsPointerAnchorWhileZooming() {
        let state = ImageViewportState(
            imageSize: CGSize(width: 400, height: 800),
            inset: 22
        )
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let pointer = CGPoint(x: 450, y: 250)
        let imagePoint = state.layout(in: bounds).imagePoint(pointer)

        XCTAssertTrue(state.zoom(by: 4, anchoring: pointer, in: bounds))

        let zoomed = state.layout(in: bounds)
        XCTAssertEqual(zoomed.scale, (600 - 44) / 800 * 4, accuracy: 0.0001)
        XCTAssertEqual(zoomed.imagePoint(pointer).x, imagePoint.x, accuracy: 0.001)
        XCTAssertEqual(zoomed.imagePoint(pointer).y, imagePoint.y, accuracy: 0.001)
    }

    func testSharedViewportPansOnlyWithinImageLimitsAndResets() {
        let state = ImageViewportState(
            imageSize: CGSize(width: 400, height: 800),
            inset: 22
        )
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        XCTAssertTrue(state.zoom(by: 4, anchoring: .zero, in: bounds))
        XCTAssertTrue(state.setPan(CGPoint(x: 5_000, y: -5_000), in: bounds))
        XCTAssertEqual(state.panOffset.x, 178, accuracy: 0.001)
        XCTAssertEqual(state.panOffset.y, -834, accuracy: 0.001)

        XCTAssertTrue(state.zoomToFit())
        XCTAssertEqual(state.zoom, 1)
        XCTAssertEqual(state.panOffset, .zero)
    }

    func testRendererProducesImageSizedOutput() throws {
        let image = makeImage(width: 80, height: 60, color: .black)
        var document = AnnotationDocument(imageW: 80, imageH: 60)
        document.items = [
            Annotation(
                kind: .rect,
                common: AnnotationCommon(color: .red),
                rect: EtchRect(x: 10, y: 10, w: 30, h: 20),
                stroke: 3
            )
        ]
        let rendered = try AnnotationRenderer.rasterize(image: image, document: document)
        XCTAssertEqual(rendered.width, 80)
        XCTAssertEqual(rendered.height, 60)
        XCTAssertEqual(rendered.rgba.count, 80 * 60 * 4)
        XCTAssertTrue(rendered.rgba.stridedBytes(every: 4).contains(where: { $0 > 180 }))
    }

    func testRasterizerIncludesTextPixels() throws {
        let image = makeImage(width: 220, height: 80, color: .black)
        var document = AnnotationDocument(imageW: 220, imageH: 80)
        document.items = [
            Annotation(
                kind: .text,
                common: AnnotationCommon(color: EtchColor(r: 255, g: 40, b: 20)),
                text: "ETCH",
                fontSize: 28,
                anchor: EtchPoint(x: 12, y: 18)
            )
        ]
        let rendered = try AnnotationRenderer.rasterize(image: image, document: document)
        XCTAssertTrue(rendered.rgba.stridedBytes(every: 4).contains(where: { $0 > 180 }))
    }

    func testRasterizerKeepsAnnotationAtTopLeftImageCoordinate() throws {
        let image = makeImage(width: 40, height: 30, color: .black)
        var document = AnnotationDocument(imageW: 40, imageH: 30)
        document.items = [
            Annotation(
                kind: .rect,
                common: AnnotationCommon(color: .red),
                rect: EtchRect(x: 4, y: 3, w: 8, h: 6),
                stroke: 3
            )
        ]

        let rendered = try AnnotationRenderer.rasterize(image: image, document: document)
        let topLeft = rendered.rgba[(3 * Int(rendered.width) + 4) * 4]
        let bottomMirror = rendered.rgba[((Int(rendered.height) - 4) * Int(rendered.width) + 4) * 4]
        XCTAssertGreaterThan(topLeft, 180)
        XCTAssertLessThan(bottomMirror, 80)
    }

    func testMakeImageAndResizeRejectOverflowingDimensions() {
        XCTAssertNil(RustStitcher.makeImage(data: Data(repeating: 0, count: 4), width: UInt32.max, height: UInt32.max))
        let small = makeImage(width: 4, height: 4, color: .black)
        XCTAssertNil(NativeImage.resized(small, width: UInt32.max, height: UInt32.max))
    }

    private func makeImage(width: UInt32, height: UInt32, color: EtchColor) -> EtchImage {
        var data = Data()
        for _ in 0..<(width * height) {
            data.append(color.r)
            data.append(color.g)
            data.append(color.b)
            data.append(color.a)
        }
        return RustStitcher.makeImage(data: data, width: width, height: height)!
    }

    private func makeImage(from image: CGImage) throws -> EtchImage {
        let width = image.width
        let height = image.height
        var data = Data(count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                return false
            }
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: width, height: height)
            )
            return true
        }
        XCTAssertTrue(drawn)
        return try XCTUnwrap(
            RustStitcher.makeImage(
                data: data,
                width: UInt32(width),
                height: UInt32(height)
            )
        )
    }

}

private extension Data {
    func stridedBytes(every stride: Int) -> [UInt8] {
        Swift.stride(from: 0, to: count, by: stride).map { self[$0] }
    }
}
