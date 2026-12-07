import CryptoKit
import Foundation

public enum DeduplicationStrategy: String, Codable, Sendable, CaseIterable, Equatable {
    /// Merge duplicate into existing item and move it to the top of history.
    case mergeAndBumpToTop
    /// Merge duplicate into existing item while preserving its original position.
    case mergeKeepPosition
    /// Ignore duplicate copy completely without updating timestamp or content.
    case ignoreDuplicate
    /// Disable deduplication and keep every copied entry.
    case disabled

    public var displayName: String {
        switch self {
        case .mergeAndBumpToTop: return "合并并置顶"
        case .mergeKeepPosition: return "合并保留原位"
        case .ignoreDuplicate: return "忽略重复写入"
        case .disabled: return "关闭去重（保留全部）"
        }
    }

    public var summary: String {
        switch self {
        case .mergeAndBumpToTop: return "合并到已有条目并更新复制时间，使其浮到列表最前"
        case .mergeKeepPosition: return "合并到已有条目，但不改变其在历史中的原有位置"
        case .ignoreDuplicate: return "发现重复内容时静默跳过，不新增也不更新原条目"
        case .disabled: return "不做实时去重，每次复制都保留独立记录"
        }
    }
}

public enum DeduplicationScope: String, Codable, Sendable, CaseIterable, Equatable {
    /// Compare against all historical items.
    case allHistory
    /// Only deduplicate against items copied within the last 24 hours.
    case recent24Hours
    /// Only deduplicate if the immediately preceding clip matches.
    case consecutiveOnly

    public var displayName: String {
        switch self {
        case .allHistory: return "全部历史"
        case .recent24Hours: return "最近 24 小时"
        case .consecutiveOnly: return "仅连续重复"
        }
    }

    public var summary: String {
        switch self {
        case .allHistory: return "与历史库中全部记录比对去重"
        case .recent24Hours: return "仅与最近 24 小时内的记录比对去重"
        case .consecutiveOnly: return "仅当与上一条复制内容相同时才去重"
        }
    }
}

public struct DeduplicationPolicy: Codable, Sendable, Equatable {
    public var strategy: DeduplicationStrategy
    public var scope: DeduplicationScope
    /// Treat plain text / RTF / HTML / code with identical text as duplicates.
    public var mergeAcrossTextFormats: Bool
    /// Normalize CRLF/CR to LF and trim leading/trailing whitespace when comparing text.
    public var ignoreWhitespaceDifferences: Bool
    /// Normalize URLs (host case, default port, trailing slash) and colors (#fff / #FFFFFF / rgb).
    public var normalizeURLsAndColors: Bool
    /// Deduplicate images by decoded pixel fingerprint rather than raw encoded bytes.
    public var deduplicateImagesByPixels: Bool
    /// When merging across formats, upgrade plain text to RTF/HTML if the incoming copy is richer.
    public var keepRicherFormatOnMerge: Bool

    public static let `default` = DeduplicationPolicy()

    public init(
        strategy: DeduplicationStrategy = .mergeAndBumpToTop,
        scope: DeduplicationScope = .allHistory,
        mergeAcrossTextFormats: Bool = true,
        ignoreWhitespaceDifferences: Bool = true,
        normalizeURLsAndColors: Bool = true,
        deduplicateImagesByPixels: Bool = true,
        keepRicherFormatOnMerge: Bool = true
    ) {
        self.strategy = strategy
        self.scope = scope
        self.mergeAcrossTextFormats = mergeAcrossTextFormats
        self.ignoreWhitespaceDifferences = ignoreWhitespaceDifferences
        self.normalizeURLsAndColors = normalizeURLsAndColors
        self.deduplicateImagesByPixels = deduplicateImagesByPixels
        self.keepRicherFormatOnMerge = keepRicherFormatOnMerge
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.strategy = try c.decodeIfPresent(DeduplicationStrategy.self, forKey: .strategy) ?? .mergeAndBumpToTop
        self.scope = try c.decodeIfPresent(DeduplicationScope.self, forKey: .scope) ?? .allHistory
        self.mergeAcrossTextFormats = try c.decodeIfPresent(Bool.self, forKey: .mergeAcrossTextFormats) ?? true
        self.ignoreWhitespaceDifferences = try c.decodeIfPresent(Bool.self, forKey: .ignoreWhitespaceDifferences) ?? true
        self.normalizeURLsAndColors = try c.decodeIfPresent(Bool.self, forKey: .normalizeURLsAndColors) ?? true
        self.deduplicateImagesByPixels = try c.decodeIfPresent(Bool.self, forKey: .deduplicateImagesByPixels) ?? true
        self.keepRicherFormatOnMerge = try c.decodeIfPresent(Bool.self, forKey: .keepRicherFormatOnMerge) ?? true
    }

    public var isEnabled: Bool {
        strategy != .disabled
    }
}

public struct DuplicateGroup: Identifiable, Sendable, Equatable {
    public let id: String
    public let dedupKey: String
    public let primaryItem: ClipItem
    public let duplicateItems: [ClipItem]
    public let reclaimableBytes: Int64

    public var totalCount: Int {
        1 + duplicateItems.count
    }

    public init(
        dedupKey: String,
        primaryItem: ClipItem,
        duplicateItems: [ClipItem],
        reclaimableBytes: Int64
    ) {
        self.id = dedupKey
        self.dedupKey = dedupKey
        self.primaryItem = primaryItem
        self.duplicateItems = duplicateItems
        self.reclaimableBytes = reclaimableBytes
    }
}

public struct DuplicateScanReport: Sendable, Equatable {
    public let groups: [DuplicateGroup]
    public let scannedItemCount: Int

    public var totalDuplicateItemCount: Int {
        groups.reduce(0) { $0 + $1.duplicateItems.count }
    }

    public var totalReclaimableBytes: Int64 {
        groups.reduce(0) { $0 + $1.reclaimableBytes }
    }

    public init(groups: [DuplicateGroup], scannedItemCount: Int) {
        self.groups = groups
        self.scannedItemCount = scannedItemCount
    }
}

public struct DuplicateCleanupReport: Sendable, Equatable {
    public let mergedGroupCount: Int
    public let removedItemCount: Int
    public let preservedPinboardLinks: Int
    public let deletedBlobCount: Int
    public let deletedThumbnailCount: Int
    public let reclaimedBytes: Int64

    public init(
        mergedGroupCount: Int,
        removedItemCount: Int,
        preservedPinboardLinks: Int,
        deletedBlobCount: Int,
        deletedThumbnailCount: Int,
        reclaimedBytes: Int64
    ) {
        self.mergedGroupCount = mergedGroupCount
        self.removedItemCount = removedItemCount
        self.preservedPinboardLinks = preservedPinboardLinks
        self.deletedBlobCount = deletedBlobCount
        self.deletedThumbnailCount = deletedThumbnailCount
        self.reclaimedBytes = reclaimedBytes
    }
}

public struct DeduplicationStats: Sendable, Equatable {
    public let totalDeduplicatedHits: Int
    public let itemsWithDuplicates: Int

    public init(totalDeduplicatedHits: Int, itemsWithDuplicates: Int) {
        self.totalDeduplicatedHits = totalDeduplicatedHits
        self.itemsWithDuplicates = itemsWithDuplicates
    }
}

public enum DeduplicationFingerprint {
    public static func formatRichnessScore(for contentType: ContentType) -> Int {
        switch contentType {
        case .rtf, .html: return 3
        case .code, .link, .color, .image, .file: return 2
        case .text: return 1
        }
    }

    public static func computeKey(
        contentType: ContentType,
        plainText: String?,
        previewMeta: PreviewMetadata,
        filePaths: [String]? = nil,
        imagePixelHash: String? = nil,
        fallbackHash: String? = nil,
        fallbackData: Data? = nil,
        policy: DeduplicationPolicy
    ) -> String {
        var hasher = SHA256()

        switch contentType {
        case .file:
            let paths = (filePaths ?? previewMeta.filePaths ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .sorted()
            hasher.update(data: Data("file\0".utf8))
            if !paths.isEmpty {
                hasher.update(data: Data(paths.joined(separator: "\n").utf8))
            } else if let plainText {
                hasher.update(data: Data(plainText.utf8))
            } else if let fallbackHash {
                hasher.update(data: Data(fallbackHash.utf8))
            }

        case .image:
            if policy.deduplicateImagesByPixels,
               let pixelHash = imagePixelHash ?? previewMeta.imagePixelHash,
               !pixelHash.isEmpty {
                hasher.update(data: Data("image-px\0".utf8))
                hasher.update(data: Data(pixelHash.utf8))
            } else if let fallbackData {
                hasher.update(data: Data("image-raw\0".utf8))
                hasher.update(data: fallbackData)
            } else if let fallbackHash {
                hasher.update(data: Data("image-raw\0".utf8))
                hasher.update(data: Data(fallbackHash.utf8))
            } else {
                hasher.update(data: Data("image-empty\0".utf8))
            }

        case .color:
            if policy.normalizeURLsAndColors, let colorHex = previewMeta.colorHex, !colorHex.isEmpty {
                hasher.update(data: Data("color\0".utf8))
                hasher.update(data: Data(colorHex.uppercased().utf8))
            } else {
                let prefix = policy.mergeAcrossTextFormats ? "text" : contentType.rawValue
                let text = normalizeText(plainText ?? "", ignoreWhitespace: policy.ignoreWhitespaceDifferences)
                hasher.update(data: Data("\(prefix)\0".utf8))
                hasher.update(data: Data(text.utf8))
            }

        case .link:
            let prefix = policy.mergeAcrossTextFormats ? "text" : contentType.rawValue
            let rawURL = previewMeta.linkURL ?? plainText ?? ""
            let normalized = policy.normalizeURLsAndColors
                ? normalizeURL(rawURL)
                : normalizeText(rawURL, ignoreWhitespace: policy.ignoreWhitespaceDifferences)
            hasher.update(data: Data("\(prefix)\0".utf8))
            hasher.update(data: Data(normalized.utf8))

        case .text, .rtf, .html, .code:
            let prefix = policy.mergeAcrossTextFormats ? "text" : contentType.rawValue
            if let plainText {
                let normalized = normalizeText(plainText, ignoreWhitespace: policy.ignoreWhitespaceDifferences)
                hasher.update(data: Data("\(prefix)\0".utf8))
                hasher.update(data: Data(normalized.utf8))
            } else if let fallbackData {
                hasher.update(data: Data("\(prefix)\0".utf8))
                hasher.update(data: fallbackData)
            } else if let fallbackHash {
                hasher.update(data: Data("\(prefix)\0".utf8))
                hasher.update(data: Data(fallbackHash.utf8))
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func normalizeText(_ text: String, ignoreWhitespace: Bool) -> String {
        guard ignoreWhitespace else { return text }
        let unified = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return unified.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func normalizeURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed) else {
            return trimmed
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if (components.scheme == "http" && components.port == 80) ||
           (components.scheme == "https" && components.port == 443) {
            components.port = nil
        }
        if components.path == "/" {
            components.path = ""
        } else if components.path.hasSuffix("/") {
            components.path = String(components.path.dropLast())
        }
        return components.string ?? trimmed
    }
}
