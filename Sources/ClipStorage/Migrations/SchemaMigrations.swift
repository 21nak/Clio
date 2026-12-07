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

        return migrator
    }
}
