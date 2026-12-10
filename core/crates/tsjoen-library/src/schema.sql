CREATE TABLE tracks (
  id INTEGER PRIMARY KEY,
  path TEXT NOT NULL UNIQUE,
  size INTEGER NOT NULL,
  modified INTEGER NOT NULL,      -- Unix seconds
  title TEXT NOT NULL,
  artist TEXT NOT NULL DEFAULT '',
  album TEXT NOT NULL DEFAULT '',
  genre TEXT NOT NULL DEFAULT '',
  duration REAL NOT NULL DEFAULT 0, -- seconds
  added INTEGER NOT NULL,
  missing INTEGER NOT NULL DEFAULT 0,
  -- Analysis. Positions inside the JSON are source samples.
  analysis_version INTEGER NOT NULL DEFAULT 0, -- 0 = not analysed, negative = failed with that version
  bpm REAL,
  key_code TEXT,
  energy INTEGER,
  lufs REAL,
  grid TEXT,
  grid_locked INTEGER NOT NULL DEFAULT 0,      -- 1 = edited by the user, never overwritten
  sections TEXT,
  vocals TEXT,
  -- Use
  plays INTEGER NOT NULL DEFAULT 0,
  last_played INTEGER
);
CREATE TABLE cues (
  track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  slot INTEGER NOT NULL,
  sample REAL NOT NULL,
  PRIMARY KEY (track_id, slot)
);
CREATE TABLE crates (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  position INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE crate_tracks (
  crate_id INTEGER NOT NULL REFERENCES crates(id) ON DELETE CASCADE,
  track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  PRIMARY KEY (crate_id, track_id)
);
CREATE TABLE folders (path TEXT PRIMARY KEY);
CREATE VIRTUAL TABLE search USING fts5(
  title, artist, album, genre, content='tracks', content_rowid='id',
  tokenize="trigram remove_diacritics 1"
);
CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
  INSERT INTO search(rowid, title, artist, album, genre)
  VALUES (new.id, new.title, new.artist, new.album, new.genre);
END;
CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
  INSERT INTO search(search, rowid, title, artist, album, genre)
  VALUES ('delete', old.id, old.title, old.artist, old.album, old.genre);
END;
CREATE TRIGGER tracks_au AFTER UPDATE OF title, artist, album, genre ON tracks BEGIN
  INSERT INTO search(search, rowid, title, artist, album, genre)
  VALUES ('delete', old.id, old.title, old.artist, old.album, old.genre);
  INSERT INTO search(rowid, title, artist, album, genre)
  VALUES (new.id, new.title, new.artist, new.album, new.genre);
END;
