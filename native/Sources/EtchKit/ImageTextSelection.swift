import AppKit
import EtchText

/// Mouse locations, selection and highlights all use unscaled image pixels.
/// This layer never alters the screenshot or the annotation document.
@MainActor
final class ImageTextSelection {
    private struct Position: Comparable {
        let line: Int
        let column: Int
        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.line, lhs.column) < (rhs.line, rhs.column)
        }
    }

    private var lines: [RecognizedLine] = []
    private var bands: [Int: [Int]] = [:]
    private var anchor: Position?
    private var extent: Position?
    private var dragging = false
    private var deferredDrag: (start: CGPoint, end: CGPoint?, clicks: Int)?
    private var deferredSelectAll = false
    private var deferredCopy: ((String) -> Void)?
    private(set) var recognition: Task<[RecognizedLine], Error>?
    private var observer: Task<Void, Never>?
    private(set) var ready = false
    var onChange: (() -> Void)?
    var onWaitingForText: ((Bool) -> Void)?
    var excluded: [CGRect] = [] {
        didSet { if oldValue != excluded { clear() } }
    }

    func start(_ image: EtchImage) {
        guard !ready, observer == nil else { return }
        observe(OCREngine.start(image))
    }

    func observe(_ work: Task<[RecognizedLine], Error>) {
        stop()
        recognition = work
        observer = Task { [weak self] in
            let result = await work.result
            guard let self, !Task.isCancelled else { return }
            self.observer = nil
            self.recognition = nil
            if case .success(let lines) = result { self.install(lines) }
            else { self.clear() }
        }
    }

    func stop() {
        observer?.cancel()
        recognition?.cancel()
        observer = nil
        recognition = nil
        lines = []
        bands = [:]
        ready = false
        clear()
    }

    func install(_ result: [RecognizedLine]) {
        let gesture = deferredDrag
        let all = deferredSelectAll
        let copy = deferredCopy
        let wasDragging = dragging
        clear()
        lines = result.filter(\.isValid)
        ready = true
        bands.removeAll(keepingCapacity: true)
        for (index, line) in lines.enumerated() {
            let box = line.bounds.insetBy(dx: 0, dy: -3)
            for band in bandIndex(box.minY)...bandIndex(box.maxY) {
                bands[band, default: []].append(index)
            }
        }
        if all {
            selectAll()
        } else if let gesture, begin(at: gesture.start, clicks: gesture.clicks) {
            if let end = gesture.end { drag(to: end) }
            if !wasDragging { end() }
        }
        if let copy, let selectedText { copy(selectedText) }
        onChange?()
    }

    // A quick drag followed by Cmd+C during Vision startup must never export
    // the entire screenshot. Only an explicit copy request may write text.
    var pendingSelection: Bool {
        deferredSelectAll || deferredDrag?.end != nil || (deferredDrag?.clicks ?? 0) >= 2
    }

    func copyIfSelected(_ copy: @escaping (String) -> Void) -> Bool {
        if let selectedText {
            copy(selectedText)
            return true
        }
        guard pendingSelection else { return false }
        deferredCopy = copy
        return true
    }

    private func bandIndex(_ y: CGFloat) -> Int { Int(floor(y / 64)) }

    private func visible(_ line: RecognizedLine) -> Bool {
        !excluded.contains { $0.intersects(line.bounds) }
    }

    /// Hover checks one vertical bucket. Only a drag through a large blank
    /// area needs to search the rest of the document.
    private func position(_ point: CGPoint, nearest: Bool = false) -> Position? {
        guard point.x.isFinite, point.y.isFinite, !lines.isEmpty else { return nil }
        let bucket = bandIndex(point.y)
        var best: (index: Int, distance: CGFloat)?
        func consider(_ index: Int) {
            let line = lines[index]
            let box = line.bounds
            guard visible(line), nearest || box.insetBy(dx: -3, dy: -3).contains(point) else { return }
            let dx = max(0, box.minX - point.x, point.x - box.maxX)
            let dy = max(0, abs(point.y - box.midY) - box.height / 2)
            let distance = dy * dy * 16 + dx * dx + abs(point.y - box.midY) * 0.01
            if distance < (best?.distance ?? .infinity) { best = (index, distance) }
        }
        for index in bands[bucket] ?? [] { consider(index) }
        if nearest, best == nil || (best?.distance ?? 0) > 256 {
            for index in lines.indices { consider(index) }
        }
        guard let index = best?.index else { return nil }
        let stops = lines[index].stops
        var low = 0
        var high = stops.count - 1
        while low < high {
            let mid = (low + high) / 2
            if point.x < (stops[mid] + stops[mid + 1]) / 2 { high = mid }
            else { low = mid + 1 }
        }
        return Position(line: index, column: low)
    }

    func contains(_ point: CGPoint) -> Bool { position(point) != nil }

    @discardableResult
    func begin(at point: CGPoint, clicks: Int) -> Bool {
        clear()
        guard let position = position(point) else {
            if recognition != nil {
                dragging = true
                deferredDrag = (point, nil, clicks)
                return true
            }
            return false
        }
        anchor = position
        extent = position
        dragging = clicks == 1
        if clicks >= 2 {
            let line = lines[position.line]
            let chars = Array(line.text)
            var start = min(chars.count - 1, position.column)
            if start > 0 && point.x < line.stops[start] { start -= 1 }
            var end = start + 1
            func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
            if clicks >= 3 {
                start = 0
                end = chars.count
            } else if word(chars[start]) {
                while start > 0 && word(chars[start - 1]) { start -= 1 }
                while end < chars.count && word(chars[end]) { end += 1 }
            }
            anchor = Position(line: position.line, column: start)
            extent = Position(line: position.line, column: end)
            onChange?()
        }
        return true
    }

    @discardableResult
    func drag(to point: CGPoint) -> Bool {
        guard dragging else { return false }
        if deferredDrag != nil { deferredDrag?.end = point; return true }
        if let next = position(point, nearest: true), extent != next {
            extent = next
            onChange?()
        }
        return true
    }

    func end() {
        if dragging && pendingSelection { onWaitingForText?(true) }
        dragging = false
    }

    @discardableResult
    func clear() -> Bool {
        let changed = hasSelection || pendingSelection
        if pendingSelection { onWaitingForText?(false) }
        deferredCopy = nil
        deferredSelectAll = false
        anchor = nil
        extent = nil
        deferredDrag = nil
        dragging = false
        if changed { onChange?() }
        return changed
    }

    var hasSelection: Bool { anchor != nil && anchor != extent }

    func selectAll() {
        if recognition != nil {
            deferredSelectAll = true
            onWaitingForText?(true)
            return
        }
        guard let first = lines.firstIndex(where: visible), let last = lines.lastIndex(where: visible) else { return }
        anchor = Position(line: first, column: 0)
        extent = Position(line: last, column: lines[last].stops.count - 1)
        onChange?()
    }

    private func eachSelected(_ body: (RecognizedLine, Range<Int>) -> Void) {
        guard let anchor, let extent, anchor != extent else { return }
        let first = min(anchor, extent)
        let last = max(anchor, extent)
        for index in first.line...last.line {
            let line = lines[index]
            guard visible(line) else { continue }
            let from = index == first.line ? first.column : 0
            let to = index == last.line ? last.column : line.stops.count - 1
            if from < to { body(line, from..<to) }
        }
    }

    var selectedText: String? {
        var pieces: [String] = []
        eachSelected { line, range in
            pieces.append(String(line.text.dropFirst(range.lowerBound).prefix(range.count)))
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: "\n")
    }

    var allText: String? {
        let text = lines.filter(visible).map(\.text).joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    func copyMenu(target: NSView, copy: Selector) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "复制文字", action: copy, keyEquivalent: "c").target = target
        menu.addItem(withTitle: "全选文字", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a").target = target
        return menu
    }

    func draw(in layout: ImageLayout, dirty: CGRect) {
        NSColor.selectedTextBackgroundColor.withAlphaComponent(0.48).setFill()
        eachSelected { line, range in
            let x = line.stops[range.lowerBound]
            let region = CGRect(x: x, y: line.bounds.minY, width: line.stops[range.upperBound] - x,
                                height: line.bounds.height)
            let rect = layout.rect(region).insetBy(dx: 0, dy: -1)
            if dirty.intersects(rect) { NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill() }
        }
    }
}
