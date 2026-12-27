// Standalone, synthetic test surface. Never reads the display, creates input
// events, or accesses the clipboard except for explicit ⌘C and ⌘V tests.
import AppKit

final class SurfaceWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
}

final class Page: NSView {
    var index = 0
    var offset = 0
    var paste = "ready"
    var prompt = false

    // Synthetic rows contain no red. Count the default Etch ink in decoded
    // pixels, never expose the clipboard contents in reports.
    static func redPixels(_ rep: NSBitmapImageRep) -> Int? {
        let w = rep.pixelsWide, h = rep.pixelsHigh
        guard w > 0, h > 0, w <= 32768, h <= 32768, w*h <= 32*1024*1024,
              let image = rep.cgImage,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4*w,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var red = 0
        for i in stride(from: 0, to: w*h*4, by: 4) {
            if bytes[i] > 235 && bytes[i+1] < 115 && bytes[i+2] < 115 { red += 1 }
        }
        return red
    }
    var wheelEvents = 0
    var routedEvents = 0
    var target = "none"
    var lastDelta = 0
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func report() {
        let label = "Etch Test \(index) · \(Int(bounds.width))x\(Int(bounds.height)) · active=\(NSApp.isActive) · scroll=\(offset) · \(paste) · covered=\((NSApp.delegate as? Fixture)?.covered ?? false) prompt=\(prompt) · wheel=\(wheelEvents)/\(routedEvents) target=\(target) dy=\(lastDelta)"
        window?.title = label
        setAccessibilityLabel(label)
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func scrollWheel(with event: NSEvent) {
        routedEvents += 1
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 8)
        offset = min(3800, max(0, offset - Int(min(80, max(-80, delta)).rounded())))
        report()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "c" {
            // Render this synthetic page off-screen. Never sample other windows.
            let rect = NSRect(x: 25, y: 86, width: 590, height: 258)
            if let image = bitmapImageRepForCachingDisplay(in: rect) {
                cacheDisplay(in: rect, to: image)
                if let png = image.representation(using: .png, properties: [:]) {
                    NSPasteboard.general.clearContents()
                    let ok = NSPasteboard.general.setData(png, forType: .png)
                    paste = ok ? "generated \(image.pixelsWide)x\(image.pixelsHigh)" : "copy failed"
                    report()
                }
            }
            return true
        }
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "v" {
            let board = NSPasteboard.general
            if let png = board.data(forType: .png).flatMap(NSBitmapImageRep.init(data:)),
               let tiff = board.data(forType: .tiff).flatMap(NSBitmapImageRep.init(data:)),
               png.pixelsWide == tiff.pixelsWide, png.pixelsHigh == tiff.pixelsHigh,
               let a = Self.redPixels(png), let b = Self.redPixels(tiff) {
                paste = "PNG+TIFF \(png.pixelsWide)x\(png.pixelsHigh) ink=\(a)/\(b)"
            } else { paste = "missing formats" }
            report()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "q") {
            NSApp.terminate(nil)
        } else if event.charactersIgnoringModifiers == "f" {
            NSApp.activate(ignoringOtherApps: true)
            (NSApp.delegate as? Fixture)?.raiseSurfaces()
        } else if event.charactersIgnoringModifiers == "h", let fixture = NSApp.delegate as? Fixture {
            fixture.showPrompt()
        } else if event.keyCode == 115 {
            offset = 0
            report()
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        let ink = NSColor(srgbRed: 0.04, green: 0.13, blue: 0.24, alpha: 1)
        for i in (offset / 86)...((offset + Int(bounds.height)) / 86) {
            let y = i * 86 - offset
            let marker = NSColor(srgbRed: CGFloat((i * 49 + 36) % 224) / 255,
                green: CGFloat((i * 73 + 95) % 224) / 255, blue: 0.77, alpha: 1)
            marker.setFill()
            CGRect(x: 0, y: y, width: Int(bounds.width), height: 4).fill()
            for bit in 0..<10 where (i * 571 + 59) & (1 << bit) != 0 {
                CGRect(x: 52 + bit * 13, y: y+15, width: 10, height: 54).fill()
            }
            let number = (100000 + i * 3739 + index * 11)
            ("Etch 2026   长截图测试    \(number)" as NSString).draw(at: CGPoint(x: 200, y: y+18),
                withAttributes: [.font: NSFont.systemFont(ofSize: 23, weight: .medium), .foregroundColor: ink])
            ("Row \(i)    本地识别    Screen \(index)" as NSString).draw(at: CGPoint(x: 200, y: y+51),
                withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 16, weight: .regular), .foregroundColor: ink])
        }
        if prompt {
            let panel = CGRect(x: 48, y: 80, width: bounds.width - 96, height: 148)
            ink.setFill()
            NSBezierPath(roundedRect: panel, xRadius: 16, yRadius: 16).fill()
            let title = "请现在按一次  ⌥ Option + 空格" as NSString
            title.draw(at: CGPoint(x: 80, y: 106),
                       withAttributes: [.font: NSFont.systemFont(ofSize: 30, weight: .bold),
                                        .foregroundColor: NSColor.white])
            let note = "按一次即可。画面冻结后请稍候，后续由我完成。" as NSString
            note.draw(at: CGPoint(x: 80, y: 163), withAttributes: [
                .font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.white])
        }
    }
}

final class Fixture: NSObject, NSApplicationDelegate {
    var surfaces: [SurfaceWindow] = []
    var edges: [NSWindow] = []
    var covered: Bool {
        !surfaces.isEmpty && surfaces.count == NSScreen.screens.count &&
            NSScreen.screens.allSatisfy { screen in
                surfaces.contains { $0.isVisible && $0.frame == screen.frame && $0.isOpaque }
            }
    }
    func raiseSurfaces() {
        for w in surfaces { w.orderFront(nil) }
        surfaces.first?.makeKeyAndOrderFront(nil)
        update()
    }
    func showPrompt() {
        guard NSApp.isActive, covered else { return }
        for w in surfaces { (w.contentView as? Page)?.prompt = true }
        update()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        for (index, screen) in NSScreen.screens.enumerated() {
            let frame = screen.frame
            let w = SurfaceWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            // Only the main screen is a scroll target. Place passive covers
            // above other floating windows even when they reclaim focus.
            w.level = index == 0 ? .floating : NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            w.hasShadow = false
            w.isOpaque = true
            let page = Page(frame: NSRect(origin: .zero, size: frame.size))
            page.index = index + 1
            page.setAccessibilityElement(true)
            page.setAccessibilityRole(.group)
            w.contentView = page
            w.setFrame(frame, display: true)
            w.makeFirstResponder(page)
            w.orderFront(nil)
            surfaces.append(w)
            page.report()
            // Cover system menu and Dock pixels independently. The scrolling
            // surface stays below the HUD for target locking.
            let v = screen.visibleFrame
            for strip in [
                CGRect(x: frame.minX, y: frame.maxY-max(32,frame.maxY-v.maxY), width: frame.width, height: max(32,frame.maxY-v.maxY)),
                CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: max(4,v.minY-frame.minY)),
                CGRect(x: frame.minX, y: frame.minY, width: max(4,v.minX-frame.minX), height: frame.height),
                CGRect(x: v.maxX, y: frame.minY, width: frame.maxX-v.maxX, height: frame.height)
            ] where strip.width > 0 {
                let edge = NSWindow(contentRect: strip, styleMask: .borderless, backing: .buffered, defer: false)
                edge.hasShadow = false
                edge.ignoresMouseEvents = true
                edge.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                edge.backgroundColor = NSColor(srgbRed: 0.05, green: 0.2, blue: 0.31, alpha: 1)
                edge.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue+1)
                edge.setFrame(strip, display: true)
                edge.orderFront(nil)
                edges.append(edge)
            }
        }
        // Count only wheel events delivered to this fixture, never monitor other apps.
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            if let first = self?.surfaces.first, let page = first.contentView as? Page {
                page.wheelEvents += 1
                let p = e.locationInWindow
                let recipient = e.window == nil ? "nil" : (e.window === first ? "main" : "other")
                page.target = "\(recipient) @\(Int(p.x)),\(Int(p.y)) phase=\(e.phase.rawValue)"
                page.lastDelta = Int(e.scrollingDeltaY.rounded())
                page.report()
            }
            return e
        }
        surfaces.first?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationDidBecomeActive(_ notification: Notification) { update() }
    func applicationDidResignActive(_ notification: Notification) {
        for w in surfaces { (w.contentView as? Page)?.prompt = false }
        update()
    }
    func update() { for w in surfaces { (w.contentView as? Page)?.report() } }
}
let app = NSApplication.shared
let fixture = Fixture()
app.delegate = fixture
app.setActivationPolicy(.regular)
app.run()
