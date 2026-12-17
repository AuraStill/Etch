import AppKit
import XCTest
@testable import EtchKit

@MainActor
final class P2WorkflowTests: AppKitTestCase {
    func testScrollControlsUseFreeSpaceAndAvoidTheSelectionCenter() {
        let screen = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let wideSelection = CGRect(x: 20, y: 30, width: 1_160, height: 390)
        let above = ScrollHUDLayout.place(selection: wideSelection, visible: screen, otherDisplays: [])
        XCTAssertTrue(above.showsPreview)
        XCTAssertTrue(screen.contains(above.frame))
        XCTAssertFalse(above.frame.intersects(wideSelection))

        let selectionWithNarrowGap = CGRect(x: 0, y: 0, width: 1_200, height: 625)
        let compact = ScrollHUDLayout.place(selection: selectionWithNarrowGap, visible: screen, otherDisplays: [])
        XCTAssertFalse(compact.showsPreview)
        XCTAssertFalse(compact.frame.intersects(selectionWithNarrowGap))

        let secondScreen = CGRect(x: -1_000, y: 20, width: 1_000, height: 740)
        let outside = ScrollHUDLayout.place(selection: screen, visible: screen, otherDisplays: [secondScreen])
        XCTAssertTrue(outside.showsPreview)
        XCTAssertTrue(secondScreen.contains(outside.frame))
        XCTAssertFalse(outside.frame.intersects(screen))

        let corner = ScrollHUDLayout.place(selection: screen, visible: screen, otherDisplays: [])
        XCTAssertFalse(corner.showsPreview)
        XCTAssertTrue(screen.contains(corner.frame))
        XCTAssertFalse(corner.frame.contains(CGPoint(x: screen.midX, y: screen.midY)))
    }

    func testCanvasAndExportMatchForCalloutsChineseTextAndMosaic() throws {
        let width = 320
        let height = 200
        var pixels = Data(repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 88..<172 {
                for x in 231..<303 {
                    bytes[(y * width + x) * 4] = UInt8((y - 88) * 3)
                }
            }
        }
        let image = try XCTUnwrap(RustStitcher.makeImage(data: pixels, width: UInt32(width), height: UInt32(height)))
        var document = AnnotationDocument(imageW: image.width, imageH: image.height)
        document.items = [
            Annotation(kind: .note, common: .init(z: 1, color: .red),
                       rect: EtchRect(x: 10, y: 10, w: 120, h: 54), arrowTip: EtchPoint(x: 175, y: 37),
                       textAnchor: EtchPoint(x: 19, y: 18), text: "截图备注\n第二行", fontSize: 15),
            Annotation(kind: .step, common: .init(z: 2, color: .blue), textAnchor: EtchPoint(x: 88, y: 98),
                       text: "选择这个项目", fontSize: 15, circleCenter: EtchPoint(x: 32, y: 106), radius: 14,
                       lineEnd: EtchPoint(x: 79, y: 106), order: 12),
            Annotation(kind: .text, common: .init(z: 3, color: .black), text: "第一行中文\n第二行中文",
                       fontSize: 15, anchor: EtchPoint(x: 25, y: 140)),
            Annotation(kind: .mosaic, common: .init(z: 4, color: .blue),
                       rect: EtchRect(x: 231, y: 88, w: 72, h: 84), block: 14),
        ]
        let exported = try AnnotationRenderer.rasterize(image: image, document: document)

        let inset = 22
        let previewWidth = width + inset * 2
        let previewHeight = height + inset * 2
        var preview = Data(count: previewWidth * previewHeight * 4)
        let drew = preview.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: previewWidth, height: previewHeight, bitsPerComponent: 8,
                bytesPerRow: previewWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            context.draw(image.cgImage, in: CGRect(x: inset, y: inset, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(previewHeight))
            context.scaleBy(x: 1, y: -1)
            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            defer { NSGraphicsContext.current = previous }
            _ = AnnotationRenderer.draw(image: image, document: document,
                in: CGRect(x: 0, y: 0, width: previewWidth, height: previewHeight), drawImage: false)
            return true
        }
        XCTAssertTrue(drew)
        let cropped = (0..<height).reduce(into: Data()) { result, row in
            let start = ((inset + row) * previewWidth + inset) * 4
            result.append(preview[start..<(start + width * 4)])
        }
        XCTAssertEqual(cropped, exported.rgba)
        XCTAssertLessThan(exported.rgba[(39 * width + 170) * 4 + 1], 180, "the note's arrowhead is visible")
        XCTAssertLessThan(exported.rgba[(92 * width + 237) * 4], exported.rgba[(165 * width + 237) * 4])
    }

    func testNarrowEditorExposesToolsAndKeepsOutputButtons() throws {
        let (controller, _, directory) = try makeEditor()
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        window.setContentSize(CGSize(width: 620, height: 540))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        content.layoutSubtreeIfNeeded()
        let popup = try XCTUnwrap(subviews(content).compactMap { $0 as? NSPopUpButton }.first { $0.pullsDown })
        XCTAssertFalse(popup.isHiddenOrHasHiddenAncestor)
        let chooseStep = try XCTUnwrap(popup.menu?.items.first { $0.title == "步骤" })
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(chooseStep.action), to: chooseStep.target, from: chooseStep))
        let canvas = try XCTUnwrap(subviews(content).compactMap { $0 as? EditorCanvasView }.first)
        XCTAssertEqual(canvas.tool, .step)
        XCTAssertEqual(chooseStep.state, .on)
        let save = try button(in: controller, label: "保存")
        XCTAssertFalse(save.isHiddenOrHasHiddenAncestor)

        window.setContentSize(CGSize(width: 1120, height: 740))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        XCTAssertTrue(popup.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(save.isHiddenOrHasHiddenAncestor)
    }

    func testMovingPointerAcrossToolbarShowsThenHidesEachName() throws {
        let (controller, _, directory) = try makeEditor()
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        func move(_ location: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
            window.sendEvent(event)
        }
        for (width, labels) in [(1120, ["备注", "步骤", "标注颜色"]), (620, ["标注和画布工具"])] {
            window.setContentSize(CGSize(width: width, height: 540))
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            content.layoutSubtreeIfNeeded()
            var hint: NSTextField?
            for label in labels {
                let button = try button(in: controller, label: label)
                try move(button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil))
                let title = button.accessibilityHelp() ?? label
                hint = try XCTUnwrap(subviews(content).compactMap { $0 as? NSTextField }
                    .first { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == title }, label)
            }
            try move(CGPoint(x: 2, y: 2))
            XCTAssertTrue(hint?.isHiddenOrHasHiddenAncestor == true)
        }
    }

    func testStylePopoverChangesSelectedMarkerAndUndoRestoresIt() throws {
        let (controller, _, directory) = try makeEditor()
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(subviews(window.contentView).compactMap { $0 as? EditorCanvasView }.first)
        window.setContentSize(CGSize(width: 620, height: 540))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        window.contentView?.layoutSubtreeIfNeeded()
        let popup = try XCTUnwrap(subviews(window.contentView).compactMap { $0 as? NSPopUpButton }.first { $0.pullsDown })
        func choose(_ title: String) throws {
            let item = try XCTUnwrap(popup.menu?.items.first { $0.title == title })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        try choose("荧光笔")
        let layout = ImageLayout(imageWidth: canvas.image.width, imageHeight: canvas.image.height, in: canvas.bounds)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws {
            let location = canvas.convert(layout.point(CGPoint(x: x, y: y)), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
        try mouse(.leftMouseDown, 20, 22)
        try mouse(.leftMouseDragged, 60, 35)
        try mouse(.leftMouseUp, 96, 49)
        XCTAssertEqual(canvas.document.items.count, 1)
        let marker = try XCTUnwrap(canvas.document.items.first)
        XCTAssertEqual(marker.kind, .marker)
        XCTAssertEqual(marker.common.opacity, 0.32, accuracy: 0.001)
        XCTAssertEqual(marker.points?.last?.x ?? 0, 96, accuracy: 0.01)
        try choose("选择")
        XCTAssertNil(canvas.annotationHitTest(CGPoint(x: 21, y: 50)))
        try mouse(.leftMouseDown, 60, 35)
        try mouse(.leftMouseUp, 60, 35)
        try choose("标注样式…")
        let inspector = try XCTUnwrap(controller.stylePopover?.contentViewController)
        let sliders = subviews(inspector.view).compactMap { $0 as? NSSlider }
        func adjust(_ label: String, to value: Double) throws {
            let slider = try XCTUnwrap(sliders.first { $0.accessibilityLabel() == label })
            slider.doubleValue = value
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(slider.action), to: slider.target, from: slider))
        }
        try adjust("饱和度", to: 0)
        let grey = try XCTUnwrap(canvas.document.items.first?.common.color)
        XCTAssertEqual(grey.r, grey.g)
        XCTAssertEqual(grey.g, grey.b)
        try adjust("饱和度", to: 100)
        try adjust("不透明度", to: 65)
        try adjust("线宽", to: 12)
        XCTAssertEqual(canvas.document.items.first?.id, marker.id)
        XCTAssertEqual(canvas.document.items.first?.stroke, 12)
        XCTAssertEqual(canvas.document.items.first?.common.opacity ?? 0, 0.65, accuracy: 0.001)
        controller.stylePopover?.close()
        canvas.undo()
        XCTAssertEqual(canvas.document.items.first?.stroke, 20)
        canvas.redo()
        XCTAssertEqual(canvas.document.items.first?.stroke, 12)
        let output = try canvas.renderedImage()
        let inside = (35 * Int(output.width) + 60) * 4
        XCTAssertLessThan(output.rgba[inside + 2], 140)
        XCTAssertEqual(output.rgba[0], 255)
    }

    func testSpotlightPreservesOverlappingWindowsAndBadgeChoosesReadableInk() throws {
        let image = try solidImage()
        var document = AnnotationDocument(imageW: image.width, imageH: image.height)
        document.items = [Annotation(kind: .highlight, common: .init(color: .black), areas: [
            EtchRect(x: 10, y: 10, w: 45, h: 45), EtchRect(x: 35, y: 15, w: 47, h: 45)
        ], maskOpacity: 0.5)]
        let output = try AnnotationRenderer.rasterize(image: image, document: document)
        XCTAssertLessThan(output.rgba[0], 160)
        XCTAssertEqual(output.rgba[(28 * 120 + 42) * 4], 255)
        XCTAssertEqual(EtchColor.yellow.contrastingLabel.components?.first, 0)
        XCTAssertEqual(EtchColor.black.contrastingLabel.components?.first, 1)
    }

    func testInspectorOffersOnlyPropertiesDrawnByEachTool() {
        for tool in EtchTool.allCases where tool != .select {
            let inspector = AnnotationStyleInspector(kind: tool, style: .init(kind: tool, color: .blue), selected: false) { _, _ in }
            let labels = Set(subviews(inspector.view).compactMap { ($0 as? NSSlider)?.accessibilityLabel() })
            switch tool {
            case .mosaic: XCTAssertEqual(labels, ["像素块"])
            case .highlight: XCTAssertEqual(labels, ["外围遮罩"])
            default:
                let size = tool == .step ? "编号直径" : ([.text, .note].contains(tool) ? "字号" : "线宽")
                XCTAssertEqual(labels, ["色相", "饱和度", "明度", "不透明度", size])
            }
        }
    }

    func testTranslucentArrowHasUniformInkWhereHeadMeetsShaft() throws {
        let image = try solidImage()
        var document = AnnotationDocument(imageW: image.width, imageH: image.height)
        document.items = [Annotation(kind: .arrow, common: .init(color: .init(r: 0, g: 0, b: 0, a: 128), opacity: 0.5),
                                     from: .init(x: 10, y: 30), to: .init(x: 100, y: 30), stroke: 5)]
        let output = try AnnotationRenderer.rasterize(image: image, document: document)
        let shaft = output.rgba[(30 * 120 + 45) * 4]
        let join = output.rgba[(30 * 120 + 92) * 4]
        XCTAssertEqual(Int(shaft), Int(join), accuracy: 1)
        XCTAssertEqual(Int(shaft), 191, accuracy: 2)
    }

    func testFirstStrokeUsesTheConfiguredFirstColor() throws {
        let (controller, _, directory) = try makeEditor(presets: [.green, .purple])
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let canvas = try XCTUnwrap(subviews(controller.window?.contentView).compactMap { $0 as? EditorCanvasView }.first)
        XCTAssertEqual(canvas.color, .green)
        let colors = try XCTUnwrap(subviews(controller.window?.contentView).compactMap { $0 as? NSPopUpButton }
            .first { !$0.pullsDown })
        XCTAssertEqual(colors.itemTitles, [EtchColor.green.hex, EtchColor.purple.hex])
        colors.selectItem(at: 1)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(colors.action), to: colors.target, from: colors))
        XCTAssertEqual(canvas.color, .purple)
    }

    func testZoomedLongImageKeepsTheBackingViewInsideTheViewport() throws {
        let image = try XCTUnwrap(RustStitcher.makeImage(data: Data(repeating: 255, count: 80 * 6000 * 4),
                                                         width: 80, height: 6000))
        let handle = try RustDocument(width: image.width, height: image.height)
        let canvas = EditorCanvasView(image: image, documentHandle: handle, document: try handle.snapshot())
        canvas.setFrameSize(CGSize(width: 520, height: 400))
        for _ in 0..<12 { canvas.zoomIn() }
        canvas.layout()
        let base = try XCTUnwrap(canvas.subviews.compactMap { $0 as? EditorBaseImageView }.first)
        XCTAssertGreaterThan(base.imageRect.height, canvas.bounds.height * 4)
        XCTAssertEqual(base.frame, canvas.bounds)
    }

    func testClosingSettingsWithTheWindowButtonNotifiesItsOwner() throws {
        _ = NSApplication.shared
        var closed = 0
        let controller = SettingsWindowController(settings: Settings(), onSave: { _ in nil }, onClose: { closed += 1 })
        controller.show()
        let close = try XCTUnwrap(controller.window?.standardWindowButton(.closeButton))
        close.performClick(nil)
        XCTAssertEqual(closed, 1)
    }

    func testSaveDoesNotCloseAnEditorWithNewerChanges() throws {
        let (controller, history, directory) = try makeEditor()
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(subviews(window.contentView).compactMap { $0 as? EditorCanvasView }.first)
        let save = try button(in: controller, label: "保存")
        _ = NSApp.sendAction(try XCTUnwrap(save.action), to: save.target, from: save)
        // While the background save owns its snapshot, add a new rectangle
        // before the main actor receives the completion.
        canvas.updateTool(.rect)
        let layout = ImageLayout(imageWidth: canvas.image.width, imageHeight: canvas.image.height, in: canvas.bounds)
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: canvas.convert(layout.point(point), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        canvas.mouseDown(with: try event(.leftMouseDown, at: CGPoint(x: 8, y: 10)))
        canvas.mouseDragged(with: try event(.leftMouseDragged, at: CGPoint(x: 60, y: 48)))
        canvas.mouseUp(with: try event(.leftMouseUp, at: CGPoint(x: 60, y: 48)))
        XCTAssertEqual(canvas.document.items.count, 1)
        waitUntil { history.list().count == 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(save.isEnabled)
        XCTAssertTrue(canvas.isDescendant(of: try XCTUnwrap(window.contentView)))
    }

    func testOCRWaitsForAnExplicitCopyClick() throws {
        var clipboard = "原先剪贴板的内容"
        let (controller, _, directory) = try makeEditor(recognize: { _ in "识别结果" }, copy: { clipboard = $0 })
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        try button(in: controller, label: "识别文字").performClick(nil)
        waitUntil { controller.ocrPanel != nil }
        XCTAssertEqual(clipboard, "原先剪贴板的内容")
        let panel = try XCTUnwrap(controller.ocrPanel)
        let copyButton = try XCTUnwrap(subviews(panel.contentView).compactMap { $0 as? NSButton }
            .first { $0.title == "复制文字" })
        copyButton.performClick(nil)
        XCTAssertEqual(clipboard, "识别结果")
        XCTAssertEqual(copyButton.title, "已复制")
        let editor = try XCTUnwrap(subviews(panel.contentView).compactMap { $0 as? NSTextView }.first)
        XCTAssertTrue(editor.isEditable)
        editor.string = "修正 123。"
        editor.setSelectedRange(NSRange(location: 3, length: 3))
        copyButton.performClick(nil)
        XCTAssertEqual(clipboard, "123")
    }

    func testOCRDuplicateActionAndCancelDoNotProduceAResult() throws {
        let started = expectation(description: "recognition started once")
        started.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        let (controller, history, directory) = try makeEditor(recognize: { _ in
            started.fulfill()
            _ = release.wait(timeout: .now() + 2)
            return "应当被取消"
        }, copy: { _ in XCTFail("canceled text must not reach the clipboard") })
        defer {
            release.signal()
            controller.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let ocr = try button(in: controller, label: "识别文字")
        ocr.performClick(nil)
        wait(for: [started], timeout: 1)
        XCTAssertFalse(ocr.isEnabled)
        let action = try XCTUnwrap(ocr.action)
        _ = NSApp.sendAction(action, to: ocr.target, from: ocr)
        try button(in: controller, label: "取消处理").performClick(nil)
        release.signal()
        waitUntil { ocr.isEnabled }
        XCTAssertNil(controller.ocrPanel)
        XCTAssertTrue(history.list().isEmpty)
    }

    func testBlankOCRShowsAnEmptyResultWithoutOpeningTheResultWindow() throws {
        let (controller, _, directory) = try makeEditor(recognize: { _ in nil })
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let button = try button(in: controller, label: "识别文字")
        button.performClick(nil)
        waitUntil { button.isEnabled }
        XCTAssertNil(controller.ocrPanel)
        XCTAssertTrue(subviews(controller.window?.contentView).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue.contains("未识别到文字") })
    }

    func testDiscardedOutputCleansStagedPNGAndHistoryFiles() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = HistoryStore(directory: root.appendingPathComponent("history"))
        defer { try? files.removeItem(at: root) }
        let source = try solidImage()
        let result = try EditorOutput.prepare(.save(directory: root.path), source: source,
            document: AnnotationDocument(imageW: source.width, imageH: source.height),
            historyDirectory: history.directory, recognizeText: { _ in nil })
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".etch-") }.count, 1)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: history.directory.path).count, 2)
        result.discard()
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path), ["history"])
        XCTAssertTrue(try files.contentsOfDirectory(atPath: history.directory.path).isEmpty)
        XCTAssertTrue(history.list().isEmpty)
    }

    func testPinnedLongImageRendersTiledViewportWithoutCrashing() throws {
        let image = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 180, count: 100 * 4800 * 4),
            width: 100,
            height: 4800
        ))
        let view = PinCanvasView(image: image)
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 480)
        view.layoutSubtreeIfNeeded()
        XCTAssertNotNil(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        for _ in 0..<8 { view.zoomIn() }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        XCTAssertEqual(rep.pixelsWide > 0, true)
    }

    func testNoteDefaultFontSizeAndInlineFontAdjustmentWorkWhileTyping() throws {
        let (controller, _, directory) = try makeEditor()
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(subviews(window.contentView).compactMap { $0 as? EditorCanvasView }.first)
        canvas.updateTool(.note)
        let layout = ImageLayout(imageWidth: canvas.image.width, imageHeight: canvas.image.height, in: canvas.bounds)
        let start = canvas.convert(layout.point(CGPoint(x: 10, y: 20)), to: nil)
        let end = canvas.convert(layout.point(CGPoint(x: 40, y: 20)), to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: start, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: end, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: end, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        canvas.mouseDown(with: down)
        canvas.mouseDragged(with: drag)
        canvas.mouseUp(with: up)

        let editor = try XCTUnwrap(subviews(canvas).compactMap { $0 as? AnnotationTextView }.first)
        XCTAssertEqual(canvas.document.items.first?.fontSize, 19)
        editor.string = "重点标注内容"
        let grow = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "+",
            charactersIgnoringModifiers: "+", isARepeat: false, keyCode: 24
        ))
        editor.keyDown(with: grow)
        let commit = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        editor.keyDown(with: commit)

        let saved = try XCTUnwrap(canvas.document.items.first)
        XCTAssertEqual(saved.text, "重点标注内容")
        XCTAssertEqual(saved.fontSize, 21)
    }

    func testBottomToolbarStaysFullAt960pxAndHighlightsCopy() throws {
        let (controller, _, directory) = try makeEditor()
        defer { controller.close(); try? FileManager.default.removeItem(at: directory) }
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(CGSize(width: 960, height: 600))
        controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
        let popup = try XCTUnwrap(subviews(window.contentView).compactMap { $0 as? NSPopUpButton }.first { $0.pullsDown })
        XCTAssertTrue(popup.isHiddenOrHasHiddenAncestor)
        let copy = try button(in: controller, label: "复制")
        XCTAssertEqual((copy as? EtchActionButton)?.style, .primary)
        XCTAssertEqual(copy.bezelColor, EtchDesign.primaryFill)
        XCTAssertEqual(copy.contentTintColor, .white)
        XCTAssertTrue(copy.image?.isTemplate == true)
        XCTAssertFalse(copy.isHiddenOrHasHiddenAncestor)
    }

    private func makeEditor(
        presets: [EtchColor] = EtchColor.defaults,
        recognize: @escaping @Sendable (EtchImage) throws -> String? = { _ in nil },
        copy: @escaping (String) throws -> Void = { _ in }
    ) throws -> (EditorWindowController, HistoryStore, URL) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = HistoryStore(directory: root.appendingPathComponent("history"))
        let settings = SettingsStore(path: root.appendingPathComponent("settings.json"))
        try settings.save(Settings(downloadDir: root.path, colorPresets: presets, ocrEnabled: true))
        let image = try solidImage()
        let controller = try EditorWindowController(capture: .init(
            document: AnnotationDocument(imageW: image.width, imageH: image.height), image: image
        ), settings: settings, history: history, recognizeText: recognize, copyRecognizedText: copy)
        controller.show()
        return (controller, history, root)
    }

    private func solidImage() throws -> EtchImage {
        try XCTUnwrap(RustStitcher.makeImage(data: Data(repeating: 255, count: 120 * 80 * 4), width: 120, height: 80))
    }

    private func button(in controller: EditorWindowController, label: String) throws -> NSButton {
        try XCTUnwrap(subviews(controller.window?.contentView).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == label })
    }

    private func subviews(_ root: NSView?) -> [NSView] {
        guard let root else { return [] }
        return root.subviews + root.subviews.flatMap(subviews)
    }

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "expected UI state after background output")
    }
}
