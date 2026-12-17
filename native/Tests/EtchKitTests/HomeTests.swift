import AppKit
import AVFoundation
import XCTest
@testable import EtchKit

@MainActor
final class HomeTests: AppKitTestCase {
    func testArtworkAndMovieShareTheSameCoordinateSpace() async throws {
        let poster = try XCTUnwrap(AbyssArt.image("poster"))
        XCTAssertNotNil(AbyssArt.image("mark"))
        let file = try XCTUnwrap(AbyssArt.url("abyss", "mov"))
        let asset = AVURLAsset(url: file)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(video.first)
        let size = try await track.load(.naturalSize)
        let rate = try await track.load(.nominalFrameRate)
        XCTAssertEqual(video.count, 1)
        XCTAssertTrue(audio.isEmpty)
        XCTAssertEqual(size, CGSize(width: poster.width, height: poster.height))
        XCTAssertEqual(rate, 30, accuracy: 0.01)
        let first = try await AVAssetImageGenerator(asset: asset).image(at: .zero).image
        let later = try await AVAssetImageGenerator(asset: asset).image(at: CMTime(seconds: 2, preferredTimescale: 30)).image
        XCTAssertNotEqual(NativeImage.pixelData(from: first), NativeImage.pixelData(from: later))
    }

    func testDragIsReversibleAndScaleIndependent() throws {
        for size in [CGSize(width: 480, height: 360), CGSize(width: 800, height: 500)] {
            let a = CGPoint(x: size.width / 4, y: size.height / 4)
            let b = CGPoint(x: size.width * 0.75, y: size.height * 0.75)
            let region = try XCTUnwrap(AbyssRegion.drag(from: a, to: b, in: size))
            XCTAssertEqual(region, AbyssRegion.drag(from: b, to: a, in: size))
            for scale in [1, 2] {
                let raster = CGSize(width: 480 * scale, height: 360 * scale)
                XCTAssertEqual(AbyssRegion.pixels(region, in: raster),
                               CGRect(x: 120 * scale, y: 90 * scale, width: 240 * scale, height: 180 * scale))
            }
        }
    }

    func testDragClipsToTheSceneAndRejectsEmptySelections() {
        let size = CGSize(width: 200, height: 100)
        XCTAssertNil(AbyssRegion.drag(from: .zero, to: .zero, in: size))
        XCTAssertNil(AbyssRegion.drag(from: .zero, to: CGPoint(x: 12, y: 1), in: .zero))
        XCTAssertNil(AbyssRegion.drag(from: CGPoint(x: -15, y: 7), to: CGPoint(x: -1, y: 10), in: size))
        let clipped = AbyssRegion.drag(from: CGPoint(x: 240, y: -20), to: CGPoint(x: -60, y: 80), in: size)
        XCTAssertEqual(clipped, CGRect(x: 0, y: 0, width: 1, height: 0.8))
    }

    func testStaticPreviewCropIsNotArchived() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = HistoryStore(directory: folder)
        let poster = try XCTUnwrap(AbyssArt.image("poster"))
        let corner = try XCTUnwrap(AbyssRegion.crop(poster, to: CGRect(x: 0, y: 0, width: 0.25, height: 0.25)))
        for _ in 0..<HistoryStore.limit { try history.add(corner) }
        let all = history.list()
        let preview = HomePreview(image: try XCTUnwrap(AbyssRegion.crop(poster, to: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))))
        XCTAssertEqual(preview.image.width, 480)
        XCTAssertEqual(preview.image.height, 360)
        XCTAssertEqual(history.list(), all)
        XCTAssertEqual(try history.load(id: all[2].id).rgba, corner.rgba)
        XCTAssertNil(AbyssRegion.crop(poster, to: .zero))
    }

    func testPlaybackPausesAndTearsDown() {
        let playback = AbyssPlayback()
        playback.update(playing: false)
        XCTAssertNil(playback.player)
        playback.update(playing: true)
        let first = playback.player
        XCTAssertNotNil(first)
        XCTAssertTrue(first?.isMuted == true)
        XCTAssertFalse(first?.preventsDisplaySleepDuringVideoPlayback == true)
        playback.update(playing: false)
        XCTAssertEqual(first?.rate, 0)
        playback.update(playing: true)
        XCTAssertTrue(first === playback.player)
        playback.stop()
        XCTAssertNil(playback.player)
        XCTAssertTrue(first?.items().isEmpty == true)
    }

    func testConsoleCancelsAnimationsEvenWhenLayoutIsDeferred() throws {
        let terminal = TerminalSurface(frame: CGRect(x: 0, y: 0, width: 240, height: 72))
        let root = try XCTUnwrap(terminal.layer)
        func running(_ layer: CALayer) -> Set<String> {
            var keys = Set(layer.animationKeys() ?? [])
            for child in layer.sublayers ?? [] { keys.formUnion(running(child)) }
            return keys
        }
        terminal.display(CaptureCommand.area.command, animated: true, typing: true)
        terminal.layoutSubtreeIfNeeded()
        XCTAssertTrue(running(root).isSuperset(of: ["roll", "blink", "type"]))
        terminal.display(CaptureCommand.scroll.command, animated: true, typing: false)
        terminal.layoutSubtreeIfNeeded()
        XCTAssertFalse(running(root).contains("type"))
        terminal.display(CaptureCommand.scroll.command, animated: false, typing: false)
        XCTAssertTrue(running(root).isEmpty)
    }

    func testPinTracksClosingFromBothHomeAndFloatingPanel() throws {
        let presentation = HomePresentation()
        let poster = try XCTUnwrap(AbyssArt.image("poster"))
        let image = try XCTUnwrap(AbyssRegion.crop(poster, to: CGRect(x: 0, y: 0, width: 0.3, height: 0.3)))
        let id = UUID()
        presentation.showPin(image, id: id, selectText: false)
        XCTAssertEqual(presentation.pinnedID, id)
        presentation.unpin()
        XCTAssertNil(presentation.pinnedID)
        let prior = Set(NSApp.windows.map(ObjectIdentifier.init))
        presentation.showPin(image, id: id, selectText: false)
        let pin = try XCTUnwrap(NSApp.windows.first { !prior.contains(ObjectIdentifier($0)) && $0.level == .floating })
        pin.close()
        XCTAssertNil(presentation.pinnedID)
    }

    func testLayoutAndReticlesStayWithinBounds() {
        for w in [480.0, 600, 708, 900] {
            for h in [410.0, 510, 628] {
                let layout = HomeLayout(width: w, height: h)
                XCTAssertEqual(layout.inset * 2 + layout.thumbnail.width * 3 + layout.gap * 2, w, accuracy: 0.01)
                XCTAssertGreaterThanOrEqual(layout.stage, 250)
                let controls = max(40, layout.stage * 0.132) + layout.stage * (0.048 + 0.122 + 0.209)
                    + layout.buttonHeight * 3 + 5 + (layout.stage < 310 ? 12 : 16) + 7
                XCTAssertLessThanOrEqual(controls, layout.stage)
                for region in CaptureCommand.allCases.map(\.region) + [AbyssRegion.idle] {
                    XCTAssertTrue(CGRect(x: 0, y: 0, width: 1, height: 1).contains(region))
                    XCTAssertGreaterThan(w - (1 - region.minX) * layout.seaWidth, layout.inset + layout.panelWidth)
                }
            }
        }
    }
}
