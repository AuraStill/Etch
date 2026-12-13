import AppKit
import Foundation

final class AnnotationTextView: NSTextView {
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSave: (() -> Void)?
    var onAdjustFontSize: ((CGFloat) -> Void)?
    var onResetFontSize: (() -> Void)?
    var placeholder = "输入文字…"

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 16),
            .foregroundColor: (textColor ?? .labelColor).withAlphaComponent(0.55),
            .paragraphStyle: paragraph,
        ]
        let originX = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        let originY = textContainerInset.height
        let drawRect = CGRect(
            x: originX,
            y: originY,
            width: max(0, bounds.width - originX * 2),
            height: max(0, bounds.height - originY * 2)
        )
        NSString(string: placeholder).draw(
            with: drawRect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attributes
        )
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            // If an IME composition is active, let Escape cancel the composition first.
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            onCancel?()
            return
        }
        if event.modifierFlags.contains(.command) {
            if event.keyCode == 36 || event.keyCode == 76 {
                onFinish?()
                return
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "s":
                onSave?()
                return
            case "=", "+":
                onAdjustFontSize?(2)
                return
            case "-":
                onAdjustFontSize?(-2)
                return
            case "0":
                onResetFontSize?()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }
}

/// Non-focus-stealing button so clicking A− / A+ keeps the text caret active.
private final class InlineFormatButton: EtchActionButton {
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point)
    }
}

/// Compact frosted glass pill shown above/below a Note or Text box during live editing.
final class InlineTextFormatBar: EtchPanelView {
    var onDecreaseSize: (() -> Void)?
    var onIncreaseSize: (() -> Void)?
    var onResetSize: (() -> Void)?
    var onDone: (() -> Void)?

    private let sizeLabel = NSTextField(labelWithString: "19px")

    init(frame: NSRect) {
        super.init(frame: frame, withinWindow: true, radius: 11)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let minus = makeButton(title: "A−", help: "缩小字号（⌘−）", action: #selector(handleDecrease))
        let plus = makeButton(title: "A+", help: "增大字号（⌘+）", action: #selector(handleIncrease))

        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sizeLabel.textColor = .labelColor
        sizeLabel.alignment = .center
        sizeLabel.toolTip = "点击恢复默认字号（⌘0）"
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false
        sizeLabel.widthAnchor.constraint(equalToConstant: 36).isActive = true
        let resetClick = NSClickGestureRecognizer(target: self, action: #selector(handleReset))
        sizeLabel.addGestureRecognizer(resetClick)

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
        divider.heightAnchor.constraint(equalToConstant: 14).isActive = true

        let done = makeButton(title: "完成", help: "完成编辑（⌘↩）", action: #selector(handleDone), accented: true)

        [minus, sizeLabel, plus, divider, done].forEach(stack.addArrangedSubview)
        // Measure before attaching the stack to the initially zero-sized
        // bar. Its autoresizing mask otherwise conflicts with button sizes.
        setFrameSize(stack.fittingSize)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(fontSize: CGFloat) {
        sizeLabel.stringValue = "\(Int(fontSize.rounded()))px"
    }

    func position(around targetFrame: CGRect, in containerBounds: CGRect) {
        let size = frame.size
        let margin: CGFloat = 8
        let gap: CGFloat = 6
        var y = targetFrame.minY - size.height - gap
        if y < margin {
            y = targetFrame.maxY + gap
        }
        if y + size.height > containerBounds.maxY - margin {
            y = max(margin, containerBounds.maxY - size.height - margin)
        }
        let x = min(
            max(margin, targetFrame.minX),
            max(margin, containerBounds.maxX - size.width - margin)
        )
        frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func makeButton(
        title: String,
        help: String,
        action: Selector,
        accented: Bool = false
    ) -> NSButton {
        let button = InlineFormatButton(title: title, target: self, action: action)
        button.refusesFirstResponder = true
        button.isBordered = false
        button.wantsLayer = true
        button.font = .systemFont(ofSize: 11, weight: .semibold)
        button.style = accented ? .primary : .secondary
        button.toolTip = help
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: accented ? 40 : 28).isActive = true
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return button
    }

    @objc private func handleDecrease() { onDecreaseSize?() }
    @objc private func handleIncrease() { onIncreaseSize?() }
    @objc private func handleReset() { onResetSize?() }
    @objc private func handleDone() { onDone?() }
}
