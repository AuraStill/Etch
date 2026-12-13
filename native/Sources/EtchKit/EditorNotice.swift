import AppKit

/// Feedback must not intercept drawing gestures or consume keyboard focus.
final class EditorNotice: EtchPanelView {
    init(message: String, error: Bool, busy: Bool) {
        super.init(withinWindow: true, radius: 14)
        translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: EtchDesign.caption, weight: .medium)
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byTruncatingTail
        let icon = NSImageView()
        let symbol = error ? "exclamationmark.triangle.fill" : (busy ? "hourglass" : "info.circle.fill")
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = error ? .systemRed : .controlAccentColor
        let row = NSStackView(views: [icon, label])
        row.spacing = 7
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        setAccessibilityLabel(message)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func present(in content: NSView, above toolbar: NSView) {
        content.addSubview(self)
        NSLayoutConstraint.activate([
            centerXAnchor.constraint(equalTo: content.centerXAnchor),
            bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -14),
            widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -40),
        ])
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = EtchDesign.transition
            animator().alphaValue = 1
        }
    }
}
