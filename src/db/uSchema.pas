unit uSchema;

{$mode objfpc}{$H+}

interface

const
  CURRENT_SCHEMA_VERSION = 1;

  PRAGMA_STATEMENTS: array[0..4] of string = (
    'PRAGMA foreign_keys = ON;',
    'PRAGMA journal_mode = WAL;',
    'PRAGMA synchronous = NORMAL;',
    'PRAGMA temp_store = MEMORY;',
    'PRAGMA busy_timeout = 5000;'
  );

  SCHEMA_V1_STATEMENTS: array[0..16] of string = (
    // 1. Registered external disks / volumes
    'CREATE TABLE IF NOT EXISTS disks (' +
    '  id               INTEGER PRIMARY KEY AUTOINCREMENT,' +
    '  uuid             TEXT    NOT NULL UNIQUE,' +
    '  label            TEXT    NOT NULL,' +
    '  fs_label         TEXT,' +
    '  model            TEXT,' +
    '  total_bytes      INTEGER,' +
    '  last_mount_point TEXT,' +
    '  first_seen_at    TEXT    NOT NULL,' +
    '  last_scanned_at  TEXT,' +
    '  notes            TEXT' +
    ');',

    // 2. Scan history
    'CREATE TABLE IF NOT EXISTS scans (' +
    '  id            INTEGER PRIMARY KEY AUTOINCREMENT,' +
    '  disk_id       INTEGER NOT NULL REFERENCES disks(id) ON DELETE CASCADE,' +
    '  root_rel_path TEXT    NOT NULL DEFAULT '''',' +
    '  started_at    TEXT    NOT NULL,' +
    '  finished_at   TEXT,' +
    '  files_seen    INTEGER NOT NULL DEFAULT 0,' +
    '  files_added   INTEGER NOT NULL DEFAULT 0,' +
    '  files_updated INTEGER NOT NULL DEFAULT 0,' +
    '  files_deleted INTEGER NOT NULL DEFAULT 0,' +
    '  status        TEXT    NOT NULL DEFAULT ''running''' +
    '                CHECK (status IN (''running'', ''completed'', ''aborted''))' +
    ');',

    // 3. Cataloged files (soft-deleted via is_present = 0)
    'CREATE TABLE IF NOT EXISTS files (' +
    '  id            INTEGER PRIMARY KEY AUTOINCREMENT,' +
    '  disk_id       INTEGER NOT NULL REFERENCES disks(id) ON DELETE CASCADE,' +
    '  rel_path      TEXT    NOT NULL,' +
    '  dir_path      TEXT    NOT NULL,' +
    '  filename      TEXT    NOT NULL,' +
    '  ext           TEXT    NOT NULL DEFAULT '''',' +
    '  media_type    TEXT    NOT NULL DEFAULT ''other''' +
    '                CHECK (media_type IN (''image'', ''video'', ''audio'', ''other'')),' +
    '  mime_type     TEXT,' +
    '  size_bytes    INTEGER NOT NULL,' +
    '  mtime_unix    INTEGER NOT NULL,' +
    '  partial_hash  TEXT,' +
    '  file_hash     TEXT,' +
    '  hash_algo     TEXT,' +
    '  is_present    INTEGER NOT NULL DEFAULT 1' +
    '                CHECK (is_present IN (0, 1)),' +
    '  last_scan_id  INTEGER REFERENCES scans(id) ON DELETE SET NULL,' +
    '  created_at    TEXT    NOT NULL,' +
    '  updated_at    TEXT    NOT NULL,' +
    '  UNIQUE (disk_id, rel_path)' +
    ');',

    // 4. Optional multimedia metadata
    'CREATE TABLE IF NOT EXISTS media_meta (' +
    '  file_id       INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE,' +
    '  width         INTEGER,' +
    '  height        INTEGER,' +
    '  duration_ms   INTEGER,' +
    '  video_codec   TEXT,' +
    '  audio_codec   TEXT,' +
    '  bitrate_bps   INTEGER,' +
    '  fps           REAL,' +
    '  taken_at      TEXT,' +
    '  camera_make   TEXT,' +
    '  camera_model  TEXT,' +
    '  artist        TEXT,' +
    '  album         TEXT,' +
    '  title         TEXT,' +
    '  track_number  INTEGER,' +
    '  gps_lat       REAL,' +
    '  gps_lon       REAL,' +
    '  meta_source   TEXT CHECK (meta_source IN (''ffprobe'', ''exiftool'', ''native'')),' +
    '  extracted_at  TEXT NOT NULL' +
    ');',

    // 5. Indexes
    'CREATE INDEX IF NOT EXISTS idx_files_size ON files(size_bytes) WHERE is_present = 1;',
    'CREATE INDEX IF NOT EXISTS idx_files_partial_hash ON files(size_bytes, partial_hash) WHERE partial_hash IS NOT NULL AND is_present = 1;',
    'CREATE INDEX IF NOT EXISTS idx_files_hash ON files(file_hash) WHERE file_hash IS NOT NULL AND is_present = 1;',
    'CREATE INDEX IF NOT EXISTS idx_files_type_ext ON files(media_type, ext) WHERE is_present = 1;',
    'CREATE INDEX IF NOT EXISTS idx_files_disk_present ON files(disk_id, is_present);',
    'CREATE INDEX IF NOT EXISTS idx_files_filename ON files(filename COLLATE NOCASE);',
    'CREATE INDEX IF NOT EXISTS idx_media_taken_at ON media_meta(taken_at) WHERE taken_at IS NOT NULL;',
    'CREATE INDEX IF NOT EXISTS idx_media_resolution ON media_meta(width, height) WHERE width IS NOT NULL;',

    // 6. Full-Text Search (FTS5) + sync triggers
    'CREATE VIRTUAL TABLE IF NOT EXISTS files_fts USING fts5(' +
    '  filename,' +
    '  rel_path,' +
    '  content=''files'',' +
    '  content_rowid=''id'',' +
    '  tokenize=''unicode61 remove_diacritics 2''' +
    ');',

    'CREATE TRIGGER IF NOT EXISTS files_ai AFTER INSERT ON files BEGIN' +
    '  INSERT INTO files_fts(rowid, filename, rel_path) VALUES (new.id, new.filename, new.rel_path);' +
    'END;',

    'CREATE TRIGGER IF NOT EXISTS files_ad AFTER DELETE ON files BEGIN' +
    '  INSERT INTO files_fts(files_fts, rowid, filename, rel_path) VALUES (''delete'', old.id, old.filename, old.rel_path);' +
    'END;',

    'CREATE TRIGGER IF NOT EXISTS files_au AFTER UPDATE OF filename, rel_path ON files BEGIN' +
    '  INSERT INTO files_fts(files_fts, rowid, filename, rel_path) VALUES (''delete'', old.id, old.filename, old.rel_path);' +
    '  INSERT INTO files_fts(rowid, filename, rel_path) VALUES (new.id, new.filename, new.rel_path);' +
    'END;',

    'PRAGMA user_version = 1;'
  );

implementation

end.

