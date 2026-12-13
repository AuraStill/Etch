import AppKit

final class OCRResultController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    private let text: String
    private let copyRecognizedText: (String) throws -> Void

    init(text: String, copy copyAction: @escaping (String) throws -> Void) {
        self.text = text
        copyRecognizedText = copyAction
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: panel)
        panel.minSize = NSSize(width: 320, height: 220)
        panel.title = "识别文字"
        panel.titlebarAppearsTransparent = true
        panel.hidesOnDeactivate = false

        let content = NSVisualEffectView()
        content.material = .underWindowBackground
        content.blendingMode = .behindWindow
        content.state = .active

        let scroll = NSTextView.scrollableTextView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        if let textView = scroll.documentView as? NSTextView {
            textView.string = text
            textView.isEditable = false
            textView.font = .systemFont(ofSize: 14)
            textView.textContainerInset = NSSize(width: 14, height: 12)
        }

        let countLabel = NSTextField(labelWithString: "共 \(text.count) 个字符")
        countLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        let copy = NSButton(title: "复制文字", target: self, action: #selector(copyOCRText))
        copy.bezelStyle = .rounded
        copy.bezelColor = .controlAccentColor
        copy.keyEquivalent = "\r"
        copy.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(scroll)
        content.addSubview(countLabel)
        content.addSubview(copy)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: copy.topAnchor, constant: -12),
            countLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            countLabel.centerYAnchor.constraint(equalTo: copy.centerYAnchor),
            copy.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            copy.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        if let window { EtchDesign.reveal(window, activate: true) }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    @objc private func copyOCRText(_ sender: NSButton) {
        do {
            try copyRecognizedText(text)
            sender.title = "已复制"
        } catch {
            let alert = NSAlert(error: error)
            if let window { alert.beginSheetModal(for: window) }
        }
    }
}
