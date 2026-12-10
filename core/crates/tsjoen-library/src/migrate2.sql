-- Version 2: what was played when.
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
