import AppKit

/// During a pointer drag the canvas previews the value. Releasing the slider
/// creates one undo entry. Keyboard and accessibility actions commit directly.
private final class StyleSlider: NSSlider {
    private(set) var trackingMouse = false
    var finish: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        trackingMouse = true
        super.mouseDown(with: event)
        trackingMouse = false
        finish?()
    }
}

final class AnnotationStyleInspector: NSViewController {
    private let kind: EtchTool
    private var style: AnnotationStyle
    private let selected: Bool
    private let presets: [EtchColor]
    private let apply: (AnnotationStyle, Bool) -> Void
    private var hue: CGFloat = 0
    private var saturation: CGFloat = 0
    private var brightness: CGFloat = 0
    private let swatch = NSBox()
    private let colorCode = NSTextField(labelWithString: "")
    private var values: [Int: NSTextField] = [:]
    private var sliders: [Attribute: StyleSlider] = [:]
    private var presetButtons: [(EtchColor, NSButton)] = []
    private enum Attribute: Int { case hue, saturation, brightness, opacity, size }

    init(kind: EtchTool, style: AnnotationStyle, selected: Bool, presets: [EtchColor] = EtchColor.defaults,
         apply: @escaping (AnnotationStyle, Bool) -> Void) {
        self.presets = Array(presets.prefix(Settings.maxPresetCount))
        self.kind = kind
        self.style = style
        self.selected = selected
        self.apply = apply
        super.init(nibName: nil, bundle: nil)
        syncHSBFromColor()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func syncHSBFromColor() {
        NSColor(
            srgbRed: CGFloat(style.color.r) / 255,
            green: CGFloat(style.color.g) / 255,
            blue: CGFloat(style.color.b) / 255,
            alpha: 1
        ).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
    }

    override func loadView() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = .init(top: 16, left: 16, bottom: 16, right: 16)

        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        let title = NSTextField(labelWithString: (selected ? "所选" : "新建") + kind.displayName)
        title.font = .systemFont(ofSize: 13.5, weight: .semibold)
        header.addArrangedSubview(title)

        if kind != .mosaic && kind != .highlight {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            header.addArrangedSubview(spacer)

            swatch.boxType = .custom
            swatch.cornerRadius = 6
            swatch.borderWidth = 1
            swatch.borderColor = .separatorColor
            swatch.widthAnchor.constraint(equalToConstant: 22).isActive = true
            swatch.heightAnchor.constraint(equalToConstant: 16).isActive = true
            colorCode.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
            colorCode.textColor = .secondaryLabelColor
            header.addArrangedSubview(swatch)
            header.addArrangedSubview(colorCode)
        }
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalToConstant: 236).isActive = true

        if kind != .mosaic && kind != .highlight {
            var swatchRow = NSStackView()
            for (index, preset) in presets.enumerated() {
                if index.isMultiple(of: 9) {
                    swatchRow = NSStackView()
                    swatchRow.orientation = .horizontal
                    swatchRow.alignment = .centerY
                    swatchRow.spacing = 6
                    stack.addArrangedSubview(swatchRow)
                }
                let button = NSButton(title: "", target: self, action: #selector(pickPreset(_:)))
                button.isBordered = false
                button.wantsLayer = true
                button.tag = index
                button.toolTip = preset.hex
                button.setAccessibilityLabel("标注颜色 " + preset.hex)
                button.layer?.cornerRadius = 10
                button.layer?.backgroundColor = preset.cgColor
                button.layer?.borderWidth = 1.5
                button.layer?.borderColor = NSColor.separatorColor.cgColor
                button.translatesAutoresizingMaskIntoConstraints = false
                button.widthAnchor.constraint(equalToConstant: 20).isActive = true
                button.heightAnchor.constraint(equalToConstant: 20).isActive = true
                presetButtons.append((preset, button))
                swatchRow.addArrangedSubview(button)
            }

            let sep = NSBox()
            sep.boxType = .separator
            sep.translatesAutoresizingMaskIntoConstraints = false
            sep.widthAnchor.constraint(equalToConstant: 236).isActive = true
            stack.addArrangedSubview(sep)

            add(.hue, "色相", hue * 360, 0...360, to: stack)
            add(.saturation, "饱和度", saturation * 100, 0...100, to: stack)
            add(.brightness, "明度", brightness * 100, 0...100, to: stack)
        }
        if kind != .mosaic {
            add(.opacity, kind == .highlight ? "外围遮罩" : "不透明度", style.opacity * 100, 0...100, to: stack)
        }
        switch kind {
        case .mosaic: add(.size, "像素块", style.size, 2...64, to: stack)
        case .step: add(.size, "编号直径", style.size, 16...96, to: stack)
        case .text, .note: add(.size, "字号", style.size, 8...72, to: stack)
        case .arrow, .rect, .pen, .marker: add(.size, "线宽", style.size, 1...64, to: stack)
        default: break
        }
        refreshSwatch()
        view = stack
        preferredContentSize = stack.fittingSize
    }

    private func add(_ attr: Attribute, _ title: String, _ value: CGFloat, _ range: ClosedRange<Double>, to stack: NSStackView) {
        let slider = StyleSlider(
            value: value,
            minValue: range.lowerBound,
            maxValue: range.upperBound,
            target: self,
            action: #selector(adjust(_:))
        )
        slider.tag = attr.rawValue
        slider.isContinuous = true
        slider.controlSize = .small
        slider.setAccessibilityLabel(title)
        slider.finish = { [weak self] in
            guard let self else { return }
            self.apply(self.style, true)
        }
        sliders[attr] = slider

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .secondaryLabelColor
        let number = NSTextField(labelWithString: formatted(attr, value))
        number.alignment = .right
        number.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        values[attr.rawValue] = number
        label.widthAnchor.constraint(equalToConstant: 54).isActive = true
        number.widthAnchor.constraint(equalToConstant: 44).isActive = true
        slider.widthAnchor.constraint(equalToConstant: 128).isActive = true
        let row = NSStackView(views: [label, slider, number])
        row.spacing = 5
        row.alignment = .centerY
        stack.addArrangedSubview(row)
    }

    private func formatted(_ attr: Attribute, _ value: Double) -> String {
        let unit = attr == .size ? " px" : attr == .hue ? "°" : "%"
        return String(Int(value.rounded())) + unit
    }

    @objc private func pickPreset(_ sender: NSButton) {
        guard presets.indices.contains(sender.tag) else { return }
        let chosen = presets[sender.tag]
        style.color = EtchColor(r: chosen.r, g: chosen.g, b: chosen.b, a: style.color.a)
        syncHSBFromColor()
        sliders[.hue]?.doubleValue = hue * 360
        sliders[.saturation]?.doubleValue = saturation * 100
        sliders[.brightness]?.doubleValue = brightness * 100
        values[Attribute.hue.rawValue]?.stringValue = formatted(.hue, hue * 360)
        values[Attribute.saturation.rawValue]?.stringValue = formatted(.saturation, saturation * 100)
        values[Attribute.brightness.rawValue]?.stringValue = formatted(.brightness, brightness * 100)
        refreshSwatch()
        apply(style, true)
    }

    @objc private func adjust(_ sender: StyleSlider) {
        guard let attr = Attribute(rawValue: sender.tag) else { return }
        let value = sender.doubleValue.rounded()
        switch attr {
        case .opacity: style.opacity = value / 100
        case .size: style.size = value
        case .hue, .saturation, .brightness:
            if attr == .hue { hue = value / 360 }
            if attr == .saturation { saturation = value / 100 }
            if attr == .brightness { brightness = value / 100 }
            let rgb = NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
                .usingColorSpace(.sRGB)
                ?? NSColor(
                    srgbRed: CGFloat(style.color.r) / 255,
                    green: CGFloat(style.color.g) / 255,
                    blue: CGFloat(style.color.b) / 255,
                    alpha: 1
                )
            style.color = EtchColor(
                r: UInt8((rgb.redComponent * 255).rounded()),
                g: UInt8((rgb.greenComponent * 255).rounded()),
                b: UInt8((rgb.blueComponent * 255).rounded()),
                a: style.color.a
            )
        }
        values[attr.rawValue]?.stringValue = formatted(attr, value)
        refreshSwatch()
        apply(style, !sender.trackingMouse)
    }

    private func refreshSwatch() {
        colorCode.stringValue = style.color.hex
        swatch.fillColor = NSColor(cgColor: style.color.cgColor)?.withAlphaComponent(style.opacity) ?? .clear
        for (preset, button) in presetButtons {
            let active = preset.r == style.color.r && preset.g == style.color.g && preset.b == style.color.b
            button.layer?.borderWidth = active ? 2.5 : 1
            button.layer?.borderColor = active
                ? NSColor.controlAccentColor.cgColor
                : NSColor.separatorColor.cgColor
        }
    }
}
