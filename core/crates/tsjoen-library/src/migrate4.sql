-- Version 4: what the DJ knows about a track, and crates that fill themselves.
ALTER TABLE tracks ADD COLUMN rating INTEGER NOT NULL DEFAULT 0;   -- 0 to 5 stars
ALTER TABLE tracks ADD COLUMN color INTEGER NOT NULL DEFAULT 0;    -- 0 none, 1 to 8
ALTER TABLE tracks ADD COLUMN comment TEXT NOT NULL DEFAULT '';
-- Lower case, each tag between commas: ",warm-up,vocal,", so a search for one tag is exact.
ALTER TABLE tracks ADD COLUMN tags TEXT NOT NULL DEFAULT '';
CREATE TABLE smart_crates (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  query TEXT NOT NULL,             -- a search, see query.rs
  position INTEGER NOT NULL DEFAULT 0
);
-- The search index also covers comments and tags.
DROP TRIGGER tracks_ai;
DROP TRIGGER tracks_ad;
DROP TRIGGER tracks_au;
DROP TABLE search;
CREATE VIRTUAL TABLE search USING fts5(
  title, artist, album, genre, comment, tags, content='tracks', content_rowid='id',
  tokenize="trigram remove_diacritics 1"
);
INSERT INTO search(search) VALUES ('rebuild');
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
