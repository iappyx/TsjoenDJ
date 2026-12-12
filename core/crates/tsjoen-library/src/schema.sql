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
  last_played INTEGER,
  -- What the DJ knows about a track
  rating INTEGER NOT NULL DEFAULT 0,   -- 0 to 5 stars
  color INTEGER NOT NULL DEFAULT 0,    -- 0 none, 1 to 8
  comment TEXT NOT NULL DEFAULT '',
  -- Lower case, each tag between commas: ",warm-up,vocal,", so a search for one tag is exact.
  tags TEXT NOT NULL DEFAULT '',
  -- 1 = the file changed after the DJ set cues or a grid on it: they may be off now.
  check_cues INTEGER NOT NULL DEFAULT 0,
  -- 1 = the file changed; the app still has to drop its waveform and decoded copy.
  stale INTEGER NOT NULL DEFAULT 0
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
-- What was played when.
CREATE TABLE sets (
  id INTEGER PRIMARY KEY,
  started INTEGER NOT NULL        -- Unix seconds
);
CREATE TABLE set_tracks (
  set_id INTEGER NOT NULL REFERENCES sets(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  started INTEGER NOT NULL,
  PRIMARY KEY (set_id, position)
);
-- Crates that fill themselves.
CREATE TABLE smart_crates (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  query TEXT NOT NULL,             -- a search, see query.rs
  position INTEGER NOT NULL DEFAULT 0
);
CREATE VIRTUAL TABLE search USING fts5(
  title, artist, album, genre, comment, tags, content='tracks', content_rowid='id',
  tokenize="trigram remove_diacritics 1"
);
CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
  INSERT INTO search(rowid, title, artist, album, genre, comment, tags)
  VALUES (new.id, new.title, new.artist, new.album, new.genre, new.comment, new.tags);
END;
CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
  INSERT INTO search(search, rowid, title, artist, album, genre, comment, tags)
  VALUES ('delete', old.id, old.title, old.artist, old.album, old.genre, old.comment, old.tags);
END;
CREATE TRIGGER tracks_au AFTER UPDATE OF title, artist, album, genre, comment, tags ON tracks BEGIN
  INSERT INTO search(search, rowid, title, artist, album, genre, comment, tags)
  VALUES ('delete', old.id, old.title, old.artist, old.album, old.genre, old.comment, old.tags);
  INSERT INTO search(rowid, title, artist, album, genre, comment, tags)
  VALUES (new.id, new.title, new.artist, new.album, new.genre, new.comment, new.tags);
END;
-- One index for each order of the list, see query.rs. Columns that can be empty have a second
-- one that puts the empty ones last when going up.
CREATE INDEX tracks_added ON tracks(added);
CREATE INDEX tracks_title ON tracks(title COLLATE NOCASE);
CREATE INDEX tracks_artist ON tracks(artist COLLATE NOCASE, title COLLATE NOCASE);
CREATE INDEX tracks_genre ON tracks(genre COLLATE NOCASE, title COLLATE NOCASE);
CREATE INDEX tracks_rating ON tracks(rating, title COLLATE NOCASE);
CREATE INDEX tracks_duration ON tracks(duration);
CREATE INDEX tracks_bpm ON tracks(bpm);
CREATE INDEX tracks_bpm_up ON tracks(bpm IS NULL, bpm);
CREATE INDEX tracks_key ON tracks(CAST(key_code AS INTEGER), key_code);
CREATE INDEX tracks_key_up ON tracks(key_code IS NULL, CAST(key_code AS INTEGER), key_code);
CREATE INDEX tracks_energy ON tracks(energy);
CREATE INDEX tracks_energy_up ON tracks(energy IS NULL, energy);
-- The highest track number known to be used: a number is never used twice, because waveforms,
-- decoded copies and set logs go by it.
CREATE TABLE track_ids (floor INTEGER NOT NULL);
INSERT INTO track_ids VALUES (0);
CREATE TRIGGER tracks_used AFTER DELETE ON tracks BEGIN
  UPDATE track_ids SET floor = max(floor, old.id);
END;
