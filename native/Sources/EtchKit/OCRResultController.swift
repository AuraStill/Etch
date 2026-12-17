import AppKit

final class OCRResultController: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    var onClose: (() -> Void)?
    private weak var textView: NSTextView?
    private weak var copyButton: NSButton?
    private let copyRecognizedText: (String) throws -> Void

    init(text: String, copy copyAction: @escaping (String) throws -> Void) {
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
            self.textView = textView
            textView.isEditable = true
            textView.isRichText = false
            textView.isAutomaticQuoteSubstitutionEnabled = false
            textView.isAutomaticDashSubstitutionEnabled = false
            textView.isAutomaticSpellingCorrectionEnabled = false
            textView.allowsUndo = true
            textView.delegate = self
            textView.font = .systemFont(ofSize: 14)
            textView.textContainerInset = NSSize(width: 14, height: 12)
        }

        let copy = NSButton(title: "复制文字", target: self, action: #selector(copyOCRText))
        self.copyButton = copy
        copy.bezelStyle = .rounded
        copy.image = EtchIcon.copy.image(15)
        copy.imagePosition = .imageLeft
        copy.bezelColor = EtchDesign.primaryFill
        copy.keyEquivalent = "\r"
        copy.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(scroll)
        content.addSubview(copy)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: copy.topAnchor, constant: -12),
            copy.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            copy.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
        panel.initialFirstResponder = textView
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

    func textDidChange(_ notification: Notification) { refreshCopyButton() }
    func textViewDidChangeSelection(_ notification: Notification) { refreshCopyButton() }

    private func refreshCopyButton() {
        guard let textView else { return }
        copyButton?.image = EtchIcon.copy.image(15)
        copyButton?.isEnabled = !textView.string.isEmpty
        copyButton?.title = textView.selectedRange().length == 0 ? "复制文字" : "复制所选"
    }

    @objc private func copyOCRText(_ sender: NSButton) {
        guard let textView else { return }
        let range = textView.selectedRange()
        let value = range.length > 0 ? (textView.string as NSString).substring(with: range) : textView.string
        do {
            try copyRecognizedText(value)
            sender.image = EtchIcon.check.image(15)
            sender.title = "已复制"
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法复制文字，请重试。"
            if let window { alert.beginSheetModal(for: window) }
        }
    }
}
