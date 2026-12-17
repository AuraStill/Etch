import CoreGraphics
import Foundation

public enum EtchTool: String, CaseIterable, Codable, Sendable {
    case select
    case note
    case step
    case rect
    case arrow
    case text
    case highlight
    case mosaic
    case pen
    case marker

    public var displayName: String {
        switch self {
        case .select: "选择"
        case .note: "备注"
        case .step: "步骤"
        case .rect: "矩形"
        case .arrow: "箭头"
        case .text: "文字"
        case .highlight: "聚光"
        case .mosaic: "马赛克"
        case .pen: "画笔"
        case .marker: "荧光笔"
        }
    }

    public var keyEquivalent: String {
        switch self {
        case .select: "v"
        case .note: "n"
        case .step: "s"
        case .rect: "r"
        case .arrow: "a"
        case .text: "t"
        case .highlight: "h"
        case .mosaic: "m"
        case .pen: "p"
        case .marker: "b"
        }
    }
}

public struct EtchColor: Codable, Equatable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public static let red = EtchColor(r: 255, g: 59, b: 48)
    public static let orange = EtchColor(r: 255, g: 149, b: 0)
    public static let yellow = EtchColor(r: 255, g: 204, b: 0)
    public static let green = EtchColor(r: 52, g: 199, b: 89)
    public static let cyan = EtchColor(r: 50, g: 212, b: 224)
    public static let blue = EtchColor(r: 0, g: 122, b: 255)
    public static let purple = EtchColor(r: 175, g: 82, b: 222)
    public static let black = EtchColor(r: 0, g: 0, b: 0)
    public static let white = EtchColor(r: 255, g: 255, b: 255)

    public static let defaults: [EtchColor] = [
        .red, .orange, .yellow, .green, .cyan, .blue, .purple, .black, .white,
    ]

    public var cgColor: CGColor {
        let components: [CGFloat] = [
            CGFloat(r) / 255,
            CGFloat(g) / 255,
            CGFloat(b) / 255,
            CGFloat(a) / 255,
        ]
        return CGColor(colorSpace: CGColorSpace.etchDeviceRGB, components: components)
            ?? CGColor(srgbRed: components[0], green: components[1], blue: components[2], alpha: components[3])
    }

    public var hex: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    public init?(hex: String) {
        let raw = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard raw.count == 6, let value = UInt32(raw, radix: 16) else { return nil }
        self.init(
            r: UInt8((value >> 16) & 0xFF),
            g: UInt8((value >> 8) & 0xFF),
            b: UInt8(value & 0xFF)
        )
    }
}

public struct EtchRect: Codable, Equatable, Sendable {
    public var x: CGFloat
    public var y: CGFloat
    public var w: CGFloat
    public var h: CGFloat

    public init(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, w: rect.width, h: rect.height)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

public struct EtchPoint: Codable, Equatable, Sendable {
    public var x: CGFloat
    public var y: CGFloat

    public init(x: CGFloat, y: CGFloat) {
        self.x = x
        self.y = y
    }

    public init(_ point: CGPoint) {
        self.init(x: point.x, y: point.y)
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct AnnotationCommon: Codable, Equatable, Sendable {
    public var id: UUID
    public var z: Int32
    public var color: EtchColor
    public var opacity: CGFloat

    public init(
        id: UUID = UUID(),
        z: Int32 = 0,
        color: EtchColor,
        opacity: CGFloat = 1
    ) {
        self.id = id
        self.z = z
        self.color = color
        self.opacity = opacity
    }
}

public struct Annotation: Codable, Equatable, Sendable, Identifiable {
    public var kind: EtchTool
    public var common: AnnotationCommon
    public var rect: EtchRect?
    public var arrowTip: EtchPoint?
    public var textAnchor: EtchPoint?
    public var text: String?
    public var fontSize: CGFloat?
    public var circleCenter: EtchPoint?
    public var radius: CGFloat?
    public var lineEnd: EtchPoint?
    public var order: UInt32?
    public var seq: UInt64?
    public var from: EtchPoint?
    public var to: EtchPoint?
    public var stroke: CGFloat?
    public var anchor: EtchPoint?
    public var areas: [EtchRect]?
    public var maskOpacity: CGFloat?
    public var block: UInt32?
    public var points: [EtchPoint]?

    public var id: UUID { common.id }

    public init(
        kind: EtchTool,
        common: AnnotationCommon,
        rect: EtchRect? = nil,
        arrowTip: EtchPoint? = nil,
        textAnchor: EtchPoint? = nil,
        text: String? = nil,
        fontSize: CGFloat? = nil,
        circleCenter: EtchPoint? = nil,
        radius: CGFloat? = nil,
        lineEnd: EtchPoint? = nil,
        order: UInt32? = nil,
        seq: UInt64? = nil,
        from: EtchPoint? = nil,
        to: EtchPoint? = nil,
        stroke: CGFloat? = nil,
        anchor: EtchPoint? = nil,
        areas: [EtchRect]? = nil,
        maskOpacity: CGFloat? = nil,
        block: UInt32? = nil,
        points: [EtchPoint]? = nil
    ) {
        self.kind = kind
        self.common = common
        self.rect = rect
        self.arrowTip = arrowTip
        self.textAnchor = textAnchor
        self.text = text
        self.fontSize = fontSize
        self.circleCenter = circleCenter
        self.radius = radius
        self.lineEnd = lineEnd
        self.order = order
        self.seq = seq
        self.from = from
        self.to = to
        self.stroke = stroke
        self.anchor = anchor
        self.areas = areas
        self.maskOpacity = maskOpacity
        self.block = block
        self.points = points
    }
}

public struct AnnotationDocument: Codable, Equatable, Sendable {
    public var imageW: UInt32
    public var imageH: UInt32
    public var items: [Annotation]
    public var nextSeq: UInt64
    public var nextZ: Int32
    public var revision: UInt64

    public init(imageW: UInt32, imageH: UInt32) {
        self.imageW = imageW
        self.imageH = imageH
        self.items = []
        self.nextSeq = 0
        self.nextZ = 1
        self.revision = 0
    }
}

public struct Settings: Codable, Equatable, Sendable {
    public var hotkey: String
    public var downloadDir: String
    public var colorPresets: [EtchColor]
    public var ocrEnabled: Bool
    public var hotkeyRevision: UInt8

    public init(
        hotkey: String = "Alt+Space",
        downloadDir: String = FileManager.default.urls(
            for: .downloadsDirectory,
            in: .userDomainMask
        ).first?.path ?? ".",
        colorPresets: [EtchColor] = EtchColor.defaults,
        ocrEnabled: Bool = true,
        hotkeyRevision: UInt8 = 3
    ) {
        self.hotkey = hotkey
        self.downloadDir = downloadDir
        self.colorPresets = colorPresets
        self.ocrEnabled = ocrEnabled
        self.hotkeyRevision = hotkeyRevision
    }
}

public struct HistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let imagePath: String
    public let thumbPath: String
    public let createdAt: Int64
    public let width: UInt32
    public let height: UInt32
}

/// Shared by capture, image conversion, and export before allocating RGBA storage.
struct RGBALayout {
    let rowBytes: Int
    let byteCount: Int

    init?(width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        let (row, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        let (count, sizeOverflow) = row.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !sizeOverflow else { return nil }
        rowBytes = row
        byteCount = count
    }
}

public struct EtchImage: @unchecked Sendable {
    public let cgImage: CGImage
    public let rgba: Data
    public let width: UInt32
    public let height: UInt32
    // Only the internal constructor guarantees tightly packed device-RGB
    // pixels matching the CGImage. External images keep the CoreGraphics path.
    let hasCanonicalPixels: Bool

    public init(cgImage: CGImage, rgba: Data, width: UInt32, height: UInt32) {
        self.cgImage = cgImage
        self.rgba = rgba
        self.width = width
        self.height = height
        hasCanonicalPixels = false
    }

    init?(rgba: Data, width: UInt32, height: UInt32) {
        guard let layout = RGBALayout(width: Int(width), height: Int(height)),
              rgba.count == layout.byteCount,
              let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(
                width: Int(width), height: Int(height), bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: layout.rowBytes,
                space: CGColorSpace.etchDeviceRGB, bitmapInfo: .etchRGBA,
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return nil }
        self.cgImage = image
        self.rgba = rgba
        self.width = width
        self.height = height
        hasCanonicalPixels = true
    }

    public var pixelSize: CGSize {
        CGSize(width: Int(width), height: Int(height))
    }
}

public struct EditorCapture: @unchecked Sendable {
    public let document: AnnotationDocument
    public let image: EtchImage
    public let warning: String?

    public init(document: AnnotationDocument, image: EtchImage, warning: String? = nil) {
        self.document = document
        self.image = image
        self.warning = warning
    }
}

public struct CaptureRect: Codable, Equatable, Sendable {
    public var x: CGFloat
    public var y: CGFloat
    public var w: CGFloat
    public var h: CGFloat

    public var isValid: Bool {
        x.isFinite && y.isFinite && w >= 6 && h >= 6 && (x + w).isFinite && (y + h).isFinite
    }
    public var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}
