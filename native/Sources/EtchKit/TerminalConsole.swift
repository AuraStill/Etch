import SwiftUI

enum Abyss {
    static let mint = Color(nsColor: EtchDesign.mint)
    static let pale = Color(red: 0.73, green: 1, blue: 0.85)
    static let black = Color(red: 0.02, green: 0.039, blue: 0.035)
    static let dim = Color(red: 0.67, green: 0.74, blue: 0.70)
    static let mark = AbyssArt.image("mark")
}

struct CommandButton: View {
    let mode: CaptureCommand
    let shortcut: String
    let highlighted: Bool
    let animated: Bool
    let action: () -> Void
    @FocusState private var focused: Bool
    let onFocus: (Bool) -> Void

    var body: some View {
        let main = mode == .area
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                mode.icon.view(21)
                    .frame(width: 22).foregroundStyle(main ? Color(red: 0.02, green: 0.13, blue: 0.07) : Abyss.mint)
                Text(mode.title).font(.system(size: main ? 15 : 14, weight: main ? .semibold : .medium))
                    .lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
                Text(shortcut)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .padding(.horizontal, 5).frame(minWidth: 21, minHeight: 21)
                    .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.2), lineWidth: 0.8))
                    .opacity(0.8)
            }
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(main ? Color(red: 0.02, green: 0.13, blue: 0.07) : .white)
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LinearGradient(colors: main
                ? [Color(red: 0.58, green: 1, blue: 0.75), Abyss.mint]
                : [Color(red: 0.07, green: 0.103, blue: 0.087), Color(red: 0.058, green: 0.09, blue: 0.073)],
                startPoint: .leading, endPoint: .trailing), in: shape)
            .overlay(shape.strokeBorder(highlighted ? Abyss.mint : .white.opacity(0.11), lineWidth: 1))
            .shadow(color: Abyss.mint.opacity(highlighted ? 0.19 : (main ? 0.07 : 0)), radius: 9)
            .contentShape(shape)
        }
        .buttonStyle(EtchCardStyle(animated: animated))
        .keyboardShortcut(mode.key, modifiers: [])
        .focused($focused)
        .onChange(of: focused, perform: onFocus)
        .offset(x: highlighted && animated ? 2 : 0)
        .animation(animated ? .easeOut(duration: 0.18) : nil, value: highlighted)
        .accessibilityLabel(mode.title)
        .accessibilityHint(shortcut)
    }
}

/// Animate a pre-typeset strip and the visible width of one command. The compositor
/// advances both animations without timers, per-character layout or SwiftUI ticks.
struct TerminalConsole: NSViewRepresentable {
    let mode: CaptureCommand?
    let animated: Bool
    let selection: CGRect?
    let completed: Bool

    func makeNSView(context: Context) -> TerminalSurface { TerminalSurface() }

    func updateNSView(_ view: TerminalSurface, context: Context) {
        let prompt: String
        if let selection {
            let rect = AbyssRegion.pixels(selection, in: CGSize(width: 960, height: 720))
            prompt = "crop  \(Int(rect.width)) × \(Int(rect.height))"
        } else {
            prompt = completed ? "✓ capture.complete()" : (mode ?? .area).command
        }
        view.display(prompt, animated: animated, typing: selection == nil && !completed)
    }
}

final class TerminalSurface: NSView {
    private static let intro = ["let t = clock.now();", "mesh.update(t);", "render(scene);"]
    private static let batches = [
        ["const t = clock.now();", "let phase = sin(t * 1.52);", "bell.pulse(phase);", "mesh.update(t);", "render(scene);"],
        ["fn drift(t: f32) {", "  let v = field(t);", "  ray.trace(v);", "  points.emit();", "}"],
        ["let uv = coord / size;", "let p = surface(uv);", "light += glow(p);", "frame.draw(p);"],
        ["let area = bounds();", "crop(frame, area);", "preview.draw();"] + intro
    ]
    private let viewport = CALayer()
    private let fade = CAGradientLayer()
    private let strip = CALayer()
    private let reveal = CALayer()
    private let prompt = CATextLayer()
    private let caret = CALayer()
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private var command = ""
    private var animated = false
    private var typing = false
    private var lastSize = CGSize.zero

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        viewport.masksToBounds = true
        fade.colors = [0.4, 0.92].map { NSColor.white.withAlphaComponent($0).cgColor }
        viewport.mask = fade
        viewport.addSublayer(strip)
        layer?.addSublayer(viewport)
        reveal.addSublayer(prompt)
        layer?.addSublayer(reveal)
        layer?.addSublayer(caret)
        reveal.anchorPoint = .zero
        reveal.masksToBounds = true
        caret.backgroundColor = NSColor(Abyss.mint).cgColor
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        lastSize = .zero
        needsLayout = true
    }

    func display(_ text: String, animated: Bool, typing: Bool) {
        guard text != command || animated != self.animated || typing != self.typing else { return }
        if animated != self.animated { lastSize = .zero }
        if !animated {
            // Hidden views can defer layout until they are ordered in again.
            strip.removeAllAnimations()
            reveal.removeAllAnimations()
            caret.removeAllAnimations()
        }
        self.animated = animated
        self.typing = typing
        command = text
        needsLayout = true
    }

    private func setText(_ text: String, on target: CATextLayer, color: Color) {
        target.contentsScale = window?.backingScaleFactor ?? 2
        target.string = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor(color)
        ])
    }

    override func layout() {
        super.layout()
        guard !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let step = bounds.height / 4
        if lastSize != bounds.size {
            rebuildStrip(step: step)
            lastSize = bounds.size
        }
        let text = "❯ " + command
        setText(text, on: prompt, color: Abyss.pale)
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        reveal.frame = CGRect(x: 0, y: step * 3.5 - 7.5, width: width, height: 16)
        prompt.frame = reveal.bounds
        caret.frame = CGRect(x: width + 3, y: step * 3.5 - 7, width: 7, height: 14)
        reveal.removeAllAnimations()
        caret.removeAllAnimations()
        guard animated else { return }
        let blink = CAKeyframeAnimation(keyPath: "opacity")
        blink.values = [1, 0.1, 1]
        blink.keyTimes = [0, 0.62, 1]
        blink.calculationMode = .discrete
        blink.duration = 1.12
        blink.repeatCount = .infinity
        caret.add(blink, forKey: "blink")
        guard typing, !command.isEmpty else { return }
        let cell = ("0" as NSString).size(withAttributes: [.font: font]).width
        let advances = (0...command.count).map { width - CGFloat($0) * cell }.reversed()
        let stop = 0.18
        let times = (0...command.count).map { NSNumber(value: stop * Double($0) / Double(command.count)) }
        for (target, key) in [(reveal, "bounds.size.width"), (caret, "position.x")] {
            let type = CAKeyframeAnimation(keyPath: key)
            let offset = target === caret ? caret.position.x - width : 0
            type.values = advances.map { $0 + offset } + [width + offset]
            type.keyTimes = times + [1]
            type.calculationMode = .discrete
            type.duration = 3.6
            type.repeatCount = .infinity
            target.add(type, forKey: "type")
        }
    }

    private func rebuildStrip(step: CGFloat) {
        strip.removeAllAnimations()
        strip.sublayers = nil
        viewport.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 3 * step)
        fade.frame = viewport.bounds
        strip.frame = viewport.bounds
        let batches = animated ? Self.batches : []
        let lines = Self.intro + batches.flatMap { $0 }
        for (index, line) in lines.enumerated() {
            let row = CATextLayer()
            setText(line, on: row, color: Abyss.mint)
            row.frame = CGRect(x: 0, y: (CGFloat(index) + 0.5) * step - 7.5, width: bounds.width, height: 16)
            strip.addSublayer(row)
        }
        guard animated else { return }
        var times = [0.0], offsets: [CGFloat] = [0]
        for (group, batch) in batches.enumerated() {
            for line in batch.indices {
                let start = Double(group) * 3.6 + 0.75 + Double(line) * 0.2
                times.append(contentsOf: [start, start + 0.14])
                let y = offsets.last ?? 0
                offsets.append(contentsOf: [y, y - step])
            }
        }
        let roll = CAKeyframeAnimation(keyPath: "transform.translation.y")
        roll.duration = Double(batches.count) * 3.6
        roll.keyTimes = times.map { NSNumber(value: $0 / roll.duration) } + [1]
        roll.values = offsets + [-CGFloat(lines.count - 3) * step]
        roll.repeatCount = .infinity
        strip.add(roll, forKey: "roll")
    }
}
