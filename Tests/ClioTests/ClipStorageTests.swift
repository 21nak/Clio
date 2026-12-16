import ClipCore
@testable import ClipStorage
import GRDB
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite("ClipStorage Engine Tests")
struct ClipStorageTests {
    private func makeTempDB() throws -> (DatabaseManager, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClioTests-\(UUID().uuidString)", isDirectory: true)
        let db = try DatabaseManager(baseDirectory: dir)
        return (db, dir)
    }

    private func makeSamplePNG(width: Int = 800, height: Int = 600) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = ctx.makeImage()!

        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    @Test("SHA-256 deduplication bumps existing item to top")
    func deduplicationAndBumpToTop() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let p1 = NewClipPayload(
            contentHash: "hash-aaa",
            contentType: .text,
            title: "Hello Clio",
            plainText: "Hello Clio",
            sourceBundleID: "com.apple.TextEdit",
            sourceAppName: "TextEdit",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello Clio".utf8))],
            timestamp: 1000
        )
        let r1 = try db.upsertClip(p1)
        #expect(r1.wasDeduplicated == false)

        let p2 = NewClipPayload(
            contentHash: "hash-bbb",
            contentType: .text,
            title: "Second Clip",
            plainText: "Second Clip",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Second Clip".utf8))],
            timestamp: 2000
        )
        _ = try db.upsertClip(p2)

        // Copy first item again at newer timestamp
        let p1Again = NewClipPayload(
            contentHash: "hash-aaa",
            contentType: .text,
            title: "Hello Clio",
            plainText: "Hello Clio",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello Clio".utf8))],
            timestamp: 3000
        )
        let r1Again = try db.upsertClip(p1Again)
        #expect(r1Again.wasDeduplicated == true)
        #expect(r1Again.item.id == r1.item.id)

        let history = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        #expect(history.count == 2)
        #expect(history[0].id == r1.item.id)
        #expect(history[0].lastCopiedAt == 3000)
    }

    @Test("Large payload (>64KB) uses BlobStore and generates 480px thumbnail")
    func blobStoreAndThumbnail() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeData = Data(repeating: 0xAB, count: 100 * 1024) // 100 KB > 64 KB
        let pngData = makeSamplePNG(width: 960, height: 640)

        let payload = NewClipPayload(
            contentHash: "hash-large-img",
            contentType: .image,
            title: "Large Image",
            representations: [
                ClipRepresentationInput(uti: "public.png", data: largeData)
            ],
            imageDataForThumbnail: pngData,
            timestamp: 1000
        )

        let result = try db.upsertClip(payload)
        let reps = try db.fetchRepresentations(forItemID: result.item.id)
        #expect(reps.count == 1)
        #expect(reps[0].inlineData == nil)
        #expect(reps[0].blobHash != nil)

        let loaded = try db.loadRepresentationData(reps[0])
        #expect(loaded == largeData)

        let thumbPath = try #require(result.item.thumbnailPath)
        let thumbURL = db.thumbnailURL(for: thumbPath)
        #expect(FileManager.default.fileExists(atPath: thumbURL.path))
        #expect(result.item.previewMeta.imageWidth == 960)
        #expect(result.item.previewMeta.imageHeight == 640)
    }

    @Test("FTS5 trigram search and short-query fallback including OCR text")
    func fts5SearchAndOCR() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let r1 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-cn",
            contentType: .text,
            title: "剪贴板管理工具",
            plainText: "Clio 是一款原生 macOS 剪贴板管理工具",
            sourceAppName: "Notes",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Clio".utf8))],
            timestamp: 1000
        ))

        let r2 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-img-ocr",
            contentType: .image,
            title: "Screenshot",
            sourceAppName: "Preview",
            representations: [ClipRepresentationInput(uti: "public.png", data: Data([1, 2, 3]))],
            timestamp: 2000
        ))

        try db.updateOCRText(itemID: r2.item.id, ocrText: "发票金额 1280 元 报销凭证")

        // >= 3 chars FTS5 trigram match (Chinese substring)
        let cnHits = try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: nil, limit: 10)
        #expect(cnHits.count == 1)
        #expect(cnHits[0].id == r1.item.id)

        // OCR FTS5 match
        let ocrHits = try db.searchClips(query: "报销凭证", contentType: nil, pinboardID: nil, limit: 10)
        #expect(ocrHits.count == 1)
        #expect(ocrHits[0].id == r2.item.id)

        // < 3 chars fallback match
        let shortHits = try db.searchClips(query: "发票", contentType: nil, pinboardID: nil, limit: 10)
        #expect(shortHits.count == 1)
        #expect(shortHits[0].id == r2.item.id)
    }

    @Test("Upgrade existing history, bound pinyin work, and keep full literal search")
    func pinyinMigration() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = try DatabaseQueue(path: dir.appendingPathComponent("clio.sqlite").path)
        try SchemaMigrations.makeMigrator().migrate(legacy, upTo: "v3_reclassify_images")
        let body = "Clio 剪贴板" + String(repeating: "x", count: 5000) + "量子计算"
        try legacy.write { db in
            try db.execute(sql: """
                INSERT INTO clip_items(id, content_hash, content_type, title, plain_text, source_app_name, created_at, last_copied_at)
                VALUES ('old', 'hash', 'text', '测试', ?, '备忘录', 1, 1)
                """, arguments: [body])
        }
        try legacy.close()

        let db = try DatabaseManager(baseDirectory: dir)
        for query in ["jiantieban", "jian tie ban", "JTB", "jt", "ceshi", "bwl", "剪贴板", "量子计算", "CLIO", "  "] {
            #expect(try db.searchClips(query: query).map(\.id) == ["old"])
        }
        for query in ["lzjs", "liangzijisuan", "csjtb", "j-t-b"] {
            #expect(try db.searchClips(query: query).isEmpty)
        }
        try db.updatePlainText(itemID: "old", newText: "量子计算")
        #expect(try db.searchClips(query: "lzjs").count == 1)
        #expect(try db.searchClips(query: "jtb").isEmpty)
        try db.deleteItem(id: "old")
        let check = try DatabaseQueue(path: db.databaseURL.path)
        let count = try check.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM clip_pinyin") }
        #expect(count == 0)
    }

    @Test("Retention GC protects Pinboard items and cleans orphan blobs")
    func retentionGCProtectsPinboards() throws {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now: TimeInterval = 1_000_000
        let oldTimestamp = now - 40 * 86_400 // 40 days ago

        let largePinned = Data(repeating: 0x11, count: 80 * 1024)
        let largeExpired = Data(repeating: 0x22, count: 80 * 1024)

        let pinnedItem = try db.upsertClip(NewClipPayload(
            contentHash: "hash-pinned-old",
            contentType: .text,
            title: "Pinned Old",
            plainText: "Important snippet",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: largePinned)],
            timestamp: oldTimestamp
        )).item

        let expiredItem = try db.upsertClip(NewClipPayload(
            contentHash: "hash-unpinned-old",
            contentType: .text,
            title: "Unpinned Old",
            plainText: "Old disposable clip",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: largeExpired)],
            timestamp: oldTimestamp
        )).item

        let board = try db.createPinboard(name: "代码片段", colorHex: "#FF9500")
        try db.addItem(pinnedItem.id, toPinboard: board.id)

        let policy = RetentionPolicy(maxItemCount: 100, maxAgeDays: 30)
        let report = try db.runGarbageCollection(policy: policy, now: now)

        #expect(report.deletedItemCount == 1)
        #expect(report.deletedBlobCount == 1)

        let remaining = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        #expect(remaining.count == 1)
        #expect(remaining[0].id == pinnedItem.id)
        #expect(remaining[0].id != expiredItem.id)

        // Pinned item's blob must still be readable
        let pinnedReps = try db.fetchRepresentations(forItemID: pinnedItem.id)
        let loadedPinned = try db.loadRepresentationData(pinnedReps[0])
        #expect(loadedPinned == largePinned)
    }
}
