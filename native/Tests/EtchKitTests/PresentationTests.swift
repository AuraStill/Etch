import AppKit
import XCTest
@testable import EtchKit

@MainActor
final class PresentationTests: AppKitTestCase {
    func testScrollHUDHidesDiagnosticsAndOnlyNewMatchesClearAWarning() {
        var state = ScrollPresentation()
        state.start()
        state.receive(.progress(accepted: 3, fallback: 0))
        state.receive(.notice("请回滚", warning: true))
        state.receive(.activity)
        state.receive(.progress(accepted: 3, fallback: 2))
        state.receive(.notice("过期提示", warning: false))
        XCTAssertEqual(state.status, "请回滚")
        XCTAssertTrue(state.warning)
        state.receive(.progress(accepted: 4, fallback: 2))
        XCTAssertFalse(state.warning)
        XCTAssertEqual(state.status, "滚动长截图")
    }

    func testFinishingIgnoresLatePreviewActivityAndAutoScroll() {
        var state = ScrollPresentation()
        state.receive(.activity)
        XCTAssertEqual(state, ScrollPresentation())
        state.start()
        state.receive(.automatic(true))
        state.receive(.finish)
        let frozen = state
        state.receive(.notice("过期警告", warning: true))
        state.receive(.progress(accepted: 9, fallback: 1))
        state.receive(.automatic(true))
        state.receive(.activity)
        XCTAssertEqual(state, frozen)
        state.start()
        XCTAssertEqual(state.phase, .capturing(automatic: false))
    }

    func testSettingsPreserveAlphaRevisionAndUneditedFields() throws {
        let color = EtchColor(r: 17, g: 34, b: 51, a: 100)
        let original = Settings(hotkey: "Ctrl+Option+G", colorPresets: [color, .blue], hotkeyRevision: 4)
        var draft = SettingsDraft(original)
        XCTAssertEqual(try draft.validated(), original)
        draft.prefer(1)
        XCTAssertEqual(try draft.validated().colorPresets, [.blue, color])
        draft.remove(0)
        draft.remove(0)
        XCTAssertEqual(try draft.validated().colorPresets, [color])
        draft.resetPalette()
        XCTAssertEqual(try draft.validated().colorPresets, EtchColor.defaults)
        XCTAssertEqual(original.colorPresets, [color, .blue])
    }

    func testInvalidDraftCannotCommitPartialColorsOrAnInvalidShortcut() throws {
        var draft = SettingsDraft(Settings())
        for invalid in ["", "#000000,", "##ff0000", "#ffeeaa，FFEEAA", "AA+BB1", "#000000, #123"] {
            draft.paletteText = invalid
            XCTAssertThrowsError(try draft.validated(), invalid)
        }
        draft.paletteText = (0...18).map { String(format: "#%06X", $0) }.joined(separator: ",")
        XCTAssertThrowsError(try draft.validated())
        draft.paletteText = "#000000， ffffff"
        XCTAssertEqual(try draft.validated().colorPresets, [.black, .white])
        draft.value.hotkey = "X"
        XCTAssertThrowsError(try draft.validated())
    }

    func testShortcutPreviewUsesTheSameAliasesAsRegistration() {
        XCTAssertEqual(HotKeyManager.displayName("ctrl + opt + cmd + a"), "⌃⌥⌘A")
        XCTAssertEqual(HotKeyManager.displayName("⌥Space"), "⌥空格")
        XCTAssertEqual(HotKeyManager.displayName("shift+cmd+return"), "⇧⌘↩")
        XCTAssertEqual(HotKeyManager.displayName("bad input"), "bad input")
    }

    func testEveryToolHasOneShortcutAndAnAvailableIcon() {
        XCTAssertEqual(Set(EtchTool.toolbarOrder), Set(EtchTool.allCases))
        XCTAssertEqual(Set(EtchTool.toolbarOrder.map(\.keyEquivalent)).count, EtchTool.allCases.count)
        XCTAssertEqual(Set(EtchTool.toolbarOrder.map(\.icon)).count, EtchTool.allCases.count)
        for tool in EtchTool.toolbarOrder {
            XCTAssertTrue(tool.help.contains(tool.keyEquivalent.uppercased()))
        }
    }

    func testAllIconTemplatesDrawDistinctVisibleShapesAtMenuAndRetinaSizes() throws {
        for pixels in [16, 36] {
            var shapes = Set<Data>()
            for icon in EtchIcon.allCases {
                let image = icon.image(pixels == 16 ? 16 : 18)
                XCTAssertTrue(image.isTemplate)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels,
                    pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
                NSGraphicsContext.restoreGraphicsState()
                let alpha = Data((0..<(pixels * pixels)).map { index in
                    let value = bitmap.colorAt(x: index % pixels, y: index / pixels)?.alphaComponent ?? 0
                    return UInt8((value * 255).rounded())
                })
                XCTAssertTrue(alpha.contains { $0 > 127 }, "\(icon) has no solid pixels")
                XCTAssertTrue(alpha.contains(0), "\(icon) has no transparent background")
                XCTAssertTrue(shapes.insert(alpha).inserted, "Duplicate artwork for \(icon)")
            }
        }
    }

    func testMenuAndScrollButtonsUseTheSamePlaybackIcons() throws {
        let menus = AppMenus()
        let menu = NSMenu()
        let hud = ScrollHUDView(size: ScrollHUDLayout.compactSize, showsPreview: false)
        var presentation = ScrollPresentation()
        for automatic in [false, true, false] {
            let previous = presentation
            presentation.start()
            presentation.receive(.automatic(automatic))
            hud.render(presentation, previous: previous)
            menus.render(menu, state: .scrolling(automatic: automatic))
            let title = automatic ? "停止自动滚动" : "开启自动滚动"
            let expected: EtchIcon = automatic ? .stop : .play
            XCTAssertEqual(menu.item(withTitle: title)?.image?.tiffRepresentation, expected.image().tiffRepresentation)
            XCTAssertEqual(hud.auto.image?.tiffRepresentation, expected.image(13).tiffRepresentation)
            for type: NSEvent.EventType in [.mouseEntered, .mouseExited] {
                let event = try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
                if type == .mouseEntered { hud.auto.mouseEntered(with: event) }
                else { hud.auto.mouseExited(with: event) }
                XCTAssertEqual(hud.auto.contentTintColor, automatic ? EtchDesign.caution : .labelColor)
            }
        }
    }

    func testCustomInspectorSecondRowChoosesActualPreset() throws {
        let colors = EtchColor.defaults + (1...9).map { EtchColor(r: $0, g: 41, b: 87) }
        var result: EtchColor?
        let inspector = AnnotationStyleInspector(kind: .pen, style: .init(kind: .pen, color: .blue),
                                                selected: false, presets: colors) { style, commit in
            if commit { result = style.color }
        }
        let swatches = descendants(inspector.view).compactMap { $0 as? NSButton }.filter { $0.toolTip != nil }
        XCTAssertEqual(swatches.count, 18)
        let button = try XCTUnwrap(swatches.last)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
        XCTAssertEqual(result, colors.last)
        XCTAssertLessThanOrEqual(inspector.preferredContentSize.width, 280)
    }

    func testHistoryReloadDropsDeletedPreviewAndKeepsOthers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = HistoryStore(directory: root)
        let recent = RecentCaptures(history)
        let first = try history.add(testImage())
        let second = try history.add(testImage())
        recent.refresh()
        await recent.loadPreviews()
        XCTAssertEqual(recent.thumbnails.count, 2)
        try history.remove(id: first.id)
        recent.refresh()
        XCTAssertEqual(recent.entries, [second])
        XCTAssertNil(recent.thumbnails[first.id])
        XCTAssertNotNil(recent.thumbnails[second.id])
    }

    func testToolbarNeverClipsVisibleCommandsAroundEachBreakpoint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(path: root.appendingPathComponent("settings.json"))
        let history = HistoryStore(directory: root.appendingPathComponent("history"))
        for ocr in [true, false] {
            try store.save(Settings(downloadDir: root.path, ocrEnabled: ocr))
            let editor = try EditorWindowController(
                capture: .init(document: .init(imageW: 64, imageH: 64), image: testImage()),
                settings: store, history: history
            )
            defer { editor.close() }
            let window = try XCTUnwrap(editor.window)
            let content = try XCTUnwrap(window.contentView)
            let bar = try XCTUnwrap(content.subviews.compactMap { $0 as? EtchPanelView }.first)
            let offset = ocr ? 0 : 35
            let widths = [940, 800, 720, 580].flatMap { [$0 - offset, $0 - offset - 1] } + [480, 1120]
            for width in widths {
                window.setContentSize(CGSize(width: width, height: 420))
                editor.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
                content.layoutSubtreeIfNeeded()
                let buttons = descendants(bar).compactMap { $0 as? NSButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
                let labels = buttons.compactMap { $0.accessibilityLabel() }
                XCTAssertEqual(labels.contains("识别文字"), ocr)
                for label in ["标注颜色", "样式", "钉图", "复制", "保存", "丢弃"] {
                    XCTAssertTrue(labels.contains(label), "\(label) at \(width)")
                }
                for button in buttons {
                    let rect = button.convert(button.bounds, to: bar)
                    XCTAssertTrue(bar.bounds.insetBy(dx: -1, dy: -1).contains(rect), "\(width) \(rect) \(bar.bounds)")
                }
            }
        }
    }

    func testCountdownCancellationIsIdempotentAndMenuHasOneExit() {
        let countdown = DelayedCaptureController()
        var cancellations = 0
        countdown.onCancel = { cancellations += 1 }
        countdown.start()
        defer { countdown.clear() }
        let menu = NSMenu()
        let menus = AppMenus()
        menus.render(menu, state: .countdown)
        XCTAssertEqual(menu.items.filter { $0.title.contains("取消") }.count, 1)
        countdown.cancel()
        countdown.cancel()
        XCTAssertFalse(countdown.isActive)
        XCTAssertEqual(cancellations, 1)
    }

    func testLongFeedbackDoesNotStealDrawingEvents() {
        let notice = EditorNotice(message: String(repeating: "保存路径过长", count: 25), error: true, busy: false)
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 480, height: 400))
        let bar = NSView(frame: CGRect(x: 20, y: 10, width: 440, height: 44))
        content.addSubview(bar)
        notice.present(in: content, above: bar)
        content.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(notice.frame.height, 30)
        XCTAssertTrue(content.bounds.contains(notice.frame))
        XCTAssertNil(notice.hitTest(CGPoint(x: notice.frame.midX, y: notice.frame.midY)))
    }

    private func testImage() throws -> EtchImage {
        try XCTUnwrap(RustStitcher.makeImage(data: Data(repeating: 255, count: 64 * 64 * 4), width: 64, height: 64))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}
