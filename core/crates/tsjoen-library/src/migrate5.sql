-- Version 5: files that changed, and an index for each order of the list.
-- 1 = the file changed after the DJ set cues or a grid on it: they may be off now.
ALTER TABLE tracks ADD COLUMN check_cues INTEGER NOT NULL DEFAULT 0;
-- 1 = the file changed; the app still has to drop its waveform and decoded copy.
ALTER TABLE tracks ADD COLUMN stale INTEGER NOT NULL DEFAULT 0;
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
