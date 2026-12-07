import Foundation
import GRDB

enum Migrations {
  static func makeMigrator() -> DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("001_accepted_text_and_fts") { database in
      try database.execute(
        sql: """
          CREATE TABLE clips (
              id INTEGER PRIMARY KEY,
              uuid TEXT NOT NULL UNIQUE,
              kind INTEGER NOT NULL,
              hash_version INTEGER NOT NULL,
              dedupe_hash BLOB NOT NULL,
              representation_set_hash BLOB NOT NULL,
              byte_count INTEGER NOT NULL CHECK (byte_count >= 0),
              created_at INTEGER NOT NULL,
              last_seen_at INTEGER NOT NULL,
              copy_count INTEGER NOT NULL DEFAULT 1 CHECK (copy_count >= 1),
              is_pinned INTEGER NOT NULL DEFAULT 0 CHECK (is_pinned IN (0, 1)),
              is_favorite INTEGER NOT NULL DEFAULT 0 CHECK (is_favorite IN (0, 1)),
              deleted_at INTEGER
          );

          CREATE UNIQUE INDEX clips_live_dedupe_hash
              ON clips(hash_version, dedupe_hash)
              WHERE deleted_at IS NULL;

          CREATE INDEX clips_timeline
              ON clips(is_pinned DESC, last_seen_at DESC, id DESC)
              WHERE deleted_at IS NULL;

          CREATE TABLE clip_representations (
              id INTEGER PRIMARY KEY,
              clip_id INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
              item_index INTEGER NOT NULL DEFAULT 0 CHECK (item_index >= 0),
              uti TEXT NOT NULL,
              inline_text TEXT NOT NULL,
              byte_count INTEGER NOT NULL CHECK (byte_count >= 0),
              sha256 BLOB NOT NULL,
              created_at INTEGER NOT NULL,
              UNIQUE (clip_id, item_index, uti)
          );

          CREATE TABLE search_documents (
              clip_id INTEGER PRIMARY KEY REFERENCES clips(id) ON DELETE CASCADE,
              body TEXT NOT NULL DEFAULT '',
              updated_at INTEGER NOT NULL
          );

          CREATE VIRTUAL TABLE clip_fts USING fts5(
              body,
              content='search_documents',
              content_rowid='clip_id',
              tokenize='unicode61 remove_diacritics 2',
              prefix='2 3 4'
          );

          CREATE TRIGGER search_documents_ai AFTER INSERT ON search_documents BEGIN
              INSERT INTO clip_fts(rowid, body)
              VALUES (new.clip_id, new.body);
          END;

          CREATE TRIGGER search_documents_ad AFTER DELETE ON search_documents BEGIN
              INSERT INTO clip_fts(clip_fts, rowid, body)
              VALUES ('delete', old.clip_id, old.body);
          END;

          CREATE TRIGGER search_documents_au AFTER UPDATE ON search_documents BEGIN
              INSERT INTO clip_fts(clip_fts, rowid, body)
              VALUES ('delete', old.clip_id, old.body);
              INSERT INTO clip_fts(rowid, body)
              VALUES (new.clip_id, new.body);
          END;
          """)
    }

    migrator.registerMigration("002_application_sources_and_search") { database in
      try database.execute(
        sql: """
          CREATE TABLE applications (
              id INTEGER PRIMARY KEY,
              bundle_id TEXT NOT NULL UNIQUE,
              display_name TEXT NOT NULL,
              first_seen_at INTEGER NOT NULL,
              last_seen_at INTEGER NOT NULL
          );

          CREATE TABLE clip_application_sources (
              clip_id INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
              application_id INTEGER NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
              provenance INTEGER NOT NULL,
              first_seen_at INTEGER NOT NULL,
              last_seen_at INTEGER NOT NULL,
              copy_count INTEGER NOT NULL DEFAULT 1 CHECK (copy_count >= 1),
              PRIMARY KEY (clip_id, application_id, provenance)
          );

          CREATE INDEX clip_sources_app_recent
              ON clip_application_sources(application_id, last_seen_at DESC, clip_id);

          ALTER TABLE clips
              ADD COLUMN latest_application_id INTEGER REFERENCES applications(id) ON DELETE SET NULL;
          ALTER TABLE clips
              ADD COLUMN latest_source_provenance INTEGER NOT NULL DEFAULT 0;

          DROP TRIGGER search_documents_ai;
          DROP TRIGGER search_documents_ad;
          DROP TRIGGER search_documents_au;
          DROP TABLE clip_fts;

          ALTER TABLE search_documents
              ADD COLUMN applications TEXT NOT NULL DEFAULT '';

          CREATE VIRTUAL TABLE clip_fts USING fts5(
              body,
              applications,
              content='search_documents',
              content_rowid='clip_id',
              tokenize='unicode61 remove_diacritics 2',
              prefix='2 3 4'
          );

          CREATE TRIGGER search_documents_ai AFTER INSERT ON search_documents BEGIN
              INSERT INTO clip_fts(rowid, body, applications)
              VALUES (new.clip_id, new.body, new.applications);
          END;

          CREATE TRIGGER search_documents_ad AFTER DELETE ON search_documents BEGIN
              INSERT INTO clip_fts(clip_fts, rowid, body, applications)
              VALUES ('delete', old.clip_id, old.body, old.applications);
          END;

          CREATE TRIGGER search_documents_au AFTER UPDATE ON search_documents BEGIN
              INSERT INTO clip_fts(clip_fts, rowid, body, applications)
              VALUES ('delete', old.clip_id, old.body, old.applications);
              INSERT INTO clip_fts(rowid, body, applications)
              VALUES (new.clip_id, new.body, new.applications);
          END;

          INSERT INTO clip_fts(clip_fts) VALUES ('rebuild');
          """)
    }

    migrator.registerMigration("003_clip_lifecycle_actions") { database in
      try database.execute(
        sql: """
          ALTER TABLE clips ADD COLUMN last_used_at INTEGER;
          ALTER TABLE clips
              ADD COLUMN use_count INTEGER NOT NULL DEFAULT 0 CHECK (use_count >= 0);
          """)
    }

    migrator.registerMigration("004_image_attachments") { database in
      try database.execute(
        sql: """
          CREATE TABLE attachments (
              id INTEGER PRIMARY KEY,
              sha256 BLOB NOT NULL UNIQUE,
              uti TEXT NOT NULL,
              byte_count INTEGER NOT NULL CHECK (byte_count > 0),
              width INTEGER NOT NULL CHECK (width > 0),
              height INTEGER NOT NULL CHECK (height > 0),
              relative_path TEXT NOT NULL UNIQUE,
              created_at INTEGER NOT NULL
          );

          ALTER TABLE clip_representations
              ADD COLUMN attachment_id INTEGER REFERENCES attachments(id) ON DELETE CASCADE;
          """)
    }

    migrator.registerMigration("005_organization") { database in
      try database.execute(
        sql: """
          CREATE TABLE collections (
              id INTEGER PRIMARY KEY,
              uuid TEXT NOT NULL UNIQUE,
              name TEXT NOT NULL CHECK (length(trim(name)) > 0),
              parent_id INTEGER REFERENCES collections(id) ON DELETE SET NULL,
              position INTEGER NOT NULL DEFAULT 0,
              created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL,
              deleted_at INTEGER
          );

          CREATE TABLE collection_items (
              collection_id INTEGER NOT NULL REFERENCES collections(id) ON DELETE CASCADE,
              clip_id INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
              position INTEGER NOT NULL DEFAULT 0,
              added_at INTEGER NOT NULL,
              PRIMARY KEY (collection_id, clip_id)
          );
          CREATE INDEX collection_items_order
              ON collection_items(collection_id, position, added_at, clip_id);

          CREATE TABLE tags (
              id INTEGER PRIMARY KEY,
              uuid TEXT NOT NULL UNIQUE,
              name TEXT NOT NULL,
              normalized TEXT NOT NULL,
              parent_id INTEGER REFERENCES tags(id) ON DELETE SET NULL,
              created_at INTEGER NOT NULL
          );
          CREATE UNIQUE INDEX tags_unique_sibling
              ON tags(COALESCE(parent_id, 0), normalized);

          CREATE TABLE clip_tags (
              clip_id INTEGER NOT NULL REFERENCES clips(id) ON DELETE CASCADE,
              tag_id INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
              PRIMARY KEY (clip_id, tag_id)
          );
          CREATE INDEX clip_tags_tag ON clip_tags(tag_id, clip_id);

          CREATE TABLE saved_queries (
              id INTEGER PRIMARY KEY,
              uuid TEXT NOT NULL UNIQUE,
              name TEXT NOT NULL CHECK (length(trim(name)) > 0),
              query_version INTEGER NOT NULL,
              query_text TEXT NOT NULL,
              created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL,
              deleted_at INTEGER
          );
          """)
    }

    // M3 slice 4 (ADR-0005 §3-4): searchable OCR. Adds ONLY the `ocr`
    // column to search_documents plus the FTS rebuild (002 is the
    // template), plus the crash-resumable `image_ocr_jobs` queue whose
    // status is the pending/indexed/withheld tri-state. Titles, notes,
    // filenames and the rest of the schema-doc projection arrive with
    // their own producing features per the minimal-migration rule.
    migrator.registerMigration("006_ocr_search") { database in
      try database.execute(
        sql: """
          ALTER TABLE search_documents
              ADD COLUMN ocr TEXT NOT NULL DEFAULT '';

          DROP TRIGGER search_documents_ai;
          DROP TRIGGER search_documents_ad;
          DROP TRIGGER search_documents_au;
          DROP TABLE clip_fts;

          CREATE VIRTUAL TABLE clip_fts USING fts5(
              body,
              ocr,
              applications,
              content='search_documents',
              content_rowid='clip_id',
              tokenize='unicode61 remove_diacritics 2',
              prefix='2 3 4'
          );

          CREATE TRIGGER search_documents_ai AFTER INSERT ON search_documents BEGIN
              INSERT INTO clip_fts(rowid, body, ocr, applications)
              VALUES (new.clip_id, new.body, new.ocr, new.applications);
          END;

          CREATE TRIGGER search_documents_ad AFTER DELETE ON search_documents BEGIN
              INSERT INTO clip_fts(clip_fts, rowid, body, ocr, applications)
              VALUES ('delete', old.clip_id, old.body, old.ocr, old.applications);
          END;

          CREATE TRIGGER search_documents_au AFTER UPDATE ON search_documents BEGIN
              INSERT INTO clip_fts(clip_fts, rowid, body, ocr, applications)
              VALUES ('delete', old.clip_id, old.body, old.ocr, old.applications);
              INSERT INTO clip_fts(rowid, body, ocr, applications)
              VALUES (new.clip_id, new.body, new.ocr, new.applications);
          END;

          INSERT INTO clip_fts(clip_fts) VALUES ('rebuild');

          CREATE TABLE image_ocr_jobs (
              clip_id INTEGER PRIMARY KEY REFERENCES clips(id) ON DELETE CASCADE,
              status INTEGER NOT NULL DEFAULT 0 CHECK (status IN (0, 1, 2)),
              attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
              updated_at INTEGER NOT NULL
          );
          CREATE INDEX image_ocr_jobs_pending
              ON image_ocr_jobs(status, updated_at, clip_id);
          """)
      // Backfill: every live image clip awaits its first background scan.
      // Status 0 is OCRJobStatus.pending; kind 2 is ClipKind.image.
      let nowMilliseconds = Int64((Date.now.timeIntervalSince1970 * 1_000).rounded())
      try database.execute(
        sql: """
          INSERT OR IGNORE INTO image_ocr_jobs (clip_id, status, attempts, updated_at)
          SELECT id, 0, 0, ? FROM clips WHERE kind = 2 AND deleted_at IS NULL
          """,
        arguments: [nowMilliseconds]
      )
    }

    // M4: reusable user-authored Snippets, stored separately from `clips` so
    // retention sweeps never expire them and edits never mutate history.
    migrator.registerMigration("007_snippets") { database in
      try database.execute(
        sql: """
          CREATE TABLE snippets (
              id INTEGER PRIMARY KEY,
              uuid TEXT NOT NULL UNIQUE,
              title TEXT NOT NULL CHECK (length(trim(title)) > 0),
              keyword TEXT,
              body TEXT NOT NULL CHECK (length(body) > 0),
              is_code INTEGER NOT NULL DEFAULT 0 CHECK (is_code IN (0, 1)),
              use_count INTEGER NOT NULL DEFAULT 0 CHECK (use_count >= 0),
              created_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL,
              last_used_at INTEGER
          );
          CREATE UNIQUE INDEX snippets_unique_keyword
              ON snippets(lower(keyword))
              WHERE keyword IS NOT NULL AND length(trim(keyword)) > 0;
          """)
    }
    return migrator
  }
}
