import Foundation

public struct PreviewMetadata: Codable, Sendable, Equatable {
    public var charCount: Int?
    public var lineCount: Int?
    public var imageWidth: Int?
    public var imageHeight: Int?
    public var imageByteSize: Int64?
    public var imageFormat: String?
    public var colorHex: String?
    public var colorRGB: String?
    public var linkURL: String?
    public var linkDomain: String?
    public var linkTitle: String?
    public var linkThumbnailPath: String?
    public var linkFaviconPath: String?
    public var filePaths: [String]?
    public var fileCount: Int?
    public var fileReferenceOnly: Bool?
    public var sourceAccentHex: String?
    public var customTitle: String?
    public var imagePixelHash: String?

    public init(
        charCount: Int? = nil,
        lineCount: Int? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        imageByteSize: Int64? = nil,
        imageFormat: String? = nil,
        colorHex: String? = nil,
        colorRGB: String? = nil,
        linkURL: String? = nil,
        linkDomain: String? = nil,
        linkTitle: String? = nil,
        linkThumbnailPath: String? = nil,
        linkFaviconPath: String? = nil,
        filePaths: [String]? = nil,
        fileCount: Int? = nil,
        sourceAccentHex: String? = nil,
        customTitle: String? = nil,
        imagePixelHash: String? = nil
    ) {
        self.charCount = charCount
        self.lineCount = lineCount
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.imageByteSize = imageByteSize
        self.imageFormat = imageFormat
        self.colorHex = colorHex
        self.colorRGB = colorRGB
        self.linkURL = linkURL
        self.linkDomain = linkDomain
        self.linkTitle = linkTitle
        self.linkThumbnailPath = linkThumbnailPath
        self.linkFaviconPath = linkFaviconPath
        self.filePaths = filePaths
        self.fileCount = fileCount
        self.sourceAccentHex = sourceAccentHex
        self.customTitle = customTitle
        self.imagePixelHash = imagePixelHash
    }

    public func toJSONString() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func fromJSONString(_ json: String?) -> PreviewMetadata {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(PreviewMetadata.self, from: data) else {
            return PreviewMetadata()
        }
        return decoded
    }
}

public struct ClipItem: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: String
    public var contentHash: String
    public var contentType: ContentType
    public var title: String
    public var plainText: String?
    public var ocrText: String?
    public var sourceBundleID: String?
    public var sourceAppName: String?
    public var previewMetaJSON: String?
    public var thumbnailPath: String?
    public var byteSize: Int64
    public var createdAt: TimeInterval
    public var lastCopiedAt: TimeInterval
    public var duplicateCount: Int

    public init(
        id: String = UUID().uuidString,
        contentHash: String,
        contentType: ContentType,
        title: String,
        plainText: String? = nil,
        ocrText: String? = nil,
        sourceBundleID: String? = nil,
        sourceAppName: String? = nil,
        previewMetaJSON: String? = nil,
        thumbnailPath: String? = nil,
        byteSize: Int64,
        createdAt: TimeInterval = Date().timeIntervalSince1970,
        lastCopiedAt: TimeInterval = Date().timeIntervalSince1970,
        duplicateCount: Int = 0
    ) {
        self.id = id
        self.contentHash = contentHash
        self.contentType = contentType
        self.title = title
        self.plainText = plainText
        self.ocrText = ocrText
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        self.previewMetaJSON = previewMetaJSON
        self.thumbnailPath = thumbnailPath
        self.byteSize = byteSize
        self.createdAt = createdAt
        self.lastCopiedAt = lastCopiedAt
        self.duplicateCount = duplicateCount
    }

    public var previewMeta: PreviewMetadata {
        PreviewMetadata.fromJSONString(previewMetaJSON)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

public struct ClipRepresentation: Identifiable, Codable, Sendable, Equatable {
    public var id: Int64?
    public var itemID: String
    public var uti: String
    public var inlineData: Data?
    public var blobHash: String?
    public var byteSize: Int64

    public init(
        id: Int64? = nil,
        itemID: String,
        uti: String,
        inlineData: Data? = nil,
        blobHash: String? = nil,
        byteSize: Int64
    ) {
        self.id = id
        self.itemID = itemID
        self.uti = uti
        self.inlineData = inlineData
        self.blobHash = blobHash
        self.byteSize = byteSize
    }
}

public struct ClipRepresentationInput: Sendable, Equatable {
    public let uti: String
    public let data: Data

    public init(uti: String, data: Data) {
        self.uti = uti
        self.data = data
    }
}

public struct NewClipPayload: Sendable {
    public let contentHash: String
    public let dedupKey: String?
    public let contentType: ContentType
    public let title: String
    public let plainText: String?
    public let sourceBundleID: String?
    public let sourceAppName: String?
    public let previewMeta: PreviewMetadata
    public let representations: [ClipRepresentationInput]
    public let imageDataForThumbnail: Data?
    public let timestamp: TimeInterval

    public init(
        contentHash: String,
        dedupKey: String? = nil,
        contentType: ContentType,
        title: String,
        plainText: String? = nil,
        sourceBundleID: String? = nil,
        sourceAppName: String? = nil,
        previewMeta: PreviewMetadata = PreviewMetadata(),
        representations: [ClipRepresentationInput],
        imageDataForThumbnail: Data? = nil,
        timestamp: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.contentHash = contentHash
        self.dedupKey = dedupKey
        self.contentType = contentType
        self.title = title
        self.plainText = plainText
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        self.previewMeta = previewMeta
        self.representations = representations
        self.imageDataForThumbnail = imageDataForThumbnail
        self.timestamp = timestamp
    }
}

public struct Pinboard: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: String
    public var name: String
    public var colorHex: String
    public var sortOrder: Int
    public var createdAt: TimeInterval

    public init(
        id: String = UUID().uuidString,
        name: String,
        colorHex: String = "#007AFF",
        sortOrder: Int = 0,
        createdAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.sortOrder = sortOrder
        self.createdAt = createdAt
    }
}

public struct PinboardItem: Codable, Sendable, Equatable {
    public var pinboardID: String
    public var itemID: String
    public var sortOrder: Int
    public var pinnedAt: TimeInterval

    public init(
        pinboardID: String,
        itemID: String,
        sortOrder: Int = 0,
        pinnedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.pinboardID = pinboardID
        self.itemID = itemID
        self.sortOrder = sortOrder
        self.pinnedAt = pinnedAt
    }
}

public struct StorageStats: Sendable, Equatable {
    public let itemCount: Int
    public let pinboardCount: Int
    public var mainBytes: Int64 = 0
    public var logBytes: Int64 = 0
    public var thumbnailsBytes: Int64 = 0
    public var imageBytes: Int64 = 0
    public var textBytes: Int64 = 0
    public var richTextBytes: Int64 = 0
    public var otherBytes: Int64 = 0

    public var databaseBytes: Int64 { mainBytes + logBytes }
    public var blobsBytes: Int64 { imageBytes + textBytes + richTextBytes + otherBytes }
    public var totalBytes: Int64 { databaseBytes + blobsBytes + thumbnailsBytes }

    public init(itemCount: Int, pinboardCount: Int) {
        self.itemCount = itemCount
        self.pinboardCount = pinboardCount
    }
}
