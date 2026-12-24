import ClipCore
import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers

public final class DatabaseManager: ClipStorageProtocol, Sendable {
    public let baseDirectory: URL
    public let databaseURL: URL
    public let blobStore: BlobStore
    private let dbPool: DatabasePool

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent(ClioConstants.appName, isDirectory: true)
    }

    public init(baseDirectory: URL = DatabaseManager.defaultBaseDirectory()) throws {
        self.baseDirectory = baseDirectory
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        self.databaseURL = baseDirectory.appendingPathComponent("clio.sqlite", isDirectory: false)
        self.blobStore = try BlobStore(baseDirectory: baseDirectory)

        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in
            db.add(function: PinyinSearch.indexFunction)
            try db.execute(sql: "PRAGMA journal_mode = WAL;")
            try db.execute(sql: "PRAGMA synchronous = NORMAL;")
        }

        self.dbPool = try DatabasePool(path: databaseURL.path, configuration: config)
        try SchemaMigrations.makeMigrator().migrate(dbPool)
    }

    // MARK: - Upsert & Deduplication

    public func upsertClip(_ payload: NewClipPayload) throws -> UpsertResult {
        try upsertClip(payload, policy: .default)
    }

    public func upsertClip(_ payload: NewClipPayload, policy: DeduplicationPolicy) throws -> UpsertResult {
        var preparedReps: [(uti: String, inlineData: Data?, blobHash: String?, byteSize: Int64)] = []
        var totalByteSize: Int64 = 0

        for rep in payload.representations {
            let size = Int64(rep.data.count)
            totalByteSize += size
            if rep.data.count > ClioConstants.inlineDataThresholdBytes {
                let hash = try blobStore.writeBlob(rep.data)
                preparedReps.append((rep.uti, nil, hash, size))
            } else {
                preparedReps.append((rep.uti, rep.data, nil, size))
            }
        }

        var meta = payload.previewMeta
        if payload.contentType == .image, meta.imagePixelHash == nil {
            let imgBytes = payload.imageDataForThumbnail ?? payload.representations.first?.data
            if let imgBytes, let pxHash = ImagePixelHasher.pixelHash(from: imgBytes) {
                meta.imagePixelHash = pxHash
            }
        }

        var generatedThumbnailPath: String?
        let candidateID = UUID().uuidString

        if let imgData = payload.imageDataForThumbnail,
           let thumbResult = ThumbnailGenerator.generateThumbnail(from: imgData) {
            let filename = "\(candidateID).jpg"
            generatedThumbnailPath = try blobStore.writeThumbnail(thumbResult.jpegData, filename: filename)
            if meta.filePaths?.first == nil, thumbResult.originalWidth > 0, thumbResult.originalHeight > 0 {
                if meta.imageWidth == nil { meta.imageWidth = thumbResult.originalWidth }
                if meta.imageHeight == nil { meta.imageHeight = thumbResult.originalHeight }
            }
        }

        let effectiveDedupKey: String
        if let explicit = payload.dedupKey, !explicit.isEmpty {
            effectiveDedupKey = explicit
        } else {
            effectiveDedupKey = DeduplicationFingerprint.computeKey(
                contentType: payload.contentType,
                plainText: payload.plainText,
                previewMeta: meta,
                filePaths: meta.filePaths,
                imagePixelHash: meta.imagePixelHash,
                fallbackHash: payload.contentHash,
                fallbackData: payload.representations.first?.data,
                policy: policy
            )
        }

        return try dbPool.write { db in
            if policy.isEnabled,
               let existingRow = try findMatchingDuplicateRow(
                   in: db,
                   contentHash: payload.contentHash,
                   dedupKey: effectiveDedupKey,
                   timestamp: payload.timestamp,
                   policy: policy
               ) {
                if let thumb = generatedThumbnailPath {
                    try? FileManager.default.removeItem(at: blobStore.thumbnailURL(for: thumb))
                }

                let existingID: String = existingRow["id"]
                let existingTypeRaw: String = existingRow["content_type"]
                let existingType = ContentType(rawValue: existingTypeRaw) ?? .text
                let existingBundleID: String? = existingRow["source_bundle_id"]
                let existingAppName: String? = existingRow["source_app_name"]
                let newBundleID: String? = payload.sourceBundleID ?? existingBundleID
                let newAppName: String? = payload.sourceAppName ?? existingAppName

                switch policy.strategy {
                case .ignoreDuplicate:
                    try db.execute(
                        sql: "UPDATE clip_items SET duplicate_count = duplicate_count + 1 WHERE id = ?",
                        arguments: [existingID]
                    )

                case .mergeKeepPosition:
                    try db.execute(
                        sql: """
                        UPDATE clip_items
                        SET duplicate_count = duplicate_count + 1, dedup_key = ?
                        WHERE id = ?
                        """,
                        arguments: [effectiveDedupKey, existingID]
                    )
                    if policy.keepRicherFormatOnMerge,
                       DeduplicationFingerprint.formatRichnessScore(for: payload.contentType)
                           > DeduplicationFingerprint.formatRichnessScore(for: existingType) {
                        try upgradeItemFormat(
                            db: db,
                            itemID: existingID,
                            newType: payload.contentType,
                            newReps: preparedReps,
                            totalByteSize: totalByteSize
                        )
                    }

                case .mergeAndBumpToTop:
                    try db.execute(
                        sql: """
                        UPDATE clip_items
                        SET last_copied_at = ?, source_bundle_id = ?, source_app_name = ?,
                            duplicate_count = duplicate_count + 1, dedup_key = ?
                        WHERE id = ?
                        """,
                        arguments: [payload.timestamp, newBundleID, newAppName, effectiveDedupKey, existingID]
                    )
                    if policy.keepRicherFormatOnMerge,
                       DeduplicationFingerprint.formatRichnessScore(for: payload.contentType)
                           > DeduplicationFingerprint.formatRichnessScore(for: existingType) {
                        try upgradeItemFormat(
                            db: db,
                            itemID: existingID,
                            newType: payload.contentType,
                            newReps: preparedReps,
                            totalByteSize: totalByteSize
                        )
                    }

                case .disabled:
                    break
                }

                let updatedRow = try Row.fetchOne(db, sql: "SELECT * FROM clip_items WHERE id = ?", arguments: [existingID])!
                return UpsertResult(item: Self.clipItem(from: updatedRow), wasDeduplicated: true)
            }

            let metaJSON = meta.toJSONString()
            try db.execute(
                sql: """
                INSERT INTO clip_items (
                    id, content_hash, dedup_key, content_type, title, plain_text, ocr_text,
                    source_bundle_id, source_app_name, preview_meta_json,
                    thumbnail_path, byte_size, created_at, last_copied_at, duplicate_count
                ) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, 0)
                """,
                arguments: [
                    candidateID,
                    payload.contentHash,
                    effectiveDedupKey,
                    payload.contentType.rawValue,
                    payload.title,
                    payload.plainText,
                    payload.sourceBundleID,
                    payload.sourceAppName,
                    metaJSON,
                    generatedThumbnailPath,
                    totalByteSize,
                    payload.timestamp,
                    payload.timestamp
                ]
            )

            for rep in preparedReps {
                try db.execute(
                    sql: """
                    INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [candidateID, rep.uti, rep.inlineData, rep.blobHash, rep.byteSize]
                )
            }

            let item = ClipItem(
                id: candidateID,
                contentHash: payload.contentHash,
                contentType: payload.contentType,
                title: payload.title,
                plainText: payload.plainText,
                ocrText: nil,
                sourceBundleID: payload.sourceBundleID,
                sourceAppName: payload.sourceAppName,
                previewMetaJSON: metaJSON,
                thumbnailPath: generatedThumbnailPath,
                byteSize: totalByteSize,
                createdAt: payload.timestamp,
                lastCopiedAt: payload.timestamp,
                duplicateCount: 0
            )
            return UpsertResult(item: item, wasDeduplicated: false)
        }
    }

    private func findMatchingDuplicateRow(
        in db: Database,
        contentHash: String,
        dedupKey: String,
        timestamp: TimeInterval,
        policy: DeduplicationPolicy
    ) throws -> Row? {
        switch policy.scope {
        case .consecutiveOnly:
            guard let latest = try Row.fetchOne(
                db,
                sql: "SELECT * FROM clip_items ORDER BY last_copied_at DESC LIMIT 1"
            ) else {
                return nil
            }
            let latestHash: String = latest["content_hash"]
            let latestDedupKey: String? = latest["dedup_key"]
            if latestDedupKey == dedupKey || latestHash == contentHash {
                return latest
            }
            let computed = computeDedupKey(for: Self.clipItem(from: latest), db: db, policy: policy)
            return computed == dedupKey ? latest : nil

        case .recent24Hours:
            let cutoff = timestamp - 86_400
            return try Row.fetchOne(
                db,
                sql: """
                SELECT * FROM clip_items
                WHERE last_copied_at >= ?
                  AND (dedup_key = ? OR content_hash = ?)
                ORDER BY last_copied_at DESC
                LIMIT 1
                """,
                arguments: [cutoff, dedupKey, contentHash]
            )

        case .allHistory:
            return try Row.fetchOne(
                db,
                sql: """
                SELECT * FROM clip_items
                WHERE dedup_key = ? OR content_hash = ?
                ORDER BY last_copied_at DESC
                LIMIT 1
                """,
                arguments: [dedupKey, contentHash]
            )
        }
    }

    private func upgradeItemFormat(
        db: Database,
        itemID: String,
        newType: ContentType,
        newReps: [(uti: String, inlineData: Data?, blobHash: String?, byteSize: Int64)],
        totalByteSize: Int64
    ) throws {
        try db.execute(
            sql: "UPDATE clip_items SET content_type = ?, byte_size = ? WHERE id = ?",
            arguments: [newType.rawValue, totalByteSize, itemID]
        )
        try db.execute(
            sql: "DELETE FROM clip_representations WHERE item_id = ?",
            arguments: [itemID]
        )
        for rep in newReps {
            try db.execute(
                sql: """
                INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [itemID, rep.uti, rep.inlineData, rep.blobHash, rep.byteSize]
            )
        }
    }

    // MARK: - Queries

    public func fetchHistory(limit: Int = 100, offset: Int = 0, contentType: ContentType? = nil) throws -> [ClipItem] {
        try dbPool.read { db in
            let rows: [Row]
            if let contentType {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT * FROM clip_items
                    WHERE content_type = ?
                    ORDER BY last_copied_at DESC
                    LIMIT ? OFFSET ?
                    """,
                    arguments: [contentType.rawValue, limit, offset]
                )
            } else {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT * FROM clip_items
                    ORDER BY last_copied_at DESC
                    LIMIT ? OFFSET ?
                    """,
                    arguments: [limit, offset]
                )
            }
            return rows.map(Self.clipItem(from:))
        }
    }

    public func searchClips(
        query: String,
        contentType: ContentType? = nil,
        pinboardID: String? = nil,
        limit: Int = 100
    ) throws -> [ClipItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if let pinboardID {
                return try fetchItems(inPinboard: pinboardID, contentType: contentType, limit: limit, offset: 0)
            }
            return try fetchHistory(limit: limit, offset: 0, contentType: contentType)
        }

        return try dbPool.read { db in
            var sql = "SELECT ci.* FROM clip_items ci"
            if pinboardID != nil {
                sql += " JOIN pinboard_items pi ON pi.item_id = ci.id"
            }
            var arguments: [DatabaseValueConvertible] = []
            sql += " WHERE ("
            if trimmed.count >= 3 {
                // Isolate MATCH from OR so SQLite can use the FTS5 index.
                sql += "ci.rowid IN (SELECT rowid FROM clip_items_fts WHERE clip_items_fts MATCH ?)"
                let escaped = "\"" + trimmed.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                arguments.append(escaped)
            } else {
                let pattern = "%\(trimmed)%"
                sql += "ci.title LIKE ? OR ci.plain_text LIKE ? OR ci.ocr_text LIKE ? OR ci.source_app_name LIKE ?"
                arguments.append(contentsOf: [pattern, pattern, pattern, pattern])
            }
            if let pinyin = PinyinSearch.query(trimmed) {
                sql += " OR ci.id IN (SELECT item_id FROM clip_pinyin WHERE instr(keys, ?))"
                arguments.append(pinyin)
            }
            sql += ")"

            if let pinboardID {
                sql += " AND pi.pinboard_id = ?"
                arguments.append(pinboardID)
            }
            if let contentType {
                sql += " AND ci.content_type = ?"
                arguments.append(contentType.rawValue)
            }

            sql += " ORDER BY ci.last_copied_at DESC LIMIT ?"
            arguments.append(limit)

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return rows.map(Self.clipItem(from:))
        }
    }

    public func fetchRepresentations(forItemID itemID: String) throws -> [ClipRepresentation] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM clip_representations WHERE item_id = ? ORDER BY id ASC",
                arguments: [itemID]
            )
            return rows.map { row in
                ClipRepresentation(
                    id: row["id"],
                    itemID: row["item_id"],
                    uti: row["uti"],
                    inlineData: row["inline_data"],
                    blobHash: row["blob_hash"],
                    byteSize: row["byte_size"]
                )
            }
        }
    }

    public func loadRepresentationData(_ representation: ClipRepresentation) throws -> Data? {
        if let inline = representation.inlineData {
            return inline
        }
        if let hash = representation.blobHash {
            return try blobStore.readBlob(hash: hash)
        }
        return nil
    }

    public func thumbnailURL(for relativePath: String) -> URL {
        blobStore.thumbnailURL(for: relativePath)
    }

    public func saveThumbnailData(_ data: Data, filename: String) throws -> String {
        try blobStore.writeThumbnail(data, filename: filename)
    }

    // MARK: - Mutations

    public func touchItem(id: String, at timestamp: TimeInterval = Date().timeIntervalSince1970) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE clip_items SET last_copied_at = ? WHERE id = ?",
                arguments: [timestamp, id]
            )
        }
    }

    public func deleteItem(id: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM clip_items WHERE id = ?", arguments: [id])
        }
        _ = try cleanupOrphanFiles()
    }

    public func clearUnpinnedHistory() throws -> GCReport {
        let deletedItems = try dbPool.write { db -> Int in
            try db.execute(sql: """
                DELETE FROM clip_items
                WHERE id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                """)
            return db.changesCount
        }
        let (blobs, thumbs) = try cleanupOrphanFiles()
        return GCReport(
            deletedItemCount: deletedItems,
            deletedBlobCount: blobs,
            deletedThumbnailCount: thumbs
        )
    }

    public func updateOCRText(itemID: String, ocrText: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE clip_items SET ocr_text = ? WHERE id = ?",
                arguments: [ocrText, itemID]
            )
        }
    }

    public func updateCustomTitle(itemID: String, customTitle: String?) throws {
        let trimmed = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil

        try dbPool.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT preview_meta_json, title FROM clip_items WHERE id = ?",
                arguments: [itemID]
            ) else { return }

            var meta = PreviewMetadata.fromJSONString(row["preview_meta_json"])
            meta.customTitle = normalized
            let newTitle: String = normalized ?? (row["title"] as String)
            try db.execute(
                sql: "UPDATE clip_items SET title = ?, preview_meta_json = ? WHERE id = ?",
                arguments: [newTitle, meta.toJSONString(), itemID]
            )
        }
    }

    public func updatePlainText(itemID: String, newText: String) throws {
        let newData = Data(newText.utf8)
        let newSize = Int64(newData.count)
        let firstLine = newText.components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? newText
        let trimmedTitle = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let newTitle = trimmedTitle.count <= 80 ? trimmedTitle : String(trimmedTitle.prefix(80)) + "…"

        let blobHash: String? = newData.count > ClioConstants.inlineDataThresholdBytes
            ? try blobStore.writeBlob(newData)
            : nil
        let inlineData: Data? = blobHash == nil ? newData : nil

        try dbPool.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT content_type, preview_meta_json FROM clip_items WHERE id = ?",
                arguments: [itemID]
            ) else {
                return
            }
            let typeRaw: String = row["content_type"]
            let contentType = ContentType(rawValue: typeRaw) ?? .text
            var meta = PreviewMetadata.fromJSONString(row["preview_meta_json"])
            meta.charCount = newText.count
            meta.lineCount = newText.components(separatedBy: .newlines).count

            let newDedupKey = DeduplicationFingerprint.computeKey(
                contentType: contentType,
                plainText: newText,
                previewMeta: meta,
                policy: .default
            )
            let newExactHash = DeduplicationFingerprint.computeKey(
                contentType: contentType,
                plainText: newText,
                previewMeta: meta,
                policy: DeduplicationPolicy(
                    strategy: .mergeAndBumpToTop,
                    scope: .allHistory,
                    mergeAcrossTextFormats: false,
                    ignoreWhitespaceDifferences: false,
                    normalizeURLsAndColors: false,
                    deduplicateImagesByPixels: false,
                    keepRicherFormatOnMerge: false
                )
            )

            try db.execute(
                sql: """
                UPDATE clip_items
                SET plain_text = ?, title = ?, preview_meta_json = ?, byte_size = ?, content_hash = ?, dedup_key = ?
                WHERE id = ?
                """,
                arguments: [newText, newTitle, meta.toJSONString(), newSize, newExactHash, newDedupKey, itemID]
            )

            // Replace plain-text representation
            try db.execute(
                sql: "DELETE FROM clip_representations WHERE item_id = ? AND uti = 'public.utf8-plain-text'",
                arguments: [itemID]
            )
            try db.execute(
                sql: """
                INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                VALUES (?, 'public.utf8-plain-text', ?, ?, ?)
                """,
                arguments: [itemID, inlineData, blobHash, newSize]
            )
        }
    }

    public func updateLinkMetadata(itemID: String, title: String?, previewMeta: PreviewMetadata) throws {
        let metaJSON = previewMeta.toJSONString()
        try dbPool.write { db in
            if let title, !title.isEmpty {
                try db.execute(
                    sql: "UPDATE clip_items SET title = ?, preview_meta_json = ? WHERE id = ?",
                    arguments: [title, metaJSON, itemID]
                )
            } else {
                try db.execute(
                    sql: "UPDATE clip_items SET preview_meta_json = ? WHERE id = ?",
                    arguments: [metaJSON, itemID]
                )
            }
        }
    }

    // MARK: - Pinboards

    public func fetchPinboards() throws -> [Pinboard] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM pinboards ORDER BY sort_order ASC, created_at ASC")
            return rows.map { row in
                Pinboard(
                    id: row["id"],
                    name: row["name"],
                    colorHex: row["color_hex"],
                    sortOrder: row["sort_order"],
                    createdAt: row["created_at"]
                )
            }
        }
    }

    public func createPinboard(name: String, colorHex: String = "#007AFF") throws -> Pinboard {
        try dbPool.write { db in
            let maxOrder = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(sort_order), -1) FROM pinboards") ?? -1
            let board = Pinboard(
                id: UUID().uuidString,
                name: name,
                colorHex: colorHex,
                sortOrder: maxOrder + 1,
                createdAt: Date().timeIntervalSince1970
            )
            try db.execute(
                sql: "INSERT INTO pinboards (id, name, color_hex, sort_order, created_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [board.id, board.name, board.colorHex, board.sortOrder, board.createdAt]
            )
            return board
        }
    }

    public func updatePinboard(id: String, name: String, colorHex: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE pinboards SET name = ?, color_hex = ? WHERE id = ?",
                arguments: [name, colorHex, id]
            )
        }
    }

    public func reorderPinboards(orderedIDs: [String]) throws {
        try dbPool.write { db in
            for (idx, id) in orderedIDs.enumerated() {
                try db.execute(
                    sql: "UPDATE pinboards SET sort_order = ? WHERE id = ?",
                    arguments: [idx, id]
                )
            }
        }
    }

    public func deletePinboard(id: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM pinboards WHERE id = ?", arguments: [id])
        }
    }

    public func addItem(_ itemID: String, toPinboard pinboardID: String) throws {
        try dbPool.write { db in
            let maxOrder = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(sort_order), -1) FROM pinboard_items WHERE pinboard_id = ?",
                arguments: [pinboardID]
            ) ?? -1
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO pinboard_items (pinboard_id, item_id, sort_order, pinned_at)
                VALUES (?, ?, ?, ?)
                """,
                arguments: [pinboardID, itemID, maxOrder + 1, Date().timeIntervalSince1970]
            )
        }
    }

    public func removeItem(_ itemID: String, fromPinboard pinboardID: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM pinboard_items WHERE pinboard_id = ? AND item_id = ?",
                arguments: [pinboardID, itemID]
            )
        }
    }

    public func pinboardIDs(forItemID itemID: String) throws -> Set<String> {
        try dbPool.read { db in
            let ids = try String.fetchAll(
                db,
                sql: "SELECT pinboard_id FROM pinboard_items WHERE item_id = ?",
                arguments: [itemID]
            )
            return Set(ids)
        }
    }

    public func pinboardIDsByItemID(forItemIDs itemIDs: [String]) throws -> [String: Set<String>] {
        guard !itemIDs.isEmpty else { return [:] }
        return try dbPool.read { db in
            var result: [String: Set<String>] = [:]
            let chunkSize = 500
            for start in stride(from: 0, to: itemIDs.count, by: chunkSize) {
                let chunk = Array(itemIDs[start..<min(start + chunkSize, itemIDs.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT item_id, pinboard_id FROM pinboard_items WHERE item_id IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
                for row in rows {
                    let itemID: String = row["item_id"]
                    let boardID: String = row["pinboard_id"]
                    result[itemID, default: []].insert(boardID)
                }
            }
            return result
        }
    }

    public func fetchItems(
        inPinboard pinboardID: String,
        contentType: ContentType? = nil,
        limit: Int = 100,
        offset: Int = 0
    ) throws -> [ClipItem] {
        try dbPool.read { db in
            let rows: [Row]
            if let contentType {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT ci.*
                    FROM clip_items ci
                    JOIN pinboard_items pi ON pi.item_id = ci.id
                    WHERE pi.pinboard_id = ? AND ci.content_type = ?
                    ORDER BY pi.sort_order ASC, pi.pinned_at DESC
                    LIMIT ? OFFSET ?
                    """,
                    arguments: [pinboardID, contentType.rawValue, limit, offset]
                )
            } else {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT ci.*
                    FROM clip_items ci
                    JOIN pinboard_items pi ON pi.item_id = ci.id
                    WHERE pi.pinboard_id = ?
                    ORDER BY pi.sort_order ASC, pi.pinned_at DESC
                    LIMIT ? OFFSET ?
                    """,
                    arguments: [pinboardID, limit, offset]
                )
            }
            return rows.map(Self.clipItem(from:))
        }
    }

    // MARK: - Deduplication Management

    public func rebuildDedupKeys(policy: DeduplicationPolicy) throws {
        try dbPool.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM clip_items")
            for row in rows {
                let item = Self.clipItem(from: row)
                let (key, updatedMetaJSON) = computeDedupKeyAndUpdatedMeta(for: item, db: db, policy: policy)
                if let updatedMetaJSON {
                    try db.execute(
                        sql: "UPDATE clip_items SET dedup_key = ?, preview_meta_json = ? WHERE id = ?",
                        arguments: [key, updatedMetaJSON, item.id]
                    )
                } else if (row["dedup_key"] as String?) != key {
                    try db.execute(
                        sql: "UPDATE clip_items SET dedup_key = ? WHERE id = ?",
                        arguments: [key, item.id]
                    )
                }
            }
        }
    }

    public func scanDuplicates(policy: DeduplicationPolicy) throws -> DuplicateScanReport {
        try dbPool.write { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM clip_items ORDER BY last_copied_at DESC, created_at DESC"
            )
            let pinnedIDs = Set(try String.fetchAll(db, sql: "SELECT DISTINCT item_id FROM pinboard_items"))

            var buckets: [String: [ClipItem]] = [:]
            var keyOrder: [String] = []

            for row in rows {
                var item = Self.clipItem(from: row)
                let (key, updatedMetaJSON) = computeDedupKeyAndUpdatedMeta(for: item, db: db, policy: policy)
                if let updatedMetaJSON {
                    item.previewMetaJSON = updatedMetaJSON
                    try db.execute(
                        sql: "UPDATE clip_items SET dedup_key = ?, preview_meta_json = ? WHERE id = ?",
                        arguments: [key, updatedMetaJSON, item.id]
                    )
                } else {
                    let storedKey: String? = row["dedup_key"]
                    if storedKey != key {
                        try db.execute(
                            sql: "UPDATE clip_items SET dedup_key = ? WHERE id = ?",
                            arguments: [key, item.id]
                        )
                    }
                }

                if buckets[key] == nil {
                    keyOrder.append(key)
                    buckets[key] = [item]
                } else {
                    buckets[key]?.append(item)
                }
            }

            var groups: [DuplicateGroup] = []
            for key in keyOrder {
                guard let items = buckets[key], items.count >= 2 else { continue }
                let sorted = items.sorted { lhs, rhs in
                    if lhs.lastCopiedAt != rhs.lastCopiedAt {
                        return lhs.lastCopiedAt > rhs.lastCopiedAt
                    }
                    let lhsPinned = pinnedIDs.contains(lhs.id)
                    let rhsPinned = pinnedIDs.contains(rhs.id)
                    if lhsPinned != rhsPinned {
                        return lhsPinned
                    }
                    return DeduplicationFingerprint.formatRichnessScore(for: lhs.contentType)
                        > DeduplicationFingerprint.formatRichnessScore(for: rhs.contentType)
                }
                let primary = sorted[0]
                let duplicates = Array(sorted.dropFirst())
                let reclaimable = duplicates.reduce(Int64(0)) { $0 + $1.byteSize }
                groups.append(DuplicateGroup(
                    dedupKey: key,
                    primaryItem: primary,
                    duplicateItems: duplicates,
                    reclaimableBytes: reclaimable
                ))
            }

            groups.sort { lhs, rhs in
                if lhs.duplicateItems.count != rhs.duplicateItems.count {
                    return lhs.duplicateItems.count > rhs.duplicateItems.count
                }
                if lhs.reclaimableBytes != rhs.reclaimableBytes {
                    return lhs.reclaimableBytes > rhs.reclaimableBytes
                }
                return lhs.primaryItem.lastCopiedAt > rhs.primaryItem.lastCopiedAt
            }

            return DuplicateScanReport(groups: groups, scannedItemCount: rows.count)
        }
    }

    public func mergeDuplicateGroups(
        _ groups: [DuplicateGroup],
        keepRicherFormat: Bool = true
    ) throws -> DuplicateCleanupReport {
        var mergedGroupCount = 0
        var removedItemCount = 0
        var preservedPinboardLinks = 0
        var reclaimedBytes: Int64 = 0

        try dbPool.write { db in
            for group in groups {
                guard !group.duplicateItems.isEmpty else { continue }

                guard let primaryRow = try Row.fetchOne(
                    db,
                    sql: "SELECT * FROM clip_items WHERE id = ?",
                    arguments: [group.primaryItem.id]
                ) else {
                    continue
                }

                var primary = Self.clipItem(from: primaryRow)
                var primaryMeta = primary.previewMeta
                var maxLastCopied = primary.lastCopiedAt
                var minCreated = primary.createdAt
                var mergedDuplicateCount = primary.duplicateCount
                var mergedOCRText = primary.ocrText
                var mergedTitle = primary.title
                var richerSourceID: String?
                var richerSourceType: ContentType = primary.contentType
                var richerSourceSize: Int64 = primary.byteSize

                var existingDuplicateIDs: [String] = []

                for dup in group.duplicateItems {
                    guard let dupRow = try Row.fetchOne(
                        db,
                        sql: "SELECT * FROM clip_items WHERE id = ?",
                        arguments: [dup.id]
                    ) else {
                        continue
                    }

                    let dupItem = Self.clipItem(from: dupRow)
                    existingDuplicateIDs.append(dupItem.id)
                    reclaimedBytes += dupItem.byteSize
                    maxLastCopied = max(maxLastCopied, dupItem.lastCopiedAt)
                    minCreated = min(minCreated, dupItem.createdAt)
                    mergedDuplicateCount += 1 + dupItem.duplicateCount

                    if (mergedOCRText == nil || mergedOCRText?.isEmpty == true),
                       let dupOCR = dupItem.ocrText, !dupOCR.isEmpty {
                        mergedOCRText = dupOCR
                    }

                    let dupMeta = dupItem.previewMeta
                    if primaryMeta.customTitle == nil, let dupCustomTitle = dupMeta.customTitle {
                        primaryMeta.customTitle = dupCustomTitle
                        mergedTitle = dupCustomTitle
                    }
                    if primaryMeta.linkTitle == nil, let dupLinkTitle = dupMeta.linkTitle {
                        primaryMeta.linkTitle = dupLinkTitle
                    }
                    if primaryMeta.linkThumbnailPath == nil, let dupThumb = dupMeta.linkThumbnailPath {
                        primaryMeta.linkThumbnailPath = dupThumb
                    }
                    if primaryMeta.linkFaviconPath == nil, let dupFavicon = dupMeta.linkFaviconPath {
                        primaryMeta.linkFaviconPath = dupFavicon
                    }
                    if primaryMeta.imagePixelHash == nil, let dupPx = dupMeta.imagePixelHash {
                        primaryMeta.imagePixelHash = dupPx
                    }

                    if keepRicherFormat,
                       DeduplicationFingerprint.formatRichnessScore(for: dupItem.contentType)
                           > DeduplicationFingerprint.formatRichnessScore(for: richerSourceType) {
                        richerSourceID = dupItem.id
                        richerSourceType = dupItem.contentType
                        richerSourceSize = dupItem.byteSize
                    }

                    // Preserve all pinboard memberships on the primary item
                    let boardRows = try Row.fetchAll(
                        db,
                        sql: "SELECT pinboard_id, sort_order, pinned_at FROM pinboard_items WHERE item_id = ?",
                        arguments: [dupItem.id]
                    )
                    for bRow in boardRows {
                        try db.execute(
                            sql: """
                            INSERT OR IGNORE INTO pinboard_items (pinboard_id, item_id, sort_order, pinned_at)
                            VALUES (?, ?, ?, ?)
                            """,
                            arguments: [bRow["pinboard_id"], primary.id, bRow["sort_order"], bRow["pinned_at"]]
                        )
                        if db.changesCount > 0 {
                            preservedPinboardLinks += 1
                        }
                    }
                }

                guard !existingDuplicateIDs.isEmpty else { continue }

                if let richerID = richerSourceID {
                    let richerReps = try Row.fetchAll(
                        db,
                        sql: "SELECT uti, inline_data, blob_hash, byte_size FROM clip_representations WHERE item_id = ?",
                        arguments: [richerID]
                    )
                    if !richerReps.isEmpty {
                        try db.execute(
                            sql: "DELETE FROM clip_representations WHERE item_id = ?",
                            arguments: [primary.id]
                        )
                        for repRow in richerReps {
                            try db.execute(
                                sql: """
                                INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                                VALUES (?, ?, ?, ?, ?)
                                """,
                                arguments: [primary.id, repRow["uti"], repRow["inline_data"], repRow["blob_hash"], repRow["byte_size"]]
                            )
                        }
                        primary.contentType = richerSourceType
                        primary.byteSize = richerSourceSize
                    }
                }

                try db.execute(
                    sql: """
                    UPDATE clip_items
                    SET content_type = ?, title = ?, ocr_text = ?, preview_meta_json = ?,
                        byte_size = ?, created_at = ?, last_copied_at = ?,
                        duplicate_count = ?, dedup_key = ?
                    WHERE id = ?
                    """,
                    arguments: [
                        primary.contentType.rawValue,
                        mergedTitle,
                        mergedOCRText,
                        primaryMeta.toJSONString(),
                        primary.byteSize,
                        minCreated,
                        maxLastCopied,
                        mergedDuplicateCount,
                        group.dedupKey,
                        primary.id
                    ]
                )

                for dupID in existingDuplicateIDs {
                    try db.execute(sql: "DELETE FROM clip_items WHERE id = ?", arguments: [dupID])
                    removedItemCount += db.changesCount
                }

                mergedGroupCount += 1
            }
        }

        let (deletedBlobs, deletedThumbs) = try cleanupOrphanFiles()
        return DuplicateCleanupReport(
            mergedGroupCount: mergedGroupCount,
            removedItemCount: removedItemCount,
            preservedPinboardLinks: preservedPinboardLinks,
            deletedBlobCount: deletedBlobs,
            deletedThumbnailCount: deletedThumbs,
            reclaimedBytes: reclaimedBytes
        )
    }

    public func deduplicateHistory(policy: DeduplicationPolicy) throws -> DuplicateCleanupReport {
        let report = try scanDuplicates(policy: policy)
        return try mergeDuplicateGroups(report.groups, keepRicherFormat: policy.keepRicherFormatOnMerge)
    }

    public func deduplicationStats() throws -> DeduplicationStats {
        try dbPool.read { db in
            let totalHits = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(duplicate_count), 0) FROM clip_items"
            ) ?? 0
            let itemsWithDuplicates = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM clip_items WHERE duplicate_count > 0"
            ) ?? 0
            return DeduplicationStats(
                totalDeduplicatedHits: totalHits,
                itemsWithDuplicates: itemsWithDuplicates
            )
        }
    }

    private func computeDedupKey(
        for item: ClipItem,
        db: Database,
        policy: DeduplicationPolicy
    ) -> String {
        computeDedupKeyAndUpdatedMeta(for: item, db: db, policy: policy).0
    }

    private func computeDedupKeyAndUpdatedMeta(
        for item: ClipItem,
        db: Database,
        policy: DeduplicationPolicy
    ) -> (String, String?) {
        var meta = item.previewMeta
        var updatedMetaJSON: String?

        if item.contentType == .image,
           policy.deduplicateImagesByPixels,
           meta.imagePixelHash == nil {
            if let repRow = try? Row.fetchOne(
                db,
                sql: "SELECT inline_data, blob_hash FROM clip_representations WHERE item_id = ? ORDER BY id ASC LIMIT 1",
                arguments: [item.id]
            ) {
                let inlineData: Data? = repRow["inline_data"]
                let blobHash: String? = repRow["blob_hash"]
                let rawData: Data? = inlineData ?? (blobHash.flatMap { try? blobStore.readBlob(hash: $0) })
                if let rawData, let pxHash = ImagePixelHasher.pixelHash(from: rawData) {
                    meta.imagePixelHash = pxHash
                    updatedMetaJSON = meta.toJSONString()
                }
            }
        }

        let key = DeduplicationFingerprint.computeKey(
            contentType: item.contentType,
            plainText: item.plainText,
            previewMeta: meta,
            filePaths: meta.filePaths,
            imagePixelHash: meta.imagePixelHash,
            fallbackHash: item.contentHash,
            policy: policy
        )
        return (key, updatedMetaJSON)
    }

    // MARK: - Retention, Stats & Backup

    public func runGarbageCollection(
        policy: RetentionPolicy,
        now: TimeInterval = Date().timeIntervalSince1970
    ) throws -> GCReport {
        var totalDeletedItems = 0

        try dbPool.write { db in
            if let maxAgeDays = policy.maxAgeDays {
                let cutoff = now - TimeInterval(maxAgeDays) * 86_400
                try db.execute(
                    sql: """
                    DELETE FROM clip_items
                    WHERE last_copied_at < ?
                      AND id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                    """,
                    arguments: [cutoff]
                )
                totalDeletedItems += db.changesCount
            }

            if let maxItemCount = policy.maxItemCount, maxItemCount >= 0 {
                try db.execute(
                    sql: """
                    DELETE FROM clip_items
                    WHERE id IN (
                        SELECT id FROM clip_items
                        WHERE id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                        ORDER BY last_copied_at DESC
                        LIMIT -1 OFFSET ?
                    )
                    """,
                    arguments: [maxItemCount]
                )
                totalDeletedItems += db.changesCount
            }
        }

        var (deletedBlobs, deletedThumbs) = try cleanupOrphanFiles()

        if let maxStorageBytes = policy.maxStorageBytes, maxStorageBytes > 0 {
            for _ in 0..<20 {
                let currentBytes = try storageStats().totalBytes
                guard currentBytes > maxStorageBytes else { break }
                let excess = currentBytes - maxStorageBytes

                let candidateIDs: [String] = try dbPool.read { db in
                    let rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT id, byte_size FROM clip_items
                        WHERE id NOT IN (SELECT DISTINCT item_id FROM pinboard_items)
                        ORDER BY last_copied_at ASC
                        LIMIT 200
                        """
                    )
                    var selected: [String] = []
                    var reclaimedEstimate: Int64 = 0
                    for row in rows {
                        let id: String = row["id"]
                        let size: Int64 = max((row["byte_size"] as Int64?) ?? 0, 4096)
                        selected.append(id)
                        reclaimedEstimate += size
                        if reclaimedEstimate >= excess { break }
                    }
                    return selected
                }
                guard !candidateIDs.isEmpty else { break }

                try dbPool.write { db in
                    let placeholders = Array(repeating: "?", count: candidateIDs.count).joined(separator: ", ")
                    try db.execute(
                        sql: "DELETE FROM clip_items WHERE id IN (\(placeholders))",
                        arguments: StatementArguments(candidateIDs)
                    )
                    totalDeletedItems += db.changesCount
                }

                let extra = try cleanupOrphanFiles()
                deletedBlobs += extra.blobs
                deletedThumbs += extra.thumbnails
                try reclaimDatabaseSpaceIfNeeded(force: true)
            }
        }

        if totalDeletedItems > 0 {
            try reclaimDatabaseSpaceIfNeeded(force: false)
        }

        return GCReport(
            deletedItemCount: totalDeletedItems,
            deletedBlobCount: deletedBlobs,
            deletedThumbnailCount: deletedThumbs
        )
    }

    /// Migrates legacy uncompressed TIFF representations to lossless PNG, drops redundant Apple PNG copies,
    /// losslessly compresses compressible blobs on disk, and reclaims SQLite freelist space.
    public func compactLegacyStorage() throws -> StorageCompactionReport {
        let beforeBytes = (try? storageStats().totalBytes) ?? 0
        var convertedTIFFCount = 0
        var removedDuplicateRepCount = 0

        // 1. Remove redundant legacy image representations when the same item already stores public.png.
        let dupRemoved = try dbPool.write { db -> Int in
            try db.execute(sql: """
                DELETE FROM clip_representations
                WHERE uti IN ('Apple PNG pasteboard type', 'public.tiff', 'NeXT TIFF v4.0 pasteboard type', 'NSTIFFPboardType')
                  AND item_id IN (SELECT DISTINCT item_id FROM clip_representations WHERE uti = 'public.png')
                """)
            let count = db.changesCount
            if count > 0 {
                try db.execute(sql: """
                    UPDATE clip_items
                    SET byte_size = COALESCE((SELECT SUM(byte_size) FROM clip_representations WHERE item_id = clip_items.id), 0)
                    WHERE id IN (SELECT DISTINCT item_id FROM clip_representations WHERE uti = 'public.png')
                    """)
            }
            return count
        }
        removedDuplicateRepCount += dupRemoved

        // 2. Transcode remaining standalone legacy TIFF representations losslessly to PNG.
        let legacyTIFFs = try dbPool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, item_id, inline_data, blob_hash, byte_size
                FROM clip_representations
                WHERE uti IN ('public.tiff', 'NeXT TIFF v4.0 pasteboard type', 'NSTIFFPboardType')
                """)
        }

        for row in legacyTIFFs {
            let repID: Int64 = row["id"]
            let itemID: String = row["item_id"]
            let rawData: Data?
            if let inline: Data = row["inline_data"] {
                rawData = inline
            } else if let hash: String = row["blob_hash"] {
                rawData = try blobStore.readBlob(hash: hash)
            } else {
                rawData = nil
            }
            guard let tiff = rawData, let png = Self.losslessPNG(fromTIFF: tiff) else { continue }

            let newInline: Data?
            let newBlobHash: String?
            if png.count > ClioConstants.inlineDataThresholdBytes {
                newInline = nil
                newBlobHash = try blobStore.writeBlob(png)
            } else {
                newInline = png
                newBlobHash = nil
            }
            let newSize = Int64(png.count)

            try dbPool.write { db in
                try db.execute(
                    sql: """
                    UPDATE clip_representations
                    SET uti = 'public.png', inline_data = ?, blob_hash = ?, byte_size = ?
                    WHERE id = ?
                    """,
                    arguments: [newInline, newBlobHash, newSize, repID]
                )
                try db.execute(
                    sql: """
                    UPDATE clip_items
                    SET byte_size = COALESCE((SELECT SUM(byte_size) FROM clip_representations WHERE item_id = ?), 0)
                    WHERE id = ?
                    """,
                    arguments: [itemID, itemID]
                )
            }
            convertedTIFFCount += 1
        }

        // 3. Compress any remaining legacy compressible blobs (large HTML/RTF/text/non-RGB TIFF).
        let blobCompact = try blobStore.compactExistingBlobs()

        // 4. Clean up orphaned old blobs and reclaim SQLite free pages.
        _ = try cleanupOrphanFiles()
        try reclaimDatabaseSpaceIfNeeded(force: false)

        let afterBytes = (try? storageStats().totalBytes) ?? beforeBytes
        return StorageCompactionReport(
            convertedTIFFCount: convertedTIFFCount,
            removedDuplicateRepCount: removedDuplicateRepCount,
            compressedBlobCount: blobCompact.compressedCount,
            savedBytes: max(0, beforeBytes - afterBytes)
        )
    }

    private func reclaimDatabaseSpaceIfNeeded(force: Bool) throws {
        let freePages = try dbPool.read { db in
            try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
        }
        // Reclaim once freelist exceeds 512 KB (128 * 4 KB pages), or when forcing under a storage cap.
        if freePages >= 128 || (force && freePages >= 32) {
            try dbPool.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM")
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
        } else if force {
            try dbPool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
        }
    }

    private static func losslessPNG(fromTIFF data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.tiff.identifier,
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerComponent == 8, image.colorSpace?.model == .rgb,
              !image.bitmapInfo.contains(.floatComponents) else { return nil }
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard (info?[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(dest, source, 0, nil)
        guard CGImageDestinationFinalize(dest),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        let png = out as Data
        return png.count < data.count ? png : nil
    }

    public func storageStats() throws -> StorageStats {
        let (items, boards, references) = try dbPool.read { db in
            let items = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip_items") ?? 0
            let boards = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pinboards") ?? 0
            let references = try Row.fetchAll(db, sql: """
                SELECT DISTINCT blob_hash, uti FROM clip_representations WHERE blob_hash IS NOT NULL
                """)
            return (items, boards, references)
        }

        // Classify by representation, not by the card. A cross-category hash counts once as other.
        enum Kind { case image, text, richText, other }
        var kinds: [String: Kind] = [:]
        for row in references {
            let hash: String = row["blob_hash"]
            let uti: String = row["uti"]
            let kind: Kind = switch uti {
            case "public.html", "public.rtf": .richText
            case "public.utf8-plain-text", "public.url": .text
            default: ImageTypeSupport.isImageUTI(uti) ? .image : .other
            }
            kinds[hash] = (kinds[hash] ?? kind) == kind ? kind : .other
        }

        // Count allocated blocks, not logical lengths or per-reference byte_size.
        var seen = Set<ino_t>()
        func allocated(_ url: URL) throws -> Int64 {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return 0 } // WAL or a file removed during collection
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFREG, seen.insert(info.st_ino).inserted else { return 0 }
            return info.st_blocks * 512
        }

        var stats = StorageStats(itemCount: items, pinboardCount: boards)
        stats.mainBytes = try allocated(databaseURL)
        stats.logBytes = try allocated(URL(fileURLWithPath: databaseURL.path + "-wal"))
            + allocated(URL(fileURLWithPath: databaseURL.path + "-shm"))
        let fm = FileManager.default
        for directory in [blobStore.thumbnailsDirectory, blobStore.blobsDirectory] {
            var failure: Error?
            guard let files = fm.enumerator(at: directory, includingPropertiesForKeys: [], errorHandler: { _, error in
                failure = error
                return false
            }) else { throw CocoaError(.fileReadUnknown) }
            for case let file as URL in files {
                try Task.checkCancellation()
                let bytes = try allocated(file)
                if directory == blobStore.thumbnailsDirectory {
                    stats.thumbnailsBytes += bytes
                    continue
                }
                let hash = file.deletingPathExtension().lastPathComponent
                switch kinds[hash] ?? .other {
                case .image: stats.imageBytes += bytes
                case .text: stats.textBytes += bytes
                case .richText: stats.richTextBytes += bytes
                case .other: stats.otherBytes += bytes
                }
            }
            if let failure { throw failure }
        }
        return stats
    }

    public func exportBackup(to zipURL: URL) throws {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("ClioBackup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let snapshotDBURL = stagingDir.appendingPathComponent("clio.sqlite")
        try dbPool.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM INTO ?", arguments: [snapshotDBURL.path])
        }

        if fm.fileExists(atPath: blobStore.blobsDirectory.path) {
            try fm.copyItem(at: blobStore.blobsDirectory, to: stagingDir.appendingPathComponent("Blobs"))
        }
        if fm.fileExists(atPath: blobStore.thumbnailsDirectory.path) {
            try fm.copyItem(at: blobStore.thumbnailsDirectory, to: stagingDir.appendingPathComponent("Thumbnails"))
        }

        if fm.fileExists(atPath: zipURL.path) {
            try fm.removeItem(at: zipURL)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", stagingDir.path, zipURL.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "ClioBackup", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "压缩备份文件失败 (ditto exit \(proc.terminationStatus))"
            ])
        }
    }

    public func importBackup(from zipURL: URL) throws -> BackupImportReport {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("ClioRestore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", zipURL.path, stagingDir.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "ClioBackup", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "解压备份文件失败 (ditto exit \(proc.terminationStatus))"
            ])
        }

        let srcDBURL = stagingDir.appendingPathComponent("clio.sqlite")
        guard fm.fileExists(atPath: srcDBURL.path) else {
            throw NSError(domain: "ClioBackup", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "备份包中未找到 clio.sqlite"
            ])
        }

        // Copy blobs & thumbnails into live directories (non-destructive merge)
        let srcBlobs = stagingDir.appendingPathComponent("Blobs")
        if fm.fileExists(atPath: srcBlobs.path) {
            try Self.mergeDirectory(from: srcBlobs, to: blobStore.blobsDirectory)
        }
        let srcThumbs = stagingDir.appendingPathComponent("Thumbnails")
        if fm.fileExists(atPath: srcThumbs.path) {
            try Self.mergeDirectory(from: srcThumbs, to: blobStore.thumbnailsDirectory)
        }

        let sourceQueue = try DatabaseQueue(path: srcDBURL.path)
        let (srcItems, srcReps, srcBoards, srcBoardItems) = try sourceQueue.read { sdb in
            let items = try Row.fetchAll(sdb, sql: "SELECT * FROM clip_items")
            let reps = try Row.fetchAll(sdb, sql: "SELECT * FROM clip_representations")
            let boards = try Row.fetchAll(sdb, sql: "SELECT * FROM pinboards")
            let boardItems = try Row.fetchAll(sdb, sql: "SELECT * FROM pinboard_items")
            return (items, reps, boards, boardItems)
        }

        var importedItems = 0
        var importedPinboards = 0

        try dbPool.write { db in
            var idMap: [String: String] = [:]
            let hasDedupKey = srcItems.first?.columnNames.contains("dedup_key") ?? false
            let hasDupCount = srcItems.first?.columnNames.contains("duplicate_count") ?? false

            for row in srcItems {
                let srcID: String = row["id"]
                let hash: String = row["content_hash"]
                if let existingID = try String.fetchOne(db, sql: "SELECT id FROM clip_items WHERE content_hash = ?", arguments: [hash]) {
                    idMap[srcID] = existingID
                    continue
                }
                let srcDedupKey: String = (hasDedupKey ? (row["dedup_key"] as String?) : nil) ?? hash
                let srcDupCount: Int = (hasDupCount ? (row["duplicate_count"] as Int?) : nil) ?? 0
                idMap[srcID] = srcID
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO clip_items (
                        id, content_hash, dedup_key, content_type, title, plain_text, ocr_text,
                        source_bundle_id, source_app_name, preview_meta_json,
                        thumbnail_path, byte_size, created_at, last_copied_at, duplicate_count
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        srcID, hash, srcDedupKey, row["content_type"], row["title"], row["plain_text"], row["ocr_text"],
                        row["source_bundle_id"], row["source_app_name"], row["preview_meta_json"],
                        row["thumbnail_path"], row["byte_size"], row["created_at"], row["last_copied_at"], srcDupCount
                    ]
                )
                if db.changesCount > 0 {
                    importedItems += 1
                }
            }

            for row in srcReps {
                let srcItemID: String = row["item_id"]
                guard let mappedID = idMap[srcItemID], mappedID == srcItemID else { continue }
                try db.execute(
                    sql: """
                    INSERT INTO clip_representations (item_id, uti, inline_data, blob_hash, byte_size)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [mappedID, row["uti"], row["inline_data"], row["blob_hash"], row["byte_size"]]
                )
            }

            for row in srcBoards {
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO pinboards (id, name, color_hex, sort_order, created_at)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    arguments: [row["id"], row["name"], row["color_hex"], row["sort_order"], row["created_at"]]
                )
                if db.changesCount > 0 {
                    importedPinboards += 1
                }
            }

            for row in srcBoardItems {
                let boardID: String = row["pinboard_id"]
                let srcItemID: String = row["item_id"]
                guard let mappedID = idMap[srcItemID] else { continue }
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO pinboard_items (pinboard_id, item_id, sort_order, pinned_at)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [boardID, mappedID, row["sort_order"], row["pinned_at"]]
                )
            }
        }

        return BackupImportReport(importedItems: importedItems, importedPinboards: importedPinboards)
    }

    private func cleanupOrphanFiles() throws -> (blobs: Int, thumbnails: Int) {
        let (referencedBlobs, referencedThumbs) = try dbPool.read { db -> (Set<String>, Set<String>) in
            let blobs = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT blob_hash FROM clip_representations WHERE blob_hash IS NOT NULL"
            )
            var thumbs = Set(try String.fetchAll(
                db,
                sql: "SELECT DISTINCT thumbnail_path FROM clip_items WHERE thumbnail_path IS NOT NULL"
            ))
            // Also keep link thumbnails/favicons referenced inside preview_meta_json
            let metas = try String.fetchAll(
                db,
                sql: "SELECT preview_meta_json FROM clip_items WHERE preview_meta_json IS NOT NULL"
            )
            for json in metas {
                let meta = PreviewMetadata.fromJSONString(json)
                if let lp = meta.linkThumbnailPath { thumbs.insert(lp) }
                if let fp = meta.linkFaviconPath { thumbs.insert(fp) }
            }
            return (Set(blobs), thumbs)
        }

        let deletedBlobs = try blobStore.deleteBlobs(excluding: referencedBlobs)
        let deletedThumbs = try blobStore.deleteThumbnails(excluding: referencedThumbs)
        return (deletedBlobs, deletedThumbs)
    }

    private static func mergeDirectory(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let resolvedSource = source.resolvingSymlinksInPath()
        let resolvedDest = destination.resolvingSymlinksInPath()
        try fm.createDirectory(at: resolvedDest, withIntermediateDirectories: true)
        guard let enumerator = fm.enumerator(at: resolvedSource, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let prefix = resolvedSource.path.hasSuffix("/") ? resolvedSource.path : resolvedSource.path + "/"
        for case let srcURL as URL in enumerator {
            let resolvedSrc = srcURL.resolvingSymlinksInPath()
            guard resolvedSrc.path.hasPrefix(prefix) else { continue }
            let relPath = String(resolvedSrc.path.dropFirst(prefix.count))
            let dstURL = resolvedDest.appendingPathComponent(relPath)
            let isDir = (try? resolvedSrc.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                try fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
            } else if !fm.fileExists(atPath: dstURL.path) {
                try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: resolvedSrc, to: dstURL)
            }
        }
    }

    private static func clipItem(from row: Row) -> ClipItem {
        let typeRaw: String = row["content_type"]
        return ClipItem(
            id: row["id"],
            contentHash: row["content_hash"],
            contentType: ContentType(rawValue: typeRaw) ?? .text,
            title: row["title"],
            plainText: row["plain_text"],
            ocrText: row["ocr_text"],
            sourceBundleID: row["source_bundle_id"],
            sourceAppName: row["source_app_name"],
            previewMetaJSON: row["preview_meta_json"],
            thumbnailPath: row["thumbnail_path"],
            byteSize: row["byte_size"],
            createdAt: row["created_at"],
            lastCopiedAt: row["last_copied_at"],
            duplicateCount: (row["duplicate_count"] as Int?) ?? 0
        )
    }
}
