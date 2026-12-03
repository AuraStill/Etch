import CoreGraphics

struct ScrollHUDLayout: Equatable {
    static let fullSize = CGSize(width: 292, height: 304)
    static let compactSize = CGSize(width: 292, height: 132)
    private static let gap: CGFloat = 12

    let frame: CGRect
    let showsPreview: Bool

    static func place(selection: CGRect, visible: CGRect, otherDisplays: [CGRect]) -> Self {
        for (size, preview) in [(fullSize, true), (compactSize, false)] {
            if let frame = outside(selection, in: visible, size: size) {
                return Self(frame: frame, showsPreview: preview)
            }
        }
        if let frame = otherDisplays.lazy.compactMap({ outside(selection, in: $0, size: fullSize) }).first {
            return Self(frame: frame, showsPreview: true)
        }

        let area = visible.insetBy(dx: gap, dy: gap)
        let size = CGSize(width: min(compactSize.width, area.width), height: min(compactSize.height, area.height))
        let corners = [area.minX, area.maxX - size.width].flatMap { x in
            [area.minY, area.maxY - size.height].map { y in
                CGRect(origin: CGPoint(x: x, y: y), size: size)
            }
        }
        let frame = corners.min { first, second in
            func overlap(_ rect: CGRect) -> CGFloat {
                let intersection = selection.intersection(rect)
                return intersection.isNull ? 0 : intersection.width * intersection.height
            }
            return overlap(first) < overlap(second)
        } ?? CGRect(origin: area.origin, size: size)
        return Self(frame: frame, showsPreview: false)
    }

    private static func outside(_ selection: CGRect, in visible: CGRect, size: CGSize) -> CGRect? {
        let area = visible.insetBy(dx: gap, dy: gap)
        guard area.width >= size.width, area.height >= size.height else { return nil }
        let x = min(max(selection.midX - size.width / 2, area.minX), area.maxX - size.width)
        let y = min(max(selection.midY - size.height / 2, area.minY), area.maxY - size.height)
        let candidates = [
            CGPoint(x: selection.maxX + gap, y: y),
            CGPoint(x: selection.minX - size.width - gap, y: y),
            CGPoint(x: x, y: selection.maxY + gap),
            CGPoint(x: x, y: selection.minY - size.height - gap),
            CGPoint(x: x, y: y),
        ]
        return candidates.lazy.map { CGRect(origin: $0, size: size) }.first {
            area.contains($0) && !$0.intersects(selection)
        }
    }
}
