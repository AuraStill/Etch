import AppKit

/// Render a full-length overview plus a magnified end section for tall images.
/// Both use the same bounded preview from the stitcher, never the full output.
private final class ScrollPreviewView: NSView {
    var extendingUp = false
    var image: CGImage? { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: EtchDesign.controlRadius,
                     yRadius: EtchDesign.controlRadius).fill()
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .high
        let area = bounds.insetBy(dx: 6, dy: 6)
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = min(area.width / w, area.height / h)
        let split = w * scale < area.width * 0.36 && h / w > 1.5
        let overview = CGRect(x: split ? area.minX : area.midX - w * scale / 2,
                              y: area.midY - h * scale / 2, width: w * scale, height: h * scale)
        context.draw(image, in: overview)
        guard split else { return }
        let detail = CGRect(x: overview.maxX + 12, y: area.minY,
                            width: area.maxX - overview.maxX - 12, height: area.height)
        let tail = min(h, (w * detail.height / detail.width).rounded(.up))
        guard let crop = image.cropping(to: CGRect(x: 0, y: extendingUp ? 0 : h - tail, width: w, height: tail)) else { return }
        context.draw(crop, in: detail)
        NSColor.controlAccentColor.setStroke()
        let strip = max(3, tail * scale)
        let highlight = NSBezierPath(rect: CGRect(x: overview.minX,
                                                  y: extendingUp ? overview.maxY - strip : overview.minY,
                                                  width: overview.width, height: strip))
        highlight.lineWidth = 2
        highlight.stroke()
    }
}

@MainActor
final class ScrollHUDView: NSView {
    let auto = EtchActionButton()
    let done = EtchActionButton()
    let cancel = EtchActionButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let indicator = NSImageView()
    private let preview = ScrollPreviewView()

    init(size: CGSize, showsPreview: Bool) {
        super.init(frame: CGRect(origin: .zero, size: size))
        addSubview(EtchPanelView(frame: bounds))
        let w = size.width, h = size.height
        indicator.frame = CGRect(x: 14, y: h - 32, width: 16, height: 16)
        addSubview(indicator)
        status.font = .systemFont(ofSize: 13, weight: .medium)
        status.maximumNumberOfLines = 2
        addSubview(status)
        if showsPreview {
            preview.frame = CGRect(x: 12, y: 55, width: w - 24, height: h - 103)
            addSubview(preview)
        }
        configure(auto, "自动滚动", "play.fill", .secondary)
        configure(cancel, "取消", "xmark", .destructive)
        configure(done, "完成", "checkmark", .primary)
        let available = w - 36
        auto.frame = CGRect(x: 12, y: 12, width: available * 0.41, height: 32)
        cancel.frame = CGRect(x: auto.frame.maxX + 6, y: 12, width: available * 0.27, height: 32)
        done.frame = CGRect(x: cancel.frame.maxX + 6, y: 12, width: available * 0.32, height: 32)
        done.toolTip = "完成长截图"
        cancel.toolTip = "取消长截图"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configure(_ button: EtchActionButton, _ title: String, _ icon: String, _ style: EtchActionButton.Style) {
        button.title = title
        button.font = .systemFont(ofSize: EtchDesign.caption, weight: .semibold)
        button.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        button.imagePosition = .imageLeft
        button.style = style
        button.setAccessibilityLabel(title)
        if button.superview == nil { addSubview(button) }
    }

    func updateImage(_ image: EtchImage, extendingUp: Bool) {
        preview.extendingUp = extendingUp
        if preview.superview != nil { preview.image = image.cgImage }
    }

    func render(_ state: ScrollPresentation, previous: ScrollPresentation) {
        let finishing = state.phase == .finishing
        if state.phase != previous.phase || state.warning != previous.warning {
            let active = state.phase == .capturing(automatic: true)
            let icon = finishing ? "hourglass" : (state.warning ? "exclamationmark.triangle.fill" : "circle.fill")
            indicator.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: state.warning || finishing ? 13 : 8, weight: .medium))
            indicator.contentTintColor = state.warning ? .systemOrange : (finishing ? .secondaryLabelColor : .systemGreen)
            configure(auto, active ? "停止滚动" : "自动滚动", active ? "stop.fill" : "play.fill", .secondary)
            auto.contentTintColor = active ? .systemOrange : .labelColor
            [auto, done, cancel].forEach { $0.isEnabled = !finishing }
        }
        guard state.status != status.stringValue else { return }
        status.stringValue = state.status
        let width = bounds.width - 50
        let area = CGRect(x: 0, y: 0, width: width, height: 40)
        let height = min(40, ceil(status.cell?.cellSize(forBounds: area).height ?? 20))
        status.frame = CGRect(x: 36, y: bounds.height - 24 - floor(height / 2), width: width, height: height)
    }
}
