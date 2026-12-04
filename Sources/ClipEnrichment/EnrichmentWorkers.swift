import ClipCore
import Foundation

/// Phase 2 placeholder for local Apple Vision OCR pipeline.
public final class NoOpOCRWorker: OCRServiceProtocol, Sendable {
    public init() {}
    public func enqueueOCR(for item: ClipItem, imageData: Data) {
        // Implemented in Phase 2 (Vision VNRecognizeTextRequest)
    }
}

/// Phase 2 placeholder for asynchronous URL OpenGraph & Favicon fetcher.
public final class NoOpLinkMetadataWorker: LinkMetadataServiceProtocol, Sendable {
    public init() {}
    public func enqueueLinkMetadata(for item: ClipItem, url: URL) {
        // Implemented in Phase 2 (LinkPresentation / OG metadata)
    }
}
