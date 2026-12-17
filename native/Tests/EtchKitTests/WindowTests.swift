import AppKit
import EtchText
import os
import XCTest
@testable import EtchKit

@MainActor
final class WindowTests: AppKitTestCase {
    func testEditorImageAndAnnotationSurfacesUseFlippedCoordinates() {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let image = context.makeImage()!

        XCTAssertTrue(EditorBaseImageView(image: image).isFlipped)
        XCTAssertTrue(EditorAnnotationOverlayView().isFlipped)
    }

    func testPinWindowIsVisibleAndFloating() {
        let controller = makePinWindow()
        PinWindowController.retain(controller)

        controller.show()
        defer { controller.close() }

        XCTAssertEqual(controller.window?.level, .floating)
        XCTAssertTrue(controller.window?.isVisible == true)
        XCTAssertTrue(controller.window?.collectionBehavior.contains(.canJoinAllSpaces) == true)
        XCTAssertTrue(controller.window?.isMovableByWindowBackground == true)
        XCTAssertTrue(controller.window?.canBecomeKey == true)
        XCTAssertTrue(controller.window?.firstResponder is NSView)
    }

    func testPinWindowExposesAReachableCloseButton() {
        let controller = makePinWindow()
        controller.show()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        defer { controller.close() }

        let close = allSubviews(of: controller.window?.contentView)
            .compactMap { $0 as? NSButton }
            .first { $0.toolTip == "关闭钉图（Esc）" }

        XCTAssertNotNil(close)
        XCTAssertGreaterThan(close?.frame.width ?? 0, 0)
        XCTAssertGreaterThan(close?.frame.height ?? 0, 0)

        close?.performClick(nil)
        XCTAssertFalse(controller.window?.isVisible == true)
    }

    func testPinViewportInputsRefreshDrawingAndZoomLabel() throws {
        let controller = makePinWindow()
        controller.show()
        defer { controller.close() }
        let canvas = try XCTUnwrap(controller.window?.contentView as? PinCanvasView)
        let layer = try XCTUnwrap(canvas.layer)
        let subviews = allSubviews(of: canvas)
        let zoomIn = try XCTUnwrap(subviews.compactMap { $0 as? NSButton }.first {
            $0.toolTip == "放大（⌘+）"
        })
        let zoomLabel = try XCTUnwrap(subviews.compactMap { $0 as? NSTextField }.first)
        let scroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: -5,
            wheel2: 0,
            wheel3: 0
        ))
        let wheel = try XCTUnwrap(NSEvent(cgEvent: scroll))
        scroll.flags.insert(.maskCommand)
        let commandWheel = try XCTUnwrap(NSEvent(cgEvent: scroll))

        func assertRefresh(_ percent: String, line: UInt = #line, after action: () -> Void) {
            zoomLabel.stringValue = ""
            layer.displayIfNeeded()
            action()
            XCTAssertTrue(layer.needsDisplay(), line: line)
            XCTAssertEqual(zoomLabel.stringValue, percent, line: line)
        }

        assertRefresh("100%") { canvas.scrollWheel(with: wheel) }
        zoomIn.performClick(nil)
        XCTAssertEqual(zoomLabel.stringValue, "125%")
        assertRefresh("125%") { canvas.scrollWheel(with: wheel) }
        assertRefresh("100%") { sendKey(27, to: canvas, modifiers: .command, characters: "-") }
        assertRefresh("100%") { sendKey(27, to: canvas, modifiers: .command, characters: "-") }
        assertRefresh("149%") { canvas.scrollWheel(with: commandWheel) }
        assertRefresh("100%") {
            sendMouse(.leftMouseDown, to: canvas, at: CGPoint(x: 100, y: 90), clickCount: 2)
        }
    }

    func testEscapeClosesKeyPinnedWindow() {
        let controller = makePinWindow()
        controller.show()
        defer { controller.close() }
        guard let window = controller.window else {
            return XCTFail("Pin window was not created")
        }
        let escape = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        )

        XCTAssertEqual(window.performKeyEquivalent(with: escape!), true)
        XCTAssertFalse(window.isVisible)
    }

    func testFloatingWindowDragFollowsThePointer() {
        let drag = FloatingWindowDragState(
            startMouseLocation: CGPoint(x: 100, y: 200),
            startWindowOrigin: CGPoint(x: 50, y: 60)
        )

        XCTAssertEqual(
            drag.windowOrigin(at: CGPoint(x: 145, y: 235)),
            CGPoint(x: 95, y: 95)
        )
    }

    func testPinWindowMovesWhenItsImageBackgroundIsDragged() {
        let controller = makePinWindow()
        controller.show()
        defer { controller.close() }
        guard let window = controller.window,
              let canvas = window.contentView as? PinCanvasView
        else {
            return XCTFail("Pin canvas was not created")
        }
        let original = window.frame.origin

        canvas.beginWindowDrag(at: CGPoint(x: 400, y: 500))
        canvas.updateWindowDrag(to: CGPoint(x: 446, y: 535))

        XCTAssertEqual(window.frame.origin.x, original.x + 46, accuracy: 0.001)
        XCTAssertEqual(window.frame.origin.y, original.y + 35, accuracy: 0.001)
        canvas.endWindowDrag()
    }

    func testCaptureOverlayAcceptsInputBeforeSnapshotArrives() throws {
        _ = NSApplication.shared
        let window = TestOverlayWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let overlay = try NativeOverlay(
            window: window,
            image: nil,
            scrollIntent: false
        ) { _, _ in }
        defer { overlay.dismiss() }

        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        let overlayView = window.contentView?.subviews.first
        XCTAssertEqual(overlayView?.acceptsFirstResponder, true)
        XCTAssertTrue(window.firstResponder === overlayView)

        let pixels = Data(repeating: 255, count: 4 * 4 * 4)
        let image = RustStitcher.makeImage(data: pixels, width: 4, height: 4)!
        XCTAssertNoThrow(try overlay.updateImage(image))
    }

    func testPrewarmingDoesNotOrderInOrRequestCapture() {
        let coordinator = CaptureCoordinator(ensurePermission: {
            XCTFail("Prewarming must not request permission")
            return false
        }, displayUnderMouse: { nil }) { _, _ in
            XCTFail("Prewarming must not capture")
            throw CocoaError(.userCancelled)
        }
        let window = coordinator.prepareOverlayWindow()
        let prepared = window.contentView?.subviews.first
        XCTAssertNotNil(prepared)
        XCTAssertTrue(window === coordinator.prepareOverlayWindow())
        XCTAssertTrue(prepared === window.contentView?.subviews.first)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(coordinator.isActive)
    }

    func testPrewarmedOverlayCanSwitchToScrollAndDiscardItsSession() throws {
        let frame = CGRect(x: 0, y: 0, width: 540, height: 390)
        let coordinator = CaptureCoordinator(ensurePermission: { true }, displayUnderMouse: {
            .init(appKitFrame: frame, quartzFrame: frame)
        }) { _, _ in
            XCTFail("Immediate cancellation must skip the scheduled snapshot")
            throw CocoaError(.userCancelled)
        }
        let window = coordinator.prepareOverlayWindow()
        let prepared = try XCTUnwrap(window.contentView?.subviews.first)
        coordinator.begin(.scroll)
        XCTAssertTrue(window.firstResponder === prepared)
        XCTAssertTrue(allSubviews(of: prepared).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue.contains("框选滚动内容") })
        coordinator.cancelScrollCapture()
        XCTAssertFalse(window.isVisible)
        XCTAssertNil(prepared.superview)
        let next = try XCTUnwrap(coordinator.prepareOverlayWindow().contentView?.subviews.first)
        XCTAssertFalse(prepared === next)
        XCTAssertTrue(allSubviews(of: next).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue.contains("拖动框选区域") })
    }

    func testOverlayDragKeepsFrozenBackgroundAndUpdatesBadge() throws {
        let (overlay, view) = try makeOverlay { _, _ in }
        defer { overlay.dismiss() }
        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 30, y: 60))
        sendMouse(.leftMouseDragged, to: view, at: CGPoint(x: 150, y: 160))
        let badge = try XCTUnwrap(allSubviews(of: view).first { $0.className == "EtchSizeBadge" })
        XCTAssertEqual(badge.value(forKey: "dimensions") as? String, "120 × 100 点")
        var bytes = Data(repeating: 255, count: 840 * 640 * 4)
        bytes[0] = 18
        bytes[1] = 142
        bytes[2] = 210
        try overlay.updateImage(XCTUnwrap(EtchImage(rgba: bytes, width: 840, height: 640)))
        view.displayIfNeeded()
        CATransaction.flush()
        let background = try XCTUnwrap(view.layer?.contents as AnyObject?)
        XCTAssertEqual(view.window?.colorSpace, .sRGB)
        XCTAssertEqual(CFGetTypeID(background), CGImage.typeID)
        if CFGetTypeID(background) == CGImage.typeID {
            let displayed = background as! CGImage
            XCTAssertEqual(displayed.colorSpace?.name, CGColorSpace.sRGB)
            XCTAssertEqual(NativeImage.pixelData(from: displayed), bytes)
        }
        XCTAssertEqual(badge.value(forKey: "dimensions") as? String, "240 × 200 px")
        sendMouse(.leftMouseDragged, to: view, at: CGPoint(x: 170, y: 180))
        XCTAssertFalse(view.layer?.needsDisplay() ?? true)
        CATransaction.flush()
        XCTAssertTrue(view.layer?.contents as AnyObject? === background)
        XCTAssertEqual(badge.value(forKey: "dimensions") as? String, "280 × 240 px")
        let shades = try XCTUnwrap(badge.superview).subviews.prefix(4)
        let covered = shades.reduce(CGFloat.zero) { $0 + $1.frame.width * $1.frame.height }
        XCTAssertEqual(covered, 420 * 320 - 140 * 120)
        XCTAssertTrue(view.hitTest(view.convert(CGPoint(x: 32, y: 61), to: view.superview)) === view)
    }

    func testCaptureSelectionRemainsAdjustableAndConfirmsOnce() throws {
        let confirmed = expectation(description: "selection confirmed")
        confirmed.assertForOverFulfill = true
        let (overlay, view) = try makeOverlay { action, rect in
            XCTAssertEqual(action, .confirm)
            XCTAssertEqual(rect.cgRect, CGRect(x: 71, y: 65, width: 120, height: 90))
            confirmed.fulfill()
        }
        defer { overlay.dismiss() }

        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 50, y: 55))
        sendMouse(.leftMouseDragged, to: view, at: CGPoint(x: 150, y: 140))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 170, y: 145))
        sendKey(124, to: view)
        sendKey(126, to: view, modifiers: .shift)

        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 105, y: 95))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 125, y: 115))
        sendKey(36, to: view)
        sendKey(36, to: view)
        wait(for: [confirmed], timeout: 1)
    }

    func testSmallScrollSelectionConfirmsWithAnInteriorClick() throws {
        let confirmed = expectation(description: "small selection confirmed")
        let (overlay, view) = try makeOverlay(scrollIntent: true) { action, rect in
            XCTAssertEqual(action, .scroll)
            XCTAssertEqual(rect.cgRect, CGRect(x: 70, y: 70, width: 8, height: 8))
            confirmed.fulfill()
        }
        defer { overlay.dismiss() }

        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 70, y: 70))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 78, y: 78))
        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 74, y: 74))
        sendMouse(.leftMouseDragged, to: view, at: CGPoint(x: 75, y: 74))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 75, y: 74))
        wait(for: [confirmed], timeout: 1)
    }

    func testCaptureHintPassesPointerEventsAndButtonConfirms() throws {
        let confirmed = expectation(description: "button confirmed selection")
        let (overlay, view) = try makeOverlay { action, rect in
            XCTAssertEqual(action, .confirm)
            XCTAssertEqual(rect.cgRect, CGRect(x: 210, y: 34, width: 80, height: 116))
            confirmed.fulfill()
        }
        defer { overlay.dismiss() }

        view.layoutSubtreeIfNeeded()
        let start = CGPoint(x: 210, y: 34)
        let hit = view.hitTest(view.convert(start, to: view.superview))
        XCTAssertTrue(hit === view)
        sendMouse(.leftMouseDown, to: view, at: start)
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 290, y: 150))
        let confirm = try XCTUnwrap(allSubviews(of: view).compactMap { $0 as? NSButton }
            .first { $0.title == "完成截图" })
        XCTAssertFalse(confirm.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(confirm.frame.width, 0)
        confirm.performClick(nil)
        wait(for: [confirmed], timeout: 1)
    }

    func testEscapeStillCancelsAfterASelectionIsConfirmed() throws {
        let confirmed = expectation(description: "selection confirmed while snapshot is pending")
        let canceled = expectation(description: "selection canceled")
        let (overlay, view) = try makeOverlay { action, _ in
            switch action {
            case .confirm: confirmed.fulfill()
            case .cancel: canceled.fulfill()
            case .scroll: XCTFail("unexpected scroll action")
            }
        }
        defer { overlay.dismiss() }
        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 40, y: 60))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 160, y: 140))
        sendKey(36, to: view)
        sendKey(53, to: view)
        wait(for: [confirmed, canceled], timeout: 1, enforceOrder: true)
    }

    func testCaptureSelectionResizeHandlesUsePointerDelta() throws {
        let handles: [(CGPoint, CGRect)] = [
            (CGPoint(x: 52, y: 57), CGRect(x: 60, y: 65, width: 110, height: 80)),
            (CGPoint(x: 110, y: 57), CGRect(x: 50, y: 65, width: 120, height: 80)),
            (CGPoint(x: 168, y: 57), CGRect(x: 50, y: 65, width: 130, height: 80)),
            (CGPoint(x: 168, y: 100), CGRect(x: 50, y: 55, width: 130, height: 90)),
            (CGPoint(x: 168, y: 143), CGRect(x: 50, y: 55, width: 130, height: 100)),
            (CGPoint(x: 110, y: 143), CGRect(x: 50, y: 55, width: 120, height: 100)),
            (CGPoint(x: 52, y: 143), CGRect(x: 60, y: 55, width: 110, height: 100)),
            (CGPoint(x: 52, y: 100), CGRect(x: 60, y: 55, width: 110, height: 90)),
        ]
        for (handle, expected) in handles {
            let confirmed = expectation(description: "resized selection at \(handle)")
            let (overlay, view) = try makeOverlay { action, rect in
                XCTAssertEqual(action, .confirm)
                XCTAssertEqual(rect.cgRect, expected)
                confirmed.fulfill()
            }
            defer { overlay.dismiss() }

            sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 50, y: 55))
            sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 170, y: 145))
            sendMouse(.leftMouseDown, to: view, at: handle)
            sendMouse(.leftMouseUp, to: view, at: CGPoint(x: handle.x + 10, y: handle.y + 10))
            sendKey(36, to: view)
            wait(for: [confirmed], timeout: 1)
        }
    }

    func testCancelAndReopenIgnoresAnOldSnapshotSuccess() throws {
        try exerciseCaptureRestart(firstSnapshotFails: false)
    }

    func testCancelAndReopenIgnoresAnOldSnapshotFailure() throws {
        try exerciseCaptureRestart(firstSnapshotFails: true)
    }

    func testDeniedCapturePermissionLeavesTheAppReadyToTryAgain() {
        let coordinator = CaptureCoordinator(ensurePermission: { false }, displayUnderMouse: { nil }) { _, _ in
            XCTFail("permission denial must prevent taking the snapshot")
            throw CocoaError(.userCancelled)
        }
        var errors: [String] = []
        coordinator.onError = { errors.append($0.localizedDescription) }
        coordinator.begin(.normal)
        coordinator.begin(.scroll)
        XCTAssertEqual(errors.count, 2)
        XCTAssertTrue(errors.allSatisfy { $0.contains("屏幕录制权限") })
        XCTAssertFalse(coordinator.isActive)
        XCTAssertNil(coordinator.overlayWindow)
    }

    func testOrdinarySelectionCanStartLongCaptureFromTheToolbar() throws {
        let started = expectation(description: "ordinary selection switched to long capture")
        let (overlay, view) = try makeOverlay { action, rect in
            XCTAssertEqual(action, .scroll)
            XCTAssertEqual(rect.cgRect, CGRect(x: 40, y: 60, width: 120, height: 80))
            started.fulfill()
        }
        defer { overlay.dismiss() }
        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 40, y: 60))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 160, y: 140))
        let scroll = try XCTUnwrap(allSubviews(of: view).compactMap { $0 as? NSButton }.first { $0.title == "长截图" })
        scroll.performClick(nil)
        XCTAssertEqual(scroll.title, "扩展选区")
        let start = try XCTUnwrap(allSubviews(of: view).compactMap { $0 as? NSButton }.first { $0.title == "开始长截图" })
        start.performClick(nil)
        wait(for: [started], timeout: 1)
    }

    func testLongCaptureExpansionRequiresAnExplicitClick() throws {
        let started = expectation(description: "expanded bounds confirmed")
        let (overlay, view) = try makeOverlay(scrollIntent: true) { action, rect in
            XCTAssertEqual(action, .scroll)
            XCTAssertEqual(rect.cgRect, CGRect(x: 40, y: 60, width: 120, height: 260))
            started.fulfill()
        }
        defer { overlay.dismiss() }
        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 40, y: 60))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 160, y: 140))
        let expand = try XCTUnwrap(allSubviews(of: view).compactMap { $0 as? NSButton }
            .first { $0.title == "扩展选区" })
        expand.performClick(nil)
        XCTAssertTrue(expand.isHiddenOrHasHiddenAncestor)
        sendKey(36, to: view)
        wait(for: [started], timeout: 1)
    }

    func testSaveButtonCommitsChineseTextStillBeingEdited() throws {
        try exerciseEditorSave(useKeyboard: false, startWithInvalidDraft: false)
    }

    func testInvalidDraftStaysEditableAndCanBeSavedWithTheKeyboard() throws {
        try exerciseEditorSave(useKeyboard: true, startWithInvalidDraft: true)
    }

    func testNoteClickedAtRightEdgePointsToClickAndKeepsTextInsideImage() throws {
        let (window, canvas) = try makeStepCanvas()
        defer { window.close() }
        canvas.updateTool(.note)
        let layout = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds)
        let point = layout.point(CGPoint(x: 491, y: 22))
        sendMouse(.leftMouseDown, to: canvas, at: point)
        sendMouse(.leftMouseUp, to: canvas, at: point)
        let text = try XCTUnwrap(canvas.subviews.compactMap { $0 as? AnnotationTextView }.first)
        text.string = "核对右上角"
        sendKey(36, to: text, modifiers: .command)
        let note = try XCTUnwrap(canvas.document.items.first)
        XCTAssertEqual(note.arrowTip, EtchPoint(x: 491, y: 22))
        let box = try XCTUnwrap(note.rect?.cgRect)
        XCTAssertLessThan(box.maxX, 491)
        XCTAssertTrue(box.contains(try XCTUnwrap(note.textAnchor?.cgPoint)))
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 500, height: 300).contains(box))
        XCTAssertEqual(note.text, "核对右上角")
    }

    func testStandaloneArrowPinsHeadAtMouseDownInBothDirections() throws {
        let (window, canvas) = try makeStepCanvas()
        defer { window.close() }
        let layout = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds)
        canvas.updateTool(.arrow)
        for (tip, tail) in [(CGPoint(x: 50, y: 40), CGPoint(x: 210, y: 70)),
                            (CGPoint(x: 410, y: 220), CGPoint(x: 170, y: 170))] {
            sendMouse(.leftMouseDown, to: canvas, at: layout.point(tip))
            sendMouse(.leftMouseDragged, to: canvas, at: layout.point(tail))
            sendMouse(.leftMouseUp, to: canvas, at: layout.point(tail))
            let item = try XCTUnwrap(canvas.document.items.last)
            XCTAssertEqual(item.to, EtchPoint(tip))
            XCTAssertEqual(item.from, EtchPoint(tail))
            XCTAssertEqual(canvas.tool, .arrow)
        }
    }

    func testCalloutsKeepDrawingUntilSelectCommitsTheLastCaption() throws {
        for kind in [EtchTool.note, .step] {
            let (window, canvas) = try makeStepCanvas()
            defer { window.close() }
            let layout = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds)
            canvas.updateTool(kind)
            for (index, pair) in [(CGPoint(x: 56, y: 65), CGPoint(x: 240, y: 105)),
                                  (CGPoint(x: 460, y: 200), CGPoint(x: 100, y: 170)),
                                  (CGPoint(x: 300, y: 100), CGPoint(x: 479, y: 100))].enumerated() {
                sendMouse(.leftMouseDown, to: canvas, at: layout.point(pair.0))
                sendMouse(.leftMouseDragged, to: canvas, at: layout.point(pair.1))
                sendMouse(.leftMouseUp, to: canvas, at: layout.point(pair.1))
                let item = try XCTUnwrap(canvas.document.items.last)
                XCTAssertEqual(canvas.tool, kind)
                let tip = kind == .step ? item.lineEnd : item.arrowTip
                XCTAssertEqual(try XCTUnwrap(tip).x, pair.0.x, accuracy: 0.001)
                XCTAssertEqual(try XCTUnwrap(tip).y, pair.0.y, accuracy: 0.001)
                let end = try XCTUnwrap(kind == .step ? item.circleCenter : item.lineEnd)
                XCTAssertEqual(end.x, pair.1.x, accuracy: 0.001)
                XCTAssertEqual(end.y, pair.1.y, accuracy: 0.001)
                if kind == .step { XCTAssertEqual(item.order, UInt32(index + 1)) }
                else {
                    let box = try XCTUnwrap(item.rect?.cgRect)
                    XCTAssertTrue(box.insetBy(dx: -1, dy: -1).contains(pair.1))
                    XCTAssertFalse(box.insetBy(dx: 0.01, dy: 0.01).contains(pair.0))
                }
                let field = try XCTUnwrap(canvas.subviews.compactMap { $0 as? AnnotationTextView }.first)
                XCTAssertTrue(window.firstResponder === field)
                field.insertText("操作说明", replacementRange: NSRange(location: 0, length: 0))
                if index == 0 { sendKey(36, to: field, modifiers: .command) }
                XCTAssertEqual(canvas.document.items.count, index + 1)
            }
            canvas.updateTool(.select)
            let blank = layout.point(CGPoint(x: 24, y: 270))
            sendMouse(.leftMouseDown, to: canvas, at: blank)
            sendMouse(.leftMouseDragged, to: canvas, at: layout.point(CGPoint(x: 100, y: 270)))
            sendMouse(.leftMouseUp, to: canvas, at: layout.point(CGPoint(x: 100, y: 270)))
            XCTAssertEqual(canvas.tool, .select)
            XCTAssertEqual(canvas.document.items.compactMap(\.text), Array(repeating: "操作说明", count: 3))
        }
    }

    func testInlineNoteTextStaysInsideTheDrawnBoxAfterResize() throws {
        let (window, canvas) = try makeStepCanvas()
        defer { window.close() }
        canvas.updateTool(.note)
        func layout() -> ImageLayout { ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds) }
        sendMouse(.leftMouseDown, to: canvas, at: layout().point(CGPoint(x: 90, y: 50)))
        sendMouse(.leftMouseDragged, to: canvas, at: layout().point(CGPoint(x: 250, y: 110)))
        sendMouse(.leftMouseUp, to: canvas, at: layout().point(CGPoint(x: 250, y: 110)))
        let field = try XCTUnwrap(window.firstResponder as? AnnotationTextView)
        let note = try XCTUnwrap(canvas.document.items.last)
        let rect = try XCTUnwrap(note.rect?.cgRect)
        let anchor = try XCTUnwrap(note.textAnchor?.cgPoint)
        field.insertText("检查中文输入", replacementRange: NSRange(location: 0, length: 0))
        for width in [CGFloat(560), 410] {
            window.setContentSize(CGSize(width: width, height: 310))
            canvas.layoutSubtreeIfNeeded()
            XCTAssertTrue(layout().rect(rect).insetBy(dx: -0.01, dy: -0.01).contains(field.frame))
            XCTAssertEqual(field.frame.origin.x, layout().point(anchor).x, accuracy: 0.01)
            XCTAssertEqual(field.frame.origin.y, layout().point(anchor).y, accuracy: 0.01)
            XCTAssertFalse(field.drawsBackground)
            XCTAssertEqual(field.layer?.borderWidth ?? 0, 0)
        }
        sendKey(36, to: field, modifiers: .command)
        XCTAssertEqual(canvas.document.items.last?.text, "检查中文输入")
    }

    func testSelectModeBadgeClickBeatsCrossingArrowAndCanBeUndone() throws {
        let (window, canvas) = try makeStepCanvas()
        defer { window.close() }
        let layout = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds)
        for (start, end) in [(CGPoint(x: 45, y: 100), CGPoint(x: 150, y: 100)),
                             (CGPoint(x: 120, y: 100), CGPoint(x: 320, y: 100))] {
            canvas.updateTool(.step)
            sendMouse(.leftMouseDown, to: canvas, at: layout.point(start))
            sendMouse(.leftMouseDragged, to: canvas, at: layout.point(end))
            sendMouse(.leftMouseUp, to: canvas, at: layout.point(end))
            let field = try XCTUnwrap(window.firstResponder as? AnnotationTextView)
            XCTAssertFalse(field.drawsBackground)
            XCTAssertEqual(field.layer?.borderWidth ?? 0, 0)
            field.insertText("步骤说明", replacementRange: NSRange(location: 0, length: 0))
            // Leave the second editor focused and click the first badge through the crossing arrow.
            if canvas.document.items.count == 1 { sendKey(36, to: field, modifiers: .command) }
        }
        canvas.updateTool(.select)
        let center = layout.point(CGPoint(x: 150, y: 100))
        XCTAssertEqual(canvas.tool, .select)
        XCTAssertTrue(canvas.hitTest(canvas.convert(center, to: canvas.superview)) === canvas)
        sendMouse(.leftMouseDown, to: canvas, at: center)
        sendMouse(.leftMouseUp, to: canvas, at: center)
        XCTAssertEqual(canvas.document.items.compactMap(\.order), [2, 1])
        XCTAssertEqual(canvas.document.items.last?.text, "步骤说明")
        canvas.undo()
        XCTAssertEqual(canvas.document.items.compactMap(\.order), [1, 2])
        canvas.redo()
        XCTAssertEqual(canvas.document.items.compactMap(\.order), [2, 1])
    }

    func testStepToolCyclesCircleLineAndTextEvenDuringRapidClicks() throws {
        let (window, canvas) = try makeStepCanvas()
        defer { window.close() }
        canvas.updateTool(.step)
        let layout = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds)
        let first = CGPoint(x: 50, y: 85)
        for (index, point) in [first, CGPoint(x: 230, y: 85), CGPoint(x: 380, y: 85)].enumerated() {
            let location = layout.point(point)
            let target = layout.point(CGPoint(x: point.x + 54, y: point.y))
            sendMouse(.leftMouseDown, to: canvas, at: target)
            sendMouse(.leftMouseDragged, to: canvas, at: location)
            sendMouse(.leftMouseUp, to: canvas, at: location)
            let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? AnnotationTextView }.first)
            if index == 0 { editor.string = "第一步" }
            sendKey(36, to: editor, modifiers: .command)
        }
        XCTAssertEqual(canvas.document.items.compactMap(\.order), [1, 2, 3])
        XCTAssertNil(canvas.annotationHitTest(CGPoint(x: 89, y: 111)))

        let targets = [first, CGPoint(x: 89, y: 85), try XCTUnwrap(canvas.document.items.first?.textAnchor?.cgPoint)]
        for (index, target) in targets.enumerated() {
            let location = layout.point(target)
            sendMouse(.leftMouseDown, to: canvas, at: location, clickCount: index + 1)
            sendMouse(.leftMouseUp, to: canvas, at: location, clickCount: index + 1)
            XCTAssertEqual(canvas.tool, .step)
            XCTAssertEqual(canvas.document.items.count, 3)
            XCTAssertEqual(canvas.document.items.first?.order, [2, 3, 1][index])
            XCTAssertEqual(Set(canvas.document.items.compactMap(\.order)), [1, 2, 3])
        }

        canvas.undo()
        XCTAssertEqual(canvas.document.items.first?.order, 3)
        canvas.redo()
        XCTAssertEqual(canvas.document.items.first?.order, 1)
    }

    func testDraggingAStepPreservesItsNumber() throws {
        let (window, canvas) = try makeStepCanvas()
        defer { window.close() }
        canvas.updateTool(.step)
        let layout = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds)
        let first = layout.point(CGPoint(x: 50, y: 90))
        let second = layout.point(CGPoint(x: 230, y: 90))
        for point in [first, second] {
            canvas.updateTool(.step)
            sendMouse(.leftMouseDown, to: canvas, at: CGPoint(x: point.x - 30, y: point.y))
            sendMouse(.leftMouseDragged, to: canvas, at: point)
            sendMouse(.leftMouseUp, to: canvas, at: point)
            let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? AnnotationTextView }.first)
            sendKey(36, to: editor, modifiers: .command)
        }

        canvas.updateTool(.select)
        let destination = layout.point(CGPoint(x: 270, y: 110))
        sendMouse(.leftMouseDown, to: canvas, at: second)
        sendMouse(.leftMouseDragged, to: canvas, at: destination)
        sendMouse(.leftMouseUp, to: canvas, at: destination)
        XCTAssertEqual(canvas.document.items.compactMap(\.order), [1, 2])
        XCTAssertEqual(canvas.document.items.last?.circleCenter, EtchPoint(x: 270, y: 110))
        canvas.undo()
        XCTAssertEqual(canvas.document.items.last?.circleCenter, EtchPoint(x: 230, y: 90))

        canvas.updateTool(.step)
        sendMouse(.leftMouseDown, to: canvas, at: second)
        sendMouse(.leftMouseDragged, to: canvas, at: destination)
        sendMouse(.leftMouseUp, to: canvas, at: second)
        XCTAssertEqual(canvas.document.items.compactMap(\.order), [1, 2])
        XCTAssertEqual(canvas.document.items.last?.circleCenter, EtchPoint(x: 230, y: 90))
    }

    func testPasteboardPayloadEncodesPNGAndTIFF() throws {
        var pixels = Data()
        for _ in 0..<(8 * 6) {
            pixels.append(contentsOf: [40, 80, 120, 255] as [UInt8])
        }
        let image = RustStitcher.makeImage(
            data: pixels,
            width: 8,
            height: 6
        )!
        let payload = try NativeImage.makePasteboardPayload(image)
        XCTAssertFalse(payload.png.isEmpty)
        XCTAssertFalse(payload.tiff.isEmpty)
    }

    func testDisplayImageDownscalesOnlyLargeImages() {
        let pixels = Data(repeating: 255, count: 3200 * 1800 * 4)
        let source = RustStitcher.makeImage(
            data: pixels,
            width: 3200,
            height: 1800
        )!
        let display = NativeImage.displayImage(source.cgImage)
        XCTAssertEqual(max(display.width, display.height), 2048)

        let small = NativeImage.displayImage(
            source.cgImage,
            maxDimension: 4_096
        )
        XCTAssertEqual(small.width, source.cgImage.width)
        XCTAssertEqual(small.height, source.cgImage.height)
    }

    func testScrollHUDRemainsShareableAndShowsCaptureRegionBorder() throws {
        _ = NSApplication.shared
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let hud = ScrollHUDController()
        let selection = CGRect(x: 120, y: 120, width: 320, height: 240)
        hud.show(targetPID: nil, selectionRect: selection)
        defer { hud.hide() }

        let created = NSApplication.shared.windows.filter { !existing.contains(ObjectIdentifier($0)) }
        let panel = try XCTUnwrap(created.compactMap { $0 as? NSPanel }.first)
        XCTAssertTrue(panel.isVisible)
        XCTAssertNotEqual(panel.sharingType, .none, "Scroll HUD must remain visible in remote desktop and screen sharing sessions")
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.isReleasedWhenClosed)

        let border = try XCTUnwrap(
            created.first { $0 !== panel && $0.ignoresMouseEvents },
            "Scroll capture must display a click-through border around the active capture region"
        )
        XCTAssertTrue(border.isVisible)
        XCTAssertNotEqual(border.sharingType, .none)
        let expectedRect = NativeImage.appKitRect(fromQuartz: selection)
        XCTAssertTrue(border.frame.contains(expectedRect))

        hud.updateProgress(accepted: 46, fallback: 9)
        let visibleText = allSubviews(of: panel.contentView).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(visibleText.contains("滚动长截图"))
        XCTAssertFalse(visibleText.contains { $0.contains("帧") || $0.contains("px") || $0.contains("兼容") })
        hud.updateNotice("失去重叠", warning: true)
        hud.setAutoScrolling(true)
        hud.updateNotice("自动滚动已恢复", warning: false)
        XCTAssertTrue(allSubviews(of: panel.contentView).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue == "自动滚动已恢复" })
        hud.updateNotice("失去重叠", warning: true)
        hud.markFinishing()
        hud.updateNotice("已过期的进度", warning: false)
        XCTAssertFalse(allSubviews(of: panel.contentView).compactMap { $0 as? NSTextField }
            .contains { $0.stringValue == "失去重叠" || $0.stringValue == "已过期的进度" })
        let finishingLabels = allSubviews(of: panel.contentView)
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertTrue(finishingLabels.contains { $0.contains("正在整理长截图") })
        let buttons = allSubviews(of: panel.contentView).compactMap { $0 as? NSButton }
        XCTAssertFalse(buttons.isEmpty)
        XCTAssertTrue(buttons.allSatisfy { !$0.isEnabled })

        hud.hide()
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(border.isVisible)
    }

    func testScrollSessionFinishesCleanlyWhenUserStopsScreenCaptureStream() throws {
        let initial = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 180, count: 64 * 64 * 4),
            width: 64,
            height: 64
        ))
        let finishing = expectation(description: "scroll session signaled finishing")
        let completed = expectation(description: "scroll session completed after user stopped stream")
        let session = try ScrollCaptureSession(
            initial: initial,
            globalRect: CGRect(x: 100, y: 100, width: 64, height: 64),
            previousPID: nil,
            targetWindowID: nil,
            progress: { _, _ in },
            activity: {},
            preview: { _, _ in },
            autoScrollChanged: { _ in },
            notice: { _, _ in },
            ready: {},
            finishing: { finishing.fulfill() },
            completion: { result in
                switch result {
                case .success(let output):
                    XCTAssertEqual(output.image.width, 64)
                    XCTAssertEqual(output.image.height, 64)
                    completed.fulfill()
                case .failure(let error):
                    XCTFail("Expected clean completion on user-stopped stream, got \(error)")
                }
            }
        )

        session.handleStreamStopped(errorCode: ScrollCaptureSession.userStoppedStreamErrorCode, message: "User stopped")
        wait(for: [finishing, completed], timeout: 2, enforceOrder: true)
    }

    func testSystemStopDrainsCapturedSamplesWithoutAnotherScreenRead() throws {
        func frame(_ start: Int) throws -> EtchImage {
            var data = Data()
            for row in start..<(start + 128) {
                for _ in 0..<64 { data.append(contentsOf: [UInt8(row), 20, 40, 255]) }
            }
            return try XCTUnwrap(RustStitcher.makeImage(data: data, width: 64, height: 128))
        }
        let done = expectation(description: "sealed captured samples")
        let session = try ScrollCaptureSession(
            initial: frame(0), globalRect: CGRect(x: 0, y: 0, width: 64, height: 128),
            previousPID: nil, targetWindowID: nil, progress: { _, _ in }, activity: {},
            preview: { _, _ in }, autoScrollChanged: { _ in }, notice: { _, _ in }, ready: {},
            completion: { result in
                defer { done.fulfill() }
                guard case .success(let output) = result else { return XCTFail("Expected a valid image") }
                XCTAssertEqual(output.image.height, 178)
                XCTAssertEqual(output.image.rgba.suffix(4).first, 177)
                XCTAssertNil(output.warning)
            }
        )
        session.queueFrame(try frame(50), fromFallback: false)
        session.handleStreamStopped(errorCode: ScrollCaptureSession.userStoppedStreamErrorCode, message: nil)
        session.finishFromUser(captureFinal: false)
        wait(for: [done], timeout: 2)
    }

    func testScrollSessionFallsBackSilentlyWhenStreamStopsUnexpectedly() throws {
        let initial = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 180, count: 64 * 64 * 4),
            width: 64,
            height: 64
        ))
        var notices: [(String, Bool)] = []
        var completed = false
        let session = try ScrollCaptureSession(
            initial: initial,
            globalRect: CGRect(x: 100, y: 100, width: 64, height: 64),
            previousPID: nil,
            targetWindowID: nil,
            progress: { _, _ in },
            activity: {},
            preview: { _, _ in },
            autoScrollChanged: { _ in },
            notice: { message, warning in notices.append((message, warning)) },
            ready: {},
            completion: { _ in completed = true }
        )
        defer { session.cancel() }

        session.handleStreamStopped(errorCode: -3805, message: "Display disconnected")
        XCTAssertFalse(completed)
        XCTAssertTrue(notices.isEmpty)
    }

    func testStatusMenuExposesActiveScrollControlsDuringScrollCapture() {
        _ = NSApplication.shared
        let menus = AppMenus()
        let menu = NSMenu()

        menus.render(menu, state: .scrolling(automatic: false))
        let activeTitles = menu.items.map(\.title)
        XCTAssertTrue(activeTitles.contains("正在滚动长截图"))
        XCTAssertTrue(menu.item(withTitle: "正在滚动长截图")?.image?.isTemplate == true)
        XCTAssertTrue(activeTitles.contains("完成长截图"))
        XCTAssertTrue(activeTitles.contains("开启自动滚动"))
        XCTAssertTrue(activeTitles.contains("取消长截图"))

        menus.render(menu, state: .finishing)
        XCTAssertTrue(menu.items.contains { $0.title == "正在整理长截图…" })
        XCTAssertFalse(menu.items.contains { $0.title == "取消长截图" || $0.title == "停止自动滚动" })

        menus.render(menu, state: .idle)
        let idleTitles = menu.items.map(\.title)
        XCTAssertTrue(idleTitles.contains("滚动长截图"))
        XCTAssertFalse(idleTitles.contains("完成长截图"))
    }

    func testScrollOverlayShowsStartingFeedbackWhenScrollConfirmed() throws {
        let started = expectation(description: "scroll capture requested")
        let canceled = expectation(description: "scroll capture startup canceled with Esc")
        let (overlay, view) = try makeOverlay(scrollIntent: true) { action, _ in
            switch action {
            case .scroll: started.fulfill()
            case .cancel: canceled.fulfill()
            case .confirm: XCTFail("unexpected normal confirm")
            }
        }
        defer { overlay.dismiss() }

        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 40, y: 60))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 200, y: 200))
        let startButton = try XCTUnwrap(
            allSubviews(of: view).compactMap { $0 as? NSButton }.first { $0.title == "开始长截图" }
        )
        startButton.performClick(nil)

        XCTAssertTrue(
            startButton.title.contains("正在启动"),
            "Confirm button should show starting state while ScreenCaptureKit initializes"
        )
        XCTAssertFalse(startButton.isEnabled)
        let visibleHints = allSubviews(of: view)
            .compactMap { $0 as? NSTextField }
            .filter { !$0.isHiddenOrHasHiddenAncestor }
            .map(\.stringValue)
        XCTAssertTrue(
            visibleHints.contains { $0.contains("正在启动长截图") },
            "Overlay should display visible startup feedback after clicking start"
        )

        sendKey(53, to: view)
        wait(for: [started, canceled], timeout: 1, enforceOrder: true)
    }

    func testDragTextCopyAndEscapeDoNotExportOrCloseEditor() throws {
        let (window, canvas) = try makeStepCanvas()
        defer { window.close() }
        let line = RecognizedLine(text: "中文123!", bounds: CGRect(x: 40, y: 30, width: 120, height: 20),
                                  stops: [40, 60, 80, 100, 120, 140, 160])
        canvas.imageText.install([line])
        let layout = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds)
        let start = layout.point(CGPoint(x: 80, y: 40))
        let end = layout.point(CGPoint(x: 140, y: 40))
        var texts = [String]()
        var copies = 0
        var closes = 0
        canvas.onCopyText = { texts.append($0) }
        canvas.onCopy = { copies += 1 }
        canvas.onDiscard = { closes += 1 }
        sendMouse(.leftMouseDown, to: canvas, at: start)
        sendMouse(.leftMouseDragged, to: canvas, at: end)
        sendMouse(.leftMouseUp, to: canvas, at: end)
        XCTAssertTrue(texts.isEmpty)
        sendKey(8, to: canvas, modifiers: .command, characters: "c")
        XCTAssertEqual(texts, ["123"])
        XCTAssertEqual(copies, 0)
        sendKey(53, to: canvas)
        XCTAssertEqual(closes, 0)
        canvas.copy(nil)
        XCTAssertEqual(copies, 1)
        canvas.selectAll(nil)
        canvas.copy(nil)
        XCTAssertEqual(texts, ["123", "中文123!"])
        XCTAssertTrue(canvas.document.items.isEmpty)
        canvas.updateTool(.mosaic)
        sendMouse(.leftMouseDown, to: canvas, at: start)
        sendMouse(.leftMouseDragged, to: canvas, at: end.applying(.init(translationX: 0, y: 24)))
        sendMouse(.leftMouseUp, to: canvas, at: end.applying(.init(translationX: 0, y: 24)))
        XCTAssertEqual(canvas.document.items.first?.kind, .mosaic)
        canvas.updateTool(.select)
        canvas.selectAll(nil)
        XCTAssertNil(canvas.imageText.selectedText)
        canvas.undo()
        canvas.selectAll(nil)
        XCTAssertEqual(canvas.imageText.selectedText, "中文123!")
    }

    func testPinTextDragDoesNotMoveWindowAndEscapeClearsSelection() throws {
        let controller = makePinWindow()
        controller.show()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let canvas = try XCTUnwrap(window.contentView as? PinCanvasView)
        let bounds = window.frame
        let layout = ImageLayout(imageWidth: 32, imageHeight: 24, in: canvas.bounds, inset: 0)
        canvas.imageText.install([RecognizedLine(text: "123", bounds: CGRect(x: 1, y: 3, width: 30, height: 12),
                                                stops: [1, 11, 21, 31])])
        let start = layout.point(CGPoint(x: 1, y: 9))
        let end = layout.point(CGPoint(x: 21, y: 9))
        sendMouse(.leftMouseDown, to: canvas, at: start)
        sendMouse(.leftMouseDragged, to: canvas, at: end)
        sendMouse(.leftMouseUp, to: canvas, at: end)
        XCTAssertEqual(canvas.imageText.selectedText, "12")
        XCTAssertEqual(window.frame, bounds)
        sendKey(53, to: canvas)
        XCTAssertNil(canvas.imageText.selectedText)
        XCTAssertTrue(window.isVisible)
    }

    private func makePinWindow() -> PinWindowController {
        _ = NSApplication.shared
        var pixels = Data()
        for _ in 0..<(32 * 24) {
            pixels.append(contentsOf: [40, 80, 120, 255] as [UInt8])
        }
        let image = RustStitcher.makeImage(
            data: pixels,
            width: 32,
            height: 24
        )!
        let controller = PinWindowController(image: image)
        PinWindowController.retain(controller)
        return controller
    }

    private func allSubviews(of view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func makeOverlay(
        scrollIntent: Bool = false,
        handler: @escaping NativeOverlay.ActionHandler
    ) throws -> (NativeOverlay, NSView) {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 420, height: 320)
        let window = TestOverlayWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: bounds)
        let overlay = try NativeOverlay(window: window, image: nil, scrollIntent: scrollIntent, handler: handler)
        let view = try XCTUnwrap(window.contentView?.subviews.first)
        return (overlay, view)
    }

    private func makeStepCanvas() throws -> (NSWindow, EditorCanvasView) {
        _ = NSApplication.shared
        let document = try RustDocument(width: 500, height: 300)
        let image = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 255, count: 500 * 300 * 4), width: 500, height: 300
        ))
        let canvas = EditorCanvasView(image: image, documentHandle: document, document: try document.snapshot())
        let bounds = CGRect(x: 0, y: 0, width: 560, height: 360)
        let window = TestOverlayWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        canvas.frame = bounds
        window.contentView = canvas
        return (window, canvas)
    }

    private func sendMouse(_ type: NSEvent.EventType, to view: NSView, at point: CGPoint, clickCount: Int = 1) {
        guard let event = NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 1,
            clickCount: clickCount, pressure: 1
        ) else { return XCTFail("could not create mouse event") }
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: XCTFail("unexpected mouse event type")
        }
    }

    private func sendKey(
        _ keyCode: UInt16, to view: NSView, modifiers: NSEvent.ModifierFlags = [], characters: String = ""
    ) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ) else { return XCTFail("could not create key event") }
        view.keyDown(with: event)
    }

    private func exerciseCaptureRestart(firstSnapshotFails: Bool) throws {
        _ = NSApplication.shared
        let appKitFrame = CGRect(x: -400, y: 600, width: 400, height: 300)
        let quartzFrame = CGRect(x: -400, y: -300, width: 400, height: 300)
        let old = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 0, count: 800 * 600 * 4), width: 800, height: 600
        ))
        var pixels = Data(count: 800 * 600 * 4)
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 0..<600 {
                for x in 0..<800 {
                    let index = (y * 800 + x) * 4
                    bytes[index] = UInt8(x % 251)
                    bytes[index + 1] = UInt8(y % 251)
                    bytes[index + 2] = 255
                    bytes[index + 3] = 255
                }
            }
        }
        let fresh = try XCTUnwrap(RustStitcher.makeImage(data: pixels, width: 800, height: 600))
        let firstStarted = expectation(description: "first snapshot is waiting")
        let secondStarted = expectation(description: "second snapshot is waiting")
        let firstReleased = expectation(description: "first snapshot returned")
        let finished = expectation(description: "second selection was cropped")
        let firstGate = DispatchSemaphore(value: 0)
        let secondGate = DispatchSemaphore(value: 0)
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = CaptureCoordinator(
            ensurePermission: { true },
            displayUnderMouse: { .init(appKitFrame: appKitFrame, quartzFrame: quartzFrame) }
        ) { rect, _ in
            XCTAssertEqual(rect, quartzFrame)
            let index = starts.withLock { count in
                count += 1
                return count
            }
            if index == 1 {
                firstStarted.fulfill()
                _ = firstGate.wait(timeout: .now() + 2)
                firstReleased.fulfill()
                if firstSnapshotFails { throw CocoaError(.fileReadUnknown) }
                return old
            }
            secondStarted.fulfill()
            _ = secondGate.wait(timeout: .now() + 2)
            return fresh
        }
        defer {
            firstGate.signal()
            secondGate.signal()
            coordinator.cancelScrollCapture()
        }
        coordinator.onError = { XCTFail("unexpected snapshot error: \($0)") }
        coordinator.onComplete = { output in
            XCTAssertEqual(output.image.width, 80)
            XCTAssertEqual(output.image.height, 60)
            XCTAssertEqual(Array(output.image.rgba.prefix(4)), [140, 140, 255, 255])
            XCTAssertEqual(Array(output.image.rgba.suffix(4)), [219, 199, 255, 255])
            finished.fulfill()
        }

        let warmedPanel = coordinator.prepareOverlayWindow()
        let prepared = try XCTUnwrap(warmedPanel.contentView?.subviews.first)
        coordinator.begin(.normal)
        XCTAssertTrue(warmedPanel.contentView?.subviews.first === prepared)
        XCTAssertEqual(prepared.bounds.size, appKitFrame.size)
        wait(for: [firstStarted], timeout: 1)
        coordinator.cancelScrollCapture()
        coordinator.begin(.normal)
        wait(for: [secondStarted], timeout: 1)
        let window = try XCTUnwrap(coordinator.overlayWindow)
        let view = try XCTUnwrap(window.contentView?.subviews.first)
        sendMouse(.leftMouseDown, to: view, at: CGPoint(x: 70, y: 70))
        sendMouse(.leftMouseUp, to: view, at: CGPoint(x: 110, y: 100))
        sendKey(36, to: view)
        firstGate.signal()
        wait(for: [firstReleased], timeout: 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertTrue(coordinator.isActive)
        secondGate.signal()
        wait(for: [finished], timeout: 1)
        XCTAssertFalse(coordinator.isActive)
    }

    private func exerciseEditorSave(useKeyboard: Bool, startWithInvalidDraft: Bool) throws {
        _ = NSApplication.shared
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = HistoryStore(directory: directory.appendingPathComponent("history"))
        defer { try? files.removeItem(at: directory) }
        let settings = SettingsStore(path: directory.appendingPathComponent("settings.json"))
        try settings.save(Settings(downloadDir: directory.path))
        let source = try XCTUnwrap(RustStitcher.makeImage(
            data: Data(repeating: 255, count: 500 * 300 * 4), width: 500, height: 300
        ))
        let controller = try EditorWindowController(capture: .init(
            document: AnnotationDocument(imageW: 500, imageH: 300), image: source, warning: nil
        ), settings: settings, history: history)
        controller.show()
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(allSubviews(of: content).compactMap { $0 as? EditorCanvasView }.first)
        let save = try XCTUnwrap(allSubviews(of: content).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "保存" })
        canvas.updateTool(.text)
        let point = ImageLayout(imageWidth: 500, imageHeight: 300, in: canvas.bounds).point(CGPoint(x: 40, y: 70))
        sendMouse(.leftMouseDown, to: canvas, at: point)
        sendMouse(.leftMouseUp, to: canvas, at: point)
        let editor = try XCTUnwrap(canvas.subviews.compactMap { $0 as? AnnotationTextView }.first)
        if startWithInvalidDraft {
            editor.string = String(repeating: "字", count: 4_001)
            save.performClick(nil)
            XCTAssertTrue(canvas.subviews.contains { $0 === editor })
            XCTAssertEqual(editor.string.count, 4_001)
            XCTAssertTrue(history.list().isEmpty)
        }
        editor.string = "保存时还在输入的中文"
        let archived = expectation(forNotification: .etchHistoryChanged, object: history)
        if useKeyboard {
            sendKey(1, to: editor, modifiers: .command, characters: "s")
        } else {
            save.performClick(nil)
        }
        wait(for: [archived], timeout: 2)
        let saved = try XCTUnwrap(history.list().first)
        XCTAssertNotEqual(try history.load(id: saved.id).rgba, source.rgba)
        XCTAssertEqual(canvas.document.items.first?.text, "保存时还在输入的中文")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }.count, 1)
    }
}

private final class TestOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
