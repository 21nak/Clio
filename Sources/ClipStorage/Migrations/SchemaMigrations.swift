import ClipCore
import Foundation
import GRDB

enum SchemaMigrations {
    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial") { db in
            try db.execute(sql: """
                CREATE TABLE clip_items (
                    id TEXT PRIMARY KEY NOT NULL,
                    content_hash TEXT NOT NULL UNIQUE,
                    content_type TEXT NOT NULL,
                    title TEXT NOT NULL,
                    plain_text TEXT,
                    ocr_text TEXT,
                    source_bundle_id TEXT,
                    source_app_name TEXT,
                    preview_meta_json TEXT,
                    thumbnail_path TEXT,
                    byte_size INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    last_copied_at REAL NOT NULL
                );
                CREATE INDEX idx_clip_items_last_copied_at ON clip_items(last_copied_at DESC);
                CREATE INDEX idx_clip_items_content_type ON clip_items(content_type);

                CREATE TABLE clip_representations (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    item_id TEXT NOT NULL REFERENCES clip_items(id) ON DELETE CASCADE,
                    uti TEXT NOT NULL,
                    inline_data BLOB,
                    blob_hash TEXT,
                    byte_size INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_clip_reps_item_id ON clip_representations(item_id);
                CREATE INDEX idx_clip_reps_blob_hash ON clip_representations(blob_hash);

                CREATE TABLE pinboards (
                    id TEXT PRIMARY KEY NOT NULL,
                    name TEXT NOT NULL,
                    color_hex TEXT NOT NULL,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL
                );

                CREATE TABLE pinboard_items (
                    pinboard_id TEXT NOT NULL REFERENCES pinboards(id) ON DELETE CASCADE,
                    item_id TEXT NOT NULL REFERENCES clip_items(id) ON DELETE CASCADE,
                    sort_order INTEGER NOT NULL DEFAULT 0,
                    pinned_at REAL NOT NULL,
                    PRIMARY KEY (pinboard_id, item_id)
                );
                CREATE INDEX idx_pinboard_items_item_id ON pinboard_items(item_id);

                CREATE VIRTUAL TABLE clip_items_fts USING fts5(
                    title,
                    plain_text,
                    ocr_text,
                    source_app_name,
                    content='clip_items',
                    content_rowid='rowid',
                    tokenize='trigram'
                );

                CREATE TRIGGER clip_items_ai AFTER INSERT ON clip_items BEGIN
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;

                CREATE TRIGGER clip_items_ad AFTER DELETE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                END;

                CREATE TRIGGER clip_items_au AFTER UPDATE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;
                """)
        }

        migrator.registerMigration("v2_deduplication_management", foreignKeyChecks: .deferred) { db in
            try db.execute(sql: """
                DROP TRIGGER IF EXISTS clip_items_ai;
                DROP TRIGGER IF EXISTS clip_items_ad;
                DROP TRIGGER IF EXISTS clip_items_au;

                CREATE TABLE clip_items_new (
                    id TEXT PRIMARY KEY NOT NULL,
                    content_hash TEXT NOT NULL,
                    dedup_key TEXT,
                    content_type TEXT NOT NULL,
                    title TEXT NOT NULL,
                    plain_text TEXT,
                    ocr_text TEXT,
                    source_bundle_id TEXT,
                    source_app_name TEXT,
                    preview_meta_json TEXT,
                    thumbnail_path TEXT,
                    byte_size INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    last_copied_at REAL NOT NULL,
                    duplicate_count INTEGER NOT NULL DEFAULT 0
                );

                INSERT INTO clip_items_new (
                    id, content_hash, dedup_key, content_type, title, plain_text, ocr_text,
                    source_bundle_id, source_app_name, preview_meta_json,
                    thumbnail_path, byte_size, created_at, last_copied_at, duplicate_count
                )
                SELECT
                    id, content_hash, content_hash, content_type, title, plain_text, ocr_text,
                    source_bundle_id, source_app_name, preview_meta_json,
                    thumbnail_path, byte_size, created_at, last_copied_at, 0
                FROM clip_items;

                DROP TABLE clip_items;
                ALTER TABLE clip_items_new RENAME TO clip_items;

                CREATE INDEX idx_clip_items_last_copied_at ON clip_items(last_copied_at DESC);
                CREATE INDEX idx_clip_items_content_type ON clip_items(content_type);
                CREATE INDEX idx_clip_items_content_hash ON clip_items(content_hash);
                CREATE INDEX idx_clip_items_dedup_key ON clip_items(dedup_key);

                CREATE TRIGGER clip_items_ai AFTER INSERT ON clip_items BEGIN
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;

                CREATE TRIGGER clip_items_ad AFTER DELETE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                END;

                CREATE TRIGGER clip_items_au AFTER UPDATE ON clip_items BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;

                INSERT INTO clip_items_fts(clip_items_fts) VALUES('rebuild');
                """)
        }

        migrator.registerMigration("v3_reclassify_images") { db in
            // 1. Reclassify single-image-file entries previously stored as `.file`
            let fileRows = try Row.fetchAll(
                db,
                sql: "SELECT id, preview_meta_json FROM clip_items WHERE content_type = 'file'"
            )
            for row in fileRows {
                let id: String = row["id"]
                let metaJSON: String? = row["preview_meta_json"]
                var meta = PreviewMetadata.fromJSONString(metaJSON)
                if let paths = meta.filePaths,
                   paths.count == 1,
                   let singlePath = paths.first,
                   ImageTypeSupport.isImageFilePath(singlePath) {
                    if meta.imageFormat == nil {
                        let ext = URL(fileURLWithPath: singlePath).pathExtension
                        meta.imageFormat = ImageTypeSupport.formatName(forFileExtension: ext)
                    }
                    try db.execute(
                        sql: "UPDATE clip_items SET content_type = 'image', preview_meta_json = ? WHERE id = ?",
                        arguments: [meta.toJSONString(), id]
                    )
                }
            }

            // 2. Reclassify composite image copies (e.g. browser/IM Copy Image) previously stored as text/html/link
            let candidateRows = try Row.fetchAll(
                db,
                sql: "SELECT id, preview_meta_json FROM clip_items WHERE content_type IN ('text', 'html', 'link')"
            )
            for row in candidateRows {
                let id: String = row["id"]
                let utis = try String.fetchAll(
                    db,
                    sql: "SELECT uti FROM clip_representations WHERE item_id = ?",
                    arguments: [id]
                )
                guard !utis.contains("public.rtf"),
                      let imageUTI = utis.first(where: { ImageTypeSupport.isImageUTI($0) }) else {
                    continue
                }
                let metaJSON: String? = row["preview_meta_json"]
                var meta = PreviewMetadata.fromJSONString(metaJSON)
                if meta.imageFormat == nil {
                    meta.imageFormat = ImageTypeSupport.formatName(forUTI: imageUTI)
                }
                try db.execute(
                    sql: "UPDATE clip_items SET content_type = 'image', preview_meta_json = ? WHERE id = ?",
                    arguments: [meta.toJSONString(), id]
                )
            }
        }

        migrator.registerMigration("v4_pinyin_search") { db in
            try db.execute(sql: """
                CREATE TABLE clip_pinyin (
                    item_id TEXT PRIMARY KEY REFERENCES clip_items(id) ON DELETE CASCADE,
                    keys TEXT NOT NULL
                ) WITHOUT ROWID;

                INSERT INTO clip_pinyin
                    SELECT id, clio_pinyin(title, plain_text, ocr_text, source_app_name) FROM clip_items;

                CREATE TRIGGER clip_pinyin_ai AFTER INSERT ON clip_items BEGIN
                    INSERT INTO clip_pinyin VALUES (
                        new.id, clio_pinyin(new.title, new.plain_text, new.ocr_text, new.source_app_name)
                    );
                END;

                CREATE TRIGGER clip_pinyin_au AFTER UPDATE OF title, plain_text, ocr_text, source_app_name ON clip_items
                WHEN old.title IS NOT new.title OR old.plain_text IS NOT new.plain_text
                  OR old.ocr_text IS NOT new.ocr_text OR old.source_app_name IS NOT new.source_app_name
                BEGIN
                    UPDATE clip_pinyin SET keys = clio_pinyin(new.title, new.plain_text, new.ocr_text, new.source_app_name)
                    WHERE item_id = new.id;
                END;
                """)
        }

        migrator.registerMigration("v5_filter_fts_updates") { db in
            try db.execute(sql: """
                DROP TRIGGER clip_items_au;
                CREATE TRIGGER clip_items_au AFTER UPDATE OF title, plain_text, ocr_text, source_app_name ON clip_items
                WHEN old.title IS NOT new.title OR old.plain_text IS NOT new.plain_text
                  OR old.ocr_text IS NOT new.ocr_text OR old.source_app_name IS NOT new.source_app_name
                BEGIN
                    INSERT INTO clip_items_fts(clip_items_fts, rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES ('delete', old.rowid, old.title, old.plain_text, old.ocr_text, old.source_app_name);
                    INSERT INTO clip_items_fts(rowid, title, plain_text, ocr_text, source_app_name)
                    VALUES (new.rowid, new.title, new.plain_text, new.ocr_text, new.source_app_name);
                END;
                """)
        }

        return migrator
    }
}
