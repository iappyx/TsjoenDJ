//! Turns what the user types into SQL.
//!
//! Plain words match anywhere in title, artist, album, genre, tags or comment. Fields narrow it
//! down: `bpm:120-126`, `bpm:>130`, `key:8A,9A`, `energy:>6`, `genre:house`, `artist:…`,
//! `played:no`, `rating:4-5`, `color:red`, `tag:warm-up`, `comment:…`, `new:30` (added in the
//! last 30 days) and `rested:30` (not played for 30 days). Values with spaces go in quotes:
//! `genre:"deep house"`. Anything malformed is ignored, so the list never breaks while typing.
use rusqlite::types::Value;
use std::fmt::Write;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Sort {
    Title,
    Artist,
    Bpm,
    Key,
    Energy,
    Duration,
    Genre,
    Added,
    Rating,
    /// Order within a crate; newest first elsewhere.
    Manual,
}

pub(crate) struct Query {
    pub sql: String,
    pub params: Vec<Value>,
}

fn range(column: &str, text: &str, sql: &mut String, params: &mut Vec<Value>) {
    // Many countries write 124,5.
    let num = |s: &str| s.trim().replace(',', ".").parse::<f64>().ok().filter(|v| v.is_finite());
    let mut add = |op: &str, v: f64| {
        let _ = write!(sql, " AND t.{column} {op} ?");
        params.push(v.into());
    };
    if let Some(v) = text.strip_prefix('>').and_then(num) {
        add(">", v);
    } else if let Some(v) = text.strip_prefix('<').and_then(num) {
        add("<", v);
    } else if let Some((a, b)) = text.split_once('-').and_then(|(a, b)| Some((num(a)?, num(b)?))) {
        add(">=", a);
        add("<=", b);
    } else if let Some(v) = num(text) {
        add(">=", v - 0.5);
        add("<", v + 0.5);
    }
}

/// Words of a search; `field:"two words"` and `"two words"` stay together, without the quotes.
/// Field names are lower case, so `BPM:128` works; control characters such as NUL are dropped.
fn tokens(text: &str) -> Vec<String> {
    let mut out = vec![];
    let mut word = String::new();
    let mut quoted = false;
    for c in text.chars() {
        match c {
            '"' => quoted = !quoted,
            c if c.is_control() && !c.is_whitespace() => {}
            c if c.is_whitespace() && !quoted => {
                if !word.is_empty() {
                    out.push(std::mem::take(&mut word));
                }
            }
            c => word.push(c),
        }
    }
    if !word.is_empty() {
        out.push(word);
    }
    for token in &mut out {
        if let Some((field, _)) = token.split_once(':') {
            let lower = field.to_lowercase();
            token.replace_range(..field.len(), &lower);
        }
    }
    out
}

/// Unix seconds `days` days ago; `None` for numbers too large to mean anything.
fn days_ago(text: &str) -> Option<i64> {
    let days = text.trim().parse::<i64>().ok().filter(|d| *d >= 0)?;
    crate::now().checked_sub(days.checked_mul(86_400)?)
}

/// `FROM … WHERE …` for a search, without an order.
fn filter(text: &str, crate_id: Option<i64>) -> Query {
    let mut sql = String::from(" FROM tracks t");
    let mut params: Vec<Value> = vec![];
    if let Some(id) = crate_id {
        sql.push_str(" JOIN crate_tracks c ON c.track_id = t.id AND c.crate_id = ?");
        params.push(id.into());
    }
    sql.push_str(" WHERE 1");
    let mut words = vec![];
    for token in tokens(text) {
        let token = token.as_str();
        // `%` and `_` are searched for as they are, not as wildcards.
        let like = |s: &str| format!("%{}%", s.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_"));
        match token.split_once(':') {
            Some((_, "")) => {}
            Some(("bpm", v)) => range("bpm", v, &mut sql, &mut params),
            Some(("energy", v)) => range("energy", v, &mut sql, &mut params),
            Some(("key", v)) => {
                let keys: Vec<_> = v.split(',').filter(|k| !k.is_empty()).map(str::to_uppercase).collect();
                let _ = write!(sql, " AND t.key_code IN ({})", vec!["?"; keys.len()].join(","));
                params.extend(keys.into_iter().map(Value::from));
            }
            Some((field @ ("genre" | "artist" | "album" | "title"), v)) => {
                let _ = write!(sql, " AND t.{field} LIKE ? ESCAPE '\\'");
                params.push(like(v).into());
            }
            Some(("played", v)) => {
                sql.push_str(if v.starts_with('n') { " AND t.plays = 0" } else { " AND t.plays > 0" });
            }
            Some(("rating", v)) => range("rating", v, &mut sql, &mut params),
            Some(("color" | "colour", v)) => {
                let n = if v == "none" {
                    Some(0)
                } else {
                    crate::COLORS.iter().position(|c| *c == v.to_lowercase()).map(|i| i + 1)
                };
                if let Some(n) = n {
                    sql.push_str(" AND t.color = ?");
                    params.push((n as i64).into());
                }
            }
            Some(("tag", v)) => {
                sql.push_str(" AND instr(t.tags, ?) > 0");
                params.push(format!(",{},", crate::tag(v)).into());
            }
            Some(("comment", v)) => {
                sql.push_str(" AND t.comment LIKE ? ESCAPE '\\'");
                params.push(like(v).into());
            }
            Some(("new", v)) => {
                if let Some(since) = days_ago(v) {
                    sql.push_str(" AND t.added >= ?");
                    params.push(since.into());
                }
            }
            Some(("rested", v)) => {
                if let Some(since) = days_ago(v) {
                    sql.push_str(" AND (t.last_played IS NULL OR t.last_played < ?)");
                    params.push(since.into());
                }
            }
            _ if token.chars().count() >= 3 => words.push(token.to_string()),
            // The trigram index needs three letters; shorter words go the slow way, and only through
            // title and artist: all six fields take twice as long, over the 16 ms a keystroke may.
            _ => {
                params.push(like(token).into());
                let n = params.len();
                let _ = write!(sql, " AND (t.title LIKE ?{n} ESCAPE '\\' OR t.artist LIKE ?{n} ESCAPE '\\')");
            }
        }
    }
    if !words.is_empty() {
        sql.push_str(" AND t.id IN (SELECT rowid FROM search WHERE search MATCH ?)");
        params
            .push(words.iter().map(|w| format!("\"{}\"", w.replace('"', "\"\""))).collect::<Vec<_>>().join(" ").into());
    }
    Query { sql, params }
}

/// The tracks a search finds, in order, at most `limit`.
pub(crate) fn build(text: &str, sort: Sort, descending: bool, crate_id: Option<i64>, limit: u32) -> Query {
    let Query { sql: from, params } = filter(text, crate_id);
    let up = !descending;
    // Each order has an index (see schema.sql) and is the same direction throughout, so the
    // index gives the rows in order. Empty values come last.
    let (index, order) = match sort {
        Sort::Manual if crate_id.is_some() => ("", "c.position, t.id"),
        // Newest first, the order they came in.
        Sort::Manual if up => ("tracks_added", "t.added DESC, t.id DESC"),
        Sort::Manual | Sort::Added => ("tracks_added", "t.added, t.id"),
        Sort::Title => ("tracks_title", "t.title COLLATE NOCASE, t.id"),
        Sort::Artist => ("tracks_artist", "t.artist COLLATE NOCASE, t.title COLLATE NOCASE, t.id"),
        Sort::Genre => ("tracks_genre", "t.genre COLLATE NOCASE, t.title COLLATE NOCASE, t.id"),
        Sort::Rating => ("tracks_rating", "t.rating, t.title COLLATE NOCASE, t.id"),
        Sort::Duration => ("tracks_duration", "t.duration, t.id"),
        Sort::Bpm if up => ("tracks_bpm_up", "t.bpm IS NULL, t.bpm, t.id"),
        Sort::Bpm => ("tracks_bpm", "t.bpm, t.id"),
        // 2A sorts before 10A.
        Sort::Key if up => ("tracks_key_up", "t.key_code IS NULL, CAST(t.key_code AS INTEGER), t.key_code, t.id"),
        Sort::Key => ("tracks_key", "CAST(t.key_code AS INTEGER), t.key_code, t.id"),
        Sort::Energy if up => ("tracks_energy_up", "t.energy IS NULL, t.energy, t.id"),
        Sort::Energy => ("tracks_energy", "t.energy, t.id"),
    };
    // The newest-first order has its direction already.
    let order = if descending && !(sort == Sort::Manual && crate_id.is_none()) {
        order.split(", ").map(|o| format!("{o} DESC")).collect::<Vec<_>>().join(", ")
    } else {
        order.to_string()
    };
    // With words, SQLite would rather sort everything the text index finds; going down the
    // index of the order and stopping at `limit` is faster for common words, and still
    // quick for rare ones.
    let hint = if crate_id.is_none() && !index.is_empty() && from.contains(" MATCH ") {
        format!(" INDEXED BY {index}")
    } else {
        String::new()
    };
    let from = from.replacen(" FROM tracks t", &format!(" FROM tracks t{hint}"), 1);
    Query { sql: format!("SELECT {}{from} ORDER BY {order} LIMIT {limit}", crate::COLUMNS), params }
}

/// `SELECT count(*)` of the tracks a search finds.
pub(crate) fn count(text: &str) -> Query {
    let Query { sql, params } = filter(text, None);
    Query { sql: format!("SELECT count(*){sql}"), params }
}
