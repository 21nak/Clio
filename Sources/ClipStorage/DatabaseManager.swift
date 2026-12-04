import ClipCore
import Foundation
import GRDB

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
            try db.execute(sql: "PRAGMA journal_mode = WAL;")
            try db.execute(sql: "PRAGMA synchronous = NORMAL;")
        }

        self.dbPool = try DatabasePool(path: databaseURL.path, configuration: config)
        try SchemaMigrations.makeMigrator().migrate(dbPool)
    }

    // MARK: - Upsert & Deduplication

    public func upsertClip(_ payload: NewClipPayload) throws -> UpsertResult {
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
        var generatedThumbnailPath: String?
        let candidateID = UUID().uuidString

        if let imgData = payload.imageDataForThumbnail,
           let thumbResult = ThumbnailGenerator.generateThumbnail(from: imgData) {
            let filename = "\(candidateID).jpg"
            generatedThumbnailPath = try blobStore.writeThumbnail(thumbResult.jpegData, filename: filename)
            if meta.imageWidth == nil { meta.imageWidth = thumbResult.originalWidth }
            if meta.imageHeight == nil { meta.imageHeight = thumbResult.originalHeight }
        }

        return try dbPool.write { db in
            if let existingRow = try Row.fetchOne(
                db,
                sql: "SELECT * FROM clip_items WHERE content_hash = ?",
                arguments: [payload.contentHash]
            ) {
                if let thumb = generatedThumbnailPath {
                    try? FileManager.default.removeItem(at: blobStore.thumbnailURL(for: thumb))
                }

                let existingID: String = existingRow["id"]
                let existingBundleID: String? = existingRow["source_bundle_id"]
                let existingAppName: String? = existingRow["source_app_name"]
                let newBundleID: String? = payload.sourceBundleID ?? existingBundleID
                let newAppName: String? = payload.sourceAppName ?? existingAppName

                try db.execute(
                    sql: """
                    UPDATE clip_items
                    SET last_copied_at = ?, source_bundle_id = ?, source_app_name = ?
                    WHERE id = ?
                    """,
                    arguments: [payload.timestamp, newBundleID, newAppName, existingID]
                )

                let updatedRow = try Row.fetchOne(db, sql: "SELECT * FROM clip_items WHERE id = ?", arguments: [existingID])!
                return UpsertResult(item: Self.clipItem(from: updatedRow), wasDeduplicated: true)
            }

            let metaJSON = meta.toJSONString()
            try db.execute(
                sql: """
                INSERT INTO clip_items (
                    id, content_hash, content_type, title, plain_text, ocr_text,
                    source_bundle_id, source_app_name, preview_meta_json,
                    thumbnail_path, byte_size, created_at, last_copied_at
                ) VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    candidateID,
                    payload.contentHash,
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
                lastCopiedAt: payload.timestamp
            )
            return UpsertResult(item: item, wasDeduplicated: false)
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
            var sql: String
            var arguments: [DatabaseValueConvertible] = []

            if trimmed.count >= 3 {
                let escaped = "\"" + trimmed.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                sql = """
                SELECT ci.*
                FROM clip_items ci
                JOIN clip_items_fts fts ON ci.rowid = fts.rowid
                """
                if pinboardID != nil {
                    sql += " JOIN pinboard_items pi ON pi.item_id = ci.id"
                }
                sql += " WHERE clip_items_fts MATCH ?"
                arguments.append(escaped)
            } else {
                let pattern = "%\(trimmed)%"
                sql = "SELECT ci.* FROM clip_items ci"
                if pinboardID != nil {
                    sql += " JOIN pinboard_items pi ON pi.item_id = ci.id"
                }
                sql += """
                 WHERE (
                    ci.title LIKE ? OR
                    ci.plain_text LIKE ? OR
                    ci.ocr_text LIKE ? OR
                    ci.source_app_name LIKE ?
                )
                """
                arguments.append(contentsOf: [pattern, pattern, pattern, pattern])
            }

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
            guard let row = try Row.fetchOne(db, sql: "SELECT preview_meta_json FROM clip_items WHERE id = ?", arguments: [itemID]) else {
                return
            }
            var meta = PreviewMetadata.fromJSONString(row["preview_meta_json"])
            meta.charCount = newText.count
            meta.lineCount = newText.components(separatedBy: .newlines).count

            try db.execute(
                sql: "UPDATE clip_items SET plain_text = ?, title = ?, preview_meta_json = ?, byte_size = ? WHERE id = ?",
                arguments: [newText, newTitle, meta.toJSONString(), newSize, itemID]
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

        let (deletedBlobs, deletedThumbs) = try cleanupOrphanFiles()
        return GCReport(
            deletedItemCount: totalDeletedItems,
            deletedBlobCount: deletedBlobs,
            deletedThumbnailCount: deletedThumbs
        )
    }

    public func storageStats() throws -> StorageStats {
        let (itemCount, pinboardCount) = try dbPool.read { db -> (Int, Int) in
            let items = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip_items") ?? 0
            let boards = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pinboards") ?? 0
            return (items, boards)
        }

        let dbBytes = Self.fileSize(at: databaseURL)
            + Self.fileSize(at: URL(fileURLWithPath: databaseURL.path + "-wal"))
            + Self.fileSize(at: URL(fileURLWithPath: databaseURL.path + "-shm"))
        let blobsBytes = Self.directorySize(at: blobStore.blobsDirectory)
        let thumbsBytes = Self.directorySize(at: blobStore.thumbnailsDirectory)

        return StorageStats(
            itemCount: itemCount,
            pinboardCount: pinboardCount,
            databaseBytes: dbBytes,
            blobsBytes: blobsBytes,
            thumbnailsBytes: thumbsBytes
        )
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

            for row in srcItems {
                let srcID: String = row["id"]
                let hash: String = row["content_hash"]
                if let existingID = try String.fetchOne(db, sql: "SELECT id FROM clip_items WHERE content_hash = ?", arguments: [hash]) {
                    idMap[srcID] = existingID
                    continue
                }
                idMap[srcID] = srcID
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO clip_items (
                        id, content_hash, content_type, title, plain_text, ocr_text,
                        source_bundle_id, source_app_name, preview_meta_json,
                        thumbnail_path, byte_size, created_at, last_copied_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        srcID, hash, row["content_type"], row["title"], row["plain_text"], row["ocr_text"],
                        row["source_bundle_id"], row["source_app_name"], row["preview_meta_json"],
                        row["thumbnail_path"], row["byte_size"], row["created_at"], row["last_copied_at"]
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

    private static func fileSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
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
            lastCopiedAt: row["last_copied_at"]
        )
    }
}
