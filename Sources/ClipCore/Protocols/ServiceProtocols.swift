import Foundation

public struct UpsertResult: Sendable, Equatable {
    public let item: ClipItem
    public let wasDeduplicated: Bool

    public init(item: ClipItem, wasDeduplicated: Bool) {
        self.item = item
        self.wasDeduplicated = wasDeduplicated
    }
}

public struct GCReport: Sendable, Equatable {
    public let deletedItemCount: Int
    public let deletedBlobCount: Int
    public let deletedThumbnailCount: Int

    public init(deletedItemCount: Int, deletedBlobCount: Int, deletedThumbnailCount: Int) {
        self.deletedItemCount = deletedItemCount
        self.deletedBlobCount = deletedBlobCount
        self.deletedThumbnailCount = deletedThumbnailCount
    }
}

public struct StorageCompactionReport: Sendable, Equatable {
    public let convertedTIFFCount: Int
    public let removedDuplicateRepCount: Int
    public let compressedBlobCount: Int
    public let savedBytes: Int64

    public init(
        convertedTIFFCount: Int = 0,
        removedDuplicateRepCount: Int = 0,
        compressedBlobCount: Int = 0,
        savedBytes: Int64 = 0
    ) {
        self.convertedTIFFCount = convertedTIFFCount
        self.removedDuplicateRepCount = removedDuplicateRepCount
        self.compressedBlobCount = compressedBlobCount
        self.savedBytes = savedBytes
    }
}

public struct BackupImportReport: Sendable, Equatable {
    public let importedItems: Int
    public let importedPinboards: Int

    public init(importedItems: Int, importedPinboards: Int) {
        self.importedItems = importedItems
        self.importedPinboards = importedPinboards
    }
}

public enum PasteMode: Sendable, Equatable {
    case originalFormat
    case plainText
}

public enum PasteResult: Sendable, Equatable {
    case pasted
    case copiedOnlyAccessibilityDenied
    case copiedOnly
    case failed(String)
}

public protocol ClipStorageProtocol: Sendable {
    func upsertClip(_ payload: NewClipPayload) throws -> UpsertResult
    func upsertClip(_ payload: NewClipPayload, policy: DeduplicationPolicy) throws -> UpsertResult
    func fetchHistory(limit: Int, offset: Int, contentType: ContentType?) throws -> [ClipItem]
    func searchClips(query: String, contentType: ContentType?, pinboardID: String?, limit: Int) throws -> [ClipItem]
    func searchShelfClips(query: String, contentType: ContentType?, pinboardID: String?, limit: Int) throws -> [ClipItem]
    func fetchClip(id: String) throws -> ClipItem?
    func fetchRepresentations(forItemID itemID: String) throws -> [ClipRepresentation]
    func loadRepresentationData(_ representation: ClipRepresentation) throws -> Data?
    func thumbnailURL(for relativePath: String) -> URL
    func saveThumbnailData(_ data: Data, filename: String) throws -> String
    func touchItem(id: String, at timestamp: TimeInterval) throws
    func deleteItem(id: String) throws
    func clearUnpinnedHistory() throws -> GCReport
    func updateOCRText(itemID: String, ocrText: String) throws
    func updatePlainText(itemID: String, newText: String) throws
    func updateCustomTitle(itemID: String, customTitle: String?) throws
    func updateLinkMetadata(itemID: String, title: String?, previewMeta: PreviewMetadata) throws

    // Pinboards
    func fetchPinboards() throws -> [Pinboard]
    func createPinboard(name: String, colorHex: String) throws -> Pinboard
    func updatePinboard(id: String, name: String, colorHex: String) throws
    func reorderPinboards(orderedIDs: [String]) throws
    func deletePinboard(id: String) throws
    func addItem(_ itemID: String, toPinboard pinboardID: String) throws
    func removeItem(_ itemID: String, fromPinboard pinboardID: String) throws
    func pinboardIDs(forItemID itemID: String) throws -> Set<String>
    func pinboardIDsByItemID(forItemIDs itemIDs: [String]) throws -> [String: Set<String>]
    func fetchItems(inPinboard pinboardID: String, contentType: ContentType?, limit: Int, offset: Int) throws -> [ClipItem]

    // Deduplication Management
    func rebuildDedupKeys(policy: DeduplicationPolicy) throws
    func rebuildMissingDedupKeys(policy: DeduplicationPolicy) throws
    func scanDuplicates(policy: DeduplicationPolicy) throws -> DuplicateScanReport
    func mergeDuplicateGroups(_ groups: [DuplicateGroup], keepRicherFormat: Bool) throws -> DuplicateCleanupReport
    func deduplicateHistory(policy: DeduplicationPolicy) throws -> DuplicateCleanupReport
    func deduplicationStats() throws -> DeduplicationStats

    // Retention, Stats & Backup
    func runGarbageCollection(policy: RetentionPolicy, now: TimeInterval) throws -> GCReport
    func compactLegacyStorage() throws -> StorageCompactionReport
    func storageStats() throws -> StorageStats
    func exportBackup(to zipURL: URL) throws
    func importBackup(from zipURL: URL) throws -> BackupImportReport
}

public extension ClipStorageProtocol {
    func searchShelfClips(
        query: String,
        contentType: ContentType?,
        pinboardID: String?,
        limit: Int
    ) throws -> [ClipItem] {
        try searchClips(query: query, contentType: contentType, pinboardID: pinboardID, limit: limit)
    }

    func fetchClip(id: String) throws -> ClipItem? {
        nil
    }

    func rebuildMissingDedupKeys(policy: DeduplicationPolicy) throws {
        try rebuildDedupKeys(policy: policy)
    }
}

/// Phase 2: Local Vision OCR service protocol
public protocol OCRServiceProtocol: Sendable {
    func enqueueOCR(for item: ClipItem, imageData: Data)
}

/// Phase 2: Asynchronous Link OG/Favicon metadata worker protocol
public protocol LinkMetadataServiceProtocol: Sendable {
    func enqueueLinkMetadata(for item: ClipItem, url: URL)
}

/// v2.0 extension point: iCloud / CloudKit sync engine
public protocol SyncEngineProtocol: Sendable {
    func start() async throws
    func stop() async
    func syncNow() async throws
}

/// v2.0 extension point: Local MCP Server bridge
public protocol MCPBridgeProtocol: Sendable {
    func start(port: Int) async throws
    func stop() async
}
