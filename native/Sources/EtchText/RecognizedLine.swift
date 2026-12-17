import CoreGraphics
import Foundation

/// Image pixels, top-left origin. Each stop is an insertion position between
/// extended grapheme clusters, independent of display scale or zoom.
public struct RecognizedLine: Codable, Sendable, Equatable {
    public let text: String
    public let bounds: CGRect
    public let stops: [CGFloat]

    public init(text: String, bounds: CGRect, stops: [CGFloat]) {
        self.text = text
        self.bounds = bounds
        self.stops = stops
    }

    public static func supportedText(_ value: String) -> String {
        var result = ""
        var space = false
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x21...0x7E, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
                 0x20000...0x2FA1F, 0x30000...0x323AF, 0xFF01...0xFF5E:
                break
            default:
                guard "，。；：、？！“”‘’「」『』﹃﹄（）〔〕【】《》〈〉—–…·￥¥°℃々％±×÷".unicodeScalars.contains(scalar) else {
                    space = true
                    continue
                }
            }
            if space && !result.isEmpty { result.append(" ") }
            space = false
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    public var isValid: Bool {
        !text.isEmpty && bounds.width > 0 && bounds.height > 0 &&
        bounds.minX.isFinite && bounds.minY.isFinite && bounds.maxX.isFinite && bounds.maxY.isFinite &&
        stops.count == text.count + 1 && stops.first == bounds.minX &&
        stops.last == bounds.maxX && zip(stops, stops.dropFirst()).allSatisfy(<)
    }

    public static func readingOrder(_ lines: [Self]) -> [Self] {
        let sorted = lines.sorted { $0.bounds.midY < $1.bounds.midY }
        var output: [Self] = []
        var i = 0
        while i < sorted.count {
            let row = sorted[i].bounds
            var end = i + 1
            while end < sorted.count {
                let next = sorted[end].bounds
                guard next.midY - row.midY <= min(next.height, row.height) * 0.45 else { break }
                end += 1
            }
            output += sorted[i..<end].sorted { $0.bounds.minX < $1.bounds.minX }
            i = end
        }
        return output
    }
}
