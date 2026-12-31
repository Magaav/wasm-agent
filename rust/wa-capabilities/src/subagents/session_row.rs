//! THE CHILD'S LIFECYCLE ON ITS SESSION ROW (subagent redesign, phase 1).
//!
//! A subagent IS a session (`kind='child'`). Before this, a child's state lived in the in-memory task
//! table of the ONE process that started it, and a second process (`wa serve` beside a CLI `wa`) read
//! `unknown_subagent` for a child whose `record.json` sat on disk - measured: a CLI child invisible to
//! serve's status/list/lookup, a completion outbox that could not settle it, a parent never woken.
//!
//! Now every lifecycle transition this runtime makes is written onto the child's session row in the
//! node's ledger (`WASM_AGENT_DB`), the same row every process reads (`lua/core/child_state.lua`). The
//! task table keeps EXECUTION only - the thread, the cancel flag, the resume blob. The row carries:
//! `state` (queued|running|paused|completed|failed|cancelled|lost), `result`, `error`, `run_started_at`,
//! `settled_at`, `lease_until` (renewed at the child's step boundaries), `host_pid`/`host_boot` (who is
//! executing it), `timeout_s`. A settled row is final: no later write of this module moves it back.
//!
//! A write that fails is logged and never fails the child: the record.json and the in-process table still
//! hold the truth for this process, and a reader of the row sees a stale-but-leased row, never a lie.
use serde_json::Value;
use std::path::PathBuf;
use std::sync::Mutex;

/// The terminal states. A row in one of them is never written again by this module.
pub const SETTLED_SQL: &str = "('completed','failed','cancelled','lost')";

/// How long a written lease holds before a reader may ask whether its host is gone.
pub fn lease_seconds() -> f64 {
    std::env::var("WASM_AGENT_CHILD_LEASE_S").ok().and_then(|v| v.parse::<f64>().ok()).filter(|v| *v > 0.0).unwrap_or(120.0)
}

pub struct Sink {
    path: Option<PathBuf>,
    conn: Mutex<Option<rusqlite::Connection>>,
    /// A slow ledger, for the row that proves no await answers before the settlement is on the row.
    #[cfg(test)]
    settle_delay: std::time::Duration,
}

impl Sink {
    /// The node's ledger, as the CLI resolved it; no ledger (a unit test, a bare runtime) writes nothing.
    pub fn from_env() -> Self {
        let path = std::env::var("WASM_AGENT_DB").ok().filter(|p| !p.is_empty()).map(PathBuf::from);
        Sink { path, conn: Mutex::new(None), #[cfg(test)] settle_delay: std::time::Duration::ZERO }
    }
    pub fn none() -> Self { Sink { path: None, conn: Mutex::new(None), #[cfg(test)] settle_delay: std::time::Duration::ZERO } }
    #[cfg(test)]
    pub fn at(path: PathBuf) -> Self { Sink { path: Some(path), conn: Mutex::new(None), settle_delay: std::time::Duration::ZERO } }

    fn exec(&self, action: &str, sql: &str, values: &[Value]) -> Result<usize, String> {
        let Some(path) = &self.path else { return Ok(0) };
        let mut slot = self.conn.lock().map_err(|_| "session_row_sink_poisoned".to_string())?;
        if slot.is_none() {
            *slot = Some(wa_sqlite::open(path).map_err(|e| e.to_string())?);
        }
        let conn = slot.as_ref().expect("opened above");
        let params: Vec<Box<dyn rusqlite::ToSql>> = values.iter().map(|value| -> Box<dyn rusqlite::ToSql> {
            match value {
                Value::Null => Box::new(Option::<String>::None),
                Value::Bool(flag) => Box::new(*flag as i64),
                Value::Number(n) if n.is_i64() => Box::new(n.as_i64().unwrap_or(0)),
                Value::Number(n) => Box::new(n.as_f64().unwrap_or(0.0)),
                Value::String(text) => Box::new(text.clone()),
                other => Box::new(other.to_string()),
            }
        }).collect();
        let outcome = wa_sqlite::retry(action, || conn.execute(sql, rusqlite::params_from_iter(params.iter().map(|p| p.as_ref()))));
        if outcome.is_err() {
            // A broken connection is not kept: the next write opens a fresh one.
            *slot = None;
        }
        outcome
    }

    // Supervision can move while a run is alive. The immutable task spec records who
    // granted its permissions, not who now owns its inbox and completion.
    pub fn supervises(&self, session: &str, owner: &str, caller: &str) -> Result<bool, String> {
        let Some(path) = &self.path else { return Ok(false) };
        let conn = wa_sqlite::open(path).map_err(|e| e.to_string())?;
        conn.query_row("SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?1 AND kind='child' AND user_id=?2 AND parent_session_id=?3)",
            [session, owner, caller], |row| row.get(0)).map_err(|e| e.to_string())
    }

    fn report(&self, what: &str, id: &str, outcome: Result<usize, String>) {
        if let Err(error) = outcome {
            eprintln!("[subagents] session row {what} for {id} not written: {error}");
        }
    }

    /// Admission: the row becomes this child's (`child_id` is the newest task of the session - a
    /// continuation re-arms it), queued, unsettled, undelivered, leased by this process.
    #[allow(clippy::too_many_arguments)]
    pub fn admitted(&self, session: &str, id: &str, profile: &str, parent: &str, timeout_s: u64, pid: u32, boot: &str, now: f64) {
        let outcome = self.exec("UPDATE sessions SET kind='child' (admit)",
            "UPDATE sessions SET kind='child', child_id=?1, profile=?2, state='queued', result=NULL, error='', \
             run_started_at=NULL, settled_at=NULL, delivered_at=NULL, delivered_via='', timeout_s=?3, host_pid=?4, \
             host_boot=?5, lease_until=?6, last_progress_at=?7, \
             parent_session_id=COALESCE(NULLIF(parent_session_id,''),NULLIF(?8,'')) WHERE id=?9",
            &[id.into(), profile.into(), (timeout_s as i64).into(), (pid as i64).into(), boot.into(),
              (now + lease_seconds()).into(), now.into(), parent.into(), session.into()]);
        self.report("admission", id, outcome);
    }

    /// Execution began (or a paused run was given back): running, leased by THIS process.
    pub fn running(&self, session: &str, id: &str, pid: u32, boot: &str, now: f64) {
        let sql = format!("UPDATE sessions SET state='running', run_started_at=COALESCE(run_started_at,?1), \
             lease_until=?2, last_progress_at=?1, host_pid=?3, host_boot=?4 \
             WHERE id=?5 AND child_id=?6 AND state NOT IN {SETTLED_SQL}");
        let outcome = self.exec("UPDATE sessions SET state='running'", &sql,
            &[now.into(), (now + lease_seconds()).into(), (pid as i64).into(), boot.into(), session.into(), id.into()]);
        self.report("running", id, outcome);
    }

    /// Paused at its own step boundary for a node install: unsettled, owed a resume, no lease to expire.
    pub fn paused(&self, session: &str, id: &str, now: f64) {
        let sql = format!("UPDATE sessions SET state='paused', lease_until=NULL, last_progress_at=?1 \
             WHERE id=?2 AND child_id=?3 AND state NOT IN {SETTLED_SQL}");
        let outcome = self.exec("UPDATE sessions SET state='paused'", &sql, &[now.into(), session.into(), id.into()]);
        self.report("pause", id, outcome);
    }

    /// The terminal transition. `state` is the runtime's label; its internal `unknown` (a settlement the
    /// disk refused) is never a model-facing state, so it lands as `failed` with its error.
    pub fn settled(&self, session: &str, id: &str, state: &str, result: &Value, error: Option<&str>, now: f64) {
        let state = match state { "completed" | "failed" | "cancelled" | "lost" => state, _ => "failed" };
        let result_text = if result.is_null() { Value::Null } else { Value::String(result.to_string()) };
        #[cfg(test)]
        std::thread::sleep(self.settle_delay);
        let sql = format!("UPDATE sessions SET state=?1, result=?2, error=?3, settled_at=?4, lease_until=NULL, \
             last_progress_at=?4 WHERE id=?5 AND child_id=?6 AND state NOT IN {SETTLED_SQL}");
        let outcome = self.exec("UPDATE sessions SET state=<settled>", &sql,
            &[state.into(), result_text, error.unwrap_or_default().into(), now.into(), session.into(), id.into()]);
        self.report("settlement", id, outcome);
    }
}

/// Is a process with this pid alive on this machine? `None` when it cannot be told (an unsupported
/// platform, a probe that failed) - and a reader treats `None` as alive, never as gone.
pub fn pid_alive(pid: u32) -> Option<bool> {
    if pid == 0 { return Some(false); }
    if pid == std::process::id() { return Some(true); }
    #[cfg(target_os = "linux")]
    {
        Some(std::path::Path::new(&format!("/proc/{pid}")).exists())
    }
    #[cfg(all(unix, not(target_os = "linux")))]
    {
        std::process::Command::new("kill").arg("-0").arg(pid.to_string())
            .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null())
            .status().ok().map(|status| status.success())
    }
    #[cfg(windows)]
    {
        let output = std::process::Command::new("tasklist").args(["/FI", &format!("PID eq {pid}"), "/NH", "/FO", "CSV"]).output().ok()?;
        let text = String::from_utf8_lossy(&output.stdout);
        Some(text.contains(&format!("\"{pid}\"")))
    }
    #[cfg(not(any(unix, windows)))]
    {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn ledger(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("wa-session-row-{tag}-{}-{}", std::process::id(), super::super::now_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("db.sqlite");
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.execute_batch("CREATE TABLE sessions (id TEXT PRIMARY KEY, parent_session_id TEXT, kind TEXT NOT NULL DEFAULT 'main', \
            child_id TEXT NOT NULL DEFAULT '', profile TEXT NOT NULL DEFAULT '', state TEXT NOT NULL DEFAULT '', result TEXT, \
            error TEXT NOT NULL DEFAULT '', run_started_at REAL, settled_at REAL, lease_until REAL, last_progress_at REAL, \
            delivered_at REAL, delivered_via TEXT NOT NULL DEFAULT '', timeout_s INTEGER NOT NULL DEFAULT 0, \
            host_pid INTEGER NOT NULL DEFAULT 0, host_boot TEXT NOT NULL DEFAULT ''); \
            INSERT INTO sessions(id,parent_session_id) VALUES('child-s','parent-s');").unwrap();
        path
    }

    fn row(path: &PathBuf) -> (String, String, Option<String>, String, Option<f64>) {
        let conn = rusqlite::Connection::open(path).unwrap();
        conn.query_row("SELECT kind,state,result,error,lease_until FROM sessions WHERE id='child-s'", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
        }).unwrap()
    }

    #[test]
    fn every_transition_lands_on_the_row_and_a_settled_row_is_final() {
        let path = ledger("final");
        let sink = Sink::at(path.clone());
        sink.admitted("child-s", "task-1", "explore", "parent-s", 60, 42, "boot", 100.0);
        let (kind, state, _, _, lease) = row(&path);
        assert_eq!((kind.as_str(), state.as_str()), ("child", "queued"));
        assert!(lease.unwrap() > 100.0);
        sink.running("child-s", "task-1", 42, "boot", 101.0);
        assert_eq!(row(&path).1, "running");
        sink.settled("child-s", "task-1", "completed", &json!({"reply": "done"}), None, 102.0);
        let (_, state, result, _, lease) = row(&path);
        assert_eq!(state, "completed");
        assert_eq!(serde_json::from_str::<Value>(&result.unwrap()).unwrap()["reply"], "done");
        assert!(lease.is_none());
        // A late write of an older transition, or a second settlement, never moves a settled row.
        sink.running("child-s", "task-1", 42, "boot", 103.0);
        sink.settled("child-s", "task-1", "failed", &Value::Null, Some("late"), 104.0);
        assert_eq!(row(&path).1, "completed");
        // A write for a task that is no longer the session's newest is ignored.
        sink.admitted("child-s", "task-2", "explore", "parent-s", 60, 42, "boot", 105.0);
        sink.settled("child-s", "task-1", "failed", &Value::Null, Some("stale"), 106.0);
        assert_eq!(row(&path).1, "queued");
        // The runtime's internal "unknown" is never a row state.
        sink.settled("child-s", "task-2", "unknown", &Value::Null, Some("persistence_error: disk"), 107.0);
        let (_, state, _, error, _) = row(&path);
        assert_eq!((state.as_str(), error.as_str()), ("failed", "persistence_error: disk"));
    }

    #[test]
    fn a_ledger_without_the_columns_is_reported_not_fatal() {
        let dir = std::env::temp_dir().join(format!("wa-session-row-old-{}-{}", std::process::id(), super::super::now_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("db.sqlite");
        rusqlite::Connection::open(&path).unwrap().execute_batch("CREATE TABLE sessions (id TEXT PRIMARY KEY)").unwrap();
        let sink = Sink::at(path);
        // Must not panic; the error is logged.
        sink.admitted("s", "t", "p", "", 0, 1, "b", 1.0);
        assert!(Sink::none().exec("x", "SELECT 1", &[]).is_ok());
    }

    #[test]
    fn the_runtime_writes_admission_running_and_settlement_onto_the_row() {
        use std::sync::{Arc, Condvar, Mutex};
        let path = ledger("manager");
        let root = std::env::temp_dir().join(format!("wa-session-row-mgr-{}-{}", std::process::id(), super::super::now_ms()));
        let mut manager = super::super::Manager::with_root(root, 2, 6);
        Arc::get_mut(&mut manager.inner).expect("sole owner").rows = Sink::at(path.clone());
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let _ = manager.runner.set({
            let gate = gate.clone();
            Arc::new(move |_receipt: &str| {
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open { open = cond.wait(open).unwrap(); }
                Ok(json!({"state": "completed", "result": {"reply": "row done"}}))
            })
        });
        manager.start(&json!({"id": "task-m", "owner_user": "alice", "session_id": "child-s", "profile": "explore",
            "parent_session_id": "parent-s", "depth": 1, "timeout_seconds": 30})).expect("start");
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while row(&path).1 != "running" && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let (kind, state, _, _, lease) = row(&path);
        assert_eq!((kind.as_str(), state.as_str()), ("child", "running"), "admission and running land on the row");
        assert!(lease.is_some(), "a running child holds a lease");
        { let (lock, cond) = &*gate; *lock.lock().unwrap() = true; cond.notify_all(); }
        let settled = manager.await_task("task-m", "alice", "", 5_000).expect("await");
        assert_eq!(settled["state"], "completed");
        // The row is written BEFORE the waiter wakes, so it is already settled here.
        let (_, state, result, _, lease) = row(&path);
        assert_eq!(state, "completed");
        assert_eq!(serde_json::from_str::<Value>(&result.expect("result")).unwrap()["reply"], "row done");
        assert!(lease.is_none(), "a settled row holds no lease");
        let conn = rusqlite::Connection::open(&path).unwrap();
        let (child_id, pid, boot): (String, i64, String) = conn.query_row(
            "SELECT child_id,host_pid,host_boot FROM sessions WHERE id='child-s'", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap();
        assert_eq!(child_id, "task-m");
        assert_eq!(pid as u32, std::process::id());
        assert_eq!(boot, super::super::boot_id());
    }

    /// UNDER LOAD, NO AWAIT ANSWERS BEFORE THE ROW IS SETTLED (factory-boring item 14, measured flaky 13-14/12).
    /// The load is made deterministic: the ledger takes 120 ms to write a settlement - more than two of the await's
    /// 50 ms re-read slices - so an await that can see the in-memory settlement before the row has it returns inside
    /// that window on EVERY run, not one in a hundred. Twenty children, back to back, each awaited the moment it starts.
    #[test]
    fn under_a_slow_ledger_every_await_finds_its_row_settled() {
        use std::sync::Arc;
        let path = ledger("slow");
        let root = std::env::temp_dir().join(format!("wa-session-row-slow-{}-{}", std::process::id(), super::super::now_ms()));
        let mut manager = super::super::Manager::with_root(root, 2, 6);
        let mut sink = Sink::at(path.clone());
        sink.settle_delay = std::time::Duration::from_millis(120);
        Arc::get_mut(&mut manager.inner).expect("sole owner").rows = sink;
        let _ = manager.runner.set(Arc::new(|_receipt: &str| Ok(json!({"state": "completed", "result": {"reply": "fast"}}))));
        for round in 0..20 {
            let id = format!("task-slow-{round}");
            manager.start(&json!({"id": id, "owner_user": "alice", "session_id": "child-s", "profile": "explore",
                "parent_session_id": "parent-s", "depth": 1, "timeout_seconds": 30})).expect("start");
            let settled = manager.await_task(&id, "alice", "", 5_000).expect("await");
            assert_eq!(settled["state"], "completed", "round {round}: the child settled");
            let conn = rusqlite::Connection::open(&path).unwrap();
            let (child_id, state): (String, String) = conn.query_row(
                "SELECT child_id,state FROM sessions WHERE id='child-s'", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
            assert_eq!((child_id.as_str(), state.as_str()), (id.as_str(), "completed"),
                "round {round}: the await answered before the session row was settled");
        }
    }

    #[test]
    fn this_process_is_alive_and_pid_zero_is_not() {
        assert_eq!(pid_alive(std::process::id()), Some(true));
        assert_eq!(pid_alive(0), Some(false));
    }
}
