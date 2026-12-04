import ClipCore
import CoreGraphics
import Foundation
import ImageIO
import Vision

public final class VisionOCRWorker: OCRServiceProtocol, @unchecked Sendable {
    private let storage: any ClipStorageProtocol
    private let queue = DispatchQueue(label: "com.clio.enrichment.ocr", qos: .utility)
    public var onOCRCompleted: (@Sendable (String, String) -> Void)?

    public init(storage: any ClipStorageProtocol) {
        self.storage = storage
    }

    public func enqueueOCR(for item: ClipItem, imageData: Data) {
        let itemID = item.id
        queue.async { [weak self] in
            guard let self else { return }
            guard let recognized = Self.recognizeText(from: imageData),
                  !recognized.isEmpty else {
                return
            }
            do {
                try self.storage.updateOCRText(itemID: itemID, ocrText: recognized)
                self.onOCRCompleted?(itemID, recognized)
            } catch {
                // Ignore transient DB errors for background OCR
            }
        }
    }

    public static func recognizeText(from imageData: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results, !observations.isEmpty else {
            return nil
        }

        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
}
