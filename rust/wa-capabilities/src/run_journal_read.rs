//! THE NODE'S RUN JOURNAL, READ BY A CONSOLE (mission console-stream, end state 7).
//!
//! Measured 08/12 (Victor's screenshot of the factory session): a turn the NODE runs for a session - a
//! self-wake its tick dispatched, a sentinel wake - reached an open console only after it ended, through
//! `catch_up` reading the ledger, and no status line ran meanwhile: the screen looked stuck while the
//! session worked.
//!
//! Every event of such a run is already written, durably and in order, by the node that runs it:
//! `serve::record_run_event` -> `scheduler.record_event` -> `serve/journal.rs` `events(run_id, seq,
//! payload)` in `<db>.run-journal.sqlite` (WAL), and `admissions(id, conversation, state)` says which runs
//! belong to which session. The payloads are exactly what the run's `on_event` emitted
//! (`host.stream(json.encode(event))`), which is what the console's own `view:event` draws. So following
//! a node run needs no new writer: this module READS that file, read-only, from another process.
//!
//! Read-only and short-lived: one connection per call, opened `SQLITE_OPEN_READ_ONLY`, never a lease,
//! never a write, never a schema change - the node owns the file (its `run-lease` is exclusive) and a
//! reader must not be able to stall it. A missing file is an answer (`run_journal_missing`), not a fault:
//! a node that never served has none.
use rusqlite::{params, Connection, OpenFlags};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// The journal beside this process's ledger: the same name `serve/journal.rs` opens
/// (`<WASM_AGENT_DB>.run-journal.sqlite`). `WASM_AGENT_DB` is set by `wa` itself for every process
/// (`wa-host/src/main.rs`), so a console and the node it shares a ledger with name the same file.
pub fn journal_path() -> Option<PathBuf> {
    let db = std::env::var("WASM_AGENT_DB").ok().filter(|db| !db.is_empty() && !db.contains(":memory:"))?;
    Some(PathBuf::from(format!("{db}.run-journal.sqlite")))
}

fn open(path: &Path) -> Result<Connection, String> {
    if !path.is_file() { return Err("run_journal_missing".into()); }
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)
        .map_err(|error| format!("run_journal_unreadable: {error}"))?;
    // A reader waits a little for a writer's commit, never long: the console asks again on its next tick.
    let _ = db.busy_timeout(std::time::Duration::from_millis(100));
    Ok(db)
}

/// The runs of one conversation (a session id) that are queued or running, and those that changed in the
/// last two minutes - so a follower that saw a run start also sees it end, and a console opened mid-run
/// finds it.
pub fn runs(path: &Path, conversation: &str) -> Result<Value, String> {
    let db = open(path)?;
    let mut statement = db.prepare(
        "SELECT id, state, updated_at FROM admissions WHERE conversation=?1
           AND (state IN ('queued','running') OR updated_at >= unixepoch() - 120) ORDER BY id")
        .map_err(|error| format!("run_journal_query: {error}"))?;
    let rows = statement.query_map(params![conversation], |row| {
        Ok(json!({ "run_id": row.get::<_, i64>(0)?, "state": row.get::<_, String>(1)?, "updated_at": row.get::<_, i64>(2)? }))
    }).map_err(|error| format!("run_journal_query: {error}"))?;
    let runs: Vec<Value> = rows.filter_map(Result::ok).collect();
    Ok(json!({ "runs": runs }))
}

/// One page of a run's events after `after`. `checkpoint_seq` is the run's last `checkpoint` (the point
/// up to which its rows are in the ledger): a follower that first meets a run starts THERE, because what
/// came before is drawn by the ledger tail, and drawing it again is the second copy this mission forbids.
pub fn events(path: &Path, run_id: i64, after: i64, limit: i64) -> Result<Value, String> {
    let db = open(path)?;
    let checkpoint: i64 = db.query_row(
        "SELECT COALESCE(MAX(seq),0) FROM events WHERE run_id=?1 AND json_extract(payload,'$.type')='checkpoint'",
        params![run_id], |row| row.get(0)).map_err(|error| format!("run_journal_query: {error}"))?;
    let last: i64 = db.query_row("SELECT COALESCE(MAX(seq),0) FROM events WHERE run_id=?1", params![run_id], |row| row.get(0))
        .map_err(|error| format!("run_journal_query: {error}"))?;
    let mut statement = db.prepare("SELECT seq, payload FROM events WHERE run_id=?1 AND seq>?2 ORDER BY seq LIMIT ?3")
        .map_err(|error| format!("run_journal_query: {error}"))?;
    let rows = statement.query_map(params![run_id, after, limit.clamp(1, 500)], |row| {
        Ok(json!({ "seq": row.get::<_, i64>(0)?, "payload": row.get::<_, String>(1)? }))
    }).map_err(|error| format!("run_journal_query: {error}"))?;
    let events: Vec<Value> = rows.filter_map(Result::ok).collect();
    Ok(json!({ "events": events, "checkpoint_seq": checkpoint, "last_seq": last }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn journal() -> (tempfile_dir::Dir, PathBuf) {
        let dir = tempfile_dir::Dir::new();
        let path = dir.0.join("x.db.run-journal.sqlite");
        let db = Connection::open(&path).unwrap();
        // The schema serve/journal.rs creates, as it creates it.
        db.execute_batch("PRAGMA journal_mode=WAL;
            CREATE TABLE admissions (id INTEGER PRIMARY KEY AUTOINCREMENT, owner TEXT NOT NULL, conversation TEXT NOT NULL,
              state TEXT NOT NULL, cancel_requested INTEGER NOT NULL DEFAULT 0, had_error INTEGER NOT NULL DEFAULT 0,
              request TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL DEFAULT (unixepoch()),
              updated_at INTEGER NOT NULL DEFAULT (unixepoch()));
            CREATE TABLE events (run_id INTEGER NOT NULL, seq INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(run_id, seq));
            INSERT INTO admissions(owner, conversation, state) VALUES ('master','s1','running'), ('master','s2','running'),
              ('master','s1','completed');
            UPDATE admissions SET updated_at = unixepoch() - 3600 WHERE id = 3;
            INSERT INTO events VALUES (1,1,'{\"type\":\"delta\",\"text\":\"a\"}'), (1,2,'{\"type\":\"checkpoint\",\"seq\":7}'),
              (1,3,'{\"type\":\"delta\",\"text\":\"b\"}'), (2,1,'{\"type\":\"delta\",\"text\":\"other\"}');").unwrap();
        (dir, path)
    }

    #[test]
    fn the_runs_of_one_session_and_only_the_live_or_recent_ones() {
        let (_dir, path) = journal();
        let answer = runs(&path, "s1").unwrap();
        let ids: Vec<i64> = answer["runs"].as_array().unwrap().iter().map(|r| r["run_id"].as_i64().unwrap()).collect();
        assert_eq!(ids, vec![1], "s2's run is another session's; run 3 ended an hour ago");
    }

    #[test]
    fn a_page_after_a_cursor_and_the_last_checkpoint() {
        let (_dir, path) = journal();
        let page = events(&path, 1, 0, 100).unwrap();
        assert_eq!(page["checkpoint_seq"], 2);
        assert_eq!(page["last_seq"], 3);
        assert_eq!(page["events"].as_array().unwrap().len(), 3);
        let after = events(&path, 1, 2, 100).unwrap();
        let seqs: Vec<i64> = after["events"].as_array().unwrap().iter().map(|e| e["seq"].as_i64().unwrap()).collect();
        assert_eq!(seqs, vec![3]);
    }

    #[test]
    fn no_journal_is_an_answer_by_name() {
        let dir = tempfile_dir::Dir::new();
        assert_eq!(runs(&dir.0.join("absent.run-journal.sqlite"), "s1").unwrap_err(), "run_journal_missing");
    }

    #[test]
    fn the_reader_never_writes() {
        // Read-only by the open flags: a write through this connection is refused by SQLite itself.
        let (_dir, path) = journal();
        let db = open(&path).unwrap();
        assert!(db.execute("DELETE FROM events", []).is_err());
    }

    mod tempfile_dir {
        pub struct Dir(pub std::path::PathBuf);
        impl Dir {
            pub fn new() -> Self {
                let path = std::env::temp_dir().join(format!("wa-run-journal-read-{}-{}", std::process::id(),
                    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
                std::fs::create_dir_all(&path).unwrap();
                Dir(path)
            }
        }
        impl Drop for Dir { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
    }
}
