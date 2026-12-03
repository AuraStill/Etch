import AppKit

extension EtchColor {
    var contrastingLabel: CGColor {
        func linear(_ channel: UInt8) -> CGFloat {
            let value = CGFloat(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        return CGColor(gray: luminance > 0.179 ? 0 : 1, alpha: 1)
    }
}

struct AnnotationStyle: Equatable {
    var color: EtchColor
    var opacity: CGFloat
    var size: CGFloat

    init(kind: EtchTool, color: EtchColor) {
        self.color = kind == .marker ? .yellow : color
        opacity = kind == .marker ? 0.32 : kind == .highlight ? 0.42 : 1
        switch kind {
        case .marker: size = 20
        case .text: size = 20
        case .step: size = 28
        case .note: size = 19
        case .mosaic: size = 14
        default: size = 3
        }
    }

    init(_ item: Annotation) {
        self.init(kind: item.kind, color: item.common.color)
        color = item.common.color
        opacity = item.kind == .highlight ? item.maskOpacity ?? 0.42 : item.common.opacity
        if item.kind == .step { size = 2 * (item.radius ?? 14) }
        else { size = item.stroke ?? item.fontSize ?? item.block.map(CGFloat.init) ?? size }
    }

    func apply(to item: inout Annotation) {
        switch item.kind {
        case .select: return
        case .mosaic: item.block = UInt32(size.rounded())
        case .highlight: item.maskOpacity = opacity
        default:
            item.common.color = color
            item.common.opacity = opacity
            if item.stroke != nil { item.stroke = size }
            if item.kind == .step { item.radius = size / 2 }
            else if item.fontSize != nil { item.fontSize = size }
        }
    }
}
