import Foundation

enum EditorOutputAction: Sendable {
    case copy
    case save(directory: String)
    case pin
    case recognizeText

    var failureMessage: String {
        switch self {
        case .copy: "无法复制图片，请重试。"
        case .save: "无法保存截图，请检查保存位置和可用空间。"
        case .pin: "无法钉图，请重试。"
        case .recognizeText: "无法识别文字，请重试。"
        }
    }

    var progressMessage: String {
        switch self {
        case .copy: "正在复制…"
        case .save: "正在保存截图…"
        case .pin: "正在钉图…"
        case .recognizeText: "正在识别文字…"
        }
    }
}

enum EditorOutput: Sendable {
    enum Delivery: Sendable {
        case copy(EtchImage, NativePasteboardPayload)
        case save(ImageExport.PendingPNG)
        case pin(EtchImage)

        func discard() {
            if case .save(let png) = self { png.discard() }
        }
    }

    case image(Delivery, Result<HistoryStore.PreparedEntry, Error>)
    case text(String?)

    static func prepare(
        _ action: EditorOutputAction, source: EtchImage, document: AnnotationDocument,
        historyDirectory: URL, recognizeText: (EtchImage) throws -> String?
    ) throws -> Self {
        try Task.checkCancellation()
        let image = try AnnotationRenderer.rasterize(image: source, document: document)
        try Task.checkCancellation()
        let delivery: Delivery
        let writeArchivePNG: ((URL) throws -> Void)?
        switch action {
        case .copy:
            let payload = try NativeImage.makePasteboardPayload(image)
            delivery = .copy(image, payload)
            writeArchivePNG = { try payload.png.write(to: $0) }
        case .save(let directory):
            let png = try ImageExport.prepare(image, in: directory)
            delivery = .save(png)
            writeArchivePNG = { try FileManager.default.copyItem(at: png.temporaryURL, to: $0) }
        case .pin:
            delivery = .pin(image)
            writeArchivePNG = nil
        case .recognizeText:
            let result = try recognizeText(image)
            try Task.checkCancellation()
            return .text(result)
        }

        var archive: Result<HistoryStore.PreparedEntry, Error>?
        do {
            try Task.checkCancellation()
            let prepared = Result {
                try HistoryStore.prepare(image, in: historyDirectory, writeImage: writeArchivePNG)
            }
            archive = prepared
            try Task.checkCancellation()
            return .image(delivery, prepared)
        } catch {
            delivery.discard()
            if case .some(.success(let prepared)) = archive { prepared.discard() }
            throw error
        }
    }

    func discard() {
        if case .image(let delivery, let archive) = self {
            delivery.discard()
            if case .success(let prepared) = archive { prepared.discard() }
        }
    }
}
