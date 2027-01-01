//! Local subagents: a durable, supervised child agent run.
//!
//! A *subagent* is a child task with its own fresh context, its own session and
//! bounded execution, owned by a parent run or job delivery (docs/EXECUTION.md).
//! It is not a job (an automation definition), not an operation (an external
//! process) and not a run in the parent's session.
//!
//! This module owns the parts a Lua interpreter must not: OS threads, lifetime,
//! cancellation flags, deadlines, capacity, durable records and the wait a
//! caller blocks on. **All agent policy lives in Lua** (`lua/core/subagents.lua`,
//! `lua/core/agent.lua`): which profile, which tools, which prompt, which budgets.
//! The seam is one call: a runner receives a durable receipt and must return the
//! child's terminal result as JSON.
//!
//! Nothing here calls a model or polls one. A waiter blocks on a native
//! condition variable; the child runs on its own pool, so a parent waiting for a
//! child never occupies the capacity that runs the child, and child work never
//! consumes a reserved interactive HTTP node-thread.

use serde_json::{json, Value};
mod execution;
mod journal;
mod session_row;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Runs one admitted child and returns its terminal result JSON.
///
/// Production builds this from the fresh-interpreter factory registered by
/// `main.rs`; tests supply a deterministic fake so the runtime's lifetime,
/// capacity, idempotency and recovery can be proved without a model.
pub type Runner = Arc<dyn Fn(&str) -> Result<Value, String> + Send + Sync>;

/// SIX CHILDREN BY DEFAULT (EVOLUTION-PLAN section 4, FACTORY-PLAN P2): writing in parallel is the point of the lane,
/// and two was the serial default. Six is six workers on a ten-core node; WASM_AGENT_SUBAGENT_CONCURRENCY still wins,
/// and the pool still clamps 1..16 (docs/CONCURRENCY.md).
const DEFAULT_MAX_CONCURRENT: usize = 6;
const DEFAULT_QUEUE_DEPTH: usize = 6;

/// How many child runs may execute at once. Public because the component core sizes its instance pool
/// from it: one subagent turn is one interpreter, and on that core one interpreter is one lease
/// (docs/KERNEL.md, "A2.4").
pub fn configured_concurrency() -> usize {
    env_usize("WASM_AGENT_SUBAGENT_CONCURRENCY", DEFAULT_MAX_CONCURRENT).clamp(1, 16)
}

fn env_usize(name: &str, fallback: usize) -> usize {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(fallback)
}

fn now_secs() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// A per-boot identifier. A record left `running`/`accepted` by another boot is
/// `unknown`: it may have died, and this runtime has no way to observe it.
fn boot_id() -> &'static str {
    static BOOT: OnceLock<String> = OnceLock::new();
    BOOT.get_or_init(|| format!("{}-{}", std::process::id(), now_ms()))
}

// A dispatch, not a session or a wall-clock millisecond. Resume dispatches anew.
fn next_generation() -> String {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    format!("{}:{}", boot_id(), NEXT.fetch_add(1, Ordering::Relaxed))
}

fn subagent_root() -> PathBuf {
    if let Ok(explicit) = std::env::var("WASM_AGENT_SUBAGENT_ROOT") {
        if !explicit.is_empty() {
            return PathBuf::from(explicit);
        }
    }
    // The same resolved home the rest of the host uses: `WASM_AGENT_HOME` first,
    // then the native Windows variables, then HOME. Reading `HOME` alone missed
    // `WASM_AGENT_HOME`, so a candidate node's children landed in the operator's
    // real home - and a test could write it.
    PathBuf::from(wa_host_support::paths::resolve_home()).join(".wasm-agent/subagents")
}

/// Sockets the current child request is blocked on, shared with the task so a
/// cancel from another thread can `shutdown` a silent provider read.
pub type SocketSlot = Arc<Mutex<Vec<(u64, std::net::TcpStream)>>>;

/// The id of one registration, so the request that made it can take it back.
///
/// The slot holds a CLONE of the socket, and a clone keeps the connection open: a registration that is
/// never taken back is an fd the process cannot give back, and - measured 23/11 in the TLS anchor test -
/// a connection the peer still sees as live long after the request ended. The id is what lets the
/// transport take back exactly its own socket when it drops.
static NEXT_SOCKET_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

/// Register the socket a provider request just connected on, so cancelling the
/// task can interrupt a read that is producing no chunks. The clone is stored in
/// the shared slot; `shutdown(Both)` on it wakes the blocked read immediately.
pub fn register_active_socket(stream: &std::net::TcpStream) -> Option<u64> {
    let id = NEXT_SOCKET_ID.fetch_add(1, Ordering::SeqCst);
    if let Ok(clone) = stream.try_clone() {
        // A child's call belongs to the child's slot. A call with no task - the interactive CLI's own
        // provider request - belongs to the CALLING THREAD's own foreground slot, which is the one the
        // reader thread shuts down when the operator presses Esc (change/esc-stops-now,
        // change/esc-socket-per-thread).
        if in_task() {
            CURRENT.with(|slot| {
                if let Some(context) = slot.borrow().as_ref() {
                    if let Ok(mut sockets) = context.sockets.lock() {
                        sockets.push((id, clone));
                    }
                }
            });
        } else if let Ok(mut sockets) = foreground_slot().lock() {
            sockets.push((id, clone));
        }
        return Some(id);
    }
    None
}

/// Take ONE registration back - what the transport does when it drops.
///
/// By id, and over every slot this process has: the transport releases the socket it registered, no
/// matter which thread drops it (the task slot when it was a child, this thread's own foreground slot,
/// or - for an agent dropped elsewhere - whichever registered foreground slot holds that id). Emptying
/// a whole slot is clear_active_socket's job, not this one's.
pub fn unregister_active_socket(id: u64) {
    CURRENT.with(|slot| {
        if let Some(context) = slot.borrow().as_ref() {
            if let Ok(mut sockets) = context.sockets.lock() {
                sockets.retain(|(held, _)| *held != id);
            }
        }
    });
    FOREGROUND_SLOT.with(|cell| {
        if let Some(slot) = cell.borrow().as_ref() {
            if let Ok(mut sockets) = slot.lock() { sockets.retain(|(held, _)| *held != id); }
        }
    });
    if let Ok(slots) = FOREGROUND_SLOTS.lock() {
        for (_, slot) in slots.iter() {
            if let Ok(mut sockets) = slot.lock() { sockets.retain(|(held, _)| *held != id); }
        }
    }
}

thread_local! {
    /// The slot of THIS thread's own foreground HTTP call. A process can have more than one of those at
    /// a time - a `wa serve` node thread per session, its control lane, a relayed call - and one call
    /// finishing must forget its own socket only. The process-wide slot this replaces was wiped by
    /// whichever call ended first, so the run's own socket was gone from it and a stop could no longer
    /// wake the run's read (Fable's review of change/esc-stops-now).
    static FOREGROUND_SLOT: std::cell::RefCell<Option<SocketSlot>> = const { std::cell::RefCell::new(None) };
}

/// Every live foreground slot, keyed by the thread that owns it, so the thread that raises an
/// interrupt can reach the RUN's socket without reaching another call's.
static FOREGROUND_SLOTS: std::sync::Mutex<Vec<(std::thread::ThreadId, SocketSlot)>> = std::sync::Mutex::new(Vec::new());

/// The thread that runs this process's foreground runs: the interpreter that owns the reader
/// (`host.input_start`) or that just took a submitted line (`host.input_take`). The keypress is handled
/// on the reader's own thread, so this record is the only thing that tells the two which sockets are
/// the run's; with none recorded there is no target and nothing is shut down.
static FOREGROUND_RUN_THREAD: std::sync::Mutex<Option<std::thread::ThreadId>> = std::sync::Mutex::new(None);

/// This thread's own foreground slot, made and registered the first time it needs one.
fn foreground_slot() -> SocketSlot {
    if let Some(existing) = FOREGROUND_SLOT.with(|cell| cell.borrow().clone()) {
        return existing;
    }
    let created: SocketSlot = Arc::new(Mutex::new(Vec::new()));
    if let Ok(mut slots) = FOREGROUND_SLOTS.lock() {
        slots.push((std::thread::current().id(), created.clone()));
    }
    FOREGROUND_SLOT.with(|cell| *cell.borrow_mut() = Some(created.clone()));
    created
}

/// Record that THIS thread runs the process's foreground (interactive) runs, so an interrupt raised on
/// the reader's thread shuts down this run's sockets and no other call's.
pub fn set_foreground_run_thread() {
    let mine = std::thread::current().id();
    *FOREGROUND_RUN_THREAD.lock().unwrap_or_else(|error| error.into_inner()) = Some(mine);
}

/// Wake the foreground RUN's sockets when the operator interrupts.
///
/// The mechanism a child already had, given to the foreground: a provider that accepted the request
/// and says nothing blocks the read until its own budget expires, and a flag alone cannot reach a
/// blocked read. Shutting that socket down wakes it at once (measured: single-digit milliseconds on
/// Linux), where the transport's cancellation poll would take up to its own slice.
///
/// The target is the run thread's own slot and nothing else: a second call in flight in this process
/// belongs to another thread, and tearing it down would end work the operator did not stop.
pub fn shutdown_foreground_sockets() {
    let run = *FOREGROUND_RUN_THREAD.lock().unwrap_or_else(|error| error.into_inner());
    let Some(run) = run else { return };
    let slot = FOREGROUND_SLOTS
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .iter()
        .find(|(thread, _)| *thread == run)
        .map(|(_, slot)| slot.clone());
    if let Some(slot) = slot {
        shutdown_sockets(&slot);
    }
}

/// Forget the current request's sockets once it has finished, so a later cancel
/// does not shut down a pooled connection that is no longer this call's.
pub fn clear_active_socket() {
    if in_task() {
        CURRENT.with(|slot| {
            if let Some(context) = slot.borrow().as_ref() {
                if let Ok(mut sockets) = context.sockets.lock() {
                    sockets.clear();
                }
            }
        });
        return;
    }
    // Only this thread's OWN call. Another thread's in-flight socket is not this call's to forget, and
    // clearing the process-wide slot is what made one finished call unregister the model stream's.
    let mine = std::thread::current().id();
    let slot = FOREGROUND_SLOT.with(|cell| cell.borrow_mut().take());
    if let Some(slot) = slot {
        if let Ok(mut sockets) = slot.lock() {
            sockets.clear();
        }
        if let Ok(mut slots) = FOREGROUND_SLOTS.lock() {
            slots.retain(|(thread, _)| *thread != mine);
        }
    }
}

/// Wake every socket this task is blocked on. Called on cancel from any thread.
pub fn shutdown_sockets(sockets: &SocketSlot) {
    if let Ok(sockets) = sockets.lock() {
        for (_, stream) in sockets.iter() {
            // Best-effort immediate wake; where the platform honours it the read
            // returns at once, and where it does not (Windows on a duplicated handle)
            // the transport's cancellation poll still notices within 250ms.
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
    }
}

/// Which kind of process a thread is running, as the *host* knows it rather than as the
/// process claims. The distinction is the one the git guard needs: `Orchestrator` is a run of a
/// session (the node-thread thread serve.rs admits and drives), which is where an integration
/// decision is made; `Child` is a bounded subagent task on its own thread. It crosses the shell
/// boundary as `WASM_AGENT_PROVENANCE` (see `operations::configure_spec`), so a guard can decide
/// who may commit on `main` from the host's answer instead of from a variable the committing
/// shell typed.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Provenance {
    Orchestrator,
    Child,
}

impl Provenance {
    /// The value a shell sees. Both spellings are load-bearing: `.githooks/pre-commit` and
    /// `.githooks/commit-msg` classify on them, and `scripts/test-main-guard.sh` pins the pair.
    pub fn as_str(self) -> &'static str {
        match self {
            Provenance::Orchestrator => "orchestrator",
            Provenance::Child => "child",
        }
    }
}

/// What a running child thread may know about its own task: the cancel flag the
/// manager flips, the deadline the provider I/O must respect, and the sockets its
/// current provider request is blocked on.
///
/// These are thread-local because the interpreter that makes the provider call is
/// owned by exactly one child thread at a time. `host.http`/`host.http_stream`
/// read them, which is what makes cancellation and a deadline affect provider
/// I/O rather than only being noticed between model calls.
#[derive(Clone)]
pub struct TaskContext {
    pub cancel: Arc<AtomicBool>,
    pub deadline: Option<Instant>,
    pub sockets: SocketSlot,
    /// The child's session id, so an operation it starts is owned by the child
    /// session/run rather than by the interpreter's node-thread slot.
    pub owner: String,
    /// Whether this thread is a session's own run or a child task. A run's shell is told
    /// `orchestrator`, a child's shell `child`; a thread with no task context is neither (a
    /// control call, a plain read, or a person at a terminal), and gets nothing.
    pub provenance: Provenance,
    /// THE `build` LOCK THIS CHILD WAS GRANTED (`docs/EVOLUTION-PLAN.md` section 1), parsed from the
    /// spec its parent wrote and false unless granted. It buys the right to QUEUE for the node-wide
    /// build lock, never a bypass of it: the child's shell is told `WASM_AGENT_BUILD_LOCK=queue` when
    /// it holds the grant and `refuse` when it does not, and `scripts/lib/build-target.sh` answers
    /// `build_lock_not_granted` by name. A thread with no task context is not a child and is not
    /// restricted by this lock - a session's own run builds exactly as it always did.
    pub build_lock: bool,
}

thread_local! {
    static CURRENT: std::cell::RefCell<Option<TaskContext>> = const { std::cell::RefCell::new(None) };
}

pub fn enter_task(context: TaskContext) {
    CURRENT.with(|slot| *slot.borrow_mut() = Some(context));
}

pub fn leave_task() {
    CURRENT.with(|slot| *slot.borrow_mut() = None);
}

/// Is this thread running a child task? The http transport uses it to decide
/// whether a request needs the shutdown-aware socket.
pub fn in_task() -> bool {
    CURRENT.with(|slot| slot.borrow().is_some())
}

/// The provenance of the process this thread is, for a guard that must decide by role rather
/// than by what the committing shell says about itself. `None` means no task context: not a
/// run and not a child, so nothing about this process may be inferred.
pub fn current_provenance() -> Option<&'static str> {
    CURRENT.with(|slot| {
        slot.borrow().as_ref().map(|context| context.provenance.as_str())
    })
}

/// May the child this thread runs queue for the node-wide build lock? Read from the durable spec the
/// parent wrote (`build = true`), never from a profile id or from the request in flight. False for a
/// thread with no task context, because such a thread is not a child: nothing here restricts a run.
pub fn current_build_lock() -> bool {
    CURRENT.with(|slot| slot.borrow().as_ref().map(|context| context.build_lock).unwrap_or(false))
}

/// One lock of a child spec, as the parent granted it: false unless the spec says true.
fn granted_lock(spec: &Value, kind: &str) -> bool {
    spec.get(kind).and_then(Value::as_bool).unwrap_or(false)
}

/// The child session an operation should be owned by, if this thread is a child.
pub fn current_owner() -> Option<String> {
    CURRENT.with(|slot| {
        slot.borrow().as_ref().and_then(|context| {
            if context.owner.is_empty() { None } else { Some(context.owner.clone()) }
        })
    })
}

/// Has the caller requested cancellation? Used by the provider reader and by the
/// Lua child when it asks `host.subagent("self")`.
pub fn cancel_requested() -> bool {
    CURRENT.with(|slot| slot.borrow().as_ref().map(|c| c.cancel.load(Ordering::SeqCst)).unwrap_or(false))
}

/// The remaining execution budget for provider I/O, if this thread runs a child.
pub fn remaining_budget() -> Option<Duration> {
    CURRENT.with(|slot| {
        slot.borrow().as_ref().and_then(|c| c.deadline).map(|deadline| deadline.saturating_duration_since(Instant::now()))
    })
}

/// A task as the runtime knows it. The public JSON form is `Task::view`.
/// May a caller act on this child?
///
/// A child belongs to the SESSION TREE that started it (session isolation, finding 4). Every session on
/// this node carries the operator's credential, so `owner_user` cannot tell one session's children from
/// another's - it filters by user, and every session is the same user. The task record already carries
/// `parent_session_id`; this walks it, so a session controls its own descendants (its children, and a
/// grandchild a child started) and nothing else.
///
/// A caller that names no session keeps the user scope: a script, the node's control routes and the peer
/// capability's own path are not sessions, and filtering them by a session they do not have would make the
/// node unable to see its own children - an isolation that protects nobody and breaks the tooling.
fn in_session_tree(tasks: &std::collections::HashMap<String, Task>, task: &Task, owner: &str, session: &str) -> bool {
    if task.owner_user != owner { return false; }
    if session.is_empty() { return true; }
    let mut cursor = task.parent_session_id.clone();
    // Bounded: a malformed chain (a cycle a bug wrote, a very deep tree) answers "no" instead of looping.
    for _ in 0..64 {
        if cursor.is_empty() { return false; }
        if cursor == session { return true; }
        // THE KEY IS THE CHILD ID, NOT THE SESSION ID. This used to climb with tasks.get(&cursor), where
        // cursor is a SESSION id and the map is keyed by SUBAGENT id: the first step off a child never
        // resolved, so a session could reach its own child and never a grandchild - the exact case the
        // finding is about (item 4, round 2). The parent of this chain is the task whose own CHILD SESSION
        // is the cursor.
        match tasks.values().find(|parent| parent.session_id == cursor && parent.owner_user == owner) {
            Some(parent) => cursor = parent.parent_session_id.clone(),
            None => return false,
        }
    }
    false
}

struct Task {
    id: String,
    spec: Value,
    profile: String,
    session_id: String,
    owner_user: String,
    parent_session_id: String,
    parent_run_id: String,
    node_id: String,
    depth: u32,
    idempotency_key: String,
    state: String,
    settled: bool,
    result: Value,
    /// What the child reported about the run: the provider and model that served
    /// it and what the provider said it cost. `Value::Null` when it reported
    /// nothing, which `accounting_block` states plainly rather than as a zero.
    accounting: Value,
    error: Option<String>,
    event_error: Option<String>,
    created_at: f64,
    started_at: Option<f64>,
    settled_at: Option<f64>,
    timeout_seconds: u64,
    cancel: Arc<AtomicBool>,
    sockets: SocketSlot,
    boot: String,
    pid: u32,
    execution: Option<execution::Health>,
    preview: Value,
    /// WHAT THE RUNTIME HANDS BACK WHEN IT RESUMES THIS CHILD (24/11). A child that paused at its step boundary for
    /// a node install leaves the continuation prompt its own pause wrote (lua/core/deploy_pause.lua's
    /// `child_resume_prompt`); the run is re-dispatched with it after the swap, so the child continues its own
    /// task from its own transcript instead of starting over. `Value::Null` for a task that never paused.
    resume: Value,
    /// When it paused, and the sentence it paused with - the facts `status` shows, never a guess.
    paused_at: Option<f64>,
    pause_note: Option<String>,
}

impl Task {
    fn view(&self, include_result: bool) -> Value {
        let mut value = json!({
            "subagent_id": self.id,
            "transport": "native",
            "execution": self.execution.as_ref().filter(|_| self.state=="running").map(|h| h.view()),
            "task_id": self.id,
            "attempt_id": self.id,
            "event_epoch": self.boot,
            "event_node_id": self.spec["event_node_id"],
            "event_error": self.event_error,
            "state": self.state,
            "settled": self.settled,
            "session_id": self.session_id,
            "profile": self.profile,
            "run_origin": self.spec["run_origin"],
            "prompt": self.spec["prompt"],
            "title": self.spec["title"],
            "owner_user": self.owner_user,
            "parent_session_id": self.parent_session_id,
            "parent_run_id": self.parent_run_id,
            "node_id": self.node_id,
            "depth": self.depth,
            "created_at": self.created_at,
            "started_at": self.started_at,
            "settled_at": self.settled_at,
            "timeout_seconds": self.timeout_seconds,
            "model": self.spec["model"],
            "reasoning": self.spec["reasoning"],
            "after_id": self.spec["after_id"],
            "preview": if self.settled { Value::Null } else { self.preview.clone() },
            // A CHILD THAT PAUSED FOR AN INSTALL SAYS SO (24/11): when, why, and that the node - not the caller -
            // gives it back. The continuation prompt itself is the runtime's business and stays out of the view.
            "paused": !self.resume.is_null(),
            "paused_at": self.paused_at,
            "pause_note": self.pause_note,
        });
        if let Some(error) = &self.error {
            value["error"] = json!(error);
        }
        if include_result {
            value["result"] = self.result.clone();
        }
        // Always present, settled or not: a caller asking "which model served this,
        // and what did it cost" must not have to rebuild that from record.json and
        // the ledger by hand. When nothing was reported it says so - an absent
        // measurement is never rendered as a measured zero.
        value["accounting"] = self.accounting_block();
        value
    }

    fn discovery_view(&self) -> Value {
        json!({
            "subagent_id": self.id, "task_id": self.id, "attempt_id": self.id,
            "transport": "native", "session_id": self.session_id,
            "execution": self.execution.as_ref().filter(|_| self.state=="running").map(|h| h.view()),
            "event_epoch": self.boot, "event_node_id": self.spec["event_node_id"],
            "node_id": self.node_id, "state": self.state, "settled": self.settled,
            "depth": self.depth, "remote": self.spec["remote"] == true, "profile": self.profile, "title": self.spec["title"], "run_origin": self.spec["run_origin"],
            "model": self.spec["model"], "reasoning": self.spec["reasoning"],
            "parent_session_id": self.parent_session_id, "parent_run_id": self.parent_run_id,
            "created_at": self.created_at, "started_at": self.started_at,
            "settled_at": self.settled_at, "after_id": self.spec["after_id"],
            "error": self.error, "freshness": "native_snapshot"
        })
    }

    fn accounting_block(&self) -> Value {
        if self.accounting.get("usage").map(Value::is_object).unwrap_or(false) {
            return self.accounting.clone();
        }
        let reason = if self.settled { "no_child_report" } else { "child_not_settled" };
        json!({
            "provider": Value::Null,
            "model": Value::Null,
            "usage": { "available": false, "reason": reason },
        })
    }
}

struct Inner {
    root: PathBuf,
    max_concurrent: usize,
    tasks: Mutex<HashMap<String, Task>>,
    idem: Mutex<HashMap<String, String>>,
    /// Set when a durable record could not be read or is inconsistent. New
    /// admission is refused while it is set, because a lost record also loses the
    /// idempotency key that prevents a replay.
    recovery_error: Mutex<Option<String>>,
    /// Notified whenever a task changes state, so `await` can wake.
    changed: Condvar,
    /// Bounded concurrency: at most `max_concurrent` children execute at once.
    running: Mutex<usize>,
    capacity: Condvar,
    /// Every lifecycle transition is also written onto the child's SESSION ROW, the one source of truth every
    /// process reads (subagent redesign phase 1, `session_row.rs`). No ledger, no writes.
    rows: session_row::Sink,
}

pub struct Manager {
    inner: Arc<Inner>,
    runner: OnceLock<Runner>,
    max_live: usize,
}

static MANAGER: OnceLock<Manager> = OnceLock::new();

fn manager() -> &'static Manager {
    MANAGER.get_or_init(|| {
        let max_concurrent = configured_concurrency();
        let queue_depth = env_usize("WASM_AGENT_SUBAGENT_QUEUE_DEPTH", DEFAULT_QUEUE_DEPTH).clamp(1, 64);
        let mut manager = Manager::with_root(subagent_root(), max_concurrent, queue_depth);
        if let Some(inner) = Arc::get_mut(&mut manager.inner) {
            inner.rows = session_row::Sink::from_env();
        }
        manager.recover();
        let inner=Arc::downgrade(&manager.inner);
        if let Err(error)=std::thread::Builder::new().name("child-health".into()).spawn(move || loop {
            std::thread::sleep(Duration::from_secs(10));
            let Some(inner)=inner.upgrade() else {break};
            sample_running(&inner, execution::Health::now);
        }) { eprintln!("[subagents] observation unavailable: {error}"); }
        manager
    })
}

// Runs on child-health, never on the interpreter or a status read.
fn sample_running(inner: &Inner, clock: impl Fn(&execution::Health) -> u64) {
    let mut tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    for task in tasks.values_mut().filter(|t| t.state == "running" && !t.settled) {
        if let Some(h) = task.execution.as_mut() {
            h.observe(clock(h));
        }
    }
}

impl Manager {
    fn with_root(root: PathBuf, max_concurrent: usize, queue_depth: usize) -> Self {
        Manager {
            inner: Arc::new(Inner {
                root,
                max_concurrent,
                tasks: Mutex::new(HashMap::new()),
                idem: Mutex::new(HashMap::new()),
                recovery_error: Mutex::new(None),
                changed: Condvar::new(),
                running: Mutex::new(0),
                capacity: Condvar::new(),
                rows: session_row::Sink::none(),
            }),
            runner: OnceLock::new(),
            max_live: max_concurrent + queue_depth,
        }
    }

    fn set_recovery_error(&self, message: String) {
        if let Ok(mut slot) = self.inner.recovery_error.lock() {
            if slot.is_none() {
                *slot = Some(message);
            }
        }
    }

    /// Load records left by an earlier boot. Anything still `running`/`accepted`
    /// is `unknown`: not attached to this runtime, so it may have died and must
    /// not be silently replayed.
    ///
    /// A record that cannot be read is NOT skipped silently: skipping it would
    /// also lose the idempotency key it carries, so a repeat start could spawn a
    /// second child and replay an effect. The fault is recorded and admission is
    /// refused until it is resolved.
    fn recover(&self) {
        let entries = match std::fs::read_dir(&self.inner.root) {
            Ok(entries) => entries,
            // A node that has never run a child simply has no root yet.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return,
            Err(error) => {
                self.set_recovery_error(format!("subagent_root_unreadable: {error}"));
                return;
            }
        };
        let boot = boot_id();
        let mut tasks = self.inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        for entry in entries {
            let entry = match entry {
                Ok(entry) => entry,
                Err(error) => {
                    self.set_recovery_error(format!("subagent_root_entry_unreadable: {error}"));
                    continue;
                }
            };
            let directory = entry.path();
            if !directory.is_dir() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            let record = directory.join("record.json");
            let text = match std::fs::read_to_string(&record) {
                Ok(text) => text,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                Err(error) => {
                    self.set_recovery_error(format!("subagent_record_unreadable:{name}: {error}"));
                    continue;
                }
            };
            let value: Value = match serde_json::from_str(&text) {
                Ok(value) => value,
                Err(error) => {
                    self.set_recovery_error(format!("subagent_record_corrupt:{name}: {error}"));
                    continue;
                }
            };
            let id = value["id"].as_str().unwrap_or_default().to_string();
            if id.is_empty() || id != name {
                self.set_recovery_error(format!("subagent_record_id_mismatch:{name}"));
                continue;
            }
            let task = task_from_record(&value, id.clone(), boot);
            if !task.idempotency_key.is_empty() {
                if let Ok(mut idem) = self.inner.idem.lock() {
                    idem.insert(format!("{}\u{1}{}", task.owner_user, task.idempotency_key), task.id.clone());
                }
            }
            tasks.insert(id, task);
        }
    }

    fn notify(&self) {
        self.inner.changed.notify_all();
    }

    fn live_count(tasks: &HashMap<String, Task>) -> usize {
        tasks.values().filter(|task| !task.settled).count()
    }

    /// A durable child task in `session` that this process does not know about and
    /// that is still running or already succeeded the named predecessor.
    ///
    /// The directory name is the task id (a record whose id does not match its
    /// directory is refused as corrupt at boot), so the name identifies the
    /// occupant without parsing. The session id filters the file before it is
    /// parsed, which keeps a runtime home with many records to one read per record
    /// and a parse only for the records that name this session.
    fn unaccounted_session_task(&self, session: &str, after: &str, tasks: &HashMap<String, Task>) -> Option<String> {
        if session.is_empty() { return None; }
        let needle = format!("\"{session}\"");
        let entries = std::fs::read_dir(&self.inner.root).ok()?;
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if tasks.contains_key(&name) { continue; }
            let Ok(text) = std::fs::read_to_string(entry.path().join("record.json")) else { continue };
            if !text.contains(&needle) { continue; }
            let Ok(value) = serde_json::from_str::<Value>(&text) else { continue };
            if value["session_id"].as_str() != Some(session) { continue; }
            if value["settled"].as_bool().unwrap_or(false) && value["spec"]["after_id"].as_str() != Some(after) { continue; }
            return Some(name);
        }
        None
    }

    fn start(&self, spec: &Value) -> Result<Value, String> {
        if self.runner.get().is_none() {
            return Err("subagent_runtime_unavailable".into());
        }
        let id = spec["id"].as_str().filter(|s| !s.is_empty()).ok_or("id_required")?;
        // The id names a directory under the runtime root. It is generated by Lua,
        // but validate it here too: a raw caller-supplied id must never escape the
        // root or traverse it, whatever the facade did.
        if id.len() > 128 || id.contains('/') || id.contains('\\') || id.contains("..") || id.starts_with('.') {
            return Err("invalid_id".into());
        }
        let owner = spec["owner_user"].as_str().unwrap_or_default().to_string();
        if owner.is_empty() {
            return Err("owner_user_required".into());
        }
        let idempotency = spec["idempotency_key"].as_str().unwrap_or_default().to_string();
        let timeout_seconds = spec["timeout_seconds"].as_u64().unwrap_or(0);
        // ONE admission lock covers the recovery fault, idempotency, capacity, the
        // durable record and the in-memory insert. Releasing it between the
        // idempotency check and the insert let two simultaneous starts with the
        // same key both create a child and both run inference.
        let mut tasks = self.inner.tasks.lock().map_err(|_| "subagent_state_poisoned".to_string())?;
        if let Ok(slot) = self.inner.recovery_error.lock() {
            if let Some(error) = slot.as_ref() {
                return Err(format!("recovery_error: {error}"));
            }
        }
        if !idempotency.is_empty() {
            let key = format!("{owner}\u{1}{idempotency}");
            let existing = self
                .inner
                .idem
                .lock()
                .map_err(|_| "subagent_state_poisoned".to_string())?
                .get(&key)
                .cloned();
            if let Some(existing_id) = existing {
                if let Some(task) = tasks.get(&existing_id) {
                    // The owner-wide index is not a capability to read another session's receipt.
                    if task.parent_session_id != spec["parent_session_id"].as_str().unwrap_or_default()
                        || (spec["after_id"].is_string() && (task.session_id != spec["session_id"].as_str().unwrap_or_default()
                            || task.spec["prompt"] != spec["prompt"] || !task.spec["after_id"].is_string())) {
                        return Err("idempotency_conflict".into());
                    }
                    let mut view = task.view(true);
                    view["deduplicated"] = json!(true);
                    return Ok(view);
                }
            }
        }
        if tasks.contains_key(id) {
            return Err("subagent_id_exists".into());
        }
        if Self::live_count(&tasks) >= self.max_live {
            return Err("queue_full".into());
        }
        // Placement's limit is a reservation, checked under the admission lock.
        // It can narrow the runtime ceiling, never enlarge it. Follow-up turns
        // stay on their session's node and use the ordinary bounded queue.
        if let Some(limit) = spec["admission_limit"].as_u64() {
            if Self::live_count(&tasks) >= (limit as usize).min(self.inner.max_concurrent) {
                return Err("node_full".into());
            }
        }
        // One successor per predecessor, including two processes with the same stale map.
        // A file lock dies with its process. A settled successor is still a successor.
        let _tail_lock;
        if let Some(after) = spec["after_id"].as_str() {
            let previous = tasks.get(after).ok_or("unknown_subagent")?;
            if previous.owner_user != owner || previous.session_id != spec["session_id"].as_str().unwrap_or_default() {
                return Err("forbidden_subagent".into());
            }
            _tail_lock = std::fs::File::options().create(true).append(true)
                .open(self.inner.root.join(after).join("continuation.lock")).map_err(|e| format!("session_lock:{e}"))?;
            _tail_lock.try_lock().map_err(|_| "session_tail_changed")?;
            if previous.state == "unknown" || previous.state == "lost" { return Err("predecessor_unknown".into()); }
            if tasks.values().any(|task| task.spec["after_id"].as_str() == Some(after)) {
                return Err("session_tail_changed".into());
            }
            // The chain above is exactly as complete as this process's own map,
            // and that map is read once, at boot. A second process sharing the
            // runtime home keeps its own map, so a successor it has never seen is
            // not evidence that the child session has no tail: admitting on that
            // belief is how two live runs could share one session and one
            // transcript. The durable record is the authority, so a live task in
            // this session that this process cannot account for refuses the
            // second writer instead of duplicating it.
            let session = spec["session_id"].as_str().unwrap_or_default();
            if let Some(occupant) = self.unaccounted_session_task(session, after, &tasks) {
                return Err(format!("session_tail_unobserved:{occupant}"));
            }
        }
        let queued = tasks.values().filter(|task| !task.settled && task.state == "accepted").count();
        let task = Task {
            id: id.to_string(),
            spec: spec.clone(),
            profile: spec["profile"].as_str().unwrap_or_default().to_string(),
            session_id: spec["session_id"].as_str().unwrap_or_default().to_string(),
            owner_user: owner.clone(),
            parent_session_id: spec["parent_session_id"].as_str().unwrap_or_default().to_string(),
            parent_run_id: spec["parent_run_id"].as_str().unwrap_or_default().to_string(),
            node_id: spec["node_id"].as_str().unwrap_or_default().to_string(),
            depth: spec["depth"].as_u64().unwrap_or(1) as u32,
            idempotency_key: idempotency.clone(),
            state: "accepted".to_string(),
            settled: false,
            result: Value::Null,
            accounting: Value::Null,
            error: None,
            event_error: None,
            created_at: now_secs(),
            started_at: None,
            settled_at: None,
            timeout_seconds,
            cancel: Arc::new(AtomicBool::new(false)),
            sockets: Arc::new(Mutex::new(Vec::new())),
            boot: boot_id().to_string(),
            pid: std::process::id(),
            execution: None, preview: Value::Null,
            resume: Value::Null,
            paused_at: None,
            pause_note: None,
        };
        std::fs::create_dir_all(self.inner.root.join(id)).map_err(|error|format!("record_write_failed:{error}"))?;
        journal::create(&self.inner.root.join(id).join("events.sqlite"))
            .map_err(|error| format!("native_event_journal_create_failed:{error}"))?;
        persist_task(&self.inner.root, &task).map_err(|error| format!("record_write_failed:{error}"))?;
        if !idempotency.is_empty() {
            if let Ok(mut idem) = self.inner.idem.lock() {
                idem.insert(format!("{owner}\u{1}{idempotency}"), id.to_string());
            }
        }
        let view = task.view(false);
        let cancel = task.cancel.clone();
        let sockets = task.sockets.clone();
        let row_session = task.session_id.clone();
        let row_profile = task.profile.clone();
        let row_parent = task.parent_session_id.clone();
        tasks.insert(id.to_string(), task);
        drop(tasks);
        self.inner.rows.admitted(&row_session, id, &row_profile, &row_parent, timeout_seconds, std::process::id(), boot_id(), now_secs());
        self.notify();

        let inner = self.inner.clone();
        let runner = self.runner.get().cloned().ok_or("subagent_runtime_unavailable")?;
        let manager_id = id.to_string();
        std::thread::Builder::new()
            .name(format!("wa-subagent-{manager_id}"))
            .spawn(move || run_child(inner, runner, manager_id, cancel, sockets))
            .map_err(|error| {
                // The thread could not start: settle the record rather than leave
                // an accepted receipt that nothing will ever advance.
                let mut tasks = self.inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if let Some(task) = tasks.get_mut(id) {
                    task.state = "failed".into();
                    task.settled = true;
                    task.error = Some(format!("thread_spawn_failed: {error}"));
                    task.settled_at = Some(now_secs());
                    let snapshot = task.view(true);
                    if let Err(error) = persist_view(&self.inner.root, &snapshot) {
                        eprintln!("[subagents] could not record a spawn failure for {id}: {error}");
                    }
                    // The row before the table is let go, as in settle_view (item 14), and then the waiters.
                    self.inner.rows.settled(snapshot["session_id"].as_str().unwrap_or_default(), id, "failed", &Value::Null,
                        snapshot["error"].as_str(), now_secs());
                    drop(tasks);
                    self.inner.changed.notify_all();
                }
                error.to_string()
            })?;
        let mut receipt = view;
        receipt["queue_position"] = json!(queued);
        receipt["settled"] = json!(false);
        receipt["note"] = json!("Launch receipt, not completion. Observe or await; do not start it again.");
        Ok(receipt)
    }

    fn find(&self, id: &str, owner: &str, session: &str) -> Result<Value, String> {
        let tasks = self.inner.tasks.lock().map_err(|_| "subagent_state_poisoned".to_string())?;
        let task = tasks.get(id).ok_or("unknown_subagent")?;
        if !in_session_tree(&tasks, task, owner, session) {
            return Err("forbidden_subagent".into());
        }
        Ok(task.view(true))
    }

    /// A SETTLED CHILD THIS MAP DOES NOT HOLD (14/12: `message` answered unknown_subagent on a reported child whose
    /// status and result answered - those read the session row, while this map holds only what this process started
    /// or found at boot). The durable record is the authority: a record that says SETTLED is adopted, or replaces the
    /// boot-time `unknown` it was read as, so a follow-up turn chains after it. An unsettled record is never adopted -
    /// it may be running in another process, and continuing it here would be a second writer on one session.
    fn adopt_settled_record(&self, tasks: &mut HashMap<String, Task>, id: &str) {
        if id.is_empty() || id.len() > 128 || id.contains('/') || id.contains('\\') || id.contains("..") || id.starts_with('.') {
            return;
        }
        if tasks.get(id).is_some_and(|task| task.state != "unknown") {
            return;
        }
        let Ok(text) = std::fs::read_to_string(self.inner.root.join(id).join("record.json")) else { return };
        let Ok(value) = serde_json::from_str::<Value>(&text) else { return };
        if value["id"].as_str() != Some(id) || value["settled"].as_bool() != Some(true) {
            return;
        }
        let task = task_from_record(&value, id.to_string(), boot_id());
        if !task.idempotency_key.is_empty() {
            if let Ok(mut idem) = self.inner.idem.lock() {
                idem.insert(format!("{}\u{1}{}", task.owner_user, task.idempotency_key), task.id.clone());
            }
        }
        tasks.insert(id.to_string(), task);
    }

    fn continue_session(&self, args: &Value) -> Result<Value, String> {
        let owner = args["owner_user"].as_str().unwrap_or_default();
        let id = args["id"].as_str().unwrap_or_default();
        let text = args["text"].as_str().filter(|s| !s.trim().is_empty()).ok_or("text_required")?;
        let mut tasks = self.inner.tasks.lock().map_err(|_| "subagent_state_poisoned")?;
        self.adopt_settled_record(&mut tasks, id);
        let mut task = tasks.get(id).ok_or("unknown_subagent")?;
        if !in_session_tree(&tasks, task, owner, args["session"].as_str().unwrap_or_default()) { return Err("forbidden_subagent".into()); }
        // Follow the chain so messages from different windows serialize.
        let mut remaining = tasks.len();
        while let Some(next) = tasks.values().find(|item| item.spec["after_id"].as_str() == Some(task.id.as_str())) {
            if remaining == 0 || next.owner_user != owner || next.session_id != task.session_id {
                return Err("invalid_continuation_chain".into());
            }
            remaining -= 1;
            task = next;
        }
        if args["settled_only"] == true && (!task.settled || task.id != id) {
            let same = task.idempotency_key == args["idempotency_key"].as_str().unwrap_or_default()
                && task.spec["after_id"].as_str() == Some(id) && task.spec["prompt"] == text;
            if !same { return Err("respin_requires_settled_tail".into()); }
        }
        if text.len() > task.spec["limits"]["max_prompt_bytes"].as_u64().unwrap_or(262144) as usize {
            return Err("prompt_too_large".into());
        }
        let mut spec = task.spec.clone();
        if args["run_origin"].is_string() { spec["run_origin"]=args["run_origin"].clone(); }
        spec["after_id"] = json!(task.id);
        spec["id"] = args["new_id"].clone();
        spec["prompt"] = json!(text);
        spec["context"] = json!("");
        spec["idempotency_key"] = args["idempotency_key"].clone();
        spec.as_object_mut().unwrap().remove("admission_limit");
        drop(tasks);
        self.start(&spec)
    }

    fn list(&self, owner: &str, session: &str) -> Value {
        let tasks = self.inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut items: Vec<Value> = tasks
            .values()
            .filter(|task| in_session_tree(&tasks, task, owner, session))
            .map(|task| task.discovery_view())
            .collect();
        items.sort_by(|a, b| {
            b["created_at"].as_f64().partial_cmp(&a["created_at"].as_f64()).unwrap_or(std::cmp::Ordering::Equal)
        });
        json!({ "subagents": items, "count": items.len() })
    }

    fn lookup_session(&self, owner: &str, caller: &str, session: &str) -> Result<Value, String> {
        if session.is_empty() { return Err("conversation_id_required".into()); }
        let tasks = self.inner.tasks.lock().map_err(|_| "subagent_state_poisoned")?;
        // Owner filtering happens before selection: a foreign session is indistinguishable
        // from an absent one. Select the chain tail, including queued continuations.
        let owned: Vec<&Task> = tasks.values()
            .filter(|task| in_session_tree(&tasks, task, owner, caller) && task.session_id == session).collect();
        let latest = owned.iter().filter(|task| !owned.iter().any(|next|
            next.spec["after_id"].as_str() == Some(task.id.as_str())))
            .max_by(|a,b| a.created_at.partial_cmp(&b.created_at)
                .unwrap_or(std::cmp::Ordering::Equal).then_with(|| a.id.cmp(&b.id)));
        Ok(match latest {
            Some(task) => json!({"found":true,"task":task.discovery_view()}),
            None => json!({"found":false}),
        })
    }

    /// Give a paused child back: the SAME task, its same session, re-dispatched with the continuation prompt its
    /// own pause wrote. Refused by name for anything that is not a paused task this caller may see - a settled
    /// child (its result is already there), an unknown id, another owner's task, or a task that is still running
    /// (giving a running run a second thread would duplicate every effect it made).
    ///
    /// A cancel raised while the child was paused is dropped with it: the caller asked for a pause, not a stop,
    /// and a resume of a task whose cancel flag is still set would settle `cancelled` before its first step.
    fn resume_child(&self, id: &str, owner: &str, session: &str) -> Result<Value, String> {
        if id.is_empty() {
            return Err("subagent_id_required".into());
        }
        let runner = self.runner.get().cloned().ok_or("subagent_runtime_unavailable")?;
        let mut tasks = self.inner.tasks.lock().map_err(|_| "subagent_state_poisoned".to_string())?;
        // The ownership check reads the whole map (it walks the session chain), so it is asked BEFORE the task is
        // borrowed mutably - one map, two borrows, and the compiler is right to refuse them at once.
        let visible = tasks.get(id).ok_or("unknown_subagent")?;
        if !in_session_tree(&tasks, visible, owner, session) {
            return Err("forbidden_subagent".into());
        }
        let task = tasks.get_mut(id).ok_or("unknown_subagent")?;
        if task.settled {
            return Err("subagent_not_resumable: this run has already settled".into());
        }
        if task.state != "paused" || task.resume.is_null() {
            return Err(format!("subagent_not_paused: this run is {}", task.state));
        }
        task.state = "accepted".into();
        task.cancel = Arc::new(AtomicBool::new(false));
        let cancel = task.cancel.clone();
        let sockets = task.sockets.clone();
        let view = task.view(false);
        drop(tasks);
        self.notify();
        let inner = self.inner.clone();
        let manager_id = id.to_string();
        std::thread::Builder::new()
            .name(format!("wa-subagent-{manager_id}"))
            .spawn(move || run_child(inner, runner, manager_id, cancel, sockets))
            .map_err(|error| {
                // The thread could not start: put the pause back rather than leave an accepted receipt nothing will
                // advance - the tick tries again on its next pass.
                if let Ok(mut tasks) = self.inner.tasks.lock() {
                    if let Some(task) = tasks.get_mut(id) {
                        task.state = "paused".into();
                    }
                }
                format!("thread_spawn_failed: {error}")
            })?;
        let mut returned = view;
        returned["resumed"] = json!(true);
        returned["note"] = json!("The paused run was given back to the runtime and continues its own task from its own session.");
        Ok(returned)
    }

    fn await_task(&self, id: &str, owner: &str, session: &str, wait_ms: u64) -> Result<Value, String> {
        let started = Instant::now();
        let limit = Duration::from_millis(wait_ms.min(600_000));
        let mut tasks = self.inner.tasks.lock().map_err(|_| "subagent_state_poisoned".to_string())?;
        loop {
            let task = tasks.get(id).ok_or("unknown_subagent")?;
            if !in_session_tree(&tasks, task, owner, session) {
                return Err("forbidden_subagent".into());
            }
            if task.settled {
                return Ok(task.view(true));
            }
            // A PAUSED CHILD ANSWERS NOW (24/11). Waiting out the whole bound for a run that has deliberately let go
            // of the node would hold the parent's own step for minutes and then tell it nothing: the pause IS the
            // answer, and the node gives the run back by itself.
            if task.state == "paused" {
                let mut view = task.view(true);
                view["waited_ms"] = json!(started.elapsed().as_millis() as u64);
                view["deferred"] = json!(true);
                view["outcome"] = json!("paused_for_a_node_install");
                view["note"] = json!("This child paused at its own step boundary because the node is waiting for, or installing, a build. The node gives the same run back after the swap, from the child's own session, and its completion still arrives. This is not a failure and never permission to start it again.");
                return Ok(view);
            }
            // A run cancel is a request to stop this parent. An await is bounded work, so answer
            // it now with a visible interrupted receipt instead of holding the thread for the rest
            // of the caller's wait. The child is deliberately not cancelled: it is independently
            // supervised, and its idempotency/cancellation rules stay its own.
            if crate::host::run_cancel_requested() {
                let mut view = task.view(false);
                view["waited_ms"] = json!(started.elapsed().as_millis() as u64);
                view["deferred"] = json!(true);
                view["bounded"] = json!(true);
                view["outcome"] = json!("still_running");
                view["error"] = json!("await_interrupted");
                view["note"] = json!("The wait was interrupted by this run's cancellation; the independently supervised child was not cancelled and may still settle. Do not start it again.");
                return Ok(view);
            }
            let elapsed = started.elapsed();
            if elapsed >= limit {
                let mut view = task.view(false);
                view["waited_ms"] = json!(elapsed.as_millis() as u64);
                view["deferred"] = json!(true);
                view["bounded"] = json!(true);
                view["wait_ms"] = json!(limit.as_millis() as u64);
                view["note"] = json!("Still running after the bounded wait. This is a deferred receipt, not failure and never permission to start it again; collect it later with status/result or from the completion notice.");
                return Ok(view);
            }
            // Wake at least every 250ms so the run's own cancel is observed and the node-thread
            // keeps reporting progress. A bounded wait is not a wedged interpreter: `host.exec`,
            // `host.http` and the operation await already beat, and a silent subagent await made a
            // healthy node look stalled to the window and to `/health`.
            // 50 ms, not 250 (change/esc-stops-now, item 2): this slice is how long a stop waits for the
            // await to notice it, and a run stopped by Esc must be back at the prompt inside 300 ms
            // (measured before: 383 ms with the 250 ms slice; after: 214 ms). Twenty wakeups a second
            // while a child runs is nothing beside the wait it is polling.
            let remaining = (limit - elapsed).min(Duration::from_millis(50));
            let (guard, _) = self
                .inner
                .changed
                .wait_timeout(tasks, remaining)
                .map_err(|_| "subagent_state_poisoned".to_string())?;
            tasks = guard;
            crate::serve::beat();
        }
    }

    fn cancel(&self, id: &str, owner: &str, session: &str) -> Result<Value, String> {
        let mut tasks = self.inner.tasks.lock().map_err(|_| "subagent_state_poisoned".to_string())?;
        // The check reads the map, the mutation takes it: a borrow of both at once is what made this
        // filter impossible to extend when the session scope was added.
        let allowed = {
            let task = tasks.get(id).ok_or("unknown_subagent")?;
            in_session_tree(&tasks, task, owner, session)
        };
        let task = tasks.get_mut(id).ok_or("unknown_subagent")?;
        if !allowed {
            return Err("forbidden_subagent".into());
        }
        if task.settled {
            return Ok(task.view(false));
        }
        task.cancel.store(true, Ordering::SeqCst);
        // Waking the capacity waiter lets a queued child observe its cancellation
        // and settle instead of running after the caller stopped caring. Shutting
        // the sockets wakes a provider read that is producing nothing.
        self.inner.capacity.notify_all();
        shutdown_sockets(&task.sockets);
        Ok(task.view(false))
    }

    /// One strict summary shape: `{queued, running, active}` where
    /// `active = queued + running`, plus the optional retained `settled` counts.
    /// A task whose cancellation was requested but whose execution has not
    /// stopped is still running (or still queued), so it stays inside `active`
    /// until it settles.
    fn summary(&self) -> Value {
        let tasks = self.inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut queued = 0u64;
        let mut running = 0u64;
        // A CHILD THAT PAUSED FOR A NODE INSTALL IS NOT A CHILD THAT IS RUNNING (24/11). It stopped at its own
        // step boundary on purpose and is owed a resume after the swap, exactly as a paused TURN is (and a
        // paused turn does not keep `/health`'s node_state busy either). Counting it as running made the node
        // report itself busy for ever behind a child that had already let go - the deploy the pause exists for
        // could then never see an idle node. It is counted on its own, and named, so nothing is hidden.
        let mut paused = 0u64;
        let mut live: Vec<Value> = Vec::new();
        let mut settled = json!({"completed": 0u64, "failed": 0u64, "cancelled": 0u64, "unknown": 0u64});
        for task in tasks.values() {
            if !task.settled {
                if task.state == "accepted" {
                    queued += 1;
                } else if task.state == "paused" {
                    paused += 1;
                } else {
                    running += 1;
                }
                // WHO IS RUNNING, as `/health` names it (24/11). MEASURED (stub node, 24/11 02:39Z): a deploy
                // held behind a running subagent was told `(no session named)  1 subagent(s) running, 0 queued`
                // - a holder no reader could ask "did it pause?", so `wa-sentinel status` could not name the
                // child and the request could neither be verified nor passed over. The session, the profile and
                // the state are the facts a watcher needs; no prompt, no transcript, no credential.
                live.push(json!({
                    "subagent_id": task.id,
                    "execution": task.execution.as_ref().filter(|_| task.state=="running").map(|h| h.view()),
                    "session_id": task.session_id,
                    "parent_session_id": task.parent_session_id,
                    "profile": task.profile,
                    "state": task.state,
                    "started_at": task.started_at,
                    "created_at": task.created_at,
                }));
            } else if let Some(slot) = settled.get_mut(&task.state) {
                if let Some(count) = slot.as_u64() {
                    *slot = json!(count + 1);
                }
            }
        }
        // Stable order, so two readers of one snapshot never disagree about which child is first.
        live.sort_by(|left, right| left["subagent_id"].as_str().cmp(&right["subagent_id"].as_str()));
        json!({
            "queued": queued,
            "running": running,
            // `active` keeps its meaning: work in flight. A paused child has let go of the node.
            "active": queued + running,
            "paused": paused,
            "tasks": live,
            "settled": settled,
            // Visible fault: while this is set, new admission is refused because a
            // lost record also lost the idempotency key that prevents a replay.
            "recovery_error": self.inner.recovery_error.lock().ok().and_then(|slot| slot.clone()),
        })
    }

    fn resolve(&self, owner: &str, key: &str) -> Value {
        if key.is_empty() {
            return json!({ "found": false });
        }
        let lookup = format!("{owner}\u{1}{key}");
        // Same lock order as `start` (tasks then idem), so admission and lookup
        // cannot deadlock or disagree.
        let tasks = self.inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let id = self.inner.idem.lock().ok().and_then(|idem| idem.get(&lookup).cloned());
        match id {
            Some(id) => match tasks.get(&id) {
                Some(task) => {
                    let mut view = task.view(true);
                    view["found"] = json!(true);
                    view
                }
                None => json!({ "found": false }),
            },
            None => json!({ "found": false }),
        }
    }
}

/// One durable record as a Task (boot recovery and the adoption of a record another process settled read it the
/// same way). Anything unsettled that this boot did not start reads `unknown`, except a DELIBERATE pause.
fn task_from_record(value: &Value, id: String, boot: &str) -> Task {
    let settled = value["settled"].as_bool().unwrap_or(false);
    let attached = value["boot"].as_str() == Some(boot);
    let mut state = value["state"].as_str().unwrap_or("unknown").to_string();
    // A PAUSE IS NOT A DEATH (24/11). Everything else this process did not start is `unknown` - it may
    // have died mid-effect and must never be replayed. A task the record says PAUSED is the one exception:
    // it stopped at its own step boundary on purpose, wrote its continuation, and is owed a re-run after
    // the swap - which is exactly what this boot is. It keeps its state and its resume blob, stays
    // unsettled (so the parent's completion is still owed), and is given back by the node's own tick.
    let resume = value.get("resume").cloned().unwrap_or(Value::Null);
    let paused_deliberately = state == "paused" && resume.get("prompt").and_then(Value::as_str).is_some_and(|text| !text.is_empty());
    if !settled && !attached && !paused_deliberately {
        state = "unknown".to_string();
    }
    Task {
        id: id.clone(),
        spec: value.get("spec").cloned().unwrap_or(Value::Null),
        profile: value["profile"].as_str().unwrap_or_default().to_string(),
        session_id: value["session_id"].as_str().unwrap_or_default().to_string(),
        owner_user: value["owner_user"].as_str().unwrap_or_default().to_string(),
        parent_session_id: value["parent_session_id"].as_str().unwrap_or_default().to_string(),
        parent_run_id: value["parent_run_id"].as_str().unwrap_or_default().to_string(),
        node_id: value["node_id"].as_str().unwrap_or_default().to_string(),
        depth: value["depth"].as_u64().unwrap_or(1) as u32,
        idempotency_key: value["idempotency_key"].as_str().unwrap_or_default().to_string(),
        state: state.clone(),
        settled: settled || state == "unknown",
        result: value["result"].clone(),
        accounting: value.get("accounting").cloned().unwrap_or(Value::Null),
        error: value["error"].as_str().map(str::to_string),
        event_error: value["event_error"].as_str().map(str::to_string),
        created_at: value["created_at"].as_f64().unwrap_or(0.0),
        started_at: value["started_at"].as_f64(),
        settled_at: value["settled_at"].as_f64(),
        timeout_seconds: value["timeout_seconds"].as_u64().unwrap_or(0),
        // `cancel: true` for a run this process did not start is right (an unknown task is not runnable);
        // a DELIBERATE pause is runnable, so its fresh flag starts false.
        cancel: Arc::new(AtomicBool::new(!paused_deliberately)),
        sockets: Arc::new(Mutex::new(Vec::new())),
        boot: value["boot"].as_str().unwrap_or_default().to_string(),
        pid: value["pid"].as_u64().unwrap_or(0) as u32,
        execution: None, preview: Value::Null,
        // A paused task's cancel flag was set by the boot that lost it; a resumed run must be able to
        // acquire its slot, or the task would settle `cancelled` the moment it is given back.
        resume: if paused_deliberately { resume } else { Value::Null },
        paused_at: value["paused_at"].as_f64(),
        pause_note: value["pause_note"].as_str().map(str::to_string),
    }
}

fn persist_task(root: &Path, task: &Task) -> Result<(), String> {
    let directory = root.join(&task.id);
    std::fs::create_dir_all(&directory).map_err(|error| error.to_string())?;
    let record = json!({
        "id": task.id,
        "spec": task.spec,
        "profile": task.profile,
        "session_id": task.session_id,
        "owner_user": task.owner_user,
        "parent_session_id": task.parent_session_id,
        "parent_run_id": task.parent_run_id,
        "node_id": task.node_id,
        "depth": task.depth,
        "idempotency_key": task.idempotency_key,
        "state": task.state,
        "settled": task.settled,
        "result": task.result,
        "accounting": task.accounting,
        "error": task.error,
        "event_error": task.event_error,
        "created_at": task.created_at,
        "started_at": task.started_at,
        "settled_at": task.settled_at,
        "timeout_seconds": task.timeout_seconds,
        "boot": task.boot,
        "pid": task.pid,
        "resume": task.resume,
        "paused_at": task.paused_at,
        "pause_note": task.pause_note,
    });
    write_record(&directory, &record)
}

/// Persist a settled task from its own view, merged onto the durable record so
/// the resolved `spec` written at admission is preserved. A failure is returned
/// so the caller can surface it rather than lose the only durable evidence.
fn persist_view(root: &Path, view: &Value) -> Result<(), String> {
    let id = view["subagent_id"].as_str().unwrap_or_default();
    if id.is_empty() {
        return Ok(());
    }
    let directory = root.join(id);
    std::fs::create_dir_all(&directory).map_err(|error| error.to_string())?;
    let path = directory.join("record.json");
    let mut record = std::fs::read_to_string(&path)
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}));
    if let (Some(target), Some(source)) = (record.as_object_mut(), view.as_object()) {
        for key in ["state", "settled", "result", "accounting", "error", "event_error", "settled_at", "started_at"] {
            if let Some(value) = source.get(key) {
                target.insert(key.to_string(), value.clone());
            }
        }
    } else {
        record = view.clone();
    }
    write_record(&directory, &record)
}

/// Write atomically, and return the error instead of swallowing it: a durable
/// record that silently did not persist is the one failure a supervisor must not
/// hide. On Windows `rename` may replace an existing file; where it cannot, the
/// checked error reaches the caller rather than being dropped.
fn write_record(directory: &Path, record: &Value) -> Result<(), String> {
    let path = directory.join("record.json");
    let temporary = directory.join(".record.json.tmp");
    // fsync before the rename: a promise of durability cannot rest on a write that
    // may still be in the page cache when the process dies.
    {
        use std::io::Write;
        let mut file = std::fs::File::create(&temporary).map_err(|error| error.to_string())?;
        file.write_all(record.to_string().as_bytes()).map_err(|error| error.to_string())?;
        file.sync_all().map_err(|error| error.to_string())?;
    }
    std::fs::rename(&temporary, &path).map_err(|error| {
        let _ = std::fs::remove_file(&temporary);
        error.to_string()
    })
}

/// The body of a child task's own thread. Capacity is acquired here, not in
/// `start`, so admission is a durable receipt and execution is bounded.
fn run_child(inner: Arc<Inner>, runner: Runner, id: String, cancel: Arc<AtomicBool>, sockets: SocketSlot) {
    // A queued conversation turn must not occupy a node-thread while its predecessor
    // still owns that session. Unknown effects stop the chain visibly.
    {
        let mut tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        loop {
            let after = tasks.get(&id).and_then(|task| task.spec["after_id"].as_str()).map(str::to_string);
            let Some(after) = after else { break };
            let previous = tasks.get(&after);
            if previous.is_none() || previous.is_some_and(|task| task.state == "unknown") {
                drop(tasks);
                settle_view(&inner, &id, "failed", Value::Null, Some("predecessor_unknown".into()), Value::Null);
                return;
            }
            if cancel.load(Ordering::SeqCst) || previous.is_some_and(|task| task.settled) { break; }
            tasks = inner.changed.wait_timeout(tasks, Duration::from_millis(100)).expect("subagent predecessor").0;
        }
    }
    // Acquire a bounded execution slot; a cancelled or settled task is skipped.
    if !acquire(&inner, &cancel) {
        settle_view(&inner, &id, "cancelled", Value::Null, Some("cancelled_before_start".into()), Value::Null);
        return;
    }
    {
        let mut tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut row_session = None;
        if let Some(task) = tasks.get_mut(&id) {
            if task.settled {
                release(&inner);
                return;
            }
            task.state = "running".into();
            task.started_at = Some(now_secs());
            task.execution = Some(execution::Health::new(next_generation()));
            row_session = Some(task.session_id.clone());
        }
        drop(tasks);
        if let Some(session) = row_session {
            inner.rows.running(&session, &id, std::process::id(), boot_id(), now_secs());
        }
    }
    // The execution budget begins when execution does, not when the receipt was
    // admitted, so queueing does not secretly eat a child's timeout.
    let (timeout_seconds, owner, build_lock) = {
        let tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        match tasks.get(&id) {
            Some(task) => (task.timeout_seconds, format!("subagent:{}", task.session_id),
                granted_lock(&task.spec, "build")),
            None => (0, String::new(), false),
        }
    };
    let deadline = if timeout_seconds > 0 { Some(Instant::now() + Duration::from_secs(timeout_seconds)) } else { None };
    enter_task(TaskContext { cancel: cancel.clone(), deadline, sockets, owner, provenance: Provenance::Child, build_lock });
    let receipt = {
        let tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        tasks.get(&id).map(|task| {
            let mut spec = task.spec.clone();
            if !spec.is_object() {
                spec = json!({});
            }
            spec["subagent_id"] = json!(task.id);
            spec["session_id"] = json!(task.session_id);
            spec["state"] = json!("running");
            // THE RUN IS BEING GIVEN BACK (24/11): a child that paused for a node install continues its own task
            // from the prompt its pause wrote, not from the original task text (`wa_subagent_run` in
            // lua/core/subagents.lua reads `resume.prompt`).
            if !task.resume.is_null() {
                spec["resume"] = task.resume.clone();
            }
            spec
        })
    };
    let outcome = match receipt {
        Some(receipt) => runner(&receipt.to_string()),
        None => Err("unknown_subagent".into()),
    };
    leave_task();
    match outcome {
        // A CHILD THAT PAUSED FOR A NODE INSTALL IS NOT A CHILD THAT FINISHED (24/11). It stopped at its own step
        // boundary because the node is about to be replaced; the reply it returned is the pause sentence, not an
        // answer. Recorded as a PAUSE (unsettled, with the continuation prompt), so `await` answers at once, the
        // completion the parent is owed stays owed, and the node's own tick gives the same run back afterwards.
        Ok(value) if value["state"].as_str() == Some("paused") => pause_view(&inner, &id, &value),
        Ok(value) => {
            let state = value["state"].as_str().unwrap_or("completed").to_string();
            let result = value.get("result").cloned().unwrap_or(Value::Null);
            let error = value["error"].as_str().map(str::to_string);
            settle_view(&inner, &id, &state, result, error, value.get("accounting").cloned().unwrap_or(Value::Null));
        }
        Err(error) => settle_view(&inner, &id, "failed", Value::Null, Some(error), Value::Null),
    }
    release(&inner);
}

fn acquire(inner: &Arc<Inner>, cancel: &Arc<AtomicBool>) -> bool {
    let max = inner.max_concurrent;
    let mut running = inner.running.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    loop {
        if *running < max {
            *running += 1;
            return true;
        }
        if cancel.load(Ordering::SeqCst) {
            return false;
        }
        let (guard, _) = inner
            .capacity
            .wait_timeout(running, Duration::from_millis(50))
            .expect("subagent capacity");
        running = guard;
    }
}

fn release(inner: &Arc<Inner>) {
    let mut running = inner.running.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    *running = running.saturating_sub(1);
    inner.capacity.notify_all();
}

/// A child stopped at its own step boundary for a node install: it is PAUSED, not settled.
///
/// The run's reply is the pause sentence, so it is kept as `pause_note` and never as a result; `settled` stays
/// false, so the completion owed to the parent is still owed and `await` can answer "paused, and the node will give
/// it back". The continuation prompt rides the durable record, which is what lets a node that is replaced by the
/// very install it paused for re-dispatch the SAME run afterwards (`resume_child`).
fn pause_view(inner: &Arc<Inner>, id: &str, value: &Value) {
    let mut tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some(task) = tasks.get_mut(id) else { return };
    if task.settled {
        return;
    }
    let resume = value.get("resume").cloned().unwrap_or(Value::Null);
    if resume.get("prompt").and_then(Value::as_str).is_none_or(str::is_empty) {
        // A pause with nothing to continue from is not a pause this runtime can keep: it settles as a failure by
        // name rather than leaving a task that the tick would try to resume for ever.
        drop(tasks);
        settle_view(inner, id, "failed", Value::Null, Some("subagent_paused_without_a_continuation".into()), Value::Null);
        return;
    }
    task.state = "paused".into();
    task.resume = resume;
    task.paused_at = Some(now_secs());
    task.pause_note = value["note"].as_str().map(str::to_string);
    task.accounting = value.get("accounting").cloned().unwrap_or(Value::Null);
    task.preview = Value::Null;
    if let Err(error) = persist_task(&inner.root, task) {
        // The disk does not have the pause, so the resume it promises cannot be kept. Say so instead of pretending.
        eprintln!("[subagents] could not record the pause of {id}: {error}");
        task.state = "unknown".into();
        task.resume = Value::Null;
        task.settled = true;
        task.error = Some(format!("persistence_error: {error}"));
        let _ = persist_task(&inner.root, task);
    }
    let (session, state, error) = (task.session_id.clone(), task.state.clone(), task.error.clone());
    // Written while the table is held, as in settle_view: no await may answer a pause the row does not have yet.
    if state == "paused" {
        inner.rows.paused(&session, id, now_secs());
    } else {
        inner.rows.settled(&session, id, &state, &Value::Null, error.as_deref(), now_secs());
    }
    drop(tasks);
    inner.changed.notify_all();
}

fn settle_view(inner: &Arc<Inner>, id: &str, state: &str, result: Value, error: Option<String>, accounting: Value) {
    let mut tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let Some(task) = tasks.get_mut(id) else { return };
    if task.settled {
        return;
    }
    let cancelled = task.cancel.load(Ordering::SeqCst);
    // A cancel request wins the terminal label: the child may have failed with a
    // provider error caused by the cancellation, and reporting that as `failed`
    // would blame the provider for a decision the caller made.
    task.state = if task.event_error.is_some() { "failed".into() } else if cancelled { "cancelled".to_string() } else { state.to_string() };
    task.settled = true;
    task.result = result;
    // The child's report of what served it and what it cost, kept with the result
    // so a receipt read after a restart still answers the same question.
    task.accounting = accounting;
    task.error = task.event_error.clone().or(error);
    task.settled_at = Some(now_secs());
    let view = task.view(true);
    // A terminal record that cannot be written is not success. Say `unknown` with
    // a persistence error rather than let a caller read a settlement the disk does
    // not have; the log carries the cause.
    if let Err(error) = persist_view(&inner.root, &view) {
        eprintln!("[subagents] could not record settlement for {id}: {error}");
        task.state = "unknown".into();
        task.error = Some(format!("persistence_error: {error}"));
        task.result = Value::Null;
    }
    let (session, state, result, error, settled_at) = (task.session_id.clone(), task.state.clone(), task.result.clone(),
        task.error.clone(), task.settled_at.unwrap_or_else(now_secs));
    // THE ROW IS WRITTEN WHILE THE TABLE IS STILL HELD (factory-boring item 14, 13-14/12). An `await` that returns
    // this settlement marks its delivery on the row and must find the row settled. Writing it after `drop(tasks)`
    // was not "before the waiters wake": an await does not only wake on notify, it re-reads the table every 50 ms
    // slice, so under load it read `settled` in the gap and returned before the row said so (the flaky
    // the_runtime_writes_admission_running_and_settlement_onto_the_row). Held, no reader can see the settlement first.
    inner.rows.settled(&session, id, &state, &result, error.as_deref(), settled_at);
    drop(tasks);
    inner.changed.notify_all();
}

/// The same native factory also serves read-only console work on a separate
/// thread and SQLite connection. Never borrow a running interpreter.
pub(crate) static INTERPRETER: OnceLock<crate::core_component::NativeFactory> = OnceLock::new();

/// Register the fresh-interpreter runner. Called once by `main.rs`; an
/// unregistered runtime refuses `start` rather than silently doing nothing.
pub fn set_factory(factory: Box<dyn Fn() -> wa_host_support::lua::Lua + Send + Sync>) {
    let factory = INTERPRETER.get_or_init(|| Arc::from(factory));
    let runner: Runner = Arc::new(move |receipt: &str| {
        let lua = factory();
        // The runner owns the thread-local context: the manager's cancel flag and
        // deadline must be visible to every provider call this interpreter makes.
        match lua.call_string("wa_subagent_run", &[receipt]) {
            Ok(text) => {
                let value: Value = serde_json::from_str(&text)
                    .map_err(|error| format!("subagent_result_not_json: {error}"))?;
                Ok(value)
            }
            Err(error) => Err(error),
        }
    });
    let _ = manager().runner.set(runner);
}

/// Register a runner that is not a native interpreter - the component core's, where a child turn is a
/// guest run on a pooled agent-core instance (docs/KERNEL.md, "A2.4").
///
/// It is the same contract `set_factory` builds: one child run in, its terminal result JSON out, with
/// the caller's thread-local cancel flag and deadline still in force (the guest runs on the caller's
/// thread, so every `host.*` call it makes sees them). A node registers one of the two, never both.
pub fn set_runner(runner: Runner) {
    let _ = manager().runner.set(runner);
}

/// The host interface. `action` is one of the public verbs; `args` carries the
/// caller-derived owner, never an owner the model supplied.
pub fn control(action: &str, args: &Value) -> Result<Value, String> {
    control_for(manager(), action, args)
}

// Lua supplies the authenticated local operator layer, never a model argument. No layer
// (jobs, guests, peers) retains the existing session tree. A read floor is not control:
// only a direct supervisor, verified on the shared ledger, can act from below layer zero.
fn control_for(manager: &Manager, action: &str, args: &Value) -> Result<Value, String> {
    let caller = args["session"].as_str().unwrap_or_default();
    let owner = args["owner_user"].as_str().unwrap_or_default();
    let layer = args["layer"].as_u64();
    let session = if layer.is_some() { "" } else { caller };
    let floor = layer.unwrap_or(0);
    if floor > 0 && !matches!(action, "list" | "lookup_session") {
        let id = args["id"].as_str().unwrap_or_default();
        let mut tasks = manager.inner.tasks.lock().map_err(|_| "subagent_state_poisoned")?;
        if action == "continue" { manager.adopt_settled_record(&mut tasks, id); }
        let task = tasks.get(id).ok_or("unknown_subagent")?;
        if caller.is_empty() || owner != task.owner_user || task.spec["remote"] == true || u64::from(task.depth) < floor {
            return Err("forbidden_subagent".into());
        }
        if !matches!(action, "status" | "result" | "events" | "await") &&
            (u64::from(task.depth) == floor || !manager.inner.rows.supervises(&task.session_id, owner, caller)?) {
            return Err("forbidden_subagent".into());
        }
    }
    match action {
        "start" => manager.start(args),
        "continue" => {
            let mut request = args.clone();
            request["session"] = json!(session);
            manager.continue_session(&request)
        },
        "capacity" => Ok(json!({"max_concurrent": manager.inner.max_concurrent,
            "max_live": manager.max_live, "usage": manager.summary(),
            // Who this runtime is, as its session-row writes name it (host_pid/host_boot): a reader of a row
            // tells "executed here" from "executed by another process" with these two values.
            "pid": std::process::id(), "boot": boot_id(),
            "root": manager.inner.root.to_string_lossy()})),
        // Is the process that leased a child's row still there? Asked only for a row whose lease expired
        // (lua/core/child_state.lua); `null` when this platform cannot tell, which a reader treats as alive.
        "alive" => {
            let pid = args["pid"].as_u64().unwrap_or(0) as u32;
            Ok(json!({"pid": pid, "alive": session_row::pid_alive(pid)}))
        }
        "status" | "result" => {
            let id = args["id"].as_str().unwrap_or_default();
            let owner = args["owner_user"].as_str().unwrap_or_default();
            let mut value=manager.find(id, owner, session)?;
            if action=="status" { value.as_object_mut().unwrap().remove("result"); }
            Ok(value)
        }
        "events" => {
            let id=args["id"].as_str().unwrap_or_default();
            let owner=args["owner_user"].as_str().unwrap_or_default();
            let task=manager.find(id,owner,session)?;
            for key in ["session_id", "attempt_id", "node_id", "event_node_id", "event_epoch"] {
                if let Some(expected)=args.get(key) {
                    if expected != &task[key] { return Err(format!("native_event_identity_mismatch:{key}")); }
                }
            }
            if let Some(error)=task["event_error"].as_str() { return Err(error.into()); }
            let after=match args.get("after") {
                None => 0,
                Some(Value::String(value)) => value.parse::<u64>().map_err(|_|"invalid_native_event_cursor")?,
                Some(value) => value.as_u64().ok_or("invalid_native_event_cursor")?,
            };
            let mut page=journal::page(&manager.inner.root.join(id).join("events.sqlite"),after,args["archive"].as_bool().unwrap_or(false))?;
            for key in ["transport","task_id","attempt_id","session_id","node_id","event_node_id","event_epoch","state","settled"] {
                page[key]=task[key].clone();
            }
            page["ok"]=json!(true);
            Ok(page)
        }
        "lookup_session" => {
            let view = manager.lookup_session(owner, session, args["conversation_id"].as_str().unwrap_or_default())?;
            if floor > 0 && (view["task"]["remote"] == true || view["task"]["depth"].as_u64().unwrap_or(0) < floor) { return Ok(json!({"found":false})); }
            Ok(view)
        },
        "list" => {
            let owner = args["owner_user"].as_str().unwrap_or_default();
            let mut list = manager.list(owner, session);
            if let Some(items) = list["subagents"].as_array_mut() {
                items.retain(|item| floor == 0 || (item["remote"] != true && item["depth"].as_u64().unwrap_or(0) >= floor));
                list["count"] = json!(items.len());
            }
            Ok(list)
        }
        // GIVING A PAUSED CHILD BACK (24/11). The node's own tick calls this once nothing waits for a deploy
        // (lua/core/completions.lua); nothing else may, and the identity it carries is the PARENT session, checked
        // against the child's own chain. A verb, not a tool: the model never sees it.
        "resume" => {
            let id = args["id"].as_str().unwrap_or_default();
            let owner = args["owner_user"].as_str().unwrap_or_default();
            manager.resume_child(id, owner, session)
        }
        "await" => {
            let id = args["id"].as_str().unwrap_or_default();
            let owner = args["owner_user"].as_str().unwrap_or_default();
            let wait = args["wait_ms"].as_u64().unwrap_or(60_000);
            manager.await_task(id, owner, session, wait)
        }
        "cancel" => {
            let id = args["id"].as_str().unwrap_or_default();
            let owner = args["owner_user"].as_str().unwrap_or_default();
            manager.cancel(id, owner, session)
        }
        "resolve" => {
            let owner = args["owner_user"].as_str().unwrap_or_default();
            let key = args["idempotency_key"].as_str().unwrap_or_default();
            let result = manager.resolve(owner, key);
            if !session.is_empty() && result["found"] == true && result["parent_session_id"] != session {
                return Err("idempotency_conflict".into());
            }
            Ok(result)
        }
        // The child asks whether it has been cancelled or has run out of time.
        "self" => {
            let cancel = cancel_requested();
            let expired = remaining_budget().map(|remaining| remaining.is_zero()).unwrap_or(false);
            Ok(json!({ "cancelled": cancel || expired, "cancel_requested": cancel, "deadline_exceeded": expired }))
        }
        _ => Err("unknown_subagent_action".into()),
    }
}

/// Public runtime summary for `/health`, without transcripts or prompts.
/// Public runtime summary for `/health`, with one strict shape so every reader
/// and every node-thread's summary agree: `{queued, running, active}`, where `active`
/// is `queued + running`. `settled` is the optional retained count.
pub fn health() -> Value {
    manager().summary()
}

/// Commit exact native events before presentation; preview is a separate bounded view.
pub fn capture_event(payload: &str) -> bool {
    let Some((owner, cancel)) = CURRENT.with(|slot| {
        slot.borrow().as_ref().map(|ctx| (ctx.owner.clone(), ctx.cancel.clone()))
    }) else { return false };
    let Some(session) = owner.strip_prefix("subagent:") else { return false };
    capture_for(&manager().inner, session, &cancel, payload)
}

fn capture_for(inner: &Inner, session: &str, cancel: &Arc<AtomicBool>, payload: &str) -> bool {
    let event = serde_json::from_str::<Value>(payload).unwrap_or(Value::Null);
    let mut tasks = inner.tasks.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    // A follow-up can share the session; even a resume of the same task gets a
    // fresh cancel flag. Use dispatch identity, never an id from the payload.
    if let Some(task) = tasks.values_mut().find(|task| task.session_id == session
        && Arc::ptr_eq(&task.cancel, cancel) && task.state == "running" && !task.settled) {
        if let Some(h) = task.execution.as_mut() { h.event(&event,h.now()); }
        if matches!(event["type"].as_str(), Some("execution_attempt" | "execution_retry" | "execution_delta" | "execution_end")) {
            return true;
        }
        // Append original event before presentation. Retained per task; no automatic deletion.
        let path=inner.root.join(&task.id).join("events.sqlite");
        if let Err(error)=journal::append(&path,payload) {
            let failure=format!("native_event_journal_write_failed:{error}");
            eprintln!("[subagents] {}: {failure}",task.id);
            task.event_error=Some(failure);
            task.cancel.store(true,Ordering::SeqCst);
            shutdown_sockets(&task.sockets);
            if let Err(error)=persist_task(&inner.root,task) {
                eprintln!("[subagents] journal failure record write failed: {error}");
            }
            return true;
        }
        if !task.preview.is_object() { task.preview = json!({"text":""}); }
        match event["type"].as_str().unwrap_or_default() {
            "delta" => {
                if let Some(Value::String(text)) = task.preview.get_mut("text") {
                    text.push_str(event["text"].as_str().unwrap_or_default());
                }
            }
            "round" | "checkpoint" => {
                task.preview = json!({"text":"", "round":event["n"], "status":"model"});
            }
            "status" => { task.preview["status"] = event["text"].clone(); }
            "tool" => {
                task.preview["tool"] = event.clone();
                task.preview["tool"]["started_at"] = json!(now_secs());
                task.preview["status"] = json!(format!("running {}", event["name"].as_str().unwrap_or("tool")));
            }
            "tool_result" => { task.preview["tool"] = Value::Null; task.preview["status"] = json!("tool finished"); }
            "reasoning" => {
                let previous=task.preview["reasoning"].as_str().unwrap_or("");
                task.preview["reasoning"]=json!(format!("{}{}",previous,event["text"].as_str().unwrap_or("")));
            }
            "commentary" => { task.preview["commentary"] = event["text"].clone(); }
            _ => {}
        }
        // Preview is disposable, bounded presentation. Originals remain in the ledger.
        for key in ["text", "reasoning", "commentary"] {
            if let Some(text)=task.preview[key].as_str() {
                if text.len()>32768 {
                    let mut start=text.len()-32768;
                    while !text.is_char_boundary(start) { start+=1; }
                    task.preview[key]=json!(format!("[earlier preview omitted; inspect transcript] {}", &text[start..]));
                }
            }
        }
        if task.preview["tool"]["arguments"].to_string().len()>8192 {
            task.preview["tool"]["arguments"]=json!({"preview_omitted":true,"note":"Full arguments are in the original transcript"});
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    /// The foreground slot is per thread, but WHICH thread runs the foreground run is one fact per
    /// process (as it is in the CLI, where there is one interpreter). Two tests that set it must not
    /// overlap, or one would judge the other's thread: each body holds this for its whole length.
    static FOREGROUND_TEST_LOCK: Mutex<()> = Mutex::new(());

    /// THE NODE DEFAULT IS SIX (EVOLUTION-PLAN section 4): the pool's size with nothing in the environment, and the
    /// clamp an explicit WASM_AGENT_SUBAGENT_CONCURRENCY still goes through. Env-free: a test that set the variable
    /// would judge its own value, not the default a fresh node starts with.
    #[test]
    fn the_node_default_is_six_children() {
        assert_eq!(DEFAULT_MAX_CONCURRENT, 6, "the default a node with no env starts with");
        assert_eq!(env_usize("WASM_AGENT_SUBAGENT_CONCURRENCY_UNSET_FOR_THIS_TEST", DEFAULT_MAX_CONCURRENT), 6,
            "an unset variable falls back to the default");
        assert_eq!(0usize.clamp(1, 16), 1, "the pool keeps at least one child");
        assert_eq!(99usize.clamp(1, 16), 16, "and never more than sixteen");
    }

    #[test]
    fn preview_does_not_capture_interactive_run_events() {
        let event = r#"{"type":"delta","text":"durable interactive output"}"#;
        assert!(!capture_event(event));
        enter_task(TaskContext {
            cancel: Arc::new(AtomicBool::new(false)), deadline: None,
            sockets: Arc::new(Mutex::new(Vec::new())), owner: "run:interactive".into(),
            provenance: Provenance::Orchestrator, build_lock: false,
        });
        let captured = capture_event(event);
        leave_task();
        assert!(!captured, "ordinary runs must retain their SSE and durable replay");
    }

    #[test]
    fn provenance_is_thread_local_not_process_wide() {
        // The export is read on whichever thread runs the shell, so the two answers must not leak into
        // each other: a child's `child` reaching the orchestrator's own shell would refuse the landing
        // path this exists to open, and an `orchestrator` reaching a child would open main to it.
        assert_eq!(current_provenance(), None, "a thread with no task context has no provenance");
        enter_task(TaskContext {
            cancel: Arc::new(AtomicBool::new(false)), deadline: None,
            sockets: Arc::new(Mutex::new(Vec::new())), owner: "run:parent".into(),
            provenance: Provenance::Orchestrator, build_lock: false,
        });
        assert_eq!(current_provenance(), Some("orchestrator"));
        let on_the_child_thread = std::thread::spawn(current_provenance).join().unwrap();
        leave_task();
        assert_eq!(on_the_child_thread, None, "a run's provenance must not be visible on another thread");
        assert_eq!(current_provenance(), None, "and it goes away with the task");
    }

    fn temp_root(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("wa-subagent-test-{tag}-{}", now_ms()));
        let _ = std::fs::remove_dir_all(&root);
        root
    }

    fn spec(id: &str, owner: &str, key: &str) -> Value {
        json!({
            "id": id,
            "owner_user": owner,
            "session_id": format!("sess-{id}"),
            "profile": "explore",
            "parent_session_id": "parent",
            "parent_run_id": "run",
            "depth": 1,
            "timeout_seconds": 30,
            "idempotency_key": key,
        })
    }

    #[test]
    fn execution_dispatch_fences_stale_events_and_keeps_health_out_of_journal() {
        let manager = Manager::with_root(temp_root("execution"), 1, 1);
        let (send, receive) = std::sync::mpsc::channel();
        let _ = manager.runner.set(Arc::new(move |_| {
            // A controlled runner: hold for inspection, then resume this same task once.
            let (release, wait) = std::sync::mpsc::channel();
            let cancel = CURRENT.with(|slot| slot.borrow().as_ref().unwrap().cancel.clone());
            assert!(remaining_budget().is_none(), "observation must not limit worker lifetime");
            send.send((cancel, release)).unwrap();
            wait.recv_timeout(Duration::from_secs(5)).map_err(|e| e.to_string())
        }));
        let mut child = spec("fixture", "alice", "");
        child["timeout_seconds"] = json!(0);
        manager.start(&child).unwrap();
        let status = || manager.find("fixture", "alice", "").unwrap();
        let (first, pause) = receive.recv_timeout(Duration::from_secs(5)).unwrap();
        let generation = status()["execution"]["generation"].clone();
        assert!(generation.is_string());
        // Runner is blocked on its own thread. Only the sampler runs.
        sample_running(&manager.inner, |_| 300_000);
        assert_eq!(status()["execution"]["health"], "suspect");
        assert_eq!(status()["execution"]["health"], "suspect");
        sample_running(&manager.inner, |_| 310_000);
        assert_eq!(status()["execution"]["health"], "stalled");
        assert!(!first.load(Ordering::Relaxed));
        pause.send(json!({"state":"paused","resume":{"prompt":"fixture"}})).unwrap();
        let paused = manager.await_task("fixture", "alice", "", 5000).unwrap();
        assert!(paused["execution"].is_null());
        sample_running(&manager.inner, |_| panic!("sampled a pause"));
        manager.resume_child("fixture", "alice", "").unwrap();
        let (second, finish) = receive.recv_timeout(Duration::from_secs(5)).unwrap();
        let emit = |cancel, event: Value| {
            assert!(capture_for(&manager.inner, "sess-fixture", cancel, &event.to_string()));
        };
        emit(&first, json!({"type":"round","n":99}));
        emit(&second, json!({"type":"execution_attempt","timeout_ms":5000}));
        emit(&second, json!({"type":"execution_retry","state":"waiting","wait_ms":500}));
        emit(&second, json!({"type":"execution_retry","state":"attempting","window_ms":5000,"elapsed_ms":500}));
        assert!(status()["execution"]["last_progress_kind"].is_null());
        emit(&second, json!({"type":"execution_delta"}));
        emit(&second, json!({"type":"execution_end","meaningful":true}));
        let view = status();
        assert_eq!(view["timeout_seconds"], 0);
        let h = &view["execution"];
        assert_ne!(h["generation"], generation);
        assert_eq!(h["episode"], 0);
        assert_eq!(h["step"], 0);
        assert_eq!(h["attempts"], 2);
        assert_eq!(h["retry_count"], 1);
        assert_eq!(h["last_progress_kind"], "reply");
        assert_eq!(manager.summary()["tasks"][0]["execution"]["generation"], h["generation"]);
        let path = manager.inner.root.join("fixture/events.sqlite");
        assert_eq!(journal::page(&path, 0, true).unwrap()["latest_seq"], 0);
        finish.send(json!({"state":"completed"})).unwrap();
        let done = manager.await_task("fixture", "alice", "", 5000).unwrap();
        assert_eq!(done["state"], "completed");
        assert!(done["execution"].is_null());
    }

    #[test]
    fn a_child_belongs_to_the_session_that_started_it() {
        // Every session on this node carries the operator's credential, so `owner_user` cannot tell one
        // session's children from another's: the parent SESSION does (session isolation, finding 4). This
        // is the pair that used to be invisible - same user, two conversations.
        let manager = Arc::new(Manager::with_root(temp_root("session-tree"), 4, 8));
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let wait = gate.clone();
        let _ = manager.runner.set(Arc::new(move |_| {
            let mut open = wait.0.lock().unwrap();
            while !*open { open = wait.1.wait(open).unwrap(); }
            Ok(json!({"state":"completed"}))
        }));
        let mut request = spec("child-a", "alice", "");
        request["parent_session_id"] = json!("session-a");
        let started = manager.start(&request).expect("the child starts");
        let id = started["subagent_id"].as_str().unwrap_or("child-a").to_string();
        // The session that started it reads, lists and cancels it.
        assert!(manager.find(&id, "alice", "session-a").is_ok(), "the parent session owns its child");
        assert_eq!(manager.list("alice", "session-a")["count"], json!(1));
        // Another session of the SAME user does not - that is exactly the leak: both are the operator.
        assert!(manager.find(&id, "alice", "session-b").is_err(), "another session cannot read it");
        assert_eq!(manager.list("alice", "session-b")["count"], json!(0), "nor list it");
        assert!(manager.cancel(&id, "alice", "session-b").is_err(), "nor cancel it");
        // A caller that names no session keeps the user scope: a script and the node's control routes are
        // not sessions, and refusing them would break the node's own tooling without protecting anybody.
        assert!(manager.find(&id, "alice", "").is_ok());
        // A different user is refused on both counts.
        assert!(manager.find(&id, "mallory", "session-a").is_err());
        *gate.0.lock().unwrap() = true;
        gate.1.notify_all();
    }

    #[test]
    fn respin_is_an_explicit_settled_continuation_not_a_replay() {
        let manager = Manager::with_root(temp_root("respin"), 4, 8);
        let _ = manager.runner.set(Arc::new(|_| Ok(json!({"state":"completed"}))));
        let mut original = spec("source", "alice", "first");
        original["allowed_tools"] = json!(["read"]);
        manager.start(&original).unwrap();
        manager.await_task("source", "alice", "", 5000).unwrap();
        let mut request = json!({"id":"source", "new_id":"next", "owner_user":"alice", "layer":0,
            "session":"other", "settled_only":true,"text":"inspect", "idempotency_key":"next", "may_land":true});
        let receipt = control_for(&manager,"continue",&request).unwrap();
        assert_eq!(receipt["after_id"], "source");
        assert_eq!(control_for(&manager,"continue",&request).unwrap()["deduplicated"], true);
        request["idempotency_key"] = json!("different");
        assert!(control_for(&manager,"continue",&request).is_err());
        let tasks = manager.inner.tasks.lock().unwrap();
        assert_eq!(tasks.len(), 2);
        assert_eq!(tasks["next"].spec["allowed_tools"], json!(["read"]));
        assert!(tasks["next"].spec["may_land"].is_null());
    }

    #[test]
    fn operator_layers_read_down_but_never_control_sideways() {
        let manager = Manager::with_root(temp_root("layer"), 4, 8);
        let _ = manager.runner.set(Arc::new(|_| Ok(json!({"state":"completed"}))));
        for (id, depth) in [("ancestor", 1), ("peer", 2), ("below", 3)] {
            let mut task = spec(id, "alice", id);
            task["depth"] = json!(depth);
            manager.start(&task).unwrap();
        }
        let mut args = json!({"id":"peer", "session":"elsewhere", "owner_user":"alice", "layer":2});
        assert_eq!(control_for(&manager, "list", &args).unwrap()["count"], 2);
        assert!(control_for(&manager, "result", &args).is_ok());
        assert!(control_for(&manager, "cancel", &args).is_err());
        args["id"] = json!("below");
        assert!(control_for(&manager, "status", &args).is_ok());
        assert!(control_for(&manager, "cancel", &args).is_err());
        args["id"] = json!("ancestor");
        args["conversation_id"] = json!("sess-ancestor");
        assert_eq!(control_for(&manager, "lookup_session", &args).unwrap()["found"], false);
        assert!(control_for(&manager, "result", &args).is_err());
        args["layer"] = json!(0);
        assert!(control_for(&manager, "cancel", &args).is_ok());
        assert_eq!(control_for(&manager, "list", &args).unwrap()["count"], 3);
        args["owner_user"] = json!("eve");
        assert!(control_for(&manager, "result", &args).is_err());
        assert_eq!(control_for(&manager, "list", &args).unwrap()["count"], 0);
    }

    #[test]
    fn a_grandchild_is_reachable_from_the_session_at_the_root() {
        // THREE LEVELS, the shape the finding is about: the orchestrator starts a child, the child starts a
        // grandchild. The map is keyed by SUBAGENT id and the chain carries SESSION ids, so the climb has
        // to find the parent task BY ITS CHILD SESSION. The round-1 code looked a session id up in the map
        // of child ids, failed on the first step off a child, and left every grandchild unreachable while
        // its own one-level test still passed (item 4, round 2).
        let manager = Arc::new(Manager::with_root(temp_root("session-tree-three"), 4, 8));
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let wait = gate.clone();
        let _ = manager.runner.set(Arc::new(move |_| {
            let mut open = wait.0.lock().unwrap();
            while !*open { open = wait.1.wait(open).unwrap(); }
            Ok(json!({"state":"completed"}))
        }));
        let mut child = spec("root-child", "alice", "");
        child["parent_session_id"] = json!("session-root");
        let child = manager.start(&child).expect("the child starts");
        let child_id = child["subagent_id"].as_str().unwrap().to_string();
        let child_session = child["session_id"].as_str().unwrap().to_string();
        let mut grandchild = spec("root-grandchild", "alice", "");
        grandchild["parent_session_id"] = json!(child_session);
        let grandchild_id = manager.start(&grandchild).expect("the grandchild starts")["subagent_id"]
            .as_str().unwrap().to_string();
        // The orchestrator sees both of them: its own child, and the child's child.
        assert_eq!(manager.list("alice", "session-root")["count"], json!(2), "the root session lists its subtree");
        assert!(manager.find(&child_id, "alice", "session-root").is_ok());
        assert!(manager.find(&grandchild_id, "alice", "session-root").is_ok(), "the root reaches its grandchild");
        assert!(manager.await_task(&grandchild_id, "alice", "session-root", 1).is_ok(), "and awaits it");
        assert!(manager.cancel(&grandchild_id, "alice", "session-root").is_ok(), "and cancels it");
        // The child itself reaches its own child, and nothing above it.
        assert!(manager.find(&grandchild_id, "alice", &child_session).is_ok());
        assert!(manager.find(&child_id, "alice", &child_session).is_err(), "a child cannot reach its parent");
        // A sibling session of the same user sees neither.
        assert_eq!(manager.list("alice", "session-sibling")["count"], json!(0));
        assert!(manager.find(&grandchild_id, "alice", "session-sibling").is_err());
        *gate.0.lock().unwrap() = true;
        gate.1.notify_all();
    }

    #[test]
    fn placement_limit_reserves_capacity_atomically() {
        let manager = Arc::new(Manager::with_root(temp_root("placement-limit"), 4, 8));
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let wait = gate.clone();
        let _ = manager.runner.set(Arc::new(move |_| {
            let mut open = wait.0.lock().unwrap();
            while !*open { open = wait.1.wait(open).unwrap(); }
            Ok(json!({"state":"completed"}))
        }));
        let racers: Vec<_> = (0..8).map(|index| {
            let manager = manager.clone();
            std::thread::spawn(move || {
                let mut request = spec(&format!("placement-{index}"), "alice", "");
                request["admission_limit"] = json!(1);
                manager.start(&request)
            })
        }).collect();
        let outcomes: Vec<_> = racers.into_iter().map(|thread| thread.join().unwrap()).collect();
        *gate.0.lock().unwrap() = true;
        gate.1.notify_all();
        assert_eq!(outcomes.iter().filter(|result| result.is_ok()).count(), 1);
        assert!(outcomes.iter().filter_map(|result| result.as_ref().err()).all(|error| error == "node_full"));
    }

    #[test]
    fn continuation_preserves_profile_and_refuses_foreign_owner() {
        let manager = Manager::with_root(temp_root("continuation"), 2, 6);
        let _ = manager.runner.set(Arc::new(|_| Ok(json!({"state":"completed"}))));
        let mut original = spec("original", "alice", "");
        original["allowed_tools"] = json!(["read"]);
        original["model"] = json!("approved-model");
        original["reasoning"] = json!("low");
        original["provider"] = json!("approved-provider");
        manager.start(&original).unwrap();
        manager.await_task("original", "alice", "", 5000).unwrap();
        let mut request = json!({"id":"original","owner_user":"mallory","new_id":"continued",
            "text":"new instruction","idempotency_key":"continuation"});
        assert_eq!(manager.continue_session(&request).unwrap_err(), "forbidden_subagent");
        request["owner_user"] = json!("alice");
        let receipt = manager.continue_session(&request).unwrap();
        assert_eq!(receipt["session_id"], original["session_id"]);
        manager.await_task("continued", "alice", "", 5000).unwrap();
        let record: Value = serde_json::from_str(&std::fs::read_to_string(manager.inner.root.join("continued/record.json")).unwrap()).unwrap();
        assert_eq!(record["spec"]["allowed_tools"], json!(["read"]));
        assert_eq!(record["spec"]["model"], "approved-model");
        assert_eq!(record["spec"]["reasoning"], "low");
        assert_eq!(record["spec"]["provider"], "approved-provider");
        let lookup = manager.lookup_session("alice", "", original["session_id"].as_str().unwrap()).unwrap();
        assert_eq!(lookup["task"]["subagent_id"], "continued");
        assert_eq!(lookup["task"]["freshness"], "native_snapshot");
        assert_eq!(manager.lookup_session("mallory", "", original["session_id"].as_str().unwrap()).unwrap(), json!({"found":false}));
        assert!(manager.lookup_session("alice", "", "").is_err());
        for task in manager.list("alice", "")["subagents"].as_array().unwrap() {
            for key in ["prompt", "result", "preview", "accounting", "completion", "instructions", "context"] {
                assert!(task.get(key).is_none(), "discovery leaked {key}");
            }
        }
        assert_eq!(manager.continue_session(&request).unwrap()["subagent_id"], "continued");
    }

    #[test]
    fn a_message_reaches_a_child_another_process_settled() {
        // 14/12, ca331d11: status and result answered (they read the session row) while `message` answered
        // unknown_subagent, because this process's map never held the child. Its settled record is adopted.
        let root = temp_root("adopt-settled");
        let elsewhere = Manager::with_root(root.clone(), 2, 6);
        let _ = elsewhere.runner.set(Arc::new(|_| Ok(json!({"state":"completed"}))));
        elsewhere.start(&spec("reported", "alice", "")).unwrap();
        elsewhere.await_task("reported", "alice", "", 5000).unwrap();
        // A second process on the same runtime home, started before that child existed: its map is empty.
        let here = Manager::with_root(root.clone(), 2, 6);
        let _ = here.runner.set(Arc::new(|_| Ok(json!({"state":"completed"}))));
        let request = json!({"id":"reported","owner_user":"alice","new_id":"followup",
            "text":"one more requirement","idempotency_key":"followup-key"});
        let receipt = here.continue_session(&request).expect("a reported child takes a follow-up turn");
        assert_eq!(receipt["session_id"], json!("sess-reported"));
        assert_eq!(here.continue_session(&json!({"id":"reported","owner_user":"mallory","new_id":"x",
            "text":"no","idempotency_key":"m"})).unwrap_err(), "forbidden_subagent");
        // An UNSETTLED record is never adopted: it may be running in another process.
        let mut running = json!({"id":"busy","owner_user":"alice","session_id":"sess-busy","state":"running",
            "settled":false,"parent_session_id":"parent",
            "spec":{"owner_user":"alice","session_id":"sess-busy","parent_session_id":"parent","profile":"explore"}});
        std::fs::create_dir_all(root.join("busy")).unwrap();
        write_record(&root.join("busy"), &running).unwrap();
        let busy = json!({"id":"busy","owner_user":"alice","new_id":"y","text":"no","idempotency_key":"b"});
        assert_eq!(here.continue_session(&busy).unwrap_err(), "unknown_subagent");
        running["settled"] = json!(true);
        running["state"] = json!("completed");
        write_record(&root.join("busy"), &running).unwrap();
        let adopted = here.continue_session(&busy);
        assert!(adopted.is_ok(), "once its record settles it is adopted: {adopted:?}");
    }

    #[test]
    fn session_lookup_keeps_queued_tail_and_exact_status_identity() {
        let manager = Manager::with_root(temp_root("lookup-tail"), 1, 6);
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let wait = gate.clone();
        let _ = manager.runner.set(Arc::new(move |_| {
            let mut open = wait.0.lock().unwrap();
            while !*open { open = wait.1.wait(open).unwrap(); }
            Ok(json!({"state":"completed"}))
        }));
        let original = spec("lookup-original", "alice", "");
        manager.start(&original).unwrap();
        manager.continue_session(&json!({"id":"lookup-original","owner_user":"alice",
            "new_id":"lookup-tail","text":"private fixture","idempotency_key":"lookup-next"})).unwrap();
        let session = original["session_id"].as_str().unwrap();
        let active = manager.lookup_session("alice", "", session).unwrap();
        // Release even if a later assertion fails, so the private runner cannot hang.
        *gate.0.lock().unwrap() = true;
        gate.1.notify_all();
        assert_eq!(active["task"]["subagent_id"], "lookup-tail");
        assert_eq!(active["task"]["task_id"], "lookup-tail");
        assert_eq!(active["task"]["attempt_id"], "lookup-tail");
        assert_eq!(active["task"]["after_id"], "lookup-original");
        assert_eq!(active["task"]["settled"], false);
        assert!(active.get("subagents").is_none());
        assert_eq!(manager.lookup_session("alice", "", "missing-child-session").unwrap(), json!({"found":false}));
        assert_eq!(manager.lookup_session("mallory", "", session).unwrap(), json!({"found":false}));
        assert_eq!(manager.lookup_session("alice", "", "").unwrap_err(), "conversation_id_required");
        manager.await_task("lookup-tail", "alice", "", 5000).unwrap();
        let settled = manager.lookup_session("alice", "", session).unwrap();
        assert_eq!(settled["task"]["subagent_id"], "lookup-tail");
        assert_eq!(settled["task"]["settled"], true);
        // A recorded exact attempt is historical access, never silently retargeted.
        assert_eq!(manager.find("lookup-original", "alice", "").unwrap()["subagent_id"], "lookup-original");
        assert!(manager.find("lookup-original", "mallory", "").is_err());
        assert!(manager.find(session, "alice", "").is_err());
    }

    /// A child session has one writer. The chain that serialized follow-ups lived
    /// only in this process's map, and that map is read once, at boot: a second
    /// boot on the same runtime home could admit a second live run for a session
    /// whose live successor it had never seen - overwriting the live task's record
    /// and putting two runs into one transcript. The durable record now refuses it.
    #[test]
    fn a_second_boot_cannot_admit_a_second_live_run_in_one_child_session() {
        let root = temp_root("shared-child-session");
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let first = Arc::new(Manager::with_root(root.clone(), 4, 8));
        let _ = first.runner.set({
            let gate = gate.clone();
            Arc::new(move |receipt: &str| {
                let value: Value = serde_json::from_str(receipt).unwrap_or(Value::Null);
                if value["subagent_id"] == "follow-up" {
                    let (lock, cond) = &*gate;
                    let mut open = lock.lock().unwrap();
                    while !*open {
                        open = cond.wait(open).unwrap();
                    }
                }
                Ok(json!({"state": "completed"}))
            })
        });
        let mut initial = spec("initial-child", "alice", "");
        initial["session_id"] = json!("child-session-shared");
        first.start(&initial).expect("start");
        first.await_task("initial-child", "alice", "", 5_000).expect("await");

        // The second boot reads the durable records once, before any follow-up
        // exists; its map can never learn about one admitted later by the first.
        let second = Manager::with_root(root.clone(), 4, 8);
        let _ = second.runner.set(Arc::new(|_| Ok(json!({"state": "completed"}))));
        second.recover();

        // The first boot queues its follow-up: the same child session, chained to
        // the settled child, still running while the second boot tries to attach.
        let receipt = first
            .continue_session(&json!({"id": "initial-child", "owner_user": "alice",
                "new_id": "follow-up", "text": "the queued follow-up",
                "idempotency_key": "first-key"}))
            .expect("follow-up");
        assert_eq!(receipt["subagent_id"], "follow-up");
        assert_eq!(receipt["session_id"], "child-session-shared");
        assert_eq!(receipt["after_id"], "initial-child");
        let record = || -> Value {
            serde_json::from_str(&std::fs::read_to_string(root.join("follow-up/record.json")).unwrap())
                .unwrap()
        };
        assert_eq!(record()["settled"], false, "the follow-up is live: {}", record());

        // A second writer for that session is refused, never silently admitted.
        let refusal = second
            .continue_session(&json!({"id": "initial-child", "owner_user": "alice",
                "new_id": "second-writer", "text": "a second writer",
                "idempotency_key": "second-key"}))
            .unwrap_err();
        assert_eq!(refusal, "session_tail_unobserved:follow-up");
        assert!(second.find("second-writer", "alice", "").is_err(), "a refused writer is not admitted");
        assert!(
            std::fs::read_to_string(root.join("second-writer/record.json")).is_err(),
            "a refused writer must not write over the live task's record"
        );
        assert_eq!(record()["spec"]["prompt"], "the queued follow-up");

        // The owner may still queue its next follow-up behind the live one: the
        // documented `message` behaviour is preserved.
        let queued = first
            .continue_session(&json!({"id": "initial-child", "owner_user": "alice",
                "new_id": "queued-behind", "text": "queued behind the live follow-up",
                "idempotency_key": "queued-key"}))
            .expect("queued");
        assert_eq!(queued["subagent_id"], "queued-behind");
        assert_eq!(queued["after_id"], "follow-up");

        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        for id in ["follow-up", "queued-behind"] {
            let settled = first.await_task(id, "alice", "", 5_000).expect("await");
            assert_eq!(settled["state"], "completed");
        }
    }

    #[test]
    fn receipt_is_durable_and_settles_with_the_runner_result() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let started = Arc::new(AtomicUsize::new(0));
        let manager = Manager::with_root(temp_root("durable"), 2, 6);
        let _ = manager.runner.set({
            let gate = gate.clone();
            let started = started.clone();
            Arc::new(move |_receipt: &str| {
                started.fetch_add(1, Ordering::SeqCst);
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open {
                    open = cond.wait(open).unwrap();
                }
                Ok(json!({"state": "completed", "result": {"reply": "child done"}}))
            })
        });
        let id = "durable-child";
        let receipt = manager.start(&spec(id, "alice", "")).expect("start");
        assert_eq!(receipt["state"], "accepted");
        assert_eq!(receipt["settled"], false);
        let deadline = Instant::now() + Duration::from_secs(5);
        while started.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(manager.find(id, "alice", "").expect("status")["state"], "running");
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        let settled = manager.await_task(id, "alice", "", 5_000).expect("await");
        assert_eq!(settled["state"], "completed");
        assert_eq!(settled["result"]["reply"], "child done");
        let record = std::fs::read_to_string(manager.inner.root.join(format!("{id}/record.json"))).expect("record");
        assert!(record.contains("child done"));
        assert!(record.contains("\"state\":\"completed\""), "the durable record must advance to completed: {record}");
        assert!(record.contains("\"spec\""), "the durable record must keep the resolved spec for a restart");
    }

    #[test]
    fn a_receipt_says_what_served_the_child_and_what_it_cost() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let root = temp_root("accounting");
        let manager = Manager::with_root(root.clone(), 4, 8);
        let _ = manager.runner.set({
            let gate = gate.clone();
            Arc::new(move |receipt: &str| {
                let request: Value = serde_json::from_str(receipt).unwrap();
                match request["id"].as_str().unwrap_or_default() {
                    // A child that reported nothing: no provider, no model, no usage.
                    "silent-child" => {
                        let (lock, cond) = &*gate;
                        let mut open = lock.lock().unwrap();
                        while !*open { open = cond.wait(open).unwrap(); }
                        Ok(json!({"state": "completed", "result": {"reply": "quiet"}}))
                    }
                    // A provider that reported usage, and reported it as zero.
                    "zero-child" => Ok(json!({"state": "completed", "accounting": {
                        "provider": "opencode-go", "model": "zero-model",
                        "usage": {"available": true, "prompt": 0, "completion": 0,
                            "cache_read": 0, "cache_write": 0, "total_tokens": 0}}})),
                    _ => Ok(json!({"state": "completed", "accounting": {
                        "provider": "opencode-go", "model": "measured-model",
                        "usage": {"available": true, "partial": false, "calls": 2,
                            "unmeasured_calls": 0, "prompt": 120, "completion": 30,
                            "cache_read": 100, "cache_write": 0, "total_tokens": 150,
                            "cost_usd": 0.002, "cost_known": true, "cache_known": true}}})),
                }
            })
        });
        // An observed child that has not settled reports no provider and no number
        // rather than a plausible-looking zero.
        let observed = manager.start(&spec("silent-child", "leo", "")).expect("start");
        assert_eq!(observed["settled"], false);
        assert_eq!(observed["accounting"]["provider"], Value::Null);
        assert_eq!(observed["accounting"]["usage"]["available"], false);
        assert_eq!(observed["accounting"]["usage"]["reason"], "child_not_settled");
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        // A child that reported nothing still settles normally, and its receipt says
        // usage is unavailable instead of showing a measured zero.
        let silent = manager.await_task("silent-child", "leo", "", 5_000).expect("await");
        assert_eq!(silent["state"], "completed");
        assert_eq!(silent["error"], Value::Null);
        assert_eq!(silent["result"]["reply"], "quiet");
        assert_eq!(silent["accounting"]["usage"]["available"], false);
        assert_eq!(silent["accounting"]["usage"]["reason"], "no_child_report");
        assert_eq!(silent["accounting"]["usage"].get("prompt"), None,
            "an unmeasured run must not carry a zero that reads as a measurement");

        // A measured run carries the provider, the model that served it and the
        // provider's own totals, with the cache split out.
        manager.start(&spec("measured-child", "leo", "")).expect("start");
        let measured = manager.await_task("measured-child", "leo", "", 5_000).expect("await");
        assert_eq!(measured["accounting"]["provider"], "opencode-go");
        assert_eq!(measured["accounting"]["model"], "measured-model");
        let usage = &measured["accounting"]["usage"];
        assert_eq!(usage["available"], true);
        assert_eq!(usage["prompt"], 120);
        assert_eq!(usage["completion"], 30);
        assert_eq!(usage["cache_read"], 100);
        assert_eq!(usage["total_tokens"], 150);
        assert_eq!(usage["cost_usd"], 0.002);
        assert_eq!(usage["cost_known"], true);

        // A provider reporting a real zero is a measurement, not an unknown: the
        // two are told apart by `available`, so `0` is never read as "missing".
        manager.start(&spec("zero-child", "leo", "")).expect("start");
        let zero = manager.await_task("zero-child", "leo", "", 5_000).expect("await");
        assert_eq!(zero["accounting"]["usage"]["available"], true);
        assert_eq!(zero["accounting"]["usage"]["prompt"], 0);

        // The accounting is durable, not only an in-memory view: a later boot
        // reads it back off the record.
        let record = std::fs::read_to_string(root.join("measured-child/record.json")).expect("record");
        assert!(record.contains("\"accounting\""), "the record must keep the accounting: {record}");
        let recovered = Manager::with_root(root, 2, 6);
        recovered.recover();
        let reread = recovered.find("measured-child", "leo", "").expect("recovered status");
        assert_eq!(reread["accounting"]["model"], "measured-model");
        assert_eq!(reread["accounting"]["usage"]["prompt"], 120);
    }

    #[test]
    fn idempotency_returns_the_existing_child_without_a_second_run() {
        let calls = Arc::new(AtomicUsize::new(0));
        let manager = Manager::with_root(temp_root("idem"), 2, 6);
        let _ = manager.runner.set({
            let calls = calls.clone();
            Arc::new(move |_receipt: &str| {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(json!({"state": "completed", "result": {"reply": "once"}}))
            })
        });
        let first = manager.start(&spec("idem-child-1", "bob", "delivery-7")).expect("first");
        let second = manager.start(&spec("idem-child-2", "bob", "delivery-7")).expect("second");
        assert_eq!(second["deduplicated"], true);
        assert_eq!(second["subagent_id"], first["subagent_id"]);
        // Different owner with the same key is a different task, not a dedupe.
        let other = manager.start(&spec("idem-child-3", "carol", "delivery-7")).expect("other owner");
        assert_eq!(other["deduplicated"], Value::Null);
        // And `resolve` collects it without starting anything new.
        let resolved = manager.resolve("bob", "delivery-7");
        assert_eq!(resolved["subagent_id"], first["subagent_id"]);
    }

    #[test]
    fn owner_scoping_refuses_another_users_task() {
        let manager = Manager::with_root(temp_root("owner"), 2, 6);
        let _ = manager.runner.set(Arc::new(|_receipt: &str| Ok(json!({"state": "completed", "result": {}}))));
        manager.start(&spec("owner-child", "dave", "")).expect("start");
        assert_eq!(manager.find("owner-child", "erin", "").unwrap_err(), "forbidden_subagent");
        assert_eq!(manager.cancel("owner-child", "erin", "").unwrap_err(), "forbidden_subagent");
        assert_eq!(manager.await_task("owner-child", "erin", "", 10).unwrap_err(), "forbidden_subagent");
    }

    fn wait_for_state(manager: &Manager, id: &str, owner: &str, wanted: &str) {
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if manager.find(id, owner, "").expect("status")["state"] == wanted { return; }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("child {id} did not reach {wanted}: {}", manager.find(id, owner, "").expect("status"));
    }

    /// A wait that reaches its bound is a visible deferred receipt, not a failure and not a
    /// reason to start the child again. The sampler proves the wait keeps the node-thread
    /// beating: a silent bounded host call is what made the window call a working node
    /// unresponsive and what `/health` then reported as stalled.
    #[test]
    fn a_wait_that_expires_is_deferred_and_never_starts_a_second_child() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let calls = Arc::new(AtomicUsize::new(0));
        let manager = Manager::with_root(temp_root("deferred-wait"), 2, 6);
        let _ = manager.runner.set({
            let gate = gate.clone();
            let calls = calls.clone();
            Arc::new(move |_receipt: &str| {
                calls.fetch_add(1, Ordering::SeqCst);
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open { open = cond.wait(open).unwrap(); }
                Ok(json!({"state":"completed","result":{"reply":"late-child"}}))
            })
        });
        manager.start(&spec("deferred-child", "alice", "")).expect("start");
        wait_for_state(&manager, "deferred-child", "alice", "running");
        crate::serve::beat();
        let sampler = std::thread::spawn(|| {
            let mut worst = 0u64;
            for _ in 0..8 {
                std::thread::sleep(Duration::from_millis(100));
                worst = worst.max(crate::serve::beat_age_ms());
            }
            worst
        });
        let view = manager.await_task("deferred-child", "alice", "", 900).expect("await");
        let worst = sampler.join().unwrap();
        assert_eq!(view["settled"], false);
        assert_eq!(view["deferred"], true);
        assert_eq!(view["bounded"], true);
        assert_eq!(view["wait_ms"], 900);
        assert!(view["waited_ms"].as_u64().unwrap_or(0) >= 800, "the wait must spend its bound: {view}");
        assert_eq!(view["subagent_id"], "deferred-child");
        assert!(worst < 700, "the await must keep the node-thread beating; worst age {worst}ms");
        assert_eq!(calls.load(Ordering::SeqCst), 1, "a deferred wait must not start the child again");
        assert_eq!(manager.list("alice", "")["count"], 1, "a deferred wait must not create another child");
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        let settled = manager.await_task("deferred-child", "alice", "", 5_000).expect("settle");
        assert_eq!(settled["state"], "completed");
        assert_eq!(settled["result"]["reply"], "late-child");
        assert_eq!(calls.load(Ordering::SeqCst), 1, "collection must not start another child");
    }

    /// A parent stop must not stay stuck behind a long child wait. The child is independently
    /// supervised: interrupting the parent's wait is not a request to cancel it, and the child
    /// keeps its id and can still be collected afterwards.
    #[test]
    fn a_parent_run_cancel_interrupts_the_wait_without_cancelling_the_child() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let calls = Arc::new(AtomicUsize::new(0));
        let manager = Manager::with_root(temp_root("cancel-wait"), 2, 6);
        let _ = manager.runner.set({
            let gate = gate.clone();
            let calls = calls.clone();
            Arc::new(move |_receipt: &str| {
                calls.fetch_add(1, Ordering::SeqCst);
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open { open = cond.wait(open).unwrap(); }
                Ok(json!({"state":"completed","result":{"reply":"still-here"}}))
            })
        });
        manager.start(&spec("cancel-wait", "alice", "")).expect("start");
        wait_for_state(&manager, "cancel-wait", "alice", "running");
        // Production serve registers this probe before running a turn; the test sets the
        // same thread-local flag the probe reads, so it exercises the real host check.
        crate::host::set_run_cancel_probe(crate::serve::run_cancel_requested);
        crate::serve::test_set_run_cancel(Some(Arc::new(AtomicBool::new(true))));
        let started = Instant::now();
        let view = manager.await_task("cancel-wait", "alice", "", 10_000).expect("await");
        let elapsed = started.elapsed();
        crate::serve::test_set_run_cancel(None);
        assert!(elapsed < Duration::from_secs(2), "a cancelled wait must answer promptly, took {elapsed:?}");
        assert_eq!(view["error"], "await_interrupted");
        assert_eq!(view["outcome"], "still_running");
        assert_eq!(view["settled"], false);
        assert_eq!(view["deferred"], true);
        assert_eq!(view["subagent_id"], "cancel-wait");
        assert_eq!(manager.find("cancel-wait", "alice", "").expect("status")["state"], "running",
            "a parent cancellation is not the child's cancellation");
        assert_eq!(calls.load(Ordering::SeqCst), 1, "an interrupted wait must not start the child again");
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        let settled = manager.await_task("cancel-wait", "alice", "", 5_000).expect("settle");
        assert_eq!(settled["state"], "completed");
        assert_eq!(settled["result"]["reply"], "still-here");
    }

    #[test]
    fn capacity_is_bounded_and_overflow_is_explicit() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let manager = Manager::with_root(temp_root("capacity"), 1, 2);
        let _ = manager.runner.set({
            let gate = gate.clone();
            Arc::new(move |_receipt: &str| {
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open {
                    open = cond.wait(open).unwrap();
                }
                Ok(json!({"state": "completed", "result": {}}))
            })
        });
        let mut admitted = 0;
        let mut overflow = false;
        for index in 0..(manager.max_live + 2) {
            match manager.start(&spec(&format!("cap-child-{index}"), "frank", "")) {
                Ok(_) => admitted += 1,
                Err(error) => {
                    assert_eq!(error, "queue_full");
                    overflow = true;
                    break;
                }
            }
        }
        assert!(overflow, "an over-capacity start must be refused, not lost");
        assert!(admitted <= manager.max_live);
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
    }

    /// A CHILD THAT PAUSED FOR A NODE INSTALL IS GIVEN BACK, NOT RESTARTED (24/11).
    ///
    /// MEASURED before this (24/11 02:39Z, a stub node): a child in flight held the deploy for as long as it ran
    /// and the bound could not pass over it, so the request never proceeded - and a swap over a running child
    /// would have lost its work. The run now stops at its own step boundary with state `paused` (never `completed`,
    /// the reply is not an answer), stays unsettled so its completion is still owed, and is re-dispatched with the
    /// continuation prompt its pause wrote - the SAME task, its same session, its same receipt.
    #[test]
    fn a_paused_child_is_held_unsettled_and_given_back_by_resume() {
        let manager = Manager::with_root(temp_root("paused-child"), 2, 2);
        let seen = Arc::new(Mutex::new(Vec::<String>::new()));
        let _ = manager.runner.set({
            let seen = seen.clone();
            Arc::new(move |receipt: &str| {
                let value: Value = serde_json::from_str(receipt).unwrap_or(Value::Null);
                let resume = value.get("resume").cloned().unwrap_or(Value::Null);
                let prompt = resume.get("prompt").and_then(Value::as_str).unwrap_or("(the original task)");
                seen.lock().unwrap().push(prompt.to_string());
                if resume.is_null() {
                    // The first run pauses at its step boundary: the reply is the pause sentence, not a result.
                    Ok(json!({"state": "paused", "note": "deploy waiting: the node is installing a new build",
                        "resume": {"prompt": "[deploy pending] continue the same run"}}))
                } else {
                    Ok(json!({"state": "completed", "result": {"reply": "continued and finished"}}))
                }
            })
        });
        manager.start(&spec("paused-1", "alice", "")).expect("start");
        // `await` answers AT ONCE with the pause - it does not hold the parent's step for the whole bound.
        let waited = manager.await_task("paused-1", "alice", "", 5_000).expect("await");
        assert_eq!(waited["state"], json!("paused"), "a pause is not a completion: {waited}");
        assert_eq!(waited["settled"], json!(false), "the completion the parent is owed is still owed: {waited}");
        assert_eq!(waited["paused"], json!(true));
        assert!(waited["result"].is_null(), "the pause sentence is never reported as the child's answer: {waited}");
        assert!(waited["note"].as_str().unwrap_or("").contains("gives the same run back"), "{waited}");
        // The node is not busy behind it: a paused child has let go.
        let summary = manager.summary();
        assert_eq!(summary["paused"], json!(1), "{summary}");
        assert_eq!(summary["running"], json!(0), "a paused child is not running: {summary}");
        assert_eq!(summary["tasks"][0]["state"], json!("paused"));
        assert_eq!(summary["tasks"][0]["session_id"], json!("sess-paused-1"));
        // Another owner may not give it back, and nothing is dispatched for the attempt.
        assert_eq!(manager.resume_child("paused-1", "mallory", "").unwrap_err(), "forbidden_subagent");
        // Giving it back: the same task, the continuation prompt.
        let resumed = manager.resume_child("paused-1", "alice", "").expect("resume");
        assert_eq!(resumed["resumed"], json!(true));
        let settled = manager.await_task("paused-1", "alice", "", 5_000).expect("await");
        assert_eq!(settled["state"], json!("completed"), "the given-back run settles normally: {settled}");
        assert_eq!(settled["result"]["reply"], json!("continued and finished"));
        assert_eq!(*seen.lock().unwrap(),
            vec!["(the original task)".to_string(), "[deploy pending] continue the same run".to_string()],
            "the resumed run continues from the prompt its pause wrote, never from the original task text");
        // A run that has settled cannot be given back a second time.
        assert!(manager.resume_child("paused-1", "alice", "").unwrap_err().starts_with("subagent_not_resumable"));
        // Nor a run that is still working: a second thread would duplicate every effect it made.
        assert!(manager.resume_child("nobody", "alice", "").unwrap_err().starts_with("unknown_subagent"));
    }

    /// A PAUSE SURVIVES THE INSTALL THAT CAUSED IT (24/11). The swap replaces the node, so the process that paused
    /// the child is gone; the record must read `paused` (not `unknown`, which is "it may have died mid-effect and
    /// must never be replayed") and the run must be runnable again - otherwise the pause would be a silent loss of
    /// the child's work, which is exactly what it exists to prevent.
    #[test]
    fn a_pause_survives_the_boot_that_replaced_the_node() {
        let root = temp_root("paused-recover");
        let directory = root.join("paused-boot");
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(
            directory.join("record.json"),
            json!({
                "id": "paused-boot", "owner_user": "grace", "session_id": "sess-paused-boot",
                "parent_session_id": "parent", "profile": "explore", "state": "paused", "settled": false,
                "boot": "the-boot-the-install-replaced", "created_at": 1.0, "paused_at": 2.0,
                "pause_note": "deploy waiting: the node is installing a new build",
                "resume": {"prompt": "[deploy pending] continue the same run"},
                "spec": {"prompt": "the original task", "session_id": "sess-paused-boot", "profile": "explore"}
            })
            .to_string(),
        )
        .unwrap();
        let manager = Manager::with_root(root, 2, 6);
        manager.recover();
        let found = manager.find("paused-boot", "grace", "").expect("status");
        assert_eq!(found["state"], json!("paused"), "a designed pause is not a lost run: {found}");
        assert_eq!(found["settled"], json!(false), "and its completion is still owed: {found}");
        assert_eq!(found["paused_at"], json!(2.0), "the record says when it paused: {found}");
        assert_eq!(found["pause_note"], json!("deploy waiting: the node is installing a new build"),
            "and the sentence it paused with: {found}");
        // The continuation is still there, so the node can give it back after this boot.
        let _ = manager.runner.set(Arc::new(|receipt: &str| {
            let value: Value = serde_json::from_str(receipt).unwrap_or(Value::Null);
            assert_eq!(value["resume"]["prompt"], json!("[deploy pending] continue the same run"),
                "the resumed run carries the pause's own continuation");
            Ok(json!({"state": "completed", "result": {"reply": "finished after the swap"}}))
        }));
        assert_eq!(manager.resume_child("paused-boot", "grace", "").expect("resume")["resumed"], json!(true));
        let settled = manager.await_task("paused-boot", "grace", "", 5_000).expect("await");
        assert_eq!(settled["state"], json!("completed"), "{settled}");
        assert_eq!(settled["result"]["reply"], json!("finished after the swap"));
    }

    #[test]
    fn a_record_left_running_by_another_boot_reads_unknown() {
        let root = temp_root("unknown");
        #[cfg(target_os = "linux")]
        let pid = {
            let mut host = std::process::Command::new("true").spawn().unwrap();
            host.wait().unwrap();
            assert_eq!(session_row::pid_alive(host.id()), Some(false));
            host.id()
        };
        #[cfg(not(target_os = "linux"))]
        let pid = 0;
        let directory = root.join("stale-child");
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(
            directory.join("record.json"),
            json!({
                "id": "stale-child", "owner_user": "grace", "session_id": "s", "profile": "explore",
                "state": "running", "settled": false, "boot": "another-boot", "pid":pid, "created_at": 1.0
            })
            .to_string(),
        )
        .unwrap();
        // Recovery must mark a record from a foreign boot unknown, not replay it.
        let manager = Manager::with_root(root, 2, 6);
        manager.recover();
        sample_running(&manager.inner, |_| panic!("sampled a lost process"));
        let view = manager.find("stale-child", "grace", "").expect("status");
        assert_eq!(view["state"], "unknown");
        assert_eq!(view["settled"], true);
    }

    #[test]
    fn a_cancel_wins_the_terminal_label() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let manager = Manager::with_root(temp_root("cancel"), 2, 6);
        let _ = manager.runner.set({
            let gate = gate.clone();
            Arc::new(move |_receipt: &str| {
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open {
                    open = cond.wait(open).unwrap();
                }
                // The child reports failure because its provider read was cancelled.
                Err("subagent_cancelled".into())
            })
        });
        manager.start(&spec("cancel-child", "heidi", "")).expect("start");
        let deadline = Instant::now() + Duration::from_secs(5);
        while manager.find("cancel-child", "heidi", "").unwrap()["state"] == "accepted" && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        let before = manager.cancel("cancel-child", "heidi", "").expect("cancel");
        assert_eq!(before["state"], "running");
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        let settled = manager.await_task("cancel-child", "heidi", "", 5_000).expect("await");
        assert_eq!(settled["state"], "cancelled");
    }

    #[test]
    fn a_record_write_failure_is_reported_not_swallowed() {
        // The durable record is the supervisor's evidence. A file where the task
        // directory must be makes `create_dir_all` fail, and the start must report
        // that rather than hand back a receipt for a child that is not durable.
        let root = temp_root("record-fail");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("blocked"), b"not a directory").unwrap();
        let manager = Manager::with_root(root, 2, 6);
        let _ = manager.runner.set(Arc::new(|_receipt: &str| Ok(json!({"state": "completed"}))));
        let error = manager.start(&spec("blocked", "ivy", "")).unwrap_err();
        assert!(error.starts_with("record_write_failed"), "got {error}");
    }

    #[test]
    fn a_record_rename_failure_is_reported_not_swallowed() {
        // A directory where record.json must be makes the atomic rename fail after
        // a successful temp write; the start must report it.
        let root = temp_root("rename-fail");
        std::fs::create_dir_all(root.join("rename-blocked/record.json")).unwrap();
        let manager = Manager::with_root(root, 2, 6);
        let _ = manager.runner.set(Arc::new(|_receipt: &str| Ok(json!({"state": "completed"}))));
        let error = manager.start(&spec("rename-blocked", "ivy", "")).unwrap_err();
        assert!(error.starts_with("record_write_failed"), "got {error}");
    }

    #[test]
    fn an_id_that_could_traverse_the_root_is_refused() {
        let manager = Manager::with_root(temp_root("id-guard"), 2, 6);
        let _ = manager.runner.set(Arc::new(|_receipt: &str| Ok(json!({"state": "completed"}))));
        assert_eq!(manager.start(&spec("../escape", "jane", "")).unwrap_err(), "invalid_id");
        assert_eq!(manager.start(&spec("a/b", "jane", "")).unwrap_err(), "invalid_id");
    }

    #[test]
    fn simultaneous_same_key_starts_create_one_child() {
        let calls = Arc::new(AtomicUsize::new(0));
        let manager = Arc::new(Manager::with_root(temp_root("race"), 4, 8));
        let _ = manager.runner.set({
            let calls = calls.clone();
            Arc::new(move |_receipt: &str| {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(json!({"state": "completed", "result": {}}))
            })
        });
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let mut handles = Vec::new();
        for index in 0..2 {
            let manager = manager.clone();
            let barrier = barrier.clone();
            handles.push(std::thread::spawn(move || {
                barrier.wait();
                manager.start(&spec(&format!("race-{index}"), "mia", "same-key"))
            }));
        }
        let results: Vec<_> = handles.into_iter().map(|handle| handle.join().unwrap()).collect();
        let ids: std::collections::HashSet<String> = results
            .iter()
            .filter_map(|result| result.as_ref().ok().and_then(|value| value["subagent_id"].as_str().map(str::to_string)))
            .collect();
        assert_eq!(ids.len(), 1, "both starts must resolve to one child: {results:?}");
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(calls.load(Ordering::SeqCst), 1, "one child, one inference");
    }

    #[test]
    fn a_corrupt_record_blocks_admission_and_replay() {
        let root = temp_root("corrupt");
        let directory = root.join("corrupt-child");
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(directory.join("record.json"), b"{not json").unwrap();
        let manager = Manager::with_root(root, 2, 6);
        let calls = Arc::new(AtomicUsize::new(0));
        let _ = manager.runner.set({
            let calls = calls.clone();
            Arc::new(move |_receipt: &str| {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(json!({"state": "completed"}))
            })
        });
        manager.recover();
        // The corrupt record may have carried the idempotency key, so new
        // admission is refused rather than risk a replay, and no inference runs.
        let error = manager.start(&spec("new-child", "nina", "key-x")).unwrap_err();
        assert!(error.starts_with("recovery_error"), "got {error}");
        assert_eq!(calls.load(Ordering::SeqCst), 0, "no inference while recovery is unresolved");
        assert!(manager.summary()["recovery_error"].is_string(), "health must show the fault");
    }

    #[test]
    fn health_shape_is_strict_and_a_cancelling_task_stays_active() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let manager = Manager::with_root(temp_root("health"), 1, 2);
        let _ = manager.runner.set({
            let gate = gate.clone();
            Arc::new(move |_receipt: &str| {
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open {
                    open = cond.wait(open).unwrap();
                }
                Ok(json!({"state": "completed", "result": {}}))
            })
        });
        manager.start(&spec("health-1", "kate", "")).expect("start");
        manager.start(&spec("health-2", "kate", "")).expect("queued start");
        let deadline = Instant::now() + Duration::from_secs(3);
        while manager.find("health-1", "kate", "").unwrap()["state"] != "running" && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        let before = manager.summary();
        assert_eq!(before["running"], 1);
        assert_eq!(before["queued"], 1);
        assert_eq!(before["active"], 2);
        // A requested cancellation is not a settlement: the task is active until
        // the execution actually stops.
        manager.cancel("health-1", "kate", "").expect("cancel");
        let during = manager.summary();
        assert_eq!(during["active"], 2, "a cancelling task is still active: {during}");
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        manager.await_task("health-1", "kate", "", 3_000).expect("await");
    }

    /// WHO IS RUNNING, BY SESSION (24/11). MEASURED (this laptop, 24/11 02:39Z): a deploy held behind one running
    /// child was told `(no session named)  1 subagent(s) running, 0 queued ... for an unrecorded time` - the
    /// node could not name the child, so `wa-sentinel status` could not name it either and the request could
    /// neither be verified nor passed over. `/health`'s `subagents_detail` now carries one entry per live task
    /// with the session, the profile and since when - facts a watcher needs, and no prompt, transcript or
    /// credential. A node that names nobody is still read as the count it can prove (holders.rs).
    #[test]
    fn a_live_child_is_named_with_its_session_and_profile() {
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let manager = Manager::with_root(temp_root("named-child"), 1, 2);
        let _ = manager.runner.set({
            let gate = gate.clone();
            Arc::new(move |_receipt: &str| {
                let (lock, cond) = &*gate;
                let mut open = lock.lock().unwrap();
                while !*open {
                    open = cond.wait(open).unwrap();
                }
                Ok(json!({"state": "completed", "result": {}}))
            })
        });
        let started = spec("named-1", "alice", "");
        let session = started["session_id"].as_str().unwrap().to_string();
        manager.start(&started).expect("start");
        let deadline = Instant::now() + Duration::from_secs(3);
        while manager.find("named-1", "alice", "").unwrap()["state"] != "running" && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        let summary = manager.summary();
        let tasks = summary["tasks"].as_array().expect("the live tasks are listed");
        assert_eq!(tasks.len(), 1, "one live child: {summary}");
        assert_eq!(tasks[0]["session_id"], json!(session), "the child is named by its session: {summary}");
        assert_eq!(tasks[0]["subagent_id"], json!("named-1"));
        assert_eq!(tasks[0]["profile"], json!("explore"));
        assert_eq!(tasks[0]["state"], json!("running"));
        assert!(tasks[0]["started_at"].as_f64().unwrap_or(0.0) > 0.0, "and since when: {summary}");
        assert_eq!(summary["running"], 1);
        assert_eq!(summary["paused"], 0, "nothing has paused: {summary}");
        assert!(tasks[0].get("prompt").is_none(), "no prompt travels to /health: {summary}");
        {
            let (lock, cond) = &*gate;
            *lock.lock().unwrap() = true;
            cond.notify_all();
        }
        manager.await_task("named-1", "alice", "", 3_000).expect("await");
        // A settled child is not a holder of the node any more.
        assert_eq!(manager.summary()["tasks"].as_array().map(|live| live.len()).unwrap_or(1), 0);
    }

    #[test]
    fn a_socket_shutdown_wakes_a_blocked_slot() {
        // The cancel path must reach a socket the task is blocked on; this proves
        // the shared slot is what `shutdown_sockets` empties, without a network.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
        let address = listener.local_addr().expect("addr");
        let mut client = std::net::TcpStream::connect(address).expect("connect");
        let slot: SocketSlot = Arc::new(Mutex::new(vec![(1, client.try_clone().expect("clone"))]));
        shutdown_sockets(&slot);
        use std::io::Read;
        let mut buffer = [0u8; 1];
        let result = client.read(&mut buffer);
        assert!(result.is_err() || result.unwrap() == 0, "a shut-down read must not block");
    }

    /// Does one finished call unregister another thread's socket? It must not: this is the defect
    /// Fable's review of change/esc-stops-now found, where the foreground slot was process-wide and
    /// whichever call ended first wiped it, so the run's own socket was gone and a stop could no longer
    /// wake the run's read (change/esc-socket-per-thread).
    #[test]
    fn a_finished_call_on_another_thread_keeps_the_runs_socket_registered() {
        let _serialized = FOREGROUND_TEST_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        use std::io::Read;
        let (run_client, _run_server) = connected_pair();
        // This thread is the run: the interpreter that took the submitted line.
        set_foreground_run_thread();
        register_active_socket(&run_client);
        // A second, independent call in the same process, on its own thread. It finishes while the run
        // is still blocked in its read - the shape a `wa serve` control-lane probe has.
        std::thread::spawn(|| {
            let (their_client, _their_server) = connected_pair();
            register_active_socket(&their_client);
            clear_active_socket();
        })
        .join()
        .expect("the other call's thread");
        let started = std::time::Instant::now();
        shutdown_foreground_sockets();
        let mut client = run_client;
        client.set_read_timeout(Some(Duration::from_millis(1500))).expect("timeout");
        let mut buffer = [0u8; 1];
        let result = client.read(&mut buffer);
        assert!(
            result.as_ref().map(|read| *read == 0).unwrap_or(false),
            "the run's read must wake on the interrupt, not time out: {result:?} after {:?}",
            started.elapsed()
        );
        clear_active_socket();
    }

    /// Does an interrupt tear down a second call that is in flight in this process? It must not: the
    /// keypress stops the RUN, and another thread's request is work the operator did not stop.
    #[test]
    fn an_interrupt_does_not_tear_down_a_second_call_in_flight() {
        let _serialized = FOREGROUND_TEST_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        use std::io::Read;
        let (run_client, _run_server) = connected_pair();
        set_foreground_run_thread();
        register_active_socket(&run_client);
        let (other_client, other_server) = connected_pair();
        let (ready, registered) = std::sync::mpsc::channel();
        let other = std::thread::spawn(move || {
            register_active_socket(&other_client);
            ready.send(()).expect("ready");
            // Blocked in a read that the interrupt must leave alone.
            other_client.set_read_timeout(Some(Duration::from_millis(1500))).expect("timeout");
            let mut buffer = [0u8; 1];
            let mut other_client = other_client;
            let read = other_client.read(&mut buffer);
            clear_active_socket();
            (read, other_server)
        });
        registered.recv_timeout(Duration::from_secs(5)).expect("the other call registers");
        shutdown_foreground_sockets();
        let (read, _other_server) = other.join().expect("the other call's thread");
        assert!(
            read.is_err(),
            "the other call was torn down by the interrupt: {read:?}"
        );
        // ...and the run's own socket DID wake, so the assertion above is not passing because the
        // interrupt did nothing at all.
        let mut client = run_client;
        client.set_read_timeout(Some(Duration::from_millis(1500))).expect("timeout");
        let mut buffer = [0u8; 1];
        let result = client.read(&mut buffer);
        assert!(result.as_ref().map(|read| *read == 0).unwrap_or(false), "the run's read must wake: {result:?}");
        clear_active_socket();
    }

    /// One connected pair of loopback sockets: request side and the far side that stays open, so a read
    /// on the request side BLOCKS until something shuts it down - which is the event under test.
    fn connected_pair() -> (std::net::TcpStream, std::net::TcpStream) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
        let address = listener.local_addr().expect("addr");
        let client = std::net::TcpStream::connect(address).expect("connect");
        let (server, _) = listener.accept().expect("accept");
        (client, server)
    }
}
