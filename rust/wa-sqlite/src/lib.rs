//! Contention policy for every SQLite store the node opens.
//!
//! Measured 2026-11-12 on `work`: an interactive run ended at 18:14:58 on
//! `lua/core/memory.lua:1056: database is locked` while `wa serve` was handling relayed calls, and a
//! relay proof against `wasm_the_first` failed 2 of 10 parallel `status` calls while one long call
//! ran (0 of 10 with no long call). Both were the same defect, in different clothes: every store set
//! its own busy timeout - 5 s here, 2 s in `wa-jobs`, 10 s in `wa-graph`, none at all in the
//! subagent journal - and nothing retried. A lock held longer than the one number chosen at that
//! site became an error a *run* died of.
//!
//! The rules this module exists to make true, everywhere:
//!
//! * **One number.** `busy_timeout` is [`busy_ms`], WAL and `synchronous=FULL` are set the same way
//!   for every file-backed store (`a store that is not the node's ledger is still the node's data`).
//! * **A statement is retried, not a unit.** A statement that returns `SQLITE_BUSY` applied nothing,
//!   so re-running *that statement* is safe. Re-running a whole transaction closure is not, and this
//!   module never does it: the one exception SQLite itself creates is `SQLITE_BUSY_SNAPSHOT`, where a
//!   write conflict rolls the transaction back - that is detected (`is_autocommit` before/after) and
//!   reported as a failure to retry *the unit*, never as a silently autocommitted retry.
//! * **A lock that cannot be had ends in a name.** [`failure`] produces
//!   `database_busy: <action> ...(retryable)`, which a caller can match and a human can act on. It is
//!   never a bare `database is locked` several frames down from the thing that failed.
//! * **Total patience is bounded and configurable**, not a wait that doubles a call's cost silently:
//!   `WASM_AGENT_SQLITE_BUSY_MS` (one wait, default 5 s) and `WASM_AGENT_SQLITE_RETRY_MS` (all
//!   attempts together, default 20 s).

use rusqlite::{Connection, OpenFlags};
use std::path::Path;
use std::time::{Duration, Instant};

/// How long one statement waits inside SQLite before it reports busy.
///
/// 5 s is what the node has run with: long enough that ordinary bursts (a telemetry record, a
/// placement tick, a second lane booting) never surface, short enough that a caller waiting on a
/// wedged writer still answers. The patience that matters is [`retry_ms`], which is spent in
/// *attempts*: that is what survives a queue of writers, where one long wait does not.
pub const BUSY_MS_DEFAULT: u64 = 5_000;

/// Total time all attempts of one statement/transaction may spend before the named error.
pub const RETRY_MS_DEFAULT: u64 = 20_000;

/// Attempts per unit of work. Each attempt already includes SQLite's own wait, so this is a cap on
/// the *number of collisions*, not the patience itself.
pub const ATTEMPTS_DEFAULT: u32 = 5;

/// The name a caller matches on. Stable: it is an API, not a message.
pub const BUSY_NAME: &str = "database_busy";

const BACKOFF_START_MS: u64 = 20;
const BACKOFF_MAX_MS: u64 = 400;

fn env_ms(name: &str, default: u64, high: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|raw| raw.trim().parse::<u64>().ok())
        .map(|value| value.min(high))
        .unwrap_or(default)
}

/// `PRAGMA busy_timeout` for every connection this node opens.
pub fn busy_ms() -> u64 {
    env_ms("WASM_AGENT_SQLITE_BUSY_MS", BUSY_MS_DEFAULT, 120_000)
}

/// The budget one unit of work may spend on contention, in total.
pub fn retry_ms() -> u64 {
    env_ms("WASM_AGENT_SQLITE_RETRY_MS", RETRY_MS_DEFAULT, 600_000)
}

/// How many attempts one unit of work may make.
pub fn attempts_max() -> u32 {
    std::env::var("WASM_AGENT_SQLITE_RETRY_ATTEMPTS")
        .ok()
        .and_then(|raw| raw.trim().parse::<u32>().ok())
        .map(|value| value.clamp(1, 50))
        .unwrap_or(ATTEMPTS_DEFAULT)
}

/// The pragma batch every store applies, so the same numbers show up in `sqlite3 file.db 'PRAGMA
/// busy_timeout'` on any node and the question "is this store configured?" has one answer.
///
/// `FULL`, not `NORMAL`: in WAL mode `NORMAL` can lose the last commits on power loss, and the
/// node's durable records (claims, operations, receipts) must survive a reboot.
pub fn pragmas(busy_ms: u64) -> String {
    // `busy_timeout` is set first so a lock met by the later pragmas is waited for, not refused.
    format!(
        "PRAGMA busy_timeout={busy_ms}; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; \
         PRAGMA foreign_keys=ON;"
    )
}

/// The wait, without the durability decisions a store makes for itself.
///
/// A component's private key-value store picks `synchronous=NORMAL` on purpose (it is its own state,
/// not the node's ledger), but it still must not fail because another process booted at the same
/// moment: the wait is the part that is shared, and the journal mode is the part that is not.
pub fn tune_wait(conn: &Connection) -> rusqlite::Result<()> {
    conn.busy_timeout(Duration::from_millis(busy_ms()))
}

/// The read-only half of the policy.
///
/// A reader cannot change the journal mode, and asking it to on a store that is not yet WAL fails the
/// whole read, so a read-only connection gets the shared busy timeout and nothing else. It still
/// waits instead of failing: the wait is what a reader actually needs.
pub fn tune_read_only(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(&format!(
        "PRAGMA busy_timeout={}; PRAGMA foreign_keys=ON;",
        busy_ms()
    ))
}

/// Apply the policy to a connection that was opened by someone else (`wa-graph` needs its own VFS
/// on Windows; the component pool opens its own URI).
///
/// A lock met here is retried: switching the journal mode is a write, and two processes booting at
/// the same moment is the ordinary case on a busy node.
pub fn tune(conn: &Connection) -> rusqlite::Result<()> {
    tune_with(conn, busy_ms())
}

pub fn tune_with(conn: &Connection, busy_ms: u64) -> rusqlite::Result<()> {
    let batch = pragmas(busy_ms);
    let mut attempt = 0u32;
    let deadline = Instant::now() + Duration::from_millis(retry_ms());
    loop {
        attempt += 1;
        match conn.execute_batch(&batch) {
            Ok(()) => return Ok(()),
            Err(error) => {
                if !is_busy(&error) || attempt >= attempts_max() || Instant::now() >= deadline {
                    return Err(error);
                }
                pause(attempt);
            }
        }
    }
}

/// Open a store with the policy applied. `busy_timeout` is set *before* the journal mode so the
/// mode change itself is waited for rather than refused.
pub fn open(path: impl AsRef<Path>) -> rusqlite::Result<Connection> {
    let conn = Connection::open(path)?;
    tune(&conn)?;
    Ok(conn)
}

pub fn open_with_flags(path: impl AsRef<Path>, flags: OpenFlags) -> rusqlite::Result<Connection> {
    let conn = Connection::open_with_flags(path, flags)?;
    tune(&conn)?;
    Ok(conn)
}

/// True when SQLite refused because someone else holds the lock - the one error worth retrying.
///
/// Both the primary code and the extended code are checked: rusqlite reports `SQLITE_BUSY_SNAPSHOT`
/// (extended 517) as `DatabaseBusy`, and a build that maps it differently must not turn a transient
/// collision into a failed run.
pub fn is_busy(error: &rusqlite::Error) -> bool {
    match error {
        rusqlite::Error::SqliteFailure(code, _) => {
            matches!(
                code.code,
                rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
            ) || matches!(code.extended_code & 0xff, 5 | 6)
        }
        _ => false,
    }
}

/// The same question about a message, for the Lua side and for errors that crossed a boundary as
/// text (a `{error=...}` from the host, a stderr line from a peer process).
pub fn is_busy_text(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("database is locked")
        || lower.contains("database table is locked")
        || lower.contains("sqlite_busy")
        || lower.contains("sqlite_locked")
        || lower.contains(BUSY_NAME)
}

/// `database_busy: ... (retryable)` - the one string every layer names this failure with, followed by
/// WHO holds the lock when this host can say (wa-always-opens item 4, 30/11): measured that day on avell,
/// `wa` would not open for ~70 s with "database_busy: BEGIN IMMEDIATE could not get the lock within
/// 20137ms" and nothing named the holder, so nobody could tell a stuck process from a long write.
pub fn failure(action: &str, last: &str, attempts: u32, spent: Duration) -> String {
    let base = format!(
        "{BUSY_NAME}: {action} could not get the lock within {}ms ({attempts} attempt(s), last: {last}) (retryable)",
        spent.as_millis()
    );
    let held = holders();
    if held.is_empty() { base } else { format!("{base}; {}", held.join("; ")) }
}

/// The holders of the write lock of every WAL store THIS process has open, read from /proc and never from
/// the database. SQLite in WAL mode takes its write lock as a POSIX lock on byte 120 of `<db>-shm`
/// (WAL_WRITE_LOCK), and /proc/locks names the pid that holds it. No registry of opened stores is needed:
/// every WAL store this process has open has its `-shm` among /proc/self/fd. Empty off Linux, or when no
/// store of ours is write-locked.
pub fn holders() -> Vec<String> {
    #[cfg(target_os = "linux")]
    {
        let locks = std::fs::read_to_string("/proc/locks").unwrap_or_default();
        let mut out = Vec::new();
        let mut seen = std::collections::BTreeSet::new();
        let Ok(fds) = std::fs::read_dir("/proc/self/fd") else { return out };
        for fd in fds.flatten() {
            let Ok(target) = std::fs::read_link(fd.path()) else { continue };
            let name = target.to_string_lossy().to_string();
            if !name.ends_with("-shm") || !seen.insert(name.clone()) { continue; }
            let Ok(meta) = std::fs::metadata(&target) else { continue };
            use std::os::unix::fs::MetadataExt;
            // TWO SOURCES, because they do not agree about a filesystem. /proc/locks is global and names other
            // processes, but this kernel does not report a POSIX lock taken on btrfs there at all (measured 08/12 on
            // avell: a lock on byte 120 of a btrfs file is absent from /proc/locks and present in the holder's own
            // /proc/fdinfo). /proc/self/fdinfo/<fd> is per process and per file, so it names the self-deadlock the
            // 30/11 incident was about on every filesystem, at one read per store this process has open.
            let pid = write_lock_holder(&locks, meta.dev(), meta.ino()).or_else(|| {
                let info_path = fd.path().parent()?.parent()?.join("fdinfo").join(fd.file_name());
                fdinfo_write_lock(&std::fs::read_to_string(info_path).ok()?, meta.ino())
            });
            if let Some(pid) = pid {
                let store = name.trim_end_matches("-shm");
                out.push(format!("holder: {store} write lock held by {}", describe_pid(pid)));
            }
        }
        out
    }
    #[cfg(not(target_os = "linux"))]
    { Vec::new() }
}

/// The pid holding the POSIX WRITE lock on byte 120 of the file (dev, ino), from /proc/locks text.
/// A line reads `75: POSIX  ADVISORY  WRITE 3316367 00:1e:173681111 120 120` (dev as hex major:minor).
pub fn write_lock_holder(locks: &str, dev: u64, ino: u64) -> Option<u32> {
    let major = ((dev >> 8) & 0xfff) | ((dev >> 32) & !0xfff);
    let minor = (dev & 0xff) | ((dev >> 12) & !0xff);
    let want = format!("{major:02x}:{minor:02x}:{ino}");
    for line in locks.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        // "N:" may be followed by "->" for a blocked waiter; those are not holders.
        if f.len() < 8 || f.get(1) == Some(&"->") { continue; }
        if f[1] == "POSIX" && f[3] == "WRITE" && f[5].eq_ignore_ascii_case(&want) && f[6] == "120" {
            return f[4].parse().ok();
        }
    }
    None
}

/// The pid holding a POSIX WRITE lock on locking byte 120 of the file whose inode is `ino`, read from that
/// file's own /proc/<pid>/fdinfo text. A line reads
///   lock:	1: POSIX  ADVISORY  WRITE 1592683 00:1e:339961764 120 120
/// Its device field is NOT the one `stat` reports for a btrfs file (00:1e there, 00:35 from stat), so the inode is
/// what is matched: the fdinfo belongs to the file, and the inode identifies it inside that text.
pub fn fdinfo_write_lock(fdinfo: &str, ino: u64) -> Option<u32> {
    for line in fdinfo.lines() {
        let Some(rest) = line.trim_start().strip_prefix("lock:") else { continue };
        let f: Vec<&str> = rest.split_whitespace().collect();
        if f.len() < 8 || f[1] != "POSIX" || f[3] != "WRITE" || f[6] != "120" {
            continue;
        }
        let file_ino: u64 = f[5].rsplit(':').next().and_then(|value| value.parse().ok()).unwrap_or(0);
        if file_ino == ino {
            if let Ok(pid) = f[4].parse() {
                return Some(pid);
            }
        }
    }
    None
}

fn describe_pid(pid: u32) -> String {
    if pid == std::process::id() {
        return format!("THIS process (pid {pid}): another connection in the same process holds it");
    }
    let cmd = std::fs::read(format!("/proc/{pid}/cmdline"))
        .map(|b| String::from_utf8_lossy(&b).replace('\0', " ").trim().chars().take(120).collect::<String>())
        .unwrap_or_default();
    let age = process_age_s(pid).map(|s| format!(", running {s}s")).unwrap_or_default();
    if cmd.is_empty() { format!("pid {pid} (not readable from here{age})") } else { format!("pid {pid} `{cmd}`{age}") }
}

fn process_age_s(pid: u32) -> Option<u64> {
    // Field 22 of /proc/<pid>/stat is the start time in clock ticks since boot (USER_HZ, 100 on Linux).
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let after = stat.rsplit_once(')')?.1;
    let start: u64 = after.split_whitespace().nth(19)?.parse().ok()?;
    let up: f64 = std::fs::read_to_string("/proc/uptime").ok()?.split_whitespace().next()?.parse().ok()?;
    Some((up as u64).saturating_sub(start / 100))
}

/// The retry loop itself. `f` is called once per attempt and must be safe to call again after a
/// busy refusal - which every single SQLite statement is (`BEGIN IMMEDIATE` included: a BEGIN that
/// failed began nothing).
pub fn retry<T>(
    action: &str,
    mut f: impl FnMut() -> rusqlite::Result<T>,
) -> Result<T, String> {
    let limit = attempts_max();
    let deadline = Instant::now() + Duration::from_millis(retry_ms());
    let started = Instant::now();
    let mut attempt = 0u32;
    loop {
        attempt += 1;
        match f() {
            Ok(value) => return Ok(value),
            Err(error) => {
                if !is_busy(&error) {
                    return Err(error.to_string());
                }
                if attempt >= limit || Instant::now() >= deadline {
                    return Err(failure(action, &error.to_string(), attempt, started.elapsed()));
                }
                pause(attempt);
            }
        }
    }
}

/// Take the write lock now, waiting with the shared policy. A `BEGIN IMMEDIATE` that failed took no
/// lock, so retrying it cannot half-apply anything.
pub fn begin_immediate(conn: &Connection) -> Result<(), String> {
    retry("BEGIN IMMEDIATE", || conn.execute_batch("BEGIN IMMEDIATE"))
}

/// Commit, retrying only the commit itself.
///
/// A `COMMIT` that returns busy has not committed and the transaction is still open, so repeating
/// `COMMIT` is what SQLite's own documentation asks for. `no transaction is active` after a busy
/// commit means an earlier attempt landed: that is success, not a failure.
pub fn commit(conn: &Connection) -> Result<(), String> {
    match retry("COMMIT", || conn.execute_batch("COMMIT")) {
        Ok(()) => Ok(()),
        Err(error) if error.contains("no transaction is active") && conn.is_autocommit() => Ok(()),
        Err(error) => Err(error),
    }
}

fn backoff_ms(attempt: u32) -> u64 {
    // Exponential, capped, with jitter: without the jitter a queue of waiters wakes in lockstep and
    // re-collides, which is exactly how ten parallel calls turn one slow commit into ten failures.
    let step = BACKOFF_START_MS.saturating_mul(1u64 << (attempt.min(6) - 1));
    let base = step.min(BACKOFF_MAX_MS);
    base / 2 + jitter_ms(base / 2 + 1)
}

/// Sleep before the next attempt. Public so a caller that must inspect the connection between
/// attempts (the host checks whether SQLite rolled the transaction back) still backs off the same way.
pub fn backoff(attempt: u32) {
    pause(attempt);
}

/// When set, one statement slower than this is reported on stderr with what it was doing.
///
/// Off by default: this is a diagnostic for answering "who holds the store for so long", and a line
/// per slow statement on a busy node is exactly the noise a terminal run cannot afford. The live
/// proof uses it (`WASM_AGENT_SQLITE_SLOW_MS=250` in the node's env file) to name a long holder.
pub fn slow_ms() -> u64 {
    env_ms("WASM_AGENT_SQLITE_SLOW_MS", 0, 600_000)
}

#[cfg(not(target_os = "wasi"))]
fn pause(attempt: u32) {
    std::thread::sleep(Duration::from_millis(backoff_ms(attempt)));
}

/// Inside the graph guest there is no concurrency to back off from: the kernel serializes calls per
/// database and retries the call itself, so a wait here would only spend the caller's budget twice.
#[cfg(target_os = "wasi")]
fn pause(_attempt: u32) {}

fn jitter_ms(spread: u64) -> u64 {
    // Nanos are good enough for spread and cost no dependency; the value only has to differ between
    // two waiters starting in the same millisecond.
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos() as u64)
        .unwrap_or(0);
    nanos % spread.max(1)
}

#[cfg(test)]
mod tests {
    #[test]
    fn write_lock_holder_reads_proc_locks() {
        let locks = "39: POSIX  ADVISORY  READ 3316367 00:1e:173681111 128 128\n\
                     75: POSIX  ADVISORY  WRITE 3316367 00:1e:173681111 120 120\n\
                     75: -> POSIX  ADVISORY  WRITE 4000 00:1e:173681111 120 120\n";
        // dev 0x1e = major 0, minor 30
        assert_eq!(super::write_lock_holder(locks, 0x1e, 173681111), Some(3316367));
        assert_eq!(super::write_lock_holder(locks, 0x1e, 1), None);
    }

    #[cfg(target_os = "linux")]
    /// The fdinfo text measured on avell 08/12 for a WAL store under btrfs: real tabs, real newlines, no escapes.
    /// The shm carries three locks, only byte 120 is the write lock, and its device differs from the one stat reports.
    #[test]
    fn fdinfo_names_the_write_lock_and_not_the_reader_ones() {
        let info = r"pos:	0
flags:	02500002
mnt_id:	59
ino:	339961764
lock:	1: POSIX  ADVISORY  WRITE 1592683 00:1e:339961764 120 120
lock:	2: POSIX  ADVISORY  READ 1592683 00:1e:339961764 124 124
lock:	3: POSIX  ADVISORY  READ 1592683 00:1e:339961764 128 128
";
        assert_eq!(super::fdinfo_write_lock(info, 339961764), Some(1592683));
        assert_eq!(super::fdinfo_write_lock(info, 1), None, "another inode is not this file's lock");
        assert_eq!(super::fdinfo_write_lock("", 339961764), None, "no locks, no holder");
        let reads = "lock: 1: POSIX  ADVISORY  READ 42 00:1e:7 120 120";
        assert_eq!(super::fdinfo_write_lock(reads, 7), None, "a reader of byte 120 is not the writer");
        let elsewhere = "lock: 1: POSIX  ADVISORY  WRITE 42 00:1e:7 0 0";
        assert_eq!(super::fdinfo_write_lock(elsewhere, 7), None, "a write lock elsewhere is not the WAL one");
    }

    #[test]
    fn a_busy_failure_names_the_holder() {
        // Two connections of this process on one WAL store: the second cannot begin, and its failure names
        // this very process as the holder - the self-deadlock case, which a timeout alone cannot tell apart.
        let dir = std::env::temp_dir().join(format!("wa-sqlite-holder-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("memory.db");
        let a = super::open(&path).unwrap();
        a.execute_batch("CREATE TABLE IF NOT EXISTS t(x); BEGIN IMMEDIATE; INSERT INTO t VALUES(1);").unwrap();
        let b = super::open(&path).unwrap();
        b.busy_timeout(std::time::Duration::from_millis(1)).unwrap();
        let error = b.execute_batch("BEGIN IMMEDIATE").unwrap_err();
        let message = super::failure("BEGIN IMMEDIATE", &error.to_string(), 1, std::time::Duration::from_millis(1));
        a.execute_batch("ROLLBACK").unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(message.contains("holder: ") && message.contains("memory.db write lock held by THIS process"), "{message}");
    }

    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::Arc;

    fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("wa-sqlite-{name}-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        dir.join("store.db")
    }

    #[test]
    fn a_fresh_store_is_wal_with_one_busy_timeout() {
        let path = scratch("wal");
        let conn = open(&path).unwrap();
        let mode: String = conn
            .query_row("PRAGMA journal_mode", [], |row| row.get(0))
            .unwrap();
        assert_eq!(mode.to_lowercase(), "wal", "every store is WAL");
        let busy: i64 = conn
            .query_row("PRAGMA busy_timeout", [], |row| row.get(0))
            .unwrap();
        assert_eq!(busy as u64, busy_ms(), "one busy timeout, from one place");
        let sync: i64 = conn
            .query_row("PRAGMA synchronous", [], |row| row.get(0))
            .unwrap();
        assert_eq!(sync, 2, "FULL: a committed row survives a power loss");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn busy_is_recognised_and_other_errors_are_not_retried() {
        let path = scratch("busy-detect");
        let first = open(&path).unwrap();
        let second = open(&path).unwrap();
        first.execute_batch("BEGIN IMMEDIATE").unwrap();
        second.busy_timeout(Duration::from_millis(0)).unwrap();
        let error = second
            .execute_batch("BEGIN IMMEDIATE")
            .expect_err("a held write lock must refuse");
        assert!(is_busy(&error), "a held write lock reads as busy: {error}");
        let other = second
            .execute_batch("INSERT INTO no_such_table(k) VALUES(1)")
            .expect_err("a missing table is an error");
        assert!(!is_busy(&other), "a missing table is never retried");
        assert!(!is_busy_text("no such table"));
        assert!(is_busy_text("database is locked"));
        assert!(is_busy_text("database_busy: BEGIN IMMEDIATE ..."));
        first.execute_batch("ROLLBACK").unwrap();
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_statement_is_retried_past_a_hold_and_lands_exactly_once() {
        let path = scratch("retry");
        let holder = open(&path).unwrap();
        holder
            .execute_batch("CREATE TABLE IF NOT EXISTS t(k TEXT)")
            .unwrap();
        holder.execute_batch("BEGIN IMMEDIATE").unwrap();
        holder.execute("INSERT INTO t(k) VALUES('held')", []).unwrap();
        let waiter = open(&path).unwrap();
        waiter.busy_timeout(Duration::from_millis(20)).unwrap();
        // THE HOLD IS EXPRESSED IN THE CURRENCY THE BUDGET IS SPENT IN, NOT IN MILLISECONDS.
        //
        // WHY. This test used to release after a flat 400 ms. The budget is not time: it is
        // `ATTEMPTS_DEFAULT` (5) attempts, each paying SQLite's 20 ms busy timeout plus its own
        // exponential backoff - 5 x 20 ms plus the four backoffs is 258..393 ms of the loop's own
        // arithmetic. So the hold was a race the loop wins on an idle box and loses as soon as the
        // machine is loaded (measured 13/11: FAILED under the landing gate's parallel lanes; the
        // module's answer was correct and the assertion was not). The holder now releases once the
        // loop has provably attempted twice, so the retry it must ride out is real, and nothing here
        // reads the wall clock.
        let attempts = Arc::new(AtomicU32::new(0));
        let release = {
            let attempts = Arc::clone(&attempts);
            std::thread::spawn(move || {
                while attempts.load(Ordering::SeqCst) < 2 {
                    std::thread::yield_now();
                }
                holder.execute_batch("COMMIT").unwrap();
            })
        };
        let counted = Arc::clone(&attempts);
        let wrote = retry("INSERT", || {
            counted.fetch_add(1, Ordering::SeqCst);
            waiter
                .execute("INSERT INTO t(k) VALUES('waited')", [])
                .map(|_| ())
        });
        release.join().unwrap();
        assert!(wrote.is_ok(), "a hold that ends during the retry is ridden out: {wrote:?}");
        let seen = attempts.load(Ordering::SeqCst);
        assert!(
            seen >= 2 && seen <= attempts_max(),
            "the loop retried at least once and never exceeded its attempt budget: {seen}"
        );
        let rows: i64 = waiter
            .query_row("SELECT COUNT(*) FROM t", [], |row| row.get(0))
            .unwrap();
        assert_eq!(rows, 2, "the retried statement applied exactly once");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_lock_held_past_the_budget_names_itself_and_is_retryable() {
        let path = scratch("timeout");
        let holder = open(&path).unwrap();
        holder
            .execute_batch("CREATE TABLE IF NOT EXISTS t(k TEXT)")
            .unwrap();
        holder.execute_batch("BEGIN IMMEDIATE").unwrap();
        let waiter = open(&path).unwrap();
        waiter.busy_timeout(Duration::from_millis(10)).unwrap();
        let started = Instant::now();
        let error = retry("INSERT", || {
            waiter.execute("INSERT INTO t(k) VALUES('never')", []).map(|_| ())
        })
        .expect_err("a lock held past the budget must fail");
        assert!(error.starts_with("database_busy: "), "named: {error}");
        assert!(error.contains("(retryable)"), "marked retryable: {error}");
        assert!(error.contains("INSERT"), "it says what it was doing: {error}");
        assert!(
            started.elapsed() < Duration::from_secs(120),
            "the wait is bounded"
        );
        holder.execute_batch("ROLLBACK").unwrap();
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn commit_after_a_committed_transaction_is_not_an_error() {
        let path = scratch("commit");
        let conn = open(&path).unwrap();
        conn.execute_batch("CREATE TABLE IF NOT EXISTS t(k TEXT)").unwrap();
        begin_immediate(&conn).unwrap();
        conn.execute("INSERT INTO t(k) VALUES('a')", []).unwrap();
        commit(&conn).unwrap();
        // The second commit is the shape a retried COMMIT takes when the first one landed.
        commit(&conn).unwrap();
        let rows: i64 = conn.query_row("SELECT COUNT(*) FROM t", [], |r| r.get(0)).unwrap();
        assert_eq!(rows, 1);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn the_pragma_batch_sets_the_timeout_first() {
        let batch = pragmas(1234);
        let first = batch.split(';').next().unwrap().trim();
        assert_eq!(first, "PRAGMA busy_timeout=1234");
        assert!(batch.contains("journal_mode=WAL"));
        assert!(batch.contains("synchronous=FULL"));
    }
}
