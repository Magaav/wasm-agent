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
//! a node that never served has none. Each call is ONE read transaction (second reader 13/12, finding 2):
//! the rows it answers are one snapshot of the file, never a mix of two commits.
//!
//! This module is also the ONE owner of the journal's file name and of the process stamp the node leaves
//! in it (`file_path`, `process_stamp`): `serve/journal.rs` writes through both, so the writer and this
//! reader cannot name two different files or compare two different stamps (finding 6).
use rusqlite::{params, Connection, OpenFlags};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// The run journal beside a ledger: `<db>.run-journal.sqlite`. One name for the node that writes it
/// (`serve/journal.rs`) and the console that reads it.
pub fn file_path(db: &Path) -> PathBuf {
    PathBuf::from(format!("{}.run-journal.sqlite", db.display()))
}

/// The journal beside this process's ledger. `WASM_AGENT_DB` is set by `wa` itself for every process
/// (`wa-host/src/main.rs`), so a console and the node it shares a ledger with name the same file.
pub fn journal_path() -> Option<PathBuf> {
    let db = std::env::var("WASM_AGENT_DB").ok().filter(|db| !db.is_empty() && !db.contains(":memory:"))?;
    Some(file_path(Path::new(&db)))
}

/// WHICH PROCESS INSTANCE `pid` IS, as ANOTHER process can check it: the kernel's boot id and the
/// process's start time (`/proc/<pid>/stat` field 22), the pair `resources.rs` already uses for a child.
/// A pid alone is reused; this pair is not. `None` when the process is gone, a zombie, or the platform
/// cannot say (then the node writes an empty stamp and a reader answers `unknown`, never `alive`).
pub fn process_stamp(pid: u32) -> Option<String> {
    #[cfg(target_os = "linux")]
    {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        let fields: Vec<&str> = stat.rsplit_once(')')?.1.split_whitespace().collect();
        if fields.first() == Some(&"Z") { return None; }
        let start = fields.get(19)?;
        let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok()?;
        Some(format!("linux:{}:{start}", boot.trim()))
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = pid;
        None
    }
}

fn open(path: &Path) -> Result<Connection, String> {
    if !path.is_file() { return Err("run_journal_missing".into()); }
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)
        .map_err(|error| format!("run_journal_unreadable: {error}"))?;
    // A reader waits a little for a writer's commit, never long: the console asks again on its next tick.
    let _ = db.busy_timeout(std::time::Duration::from_millis(100));
    Ok(db)
}

fn query_error(error: rusqlite::Error) -> String { format!("run_journal_query: {error}") }

/// IS THE NODE THAT WRITES THIS JOURNAL ALIVE (second reader 13/12, finding 1). The journal keeps a run
/// `running` until its node restarts, so a console that judged liveness by its own clock held every newly
/// opened console in follow mode for the whole bound, and cut a real run that was only quiet. The node
/// leaves its own stamp in `journal_owner` when it opens the journal (`serve/journal.rs`); the answer is
/// that stamp compared with the live process's, which survives any console restart:
/// `alive` | `gone` (the pid is not that process any more) | `unknown` (no stamp: a node older than this
/// row, or a platform that cannot say). Never a probe of the run lease (its busy timeout is 0: a probe
/// would make the node's own lease fail).
fn node_state(db: &Connection) -> &'static str {
    let owner: Option<(i64, String)> = db
        .query_row("SELECT pid, stamp FROM journal_owner WHERE id=1", [], |row| Ok((row.get(0)?, row.get(1)?)))
        .ok();
    match owner {
        Some((pid, stamp)) if !stamp.is_empty() => match u32::try_from(pid).ok().and_then(process_stamp) {
            Some(now) if now == stamp => "alive",
            _ => "gone",
        },
        _ => "unknown",
    }
}

/// The local chat console is the master user (lua/core/chat.lua, USER). The
/// scheduler stores user.id separately from conversation. Never take that
/// authority from a Lua argument, even when checking a guessed run id.
/// The runs of one conversation (a session id) that are queued or running, and those that changed in the
/// last two minutes - so a follower that saw a run start also sees it end, and a console opened mid-run
/// finds it - and whether the node that runs them is alive (`node`, see `node_state`).
pub fn runs(path: &Path, conversation: &str) -> Result<Value, String> {
    let mut db = open(path)?;
    let read = db.transaction().map_err(query_error)?;
    let runs: Vec<Value> = {
        let mut statement = read.prepare(
            "SELECT id, state, updated_at FROM admissions WHERE owner='master' AND conversation=?1
               AND (state IN ('queued','running') OR updated_at >= unixepoch() - 120) ORDER BY id")
            .map_err(query_error)?;
        let rows = statement.query_map(params![conversation], |row| {
            Ok(json!({ "run_id": row.get::<_, i64>(0)?, "state": row.get::<_, String>(1)?, "updated_at": row.get::<_, i64>(2)? }))
        }).map_err(query_error)?;
        // A row that does not decode is an answer by name, never a run silently left out (finding 5).
        rows.collect::<Result<_, _>>().map_err(|error| format!("run_journal_row: {error}"))?
    };
    let node = node_state(&read);
    Ok(json!({ "runs": runs, "node": node }))
}

/// One page of a run's events after `after`, for the session it belongs to only (finding 8: a run of
/// another conversation is `run_journal_not_this_session`, never its payloads).
///
/// `drawn` is asked at FIRST SIGHT only (finding 2/5): the newest ledger seq the console has already drawn.
/// The page then starts after the run's last `checkpoint` whose ledger seq is at or below it - the rows
/// before are on the screen, the ones after are not, whichever of the ledger append and the journal's
/// checkpoint the console happened to see first - and answers that point as `start_seq`. Later pages pass
/// no `drawn` and cost one indexed range read: nothing scans the run's whole payload per poll.
pub fn events(path: &Path, conversation: &str, run_id: i64, after: i64, limit: i64, drawn: Option<i64>) -> Result<Value, String> {
    let mut db = open(path)?;
    let read = db.transaction().map_err(query_error)?;
    let mine: bool = read
        .query_row("SELECT EXISTS(SELECT 1 FROM admissions WHERE owner='master' AND id=?1 AND conversation=?2)", params![run_id, conversation], |row| row.get(0))
        .map_err(query_error)?;
    if !mine { return Err("run_journal_not_this_session".into()); }
    // A replaced or truncated journal cannot certify a previously displayed
    // prefix. Never silently rewind and display another run's output twice.
    if drawn.is_none() && after != 0 {
        let found: bool = read.query_row(
            "SELECT EXISTS(SELECT 1 FROM events WHERE run_id=?1 AND seq=?2)",
            params![run_id, after], |row| row.get(0)).map_err(query_error)?;
        if after < 0 || !found { return Err("run_journal_stale_cursor".into()); }
    }
    let start = match drawn {
        Some(drawn) => Some(read.query_row(
            "SELECT COALESCE(MAX(seq),0) FROM events WHERE run_id=?1 AND json_extract(payload,'$.type')='checkpoint'
               AND CAST(json_extract(payload,'$.seq') AS INTEGER) <= ?2",
            params![run_id, drawn], |row| row.get::<_, i64>(0)).map_err(query_error)?),
        None => None,
    };
    let events: Vec<Value> = {
        let mut statement = read.prepare("SELECT seq, payload FROM events WHERE run_id=?1 AND seq>?2 ORDER BY seq LIMIT ?3")
            .map_err(query_error)?;
        let rows = statement.query_map(params![run_id, start.unwrap_or(after), limit.clamp(1, 500)], |row| {
            Ok(json!({ "seq": row.get::<_, i64>(0)?, "payload": row.get::<_, String>(1)? }))
        }).map_err(query_error)?;
        rows.collect::<Result<_, _>>().map_err(|error| format!("run_journal_row: {error}"))?
    };
    let mut answer = json!({ "events": events });
    if let Some(start) = start { answer["start_seq"] = json!(start); }
    Ok(answer)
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
            CREATE TABLE journal_owner (id INTEGER PRIMARY KEY CHECK (id=1), pid INTEGER NOT NULL, stamp TEXT NOT NULL,
              opened_at INTEGER NOT NULL DEFAULT (unixepoch()));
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
    fn a_page_after_a_cursor_and_first_sight_after_what_the_console_drew() {
        let (_dir, path) = journal();
        let page = events(&path, "s1", 1, 0, 100, None).unwrap();
        assert_eq!(page["events"].as_array().unwrap().len(), 3);
        assert!(page.get("start_seq").is_none() && page.get("last_seq").is_none() && page.get("checkpoint_seq").is_none(),
            "a later page answers its events only: {page}");
        let after = events(&path, "s1", 1, 2, 100, None).unwrap();
        let seqs: Vec<i64> = after["events"].as_array().unwrap().iter().map(|e| e["seq"].as_i64().unwrap()).collect();
        assert_eq!(seqs, vec![3]);
        // First sight: the checkpoint names ledger row 7. A console that drew row 7 starts after it; one that
        // has drawn only up to 6 has not seen that row on screen, so it starts at the run's beginning.
        let drew = events(&path, "s1", 1, 0, 100, Some(7)).unwrap();
        assert_eq!(drew["start_seq"], 2);
        assert_eq!(drew["events"].as_array().unwrap().len(), 1, "only what came after that checkpoint");
        let behind = events(&path, "s1", 1, 0, 100, Some(6)).unwrap();
        assert_eq!(behind["start_seq"], 0, "a checkpoint the console has not drawn is not a starting point");
        assert_eq!(behind["events"].as_array().unwrap().len(), 3);
    }

    #[test]
    fn stale_cursor_never_rewinds_or_discloses_another_run() {
        let (_dir, path) = journal();
        for after in [-1, 4, i64::MAX] {
            assert_eq!(events(&path, "s1", 1, after, 10, None).unwrap_err(), "run_journal_stale_cursor");
            assert_eq!(events(&path, "s2", 1, after, 10, None).unwrap_err(), "run_journal_not_this_session");
        }
        assert_eq!(events(&path, "s1", 1, 3, 10, None).unwrap()["events"], json!([]));
    }

    #[test]
    fn same_conversation_different_owner_is_not_console_evidence() {
        let (_dir, path) = journal();
        Connection::open(&path).unwrap().execute(
            "UPDATE admissions SET owner='other' WHERE id=1", []).unwrap();
        assert_eq!(runs(&path, "s1").unwrap()["runs"], json!([]));
        assert_eq!(events(&path, "s1", 1, 0, 10, Some(7)).unwrap_err(),
                   "run_journal_not_this_session");
    }

    #[test]
    fn another_sessions_run_is_refused_by_name() {
        let (_dir, path) = journal();
        assert_eq!(events(&path, "s1", 2, 0, 100, None).unwrap_err(), "run_journal_not_this_session");
        assert_eq!(events(&path, "s2", 2, 0, 100, None).unwrap()["events"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn a_row_that_does_not_decode_is_an_error_not_a_gap() {
        let (_dir, path) = journal();
        Connection::open(&path).unwrap().execute("INSERT INTO events VALUES (1, 'x', 'p')", []).unwrap();
        let error = events(&path, "s1", 1, 0, 100, None).unwrap_err();
        assert!(error.starts_with("run_journal_row"), "{error}");
    }

    #[test]
    fn the_node_is_alive_gone_or_unknown_by_its_own_stamp() {
        let (_dir, path) = journal();
        assert_eq!(runs(&path, "s1").unwrap()["node"], "unknown", "no stamp: a node older than journal_owner");
        let db = Connection::open(&path).unwrap();
        let me = std::process::id();
        let stamp = process_stamp(me).unwrap_or_default();
        db.execute("INSERT OR REPLACE INTO journal_owner(id, pid, stamp) VALUES (1, ?1, ?2)", params![me, stamp]).unwrap();
        let expected = if stamp.is_empty() { "unknown" } else { "alive" };
        assert_eq!(runs(&path, "s1").unwrap()["node"], expected, "this process wrote its own stamp");
        if !stamp.is_empty() {
            // The same pid with another start time is another process: a node that died and whose pid was reused.
            db.execute("UPDATE journal_owner SET stamp = stamp || 'x'", []).unwrap();
            assert_eq!(runs(&path, "s1").unwrap()["node"], "gone");
            db.execute("UPDATE journal_owner SET pid = 2147483647, stamp = 'linux:none:1'", []).unwrap();
            assert_eq!(runs(&path, "s1").unwrap()["node"], "gone", "a pid that is no process at all");
        }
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

// No payload or cursor crosses the signal channel. Never open an extra descriptor
// on the SQLite files themselves: close could release process-wide locks.
fn signal_path(db: &Path) -> PathBuf {
    let mut name = db.as_os_str().to_owned();
    name.push(".run-journal.signal");
    name.into()
}

#[cfg(target_os = "linux")]
fn wake_file(db: &Path, create: bool) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::{OpenOptionsExt, MetadataExt};
    let path = signal_path(db).with_extension("wakes");
    let file = std::fs::OpenOptions::new().read(true).write(create).create(create)
        .truncate(false).mode(0o600).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 || meta.mode() & 0o077 != 0
        || meta.uid() != unsafe { libc::geteuid() } {
        return Err(std::io::ErrorKind::PermissionDenied.into());
    }
    Ok(file)
}

#[cfg(target_os = "linux")]
pub(crate) fn wake_changed(db: &Path) {
    if let Ok(file) = wake_file(db, false) {
        let _ = file.set_modified(std::time::SystemTime::now());
    }
}

pub(crate) fn signal_file(db: &Path) -> Option<std::fs::File> {
    #[cfg(target_os = "linux")]
    if std::env::var("WA_JOURNAL_PUSH").as_deref() == Ok("1") {
        use std::os::unix::fs::{OpenOptionsExt, MetadataExt};
        let file = std::fs::OpenOptions::new().create(true).write(true).truncate(false)
            .mode(0o600).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(signal_path(db)).ok()?;
        let meta = file.metadata().ok()?;
        if meta.is_file() && meta.nlink() == 1 && meta.mode() & 0o077 == 0
            && meta.uid() == unsafe { libc::geteuid() } {
            // Never trust a leftover inode as evidence of a push-capable node.
            file.try_lock().ok()?;
            wake_file(db, true).ok()?;
            return Some(file);
        }
    }
    None
}

#[cfg(target_os = "linux")]
pub struct Subscription {
    _watch: notify::RecommendedWatcher,
    dirty: std::sync::mpsc::Receiver<()>,
    wakes: std::sync::Arc<std::sync::atomic::AtomicBool>,
    closed: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

#[cfg(target_os = "linux")]
impl Subscription {
    /// Arm before snapshot. Consume the dirty bit BEFORE reading the next page,
    /// never after: a concurrent commit must leave another wake pending.
    pub fn new(db: &Path) -> notify::Result<Self> {
        Self::with_wake(db, || {})
    }

    pub(crate) fn with_wake(db: &Path, wake: impl Fn() + Send + 'static) -> notify::Result<Self> {
        use notify::Watcher;
        let (send, dirty) = std::sync::mpsc::sync_channel(1);
        use notify::{EventKind, event::{AccessKind, AccessMode}};
        use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
        use std::sync::{Arc, atomic::{AtomicBool, Ordering}};
        let path = signal_path(db);
        let file = std::fs::OpenOptions::new().read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(&path)?;
        let meta = file.metadata()?;
        if !meta.is_file() || meta.mode() & 0o077 != 0 || meta.nlink() != 1
            || meta.uid() != unsafe { libc::geteuid() } {
            return Err(notify::Error::generic("unsafe journal signal"));
        }
        let closed = Arc::new(AtomicBool::new(false));
        let stop = closed.clone();
        let wakes = Arc::new(AtomicBool::new(false));
        let changed = wakes.clone();
        let wake_path = path.with_extension("wakes");
        let wake_name = wake_path.clone();
        let mut watch = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            if let Ok(ref hint) = event {
                if hint.paths.contains(&wake_name) {
                    if matches!(hint.kind, EventKind::Access(_)) { return; }
                    changed.store(true, Ordering::Release);
                }
            }
            match event.map(|event| event.kind) {
                Ok(EventKind::Access(AccessKind::Close(AccessMode::Write))) |
                Ok(EventKind::Remove(_) | EventKind::Modify(notify::event::ModifyKind::Name(_))) |
                Err(_) => stop.store(true, Ordering::Release),
                Ok(EventKind::Access(_)) => return,
                _ => (),
            }
            if send.try_send(()).is_ok() { wake(); }
        })?;
        watch.watch(&path, notify::RecursiveMode::NonRecursive)?;
        if wake_file(db, false).is_ok() {
            watch.watch(&wake_path, notify::RecursiveMode::NonRecursive)?;
        }
        // Arm first, then verify the writer is still present on this inode.
        let current = std::fs::symlink_metadata(path)?;
        if (meta.dev(), meta.ino()) != (current.dev(), current.ino())
            || !matches!(file.try_lock_shared(), Err(std::fs::TryLockError::WouldBlock)) {
            return Err(notify::Error::generic("inactive journal signal"));
        }
        Ok(Self { _watch: watch, dirty, closed, wakes })
    }

    pub(crate) fn take_wakes(&self) -> bool {
        self.wakes.swap(false, std::sync::atomic::Ordering::AcqRel)
    }

    pub(crate) fn closed(&self) -> bool {
        self.closed.load(std::sync::atomic::Ordering::Acquire)
    }

    pub(crate) fn take(&self) -> bool {
        self.dirty.try_recv().is_ok()
    }

    #[cfg(test)]
    pub(crate) fn wait(&self) -> Result<(), std::sync::mpsc::RecvTimeoutError> {
        self.dirty.recv_timeout(std::time::Duration::from_secs(5))
    }
}

#[cfg(all(test, target_os = "linux"))]
#[test]
fn journal_push_close_rearm_and_stale_file() {
    use std::os::unix::fs::OpenOptionsExt;
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("ledger");
    let path = signal_path(&db);
    let writer = std::fs::OpenOptions::new().create_new(true).write(true).mode(0o600).open(&path).unwrap();
    writer.try_lock().unwrap();
    let sub = Subscription::new(&db).unwrap();
    drop(writer);
    sub.wait().unwrap();
    assert!(sub.closed());
    assert!(Subscription::new(&db).is_err());
    let restarted = std::fs::OpenOptions::new().write(true).open(path).unwrap();
    restarted.try_lock().unwrap();
    let next = Subscription::new(&db).unwrap();
    restarted.set_modified(std::time::SystemTime::now()).unwrap();
    next.wait().unwrap();
    assert!(!next.closed());
}
