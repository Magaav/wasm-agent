//! Tiny local web UI plus the node's inbound surface.
//!
//! Two threads, with one job each. The accept thread answers everything that needs
//! no interpreter - `/health`, `/version`, and the UI files - and forwards the rest
//! to the agent thread, which owns the Lua state and runs requests one at a time
//! (the interpreter is not thread-safe, so that serialisation is required, not a
//! choice).
//!
//! The split exists because a single thread made the node deaf to its own UI while
//! a run was running: `POST /chat` holds its connection for a whole run, so the
//! window's fetches queued behind a model call, Chromium gave up, and the user saw
//! "TypeError: Failed to fetch" from a node that was local and alive. Reloading
//! could not help either - the reload needed the same busy thread.
//!
//! Two things feed the agent thread: sockets, and - when attached to a relay -
//! requests the relay hands us (`relay_client`). Both end up in `dispatch`, so a
//! node behaves identically whether it is reached directly or through the relay.
use wa_host_support::lua::Lua;
use crate::core_bridge::{Core, CoreBridge, CoreMode};
use std::cell::RefCell;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

mod scheduler;
mod journal;

/// Milliseconds since the process started, written by anything that is making
/// progress: every event the node-thread emits, and every run or tool boundary the Lua loop
/// reports through host.beat.
///
/// This is the only way to tell a slow run from a wedged node. A wedged node answers
/// /health perfectly (that reply needs no interpreter) and holds its listening socket,
/// so from outside it looks idle rather than stuck. If this stops moving, the
/// interpreter is not running anything, and that is a fact worth reporting.
static BEAT_MS: AtomicU64 = AtomicU64::new(0);
// Boot snapshot, never a side effect of polling /health. The supervisor must
// keep the recovery channel open even on a node with no durable protection.
static VAULT_BOOT: OnceLock<wa_vault::ensure::Report> = OnceLock::new();

fn start_vault_check() {
    use wa_vault::ensure::Report;
    let dir = crate::vault_cli::vault_dir();
    // Candidate proofs and fast rows run with temporary homes, but share the
    // caller's uid, kernel keyring and sometimes even its vault override.
    if std::env::var("WASM_AGENT_MANAGED").as_deref() == Ok("0") || std::env::var_os("WA_TEST_VAULT_ROOT").is_some() {
        let _ = VAULT_BOOT.set(Report::pending("skipped", "run wa vault ensure as the node owner"));
        return;
    }
    if !dir.is_absolute() {
        let _ = VAULT_BOOT.set(Report::pending("vault_invalid", "check the node home"));
        return;
    }
    let options = wa_keystore::Options::from_env(dir);
    let started = std::thread::Builder::new().name("vault-ensure".into()).spawn(move || {
        let report = wa_vault::ensure::ensure(&options, true);
        eprintln!("[serve] vault: {} action={} next={}", report.state, report.action, report.next);
        let _ = VAULT_BOOT.set(report);
    });
    if started.is_err() {
        let _ = VAULT_BOOT.set(Report::pending("check_failed", "run wa vault ensure"));
    }
}

static STARTED: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
/// Rate-limits the "the node-thread is stalled" line so a wedged node cannot fill a log.
static STALL_LOGGED_MS: AtomicU64 = AtomicU64::new(0);

/// What the node-thread is doing right now, as (label, started_ms). A stall is only
/// diagnosable if it says *what* it is stuck on: a local run, a relayed peer request, or
/// housekeeping are three different bugs with one symptom.
static IN_FLIGHT: Mutex<Option<(String, u64)>> = Mutex::new(None);
/// Requests waiting for the node-thread. Housekeeping waits until this is zero.
static QUEUED: AtomicUsize = AtomicUsize::new(0);
/// One idle-only compaction at a time. A run admission and `/compact` take this gate before
/// deciding, so a run cannot slip between "the node is idle" and the compaction call.
static COMPACT_GATE: Mutex<()> = Mutex::new(());
static COMPACT_ACTIVE: AtomicBool = AtomicBool::new(false);
// A non-run request reserves its destination before enqueue. Busy labels alone
// leave a gap between selection and dequeue, admitting a burst behind one read.
static READ_RESERVED: OnceLock<Vec<AtomicBool>> = OnceLock::new();
// A small burst is not sustained overload. Wait for actual destination release,
// off the listener and under a bounded FIFO/deadline, without adding interpreters.
static READ_READY: (Mutex<()>, Condvar) = (Mutex::new(()), Condvar::new());
static READ_WAITING: AtomicUsize = AtomicUsize::new(0);
fn notify_read_ready() {
    if let Ok(_guard) = READ_READY.0.lock() { READ_READY.1.notify_one(); }
}
fn read_admission_ms() -> u64 {
    env_usize("WASM_AGENT_READ_ADMISSION_MS", 250).clamp(1, 1000) as u64
}
fn read_queue_depth() -> usize {
    env_usize("WASM_AGENT_READ_QUEUE_DEPTH", 16).clamp(1, 256)
}
fn read_reservations() -> &'static Vec<AtomicBool> {
    READ_RESERVED.get_or_init(|| (0..=max_node_threads()).map(|_| AtomicBool::new(false)).collect())
}
fn release_read_destination(index: usize) {
    if let Some(slot) = read_reservations().get(index) { slot.store(false, Ordering::Release); }
    notify_read_ready();
}
/// When the last request was taken off the queue, so the tick can wait for a quiet moment.
static LAST_SERVED_MS: AtomicU64 = AtomicU64::new(0);

/// When a UI page last asked this node for anything.
///
/// The page polls `/version` once a second for as long as it is alive - it is the one loop that always runs,
/// because it is also the reload path. So the age of this timestamp answers a question nothing else could:
/// **is the window still rendering?**
///
/// That question is the difference between "the window is fine" and the failure that cost an afternoon: a
/// shell whose event loop had panicked kept answering IPC (`delivered=true`) while its page was gone, so
/// every command was accepted and nothing happened. `/health` looked healthy throughout, because a node
/// cannot see a window's event loop - but it can see that nobody is asking it for the version any more.
/// A reader that has a connected window *and* a stale page age has a zombie, not a window.
static UI_SEEN_MS: AtomicU64 = AtomicU64::new(0);

/// The last thing the UI page said about its own failure, and when.
///
/// A page that cannot run cannot tell anyone it cannot run - which is how a window sat looking alive with a
/// dead page behind it while every command was accepted and ignored. So the page reports its own errors here
/// (the inline reporter in index.html runs before anything else), and this is what makes that visible: a node
/// that can say "the UI reported this at 12:04" is a node whose window can be diagnosed without a log dive.
static UI_ERROR: Mutex<Option<(String, u64)>> = Mutex::new(None);

/// The node's OWN wake state, as its last placement tick reported it (`wa_orchestrator_tick` ->
/// `selfloop.wake_facts`, `lua/core/selfloop.lua`), with the monotonic millisecond it arrived.
///
/// MEASURED 24/11: this laptop's node delivered ZERO self-wakes for 2.5 hours (15:15Z -> 17:55Z). The tick
/// raised "no such column: run_id" before its claim loop; /health answered normally the whole time and the
/// loopback self-wake canary passed throughout, because that canary runs a CHILD node with a fresh ledger.
/// Nothing said the live node's loop was dead, and the only symptom was the absence of deliveries.
///
/// Published HERE rather than computed in /health, for the reason /health exists: the accept thread answers it
/// with no interpreter at all, and a wedged or dead interpreter is exactly when a watcher asks. The facts are
/// additive; `known: false` is a named answer and never a healthy one - a reader that treats a missing field
/// as "fine" is the blindness this field ends.
static WAKES: Mutex<Option<(serde_json::Value, u64)>> = Mutex::new(None);

/// Replay window for an active run after its browser connection goes away. Events through the latest
/// transcript checkpoint are already recoverable from the session ledger, so only the unsaved tail is
/// retained here. This is process memory and is discarded as soon as the run settles.
const RUN_EVENT_REPLAY_BYTES: usize = 4 * 1024 * 1024;
static RUN_EVENTS: OnceLock<Mutex<std::collections::HashMap<u64, RunEventLog>>> = OnceLock::new();

#[derive(Default)]
struct RunEventLog {
    next_seq: u64,
    checkpoint_seq: u64,
    checkpoint_message_seq: u64,
    events: Vec<(u64, serde_json::Value)>,
    bytes: usize,
    overflow: bool,
}

fn run_events() -> &'static Mutex<std::collections::HashMap<u64, RunEventLog>> {
    RUN_EVENTS.get_or_init(|| Mutex::new(std::collections::HashMap::new()))
}

fn begin_run_events(run_id: u64) {
    if let Ok(mut logs) = run_events().lock() {
        logs.insert(run_id, RunEventLog::default());
    }
}

fn finish_run_events(run_id: u64) {
    if let Ok(mut logs) = run_events().lock() {
        logs.remove(&run_id);
    }
}

fn record_run_event(run_id: u64, payload: &str) {
    if let Some(scheduler) = scheduler::global() {
        if scheduler.record_event(run_id,payload).is_err() { return; }
    }
    let Ok(event) = serde_json::from_str::<serde_json::Value>(payload) else { return };
    let Ok(mut logs) = run_events().lock() else { return };
    let Some(log) = logs.get_mut(&run_id) else { return };
    log.next_seq = log.next_seq.saturating_add(1);
    let seq = log.next_seq;
    if event.get("type").and_then(|value| value.as_str()) == Some("checkpoint") {
        log.checkpoint_seq = seq;
        log.checkpoint_message_seq = event.get("seq").and_then(|value| value.as_u64()).unwrap_or(0);
        log.events.clear();
        log.bytes = 0;
        log.overflow = false;
        return;
    }
    if log.overflow { return; }
    let bytes = payload.len();
    if log.bytes.saturating_add(bytes) > RUN_EVENT_REPLAY_BYTES {
        log.events.clear();
        log.bytes = 0;
        log.overflow = true;
        return;
    }
    log.bytes += bytes;
    log.events.push((seq, event));
}

/// The runs this node has ADMITTED and NOT STARTED - who is in the queue, not only how many.
///
/// MEASURED (23/11, ~/.wasm-agent/sentinel/sentinel.log): a deploy for e9a42d20 was held out of the node with
/// "the holder `10 turn(s) admitted and not started` names no session, so this request has no proof it paused"
/// - a COUNT, because `/health` published a count. A hold line that names no session is a hold line nothing can
/// act on: `wa-sentinel` cannot ask whether that holder paused (lua/core/deploy_pause.lua records a pause per
/// SESSION), so its bound could never be satisfied and the deploy waited past it.
///
/// One entry per admitted run, written BEFORE the run is handed to a node-thread and removed when that
/// node-thread starts it, so a reader gets the conversation and how long it has waited. Observation only:
/// nothing here admits, refuses, orders or times out a run - the scheduler and the node-threads own that.
static PENDING: OnceLock<Mutex<Vec<PendingRun>>> = OnceLock::new();
/// How many queued runs `/health` names. A node with more than this waiting has a different problem, and an
/// unbounded array in the one endpoint that must never be the thing that lies is not where to show it.
const PENDING_PUBLISHED: usize = 32;

#[derive(Clone)]
struct PendingRun {
    run_id: u64,
    /// The conversation this run will write, as admission resolved it. Empty only when admission had none.
    session: String,
    node_thread: usize,
    since_ms: u64,
    /// `run` (a served or relayed turn) or `completion` (a child answer, which is a turn too).
    kind: &'static str,
}

fn pending_registry() -> &'static Mutex<Vec<PendingRun>> {
    PENDING.get_or_init(|| Mutex::new(Vec::new()))
}

/// Record that `run_id` was admitted and handed to node-thread `node_thread`. Called BEFORE the hand-off: the
/// node-thread can pick the run up before this function returns, and an entry written afterwards would never
/// be removed - which is the stale-queue defect in the other direction.
fn pending_admitted(run_id: u64, session: &str, node_thread: usize, kind: &'static str) {
    if run_id == 0 { return; }
    let Ok(mut list) = pending_registry().lock() else { return };
    if list.iter().any(|entry| entry.run_id == run_id) { return; }
    list.push(PendingRun { run_id, session: session.to_string(), node_thread, since_ms: now_ms(), kind });
}

/// The run started, or its admission was given back: it is not waiting any more.
fn pending_started(run_id: u64) {
    if run_id == 0 { return; }
    if let Ok(mut list) = pending_registry().lock() { list.retain(|entry| entry.run_id != run_id); }
}

/// host.run_state(run_id) (r8a): `queued`, `running` or `unknown`, from the same facts /health publishes - the
/// pending list (admitted, not yet picked up) and the scheduler's live run records.
pub fn run_state(run_id: u64) -> &'static str {
    if pending_snapshot().iter().any(|entry| entry.run_id == run_id) {
        return "queued";
    }
    scheduler::run_state(run_id)
}

/// How long a RUN may wait for a node-thread before the node refuses it by name (27/11). ZERO means unbounded,
/// the same operator choice `WA_DEPLOY_HOLD_BOUND=0` makes on the sentinel side. MEASURED: a turn admitted behind
/// a busy node sat in this queue with nothing bounding it - its caller held an open socket with no bytes, and the
/// only bound in the system was the deploy's own, which failed the DEPLOY instead of answering the turn.
/// Completions keep their own, longer-standing bound (`completion_wait_bound_seconds`).
fn queue_wait_bound_ms() -> u64 {
    env_usize("WA_QUEUE_WAIT_BOUND", 120) as u64 * 1000
}

/// One rule, used by the refusal and by `/health`, so the two can never disagree - and so the boundary (equal
/// counts as expired) has one test.
fn queue_entry_expired(waited_ms: u64, bound_ms: u64) -> bool {
    bound_ms > 0 && waited_ms >= bound_ms
}

/// How long `run_id` has been admitted and not started, while it still is. `None` means a node-thread took it.
fn pending_waited_ms(run_id: u64) -> Option<u64> {
    if run_id == 0 { return None; }
    let list = pending_registry().lock().ok()?;
    list.iter().find(|entry| entry.run_id == run_id).map(|entry| now_ms().saturating_sub(entry.since_ms))
}

fn pending_snapshot() -> Vec<PendingRun> {
    pending_registry().lock().map(|list| list.clone()).unwrap_or_default()
}

/// The queue, itemised for `/health`: one entry per run admitted and not started, with the conversation it
/// will write and how long it has waited. `count` is `queue` again (the number every existing reader trusts);
/// `named` says how many of them a reader can check a pause for - the rest are work the node reports without a
/// session, which `wa-sentinel` must never pass over (rust/wa-sentinel/src/holders.rs).
fn queue_sessions_health(pending: &[PendingRun]) -> serde_json::Value {
    serde_json::json!({
        "count": pending.len(),
        "named": pending.iter().filter(|entry| !entry.session.is_empty()).count(),
        "truncated": pending.len() > PENDING_PUBLISHED,
        // THE RUN BOUND TRAVELS WITH THE ENTRIES: the sentinel reads the node's own number instead of inventing
        // one, and `expired` is the node saying "this entry no longer holds me" - the fact that also makes the
        // refusal at the dequeue happen.
        "wait_bound_ms": queue_wait_bound_ms(),
        "entries": pending.iter().take(PENDING_PUBLISHED).map(|entry| serde_json::json!({
            "run_id": entry.run_id,
            "session": entry.session,
            "node_thread": entry.node_thread,
            "kind": entry.kind,
            "waited_ms": now_ms().saturating_sub(entry.since_ms),
            // RED BY NAME PAST THE BOUND (r7c): a completion that has waited longer than the bound is the defect
            // this round exists for, and /health names its session and how long, instead of leaving it to be
            // inferred from a number nobody compares.
            "over_bound": now_ms().saturating_sub(entry.since_ms) >= completion_wait_bound_seconds().saturating_mul(1000),
            // A RUN past its own bound: the node refuses it by name when a thread frees (`queue_wait_expired`), so
            // it neither holds the node nor leaves its caller on an open socket. A completion answers through
            // `over_bound` above, which is r7c's rule and stays as it is.
            "expired": entry.kind != "completion"
                && queue_entry_expired(now_ms().saturating_sub(entry.since_ms), queue_wait_bound_ms()),
            "bound_seconds": completion_wait_bound_seconds(),
        })).collect::<Vec<_>>(),
    })
}

/// How many interpreters a node runs, and how it decides.
///
/// Node-thread 0 is the run node-thread and always exists: it owns every route that changes something - runs,
/// writes, sync, node calls - so "one writer per session" and per-session order hold by construction
/// rather than by locking.
///
/// The read node-threads are **hot-swappable**. There is no fixed pool to configure: a read node-thread is spawned at
/// the moment a read would otherwise wait behind a busy node-thread 0, and it retires itself once it has been
/// idle long enough. An idle node therefore runs exactly one interpreter and costs exactly what it did
/// before any of this existed; a node under load grows to meet the load and shrinks back. That also settles
/// the question a fixed pool raises and cannot answer - how many is right - by not answering it in advance.
///
/// `WASM_AGENT_WORKERS` is how many read node-threads to keep *warm* (default 0: spawn on demand),
/// `WASM_AGENT_WORKERS_MAX` is the ceiling (default 4), and `WASM_AGENT_WORKERS_IDLE_SECONDS` is how long an
/// idle read node-thread waits before retiring (default 60).
///
/// The env var *names* keep the older `WORKER` spelling on purpose: they are the operator's names in
/// `~/.wasm-agent/env`, so renaming one is an operator change and not a code change (see the report).
///
/// The read-route list is a **routing hint, not a source of truth**: a path that is not in it goes to
/// node-thread 0, which is why a missing entry is a performance question and never a correctness one.
struct Pool {
    /// One slot per possible node-thread, index 0 first. `None` means that node-thread is not running. Slots rather
    /// than a list, because a node-thread retires itself and a list would renumber everyone under it.
    slots: Mutex<Vec<Option<std::sync::mpsc::SyncSender<Work>>>>,
    /// Builds a fresh interpreter. It lives here as a boxed closure because the boot sequence belongs to
    /// main.rs - a second copy of it in the pool is how the two would drift.
    factory: Box<dyn Fn() -> Lua + Send + Sync>,
    /// Where this node's Lua core runs (docs/KERNEL.md, "A2.4"): `None` is the native interpreter the
    /// factory builds, `Some` is the agent-core instance pool every node thread, the control
    /// interpreter, the placement tick and a subagent turn lease from.
    bridge: Option<&'static CoreBridge>,
    ui: PathBuf,
    queue_depth: usize,
    /// Counters, so growing and shrinking is observable rather than something you infer from latency.
    spawned: AtomicUsize,
    retired: AtomicUsize,
    next: AtomicUsize,
}

/// One interpreter for a node thread, from whichever core this node runs on.
///
/// Native keeps the old shape exactly: the factory builds a fresh `Lua` inside `catch_unwind`, because a
/// failed build is one refused request and not a dead node. The component core leases an instance from
/// the pool instead; a lease that cannot be had is reported the same way (a 503, the caller retries)
/// rather than served by a native interpreter the operator did not ask for.
fn make_core(pool: &Pool) -> Result<Core, String> {
    if let Some(bridge) = pool.bridge {
        return bridge.lease().map(Core::Component);
    }
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| (pool.factory)()))
        .map(Core::Native)
        .map_err(|_| "the interpreter factory panicked".to_string())
}

/// The same, for the interpreters `serve` builds before the pool exists (control, placement).
fn build_core(bridge: Option<&'static CoreBridge>, factory: &(dyn Fn() -> Lua + Send + Sync)) -> Result<Core, String> {
    match bridge {
        Some(bridge) => bridge.lease().map(Core::Component),
        None => std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| factory()))
            .map(Core::Native)
            .map_err(|_| "the interpreter factory panicked".to_string()),
    }
}

static POOL: OnceLock<Pool> = OnceLock::new();
static NODE_THREAD_BEATS: OnceLock<Vec<AtomicU64>> = OnceLock::new();
static NODE_THREAD_BUSY: OnceLock<Vec<Mutex<Option<(String, u64)>>>> = OnceLock::new();
/// Which run lanes are LENT to background work (r7c). A borrow is held for the run, not for a clock, and it is
/// handed back when that run ends (`end_work`), so a person's next run never waits behind a wake for longer than
/// the wake itself - and at most `borrowable_reserve()` lanes are ever lent at once.
static BORROWED_LANES: OnceLock<Vec<std::sync::atomic::AtomicBool>> = OnceLock::new();

fn borrowed_reserve(index: usize) -> bool {
    BORROWED_LANES.get().and_then(|lanes| lanes.get(index)).map(|flag| flag.load(std::sync::atomic::Ordering::Relaxed)).unwrap_or(false)
}

fn mark_borrowed(index: usize) {
    if let Some(lanes) = BORROWED_LANES.get() {
        if let Some(flag) = lanes.get(index) {
            flag.store(true, std::sync::atomic::Ordering::Relaxed);
        }
    }
}

fn release_borrow(index: usize) {
    if let Some(lanes) = BORROWED_LANES.get() {
        if let Some(flag) = lanes.get(index) {
            flag.store(false, std::sync::atomic::Ordering::Relaxed);
        }
    }
}

/// Which session each node-thread is currently running, if any.
///
/// This is what makes concurrent *runs* safe. A run is routed by session: the same session always goes to
/// the node-thread already running it, so its runs stay ordered and "one writer per session" holds by routing
/// rather than by a lock. A session nobody is running goes to an idle node-thread - which is the whole point, two
/// conversations at once - and only a session with nowhere to go waits.
static NODE_THREAD_SESSION: OnceLock<Vec<Mutex<Option<String>>>> = OnceLock::new();
/// The admission id of the run each node-thread is executing right now, if any. `/health` reports it so a
/// run is identifiable by id and not only by the conversation it writes.
static NODE_THREAD_RUN: OnceLock<Vec<Mutex<Option<u64>>>> = OnceLock::new();

/// A deploy launched by a tool in a live run cannot wait for that same run
/// to go idle. This is a boolean, not the x-wa-session credential.
pub(crate) fn in_turn() -> bool {
    IN_RUN.with(|flag| flag.get())
}

#[cfg(test)]
pub(crate) fn test_mark_turn(value: bool) {
    IN_RUN.with(|flag| flag.set(value));
}

#[cfg(test)]
pub(crate) fn test_set_run_cancel(flag: Option<Arc<AtomicBool>>) {
    set_current_run_cancel(flag);
}

/// The ONE wait a tool call obeys, in milliseconds.
///
/// `lua/core/codemode_pending.lua` owns the number (`DEFAULT_WAIT_S = 60`, ceiling 300 s) and hands the
/// budget it computed to the call, because the budget is a property of the CALL and not of the process:
/// a script that says `wait_s: 5` and one that says nothing run in the same host. A call that names none
/// gets that same default. The fallback exists only so a caller outside a script is bounded at all, and
/// it is the shared default rather than a crate's own smaller number - which is what the two
/// `WAIT_MS = 2_000` index constants were, and why a slow read crossed the seam as a throw.
///
/// `scripts/test-waits-follow-the-shared-rule.lua` refuses any capability that keeps a private wait
/// BELOW this one; this function is the only place a capability may read a wait from.
pub fn wait_ms(args: &serde_json::Value) -> u64 {
    // The budget the CALL named, and 0 when it named none: 0 is "queue the job and answer at once with
    // its id", which is a real answer (the handle) rather than a guess at how long to hold the node.
    // The shared bound - 60 s, 300 s at most - is `lua/core/codemode_pending.lua`'s, and the executor
    // there is what spends it. main's `email_query.rs` carried this function; it lives here now so both
    // the mail and the WhatsApp doors obey ONE rule.
    args.get("__wait_ms").and_then(serde_json::Value::as_u64).unwrap_or(0)
}

fn env_usize(name: &str, fallback: usize) -> usize {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(fallback)
}

fn warm_read_node_threads() -> usize {
    env_usize("WASM_AGENT_WORKERS", 0)
}

fn max_node_threads() -> usize {
    env_usize("WASM_AGENT_WORKERS_MAX", 4).clamp(1, 16)
}

/// The node-thread slots this node may use, index 0 included. Public because the component core sizes
/// its instance pool from it (one instance per node thread, docs/KERNEL.md "A2.4"), and a pool sized
/// from a second copy of this number would be a pool that runs dry on a node that grew.
pub fn node_thread_slots() -> usize {
    max_node_threads() + 1
}

fn read_idle_seconds() -> u64 {
    env_usize("WASM_AGENT_WORKERS_IDLE_SECONDS", 60) as u64
}

/// How many node-thread slots are reserved for interactive runs. A background run may not use a node-thread
/// with an index below this, so a burst of wakes cannot take the capacity a person's next run needs.
/// Two, not one: the operator requires two concurrent chats even while background work saturates the
/// rest, and node-thread 0 alone cannot both run a chat and absorb a slow mutation.
fn interactive_reserve() -> usize {
    env_usize("WASM_AGENT_INTERACTIVE_RESERVE", 2).clamp(1, 8)
}

/// How many node-thread slots are reserved for the control lane (reads, engine control, `/subagents`).
/// They sit at the *top* of the node-thread index range, above the run lanes, so control work can never
/// occupy an interactive or background run slot and a long `/subagents await` cannot hold a run
/// node-thread. Two by default: one control slot may be blocked in an await while cancel/status/health
/// stay answerable on the other (and `/runs` and `/health` do not use a node-thread at all).
fn control_node_threads() -> usize {
    env_usize("WASM_AGENT_CONTROL_WORKERS", 2).clamp(1, 8)
}

/// The first node-thread index the control lane owns. Run lanes are `0..run_capacity`, control is
/// `run_capacity..=max_node_threads`.
fn control_floor() -> usize {
    run_capacity()
}

/// How many node-threads may serve runs (interactive + background). The control reserve is taken off the
/// top of the index range so the two capacities are independent rather than merely differently
/// prioritised.
fn run_capacity() -> usize {
    (max_node_threads() + 1).saturating_sub(control_node_threads()).max(1)
}

/// Is this a route served by the independent control lane rather than a run or a plain read?
/// `/subagents` is the one that can block for seconds, so it must never use node-thread 0.
fn is_control_route(request: &Request) -> bool {
    let path = split_path(&request.path).0;
    path == "/subagents" || (request.method == "POST" && matches!(path.as_str(), "/provider" | "/model" | "/reasoning"))
}

/// BACKGROUND MAY BORROW ONE RESERVE LANE (r7c, Fable 24/11). A single background lane is not a pool: when its
/// one turn legitimately works for twenty minutes, every other session's wake waits behind it, and "the lane has
/// made no progress" does not help because there is nowhere else to go. The rule, as a number: with a reserve of
/// `interactive_reserve()` lanes, at most `borrowable()` of them may be lent to background work, so a person's next
/// run always finds a lane of its own; a borrowed lane is handed back the moment the background run ends, and
/// `borrowed_reserve()` (the borrow is held for the run, not for a time) is what /health reports.
fn borrowable_for(reserve: usize) -> usize {
    if reserve <= 1 { 0 } else { 1 }
}

fn borrowable_reserve() -> usize {
    borrowable_for(interactive_reserve())
}

/// The bound past which a waiting completion is RED in /health: a wake that has queued longer than this is the
/// defect class this round exists for, and the line names it.
fn completion_wait_bound_seconds() -> u64 {
    env_usize("WASM_AGENT_COMPLETION_WAIT_SECONDS", 30) as u64
}

/// The admission deadline, including queue residence and resolver wait. It never holds the listener.
fn admission_timeout_ms() -> u64 {
    env_usize("WASM_AGENT_ADMISSION_TIMEOUT_MS", 8000) as u64
}

thread_local! {
    /// Which node-thread this thread is. `beat()` is called from inside Lua and had no way to say *which*
    /// interpreter had made progress, so per-node-thread liveness was impossible until this existed.
    static NODE_THREAD_ID: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    static CURRENT_RUN_ID: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    static CURRENT_RUN_ORIGIN: std::cell::Cell<&'static str> = const { std::cell::Cell::new("cli") };
    static IN_RUN: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// The cancel flag of the run this thread is executing right now. The runtime's provider reader
    /// and agent loop poll `run_cancel_requested()`, so a cancel request reaches a model call on the
    /// same thread that is blocked in it, without a global lookup and without reaching another run.
    static CURRENT_RUN_CANCEL: RefCell<Option<Arc<AtomicBool>>> = const { RefCell::new(None) };
}

/// Native admission origin, never a field from the chat body or model arguments.
pub(crate) fn current_run_origin() -> &'static str {
    if std::env::var_os("WA_JOB_DELIVERY_ID").is_some() || std::env::var_os("WA_JOB_EVENT_FILE").is_some() { return "job"; }
    CURRENT_RUN_ORIGIN.with(|origin| origin.get())
}

/// Was THIS process started to run one Lua script file (the host's WA_SCRIPT runner)?
///
/// It used to be answered by the environment, which every script child inherited: a child `wa` a
/// script started also ran the script instead of its own command (measured 20/11 - a `wa land`
/// forked itself recursively, and a probe's answer was a test's "ok" line). The host now reads
/// WA_SCRIPT once, for itself, removes it from its own environment, and records the answer here.
/// PROCESS-wide, not per thread (review r1): a script's Lua also runs on other threads (a code-mode
/// run, a node thread), and a thread-local flag answered `false` there - the same wrong answer the
/// environment gave a child, one level down.
static SCRIPT_RUN: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Record that this process runs one Lua script file, and only this process: wa-host calls it when it
/// consumes WA_SCRIPT for itself (rust/wa-host/src/main.rs). Never read from the environment, so a
/// child cannot be told it is a script run - and cannot BE one.
pub fn set_script_run(script: bool) {
    SCRIPT_RUN.store(script, std::sync::atomic::Ordering::SeqCst);
}

/// host.script_run() -> boolean: was this process started to run one Lua script file?
///
/// It replaces a read of the WA_SCRIPT environment variable, which a child inherited and then believed
/// about itself. A node's quiet housekeeping tick (lua/core/server.lua) must not touch the real node's
/// state while a test script runs; that is what this answers, per process.
pub fn script_run() -> bool {
    SCRIPT_RUN.load(std::sync::atomic::Ordering::SeqCst)
}

/// Has the owner of the run on this thread requested cancellation?
///
/// This is the serve-side half of cancellation: the runtime node-thread polls it in the provider reader
/// and the agent loop, combined with its own `subagents::cancel_requested()`. It is deliberately
/// per-run: the flag belongs to one admitted run, so cancelling a running run does not also cancel
/// the run queued behind it. A `false` here means "not requested", never "not cancelled" - a run is
/// reported cancelled only after it settles.
pub fn run_cancel_requested() -> bool {
    CURRENT_RUN_CANCEL.with(|cell| {
        cell.borrow().as_ref().map(|flag| flag.load(Ordering::SeqCst)).unwrap_or(false)
    })
}

/// Whether THIS thread is running a call relayed from a peer (install_relay_context put a cancel flag on
/// it). It is the one fact that separates a wait the run's own interpreter is making - which must wake
/// the moment the run is cancelled, so a stop is instant - from a wait a RELAYED caller is making, whose
/// interruption is the relay's own business and whose operation must not be disturbed by the node's
/// cancel (scripts/test-remote-pending.lua and the adoption test in wa-capabilities both pin that).
pub fn current_call_is_relayed() -> bool {
    CURRENT_RUN_CANCEL.with(|cell| cell.borrow().is_some())
}

/// Install (or clear) the current-run cancel flag for this node-thread thread.
fn set_current_run_cancel(flag: Option<Arc<AtomicBool>>) {
    CURRENT_RUN_CANCEL.with(|cell| {
        *cell.borrow_mut() = flag;
    });
}

/// Install the bound one relayed call was given on the thread about to run it, and clear it after.
///
/// This is the seam a child task already uses (`subagents::TaskContext`): the provider reader, the
/// agent loop and `host.exec` all consult it, so a relayed call is bounded end to end instead of only
/// between model calls. Flipping the flag at the deadline is what stops a `bash` (the operation
/// runtime kills the child) and a silent provider read (its socket is shut down).
///
/// The bound is absolute, stamped by the relay from the wait the caller was given, so the node cannot
/// disagree with the caller about how long the work had. `None` installs nothing: an older relay does
/// not stamp a deadline, and inventing one would be a number the caller was never told.
///
/// Provenance is `Child`, not `Orchestrator`: a peer's request is not the operator's own run, and the
/// hooks that let a shell move `main` must not be reachable through a relayed one.
pub fn install_relay_context(cancel: Option<Arc<AtomicBool>>, deadline_ms: Option<u64>, owner: String) {
    match cancel {
        Some(cancel) => {
            let deadline = deadline_ms.map(|at| {
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|elapsed| elapsed.as_millis() as u64)
                    .unwrap_or(0);
                let left = at.saturating_sub(now);
                std::time::Instant::now() + std::time::Duration::from_millis(left)
            });
            set_current_run_cancel(Some(cancel.clone()));
            crate::subagents::enter_task(crate::subagents::TaskContext {
                cancel,
                deadline,
                sockets: Arc::new(Mutex::new(Vec::new())),
                owner,
                provenance: crate::subagents::Provenance::Child,
                // A RELAYED CALL CARRIES NO CHILD SPEC, so there is no grant to read: the relay protocol
                // (install_relay_context's arguments) names a cancel flag, a deadline and an owner, and
                // nothing about locks. A relayed shell is therefore refused the node build lock by name
                // rather than queueing on a grant nobody wrote down - the default, not a special case.
                build_lock: false,
            });
        }
        None => {
            set_current_run_cancel(None);
            crate::subagents::leave_task();
        }
    }
}

/// Install (or clear) the whole current-run IO context for this node-thread thread: the run's cancel
/// flag and its own socket slot. The transport registers the socket it connects on into this slot,
/// so a cancel on the accept thread can `shutdown` it and wake a silent provider read at once. The
/// slot belongs to one admitted run, so a later cancel can never close the next queued run's socket.
fn set_current_run_io(
    cancel: Option<Arc<AtomicBool>>,
    sockets: Option<crate::subagents::SocketSlot>,
    owner: String,
) {
    set_current_run_cancel(cancel.clone());
    match cancel {
        Some(cancel) => crate::subagents::enter_task(crate::subagents::TaskContext {
            cancel,
            deadline: None,
            sockets: sockets.unwrap_or_else(|| Arc::new(Mutex::new(Vec::new()))),
            owner,
            // This thread is serving a run of a session - the class of process that owns the
            // integration decision, and the one `.githooks/pre-commit` lets move `main`.
            provenance: crate::subagents::Provenance::Orchestrator,
            // A run of a session is not a child: the `build` lock restricts a child, and this thread
            // builds exactly as a session always did.
            build_lock: false,
        }),
        None => crate::subagents::leave_task(),
    }
}

pub(crate) fn node_thread_id() -> usize {
    NODE_THREAD_ID.with(|cell| cell.get())
}

/// Is this a route that only reads, and may therefore be served by a read node-thread instead of node-thread
/// 0? A GET always is; the controls named below are POSTs answered by runtimes that hold no agent
/// state. The rest of the method space is a write and stays pinned to node-thread 0.
fn is_read_route(request: &Request) -> bool {
    // These controls use independent synchronized runtimes, never agent state. A blocked run must
    // not queue its own cancellation or the operator's disable behind itself.
    if matches!(split_path(&request.path).0.as_str(), "/jobs" | "/mcp" | "/operations" | "/operation" | "/provider-management") {return true;}
    // A GET is a read, by default. This was an allow-list, and that was backwards: a route nobody
    // remembered to add fell through to node-thread 0 and queued behind whatever run held it. It cost
    // several incidents - `/sync/head`, `/tools`, and `/efficiency` - and each looked like the node
    // being wedged: with a run in flight, `/health` answered in 2ms while `GET /tools` returned no
    // bytes within 6s, the page's fetches filled the browser's connection pool, its own heartbeat
    // could not get through, and the window reloaded it in a loop. A rule that cannot rot is the
    // HTTP one: a GET does not change state, so node-thread 0's one-writer guarantee does not apply to it
    // and a read node-thread may always answer. A new read route is correct without anyone adding it here.
    request.method == "GET"
}

/// Milliseconds since a particular node-thread last reported progress. A node-thread that has never beaten is as
/// old as the process, which is not a stall - the same rule the aggregate age uses.
fn node_thread_age_ms(index: usize) -> u64 {
    let started = match STARTED.get() {
        Some(started) => started,
        None => return 0,
    };
    let now = started.elapsed().as_millis() as u64;
    match NODE_THREAD_BEATS.get().and_then(|beats| beats.get(index)) {
        Some(slot) => {
            let beat = slot.load(Ordering::Relaxed);
            // Never beaten: the node-thread has just been created, which is not the same as having gone quiet. A
            // node-thread that was spawned a moment ago must not be refused as if it had been silent for a
            // minute - which is exactly what happened the first time the pool grew, because "no beat" read
            // as "as old as the process". Each node-thread beats at the top of its own loop, so this lasts
            // microseconds and the detector keeps its teeth for a node-thread that *stops* reporting.
            if beat == u64::MAX {
                0
            } else {
                now.saturating_sub(beat)
            }
        }
        None => now.saturating_sub(BEAT_MS.load(Ordering::Relaxed)),
    }
}

/// Has this node-thread gone quiet long enough that handing it work is a lie?
///
/// A wedged node-thread is not idle. Routing a fresh read to one is how a healthy node answered
/// `503 node_thread_stalled` for a plain `/sessions` - the request inherited a stall that belonged to the
/// dead node-thread the slot used to hold. Selection must treat a stalled slot as unavailable, so a request
/// lands on a live node-thread or grows a new one instead of inheriting someone else's stall.
fn node_thread_is_wedged(index: usize) -> bool {
    node_thread_age_ms(index) >= stall_seconds() * 1000
}

fn live_node_thread_ids() -> Vec<usize> {
    match POOL.get().and_then(|pool| pool.slots.lock().ok().map(|slots| {
        slots
            .iter()
            .enumerate()
            .filter(|(_, slot)| slot.is_some())
            .map(|(index, _)| index)
            .collect::<Vec<usize>>()
    })) {
        Some(ids) if !ids.is_empty() => ids,
        _ => vec![0],
    }
}

fn node_thread_count() -> usize {
    match POOL.get() {
        Some(pool) => pool
            .slots
            .lock()
            .map(|slots| slots.iter().filter(|slot| slot.is_some()).count())
            .unwrap_or(1)
            .max(1),
        None => 1,
    }
}

/// The label a node-thread is currently busy with, if any. This is how the dispatcher asks "is the run node-thread
/// idle?" without holding the interpreter or guessing from a timestamp.
fn node_thread_busy_label(index: usize) -> Option<String> {
    NODE_THREAD_BUSY
        .get()
        .and_then(|slots| slots.get(index))
        .and_then(|slot| slot.lock().ok().and_then(|guard| guard.clone()))
        .map(|(label, _)| label)
}

/// How long the current label has been held, in ms. A node-thread that BEATS is not proof that it PROGRESSES:
/// MEASURED (24/11) a lane sat inside `wa_completion_run` for 29 minutes while its beat kept the "idle" test
/// happy, and every other session's completion queued behind it. Progress is the only honest test.
fn node_thread_busy_for_ms(index: usize) -> Option<u64> {
    let since = NODE_THREAD_BUSY
        .get()
        .and_then(|slots| slots.get(index))
        .and_then(|slot| slot.lock().ok().and_then(|guard| guard.clone()))
        .map(|(_, since)| since)?;
    Some(now_ms().saturating_sub(since))
}

/// The bound past which a held label counts as STALLED, not busy: long enough for a real turn's slow host call,
/// short enough that a person does not wait behind a dead lane (`WASM_AGENT_NODE_STALL_SECONDS` overrides it).
fn node_stall_seconds() -> u64 {
    std::env::var("WASM_AGENT_NODE_STALL_SECONDS").ok().and_then(|v| v.parse().ok()).unwrap_or(120)
}

/// The rule itself, pure so it can be asserted without the process-wide busy table other tests share.
fn held_past_bound(held_ms: u64, bound_seconds: u64) -> bool {
    held_ms >= bound_seconds.saturating_mul(1000)
}

/// The state a lane reports (r7c, Fable 24/11; r8b item 5, Fable 24/11). "stalled" is the WEDGED case only -
/// no beat for `stall_seconds()`, AND no operation of its own pending, AND no tool activity - because a lane
/// working a long turn still beats, and painting it red would make every turn longer than two minutes look like a
/// dead node (measured: 79230887 after the restart was working and would have read stalled). A lane holding a
/// label is "busy", with `held_seconds` beside it; the RED-by-name signal is a COMPLETION WAITING past
/// `completion_wait_bound_seconds()` (`over_bound`), never a lane at work.
///
/// A LANE WAITING ON ITS OWN OPERATION IS "waiting", NOT STALLED (r8b item 5). MEASURED (run 1382,
/// `_orch/evidence/dead-beat-3-ca09c1c4/NOTE.md`): a turn polled its own backgrounded operation every ~5 minutes,
/// and each poll is one short host call - so the lane beat AT the polls and never between them, and /health
/// flipped the lane between "stalled" and "busy" for as long as that work ran, while the operation was alive and
/// progressing. The 10:19Z restart most likely killed run 1349 live on that false signal. The operation's own
/// state is proof of life, so `waiting_on` (the id of the unsettled operation this lane's conversation owns)
/// keeps the lane out of "stalled" and names it instead.
fn lane_state(age_ms: u64, held_ms: Option<u64>, stall_seconds: u64, held_bound_seconds: u64,
              waiting_on: Option<&str>) -> &'static str {
    if stall_seconds > 0 && age_ms >= stall_seconds.saturating_mul(1000) {
        if waiting_on.is_some() { "waiting" } else { "stalled" }
    } else if held_ms.map(|held| held >= held_bound_seconds.saturating_mul(1000)).unwrap_or(false) {
        // A lane at work for longer than the bound is BUSY - `held_seconds` says how long - never stalled.
        "busy"
    } else if age_ms < 1000 {
        "alive"
    } else {
        "busy"
    }
}

/// The operation a lane is WAITING ON, if any: an unsettled operation the RUN this lane is executing started
/// (r8b item 5). `ops` is `operations::health()`'s node-wide list, read once per /health body.
///
/// THE RUN IS THE IDENTITY, NOT THE CONVERSATION. Measured on this row's fixture (a real node, a real turn): the
/// operation a turn starts answers `owner: "run:1"` and a `session` that is the run's OWN scope, not the
/// conversation the lane is writing - so matching on the session found nothing and the lane stayed "busy" while
/// it was demonstrably waiting. The lane knows its run id (`node_thread_run_id`), and the operation's owner names
/// the same number, so that pair is what is matched; a session match is kept as the fallback for an operation
/// adopted another way (an op a session started outside a run).
fn waiting_op_for_run(ops: &[serde_json::Value], run_id: u64, session: &str) -> Option<(String, bool)> {
    let owned = format!("run:{run_id}");
    let by_owner = (run_id != 0).then(|| ops.iter()
        .find(|op| op.get("owner").and_then(|value| value.as_str()) == Some(owned.as_str())));
    // THE SESSION FALLBACK IS FOR A LANE WITH NO RUN (r8b 5a, Fable 24/11). As written it also ran for a lane
    // that HAS a run id and no operation of its own: any unsettled operation of the same conversation - an older
    // turn's background command, still running - then made a truly wedged lane read "waiting". A lane that knows
    // its run is answered by that run alone; the session is only the identity of a lane that has none.
    let by_session = (|| {
        if run_id != 0 || session.is_empty() { return None; }
        ops.iter().find(|op| op.get("session").and_then(|value| value.as_str()) == Some(session))
    })();
    by_owner.flatten().or(by_session).and_then(|op| {
        let id = op.get("operation_id").and_then(|value| value.as_str()).map(str::to_string)?;
        // AN OVERDUE OPERATION IS NOT PROOF OF LIFE (r8b 5b, Fable 24/11). `overdue` is the operation's own
        // word for "past the deadline it declared and still unsettled" - the case the supervisor acts on - so a
        // lane waiting on it is not alive because of it. The id is still returned, so /health can say what the
        // lane is stuck behind, but the caller must not let it out of "stalled".
        let overdue = op.get("overdue").and_then(|value| value.as_bool()).unwrap_or(false);
        Some((id, overdue))
    })
}

fn node_thread_is_stalled(index: usize) -> bool {
    node_thread_busy_for_ms(index).map(|held| held_past_bound(held, node_stall_seconds())).unwrap_or(false)
}

/// The conversation a node-thread holds, if any. `/health` reports it, and the window uses it to
/// scope an in-flight run to its own conversation instead of assuming any chat run is its own.
fn node_thread_session(index: usize) -> Option<String> {
    NODE_THREAD_SESSION
        .get()
        .and_then(|slots| slots.get(index))
        .and_then(|slot| slot.lock().ok().and_then(|guard| guard.clone()))
}

/// The admission id a node-thread is running, if any.
fn node_thread_run_id(index: usize) -> Option<u64> {
    NODE_THREAD_RUN
        .get()
        .and_then(|slots| slots.get(index))
        .and_then(|slot| slot.lock().ok().and_then(|guard| *guard))
}

/// Start one more read node-thread, and return its index. Called while holding the slots lock.
///
/// The interpreter is built *before* the lock is taken in spirit but inside it in practice, which is why
/// the caller must not be a hot path: this happens once per growth, not once per request.
fn spawn_node_thread(slots: &mut Vec<Option<std::sync::mpsc::SyncSender<Work>>>, min_index: usize, max_index: usize) -> Option<usize> {
    let pool = POOL.get()?;
    // `min_index`/`max_index` keep a spawned node-thread inside its lane. Background work starts at the
    // interactive reserve, and run node-threads stop below the control floor; gaps are `None`, which is
    // exactly what an unused slot is.
    // A SLOT IS NOT A THREAD (r8, 24/11): the completion path hands its `Work::Completion` to `slots[index]` and counts
    // it admitted. If the slot exists but no thread is reading it, the item waits for ever and nothing says so - the
    // shape measured after the 04:37:03Z boot. This line names the spawn; the interpreter build's own line follows it.
    eprintln!("[spawn] run node-thread requested (min {min_index}, max {max_index})");
    let index = (min_index..slots.len().min(max_index + 1))
        .find(|index| slots[*index].is_none())
        .unwrap_or_else(|| slots.len().max(min_index));
    if index > max_index {
        eprintln!("[spawn] refused: no free slot between {min_index} and {max_index}");
        return None;
    }
    eprintln!("[spawn] run node-thread at slot {index}");
    // Building an interpreter opens the database (`expect` on failure) on the accept thread; a full disk or
    // a permissions change then took the whole node down. A failed build is now one refused request (503,
    // the caller retries) and a log line, and the next spawn tries again. On the component core the same
    // line covers a pool that could not hand out a lease.
    let state = match make_core(pool) {
        Ok(state) => state,
        Err(error) => {
            eprintln!("[serve] could not start an interpreter for node-thread {index} ({error}); refusing this request");
            return None;
        }
    };
    let (sender, receiver) = std::sync::mpsc::sync_channel::<Work>(pool.queue_depth);
    while slots.len() <= index {
        slots.push(None);
    }
    // A retired node-thread's last beat, label and conversation survive in these slots, keyed by index. A
    // replacement is spawned into the *same* index (the first empty slot), so without this reset it
    // inherits the dead node-thread's age: the dispatcher reads a `stalled_ms` from before the new node-thread
    // existed and answers `503 node_thread_stalled` for a node-thread that has simply not had time to beat yet.
    // Reset every per-index fact before publishing the new sender, so nothing can observe the new node-thread
    // through the old one's state.
    if let Some(beats) = NODE_THREAD_BEATS.get() {
        if let Some(slot) = beats.get(index) { slot.store(u64::MAX, Ordering::Relaxed); }
    }
    if let Some(busy) = NODE_THREAD_BUSY.get() {
        if let Some(slot) = busy.get(index) { if let Ok(mut guard) = slot.lock() { *guard = None; } }
    }
    if let Some(sessions) = NODE_THREAD_SESSION.get() {
        if let Some(slot) = sessions.get(index) { if let Ok(mut guard) = slot.lock() { *guard = None; } }
    }
    if let Some(runs) = NODE_THREAD_RUN.get() {
        if let Some(slot) = runs.get(index) { if let Ok(mut guard) = slot.lock() { *guard = None; } }
    }
    slots[index] = Some(sender);
    let node_thread_ui = pool.ui.clone();
    pool.spawned.fetch_add(1, Ordering::Relaxed);
    std::thread::spawn(move || {
        NODE_THREAD_ID.with(|cell| cell.set(index));
        node_thread_loop(state, index, receiver, node_thread_ui);
    });
    Some(index)
}

/// Is the run node-thread free to take a request right now?
///
/// Idle means *both*: nothing in its hands, and it has reported progress recently. A node-thread that is not
/// beating is not idle, whatever its label says - which is the case that matters, because a wedged run
/// node-thread must not be handed more work, and a read must not be told the node is fine when it is not.
fn turn_node_thread_is_idle() -> bool {
    if node_thread_busy_label(0).is_some() {
        return false;
    }
    match NODE_THREAD_BEATS.get().and_then(|beats| beats.get(0)) {
        // Never beaten: the process has just started, which is not the same as busy.
        Some(slot) if slot.load(Ordering::Relaxed) == u64::MAX => true,
        _ => node_thread_age_ms(0) < 1000,
    }
}

/// A run: the routes that execute a model turn and therefore go through admission. `/chat` is a local
/// run; `/node/chat` is a peer run and shares the same admission rather than bypassing it.
fn is_run_route(request: &Request) -> bool {
    request.method == "POST" && matches!(split_path(&request.path).0.as_str(), "/chat" | "/node/chat")
}

/// `/compact` is idle-only maintenance, never a run. Its admission is decided before any lane is
/// chosen: a POST pinned to the writer waited in the active chat run's queue, so the node-wide
/// busy guard could not run (the 2026-10-22 incident: 30s and 5s with zero bytes).
fn is_compact_route(request: &Request) -> bool {
    request.method == "POST" && split_path(&request.path).0 == "/compact"
}

/// Where the listener hands a request, decided before a node-thread is selected.
#[derive(Debug, PartialEq)]
enum Admission {
    /// `/compact` while any run or subagent is queued/running: answer on the listener path.
    CompactBusy,
    /// A model turn; only the scheduler may admit it.
    Run,
    /// A read or control call; the bounded read/control dispatcher answers it.
    ReadControl,
    /// A write or other request; `dispatch_http` chooses the writer lane.
    Direct,
}

/// Classify admission without changing any other route's lane. `compact_busy` is called only for
/// `/compact`, so reads, runs and writes pay nothing for the idle-only guard.
fn admission_for(request: &Request, compact_busy: impl FnOnce() -> bool) -> Admission {
    if is_compact_route(request) {
        return if compact_busy() { Admission::CompactBusy } else { Admission::Direct };
    }
    if is_run_route(request) || (request.method == "POST"
        && matches!(split_path(&request.path).0.as_str(), "/runs" | "/run-events")) {
        Admission::Run
    } else if is_read_route(request) || is_control_route(request) {
        Admission::ReadControl
    } else {
        Admission::Direct
    }
}

/// Choose a node-thread for a run. `class` picks the lane and `claimed` are node-threads already reserved by
/// another admitted run, so a node-thread reserved for a run that has not started is not offered twice.
///
/// Node-thread 0 and node-thread 1 are the interactive reserve (see `interactive_reserve`): a background run may
/// not use either, so a burst of wakes cannot take the capacity a person's next run needs. Interactive
/// prefers node-thread 0 when it is free, so an idle node stays at one interpreter, and spreads across the
/// others round-robin so parallel sessions are not always pinned to the same node-thread.
fn pick_run_node_thread(class: scheduler::RunClass, claimed: &std::collections::HashSet<usize>) -> Option<usize> {
    let pool = POOL.get()?;
    let background = class == scheduler::RunClass::Background;
    // Background work may not occupy the interactive reserve: node-thread indices below `floor` are kept
    // for runs a person is waiting on, whatever the background backlog looks like.
    let floor = if background { interactive_reserve() } else { 0 };
    // Run lanes stop below the control floor: the control reserve is independent, not merely a
    // different priority, so a run is never admitted to a node-thread the control lane owns.
    let ceiling = run_capacity().saturating_sub(1);
    let beats = NODE_THREAD_BEATS.get()?;
    // LANES THAT ALREADY HAVE OUR WORK QUEUED (r8, 24/11). A completion that was admitted and then released by its
    // own refusal is invisible to `claimed` (scheduler.rs:298, owners only), and its label is set only when the
    // node-thread STARTS it - so a second admission in the same tick saw the same lane as free and stacked behind it.
    // MEASURED live: runs 1349 and 1350 of two different sessions admitted to node-thread 2 in one second.
    let queued_lanes: std::collections::HashSet<usize> = pending_snapshot().into_iter().map(|entry| entry.node_thread).collect();
    let mut idle: Vec<usize> = live_node_thread_ids()
        .into_iter()
        .filter(|index| *index >= floor && *index <= ceiling && !claimed.contains(index) && !queued_lanes.contains(index) && node_thread_busy_label(*index).is_none() && !node_thread_is_wedged(*index) && !node_thread_is_stalled(*index))
        .filter(|index| {
            // A node-thread that has not beaten is as idle as one that never existed; a node-thread that has gone
            // quiet is not idle, whatever its label says.
            beats.get(*index).map(|slot| slot.load(Ordering::Relaxed) != u64::MAX).unwrap_or(false)
                && node_thread_age_ms(*index) < 1000
        })
        .collect();
    idle.sort_unstable();
    if !background && idle.first() == Some(&0) {
        return Some(0);
    }
    if !idle.is_empty() {
        let start = pool.next.fetch_add(1, Ordering::Relaxed);
        return Some(idle[start % idle.len()]);
    }
    // NOTHING ELIGIBLE - and a background run still has to run somewhere (24/11). When every lane a completion
    // could legally use is stalled, waiting for the interactive reserve to free is a promise nobody keeps: measured,
    // four completions of three sessions sat 1761 s behind one dead lane while an idle reserve lane existed. A
    // stalled lane is not a person's next run, so a reserve lane that is idle and not stalled is offered to
    // background work as the last resort, and the line says so.
    if background {
        let reserve: Vec<usize> = live_node_thread_ids()
            .into_iter()
            .filter(|index| *index < floor && *index <= ceiling && !claimed.contains(index) && !queued_lanes.contains(index)
                && node_thread_busy_label(*index).is_none() && !node_thread_is_wedged(*index) && !node_thread_is_stalled(*index))
            .collect();
        if borrowable_reserve() > 0 {
            if let Some(index) = reserve.first().copied() {
                let borrowed = reserve.iter().filter(|lane| borrowed_reserve(**lane)).count();
                if borrowed < borrowable_reserve() {
                    mark_borrowed(index);
                    eprintln!("[placement] no background lane is eligible (busy or stalled): background run borrows reserve node-thread {index} ({borrowed} already borrowed); it is handed back when the run ends");
                    return Some(index);
                }
                // The line said "refusing" and the code QUEUES, one paragraph below: the saturated branch hands the
                // item to a background lane's bounded queue - what /health shows as `queue_sessions` with its
                // waited_ms - and if that lane refuses the send (queue full) admission answers `not_started`, the
                // wake's row goes back to `pending` with a due time and a line (r7, `M.note_dispatch_failure`). The
                // item always comes back; it is never dropped. The words now say exactly that.
                eprintln!("[placement] no background lane is eligible and the borrow is spent ({}/{}); it queues on a background lane's bounded queue and is visible in /health until it runs, or comes back as pending if that queue refuses", borrowed, borrowable_reserve());
            }
        }
    }
    // No idle node-thread: grow the pool if the ceiling allows. `spawn_node_thread` never reuses node-thread 0 (it is
    // always running), so a spawned node-thread is always outside the interactive reserve.
    if let Ok(mut slots) = pool.slots.lock() {
        if let Some(index) = spawn_node_thread(&mut slots, floor, run_capacity().saturating_sub(1)) {
            if index >= floor {
                return Some(index);
            }
        }
    }
    // Saturated. Interactive waits on node-thread 0's bounded queue; background waits on a background
    // node-thread's bounded queue. Either send may still be refused when that queue is full - which is the
    // bound, because refusing loudly beats an unbounded backlog every client waits in.
    if background {
        let candidates: Vec<usize> = live_node_thread_ids()
            .into_iter()
            .filter(|index| *index >= floor && *index <= ceiling && !node_thread_is_wedged(*index))
            .collect();
        if candidates.is_empty() {
            return None;
        }
        let start = pool.next.fetch_add(1, Ordering::Relaxed);
        Some(candidates[start % candidates.len()])
    } else {
        Some(0)
    }
}

/// Which node-thread a non-run request goes to, growing the pool if that is what it takes. Runs are admitted
/// by the scheduler (`pick_run_node_thread`), never here, so this has no run branch to keep in sync.
fn choose_node_thread(request: &Request) -> Option<usize> {
    if !is_read_route(request) && !is_control_route(request) { return Some(0); }
    let pool = POOL.get()?;
    let mut slots = pool.slots.lock().ok()?;
    // Reads/control never enter run capacity, including when the pool is full.
    // Reserve before enqueue; a busy or already reserved slot is overload, not
    // a reason to leave a transcript socket parked behind unrelated work.
    let start = pool.next.fetch_add(1, Ordering::Relaxed);
    let count = max_node_threads() + 1 - control_floor();
    for offset in 0..count {
        let index = control_floor() + (start + offset) % count;
        if slots.get(index).and_then(|slot| slot.as_ref()).is_some() && node_thread_busy_label(index).is_none()
            && !node_thread_is_wedged(index)
            && read_reservations()[index].compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_ok() {
            return Some(index);
        }
    }
    if let Some(index) = spawn_node_thread(&mut slots, control_floor(), max_node_threads()) {
        if read_reservations()[index].compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_ok() {
            return Some(index);
        }
    }
    None
}

/// The mutex bridges selection and sleep: a destination cannot be freed between
/// a failed selection and wait without waking this dispatcher. Queue residence
/// consumes the same deadline; an expired request never reaches Lua.
fn choose_read_destination_until(request: &Request, deadline: std::time::Instant) -> Option<usize> {
    let mut ready = READ_READY.0.lock().ok()?;
    loop {
        if std::time::Instant::now() >= deadline { return None; }
        if let Some(index) = choose_node_thread(request) {
            drop(ready);
            // The deadline bounds the wait for capacity, not interpreter construction: once a read node-thread
            // exists it serves this request. Refusing it here threw away a just-built interpreter and failed
            // every first read on a cold pool (~350 ms construction vs the 250 ms budget, 30/10), so a
            // one-shot client such as `/operations` during a run always saw read_capacity_busy.
            return Some(index);
        }
        let remaining = deadline.checked_duration_since(std::time::Instant::now())?;
        let (guard, _) = READ_READY.1.wait_timeout(ready, remaining).ok()?;
        ready = guard;
    }
}

fn now_ms() -> u64 {
    STARTED.get_or_init(std::time::Instant::now).elapsed().as_millis() as u64
}

fn begin_work(label: String) {
    // Only node-thread 0 sets `IN_FLIGHT`. That field is what the window reads to decide whether a *run* is
    // running - so a read being served on another interpreter must not make the UI think a run is in
    // flight, which would disable the composer for a status request.
    let index = node_thread_id();
    if index == 0 {
        if let Ok(mut slot) = IN_FLIGHT.lock() {
            *slot = Some((label.clone(), now_ms()));
        }
    }
    if let Some(slots) = NODE_THREAD_BUSY.get() {
        if let Some(slot) = slots.get(index) {
            if let Ok(mut guard) = slot.lock() {
                *guard = Some((label, now_ms()));
            }
        }
    }
}

fn end_work() {
    let index = node_thread_id();
    // A borrowed lane goes back the moment its run ends (r7c): the borrow is for the run, never for a clock.
    release_borrow(index);
    if index == 0 {
        if let Ok(mut slot) = IN_FLIGHT.lock() {
            *slot = None;
        }
    }
    if let Some(slots) = NODE_THREAD_BUSY.get() {
        if let Some(slot) = slots.get(index) {
            if let Ok(mut guard) = slot.lock() {
                *guard = None;
            }
        }
    }
    if index >= control_floor() { notify_read_ready(); }
}

pub fn beat() {
    let started = STARTED.get_or_init(std::time::Instant::now);
    let now = started.elapsed().as_millis() as u64;
    // The aggregate is the *newest* beat of any node-thread: the node is alive if any interpreter is making
    // progress. Which node-thread is quiet is a per-node-thread question, answered in the health body.
    BEAT_MS.store(now, Ordering::Relaxed);
    if let Some(beats) = NODE_THREAD_BEATS.get() {
        if let Some(slot) = beats.get(node_thread_id()) {
            slot.store(now, Ordering::Relaxed);
        }
    }
}

/// Whether this process is the serving node: it built the run pool, so its service registry and its
/// component supervision are the node's own. A CLI or `WA_SCRIPT` process is not serving, and its
/// empty registry must never be read as "the component is absent".
pub(crate) fn serving() -> bool {
    POOL.get().is_some()
}

/// Proof of life for the duration of a host call that is known to be in progress and
/// known to be bounded.
///
/// The stall detector exists to catch a node-thread that has stopped making progress: an
/// unbounded Lua loop, a provider that accepted the connection and went quiet. A long
/// `exec` is not that - it has a deadline and is killed when the deadline passes - but it
/// beat nothing while it ran, so a node *working correctly* reported `ok:false`,
/// `worker:stalled`, and every reader believed it. The window was the worst of them: its
/// own reads queue behind the run, so `/me` and `/models` timed out and it told the user
/// the node was offline, while the node was running their command. Past the exit threshold
/// the node then killed itself in the middle of that command.
///
/// So: while waiting on something with a deadline, say so. The detector keeps its teeth
/// for the case it was built for - a node-thread stuck with no deadline in sight still stops
/// beating, and still exits.
pub struct Heartbeat {
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl Heartbeat {
    pub fn start() -> Self {
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = stop.clone();
        let owner = node_thread_id();
        std::thread::spawn(move || {
            // Thread-local state does not inherit across spawn. Without this a
            // request on node-thread 1 beats node-thread 0, hiding a real stall and inventing another.
            NODE_THREAD_ID.with(|cell| cell.set(owner));
            while !flag.load(Ordering::Relaxed) {
                beat();
                // Once a second, not once every few: `node-thread` reads "alive" only while the age is
                // under a second, and a five-second tick made a running command look merely "busy"
                // - which the first version of this test caught by measuring a 4.5s age.
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
        });
        beat();
        Self { stop }
    }
}

impl Drop for Heartbeat {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}

/// How long since the last sign of progress, in milliseconds. A process that has not
/// beaten at all is "as old as the process", which is not a stall.
pub(crate) fn beat_age_ms() -> u64 {
    let started = match STARTED.get() {
        Some(started) => started,
        None => return 0,
    };
    let now = started.elapsed().as_millis() as u64;
    now.saturating_sub(BEAT_MS.load(Ordering::Relaxed))
}

fn env_seconds(name: &str, fallback: u64) -> u64 {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(fallback)
}

/// How long a request may sit behind a node-thread that has shown no progress before it is
/// told so instead of waiting. Long enough that a slow run is not mistaken for a
/// wedge; short enough that a client is not left holding an open socket for minutes.
/// Exit only when *every* node-thread that is running is stalled: a wedged lane must not take the healthy
/// ones with it, and with a single interpreter this is exactly the old behaviour. Idle node-threads beat
/// every 100 ms, so only a node-thread that stopped reporting can age this far.
fn exit_if_every_node_thread_stalled() {
    let live=live_node_thread_ids();
    let all_stalled = !live.is_empty() && live.iter()
        .all(|index| node_thread_age_ms(*index) >= stall_exit_seconds() * 1000);
    if stall_exit_seconds() > 0 && all_stalled {
        eprintln!(
            "[serve] every node-thread has been stalled for {}s: exiting so the service manager can restart the node",
            stall_exit_seconds()
        );
        std::process::exit(3);
    }
}

/// The same check on a timer. It used to run only when a non-static request reached a stalled node-thread,
/// and `/health` (the only thing a watcher sends) is answered before that point - so a wedged node that
/// nobody else talked to answered `ok:false` forever and was never restarted.
fn spawn_stall_watchdog() {
    std::thread::spawn(|| loop {
        std::thread::sleep(std::time::Duration::from_secs(15));
        exit_if_every_node_thread_stalled();
    });
}

fn stall_seconds() -> u64 {
    env_seconds("WASM_AGENT_WORKER_STALL_SECONDS", 120)
}

/// Past this, the node stops being a node: exit so the service manager restarts it. A
/// stalled run is already lost - the provider connection is not coming back - and a
/// fresh process beats a wedged one that answers /health.
fn stall_exit_seconds() -> u64 {
    env_seconds("WASM_AGENT_WORKER_STALL_EXIT_SECONDS", 900)
}

/// The sentinel's own record of every request it has been asked to perform: queued, held (and why),
/// running (and which step), done, or failed. The watcher writes one small file per request; this reads
/// them so the window can show the queue and its failures instead of the operator having to read
/// sentinel.log. Reading is the node's job here because /health is the one endpoint every client polls.
/// WHAT THIS NODE IS INSTALLED FROM, AND WHO IS SUPERVISING IT (installer-refuses-a-target, item 4 - 25/11).
///
/// Two facts an operator cannot get from anywhere else, each the shape of a measured incident:
///   * `runtime_worktree.txt` names the tree the node runs from (written at install time). On 24/11 it named a path
///     that no longer existed and nothing said so - the node answered /health, drew a prompt and could not update.
///   * the supervisor is only watching THIS node when its own record names this home and its pid is alive. That same
///     night the live unit was rewritten to a scratch binary and port, so the live node had NO supervisor for 38
///     minutes while every endpoint it served looked healthy.
///
/// `known: false` is a named answer here too: a missing record is not "no supervisor", it is "nobody can say".
fn install_health() -> serde_json::Value {
    let home = wa_host_support::paths::resolve_home();
    let home_path = std::path::Path::new(&home);
    // The install directory: `WA_INSTALL_DIR` when an installer named one, else the platform default this node
    // writes its records to (`<home>/.local/bin` on unix). Read, never invented.
    let install = std::env::var("WA_INSTALL_DIR").ok().filter(|v| !v.is_empty())
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| home_path.join(".local").join("bin"));
    let worktree_file = install.join("runtime-worktree.txt");
    let worktree = std::fs::read_to_string(&worktree_file).ok().map(|text| text.trim().to_string()).filter(|t| !t.is_empty());
    let (worktree_state, worktree_exists) = match worktree.as_deref() {
        None => ("no_record", false),
        Some(path) if std::path::Path::new(path).exists() => ("ok", true),
        Some(_) => ("missing", false),
    };
    let sentinel_record = home_path.join(".wasm-agent").join("sentinel").join("node.json");
    let (supervisor_state, supervisor_pid) = match std::fs::read_to_string(&sentinel_record)
        .ok()
        .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
    {
        None => ("unknown", None),
        Some(record) => {
            let recorded_home = record.get("home").and_then(|v| v.as_str()).unwrap_or("");
            let pid = record.get("pid").and_then(|v| v.as_u64()).unwrap_or(0);
            let alive = pid > 0 && std::path::Path::new(&format!("/proc/{pid}")).exists();
            let state = if recorded_home != home { "watching_another_home" } else if alive { "watching" } else { "stale_record" };
            (state, Some(pid))
        }
    };
    serde_json::json!({
        "install_dir": install.display().to_string(),
        "runtime_worktree": worktree,
        "runtime_worktree_state": worktree_state,
        "runtime_worktree_exists": worktree_exists,
        "supervisor": supervisor_state,
        "supervisor_pid": supervisor_pid,
        "known": true,
    })
}

fn sentinel_queue_health() -> serde_json::Value {
    fn text(value: Option<&serde_json::Value>) -> String {
        value.and_then(|v| v.as_str()).unwrap_or("").chars().take(240).collect()
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let dir = std::path::Path::new(&wa_host_support::paths::resolve_home()).join(".wasm-agent/sentinel/queue");
    let mut entries: Vec<serde_json::Value> = Vec::new();
    if let Ok(read) = std::fs::read_dir(&dir) {
        for entry in read.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") { continue; }
            let Ok(bytes) = std::fs::read(&path) else { continue };
            let Ok(record) = serde_json::from_slice::<serde_json::Value>(&bytes) else { continue };
            let state = text(record.get("state"));
            let updated_at = record.get("updated_at").and_then(|v| v.as_u64()).unwrap_or(0);
            let age = now.saturating_sub(updated_at);
            // Active requests are always shown. A failure is evidence and stays for a week; a completed
            // request is only news for an hour, so an old queue cannot grow into the whole panel.
            let keep = match state.as_str() {
                "queued" | "waiting" | "running" => true,
                "failed" => age < 7 * 86_400,
                _ => age < 3_600,
            };
            if !keep { continue; }
            entries.push(serde_json::json!({
                "id": text(record.get("id")),
                "verb": text(record.get("verb")),
                "state": state,
                "phase": text(record.get("phase")),
                "detail": text(record.get("detail")),
                "reason": text(record.get("reason")),
                "queued_at": record.get("queued_at").and_then(|v| v.as_u64()),
                "updated_at": updated_at,
                "age_seconds": age,
            }));
        }
    }
    // Active first (oldest first, so queue order is the reading order), then failures, then the rest.
    let rank = |state: &str| match state { "running" => 0, "waiting" => 1, "queued" => 2, "failed" => 3, _ => 4 };
    entries.sort_by(|a, b| {
        let (ra, rb) = (rank(a["state"].as_str().unwrap_or("")), rank(b["state"].as_str().unwrap_or("")));
        ra.cmp(&rb)
            .then_with(|| a["queued_at"].as_u64().unwrap_or(0).cmp(&b["queued_at"].as_u64().unwrap_or(0)))
            .then_with(|| b["updated_at"].as_u64().unwrap_or(0).cmp(&a["updated_at"].as_u64().unwrap_or(0)))
    });
    let active = entries.iter().filter(|e| matches!(e["state"].as_str(), Some("queued" | "waiting" | "running"))).count();
    let failed = entries.iter().filter(|e| e["state"].as_str() == Some("failed")).count();
    let newest = entries.iter().filter_map(|e| e["updated_at"].as_u64()).max().unwrap_or(0);
    // A watcher that died stops updating these files; a queue that claims to be active and has not moved
    // in three minutes is a fact about the watcher, not about the request.
    let stale = active > 0 && newest > 0 && now.saturating_sub(newest) > 180;
    let mut shown: Vec<serde_json::Value> = entries.into_iter().take(12).collect();
    let mut position = 0;
    for entry in shown.iter_mut() {
        if matches!(entry["state"].as_str(), Some("queued" | "waiting" | "running")) {
            position += 1;
            entry["position"] = serde_json::json!(position);
        }
    }
    serde_json::json!({"active": active, "failed": failed, "stale": stale, "updated_at": newest, "requests": shown})
}

/// The honest health body. `ok` is false when the interpreter has stopped reporting,
/// which is the one thing this endpoint is uniquely placed to say.
/// `/compact` is idle-only maintenance. The Lua handler can only see the agent object owned by its
/// own node-thread, so a request handled on another thread saw no active run and could summarize
/// under a live turn. The scheduler is node-wide; only queued/running runs block compaction, and a
/// queued/running subagent is a live agent of the same node, so it blocks too.
fn compact_blocks_on(state: scheduler::RunState) -> bool {
    matches!(state, scheduler::RunState::Queued | scheduler::RunState::Running)
}

/// The established refusal body. `onStale` reads `ok:false` as "not now", not as a transport error.
const COMPACT_BUSY_BODY: &[u8] = b"{\"ok\":false,\"error\":\"node_busy\"}";

/// The idle-only decision, as a pure function of node-wide state: `Some` is the complete reply,
/// meaning no session was selected and no model was called; `None` means the existing handler may
/// run. The listener path and the dequeue recheck both call this, so they cannot disagree.
fn compact_admission(busy: bool) -> Option<Reply> {
    busy.then(|| (200, "application/json", COMPACT_BUSY_BODY.to_vec()))
}

/// Subagents are deliberately excluded: compaction only ever selects the latest main session,
/// and a working child is not a reason to leave that session above 40%.
fn compact_busy_from(runs: &[(String, u64, scheduler::RunState)]) -> bool {
    runs.iter().any(|(_, _, state)| compact_blocks_on(*state))
}

fn compact_is_busy() -> bool {
    let runs = scheduler::global().map(|scheduler| scheduler.run_ids()).unwrap_or_default();
    compact_busy_from(&runs)
}

/// Take the maintenance gate for a run admission. If a compaction owns it, wait for the
/// compaction to finish rather than starting a run under it.
fn compact_gate_for_run(deadline: std::time::Instant) -> Option<std::sync::MutexGuard<'static, ()>> {
    loop {
        let guard = match COMPACT_GATE.lock() {
            Ok(guard) => guard,
            Err(poison) => poison.into_inner(),
        };
        if !COMPACT_ACTIVE.load(Ordering::SeqCst) {
            return Some(guard);
        }
        drop(guard);
        if std::time::Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

/// The reservation itself, with the gate already held: `COMPACT_ACTIVE` is "one idle compaction at a
/// time" across node-threads, and `compact_is_busy` is "none while a run is queued or running".
fn compact_reserve() -> bool {
    if COMPACT_ACTIVE.load(Ordering::SeqCst) || compact_is_busy() {
        return false;
    }
    COMPACT_ACTIVE.store(true, Ordering::SeqCst);
    true
}

/// Reserve compaction while holding the same gate a run admission takes. A run cannot begin
/// between the busy check and the reservation; a later run waits for `compact_end`.
fn compact_begin() -> bool {
    let _guard = match COMPACT_GATE.lock() {
        Ok(guard) => guard,
        Err(poison) => poison.into_inner(),
    };
    compact_reserve()
}

/// The same reservation, refusing instead of waiting when another compaction owns the gate: the settle
/// retry below is an attempt, not a queue entry.
fn compact_try_begin() -> bool {
    let _guard = match COMPACT_GATE.try_lock() {
        Ok(guard) => guard,
        Err(_) => return false,
    };
    compact_reserve()
}

fn compact_end() {
    COMPACT_ACTIVE.store(false, Ordering::SeqCst);
}

/// The settle retry (compact-not-while-pending, 22/11). A code-mode handle that settles, a self-wake
/// that fires and a child run that comes back all reach the node as a background completion run, and
/// none of those is a `/chat` run: none of them emits `node.run_finished`, so the idle compaction that
/// the same work had refused was never asked again, and a session could sit above 40% until the person
/// typed again. This is the ask, made where the work settled.
///
/// It takes the maintenance gate `/compact` takes, so the route's invariants hold here too: one idle
/// compaction at a time, and none while a run is queued or running node-wide. It does not WAIT for the
/// gate - it is an attempt, and a node-thread that blocked here would be unavailable for the next
/// request for as long as somebody else's summary takes; a settle that loses that race is retried by
/// the next one. The decision is Lua's (`wa_idle_settled`, lua/core/server.lua), which refuses by name
/// while that session still holds a handle, a wake, a child run or a park, so a session that hands back
/// more work is left alone. Nothing is remembered either way.
fn settle_idle_compaction(lua: &Core, session: &str) {
    if session.is_empty() { return; }
    if !compact_try_begin() { return; }
    let body = serde_json::json!({"session_id": session}).to_string();
    match lua.call_string("wa_idle_settled", &[&body]) {
        Ok(answer) => {
            // The two answers an operator can act on are logged: a compaction that ran, and a refusal
            // by name. "Nothing to do at this size" is the ordinary answer and would be noise once per
            // settled handle.
            let value: serde_json::Value = serde_json::from_str(&answer).unwrap_or(serde_json::Value::Null);
            if value["error"].as_str().is_some() || value["compacted"].as_bool() == Some(true) {
                eprintln!("[serve] idle compaction after settle: {answer}");
            }
        }
        Err(error) => eprintln!("[serve] idle compaction after settle failed: {error}"),
    }
    compact_end();
}

/// A main run finished. The Sentinel job `on-stale` is event-triggered on this topic; it checks
/// /health, then posts /compact once for the session in this payload - the session that finished,
/// which is not necessarily the node's newest main session. Subagent runs are not emitted here.
fn emit_run_finished(session: &str, run_id: u64) {
    let home = wa_host_support::paths::resolve_home();
    let store = wa_jobs::Store::new(
        std::path::Path::new(&home).join(".wasm-agent").join("sentinel").join("jobs.db"),
    );
    let now = (now_ms() / 1000) as i64;
    let payload = serde_json::json!({"session": session, "run_id": run_id, "at": now});
    if let Err(error) = store.emit("node.run_finished", &format!("run-{run_id}"), &payload, now) {
        eprintln!("[serve] run-finished event failed: {error}");
    }
}

/// Which Lua core this node runs, and what the agent-core instance pool has done (docs/KERNEL.md,
/// "A2.4"). `mode` is always present so a client never has to infer it; the pool numbers are present
/// only when the component core is in use, because a native node has no pool to report.
/// Store what one placement tick answered about the node's own wakes (`{"wakes": {...}}`).
///
/// An answer this process cannot read is reported by NAME rather than dropped: a fact nobody can read is not a
/// fact that says the loop is healthy ("unknown is not yes"), and the tick's own raise below is the same rule.
fn publish_wakes(answer: &str) {
    let facts = serde_json::from_str::<serde_json::Value>(answer)
        .ok()
        .and_then(|value| value.get("wakes").cloned())
        .filter(|value| value.is_object());
    let value = match facts {
        Some(facts) => facts,
        None => serde_json::json!({
            "known": false,
            "reason": "wake_facts_unreadable",
            "note": "the placement tick answered without wake facts",
            "answer": answer.chars().take(200).collect::<String>(),
        }),
    };
    if let Ok(mut slot) = WAKES.lock() { *slot = Some((value, now_ms())); }
}

/// The same, for a tick call that did not return at all: the Lua entry raised or the bridge refused it.
fn publish_wakes_failed(error: &str) {
    let value = serde_json::json!({
        "known": false,
        "reason": "tick_call_failed",
        "error": error.chars().take(200).collect::<String>(),
    });
    if let Ok(mut slot) = WAKES.lock() { *slot = Some((value, now_ms())); }
}

/// `/health`'s `wakes`: the last tick's facts, plus how long ago they were published. `published_age_ms` is the
/// age of the ANSWER, not of the loop - a tick that stopped running leaves the last facts in place, and this is
/// the number that grows while nothing republishes them.
fn wakes_health() -> serde_json::Value {
    let published = WAKES.lock().ok().and_then(|slot| slot.clone());
    match published {
        Some((mut facts, at)) => {
            if let Some(object) = facts.as_object_mut() {
                object.insert("published_age_ms".into(), serde_json::json!(now_ms().saturating_sub(at)));
            }
            facts
        }
        None => serde_json::json!({
            "known": false,
            "reason": "wakes_not_reported_yet",
            "note": "no placement tick has published wake facts since this node started",
        }),
    }
}

fn core_health() -> serde_json::Value {
    let pool = POOL.get();
    let bridge = pool.and_then(|pool| pool.bridge);
    let mode = if bridge.is_some() { "component" } else { "native" };
    match bridge {
        None => serde_json::json!({ "mode": mode }),
        Some(bridge) => {
            let stats = bridge.stats();
            serde_json::json!({
                "mode": mode,
                "compiled_from": bridge.compiled_from(),
                "opened_ms": bridge.opened_ms(),
                "instances": stats.created,
                "idle": stats.idle,
                "leased": stats.leased,
                "peak_leased": stats.peak_leased,
                "acquisitions": stats.acquisitions,
                "reuses": stats.reuses,
                "exhausted": stats.exhausted,
                "runs": stats.runs,
                "calls": bridge.calls(),
                // Items that paid the guest's Lua boot: with one `lua_State` per node thread this is
                // the number of node threads that ran, not the number of requests.
                "boots": bridge.boots(),
                "failures": bridge.failures(),
                "guest_run_ms": bridge.run_ms(),
                // A2.5: what the pooling allocator reserves for this node (address space, not RSS),
                // and the guest-CPU budget one work item gets before the pool gives up on it.
                "reservation_bytes": bridge.reservation_bytes(),
                "run_deadline_ms": bridge.run_deadline().as_millis() as u64,
                "deadlines": stats.deadlines,
            })
        }
    }
}

#[cfg(test)]
mod execution_path_tests {
    /// r7c (Fable, 24/11): a lane held ten minutes with a LIVE BEAT is busy, not stalled. Stalled is the wedged case
    /// - a dead beat - and painting a working node red would make every long turn look like a dead node.
    #[test]
    fn a_lane_held_ten_minutes_with_a_live_beat_is_busy_not_stalled() {
        // Live beat (age 200 ms), label held ten minutes: BUSY, with held_seconds, never stalled.
        assert_eq!(super::lane_state(200, Some(600_000), 30, 120, None), "busy", "ten minutes of work with a live beat is busy");
        assert_eq!(super::lane_state(200, None, 30, 120, None), "alive");
        assert_eq!(super::lane_state(5_000, Some(1_000), 30, 120, None), "busy");
        // A dead beat past the stall bound is the wedged case, whatever the label says.
        assert_eq!(super::lane_state(31_000, Some(600_000), 30, 120, None), "stalled");
        // r8b item 5: the SAME dead beat, with an operation of this lane's own still running, is waiting - the
        // measured 1382 shape (a turn polling its own 3-minute operation every ~5 minutes never beat between polls).
        assert_eq!(super::lane_state(31_000, Some(600_000), 30, 120, Some("op-1-2-3")), "waiting",
            "a lane waiting on its own operation is not wedged");
        assert_eq!(super::lane_state(86_400_000, None, 30, 120, Some("op-1-2-3")), "waiting", "a day of waiting is still waiting");
        // ...and the operation must be the LANE's own: a lane whose conversation owns nothing is still stalled.
        assert_eq!(super::lane_state(31_000, None, 30, 120, None), "stalled");
        let ops = vec![serde_json::json!({"operation_id": "op-own", "session": "s-1", "owner": "run:7"}),
                       serde_json::json!({"operation_id": "op-other", "session": "s-2", "owner": "run:8"}),
                       serde_json::json!({"operation_id": "op-session", "session": "s-3", "owner": "session"})];
        // THE RUN THE LANE IS EXECUTING IS THE IDENTITY (measured: a turn's operation answers owner "run:1" and a
        // session that is the run's own scope, not the conversation).
        assert_eq!(super::waiting_op_for_run(&ops, 7, ""), Some(("op-own".to_string(), false)));
        assert_eq!(super::waiting_op_for_run(&ops, 9, ""), None, "another run's operation is not this lane's");
        // AN OVERDUE OPERATION IS NOT PROOF OF LIFE (r8b 5b): the id is still reported (so /health can say what
        // the lane is stuck behind) with `true`, and the caller passes None to lane_state, which is "stalled".
        let overdue = vec![serde_json::json!({"operation_id": "op-late", "session": "s-4", "owner": "run:11",
            "overdue": true})];
        assert_eq!(super::waiting_op_for_run(&overdue, 11, ""), Some(("op-late".to_string(), true)));
        assert_eq!(super::lane_state(31_000, None, 30, 120, None), "stalled",
            "a lane waiting on an OVERDUE operation is stalled: the operation is not proof of life");
        // The session is the fallback for an operation adopted outside a run.
        assert_eq!(super::waiting_op_for_run(&ops, 0, "s-3"), Some(("op-session".to_string(), false)));
        // ...and ONLY for a lane with no run: a lane that knows its run is answered by that run alone, or it is
        // not waiting at all. (Run 9 owns nothing; session s-3 has an operation; the answer must be None.)
        assert_eq!(super::waiting_op_for_run(&ops, 9, "s-3"), None,
            "a lane with a run id does not inherit another turn's operation through the conversation");
        assert_eq!(super::waiting_op_for_run(&ops, 0, "s-9"), None, "another conversation's operation is not this lane's");
        assert_eq!(super::waiting_op_for_run(&ops, 0, ""), None, "no run and no conversation: nothing to wait on");
    }

    /// r7c (Fable, 24/11): one background lane is not a pool. With a reserve of two lanes, exactly one may be lent
    /// to background work, so a person's next run always finds a lane of its own; with a reserve of one, nothing is
    /// lent, because lending it would leave the person with no lane at all.
    #[test]
    fn background_borrows_at_most_one_reserve_lane() {
        assert_eq!(super::borrowable_for(1), 0, "a single reserve lane is never lent");
        assert_eq!(super::borrowable_for(2), 1, "two reserve lanes: one may be lent");
        assert_eq!(super::borrowable_for(4), 1, "more reserve lanes still lend only one");
        assert!(super::completion_wait_bound_seconds() > 0, "the wait bound is a real number of seconds");
    }

    /// r7c (24/11): the beat says the loop is turning, not that the work advances. MEASURED live: one lane sat
    /// 29 minutes inside a completion while its label never changed, /health called it busy, and placement kept
    /// offering it. Progress is the test, and this is the rule - pure, because the busy table is process-wide and
    /// other tests in this binary write it.
    #[test]
    fn a_lane_that_beats_but_does_not_progress_is_stalled() {
        assert!(super::held_past_bound(600_000, 120), "a label held ten minutes is a stall");
        assert!(super::held_past_bound(120_000, 120), "the bound itself counts");
        assert!(!super::held_past_bound(119_999, 120), "a second short of it is still work");
        assert!(!super::held_past_bound(0, 120), "a label taken this instant is busy, not stalled");
        assert!(super::node_stall_seconds() > 0, "the bound is a real number of seconds");
    }

}

fn health_body(session: &str) -> Vec<u8> { health_body_for(session, session.is_empty(), "") }

/// The body for the view the caller is entitled to (session isolation, item 6 round 4). `node_wide` and
/// `owner` come from the CREDENTIAL, decided in Lua; the query string is a wish, not an identity.
fn health_body_for(session: &str, node_wide: bool, owner: &str) -> Vec<u8> {
    // The aggregate answers one question: *can this node do work?* Work happens on node-thread 0 - runs and
    // every route that changes something - so the aggregate is node-thread 0's age, and a wedged run node-thread is
    // still reported as the node being stalled even while a read node-thread answers reads. Which lane is wedged
    // is a per-node-thread question, answered by the array below.
    // Two views of the same facts (session isolation, finding 9): `operations` is what the CALLER may
    // see - the caller's own session when one is named, the whole node when none is (the sentinel's
    // supervisor question) - and `operations_elsewhere` is a count of the rest. `operation_overdue` is
    // asked node-wide, because a wedged operation is the node's problem whoever owns it.
    let operations = crate::operations::health();
    let operation_overdue = operations.as_array().is_some_and(|items|items.iter().any(|s|s["overdue"]==true));
    let scope = crate::operations::health_scope_for(session, node_wide, owner);
    let operations = scope["operations"].clone();
    let age_ms = live_node_thread_ids().into_iter().map(node_thread_age_ms).max().unwrap_or(0);
    // THE AGGREGATE IS DERIVED FROM THE LANES (r8b item 5), further down, once each lane has answered: "stalled"
    // is a claim about a lane (no beat AND no pending operation of its own), and an overdue operation is its own
    // fact (`operation_overdue`) - it is not this node being wedged. The list is read once here for every lane.
    let lane_operations = crate::operations::health().as_array().cloned().unwrap_or_default();
    let mut current = IN_FLIGHT.lock().ok().and_then(|slot| {
        slot.as_ref().map(|(label, started)| {
            // `session` is the conversation this run is writing, so a window can tell whether
            // the in-flight run is *its* run or another conversation's. Without it the page had
            // only "some chat run is active" and disabled its own composer for someone else's run.
            serde_json::json!({
                "label": label,
                "ms": now_ms().saturating_sub(*started),
                "session": node_thread_session(0),
                "run_id": node_thread_run_id(0),
                "run_key": node_thread_run_id(0).map(|id|id.to_string()),
            })
        })
    });
    // Per-node-thread detail, so "which one is busy, and with what" is answerable without reading a log. The
    // aggregate fields above are kept exactly as they were: the window and the sentinel read them, and a
    // new field must not move an old one.
    // WHO is queued, beside HOW MANY (`queue` above keeps its meaning and its readers). A deploy held behind
    // these is now told which conversations to ask to pause, instead of `10 turn(s)`.
    let pending = pending_snapshot();
    let mut queued_by_thread: std::collections::HashMap<usize, usize> = std::collections::HashMap::new();
    for entry in &pending { *queued_by_thread.entry(entry.node_thread).or_insert(0) += 1; }
    let queue_sessions = queue_sessions_health(&pending);
    let mut node_threads = Vec::new();
    if let Some(pool) = POOL.get() {
        if let Ok(slots) = pool.slots.lock() {
            for (index, slot) in slots.iter().enumerate() {
                if slot.is_none() {
                    continue;
                }
                let age = node_thread_age_ms(index);
                let busy = NODE_THREAD_BUSY
                    .get()
                    .and_then(|slots| slots.get(index))
                    .and_then(|slot| slot.lock().ok().and_then(|guard| guard.clone()));
                let run = busy.as_ref().is_some_and(|(label, _)| label.starts_with("POST /chat"));
                let lane_waiting_op = waiting_op_for_run(&lane_operations, node_thread_run_id(index).unwrap_or(0),
                    node_thread_session(index).as_deref().unwrap_or(""));
                // Only a LIVE operation keeps the lane out of "stalled"; an overdue one is named in
                // `waiting_operation` (so a reader sees what it is stuck behind) and flagged
                // `waiting_operation_overdue`, and the state says "stalled" - both facts, not one.
                let lane_overdue = lane_waiting_op.as_ref().map(|(_, overdue)| *overdue).unwrap_or(false);
                let lane_waiting: Option<String> = lane_waiting_op.map(|(id, _)| id);
                let lane_live_wait = if lane_overdue { None } else { lane_waiting.as_deref() };
                if current.is_none() && run {
                    if let Some((label, started)) = &busy {
                        current = Some(serde_json::json!({"label":label,"ms":now_ms().saturating_sub(*started),"node_thread_id":index,"session":node_thread_session(index),"run_id":node_thread_run_id(index),"run_key":node_thread_run_id(index).map(|id|id.to_string())}));
                    }
                }
                node_threads.push(serde_json::json!({
                    "id": index,
                    "queued": queued_by_thread.get(&index).copied().unwrap_or(0),
                    "role": if index < control_floor() { "runs" } else { "reads" },
                    "session": node_thread_session(index),
                    "run_id": node_thread_run_id(index),
                    "run_key": node_thread_run_id(index).map(|id|id.to_string()),
                    // A LANE THAT BEATS BUT DOES NOT PROGRESS IS STALLED (r7c, 24/11): the beat only says the loop
                    // is turning. Measured: one lane sat 29 minutes inside `wa_completion_run` with a fresh beat
                    // and a "child completion" label, and /health called it busy the whole time. `stalled` names
                    // it, with the label, the session and how long it has been held, so it is not invisible again.
                    "state": lane_state(age, node_thread_busy_for_ms(index), stall_seconds(), node_stall_seconds(),
                        lane_live_wait),
                    // An operation past its own deadline is a fact the state does not hide: the lane is stalled AND
                    // this is what it is stuck behind.
                    "waiting_operation_overdue": lane_overdue,
                    // WHICH OPERATION THIS LANE IS WAITING ON (r8b item 5): the id, so "is it alive?" is answered by
                    // the operation's own state and a reader never has to guess from a beat that only comes on polls.
                    "waiting_operation": lane_waiting,
                    "held_seconds": node_thread_busy_for_ms(index).map(|held| held / 1000),
                    "held_past_bound": node_thread_is_stalled(index),
                    "held_bound_seconds": node_stall_seconds(),
                    "borrowed": borrowed_reserve(index),
                    "age_ms": age,
                    "busy_ms": busy.as_ref().map(|(_, started)| now_ms().saturating_sub(*started)),
                    "label": busy.as_ref().map(|(label, _)| label.clone()),
                }));
            }
        }
    }
    // Local subagent runtime. Computed here rather than inside the macro so the strict counts are a
    // plain value. Never contains a prompt or a credential.
    let journal_failed = scheduler::global().map(|s| s.journal_failed()).unwrap_or(false);
    let subagent_health = crate::subagents::health();
    let subagent_queued = subagent_health.get("queued").and_then(|value| value.as_u64()).unwrap_or(0);
    let subagent_running = subagent_health.get("running").and_then(|value| value.as_u64()).unwrap_or(0);
    // `active == queued + running`, from the runtime's own counts; a runtime that only names
    // `active_count` is still read correctly.
    let subagent_active = subagent_health
        .get("active")
        .and_then(|value| value.as_u64())
        .or_else(|| subagent_health.get("active_count").and_then(|value| value.as_u64()))
        .unwrap_or(subagent_queued + subagent_running);
    // A CHILD THAT PAUSED FOR AN INSTALL IS NOT WORK IN FLIGHT (24/11): it let go at its own step boundary and
    // is owed a resume, so it must not keep `node_state` busy behind a deploy that is waiting for exactly that
    // idle moment. `paused` is the count of them, and `active` keeps its meaning (queued + running).
    let subagent_paused = subagent_health.get("paused").and_then(|value| value.as_u64()).unwrap_or(0);
    let subagent_counts = serde_json::json!({
        "queued": subagent_queued,
        "running": subagent_running,
        "active": subagent_active,
        "paused": subagent_paused,
    });
    // ONE derived answer to "is this node working?", computed from THIS snapshot and published, so no
    // consumer re-derives it from separate reads. scripts/upgrade.sh did exactly that - four string
    // matches that could each pass while another field was busy - and on 2026-10-22 it read "idle" with a
    // turn in flight and stopped the node under it ("lost the local node mid-run"). The sentinel's onStale
    // event reads this same field, so the upgrade gate and the event agree by construction.
    let deploy_state_value = (|| -> Option<serde_json::Value> {
        let exe = std::env::current_exe().ok()?;
        let text = std::fs::read_to_string(exe.parent()?.join("deploy-state.json")).ok()?;
        serde_json::from_str(&text).ok()
    })();
    // A marker left by an installer that died must not freeze this node's state forever: measured
    // 2026-10-22, an install wrote `upgrading` and then waited for the node to go idle - while this very
    // field told the gate it was upgrading, so idle never came and the window showed a bar that never
    // moved. The phase record is authoritative only while it is recent.
    let deploy_state_fresh = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|dir| dir.join("deploy-state.json")))
        .and_then(|path| std::fs::metadata(path).ok())
        .and_then(|meta| meta.modified().ok())
        .and_then(|mtime| mtime.elapsed().ok())
        .map(|age| age.as_secs() < 900)
        .unwrap_or(false);
    let installing = deploy_state_value
        .as_ref()
        .and_then(|value| value.get("state"))
        .and_then(|value| value.as_str())
        == Some("upgrading")
        && deploy_state_fresh;
    // THE AGGREGATE, FROM THE LANES (r8b item 5): one wedged lane is the node being stalled, and a lane waiting
    // on its own operation is not wedged. With no lane to ask (no pool), the oldest beat answers as it always did.
    let stalled = if node_threads.is_empty() {
        age_ms >= stall_seconds() * 1000
    } else {
        node_threads.iter().any(|thread| thread.get("state").and_then(|value| value.as_str()) == Some("stalled"))
    };
    let state = if stalled { "stalled" } else if age_ms < 1000 { "alive" } else { "busy" };
    let waiting_operation = node_threads
        .iter()
        .find_map(|thread| thread.get("waiting_operation").and_then(|value| value.as_str()).map(str::to_string));
    let busy_threads = node_threads
        .iter()
        .filter(|thread| thread.get("label").map(|label| !label.is_null()).unwrap_or(false))
        .count();
    let queued_now = QUEUED.load(Ordering::Relaxed);
    let node_state = if installing {
        serde_json::json!({"state": "upgrading"})
    } else if busy_threads > 0 || subagent_running > 0 || subagent_queued > 0 || queued_now > 0 {
        serde_json::json!({
            "state": "busy",
            "busy_threads": busy_threads,
            "subagents_running": subagent_running,
            "subagents_queued": subagent_queued,
            "queue": queued_now,
        })
    } else {
        serde_json::json!({
            "state": "idle",
            "busy_threads": 0,
            "subagents_running": 0,
            "subagents_queued": 0,
            "queue": 0,
        })
    };
    // Built with serde_json rather than a hand-escaped format string: the escaping
    // is exactly the kind of thing that silently produces invalid JSON, and this is
    // the one endpoint that must never be the thing that lies.
    let codemode_assets = crate::quickjs::asset_status();
    let codemode_ready = codemode_assets["embedded"].as_bool().unwrap_or(false);
    // An external override is a deliberate operator act; name it here so "ready" is not read as "the
    // embedded bytes are in use" when they are not.
    let codemode_override = std::env::var("WASM_AGENT_CODEMODE_ASSETS").ok().filter(|value| !value.is_empty());
    serde_json::json!({
        // Versioned execution surface: a client that sees schema 1 may rely on the fields below
        // (`subagents`, `runs`, `run_ids`, `current`, `queue`, `node_threads`) existing. A client that does
        // not see it must fall back to the legacy fields explicitly.
        // The one name for these bytes (wa-host's build_info, stated at boot), so a watcher, the window
        // and wa --version read the same identity instead of three guesses at a version.
        // THE INSTALL'S NAME, READ NOW (fonts-install item 4). A process is started by an upgrade a couple of
        // seconds BEFORE that upgrade writes installed.txt, so the boot label named the release this node had
        // replaced - on the 21/11 canary, serve 10:19:13, record 10:19:15, health "node-7ddbfa98036a" while the
        // bytes were node-bfad4f8fbe59. Read per request, the record that lands two seconds later is what this
        // answers from, without a restart. A node whose binary registered no recipe answers its boot label, which
        // is what this field always was.
        "build": crate::host::live_build_label(),
        "execution_schema": 1,
        "ok": !stalled && !journal_failed,
        // A node whose run journal refused a write refuses runs too; say so where a watcher looks.
        "run_journal_failed": journal_failed,
        // The node's aggregate execution state (alive/busy/stalled) - not a thread and not a subagent.
        // It keeps its old name because `scripts/upgrade.sh` reads it as the progress signal while
        // waiting for an idle node, and that script also has to read *older* nodes: renaming the key is
        // a coordinated change, not this one (see the report).
        "worker": state,
        // The operation the node's run lane is waiting on, if any (r8b item 5): the id, so a supervisor, a window
        // and a supervisor's log can say "waiting on op-<id>" instead of reading a poll gap as a dead lane.
        "waiting_operation": waiting_operation,
        "stalled_ms": age_ms,
        "queue": QUEUED.load(Ordering::Relaxed),
        // The same count, itemised: one entry per run admitted and not started (empty when the node is
        // keeping up). `queue` is the number every existing reader already trusts; this is who it is.
        "queue_sessions": queue_sessions,
        "read_admission": {
            "waiting": READ_WAITING.load(Ordering::Relaxed),
            "queue_depth": read_queue_depth(),
            "timeout_ms": read_admission_ms(),
        },
        // The bound a `bash`/`shell` call is given, so a client can show an in-flight tool's age
        // against its deadline (`bash · 42s of 300s`) without waiting for the tool event to carry it.
        // Same number `host.exec_timeout()` reports, from the one place the host enforces it.
        "exec_timeout_seconds": crate::host::exec_timeout_seconds(),
        // What a component's own I/O had to refuse: a websocket connection this process closed because
        // a frame queue reached its bound (`service_kernel`'s `WS_INBOUND_*`/`WS_OUTBOUND_FRAMES`) is
        // the one buffer a peer's burst can fill, and a close is invisible to `/health` unless it is
        // counted here. It is a fact about the process, like `queue`, not about this run.
        "component_io": {
            "ws_bound_closes": wa_kernel_runtime::service_io::ws_bound_closes(),
        },
        "operations": operations,
        // Whose operations those are, and how many others are running: a count, no ids (finding 9).
        "operations_scope": scope["operations_scope"],
        "operations_elsewhere": scope["operations_elsewhere"],
        "operation_overdue": operation_overdue,
        "current": current,
        "node_threads_count": node_thread_count(),
        "node_threads": node_threads.clone(),
        // `workers` is the pre-rename spelling of `node_threads`, kept for the one consumer this rename
        // cannot reach: the installed supervisor. `rust/wa-sentinel`'s `activity_of` requires `workers`
        // and reads an absent or malformed one as *ambiguous*, which its graceful maintenance treats as
        // busy - so a `wa-sentinel.exe` built before this change would never see the node as idle again.
        // The key can go once the sentinel reads `node_threads`.
        "workers": node_threads,
        // Admission state: every conversation currently owned, the node-thread holding it, its lane and how
        // many runs are pending behind it. This is what makes "one writer per conversation" and the
        // lane bounds observable from outside the process rather than only from a log.
        "runs": scheduler::global().map(|scheduler| {
            scheduler.snapshot().into_iter().map(|(conversation, node_thread, class, pending)| {
                serde_json::json!({
                    "conversation": conversation,
                    "node_thread": node_thread,
                    "class": if class == scheduler::RunClass::Background { "background" } else { "interactive" },
                    "pending": pending,
                })
            }).collect::<Vec<_>>()
        }),
        "run_limits": scheduler::global().map(|scheduler| {
            let config = scheduler.config();
            serde_json::json!({
                "session_queue_depth": config.session_queue_depth,
                "background_max": config.background_max,
                "background_backlog": config.background_backlog,
                "interactive_reserve": interactive_reserve(),
                "control_node_threads": control_node_threads(),
            })
        }),
        // The admitted run ids, by conversation and state, so a client can show and poll a run it is
        // cancelling without guessing. No prompts and no credentials.
        "run_ids": scheduler::global().map(|scheduler| {
            scheduler.run_ids().into_iter().map(|(conversation, run_id, state)| {
                serde_json::json!({"conversation": conversation, "run_id": run_id, "run_key": run_id.to_string(), "state": state.as_str()})
            }).collect::<Vec<_>>()
        }),
        // Local subagent runtime. `subagents` is the strict, versioned shape `{queued,running,active}`
        // with `active == queued + running`; `subagents_detail` carries the runtime's own view. Neither
        // contains a prompt or a credential.
        "subagents": subagent_counts,
        // See the derivation above: one snapshot, one word. `idle` is the only value that permits stopping
        // this node, and it is false whenever any thread, run, queue entry or subagent is working.
        "node_state": node_state,
        // The install's own phase record, written by scripts/upgrade.sh next to the binary. Absent means no
        // install has run from this directory; `state: upgrading` lets a client draw progress instead of
        // reporting a lost node, and after a restart it is the last install's outcome.
        "upgrading": deploy_state_value,
        "subagents_detail": subagent_health,
        "node_threads_spawned": POOL.get().map(|pool| pool.spawned.load(Ordering::Relaxed)).unwrap_or(0),
        "node_threads_retired": POOL.get().map(|pool| pool.retired.load(Ordering::Relaxed)).unwrap_or(0),
        // Which Lua core answers this node, and - on the component core - what the instance pool has
        // done: instances created/idle/leased, runs, snapshot reuses, refusals, and how many calls the
        // bridge has carried (docs/KERNEL.md, "A2.4"). `mode` is here because a node that believes it
        // runs one core and runs the other is the failure the switch must make impossible to hide.
        "core": core_health(),
        // Milliseconds since a UI page last polled. `null` means no page has ever asked - a node that has
        // never been opened, which is not the same as one whose window has died.
        "ui_error": UI_ERROR.lock().ok().and_then(|slot| slot.as_ref().map(|(text, _)| text.clone())),
        "ui_error_age_ms": UI_ERROR.lock().ok().and_then(|slot| slot.as_ref().map(|(_, at)| now_ms().saturating_sub(*at))),
        "ui_page_age_ms": match UI_SEEN_MS.load(Ordering::Relaxed) {
            0 => serde_json::Value::Null,
            seen => serde_json::json!(now_ms().saturating_sub(seen)),
        },
        // The client-tools bridge and the desktop client behind it. Information, not liveness: `ok`
        // above must not turn false because a window is closed, and the sentinel reads `ok`. It is
        // here because this endpoint is the one thing every caller already looks at, and
        // "the controls are wedged" is otherwise indistinguishable from "nothing is polling".
        "client": crate::client_bridge::global_status(),
        // What this node can do, from the one registry that registers it: the names and a sha256 of
        // the ordered list, never the descriptions. `/health` is polled, so the long form lives in
        // `wa capabilities --json` (and, inside a workflow, in the sandbox's `capabilities()`).
        "capabilities": crate::capabilities::health(),
        // The required code-mode engine, and whether its embedded sandbox can
        // actually run. `native` + `ready:false` is the exact state that made every turn fail on
        // 2026-10-22; it must be visible here, before a run, and not only in a failed run's log.
        "codemode": {
            "setting": "native",
            "ready": codemode_ready,
            "assets": codemode_assets,
            "assets_override": codemode_override,
        },
        "execution_path": { "one_path": true },
        // The sentinel queue: every request it was asked to perform, its state, its current step and
        // its failures. Without this the only account of a queued restart was a log line.
        "sentinel": sentinel_queue_health(),
        // WHAT THIS NODE IS INSTALLED FROM, AND WHO IS SUPERVISING IT (installer-refuses-a-target, item 4): a
        // runtime-worktree.txt naming a path that no longer exists, and a supervisor whose record names another home -
        // the 24/11 shape - said nothing before this field.
        "install": install_health(),
        "vault": node_wide.then(|| VAULT_BOOT.get().copied().unwrap_or_else(||
            wa_vault::ensure::Report::pending("checking", "retry /health"))),
        // THE NODE'S OWN WAKE STATE (Fable 24/11, from the live stall): the last placement tick's outcome by name
        // (`ok` / `selfloop_tick_failed`), the due and dispatchable counts, the age of the oldest dispatchable
        // due row and the last dispatch time. Additive: nothing above moved. `known: false` is a named answer,
        // so a watcher can refuse to call an unknown loop healthy instead of reading silence as health.
        "wakes": wakes_health(),
    })
    .to_string()
    .into_bytes()
}

/// Where one run's events go. It is created when the run starts and dropped when it
/// ends, and it belongs to the *run*, never to the process.
///
/// This used to be two process-wide statics (`CLIENT`, `EVENT_SINK`) because there was
/// one interpreter and therefore one run at a time. Once runs were routed by session,
/// two node-threads could stream at once and the last one to set `CLIENT` silently owned both
/// streams: the other run's events were written into a socket that belonged to a different
/// conversation, or to nobody. A sink that lives with the run cannot be shared by mistake.
enum Sink {
    /// A live SSE socket for the run that owns it.
    Socket { stream: TcpStream, run_id: u64, surface: Option<(String, String)> },
    /// A buffer, for a run relayed to a peer that cannot hold a live connection.
    Buffer(Rc<RefCell<String>>),
}

thread_local! {
    /// Where an event goes when the run has **no sink**: a CLI run has no SSE socket, and until this
    /// existed `write_event` answered `None => {}` — every provider delta was dropped and the model's
    /// text appeared all at once when the step settled. Installed only around the provider call, on the
    /// thread that makes it, and cleared on drop.
    static EVENT_FORWARDER: std::cell::RefCell<Option<std::rc::Rc<dyn Fn(&str)>>> =
        const { std::cell::RefCell::new(None) };
    /// A callback that is itself the caller of the callback that emits: forwards nothing.
    static FORWARDING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Forwards events to `f` until the guard drops.
pub(crate) fn forward_events_to(f: std::rc::Rc<dyn Fn(&str)>) -> crate::serve::ForwardGuard {
    let previous = EVENT_FORWARDER.with(|cell| cell.borrow().clone());
    EVENT_FORWARDER.with(|cell| *cell.borrow_mut() = Some(f));
    crate::serve::ForwardGuard { previous }
}

pub(crate) struct ForwardGuard {
    previous: Option<std::rc::Rc<dyn Fn(&str)>>,
}

impl Drop for ForwardGuard {
    fn drop(&mut self) {
        let previous = self.previous.take();
        EVENT_FORWARDER.with(|cell| *cell.borrow_mut() = previous);
    }
}

/// `forward_event`, answering whether a forwarder took the event.
fn forward_event_reached_process(payload: &str) -> bool {
    if FORWARDING.with(|flag| flag.get()) { return false; }
    if EVENT_FORWARDER.with(|cell| cell.borrow().is_none()) { return false; }
    forward_event(payload);
    true
}

/// Hand one event to the run's forwarder, if it has one. Never recurses into itself.
fn forward_event(payload: &str) {
    if FORWARDING.with(|flag| flag.get()) {
        return;
    }
    let forwarder = EVENT_FORWARDER.with(|cell| cell.borrow().clone());
    let Some(forwarder) = forwarder else { return };
    FORWARDING.with(|flag| flag.set(true));
    forwarder(payload);
    FORWARDING.with(|flag| flag.set(false));
}

thread_local! {
    /// The sink of the run this node-thread thread is executing right now. `host.stream` runs
    /// on the node-thread's own thread, so a thread-local resolves the run without a global
    /// lookup and cannot resolve to a different run's sink.
    static ACTIVE_SINK: RefCell<Option<Sink>> = const { RefCell::new(None) };
}

/// Installs a sink for the current run and restores the previous one on drop. A guard,
/// not a set/clear pair, so an early return or a Lua error cannot leave a run's sink
/// installed for the next request on that node-thread.
struct SinkGuard {
    previous: Option<Sink>,
}

impl SinkGuard {
    fn set(sink: Sink) -> Self {
        let previous = ACTIVE_SINK.with(|cell| cell.borrow_mut().replace(sink));
        Self { previous }
    }
}

impl Drop for SinkGuard {
    fn drop(&mut self) {
        let previous = self.previous.take();
        ACTIVE_SINK.with(|cell| {
            *cell.borrow_mut() = previous;
        });
    }
}

// Unlike ordinary chat, never opt in a trusted tunnel/proxy host. Only
// accept a same-origin browser POST to the loopback listener itself.
fn surface_client(request: &Request, port: u16) -> Option<&str> {
    let unique = |name: &str| {
        let mut values = request.node_headers.iter().filter(|(key, _)| key == name);
        let value = values.next()?.1.as_str();
        values.next().is_none().then_some(value)
    };
    let host = unique("host")?;
    let client = unique("x-wa-surface")?;
    let local = ["localhost", "127.0.0.1", "[::1]"].iter().any(|addr| host == format!("{addr}:{port}"));
    (local && unique("origin")? == format!("http://{host}")
        && request.run_class == scheduler::RunClass::Interactive
        && client.len() == 32 && client.bytes().all(|b| b.is_ascii_hexdigit()))
        .then_some(client)
}

// A private SSE comment, NOT an event. Never use write_event here: the event
// journal, forwarder, relay and child capture must not receive a copy. Lua owns
// the command grammar and rechecks the credential before each write.
pub(crate) fn stream_surface(thread: &str, owner: &str, payload: &str) -> &'static str {
    let current = CURRENT_RUN_ID.with(|id| id.get());
    if current == 0 || run_cancel_requested() || thread.is_empty() || owner.is_empty() {
        return "closed";
    }
    ACTIVE_SINK.with(|cell| {
        let mut slot = cell.borrow_mut();
        let Some(Sink::Socket { stream, run_id, surface: Some((session, user)) }) = slot.as_mut() else {
            return "closed";
        };
        if current != *run_id || thread != session.as_str() || owner != user.as_str() {
            return "closed";
        }
        let Ok(old) = stream.write_timeout() else { return "closed" };
        if stream.set_write_timeout(Some(std::time::Duration::from_millis(50))).is_err() {
            return "closed";
        }
        let result = surface_frame(payload, |bytes| stream.write(bytes));
        // A short write left an unfinished comment. Never let a subsequent
        // event complete it, or silently change the normal chat timeout.
        if stream.set_write_timeout(old).is_err() || result == "partial" {
            let _ = stream.shutdown(std::net::Shutdown::Write);
        }
        result
    })
}

fn surface_frame(payload: &str, write: impl FnOnce(&[u8]) -> std::io::Result<usize>) -> &'static str {
    if payload.is_empty() || payload.len() > 8192 || payload.contains(['\r', '\n']) {
        return "invalid";
    }
    let frame = format!(":wa-surface {payload}\n\n");
    match write(frame.as_bytes()) {
        Ok(n) if n == frame.len() => "sent",
        Ok(0) => "closed",
        Ok(_) => "partial",
        Err(e) if matches!(e.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock) => "busy",
        Err(_) => "closed",
    }
}

#[test]
fn surface_stream_private_and_bounded() {
    use std::io::ErrorKind;
    assert_eq!(surface_frame("{}", |b| {
        assert_eq!(b, b":wa-surface {}\n\n");
        Ok(b.len())
    }), "sent");
    for bad in ["", "{}\ndata: {}", "\r", &"x".repeat(8193)] {
        assert_eq!(surface_frame(bad, |_| panic!("unexpected write")), "invalid");
    }
    assert_eq!(surface_frame("{}", |_| Ok(1)), "partial");
    for kind in [ErrorKind::WouldBlock, ErrorKind::TimedOut] {
        assert_eq!(surface_frame("{}", |_| Err(kind.into())), "busy");
    }
    assert_eq!(surface_frame("{}", |_| Err(ErrorKind::BrokenPipe.into())), "closed");
    CURRENT_RUN_ID.with(|id| id.set(87));
    assert_eq!(capture_events(|| {
        assert_eq!(stream_surface("thread", "owner", "{}"), "closed");
    }), "");
    assert_eq!(stream_surface("thread", "owner", "{}"), "closed");
    CURRENT_RUN_ID.with(|id| id.set(0));
}

/// Push one event to the streaming sink of the run on this thread, if it has one.
/// Called from Lua via host.stream.
///
/// Every event is also proof of life: a streaming run emits deltas continuously, so a
/// stalled provider read shows up here as silence long before anyone notices a hang.
///
/// With no sink there is no event. A non-streaming run (the CLI's `/chat`) has no
/// client, and a run whose node-thread is between requests has no client either - and that is
/// the point: there is deliberately no process-wide fallback to leak into.
pub fn write_event(payload: &str) { let _ = write_event_forwarded(payload); }

/// `write_event`, answering whether the event was ALSO handed to the running process itself (a run
/// with no sink - the CLI's - forwards every event to its own Lua). A caller that would hand the same
/// fact to the process directly asks this first: handed over twice, a tool call's argument fragment
/// is decoded twice and the script the window streams stops at its first piece (Victor 21/11).
pub fn write_event_forwarded(payload: &str) -> bool {
    if crate::subagents::capture_event(payload) { return false; }
    beat();
    CURRENT_RUN_ID.with(|id| { if id.get() != 0 { record_run_event(id.get(),payload); } });
    ACTIVE_SINK.with(|cell| {
        let mut slot = cell.borrow_mut();
        match slot.as_mut() {
            Some(Sink::Buffer(buffer)) => {
                let mut buffer = buffer.borrow_mut();
                buffer.push_str("data: ");
                buffer.push_str(payload);
                buffer.push_str("\n\n");
            }
            Some(Sink::Socket { stream, .. }) => {
                let _ = stream.write_all(format!("data: {payload}\n\n").as_bytes());
                let _ = stream.flush();
            }
            // No sink: a CLI run. The event still has somewhere to go.
            None => {}
        }
    });
    if ACTIVE_SINK.with(|cell| cell.borrow().is_none()) {
        return forward_event_reached_process(payload);
    }
    false
}

/// Run `f` collecting any events it emits, and return them as an SSE body. Used for a run
/// relayed to a peer: the events are captured in a buffer local to this call and cannot
/// Record and forward ONE event without putting it on the run's own SSE wire.
///
/// The run's sink is what a reconnecting client reads; an event the RUNNING process needs for itself
/// (a tool call's argument fragments, decoded by the process that will draw the script) would otherwise
/// exist only on that wire. Journaling and the node relay still happen - only the sink write is skipped,
/// so a buffered capture (a relayed child) is unaffected.
pub fn write_event_if_no_stream(payload: &str) {
    if crate::subagents::capture_event(payload) { return; }
    beat();
    CURRENT_RUN_ID.with(|id| { if id.get() != 0 { record_run_event(id.get(),payload); } });
    if ACTIVE_SINK.with(|cell| cell.borrow().is_none()) {
        forward_event(payload);
    }
}

/// reach a live socket belonging to another run.
pub(crate) fn capture_events<F: FnOnce()>(f: F) -> String {
    let buffer = Rc::new(RefCell::new(String::new()));
    let _guard = SinkGuard::set(Sink::Buffer(buffer.clone()));
    f();
    let collected = buffer.borrow().clone();
    collected
}

type Reply = (u16, &'static str, Vec<u8>);

fn ok_json(body: String) -> Reply {
    (200, "application/json", body.into_bytes())
}

/// Resolve the authenticated identity and the conversation for a run, in Lua, before any node-thread is
/// reserved. Returns the conversation on success, or `(status, error, hint)` to refuse at the boundary.
///
/// This is the one place authority is decided for a run: the credential is a DB-backed token and a
/// named thread belongs to its author, so only Lua can answer it. Doing it here means an invalid
/// nonempty credential never reaches a node-thread as the default user, and a foreign thread is refused
/// before a slot is taken.
/// A pre-admission resolution request. The admission dispatcher waits with a deadline while the
/// accept thread continues serving unrelated requests.
struct ResolveRequest {
    function: &'static str,
    args: Vec<String>,
    deadline: std::time::Instant,
    reply: std::sync::mpsc::SyncSender<Result<serde_json::Value, (u16, String, String)>>,
}

/// Resolve on the resolver thread: call the Lua resolver and shape the reply. No model call is ever
/// made here; the functions are `users.resolve`/`memory.session`/`host.verify` and nothing else.
fn resolve_sync(
    control: &Core,
    function: &str,
    args: &[String],
) -> Result<serde_json::Value, (u16, String, String)> {
    let refs: Vec<&str> = args.iter().map(String::as_str).collect();
    let raw = control
        .call_string(function, &refs)
        .map_err(|error| (500, "resolve_failed".to_string(), error))?;
    let value: serde_json::Value = serde_json::from_str(&raw).map_err(|_| {
        (500, "resolve_failed".to_string(), "the resolver returned invalid JSON".to_string())
    })?;
    if let Some(error) = value.get("error").and_then(|error| error.as_str()) {
        let status = match error {
            "invalid_session" | "unknown_user" | "bad_signature" | "stale_request" => 401,
            "forbidden_thread" | "unknown_caller" | "forbidden_role" | "replayed_request" => 403,
            _ => 400,
        };
        return Err((status, error.to_string(), "the request was refused before admission".to_string()));
    }
    Ok(value)
}

/// Ask the resolver within the remaining admission deadline, including earlier queue residence.
fn resolve_with(
    tx: &std::sync::mpsc::SyncSender<ResolveRequest>,
    function: &'static str,
    args: Vec<String>,
    deadline: std::time::Instant,
) -> Result<serde_json::Value, (u16, String, String)> {
    let remaining = deadline.saturating_duration_since(std::time::Instant::now());
    if remaining.is_zero() { return Err(admission_timeout()); }
    let (reply_tx, reply_rx) = std::sync::mpsc::sync_channel(1);
    tx.try_send(ResolveRequest { function, args, deadline, reply: reply_tx }).map_err(|_| {
        (503, "admission_busy".to_string(), "the admission resolver is busy; retry shortly".to_string())
    })?;
    match reply_rx.recv_timeout(remaining) {
        Ok(result) if std::time::Instant::now() < deadline => result,
        _ => Err(admission_timeout()),
    }
}

fn admission_timeout() -> (u16, String, String) {
    (503, "admission_timeout".into(), "the admission deadline expired; retry shortly".into())
}

/// The `(conversation, owner)` for a run, resolved before it is admitted.
/// Why this run may not be admitted right now, as the answer the caller gets - or `None` when it may.
///
/// The judgment is Lua's, not this function's: `wa_deploy_admission` (lua/core/server.lua) asks
/// `deploy_pause.refuse`, the same reader the run's own gate asks, so the two cannot disagree about what
/// "a deploy is waiting" means, how long its bound lasts, or which lanes count. This side only carries the
/// decision: `waiting` becomes a 503 with a named code and `not_started`, which is a refusal a client can act
/// on, and it never becomes a queued turn.
///
/// A gate that cannot be asked is NOT an idle node: the run is left to the authoritative gate inside the turn
/// (lua/core/agent.lua), which refuses there - later, and with one run in the queue. Said out loud, never
/// silently passed.
fn deploy_admission_refusal(
    request: &Request,
    tx: &std::sync::mpsc::SyncSender<ResolveRequest>,
    deadline: std::time::Instant,
) -> Option<serde_json::Value> {
    let body = String::from_utf8_lossy(&request.body).to_string();
    // A person's turn (the window says `operator: true`): the exemption lua/core/server.lua gives it, taken
    // here so a reader at a terminal or in the window is never told to come back later for the length of a
    // deploy. The Lua half answers the same for a body it is given, so this is a shortcut, not a second rule.
    if serde_json::from_str::<serde_json::Value>(&body).ok()
        .and_then(|value| value.get("operator").and_then(serde_json::Value::as_bool))
        == Some(true)
    {
        return None;
    }
    let answer = match resolve_with(tx, "wa_deploy_admission", vec![body], deadline) {
        Ok(answer) => answer,
        Err((_status, code, hint)) => {
            eprintln!("[serve] the deploy admission gate could not be asked ({code}: {hint}); the run's own gate judges it");
            return None;
        }
    };
    if answer.get("waiting").and_then(serde_json::Value::as_bool) != Some(true) {
        // The third answer, said out loud: the module that reads the deploy state could not be loaded, so this
        // node did not ask the question at all. The run's own gate asks it at the top of the turn; a reader
        // looking at this node's log should not have to infer that from a missing refusal.
        if answer.get("gate").and_then(serde_json::Value::as_str) == Some("unavailable") {
            eprintln!("[serve] the deploy admission gate is unavailable ({}); the run's own gate judges it",
                answer.get("detail").and_then(serde_json::Value::as_str).unwrap_or("no detail"));
        }
        return None;
    }
    // WHAT AN ANONYMOUS CALLER MAY LEARN (23/11, Fable's review). This refusal is answered BEFORE the credential
    // is resolved, so the body is scoped to what the caller has proved: an unauthenticated call gets the reason,
    // the fact that nothing ran and when to look again - and never the target commit, the request id or which lane
    // of the box the request is in. The commit and the id are already on `/health` (the `sentinel` section) for a
    // reader of this node's own state; an anonymous request is not one. Nothing here creates a session: `wa_identity`
    // answers identity only, and `wa_admission` (which would create one) is never reached for a refused run.
    let authenticated = resolve_identity(tx, &request.session, deadline).is_ok();
    Some(deploy_refusal_body(&answer, authenticated))
}

/// The body of the door refusal. Split out so the two scopes are one function and a test can pin both: a caller
/// that has not proved who it is never learns the commit, the request id or the lane.
fn deploy_refusal_body(answer: &serde_json::Value, authenticated: bool) -> serde_json::Value {
    let text = |key: &str| answer.get(key).and_then(serde_json::Value::as_str).unwrap_or("");
    let hint = if authenticated { text("refusal") } else { text("redacted") };
    if !authenticated {
        return serde_json::json!({
            "error": "deploy_waiting",
            "hint": hint,
            "not_started": true,
            "retry_after_seconds": DEPLOY_WAITING_RETRY_SECONDS,
        });
    }
    serde_json::json!({
        "error": answer.get("code").and_then(serde_json::Value::as_str).unwrap_or("deploy_waiting"),
        "hint": hint,
        "not_started": true,
        "effect": "none",
        "target": answer.get("to").cloned().unwrap_or(serde_json::Value::Null),
        "request": answer.get("id").cloned().unwrap_or(serde_json::Value::Null),
        "source": answer.get("source").cloned().unwrap_or(serde_json::Value::Null),
        // When to look again: the pause machinery makes a node idle in seconds, and a caller that retries
        // sooner only adds refusals. One number, so no client invents its own backoff.
        "retry_after_seconds": DEPLOY_WAITING_RETRY_SECONDS,
    })
}

/// How long a client refused for a waiting deploy should wait before asking again (`retry_after_seconds` in the
/// refusal body). The deploy's own bound is minutes, and the node reports a paused turn within one step.
const DEPLOY_WAITING_RETRY_SECONDS: u64 = 30;

/// When to try a refused turn again: one number, so no client invents its own backoff.
const QUEUE_WAIT_RETRY_SECONDS: u64 = 30;

fn resolve_admission(
    tx: &std::sync::mpsc::SyncSender<ResolveRequest>,
    request: &Request,
    deadline: std::time::Instant,
) -> Result<(String, String), (u16, String, String)> {
    let (_, query) = split_path(&request.path);
    let from_query = query_value(&query, "node");
    let node = if !from_query.is_empty() { from_query } else { header_of(&request.node_headers, "x-wa-node") };
    let body = String::from_utf8_lossy(&request.body).to_string();
    let value = resolve_with(tx, "wa_admission", vec![request.session.clone(), node, body], deadline)?;
    let conversation = value.get("conversation").and_then(|value| value.as_str()).unwrap_or_default().to_string();
    let owner = value
        .get("user")
        .and_then(|user| user.get("id"))
        .and_then(|id| id.as_str())
        .unwrap_or_default()
        .to_string();
    Ok((conversation, owner))
}

/// The authenticated user id for a control route that is owner-scoped but not admitted as a run.
fn resolve_identity(
    tx: &std::sync::mpsc::SyncSender<ResolveRequest>,
    session: &str,
    deadline: std::time::Instant,
) -> Result<String, (u16, String, String)> {
    let value = resolve_with(tx, "wa_identity", vec![session.to_string()], deadline)?;
    Ok(value
        .get("user")
        .and_then(|user| user.get("id"))
        .and_then(|id| id.as_str())
        .unwrap_or_default()
        .to_string())
}

/// Verify a peer's signature before admission, so the scheduler keys the conversation by the verified
/// author and not by a header the caller supplied. The run half then uses `wa_node_chat_verified`, which
/// does not re-verify - a second check of the same signed request is refused as a replay.
fn resolve_peer(
    tx: &std::sync::mpsc::SyncSender<ResolveRequest>,
    headers: &[(String, String)],
    body: &str,
    deadline: std::time::Instant,
) -> Result<(String, String, String), (u16, String, String)> {
    let value = resolve_with(
        tx,
        "wa_verify_peer",
        vec![
            header_of(headers, "x-wa-node"),
            header_of(headers, "x-wa-pub"),
            header_of(headers, "x-wa-ts"),
            header_of(headers, "x-wa-sig"),
            body.to_string(),
        ],
        deadline,
    )?;
    let node_id = value.get("node_id").and_then(|value| value.as_str()).unwrap_or_default().to_string();
    let role = value.get("role").and_then(|value| value.as_str()).unwrap_or("master").to_string();
    let name = value.get("name").and_then(|value| value.as_str()).unwrap_or_default().to_string();
    Ok((node_id, role, name))
}

/// The conversation a directly-arriving peer run belongs to. A peer is authenticated by its signature,
/// verified before admission, so the key uses the verified node id (or a thread the peer named) and
/// never the raw header. It is always background.
fn peer_conversation(request: &Request, verified_node_id: &str) -> String {
    if let Some(thread) = serde_json::from_slice::<serde_json::Value>(&request.body)
        .ok()
        .and_then(|value| value.get("thread").and_then(|thread| thread.as_str()).map(str::to_string))
        .filter(|thread| !thread.is_empty())
    {
        return thread;
    }
    if verified_node_id.is_empty() { String::new() } else { format!("peer:{verified_node_id}") }
}

/// `POST /runs`: owner-scoped status and cancellation for a foreground conversation.
///
/// Answered on the admission dispatcher from the scheduler's own state, so it never queues behind
/// the run it is trying to cancel. Identity resolution shares the admission deadline and queue.
/// The response never claims a run stopped: `cancel` sets a request and
/// reports the state it was in, and the caller polls `status` until the run settles as `cancelled`
/// or `completed`.
// Exact wire identity: canonical positive decimal strings, or legacy JS-safe integers.
// Durable SQLite journal IDs are signed 64-bit; reject unsupported values before dispatch.
fn parse_run_id(value: Option<&serde_json::Value>) -> Result<Option<u64>, &'static str> {
    let Some(value) = value else { return Ok(None) };
    let id = if let Some(text) = value.as_str() {
        if text.is_empty() || text.starts_with('0') || !text.bytes().all(|b| b.is_ascii_digit()) {
            return Err("invalid_run_id");
        }
        text.parse::<u64>().map_err(|_| "run_id_out_of_range")?
    } else {
        let id = value.as_u64().ok_or("invalid_run_id")?;
        if id > 9_007_199_254_740_991 { return Err("unsafe_numeric_run_id"); }
        id
    };
    if id == 0 || id > i64::MAX as u64 { return Err("run_id_out_of_range"); }
    Ok(Some(id))
}

fn handle_runs(request: &Request, resolve_tx: &std::sync::mpsc::SyncSender<ResolveRequest>, deadline: std::time::Instant) -> Reply {
    let owner = match resolve_identity(resolve_tx, &request.session, deadline) {
        Ok(owner) => owner,
        Err((status, error, hint)) => {
            let body = format!("{{\"error\":\"{error}\",\"hint\":\"{hint}\"}}");
            return (status, "application/json", body.into_bytes());
        }
    };
    let parsed: serde_json::Value = serde_json::from_slice(&request.body).unwrap_or(serde_json::Value::Null);
    let action = parsed.get("action").and_then(|action| action.as_str()).unwrap_or("status");
    let conversation = parsed
        .get("thread")
        .and_then(|value| value.as_str())
        .or_else(|| parsed.get("conversation").and_then(|value| value.as_str()))
        .unwrap_or_default()
        .to_string();
    if conversation.is_empty() {
        return (400, "application/json", b"{\"error\":\"conversation_required\"}".to_vec());
    }
    let run_id = match parse_run_id(parsed.get("run_id")) {
        Ok(id) => id,
        Err(error) => return (400,"application/json",serde_json::json!({"error":error}).to_string().into_bytes()),
    };
    let Some(scheduler) = scheduler::global() else {
        return (503, "application/json", b"{\"error\":\"admission_unavailable\"}".to_vec());
    };
    match action {
        "status" => {
            let memory_runs: Vec<serde_json::Value> = scheduler
                .runs_for(&owner, &conversation)
                .into_iter()
                .map(|view| {
                    serde_json::json!({
                        "run_id": view.run_id,
                        "run_key": view.run_id.to_string(),
                        "state": view.state.as_str(),
                        "cancel_requested": view.cancel_requested,
                    })
                })
                .collect();
            let runs = match scheduler.durable_views(&owner,&conversation) {
                Ok(Some(runs)) => runs, Ok(None) => memory_runs,
                Err(error) => return (503,"application/json",serde_json::json!({"error":error}).to_string().into_bytes()),
            };
            let cancelled = runs.iter().any(|run| run["cancel_requested"] == serde_json::json!(true));
            let body = serde_json::json!({
                "ok": true,
                "conversation": conversation,
                "runs": runs,
                "cancelled": cancelled,
            })
            .to_string();
            (200, "application/json", body.into_bytes())
        }
        "inspect" => match run_id {
            Some(id) => match scheduler.inspect(&owner,&conversation,id) {
                Ok(Some(detail)) => (200,"application/json",detail.to_string().into_bytes()),
                Ok(None) => (404,"application/json",b"{\"error\":\"run_not_found\"}".to_vec()),
                Err(error) => (503,"application/json",serde_json::json!({"error":error}).to_string().into_bytes()),
            },
            None => (400,"application/json",b"{\"error\":\"run_id_required\"}".to_vec()),
        },
        "cancel" => match scheduler.cancel_run(&owner, &conversation, run_id) {
            scheduler::CancelOutcome::Requested { run_id, state } => {
                let body = serde_json::json!({
                    "ok": true,
                    "run_id": run_id,
                    "run_key": run_id.to_string(),
                    "cancel_requested": true,
                    "state": state.as_str(),
                })
                .to_string();
                (200, "application/json", body.into_bytes())
            }
            scheduler::CancelOutcome::NotFound => (404, "application/json", b"{\"error\":\"run_not_found\"}".to_vec()),
            scheduler::CancelOutcome::Forbidden => (403, "application/json", b"{\"error\":\"forbidden\"}".to_vec()),
        },
        other => {
            let body = format!("{{\"error\":\"unknown_action\",\"action\":{}}}", json_escape(other));
            (400, "application/json", body.into_bytes())
        }
    }
}

/// Return the active run's uncommitted stream tail to its owner. Durable transcript rows are marked
/// with checkpoints in the event log, so a reconnect can repaint the ledger through that point and
/// then apply only events that have not reached the ledger yet.
fn handle_run_events(request: &Request, resolve_tx: &std::sync::mpsc::SyncSender<ResolveRequest>, deadline: std::time::Instant) -> Reply {
    let parsed: serde_json::Value = serde_json::from_slice(&request.body).unwrap_or(serde_json::Value::Null);
    let conversation = parsed.get("thread").and_then(|value| value.as_str()).unwrap_or_default();
    let run_id = match parse_run_id(parsed.get("run_id")) {
        Ok(id) => id,
        Err(error) => return (400,"application/json",serde_json::json!({"error":error}).to_string().into_bytes()),
    };
    let Some(run_id) = run_id else {
        return (400, "application/json", b"{\"error\":\"run_id_required\"}".to_vec());
    };
    if conversation.is_empty() {
        return (400, "application/json", b"{\"error\":\"conversation_required\"}".to_vec());
    }
    let owner = match resolve_identity(resolve_tx, &request.session, deadline) {
        Ok(owner) => owner,
        Err((status, error, hint)) => {
            return (status, "application/json", serde_json::json!({"error": error, "hint": hint}).to_string().into_bytes());
        }
    };
    let Some(scheduler) = scheduler::global() else {
        return (503, "application/json", b"{\"error\":\"admission_unavailable\"}".to_vec());
    };
    let after = parsed.get("after").and_then(|value| value.as_u64()).unwrap_or(0);
    let archive=parsed.get("archive").and_then(|value|value.as_bool()).unwrap_or(false);
    match scheduler.replay(&owner, conversation, run_id, after, archive) {
        Ok(Some(replay)) => return (200,"application/json",replay.to_string().into_bytes()),
        Err(error) => return (503,"application/json",serde_json::json!({"error":error}).to_string().into_bytes()),
        Ok(None) => {},
    }
    if archive {
        return (404,"application/json",b"{\"error\":\"run_archive_unavailable\"}".to_vec());
    }
    if !scheduler.runs_for(&owner, conversation).iter().any(|run| run.run_id == run_id) {
        return (404, "application/json", b"{\"error\":\"run_not_found\"}".to_vec());
    }
    let after = parsed.get("after").and_then(|value| value.as_u64()).unwrap_or(0);
    let Ok(logs) = run_events().lock() else {
        return (503, "application/json", b"{\"error\":\"run_event_lock_unavailable\"}".to_vec());
    };
    let Some(log) = logs.get(&run_id) else {
        return (404, "application/json", b"{\"error\":\"run_stream_unavailable\"}".to_vec());
    };
    let events: Vec<serde_json::Value> = log.events.iter()
        .filter(|(seq, _)| *seq > after.max(log.checkpoint_seq))
        .map(|(seq, event)| serde_json::json!({"seq": seq, "event": event}))
        .collect();
    let body = serde_json::json!({
        "ok": true,
        "run_id": run_id,
        "run_key": run_id.to_string(),
        "checkpoint_seq": log.checkpoint_seq,
        "checkpoint_message_seq": log.checkpoint_message_seq,
        "next_seq": log.next_seq,
        "overflow": log.overflow,
        "events": events,
    }).to_string();
    (200, "application/json", body.into_bytes())
}

/// Bound the HTTP `await` of a subagent control call. A caller may ask to wait minutes; the HTTP
/// route holds a control slot, and a slot held for minutes is a slot `cancel` and `start` cannot
/// use. The tool-level await may be longer because it runs inside a run, not on the control lane.
fn cap_subagent_await(body: &str) -> String {
    let Ok(mut value) = serde_json::from_str::<serde_json::Value>(body) else { return body.to_string() };
    if value.get("action").and_then(|action| action.as_str()) != Some("await") {
        return body.to_string();
    }
    let cap = env_usize("WASM_AGENT_SUBAGENT_AWAIT_MS", 10_000) as u64;
    let requested = value
        .get("wait_ms")
        .and_then(|value| value.as_u64())
        .or_else(|| value.get("timeout_ms").and_then(|value| value.as_u64()))
        .unwrap_or(cap);
    if requested <= cap {
        return body.to_string();
    }
    value["wait_ms"] = serde_json::json!(cap);
    if value.get("timeout_ms").is_some() {
        value["timeout_ms"] = serde_json::json!(cap);
    }
    value.to_string()
}

/// Call the runtime's global `wa_subagents(body, session)`. An invalid nonempty credential is a `401`
/// at the boundary; the owner is derived from the authenticated session, never from the body.
fn subagent_reply(lua: &Core, body: &str, session: &str) -> Reply {
    let capped = cap_subagent_await(body);
    match lua.call_string("wa_subagents", &[capped.as_str(), session]) {
        Ok(text) => (200, "application/json", text.into_bytes()),
        Err(error) => {
            // Close a transaction the failed call may have left open.
            lua.rollback();
            let (status, code) = if error.contains("invalid_session") || error.contains("unknown_user") {
                (401, "invalid_session")
            } else {
                (500, "subagent_error")
            };
            let body = format!("{{\"error\":\"{code}\",\"hint\":{}}}", json_escape(&error));
            (status, "application/json", body.into_bytes())
        }
    }
}

/// The address the node listens on: `WASM_AGENT_BIND` (e.g. `0.0.0.0` inside a container whose port is
/// published only to the host's loopback), else `127.0.0.1`.
pub fn bind_address() -> String {
    std::env::var("WASM_AGENT_BIND").ok().map(|v| v.trim().to_string()).filter(|v| !v.is_empty())
        .unwrap_or_else(|| "127.0.0.1".to_string())
}

pub fn run(first: Core, factory: Box<dyn Fn() -> Lua + Send + Sync>, port: u16, ui: PathBuf, bridge: Option<&'static CoreBridge>) {
    let core_mode = if bridge.is_some() { CoreMode::Component } else { CoreMode::Native };
    // Loopback unless `WASM_AGENT_BIND` says otherwise: a container publishes its port to the host's
    // loopback, and that forward never reaches a listener on the container's own 127.0.0.1.
    let address = bind_address();
    let listener = match TcpListener::bind((address.as_str(), port)) {
        Ok(listener) => listener,
        Err(error) => {
            // A process that loses the bind must not touch a component, and must not look like a clean
            // exit. On openclaw (11/11) a systemd unit and the sentinel both ran `wa serve`; the loser
            // could never bind, but it autostarted wa-whatsapp first, opened the device session and got
            // the winner kicked off the phone (`conflict=replaced`, `bot stopped`), then exited 0 and
            // systemd started it again 3 s later - 4251 starts. Services now start after the bind (see
            // `wa_autostart_services` below), and a bind failure exits non-zero so a `Restart=on-failure`
            // policy stops instead of looping and the operator sees a failure, not a clean stop.
            eprintln!("[serve] bind {address}:{port} failed: {error}; this process does not own the port, so it starts no service and exits");
            std::process::exit(3);
        }
    };
    start_vault_check();
    // THE LOCAL TOKEN (crate::local_token): written once the port is ours and before any service or child
    // starts, so nothing started after this point is handed it in an environment. The log names the path only.
    match crate::local_token::install(port) {
        Ok(path) => eprintln!("[serve] local token written to {}", path.display()),
        Err(error) => eprintln!("[serve] local token NOT written ({error}); a client that reads it will find none"),
    }
    // The port is owned from here on, so this process - and only this process - may start services.
    // Asked of the core (native or component) because the registry lives in Lua; a failure is reported
    // and does not take the node down (a broken service is not a reason to stop answering /health).
    match first.call_string("wa_autostart_services", &[]) {
        Ok(answer) if answer.trim() != "true" => eprintln!("[serve] services: {answer}"),
        Ok(_) => {}
        Err(error) => eprintln!("[serve] services: autostart failed: {error}"),
    }
    let ceiling = max_node_threads();
    let warm = warm_read_node_threads().min(ceiling);
    let queue_depth = env_usize("WASM_AGENT_QUEUE_DEPTH", 256);
    // The control interpreter, owned by the resolver thread. Admission resolves the credential and
    // the conversation in Lua *before* a node-thread is reserved. The admission dispatcher bounds its
    // wait without holding the accept thread. This interpreter never runs a model.
    let control = match build_core(bridge, factory.as_ref()) {
        Ok(core) => core,
        Err(error) => {
            // A node that cannot build the interpreter it admits requests on must say so and stop:
            // serving on another core would answer every request from something the operator did not
            // configure (docs/KERNEL.md, "A2.4").
            eprintln!("[serve] could not build the control interpreter ({error}); refusing to serve");
            std::process::exit(1);
        }
    };
    let (resolve_tx, resolve_rx) = std::sync::mpsc::sync_channel::<ResolveRequest>(4);
    std::thread::spawn(move || {
        while let Ok(request) = resolve_rx.recv() {
            let result = if std::time::Instant::now() >= request.deadline {
                Err(admission_timeout())
            } else {
                resolve_sync(&control, request.function, &request.args)
            };
            let _ = request.reply.send(result);
        }
    });
    // One bounded admission dispatcher preserves HTTP admission order without tying the listener
    // to resolver latency. Queue residence and resolver wait share the same deadline; expired jobs
    // are refused before calling Lua or acquiring scheduler ownership. No thread is spawned per socket.
    let admission_depth = env_usize("WASM_AGENT_ADMISSION_QUEUE_DEPTH", 4).clamp(1, 256);
    let (admission_tx, admission_rx) = std::sync::mpsc::sync_channel::<(TcpStream, Request, std::time::Instant)>(admission_depth);
    let admission_resolver = resolve_tx.clone();
    std::thread::Builder::new().name("wa-admission".into()).spawn(move || {
        while let Ok((mut stream, request, deadline)) = admission_rx.recv() {
            if std::time::Instant::now() >= deadline {
                let _ = respond(&mut stream, 503, "application/json", b"{\"error\":\"admission_timeout\"}");
                continue;
            }
            dispatch_http(stream, request, &admission_resolver, deadline);
        }
    }).expect("admission dispatcher");
    // Read/control admission has its own bounded FIFO. Waiting here must never
    // delay health/assets/run cancellation on the listener or resolver dispatcher.
    let (read_admission_tx, read_admission_rx) = std::sync::mpsc::sync_channel::<(TcpStream, Request, std::time::Instant)>(read_queue_depth());
    let read_resolver = resolve_tx.clone();
    std::thread::Builder::new().name("wa-read-admission".into()).spawn(move || {
        while let Ok((stream, request, deadline)) = read_admission_rx.recv() {
            dispatch_http(stream, request, &read_resolver, deadline);
            READ_WAITING.fetch_sub(1, Ordering::Relaxed);
        }
    }).expect("read admission dispatcher");
    // Admission bounds. `background_max` is how many background conversations may run at once and
    // `background_backlog` how many more may wait; together they keep a wake storm from growing
    // without limit. `session_queue_depth` bounds one conversation's own backlog so a single
    // conversation cannot fill a node-thread's queue and starve another. The interactive reserve is
    // `WASM_AGENT_INTERACTIVE_RESERVE` node-threads (default two), and background runs never use one.
    if let Err(error) = scheduler::install(scheduler::Config {
        session_queue_depth: env_usize("WASM_AGENT_SESSION_QUEUE_DEPTH", 4).max(1),
        // The interactive reserve is subtracted from the run capacity, so background work is bounded
        // to the node-threads the reserve does not own.
        background_max: env_usize("WASM_AGENT_BACKGROUND_MAX", (ceiling + 1).saturating_sub(interactive_reserve())).max(1),
        background_backlog: env_usize("WASM_AGENT_BACKGROUND_BACKLOG", 8),
    }) {
        eprintln!("[serve] run journal initialization failed: {error}");
        std::process::exit(1);
    }
    // Register the run half of unified cancellation with the host, so the provider reader and the
    // agent loop observe a run's own flag as well as a child's. One name (`host::run_cancel_requested`)
    // combines both, and a caller cannot check the wrong one.
    crate::host::set_run_cancel_probe(crate::serve::run_cancel_requested);
    // Lifetime only: ordering, eligibility and recovery policy stay in Lua.
    // Start after the run journal's process lease, never from a browser poll.
    let placement = match build_core(bridge, factory.as_ref()) {
        Ok(core) => core,
        Err(error) => {
            eprintln!("[serve] could not build the placement interpreter ({error}); refusing to serve");
            std::process::exit(1);
        }
    };
    std::thread::Builder::new().name("wa-placement".into()).spawn(move || loop {
        // WHAT THE NODE'S OWN WAKE STATE IS, published from the one thread that runs the tick (Fable 24/11, from
        // the live stall: 2.5 hours of zero dispatch with /health answering). `wa_orchestrator_tick` answers the
        // facts even when the tick itself raised, so a dead loop is named by the same call that moves it; a call
        // that does not return is named too, and neither is ever stored as healthy.
        match placement.call_string("wa_orchestrator_tick", &[]) {
            Ok(answer) => publish_wakes(&answer),
            Err(error) => {
                publish_wakes_failed(&error);
                eprintln!("[placement] {error}");
            }
        }
        std::thread::sleep(std::time::Duration::from_secs(2));
    }).expect("placement node-thread");
    // Sized to the ceiling once, so a node-thread's liveness slot never has to be created later: the arrays are
    // indexed by node-thread id, and a slot whose sender is None is simply not running.
    // u64::MAX, not 0, for "never beaten": a node-thread beats at the top of its own loop, which can happen
    // inside the first millisecond of the process, so 0 would be ambiguous between "never" and "at time 0".
    let _ = NODE_THREAD_BEATS.set((0..=ceiling).map(|_| AtomicU64::new(u64::MAX)).collect());
    let _ = NODE_THREAD_BUSY.set((0..=ceiling).map(|_| Mutex::new(None)).collect());
    let _ = BORROWED_LANES.set((0..=ceiling).map(|_| std::sync::atomic::AtomicBool::new(false)).collect());
    let _ = NODE_THREAD_SESSION.set((0..=ceiling).map(|_| Mutex::new(None)).collect());
    let _ = NODE_THREAD_RUN.set((0..=ceiling).map(|_| Mutex::new(None)).collect());
    let _ = POOL.set(Pool {
        slots: Mutex::new(Vec::new()),
        factory,
        bridge,
        ui: ui.clone(),
        queue_depth,
        spawned: AtomicUsize::new(0),
        retired: AtomicUsize::new(0),
        next: AtomicUsize::new(0),
    });
    let pool = POOL.get().expect("pool");

    // Node-thread 0, always: the run node-thread. It is the state main.rs already booted, so a node that never
    // grows a read node-thread boots exactly one interpreter, as it always did.
    let (sender, receiver) = std::sync::mpsc::sync_channel::<Work>(queue_depth);
    if let Ok(mut slots) = pool.slots.lock() {
        slots.push(Some(sender));
    }
    let node_thread_ui = ui.clone();
    std::thread::spawn(move || {
        NODE_THREAD_ID.with(|cell| cell.set(0));
        node_thread_loop(first, 0, receiver, node_thread_ui);
    });
    // Read node-threads only if asked for: the point of the pool is to appear when a read would otherwise wait,
    // so the default is to have none until that happens.
    for _ in 0..warm {
        if let Ok(mut slots) = pool.slots.lock() {
            spawn_node_thread(&mut slots, 1, run_capacity().saturating_sub(1));
        }
    }
    eprintln!(
        "[serve] one run node-thread{} (reads: {warm} warm, up to {ceiling}, spawned on demand) on the {} core",
        if warm == 0 { String::new() } else { format!(" + {warm} read node-thread(s)") },
        core_mode.as_str()
    );
    // A node whose ui directory has no index.html serves 404 for every UI route and looks healthy doing
    // it - the failure that made a window show "not found" for an afternoon. It says so at startup instead,
    // once, where whoever started it will see it.
    if !ui.join("index.html").exists() {
        eprintln!(
            "[serve] WARNING: no index.html in {} - this node cannot serve its UI and will answer 404 for /
[serve] (on Windows a POSIX path here is the usual cause: pass a Windows path)",
            ui.display()
        );
    }
    eprintln!("[serve] wasm-agent UI at http://127.0.0.1:{port}  (ui: {})", ui.display());
    spawn_stall_watchdog();

    if let Ok(relay_url) = std::env::var("WASM_AGENT_RELAY") {
        if !relay_url.is_empty() {
            wa_rendezvous::relay_client::spawn(relay_url);
        }
    }

    // The mesh (docs/MESH.md): the live mount behind the hierarchy. One call, here and nowhere else, so
    // a node that is not in a fleet never opens a second port and cannot start behaving differently by
    // accident. The supervisor re-reads this node's settings (`WA_MESH`/`WASM_AGENT_MESH_PORT` in the
    // environment, then `policy.json`'s `mesh` section) and mounts, moves or unmounts the listener
    // without a restart — which is what makes a pushed roster take effect on a running node. The handle
    // owns the listener for as long as this process serves.
    let _mesh_mount = wa_mesh::host_call::spawn_supervisor(port);

    // Each node-thread owns an interpreter and reads its own queue, so requests still run one at a time *per
    // interpreter* - what changed is that a running run no longer stops the node answering anything at all.
    // `/health`, `/version` and the UI files were already answered on the accept thread; the reads that need
    // Lua (sessions, models, nodes) now have an interpreter of their own, created when they need one.
    //
    // Bounded on purpose: an unbounded queue runs a busy node into an unbounded number of open sockets,
    // and the accept thread can then only fail it loudly.

    // Requests are *read* on their own short-lived threads and handed to this loop whole, so a client that
    // trickles its head (or never finishes it) costs one reader thread, not the accept thread every other
    // request - `/health` included - is waiting behind. Everything after the read stays serial, as before.
    let (read_tx, read_rx) = std::sync::mpsc::sync_channel::<(TcpStream, Request)>(64);
    std::thread::spawn(move || {
        static READING: AtomicUsize = AtomicUsize::new(0);
        const MAX_READERS: usize = 64;
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            if READING.fetch_add(1, Ordering::SeqCst) >= MAX_READERS {
                READING.fetch_sub(1, Ordering::SeqCst);
                let _ = respond(&mut stream, 503, "application/json", b"{\"error\":\"too_many_connections\"}");
                continue;
            }
            let read_tx = read_tx.clone();
            std::thread::spawn(move || {
                let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(10)));
                // A reader that stops reading must not block a writer forever (the accept thread answers
                // static files itself, and a run's event stream would otherwise wedge its node-thread).
                let _ = stream.set_write_timeout(Some(std::time::Duration::from_secs(15)));
                let request = read_request(&mut stream);
                if let Ok(Some(request)) = request {
                    // A full queue must not release the reader budget while
                    // leaving an unbounded population blocked in send().
                    let _ = read_tx.try_send((stream, request));
                }
                READING.fetch_sub(1, Ordering::SeqCst);
            });
        }
    });
    for (mut stream, request) in read_rx {
        let port = stream.local_addr().map(|a| a.port()).unwrap_or(0);
        if let Err(reason) = admit_origin(&request, port) {
            eprintln!("[serve] refused {} {}: {reason}", request.method, split_path(&request.path).0);
            let _ = respond(&mut stream, 403, "application/json", b"{\"error\":\"foreign_origin\"}");
            continue;
        }
        // The page's own heartbeat, recorded where every request passes - including the ones the accept
        // thread answers itself, because `/version` is one of those and it is exactly the request that says
        // the page is alive.
        if split_path(&request.path).0 == "/version" {
            UI_SEEN_MS.store(now_ms(), Ordering::Relaxed);
        }
        if let Some((status, content_type, body)) = static_reply(&ui, &request) {
            let _ = respond(&mut stream, status, content_type, &body);
            continue;
        }
        // Only resolver-dependent requests enter this bounded FIFO. The accept thread keeps
        // serving unrelated reads and static replies while authentication waits on Lua/SQLite.
        let deadline = std::time::Instant::now() + std::time::Duration::from_millis(admission_timeout_ms());
        // Admission is decided before a node-thread exists. `/compact` is answered here while any
        // run or subagent is queued/running: putting it in the writer's queue is what made the
        // node-wide busy guard unreachable behind an active chat run.
        match admission_for(&request, compact_is_busy) {
            Admission::CompactBusy => {
                let _ = respond(&mut stream, 200, "application/json", COMPACT_BUSY_BODY);
            }
            Admission::Run => match admission_tx.try_send((stream, request, deadline)) {
                Ok(()) => {},
                Err(std::sync::mpsc::TrySendError::Full((mut stream, _, _)))
                | Err(std::sync::mpsc::TrySendError::Disconnected((mut stream, _, _))) => {
                    let _ = respond(&mut stream, 503, "application/json",
                        b"{\"error\":\"admission_busy\",\"hint\":\"the admission queue is full or unavailable; retry shortly\"}");
                }
            },
            Admission::ReadControl => {
                let deadline = std::time::Instant::now() + std::time::Duration::from_millis(read_admission_ms());
                READ_WAITING.fetch_add(1, Ordering::Relaxed);
                match read_admission_tx.try_send((stream, request, deadline)) {
                    Ok(()) => {},
                    Err(std::sync::mpsc::TrySendError::Full((mut stream, _, _)))
                    | Err(std::sync::mpsc::TrySendError::Disconnected((mut stream, _, _))) => {
                        READ_WAITING.fetch_sub(1, Ordering::Relaxed);
                        let _ = respond(&mut stream, 503, "application/json", b"{\"error\":\"read_capacity_busy\",\"hint\":\"read/control admission queue is full or unavailable\"}");
                    }
                }
            }
            Admission::Direct => dispatch_http(stream, request, &resolve_tx, deadline),
        }
    }
}

/// Dispatch one parsed request. Resolver waits happen only on the run admission
/// thread; read/control destination waits happen on their separate dispatcher.
/// The scheduler still authenticates before claiming, journaling or executing.
fn dispatch_http(
    mut stream: TcpStream,
    mut request: Request,
    resolve_tx: &std::sync::mpsc::SyncSender<ResolveRequest>,
    deadline: std::time::Instant,
) {
    // `POST /runs` is answered here, without a node-thread: cancellation and status must stay prompt
    // even while every control slot is awaiting a subagent, and the run's state and cancel flag
    // live in the scheduler, not in an interpreter. Only identity resolution touches Lua, and it
    // is bounded by the resolver thread.
    if split_path(&request.path).0 == "/runs" && request.method == "POST" {
        let (status, content_type, body) = handle_runs(&request, resolve_tx, deadline);
        let _ = respond(&mut stream, status, content_type, &body);
        return;
    }
    if split_path(&request.path).0 == "/run-events" && request.method == "POST" {
        let (status, content_type, body) = handle_run_events(&request, resolve_tx, deadline);
        let _ = respond(&mut stream, status, content_type, &body);
        return;
    }
    // Defense in depth for `/compact`: the listener already answers a busy node before this
    // function, but a direct caller (or a run admitted after that check) must not queue the
    // request behind the run. Idle compaction uses the writer lane below, so a run admitted
    // later is serialized behind it instead of executing concurrently on a control thread.
    if is_compact_route(&request) {
        if let Some((status, content_type, body)) = compact_admission(compact_is_busy()) {
            let _ = respond(&mut stream, status, content_type, &body);
            return;
        }
    }
    // Admission. A run goes through the scheduler, which owns its conversation from admission
    // through completion and picks its lane; everything else keeps the old routing. The scheduler
    // decides *and reserves* in one step, so two back-to-back admissions for one conversation
    // cannot both be handed a fresh node-thread - the hole that let a conversation be written twice.
    let is_run = is_run_route(&request);
    // A DEPLOY THAT IS WAITING IS REFUSED A NEW TURN AT THE DOOR (23/11).
    //
    // MEASURED (~/.wasm-agent/sentinel/sentinel.log, 23/11): the deploy for e9a42d20 was held out of this node
    // for twenty-five minutes behind `10 turn(s) admitted and not started`. The refusal this node had
    // (lua/core/agent.lua's gate at the top of a turn) is made inside the turn - so every automatic run that
    // arrived while the deploy waited was first ADMITTED, ordered behind a running one, and counted in
    // `/health`'s `queue`: the state the sentinel can neither verify nor pass over. Asking before admission is
    // what keeps the node able to go idle, and the caller gets its answer in this round trip instead of a queue
    // it cannot see. A person's turn is exempt exactly as it is inside the run (`operator: true`).
    if is_run {
        if let Some(refusal) = deploy_admission_refusal(&request, resolve_tx, deadline) {
            let body = refusal.to_string();
            let _ = respond(&mut stream, 503, "application/json", body.as_bytes());
            return;
        }
    }
    let target = if is_run {
        if split_path(&request.path).0 == "/node/chat" {
            // A peer run is authenticated by its signature, verified ONCE here, before admission,
            // so the conversation and owner come from the verified author and not from a header
            // the caller supplied. The run half uses `wa_node_chat_verified` and does not re-check.
            let body = String::from_utf8_lossy(&request.body).to_string();
            match resolve_peer(resolve_tx, &request.node_headers, &body, deadline) {
                Ok((node_id, role, name)) => {
                    request.routing_session = peer_conversation(&request, &node_id);
                    request.run_class = scheduler::RunClass::Background;
                    request.owner = node_id.clone();
                    request.peer_verified = Some((node_id, role, name));
                }
                Err((status, error, hint)) => {
                    let body = format!("{{\"error\":\"{error}\",\"hint\":\"{hint}\"}}");
                    let _ = respond(&mut stream, status, "application/json", body.as_bytes());
                    return;
                }
            }
        } else {
            match resolve_admission(resolve_tx, &request, deadline) {
                Ok((conversation, owner)) => {
                    request.routing_session = conversation;
                    request.owner = owner;
                }
                Err((status, error, hint)) => {
                    let body = format!("{{\"error\":\"{error}\",\"hint\":\"{hint}\"}}");
                    let _ = respond(&mut stream, status, "application/json", body.as_bytes());
                    return;
                }
            }
        }
        // An explicit UI no-queue intent only narrows admission. Authentication and
        // conversation ownership above remain authoritative; background/peer ordering
        // retains its existing queue policy. Check and claim happen under one lock.
        let if_idle = split_path(&request.path).0 == "/chat"
            && request.run_class == scheduler::RunClass::Interactive
            && serde_json::from_slice::<serde_json::Value>(&request.body).ok()
                .and_then(|body| body.get("if_idle").and_then(serde_json::Value::as_bool)) == Some(true);
        // A maintenance compaction owns the node briefly after a run. Wait for it before admitting
        // the next run; the gate is released after admission.
        let maintenance_gate = compact_gate_for_run(
            std::time::Instant::now() + std::time::Duration::from_secs(30),
        );
        if maintenance_gate.is_none() {
            let _ = respond(&mut stream, 503, "application/json",
                b"{\"error\":\"maintenance_busy\",\"hint\":\"idle compaction is in progress; retry shortly\"}");
            return;
        }
        let admission = if if_idle {
            scheduler::admit_if_idle(&request.routing_session, &request.owner, request.run_class, pick_run_node_thread)
        } else {
            scheduler::admit(&request.routing_session, &request.owner, request.run_class, pick_run_node_thread)
        };
        drop(maintenance_gate);
        match admission {
            scheduler::Decision::Run { run_id, node_thread, cancel, sockets }
            | scheduler::Decision::Behind { run_id, node_thread, cancel, sockets } => {
                if let Some(scheduler) = scheduler::global() {
                    if scheduler.record_request(run_id,&String::from_utf8_lossy(&request.body)).is_err() {
                        scheduler.complete_run(run_id);
                        let _ = respond(&mut stream,503,"application/json",b"{\"error\":\"run_journal_unavailable\"}");
                        return;
                    }
                }
                request.run_id = run_id;
                request.run_cancel = Some(cancel);
                request.run_sockets = Some(sockets);
                node_thread
            }
            scheduler::Decision::Refused(refusal) => {
                let (code, hint) = refusal.as_error();
                if refusal == scheduler::Refusal::SessionBusy {
                    let body = serde_json::json!({"error":code,"hint":hint,"not_started":true,"effect":"none","thread":request.routing_session});
                    let _ = respond(&mut stream, 409, "application/json", body.to_string().as_bytes());
                } else {
                    let body = format!("{{\"error\":\"{code}\",\"hint\":\"{hint}\"}}");
                    let _ = respond(&mut stream, 503, "application/json", body.as_bytes());
                }
                return;
            }
        }
    } else {
        let target = if is_read_route(&request) || is_control_route(&request) {
            choose_read_destination_until(&request, deadline)
        } else { choose_node_thread(&request) };
        match target {
            Some(index) => index,
            None => {
                let _ = respond(&mut stream, 503, "application/json", b"{\"error\":\"read_capacity_busy\",\"hint\":\"read/control admission deadline expired; retry with backoff\"}");
                return;
            }
        }
    };
    let independent = !is_run && (is_read_route(&request) || is_control_route(&request));
    let age_ms = node_thread_age_ms(target);
    if age_ms >= stall_seconds() * 1000 {
        // The node-thread this request needs has not reported progress for longer than any healthy
        // operation takes. Saying so is the whole point: the alternative was an open socket, no bytes,
        // and a client that waits forever.
        let now = STARTED.get().map(|s| s.elapsed().as_millis() as u64).unwrap_or(0);
        let last = STALL_LOGGED_MS.load(Ordering::Relaxed);
        if now.saturating_sub(last) > 30_000 {
            STALL_LOGGED_MS.store(now, Ordering::Relaxed);
            eprintln!(
                "[serve] node-thread {target} has not reported progress for {}s - replying 503",
                age_ms / 1000
            );
        }
        exit_if_every_node_thread_stalled();
        if is_run {
            // The admission is already claimed; the run is not going to start, so give the
            // conversation's place back before refusing.
            scheduler::complete_run(request.run_id);
        }
        if independent { release_read_destination(target); }
        let body = format!(
            "{{\"error\":\"node_thread_stalled\",\"node_thread\":{target},\"stalled_ms\":{age_ms},\"hint\":\"the interpreter has not reported progress; see the node log, and restart it if the run is lost\"}}"
        );
        let _ = respond(&mut stream, 503, "application/json", body.as_bytes());
        return;
    }
    pending_admitted(request.run_id, &request.routing_session, target, "run");
    QUEUED.fetch_add(1, Ordering::Relaxed);
    // A node-thread can retire between selection and delivery. Independent
    // requests reselect within reserved capacity, then refuse boundedly.
    let mut attempt = 0;
    let mut target = target;
    let admitted_run_id = request.run_id;
    let mut pending = Some((stream, request));
    loop {
        let sender = POOL
            .get()
            .and_then(|pool| pool.slots.lock().ok().and_then(|slots| slots.get(target).cloned().flatten()));
        let (mut stream, request) = match pending.take() {
            Some(pair) => pair,
            None => break,
        };
        let sender = match sender {
            Some(sender) => sender,
            None => {
                if is_run {
                    // The conversation's owner retired between admission and delivery. Release
                    // the place rather than hand the run to a node-thread that does not own it.
                    scheduler::complete_run(admitted_run_id);
                    pending_started(admitted_run_id);
                    QUEUED.fetch_sub(1, Ordering::Relaxed);
                    let body = b"{\"error\":\"node_busy\",\"hint\":\"the node-thread retired before the run could start; retry shortly\"}";
                    let _ = respond(&mut stream, 503, "application/json", body);
                    break;
                }
                // Retirement never grants a read permission to queue on a run slot.
                if independent { release_read_destination(target); }
                if independent && attempt < 2 {
                    attempt += 1;
                    if let Some(index) = choose_node_thread(&request) {
                        target = index;
                        pending = Some((stream, request));
                        continue;
                    }
                }
                pending_started(admitted_run_id);
                QUEUED.fetch_sub(1, Ordering::Relaxed);
                let body = b"{\"error\":\"node_busy\",\"hint\":\"the node is answering other requests; retry shortly\"}";
                let _ = respond(&mut stream, 503, "application/json", body);
                break;
            }
        };
        match sender.try_send(Work::Http(stream, request)) {
            Ok(()) => break,
            Err(std::sync::mpsc::TrySendError::Full(work)) => {
                let (mut stream, _request) = unwrap_http(work);
                if independent { release_read_destination(target); }
                if is_run {
                    scheduler::complete_run(admitted_run_id);
                }
                pending_started(admitted_run_id);
                QUEUED.fetch_sub(1, Ordering::Relaxed);
                // A bounded queue: refusing loudly beats an unbounded backlog that every client waits in.
                let body = b"{\"error\":\"node_busy\",\"hint\":\"the node is answering other requests; retry shortly\"}";
                let _ = respond(&mut stream, 503, "application/json", body);
                break;
            }
            Err(std::sync::mpsc::TrySendError::Disconnected(work)) => {
                let pair = unwrap_http(work);
                if is_run {
                    scheduler::complete_run(admitted_run_id);
                    pending_started(admitted_run_id);
                    QUEUED.fetch_sub(1, Ordering::Relaxed);
                    let (mut stream, _request) = pair;
                    let body = b"{\"error\":\"node_busy\",\"hint\":\"the node-thread retired before the run could start; retry shortly\"}";
                    let _ = respond(&mut stream, 503, "application/json", body);
                    break;
                }
                // Retry only independent capacity; no fallback behind a long run.
                if independent { release_read_destination(target); }
                if independent && attempt < 2 {
                    attempt += 1;
                    if let Some(index) = choose_node_thread(&pair.1) {
                        target = index;
                        pending = Some(pair);
                        continue;
                    }
                }
                pending_started(admitted_run_id);
                QUEUED.fetch_sub(1, Ordering::Relaxed);
                let (mut stream, _request) = pair;
                let body = b"{\"error\":\"node_busy\",\"hint\":\"the node is answering other requests; retry shortly\"}";
                let _ = respond(&mut stream, 503, "application/json", body);
                break;
            }
        }
    }
}

/// Recover the HTTP request from a work item a `try_send` handed back. The accept loop only ever sends
/// HTTP work, so a relay item here would be a bug rather than a case to answer.
fn unwrap_http(work: Work) -> (TcpStream, Request) {
    match work {
        Work::Http(stream, request) => (stream, request),
        Work::Relay(_) | Work::Completion { .. } => unreachable!("the accept loop only sends HTTP work"),
    }
}

/// One interpreter's loop. Node-thread 0 also does the housekeeping - relayed work and the sync tick - because
/// that work is a conversation with a peer and belongs where the runs are; a read node-thread does nothing but
/// answer reads.
fn node_thread_loop(
    lua: Core,
    index: usize,
    receiver: std::sync::mpsc::Receiver<Work>,
    agent_ui: PathBuf,
) {
    let mut next_sync = std::time::Instant::now() + std::time::Duration::from_secs(5);
    // Retention runs a minute after boot and then daily, on node-thread 0 only, when the node is quiet.
    let mut next_retention = std::time::Instant::now() + std::time::Duration::from_secs(60);
    // The speech queue's tick (`lua/core/stt.lua`): a `stt_worker` node pumps the calls its worker
    // thread is waiting on, and a producer refreshes the ids it admits. It is one host call when the
    // role is off and a handful of short ones when a call is pending, so it runs every second rather
    // than on the quiet-node cadence the sync tick needs (a worker must answer a segment promptly).
    let mut next_stt = std::time::Instant::now() + std::time::Duration::from_millis(200);
    // A deterministic wedge, for the regression test: the hook stalls node-thread 0 on its first request, which
    // is exactly the shape that was found in the wild. Only node-thread 0, or a node with read node-threads would
    // stall all of them and the test would be measuring itself.
    let test_stall = index == 0 && std::env::var("WASM_AGENT_TEST_STALL_WORKER").is_ok();
    let mut stalled_once = false;
    let mut idle_since = std::time::Instant::now();
    let mut retiring = false;
    loop {
        beat();
        // Local requests first. Peer-relayed work is real work, but it is not the human's request, and
        // putting it in front of the queue is how a peer's slow call made the window say "connecting…".
        let local = receiver.recv_timeout(std::time::Duration::from_millis(100));
        match local {
            Ok(Work::Completion { body, run_id, cancel, sockets }) => {
                pending_started(run_id);
                QUEUED.fetch_sub(1, Ordering::Relaxed);
                begin_work("child completion".into());
                let args: serde_json::Value=serde_json::from_str(&body).unwrap_or_default();
                if let Some(slot)=NODE_THREAD_SESSION.get().and_then(|slots|slots.get(index)) {
                    if let Ok(mut value)=slot.lock() {*value=args["session_id"].as_str().map(str::to_string);}
                }
                if let Some(slot)=NODE_THREAD_RUN.get().and_then(|slots|slots.get(index)) {
                    if let Ok(mut value)=slot.lock() {*value=Some(run_id);}
                }
                IN_RUN.with(|flag| flag.set(true));
                CURRENT_RUN_ID.with(|id| id.set(run_id));
                set_current_run_io(Some(cancel), Some(sockets), format!("run:{run_id}"));
                scheduler::mark_running(run_id);
                begin_run_events(run_id);
                let mut request: serde_json::Value=serde_json::from_str(&body).unwrap_or_default();
                request["cancelled"]=serde_json::json!(run_cancel_requested());
                CURRENT_RUN_ORIGIN.with(|origin|origin.set("completion"));
                if let Err(error) = lua.call_string("wa_completion_run", &[&request.to_string()]) {
                    write_event(&serde_json::json!({"type":"error","error":error}).to_string());
                }
                finish_run_events(run_id);
                CURRENT_RUN_ORIGIN.with(|origin|origin.set("cli"));
                CURRENT_RUN_ID.with(|id| id.set(0));
                set_current_run_io(None,None,String::new());
                IN_RUN.with(|flag| flag.set(false));
                scheduler::complete_run(run_id);
                // The settle retry (compact-not-while-pending, 22/11): a settled code-mode handle, a fired
                // self-wake and a returned child all arrive here, and none of them is a /chat run, so no
                // `node.run_finished` ever asks the idle path again. This is that ask, made where the
                // work settled - the last of it, because the Lua side refuses while any is left.
                settle_idle_compaction(&lua, request["session_id"].as_str().unwrap_or_default());
                if let Some(slot)=NODE_THREAD_SESSION.get().and_then(|slots|slots.get(index)) {
                    if let Ok(mut value)=slot.lock() {*value=None;}
                }
                if let Some(slot)=NODE_THREAD_RUN.get().and_then(|slots|slots.get(index)) {
                    if let Ok(mut value)=slot.lock() {*value=None;}
                }
                end_work();beat();idle_since=std::time::Instant::now();
                continue;
            }
            Ok(Work::Http(mut stream, request)) => {
                // A TURN THAT WAITED PAST THE QUEUE BOUND IS REFUSED BY NAME, NOT STARTED (27/11). It is answered
                // here because this is the one place the entry and the caller's socket exist together: below this
                // line the run is running and the bound no longer means anything.
                if let Some(waited_ms) = pending_waited_ms(request.run_id) {
                    let bound = queue_wait_bound_ms();
                    if queue_entry_expired(waited_ms, bound) {
                        pending_started(request.run_id);
                        QUEUED.fetch_sub(1, Ordering::Relaxed);
                        if is_read_route(&request) || is_control_route(&request) { release_read_destination(index); }
                        if is_run_route(&request) { scheduler::complete_run(request.run_id); }
                        let body = format!(
                            "{{\"error\":\"queue_wait_expired\",\"not_started\":true,\"waited_ms\":{waited_ms},\"wait_bound_ms\":{bound},\"retry_after_seconds\":{QUEUE_WAIT_RETRY_SECONDS},\"effect\":\"none\",\"hint\":\"the node admitted this turn and did not start it within the wait bound, so nothing ran\"}}"
                        );
                        let _ = respond(&mut stream, 503, "application/json", body.as_bytes());
                        beat();
                        idle_since = std::time::Instant::now();
                        continue;
                    }
                }
                if test_stall && !stalled_once {
                    stalled_once = true;
                    eprintln!("[serve] test hook: stalling node-thread 0 on purpose");
                    std::thread::sleep(std::time::Duration::from_secs(3600));
                }
                pending_started(request.run_id);
                QUEUED.fetch_sub(1, Ordering::Relaxed);
                LAST_SERVED_MS.store(now_ms(), Ordering::Relaxed);
                begin_work(format!("{} {}", request.method, request.path));
                if is_read_route(&request) || is_control_route(&request) { release_read_destination(index); }
                // Which session this node-thread holds, so a second run in the same session finds it and queues
                // behind it instead of starting a second writer on the same conversation.
                if let Some(slots) = NODE_THREAD_SESSION.get() {
                    if let Some(slot) = slots.get(index) {
                        if let Ok(mut guard) = slot.lock() {
                            // Only a run holds a conversation. A read or a write does not, and reporting
                            // one would make a read node-thread look like a run node-thread in `/health`.
                            *guard = if is_run_route(&request) && !request.routing_session.is_empty() {
                                Some(request.routing_session.clone())
                            } else {
                                None
                            };
                        }
                    }
                }
                if let Some(slots) = NODE_THREAD_RUN.get() {
                    if let Some(slot) = slots.get(index) {
                        if let Ok(mut guard) = slot.lock() {
                            *guard = if is_run_route(&request) { Some(request.run_id) } else { None };
                        }
                    }
                }
                CURRENT_RUN_ORIGIN.with(|origin|origin.set(if request.run_class==scheduler::RunClass::Background {"background"} else if is_run_route(&request) {"interactive"} else {"control"}));
                IN_RUN.with(|flag| flag.set(is_run_route(&request)));
                if is_run_route(&request) {
                    // Install this run's own cancel flag and socket slot, and mark it running, so a
                    // cancel request reaches the provider reader on this thread and can wake a silent
                    // read, while the lifecycle is observable.
                    set_current_run_io(request.run_cancel.clone(), request.run_sockets.clone(), format!("run:{}", request.run_id));
                    CURRENT_RUN_ID.with(|id|id.set(request.run_id));
                    scheduler::mark_running(request.run_id);
                }
                let replay_run = is_run_route(&request) && request.accept_sse;
                if replay_run && !run_cancel_requested() {
                    begin_run_events(request.run_id);
                }
                if is_run_route(&request) && run_cancel_requested() {
                    // Cancelled while queued: settle its own stream exactly once and never execute.
                    let _ = settle_cancelled_run(&mut stream, &request);
                } else {
                    let _ = handle(&lua, &agent_ui, &mut stream, &request);
                }
                CURRENT_RUN_ORIGIN.with(|origin|origin.set("cli"));
                if replay_run {
                    finish_run_events(request.run_id);
                }
                if is_run_route(&request) {
                    CURRENT_RUN_ID.with(|id|id.set(0));
                    set_current_run_io(None, None, String::new());
                }
                IN_RUN.with(|flag| flag.set(false));
                // The run is over, so release its conversation. This happens for the queued runs too:
                // the owner is held until the last one behind it completes, so the next admission can
                // land anywhere once the backlog is empty. A run whose cancel flag was set settles as
                // `cancelled`, not `completed` - the state is only reported after it actually stopped.
                if is_run_route(&request) {
                    scheduler::complete_run(request.run_id);
                    if split_path(&request.path).0 == "/chat" {
                        emit_run_finished(&request.routing_session, request.run_id);
                    }
                }
                if let Some(slots) = NODE_THREAD_SESSION.get() {
                    if let Some(slot) = slots.get(index) {
                        if let Ok(mut guard) = slot.lock() {
                            *guard = None;
                        }
                    }
                }
                if let Some(slots) = NODE_THREAD_RUN.get() {
                    if let Some(slot) = slots.get(index) {
                        if let Ok(mut guard) = slot.lock() {
                            *guard = None;
                        }
                    }
                }
                end_work();
                beat();
                idle_since = std::time::Instant::now();
                continue;
            }
            Ok(Work::Relay(relay)) => {
                // A peer run that admission routed here. It owns its conversation for exactly as long
                // as it runs, like any other run, and releases it the same way.
                LAST_SERVED_MS.store(now_ms(), Ordering::Relaxed);
                begin_work(format!("relay {} {}", relay.job.method, relay.job.path));
                set_current_run_io(Some(relay.cancel.clone()), Some(relay.sockets.clone()), format!("run:{}", relay.run_id));
                CURRENT_RUN_ID.with(|id|id.set(relay.run_id));
                scheduler::mark_running(relay.run_id);
                CURRENT_RUN_ORIGIN.with(|origin|origin.set("remote"));
                let (status, body) = if run_cancel_requested() { (503, "{\"error\":\"run_cancelled\"}".to_string()) }
                    else { process_relay_job(&lua, &agent_ui, &relay.job, relay.verified.as_ref()) };
                CURRENT_RUN_ORIGIN.with(|origin|origin.set("cli"));
                CURRENT_RUN_ID.with(|id|id.set(0));
                set_current_run_io(None, None, String::new());
                scheduler::complete_run(relay.run_id);
                end_work();
                beat();
                let _ = relay.job.reply.send((status, body));
                idle_since = std::time::Instant::now();
                continue;
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => return,
        }
        if index != 0 {
            // A read node-thread retires itself once it has been idle long enough and the pool is above the warm
            // minimum. It clears its own slot first, so the dispatcher stops choosing it - but it does not
            // return yet: a dispatcher that cloned the sender just before the slot was cleared may still
            // deliver one request, and returning would drop it with the receiver (no reply, and its queue
            // and reservation counters never released). It keeps serving until the last sender is gone,
            // which the channel reports as Disconnected, and returns there.
            if !retiring && idle_since.elapsed().as_secs() >= read_idle_seconds() && node_thread_count() > warm_read_node_threads() + 1 {
                if let Some(pool) = POOL.get() {
                    if let Ok(mut slots) = pool.slots.lock() {
                        if slots.get(index).is_some() {
                            slots[index] = None;
                            pool.retired.fetch_add(1, Ordering::Relaxed);
                            eprintln!("[serve] read node-thread {index} retired after {}s idle", idle_since.elapsed().as_secs());
                        }
                    }
                }
                retiring = true;
            }
            continue;
        }
        // Relayed peer work goes through the same admission as a direct request. A peer run must not
        // bypass the scheduler by arriving on node-thread 0's housekeeping path; `/node/chat` is a run and is
        // forced into the background lane, while the other relay routes are control calls and stay here.
        for job in wa_rendezvous::relay_client::take_jobs() {
            // A request whose caller has already given up is not started: the relay stamped the bound
            // its caller was given, and the responder has already answered it (`relay_client`).
            // Starting it here would be work nobody can collect.
            let expired = job.deadline_ms.map(|at| {
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|elapsed| elapsed.as_millis() as u64)
                    .unwrap_or(0);
                now > at
            }).unwrap_or(false);
            if expired {
                eprintln!("[relay] abandon node-thread rid={} reason=deadline_passed", job.id);
                continue;
            }
            let route = split_path(&job.path).0;
            if !(job.method == "POST" && route == "/node/chat") {
                begin_work(format!("relay {} {}", job.method, job.path));
                // The bound the relay stamped on the request travels with the job. Executing it on this
                // thread is safe for polling because `relay_client` no longer waits for the answer; the
                // context is what stops the work at the bound (the runtime kills its `bash` and cuts a
                // silent read), while `relay_client` has already answered the caller's named timeout.
                install_relay_context(Some(job.cancel.clone()), job.deadline_ms, format!("relay:{}", job.id));
                let (status, body) = process_relay_job(&lua, &agent_ui, &job, None);
                install_relay_context(None, None, String::new());
                end_work();
                beat();
                if job.reply.send((status, body)).is_err() {
                    // Nobody is waiting: the bound passed and the caller was answered with the named
                    // timeout. The result is never delivered as if it were fresh.
                    eprintln!("[relay] late node-thread rid={} reason=answer after the bound, discarded", job.id);
                }
                continue;
            }
            // Verify the peer's signature ONCE here, before admission, so the conversation is keyed by
            // the verified author and the run half never re-verifies (a replay).
            let verified = match verify_peer_sync(&lua, &job.headers, &job.body) {
                Ok(triple) => triple,
                Err(error) => {
                    let _ = job.reply.send((403, format!("{{\"error\":{}}}", json_escape(&error))));
                    continue;
                }
            };
            let conversation = relay_conversation(&job, &verified.0);
            let owner = verified.0.clone();
            let relay_gate = compact_gate_for_run(
                std::time::Instant::now() + std::time::Duration::from_secs(30),
            );
            if relay_gate.is_none() {
                let _ = job.reply.send((503, "{\"error\":\"maintenance_busy\",\"hint\":\"idle compaction is in progress; retry shortly\"}".into()));
                continue;
            }
            let relay_admission = scheduler::admit(&conversation, &owner, scheduler::RunClass::Background, pick_run_node_thread);
            drop(relay_gate);
            match relay_admission {
                scheduler::Decision::Run { run_id, node_thread, cancel, sockets }
                | scheduler::Decision::Behind { run_id, node_thread, cancel, sockets } => {
                    if let Some(scheduler) = scheduler::global() {
                        if scheduler.record_request(run_id,&job.body).is_err() {
                            scheduler.complete_run(run_id);
                            let _ = job.reply.send((503,"{\"error\":\"run_journal_unavailable\"}".into()));
                            continue;
                        }
                    }
                    let sender = POOL
                        .get()
                        .and_then(|pool| pool.slots.lock().ok().and_then(|slots| slots.get(node_thread).cloned().flatten()));
                    match sender {
                        Some(sender) => match sender.try_send(Work::Relay(RelayWork { job, run_id, cancel, sockets, verified: Some(verified) })) {
                            Ok(()) => {}
                            Err(std::sync::mpsc::TrySendError::Full(Work::Relay(relay)))
                            | Err(std::sync::mpsc::TrySendError::Disconnected(Work::Relay(relay))) => {
                                scheduler::complete_run(relay.run_id);
                                let _ = relay.job.reply.send((503, "{\"error\":\"node_busy\",\"hint\":\"the relay run could not be delivered; the peer may retry\"}".into()));
                            }
                            Err(_) => {
                                scheduler::complete_run(run_id);
                            }
                        },
                        None => {
                            scheduler::complete_run(run_id);
                            let _ = job.reply.send((503, "{\"error\":\"node_busy\",\"hint\":\"the relay run could not be delivered; the peer may retry\"}".into()));
                        }
                    }
                }
                scheduler::Decision::Refused(refusal) => {
                    let (code, _) = refusal.as_error();
                    let _ = job.reply.send((503, format!("{{\"error\":\"{code}\"}}")));
                }
            }
        }
        // Housekeeping last, and only when nobody is waiting and the node has been quiet: the sync tick
        // talks to a peer over the network, and on node-thread 0 that means this interpreter stops answering
        // while it does.
        if index == 0 && std::time::Instant::now() >= next_stt && QUEUED.load(Ordering::Relaxed) == 0 {
            next_stt = std::time::Instant::now() + std::time::Duration::from_millis(200);
            if let Err(error) = lua.call_string("wa_stt_tick", &[]) {
                // Once per failure kind is `stt.lua`'s business; this is the last resort for an
                // interpreter that has no such global (an older embedded Lua tree).
                static REPORTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
                if !REPORTED.swap(true, Ordering::Relaxed) {
                    eprintln!("[stt] tick unavailable: {error}");
                }
            }
        }
        let quiet = now_ms().saturating_sub(LAST_SERVED_MS.load(Ordering::Relaxed)) >= 2000;
        // A DEPLOY THAT IS WAITING OR INSTALLING STOPS THE NODE'S OWN HOUSEKEEPING FROM STARTING (23/11, G blocker;
        // Fable's choice over an allow-list after the bound). MEASURED: `sync tick` was named as the holder of six
        // installs and each waited 6-11 minutes on it. A pass already running finishes - the Lua side has its own
        // yield point before the network phase - and a caller that cannot read the signal gets "0", the previous
        // behaviour, with one printed line: a broken reader must not silence the node's sync for ever.
        let deploy_pending = || -> bool {
            match lua.call_string("wa_deploy_pending", &[]) {
                Ok(answer) => answer.trim() == "1",
                Err(error) => {
                    static REPORTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
                    if !REPORTED.swap(true, Ordering::Relaxed) {
                        eprintln!("[sync] wa_deploy_pending unavailable, housekeeping starts as before: {error}");
                    }
                    false
                }
            }
        };
        if std::time::Instant::now() >= next_sync && QUEUED.load(Ordering::Relaxed) == 0 && quiet && !deploy_pending() {
            next_sync = std::time::Instant::now() + std::time::Duration::from_secs(20);
            begin_work("sync tick".to_string());
            if let Err(error) = lua.call_string("wa_sync_tick", &[]) {
                eprintln!("[sync] tick failed: {error}");
            }
            end_work();
            beat();
        }
        if index == 0 && std::time::Instant::now() >= next_retention && QUEUED.load(Ordering::Relaxed) == 0 && quiet && !deploy_pending() {
            next_retention = std::time::Instant::now() + std::time::Duration::from_secs(86_400);
            begin_work("retention".to_string());
            match lua.call_string("wa_retention", &[]) {
                Ok(summary) => eprintln!("[retention] {summary}"),
                Err(error) => eprintln!("[retention] failed: {error}"),
            }
            end_work();
            beat();
        }
    }
}


/// The conversation a relayed peer run belongs to. A `/node/chat` body may name a `thread`; without one
/// the peer's node id is the key, so two calls from one peer serialise instead of racing on one
/// transcript. The peer is already authenticated by its signature before this is called.
fn relay_conversation(job: &wa_rendezvous::relay_client::RelayJob, verified_node_id: &str) -> String {
    if let Some(thread) = serde_json::from_str::<serde_json::Value>(&job.body)
        .ok()
        .and_then(|value| value.get("thread").and_then(|thread| thread.as_str()).map(str::to_string))
        .filter(|thread| !thread.is_empty())
    {
        return thread;
    }
    if verified_node_id.is_empty() {
        String::new()
    } else {
        format!("peer:{verified_node_id}")
    }
}

/// Verify a peer's signature on the node-thread that owns the relay housekeeping path. The result is the
/// verified author, carried to whichever node-thread runs the job so the run never re-verifies.
fn verify_peer_sync(
    lua: &Core,
    headers: &[(String, String)],
    body: &str,
) -> Result<(String, String, String), String> {
    let raw = lua.call_string(
        "wa_verify_peer",
        &[
            &header_of(headers, "x-wa-node"),
            &header_of(headers, "x-wa-pub"),
            &header_of(headers, "x-wa-ts"),
            &header_of(headers, "x-wa-sig"),
            body,
        ],
    )?;
    let value: serde_json::Value = serde_json::from_str(&raw).map_err(|error| error.to_string())?;
    if let Some(error) = value.get("error").and_then(|error| error.as_str()) {
        return Err(error.to_string());
    }
    Ok((
        value.get("node_id").and_then(|value| value.as_str()).unwrap_or_default().to_string(),
        value.get("role").and_then(|value| value.as_str()).unwrap_or("master").to_string(),
        value.get("name").and_then(|value| value.as_str()).unwrap_or_default().to_string(),
    ))
}

/// `WA_MESH=1`, or the operator's own `mesh.enabled` statement in `policy.json`: a peer call that
/// carries a mesh envelope is admitted by the signed fleet roster and its grants, on **whichever
/// carrier** it arrived by. The relay is transport only, so a relayed mesh call and a direct one get
/// the same decision from the same function (`wa_mesh::admission`) and the same audit line.
///
/// Returns `None` when this is not a mesh call, or when this node has no *verified* roster: then the
/// caller's own `/node/call` admission runs exactly as it does today, which is the whole point — a
/// node that has not been bootstrapped keeps the operator pins of its binding.
fn mesh_peer_call(lua: &Core, node_headers: &[(String, String)], body: &str) -> Option<Reply> {
    // The process flag *or* the operator's own `mesh.enabled` in `policy.json`: a node that was turned
    // on by a pushed roster decides by that roster on its next call, without a restart.
    if !wa_mesh::host_call::enabled_at_runtime() {
        return None;
    }
    if !wa_mesh::admission::is_mesh(node_headers) {
        return None;
    }
    let carrier = match wa_mesh::admission::carrier(node_headers) {
        wa_mesh::admission::Transport::Relay => "relay",
        wa_mesh::admission::Transport::Direct => "direct",
    };
    let pairs: Vec<serde_json::Value> = node_headers
        .iter()
        .map(|(name, value)| serde_json::json!([name, value]))
        .collect();
    let request = serde_json::json!({
        "admit": { "headers": pairs, "body": body, "transport": carrier }
    });
    let decision = wa_mesh::host_call::dispatch(&request);
    let string = |field: &str| {
        decision
            .get(field)
            .and_then(|value| value.as_str())
            .unwrap_or_default()
            .to_string()
    };
    let inner_headers = || -> Vec<(String, String)> {
        decision
            .get("inner_headers")
            .and_then(|value| value.as_array())
            .map(|entries| {
                entries
                    .iter()
                    .filter_map(|entry| {
                        let pair = entry.as_array()?;
                        Some((pair.first()?.as_str()?.to_string(), pair.get(1)?.as_str()?.to_string()))
                    })
                    .collect()
            })
            .unwrap_or_default()
    };
    if decision.get("ok").and_then(|value| value.as_bool()) == Some(true) {
        // The roster decided. The caller's own `/node/call` request is what runs, with the roster's
        // admission in force, so `binding.authorize` consults that decision instead of the pins.
        let headers = inner_headers();
        let inner_body = string("inner_body");
        // The sixth argument: the attestation the mount signed after `authorize()` allowed *this*
        // call. It is what lets a managed node admit the call by the mesh's verb instead of by its
        // legacy capability list (`lua/core/server.lua`, `wa_node_call`; docs/MESH.md §9). Without
        // one — a node with no verified roster, or a caller that is not a fleet member — nothing
        // widens.
        let attestation = decision
            .get("attestation")
            .map(|value| value.to_string())
            .unwrap_or_default();
        mesh_admit_in_lua(lua, &decision);
        let answer = match lua.call_string(
            "wa_node_call",
            &[
                &inner_body,
                &header_of(&headers, "x-wa-node"),
                &header_of(&headers, "x-wa-pub"),
                &header_of(&headers, "x-wa-ts"),
                &header_of(&headers, "x-wa-sig"),
                &attestation,
            ],
        ) {
            Ok(answer) => answer,
            Err(error) => {
                lua.rollback();
                // A failed call must not leave the roster's one-shot admission behind: the node's own
                // admission now accepts an attested caller only while it is in force (docs/MESH.md §9
                // item 2), so the handoff has to end when the call does, however it ended.
                mesh_clear_in_lua(lua);
                error_body(&error)
            }
        };
        mesh_clear_in_lua(lua);
        if carrier == "relay" {
            // The relay drops response headers, so a relayed answer carries its signature inside the
            // body — the same signed message the direct path puts in `x-wa-sig`.
            let caller = string("caller_node_id");
            let reply = serde_json::json!({
                "schema": 1u32,
                "request_id": string("request_id"),
                "from_node_id": caller,
                "ok": true,
                "status": 200u16,
                "body": answer,
                "verb": string("verb"),
            })
            .to_string();
            let sealed = wa_mesh::host_call::dispatch(&serde_json::json!({
                "seal": { "reply": reply, "caller": caller, "transport": "relay" }
            }));
            let sealed_body = sealed.get("body").and_then(|value| value.as_str()).unwrap_or_default();
            return Some((200, "application/json", sealed_body.as_bytes().to_vec()));
        }
        return Some((200, "application/json", answer.into_bytes()));
    }
    match decision.get("error").and_then(|value| value.as_str()) {
        Some("mesh_refused") => {
            let payload = decision
                .get("answer")
                .and_then(|value| value.as_str())
                .unwrap_or("{\"error\":\"mesh_denied\"}")
                .to_string();
            let status = decision.get("status").and_then(|value| value.as_u64()).unwrap_or(200) as u16;
            Some((status, "application/json", payload.into_bytes()))
        }
        // No verified roster on this node: today's pins decide, with the caller's own request.
        Some("mesh_legacy") => {
            let headers = inner_headers();
            let answer = match lua.call_string(
                "wa_node_call",
                &[
                    &string("inner_body"),
                    &header_of(&headers, "x-wa-node"),
                    &header_of(&headers, "x-wa-pub"),
                    &header_of(&headers, "x-wa-ts"),
                    &header_of(&headers, "x-wa-sig"),
                ],
            ) {
                Ok(answer) => answer,
                Err(error) => {
                    lua.rollback();
                    error_body(&error)
                }
            };
            Some((200, "application/json", answer.into_bytes()))
        }
        _ => None,
    }
}

fn error_body(error: &str) -> String {
    format!("{{\"error\":{}}}", json_escape(error))
}

/// Tell the interpreter which decision is executing, so the node's own admission (`binding.lua`)
/// consults the roster instead of the operator pins. `binding.lua` may not be loaded yet on this
/// interpreter; it is loaded on demand, once.
fn mesh_admit_in_lua(lua: &Core, decision: &serde_json::Value) {
    let admission = serde_json::json!({
        "node_id": decision.get("caller_node_id").cloned().unwrap_or_default(),
        "public_key": decision.get("caller_public_key").cloned().unwrap_or_default(),
        "capability": decision.get("capability").cloned().unwrap_or_default(),
        "request_id": decision.get("request_id").cloned().unwrap_or_default(),
        "name": decision.get("caller_name").cloned().unwrap_or_default(),
        "level": decision.get("caller_level").cloned().unwrap_or_default(),
    })
    .to_string();
    if lua.call_string("wa_mesh_admit", &[&admission]).is_ok() {
        return;
    }
    lua.rollback();
    if lua.call_string("dofile", &["lua/core/binding.lua"]).is_err() {
        lua.rollback();
        eprintln!("[mesh] the roster decided, but binding.lua could not be loaded to carry the admission");
        return;
    }
    if lua.call_string("wa_mesh_admit", &[&admission]).is_err() {
        lua.rollback();
        eprintln!("[mesh] the roster decided, but the admission could not be handed to binding.lua");
    }
}

fn mesh_clear_in_lua(lua: &Core) {
    if lua.call_string("wa_mesh_clear", &[&""]).is_err() {
        lua.rollback();
    }
}

// Match wa_node_call's signed handle and read-only watch routes. These
// protocol bodies name a route instead of a capability; neither is a wildcard.
// The inner body remains untouched and Lua still verifies its signature and target.
fn mesh_ticket_capability(request: &serde_json::Value) -> Option<&str> {
    match request.get("capability") {
        Some(capability) => capability.as_str(),
        None => match request.get("route")?.as_str()? {
            "handle" => Some("bash"),
            "session_watch" => Some("session_watch"),
            _ => None,
        },
    }
}

#[test]
fn signed_watch_requires_its_own_ticket() {
    use serde_json::json;
    assert_eq!(mesh_ticket_capability(&json!({"route":"session_watch", "args":{"action":"running"}})), Some("session_watch"));
    assert_eq!(mesh_ticket_capability(&json!({"route":"session_watch", "capability":"read"})), Some("read"));
    assert_eq!(mesh_ticket_capability(&json!({"route":"session_watch", "capability":false})), None);
    assert_eq!(mesh_ticket_capability(&json!({"route":"session_start"})), None);
}

#[test]
fn signed_handle_requires_bash_ticket() {
    use serde_json::json;
    assert_eq!(mesh_ticket_capability(&json!({"route":"handle"})), Some("bash"));
    assert_eq!(mesh_ticket_capability(&json!({"route":"handle", "capability":"read"})), Some("read"));
    assert_eq!(mesh_ticket_capability(&json!({"route":"handle", "capability":false})), None);
    assert_eq!(mesh_ticket_capability(&json!({"route":"other"})), None);
}

/// The mesh listener's local hop: run a call the roster already admitted. The ticket is the proof, and
/// it is single-use; a request without one is not answered at all.
fn mesh_admitted(lua: &Core, node_headers: &[(String, String)], body: &str) -> Reply {
    let ticket_id = header_of(node_headers, "x-wa-mesh-ticket");
    let ticket = match wa_mesh::admission::tickets::take(&ticket_id) {
        Some(ticket) => ticket,
        None => return (403, "application/json", b"{\"error\":\"not_mesh_ticket\"}".to_vec()),
    };
    // The body must be the request the ticket was minted for.
    let request = serde_json::from_str::<serde_json::Value>(body).ok();
    if request.as_ref().and_then(mesh_ticket_capability) != Some(ticket.capability.as_str()) {
        return (403, "application/json", b"{\"error\":\"not_mesh_ticket\"}".to_vec());
    }
    let admission = serde_json::json!({
        "node_id": ticket.caller_node_id,
        "public_key": ticket.caller_public_key,
        "capability": ticket.capability,
        "request_id": ticket.request_id,
        "name": "",
        "level": serde_json::Value::Null,
    })
    .to_string();
    if lua.call_string("wa_mesh_admit", &[&admission]).is_err() {
        lua.rollback();
        let _ = lua.call_string("dofile", &["lua/core/binding.lua"]);
        if lua.call_string("wa_mesh_admit", &[&admission]).is_err() {
            lua.rollback();
            return (503, "application/json", b"{\"error\":\"mesh_admission_unavailable\"}".to_vec());
        }
    }
    let ts = header_of(node_headers, "x-wa-ts");
    let signature = header_of(node_headers, "x-wa-sig");
    // The direct listener minted this ticket from a call it admitted; it also signed the attestation
    // that carries that decision to the node's own admission (docs/MESH.md §9).
    let answer = match lua.call_string(
        "wa_node_call",
        &[body, &ticket.caller_node_id, &ticket.caller_public_key, &ts, &signature, &ticket.attestation],
    ) {
        Ok(answer) => answer,
        Err(error) => {
            lua.rollback();
            // The admission ends with the call, even when the call failed (docs/MESH.md §9 item 2).
            mesh_clear_in_lua(lua);
            error_body(&error)
        }
    };
    mesh_clear_in_lua(lua);
    (200, "application/json", answer.into_bytes())
}

/// Process a request that arrived over the relay. Streaming routes are captured
/// rather than written to a socket, so the peer gets the events and can replay
/// them locally.
fn process_relay_job(
    lua: &Core,
    ui: &std::path::Path,
    job: &wa_rendezvous::relay_client::RelayJob,
    verified: Option<&(String, String, String)>,
) -> (u16, String) {
    let ui = ui.to_path_buf();
    let job = wa_rendezvous::relay_client::RelayJob {
        id: job.id.clone(),
        method: job.method.clone(),
        path: job.path.clone(),
        headers: job.headers.clone(),
        body: job.body.clone(),
        reply: job.reply.clone(),
        deadline_ms: job.deadline_ms,
        budget_ms: job.budget_ms,
        cancel: job.cancel.clone(),
    };
    let (route, _query) = split_path(&job.path);
    // The relay is untrusted transport, never a tunnel into unauthenticated local UI APIs.
    if job.method != "POST" || !matches!(route.as_str(), "/node/call" | "/node/chat" | "/sync/push") {
        return (403, "{\"error\":\"relay_route_forbidden\"}".into());
    }
    let session = header_of(&job.headers, "x-wa-session");

    if route == "/node/chat" && job.method == "POST" {
        let text = job.body.clone();
        let events = capture_events(|| {
            // A relayed peer run whose signature was verified before admission uses the verified-author
            // entry point and does not re-verify; a second check of the same signed request is a replay.
            let result = match verified {
                Some((node_id, role, name)) => lua.call_string(
                    "wa_node_chat_verified",
                    &[node_id.as_str(), role.as_str(), name.as_str(), text.as_str()],
                ),
                None => {
                    let from = header_of(&job.headers, "x-wa-node");
                    let public_key = header_of(&job.headers, "x-wa-pub");
                    let ts = header_of(&job.headers, "x-wa-ts");
                    let signature = header_of(&job.headers, "x-wa-sig");
                    lua.call_string(
                        "wa_node_chat",
                        &[from.as_str(), public_key.as_str(), ts.as_str(), signature.as_str(), text.as_str()],
                    )
                }
            };
            if let Err(error) = result {
                write_event(&format!("{{\"type\":\"error\",\"error\":{}}}", json_escape(&error)));
            }
            write_event("{\"type\":\"done\"}");
        });
        return (200, events);
    }
    if route == "/chat" && job.method == "POST" {
        let text = job.body.clone();
        let node = header_of(&job.headers, "x-wa-node");
        let events = capture_events(|| {
            if let Err(error) = lua.call_string("wa_reply_stream", &[text.as_str(), session.as_str(), node.as_str()]) {
                lua.rollback();
                write_event(&format!("{{\"type\":\"error\",\"error\":{}}}", json_escape(&error)));
            }
            write_event("{\"type\":\"done\"}");
        });
        return (200, events);
    }

    let session = header_of(&job.headers, "x-wa-session");
    // A relayed job never reaches /operations or /operation (the route list above refuses everything
    // else), and the relay carries no conversation: it names none rather than inventing one.
    match dispatch(lua, &ui, &job.method, &job.path, &job.headers, &job.body, &session, "") {
        Some((status, _content_type, body)) => (status, String::from_utf8_lossy(&body).to_string()),
        None => (404, "{\"error\":\"not_found\"}".to_string()),
    }
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|window| window == needle)
}

/// Routes a peer reaches across the network. Each one carries its own node signature, verified by Lua
/// before anything runs, so the caller's Host is whatever address the peer dialled, never ours.
fn is_signed_peer_route(route: &str) -> bool {
    matches!(route, "/node/call" | "/node/chat" | "/sync/push" | "/sync/head")
}

/// Only this machine's own pages and local tools may talk to the node. A browser marks every request
/// from another site (`Sec-Fetch-Site: cross-site`, a foreign `Origin`), and a DNS-rebinding page still
/// sends its own name as `Host`, so all three are checked on every route that can read or act.
/// Static UI files only need the Host check (rebinding), so a link from elsewhere still opens the UI.
/// `WASM_AGENT_ALLOWED_HOSTS` (comma list of `host:port`) admits a trusted proxy or tunnel name.
fn admit_origin(request: &Request, port: u16) -> Result<(), &'static str> {
    let route = split_path(&request.path).0;
    if is_signed_peer_route(&route) {
        return Ok(());
    }
    let host = header_of(&request.node_headers, "host").to_ascii_lowercase();
    let allowed = std::env::var("WASM_AGENT_ALLOWED_HOSTS").unwrap_or_default().to_ascii_lowercase();
    let local_host = host == format!("127.0.0.1:{port}")
        || host == format!("localhost:{port}")
        || host == format!("[::1]:{port}")
        || allowed.split(',').map(str::trim).any(|name| !name.is_empty() && name == host);
    if !local_host {
        return Err("host");
    }
    if request.method == "GET" && static_route(&route) {
        return Ok(());
    }
    if header_of(&request.node_headers, "sec-fetch-site") == "cross-site" {
        return Err("cross_site");
    }
    let origin = header_of(&request.node_headers, "origin").to_ascii_lowercase();
    if !origin.is_empty() && origin != format!("http://{host}") && origin != format!("https://{host}") {
        return Err("origin");
    }
    Ok(())
}

/// A file the UI ships (anything with an extension, or the index) - not an API route.
fn static_route(route: &str) -> bool {
    route == "/" || route.is_empty() || route.rsplit('/').next().is_some_and(|last| last.contains('.'))
}

fn header_of(headers: &[(String, String)], name: &str) -> String {
    headers
        .iter()
        .find(|(key, _)| key == name)
        .map(|(_, value)| value.clone())
        .unwrap_or_default()
}

fn query_value(query: &str, key: &str) -> String {
    let prefix = format!("{key}=");
    query
        .split('&')
        .find_map(|pair| pair.strip_prefix(prefix.as_str()))
        .map(percent_decode)
        .unwrap_or_default()
}

/// `%XX` -> byte, the inverse of the window's `encodeURIComponent`. Values were handed to Lua still
/// encoded, so `session?id=child%3Anative-browser-child` never matched the stored `child:...` id: every
/// child session answered `unknown_session` and a window opened on one never became ready (release
/// gate, recoveryWindows, 04/11). `+` stays `+` (encodeURIComponent never writes it); a malformed escape
/// or a result that is not UTF-8 keeps the raw text rather than guessing.
fn percent_decode(raw: &str) -> String {
    if !raw.contains('%') { return raw.to_string(); }
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = |b: u8| (b as char).to_digit(16);
            match (bytes.get(i + 1).copied().and_then(hex), bytes.get(i + 2).copied().and_then(hex)) {
                (Some(h), Some(l)) => { out.push((h * 16 + l) as u8); i += 3; continue; }
                _ => return raw.to_string(),
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| raw.to_string())
}

#[cfg(test)]
mod query_value_tests {
    use super::{percent_decode, query_value};
    #[test]
    fn encoded_values_are_decoded_and_odd_ones_kept() {
        assert_eq!(query_value("id=child%3Anative-browser-child&x=1", "id"), "child:native-browser-child");
        assert_eq!(query_value("a=1&id=plain", "id"), "plain");
        assert_eq!(query_value("id=", "id"), "");
        assert_eq!(query_value("other=1", "id"), "");
        assert_eq!(percent_decode("C%3A%5CUsers%5Cx%20y"), "C:\\Users\\x y");
        assert_eq!(percent_decode("caf%C3%A9"), "caf\u{e9}");
        assert_eq!(percent_decode("a+b"), "a+b");
        assert_eq!(percent_decode("bad%zz"), "bad%zz");
        assert_eq!(percent_decode("cut%4"), "cut%4");
        assert_eq!(percent_decode("%FF"), "%FF");
    }
}

#[cfg(test)]
mod pending_queue_tests {
    use super::{pending_admitted, pending_snapshot, pending_started, queue_entry_expired, queue_wait_bound_ms};

    /// THE RUN BOUND ITSELF (27/11): equal counts as expired (the entry waited the whole bound), and 0 is the
    /// documented operator choice of no bound - the shape `WA_DEPLOY_HOLD_BOUND=0` uses on the sentinel side.
    #[test]
    fn a_run_is_expired_only_at_or_past_the_bound() {
        assert!(!queue_entry_expired(119_000, 120_000));
        assert!(queue_entry_expired(120_000, 120_000));
        assert!(queue_entry_expired(121_000, 120_000));
        assert!(!queue_entry_expired(u64::MAX, 0), "0 is the unbounded choice, not an instant expiry");
        assert_eq!(queue_wait_bound_ms(), 120_000, "the default is 120 s weighted in ms; a move must be deliberate");
    }

    /// The registry answers "who is queued": the conversation, the node-thread and the kind. A run that is
    /// given its place back, or that a node-thread starts, is not waiting any more - and an id of 0 (a read or
    /// a control route) is never recorded at all.
    #[test]
    fn a_queued_run_is_named_until_it_starts() {
        pending_admitted(77_001, "session-aaaa", 0, "run");
        pending_admitted(77_002, "session-bbbb", 2, "completion");
        pending_admitted(0, "session-ignored", 0, "run");
        let queued = pending_snapshot();
        let first = queued.iter().find(|entry| entry.run_id == 77_001).expect("run 77001 is queued");
        assert_eq!(first.session, "session-aaaa");
        assert_eq!(first.node_thread, 0);
        assert_eq!(first.kind, "run");
        assert!(queued.iter().any(|entry| entry.run_id == 77_002 && entry.kind == "completion"));
        assert!(!queued.iter().any(|entry| entry.run_id == 0), "a request that is not a run is not a queued turn");
        // One entry per run: a second registration of the same id cannot double-count the queue.
        pending_admitted(77_001, "session-aaaa", 0, "run");
        assert_eq!(pending_snapshot().iter().filter(|entry| entry.run_id == 77_001).count(), 1);
        pending_started(77_001);
        assert!(!pending_snapshot().iter().any(|entry| entry.run_id == 77_001), "a started run is not queued");
        pending_started(77_002);
        assert!(pending_snapshot().is_empty(), "an emptied queue reports nothing");
    }

    /// What `/health` publishes: the count, how many of them a reader can check against a pause record, and one
    /// entry per queued run. `named` is the number that makes a hold line actionable - `hold: 10 turn(s)` was
    /// the number that did not.
    #[test]
    fn the_health_answer_names_the_queued_conversations() {
        use super::{queue_sessions_health, PendingRun};
        let pending = vec![
            PendingRun { run_id: 1, session: "session-one".into(), node_thread: 0, since_ms: 0, kind: "run" },
            PendingRun { run_id: 2, session: String::new(), node_thread: 3, since_ms: 0, kind: "completion" },
        ];
        let answer = queue_sessions_health(&pending);
        assert_eq!(answer["count"], serde_json::json!(2));
        assert_eq!(answer["named"], serde_json::json!(1));
        assert_eq!(answer["truncated"], serde_json::json!(false));
        let entries = answer["entries"].as_array().expect("entries");
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0]["session"], serde_json::json!("session-one"));
        assert_eq!(entries[0]["node_thread"], serde_json::json!(0));
        assert_eq!(entries[1]["session"], serde_json::json!(""));
        // An empty queue is an empty answer, not a missing key: a reader that finds no `entries` cannot tell
        // "nothing is queued" from "this node is too old to say".
        let empty = queue_sessions_health(&[]);
        assert_eq!(empty["count"], serde_json::json!(0));
        assert_eq!(empty["entries"].as_array().map(Vec::len), Some(0));
    }
}

#[cfg(test)]
mod deploy_door_tests {
    use super::deploy_refusal_body;
    use serde_json::json;

    fn answer() -> serde_json::Value {
        json!({"waiting": true, "code": "deploy_waiting",
            "refusal": "deploy_waiting: waiting for the install of 8082b42e1111 (deploy request 1795402546196179687-2690687, asked 3s ago). ...",
            "redacted": "deploy_waiting: this node is waiting for or installing a new build. ...",
            "to": "8082b42e11112222333344445555666677778888",
            "id": "1795402546196179687-2690687", "source": "request"})
    }

    /// An unauthenticated caller is told the reason, that nothing ran, and when to look again - and NOTHING that
    /// identifies the install (23/11, Fable's review 2). The refusals are answered before the credential is
    /// resolved, so this is the only thing standing between an anonymous request and the commit it would install.
    #[test]
    fn an_anonymous_caller_never_learns_the_commit() {
        let body = deploy_refusal_body(&answer(), false);
        assert_eq!(body["error"], json!("deploy_waiting"));
        assert_eq!(body["not_started"], json!(true));
        assert!(body["retry_after_seconds"].as_u64().is_some_and(|value| value > 0));
        assert!(body.get("target").is_none() && body.get("request").is_none() && body.get("source").is_none(),
            "no target, no request id, no lane: {body}");
        let hint = body["hint"].as_str().unwrap_or("");
        assert!(hint.contains("deploy_waiting"), "the reason is still named: {hint}");
        assert!(!hint.contains("8082b42e"), "not the commit: {hint}");
        assert!(!hint.contains("1795402546196179687"), "not the request id: {hint}");
    }

    /// A caller whose credential resolved gets the actionable answer - and still no more than what `wa-sentinel
    /// status` and `/health`'s `sentinel` section already show.
    #[test]
    fn an_authenticated_caller_is_told_which_install_and_which_request() {
        let body = deploy_refusal_body(&answer(), true);
        assert_eq!(body["target"], json!("8082b42e11112222333344445555666677778888"));
        assert_eq!(body["request"], json!("1795402546196179687-2690687"));
        assert_eq!(body["source"], json!("request"));
        assert_eq!(body["effect"], json!("none"));
        assert!(body["hint"].as_str().unwrap_or("").contains("8082b42e"), "the commit is in the full sentence");
    }
}

fn split_path(path: &str) -> (String, String) {
    match path.split_once('?') {
        Some((route, query)) => (route.to_string(), query.to_string()),
        None => (path.to_string(), String::new()),
    }
}

/// A parsed request, so the accept thread can decide whether answering it needs the
/// interpreter before handing it over.
struct Request {
    method: String,
    path: String,
    session: String,
    /// The conversation this run writes, resolved before admission. The body's `thread` is the
    /// conversation; `x-wa-session` is a credential and is never used as one. When the body names no
    /// thread the resolver returns the session `agent_for` would resume, so the scheduler owns the real
    /// id rather than an empty key.
    routing_session: String,
    /// The lane this run belongs to. Set from `X-WA-Run-Class`, which can only demote: see
    /// `scheduler::RunClass::from_header`. A non-run request's class is never consulted.
    run_class: scheduler::RunClass,
    /// The admission id assigned when this request is admitted as a run (0 for anything else).
    /// It is the run's identity in `/health` and in the node log, so "which run is on which
    /// node-thread" is answerable without reading a conversation.
    run_id: u64,
    /// The authenticated owner of this run, resolved before admission. `/runs cancel` is scoped by
    /// it, so one user can never cancel another's run.
    owner: String,
    /// This run's own cancel flag. Installed as the node-thread's current-run context so the runtime's
    /// provider reader can observe a cancellation request on the thread blocked in the model call.
    run_cancel: Option<Arc<AtomicBool>>,
    /// A peer run's verified author `(node_id, role, name)`. Set only when the signature was verified
    /// at admission; the run uses `wa_node_chat_verified` and never re-verifies (which would be a
    /// replay). The conversation and owner come from this, never from the raw `x-wa-node` header.
    peer_verified: Option<(String, String, String)>,
    /// This run's own socket slot, held from admission through settlement so a cancel on the accept
    /// thread can wake this run's silent provider read without touching the next queued run's.
    run_sockets: Option<crate::subagents::SocketSlot>,
    node_headers: Vec<(String, String)>,
    body: Vec<u8>,
    accept_sse: bool,
}

/// Internal bounded enqueue. Lua owns eligibility and the durable outbox;
/// scheduler owns same-session serialization and cancellation. No loopback HTTP.
pub(crate) fn enqueue_completion(body: &str) -> serde_json::Value {
    let args: serde_json::Value = match serde_json::from_str(body) {
        Ok(args) => args, Err(_) => return serde_json::json!({"error":"invalid_completion", "not_started":true}),
    };
    let session=args["session_id"].as_str().unwrap_or_default();
    let owner=args["owner"].as_str().unwrap_or_default();
    if session.is_empty() || owner.is_empty() || POOL.get().is_none() {
        return serde_json::json!({"error":"completion_runtime_unavailable","not_started":true});
    }
    // A stall is provisional. Close the race with a new writer after Lua's
    // claim check; keep the incident in the outbox, not behind that writer.
    let admitted = if args["kind"] == "child_stalled" {
        scheduler::admit_if_idle(session,owner,scheduler::RunClass::Background,pick_run_node_thread)
    } else {
        scheduler::admit(session,owner,scheduler::RunClass::Background,pick_run_node_thread)
    };
    // NAMED, EVERY TIME (r8, 24/11). MEASURED on the live node: after the boot at 04:37:03Z not one self_wake was ever
    // delivered - the claims were accepted (`dispatching`, attempts 1) and the journal said nothing at all about them,
    // so the link that dropped the item could not be identified. This is that link's own line: what was admitted, to
    // which node-thread, and the refusal by name when there was one.
    match &admitted {
        scheduler::Decision::Run { node_thread, run_id, .. } =>
            eprintln!("[completion] admitted run {run_id} of session {session} to node-thread {node_thread}"),
        scheduler::Decision::Behind { node_thread, run_id, .. } =>
            eprintln!("[completion] admitted run {run_id} of session {session} BEHIND, node-thread {node_thread}"),
        scheduler::Decision::Refused(reason) =>
            eprintln!("[completion] refused for session {session}: {}", reason.as_error().0),
    }
    match admitted {
        scheduler::Decision::Run {run_id,node_thread,cancel,sockets}
        | scheduler::Decision::Behind {run_id,node_thread,cancel,sockets} => {
            let recorded=scheduler::global().is_some_and(|s| s.record_request(run_id,body).is_ok());
            if !recorded {scheduler::complete_run(run_id);return serde_json::json!({"error":"run_journal_unavailable","not_started":true});}
            let sender=POOL.get().and_then(|pool| pool.slots.lock().ok().and_then(|slots| slots.get(node_thread).cloned().flatten()));
            pending_admitted(run_id, session, node_thread, "completion");
            QUEUED.fetch_add(1,Ordering::Relaxed);
            if sender.is_some_and(|s| s.try_send(Work::Completion {body:body.to_string(),run_id,cancel,sockets}).is_ok()) {
                serde_json::json!({"accepted":true,"run_id":run_id,"run_key":run_id.to_string()})
            } else {
                pending_started(run_id);QUEUED.fetch_sub(1,Ordering::Relaxed);scheduler::complete_run(run_id);
                serde_json::json!({"error":"completion_queue_full","not_started":true})
            }
        }
        scheduler::Decision::Refused(reason) => serde_json::json!({"error":reason.as_error().0,"not_started":true}),
    }
}

/// One unit of work a node-thread can be handed. HTTP requests and relayed peer requests travel the same
/// queue and the same admission, so a peer run can no longer bypass the scheduler by arriving on
/// node-thread 0's housekeeping path.
enum Work {
    Completion { body: String, run_id: u64, cancel: Arc<AtomicBool>, sockets: crate::subagents::SocketSlot },
    Http(TcpStream, Request),
    Relay(RelayWork),
}

/// A relayed run admitted on the accept-thread side of the relay: the job, its admission id, and its
/// own cancel flag, so it settles exactly like a local run. `verified` is the peer author verified
/// before admission, so the run half never re-verifies.
struct RelayWork {
    job: wa_rendezvous::relay_client::RelayJob,
    run_id: u64,
    cancel: Arc<AtomicBool>,
    sockets: crate::subagents::SocketSlot,
    verified: Option<(String, String, String)>,
}

/// Read one request off the socket. `None` means the peer closed.
fn read_request(stream: &mut TcpStream) -> std::io::Result<Option<Request>> {
    let mut data = Vec::new();
    let mut chunk = [0u8; 16384];
    // One deadline for the whole request, not only per read: this runs on the accept thread, and a
    // client trickling a byte every few seconds would otherwise hold every other request (and /health)
    // for as long as it liked.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    loop {
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return Ok(None);
        }
        let _ = stream.set_read_timeout(Some(left.min(std::time::Duration::from_secs(5))));
        let read = stream.read(&mut chunk)?;
        if read == 0 {
            return Ok(None);
        }
        data.extend_from_slice(&chunk[..read]);
        if let Some(end) = find(&data, b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&data[..end]).to_string();
            let mut lines = head.lines();
            let mut request = lines.next().unwrap_or("").split_whitespace();
            let method = request.next().unwrap_or("").to_string();
            let path = request.next().unwrap_or("/").to_string();
            let mut length = 0usize;
            let mut session = String::new();
            let mut accept_sse = false;
            let mut run_class = scheduler::RunClass::Interactive;
            let mut node_headers: Vec<(String, String)> = Vec::new();
            for line in lines {
                let lower = line.to_ascii_lowercase();
                if let Some(value) = lower.strip_prefix("content-length:") {
                    length = value.trim().parse().unwrap_or(0);
                } else if let Some(value) = lower.strip_prefix("x-wa-session:") {
                    session = value.trim().to_string();
                } else if let Some(value) = lower.strip_prefix("x-wa-run-class:") {
                    // One-way marker: `background` demotes, everything else (including `interactive`)
                    // keeps the default. No header value can grant the interactive reserve.
                    run_class = scheduler::RunClass::from_header(value);
                } else if lower.starts_with("accept:") && lower.contains("text/event-stream") {
                    accept_sse = true;
                } else if let Some((key, value)) = lower.split_once(':') {
                    if key.trim().starts_with("x-wa-") || matches!(key.trim(), "host" | "origin" | "sec-fetch-site" | "content-type") {
                        node_headers.push((key.trim().to_string(), value.trim().to_string()));
                    }
                }
            }
            if length > 4_000_000 || end > 65536 { return Ok(None); }
            if data.len() >= end + 4 + length {
                let body = data[end + 4..end + 4 + length].to_vec();
                return Ok(Some(Request {
                    method,
                    path,
                    // This boot's local token is the master: Lua sees it as "" (crate::local_token).
                    session: crate::local_token::credential_for_lua(session),
                    // Filled in by admission, from the Lua resolver: the conversation is the body's
                    // `thread` (or the session an unnamed run resumes), never the credential.
                    routing_session: String::new(),
                    run_class,
                    run_id: 0,
                    owner: String::new(),
                    run_cancel: None,
                    peer_verified: None,
                    run_sockets: None,
                    node_headers,
                    body,
                    accept_sse,
                }));
            }
        }
        if data.len() > 4_000_000 {
            return Ok(None);
        }
    }
}

// The static tier (`serve_static`): the guard below, `content_type`, and the program that serves the same
// bytes all live there now, so the door and the program cannot disagree about what a path may name.
use crate::serve_static::ui_file;
// refuses a traversal travels with the answer, so the program and the door cannot disagree about it.

/// Answered on the accept thread, without the interpreter: the two facts a node is
/// asked for when it looks unwell, and the files the window needs to redraw itself.
/// Anything else - including an unknown route - goes to the agent thread.
fn static_reply(ui: &std::path::Path, request: &Request) -> Option<Reply> {
    let (route, _query) = split_path(&request.path);
    if route == "/health" {
        // THE SENTINEL'S POLL, and only that: no credential and no session named is the node supervisor's
        // own question ("is anything overdue?"), which needs no interpreter. A request that names a
        // session, or carries a credential, is a CALLER's question and goes to the agent thread, where the
        // credential is resolved - the query string is not an identity (session isolation, item 6 round 4).
        let asked = query_value(&_query, "session_id");
        if asked.is_empty() && header_of(&request.node_headers, "x-wa-session").is_empty() {
            return Some((200, "application/json", health_body("")));
        }
        return None;
    }
    if route == "/version" {
        return Some((200, "application/json", version_body(ui).into_bytes()));
    }
    if route == "/log" {
        // Best effort by design: the page is already in trouble when it calls this, and a reporter that can
        // fail loudly is worse than one that quietly records. The node log gets it too, so it is visible
        // while it is happening and not only afterwards.
        let text = String::from_utf8_lossy(&request.body).chars().take(2000).collect::<String>();
        if !text.trim().is_empty() {
            eprintln!("[ui] page reported: {text}");
            if let Ok(mut slot) = UI_ERROR.lock() {
                *slot = Some((text, now_ms()));
            }
        }
        return Some((200, "application/json", b"{\"ok\":true}".to_vec()));
    }
    let relative = if route == "/" || route.is_empty() {
        "index.html".to_string()
    } else {
        route.trim_start_matches('/').to_string()
    };
    // THE STATIC TIER, WHEN AN OPERATOR NAMED ITS PROGRAM (ready-serve-own-program.md): the bytes answer
    // from the process that owns them. An unset switch is today's path, unchanged, below.
    if let Some(answer) = crate::serve_static::fetch(&relative) {
        return match answer {
            // The program's own answer, with its status: a refusal it made leaves as the same refusal.
            Ok(Some((status, bytes))) => Some((
                status,
                if status == 200 { crate::serve_static::content_type(&relative) } else { "text/plain" },
                bytes,
            )),
            // Not held by the program: the agent thread decides, exactly as when the file is absent here.
            Ok(None) => None,
            Err(error) => Some((503, "application/json", format!("{{\"error\":{}}}", json_escape(&error)).into_bytes())),
        };
    }
    let Some(file) = ui_file(ui, &relative) else {
        return Some((400, "text/plain", b"bad path".to_vec()));
    };
    // A route the UI does not have could still be an API route (they are all
    // handled by `dispatch`), so absence is not a 404 here - it means "ask the
    // agent thread". That keeps the route table in exactly one place.
    match std::fs::read(&file) {
        Ok(bytes) => Some((200, crate::serve_static::content_type(&relative), bytes)),
        Err(_) => None,
    }
}

fn version_body(ui: &std::path::Path) -> String {
    format!("{{\"version\":\"{}\"}}", ui_version(ui))
}

/// Settle a run that was cancelled while it was queued: it must produce exactly one terminal event
/// on its own stream and never execute. This is deliberately separate from the streaming handler so
/// a cancelled run cannot be mistaken for one that ran and answered.
fn settle_cancelled_run(stream: &mut TcpStream, request: &Request) -> std::io::Result<()> {
    let route = split_path(&request.path).0;
    if request.accept_sse || route == "/node/chat" {
        stream.write_all(
            b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\
              Connection: close\r\n\r\n",
        )?;
        stream.write_all(b"data: {\"type\":\"error\",\"error\":\"run_cancelled\"}\n\n")?;
        stream.write_all(b"data: {\"type\":\"done\"}\n\n")?;
        stream.flush()
    } else {
        respond(stream, 200, "application/json", b"{\"error\":\"run_cancelled\"}")
    }
}

fn handle(lua: &Core, ui: &std::path::Path, stream: &mut TcpStream, request: &Request) -> std::io::Result<()> {
    let method = request.method.as_str();
    let path = request.path.as_str();
    let session = request.session.as_str();
    let body = request.body.as_slice();
    let node_headers = request.node_headers.as_slice();
    let accept_sse = request.accept_sse;
    let (route, _query) = split_path(path);
    if route == "/chat" && method == "POST" {
        let text = String::from_utf8_lossy(&body).to_string();
        if accept_sse || route.contains("stream=1") {
            stream.write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\
                  Connection: close\r\n\r\n",
            )?;
            stream.flush()?;
            // The sink belongs to this run for exactly as long as the call below runs.
            // `try_clone` gives the run its own handle; if it fails the run still executes
            // and simply has no stream, rather than writing into another run's socket.
            // Consent is request-scoped metadata, not part of the journalled body.
            let client = if stream.peer_addr().is_ok_and(|addr| addr.ip().is_loopback())
                && query_value(&_query, "node").is_empty()
            {
                stream.local_addr().ok().and_then(|addr| surface_client(request, addr.port()))
            } else {
                None
            };
            let _sink = stream.try_clone().ok().map(|clone| SinkGuard::set(Sink::Socket {
                stream: clone,
                run_id: request.run_id,
                surface: client.map(|_| (request.routing_session.clone(), request.owner.clone())),
            }));
            let node = header_of(&node_headers, "x-wa-node");
            if let Err(error) = lua.call_string("wa_reply_stream", &[text.as_str(), session, node.as_str(), client.unwrap_or_default()]) {
                lua.rollback();
                write_event(&format!("{{\"type\":\"error\",\"error\":{}}}", json_escape(&error)));
            }
            write_event("{\"type\":\"done\"}");
            return Ok(());
        }
    }
    if route == "/node/chat" && method == "POST" {
        let text = String::from_utf8_lossy(&body).to_string();
        stream.write_all(
            b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\
              Connection: close\r\n\r\n",
        )?;
        stream.flush()?;
        let _sink = stream.try_clone().ok().map(|clone| SinkGuard::set(Sink::Socket {
            stream: clone,
            run_id: request.run_id,
            surface: None,
        }));
        // A peer run whose signature was verified at admission uses the verified-author entry point
        // and does not re-verify (a second check of the same signed request is a replay). A direct
        // call that skipped admission still verifies here.
        let result = match &request.peer_verified {
            Some((node_id, role, name)) => lua.call_string(
                "wa_node_chat_verified",
                &[node_id.as_str(), role.as_str(), name.as_str(), text.as_str()],
            ),
            None => {
                let from = header_of(&node_headers, "x-wa-node");
                let public_key = header_of(&node_headers, "x-wa-pub");
                let ts = header_of(&node_headers, "x-wa-ts");
                let signature = header_of(&node_headers, "x-wa-sig");
                lua.call_string(
                    "wa_node_chat",
                    &[from.as_str(), public_key.as_str(), ts.as_str(), signature.as_str(), text.as_str()],
                )
            }
        };
        if let Err(error) = result {
            write_event(&format!("{{\"type\":\"error\",\"error\":{}}}", json_escape(&error)));
        }
        write_event("{\"type\":\"done\"}");
        return Ok(());
    }

    match dispatch(lua, ui, &method, &path, &node_headers, &String::from_utf8_lossy(&body), &session,
        &request.routing_session) {
        Some((status, content_type, payload)) => respond(stream, status, content_type, &payload),
        None => respond(stream, 404, "text/plain; charset=utf-8", b"not found"),
    }
}

/// `POST /mcp` takes JSON and nothing else (security read of C3, 03/12): a form or a text/plain POST is what a page
/// on another origin can send without a preflight, and the registry's writes are not for it. `None` admits.
fn mcp_post_refusal(content_type: &str) -> Option<Reply> {
    let kind = content_type.split(';').next().unwrap_or("").trim().to_ascii_lowercase();
    if kind == "application/json" {
        return None;
    }
    Some((415, "application/json",
        b"{\"ok\":false,\"error\":\"mcp_requires_json\",\"note\":\"POST /mcp takes Content-Type: application/json\"}".to_vec()))
}

#[cfg(test)]
mod mcp_post_tests {
    use super::mcp_post_refusal;

    #[test]
    fn json_is_admitted_and_anything_else_is_refused() {
        assert!(mcp_post_refusal("application/json").is_none());
        assert!(mcp_post_refusal("application/json; charset=utf-8").is_none());
        for refused in ["", "text/plain", "application/x-www-form-urlencoded", "multipart/form-data; boundary=x"] {
            let (status, _, body) = mcp_post_refusal(refused).expect("refused");
            assert_eq!(status, 415, "{refused}");
            assert!(String::from_utf8_lossy(&body).contains("mcp_requires_json"));
        }
    }
}

/// Every request/response endpoint. Streaming routes return `None` and are
/// handled by the caller (socket or relay capture).
fn dispatch(
    lua: &Core,
    ui: &std::path::Path,
    method: &str,
    path: &str,
    node_headers: &[(String, String)],
    body: &str,
    session: &str,
    routing_session: &str,
) -> Option<Reply> {
    let (route, query) = split_path(path);
    // `session` is passed in: the socket parser consumes x-wa-session before the
    // x-wa-* collection, so reading it back out of node_headers yields nothing
    // and every request silently falls back to the default (master) user.
    let node_param = query_value(&query, "node");
    let node = if !node_param.is_empty() {
        node_param
    } else {
        header_of(node_headers, "x-wa-node")
    };
    let call = |name: &str, args: &[&str]| -> String {
        match lua.call_string(name, args) {
            Ok(value) => value,
            Err(error) => {
                // A Lua error can abandon a BEGIN on this interpreter's connection;
                // close it before answering, or the write lock outlives the request.
                lua.rollback();
                format!("{{\"error\":{}}}", json_escape(&error))
            }
        }
    };

    let reply = match route.as_str() {
        "/version" => (200, "application/json", version_body(ui).into_bytes()),
        "/health" => {
            // WHOSE TELEMETRY, DECIDED BY THE CREDENTIAL (session isolation, item 6 round 4). The query
            // string used to be the identity, so any caller could read any session's operations by
            // naming it. `wa_health_scope` resolves the request's own credential and answers which view
            // this request may have: a session it may see, its own owner's work, or - with no credential
            // at all - the node supervisor's view the sentinel polls.
            let asked = query_value(&query, "session_id");
            let decided = call("wa_health_scope", &[session, asked.as_str()]);
            let parsed: serde_json::Value = serde_json::from_str(&decided)
                .unwrap_or_else(|_| serde_json::json!({"refused":"health_scope_unreadable"}));
            if let Some(refused) = parsed["refused"].as_str() {
                // A refusal is named, never served as an empty view: "nothing is running" and "you may
                // not see it" are different answers.
                (403, "application/json", format!(
                    "{{\"error\":\"{}\",\"note\":\"{}\"}}",
                    json_escape(refused), json_escape(parsed["note"].as_str().unwrap_or(""))).into_bytes())
            } else {
                let scope_session = parsed["session"].as_str().unwrap_or("");
                (200, "application/json", health_body_for(scope_session,
                    parsed["node_wide"] == true, parsed["owner"].as_str().unwrap_or("")))
            }
        }
        "/models" => (200, "application/json", call("wa_model", &[node.as_str(), session, &query_value(&query,"session_id")]).into_bytes()),
        "/observability/events" => (200,"application/json",call("wa_observability_events",&[&query_value(&query,"id"),&query_value(&query,"cursor"),&query_value(&query,"since"),session,node.as_str()]).into_bytes()),
        "/me" => (200, "application/json", call("wa_me", &[session]).into_bytes()),
        "/users" => (200, "application/json", call("wa_users", &[]).into_bytes()),
        "/login" if method == "POST" => (200, "application/json", call("wa_login", &[body.trim(), session]).into_bytes()),
        "/logout" if method == "POST" => (200, "application/json", call("wa_logout", &[session]).into_bytes()),
        "/shell" if method == "POST" => (200, "application/json", call("wa_shell", &[body, session]).into_bytes()),
        "/sync/head" => (200, "application/json", call("wa_sync_head", &[]).into_bytes()),
        "/sync/push" if method == "POST" => (200, "application/json", call("wa_sync_apply", &[
            body,
            &header_of(node_headers, "x-wa-node"),
            &header_of(node_headers, "x-wa-pub"),
            &header_of(node_headers, "x-wa-ts"),
            &header_of(node_headers, "x-wa-sig"),
        ]).into_bytes()),
        "/sync" => (200, "application/json", call("wa_sync_status", &[]).into_bytes()),
        "/node/call" if method == "POST" => {
            // `WA_MESH=1`, or this node's own `mesh.enabled`: a call that carries a mesh envelope is
            // decided by the signed fleet roster and its grants, on every carrier. The relay is
            // transport, so a relayed mesh call lands here and gets the same decision as a direct one.
            // Without a verified roster this returns `None` and today's operator-pin admission runs
            // unchanged — which is what keeps an existing operator working until it is bootstrapped.
            if let Some(reply) = mesh_peer_call(lua, node_headers, body) {
                reply
            } else {
                let from = header_of(node_headers, "x-wa-node");
                let public_key = header_of(node_headers, "x-wa-pub");
                let ts = header_of(node_headers, "x-wa-ts");
                let signature = header_of(node_headers, "x-wa-sig");
                (200, "application/json", call("wa_node_call", &[body, &from, &public_key, &ts, &signature]).into_bytes())
            }
        }
        // The mesh listener's local hop: a call the roster already admitted, with a one-shot ticket
        // minted by that listener in this process. Never reachable from the network: a ticket cannot
        // be guessed, is single-use, and expires in seconds (`wa_mesh::admission::tickets`).
        "/node/admitted" if method == "POST" => mesh_admitted(lua, node_headers, body),
        "/model-configuration-preview" => (200, "application/json", call("wa_model_configuration_preview", &[session]).into_bytes()),
        "/envelope" => (200, "application/json", call("wa_envelope", &[session]).into_bytes()), // legacy alias
        "/tools" => (200, "application/json", call("wa_tools", &[session]).into_bytes()),
        "/mcp" if method == "GET" => (200,"application/json",call("wa_mcp", &["{}",session]).into_bytes()),
        "/mcp" if method == "POST" => match mcp_post_refusal(header_of(node_headers, "content-type").as_str()) {
            Some(refused) => refused,
            None => (200,"application/json",call("wa_mcp", &[body,session]).into_bytes()),
        },
        // A narrow operator control: read the connector's posting policy or toggle it through the
        // separate approval credential. It never sends text; the Lua handler holds both token files.
        "/whatsapp/posting" if method == "POST" => (200,"application/json",call("wa_whatsapp_posting", &[body,session]).into_bytes()),
        // Idle-only maintenance: onStale calls this after the node has been idle and quiet. The
        // Lua handler rechecks the 40% threshold and refuses a subagent session; it is never an
        // in-run compaction path (in-run compaction keeps its own 90-95% trigger).
        "/compact" if method == "POST" => {
            // Reserve under the same gate run admission uses, so no new run can start between the
            // idle check and the compaction call. A run that was already admitted makes
            // compact_begin refuse. Subagents are not part of this gate.
            if !compact_begin() {
                (200, "application/json", COMPACT_BUSY_BODY.to_vec())
            } else {
                let reply = call("wa_compact", &[body, session]).into_bytes();
                compact_end();
                (200, "application/json", reply)
            }
        }
        "/jobs" if method == "GET" => (200,"application/json",call("wa_jobs", &["{}",session]).into_bytes()),
        "/jobs" if method == "POST" => (200,"application/json",call("wa_jobs", &[body,session]).into_bytes()),
        // The conversation comes from the authenticated request context, never from the body (session
        // isolation, item 7 round 2): a body that names another session is not a way into that session's
        // operations. Unlike a run route this is not resolved by admission, so the routing session is
        // empty unless one was resolved - and then only the node scope reaches past it.
        "/operations" if method == "GET" => (200,"application/json",call("wa_operation", &["{}",session,&routing_session]).into_bytes()),
        "/operation" if method == "POST" => (200,"application/json",call("wa_operation", &[body,session,&routing_session]).into_bytes()),
        // Local subagents. This is a control call, never a run admission: `start` launches a native
        // background child, so the route itself must not occupy an interactive or background run slot.
        // The HTTP `await` is bounded so one control slot cannot be held indefinitely.
        "/subagents" if method == "POST" => subagent_reply(lua, body, session),
        "/subagents" if method == "GET" => subagent_reply(lua, "{}", session),
        "/skills" => (200, "application/json", call("wa_skills", &[session]).into_bytes()),
        "/nodes" => (200, "application/json", call("wa_nodes", &[session]).into_bytes()),
        "/node/name" if method == "POST" => (200, "application/json", call("wa_set_node_name", &[body, session]).into_bytes()),
        "/sessions" => (200, "application/json", call("wa_sessions", &[session]).into_bytes()),
        "/session" => (200, "application/json", call("wa_session", &[query_value(&query, "id").as_str(), session]).into_bytes()),
        "/session/owner" if method == "GET" => (200, "application/json", call("wa_session_owner", &[query_value(&query, "id").as_str(), session]).into_bytes()),
        // The window's `/efficiency_report`: the same deterministic report the CLI prints, read for one
        // session. No model call, so it is a plain read route. This line was dropped by a merge that
        // applied cleanly and recorded its branch as a parent while bringing none of its content - the
        // gate stayed green because nothing asserted the route. `scripts/test-serve-concurrency.sh`
        // now fetches it while node-thread 0 is wedged, which catches both a missing handler (404) and a
        // handler that is not a read.
        "/efficiency" => (200, "application/json", call("wa_efficiency", &[query_value(&query, "session_id").as_str(), session]).into_bytes()),
        // The window's `/keybindings`: the same rows the CLI prints, from the same table
        // (`wa_term::keymap`) - a plain read of a constant, so no session and no run slot.
        "/keybindings" => (200, "application/json", call("wa_keybindings", &[]).into_bytes()),
        "/session/fork" if method == "POST" => (200, "application/json", call("wa_session_fork", &[body, session]).into_bytes()),
        "/session/mode" if method == "POST" => (200, "application/json", call("wa_session_mode", &[body, session]).into_bytes()),
        "/session/worktree" if method == "POST" => (200, "application/json", call("wa_session_worktree", &[body, session]).into_bytes()),
        "/session/fixture" => (200, "application/json", call("wa_session_fixture", &[query_value(&query, "id").as_str(), session]).into_bytes()),
        // A run's changed files: "can it be undone?" and "do it", one route so the answer
        // the toggle shows and the handler's behaviour cannot disagree.
        "/diff" if method == "POST" => (200, "application/json", call("wa_diff", &[body.trim(), session]).into_bytes()),
        "/client" if method == "POST" => (200, "application/json", call("wa_client", &[body, session, node.as_str()]).into_bytes()),
        "/frame" if method == "POST" => (200, "application/json", call("wa_frame", &[body.trim(), session, node.as_str()]).into_bytes()),
        "/spells" => (200, "application/json", call("wa_spells", &[session]).into_bytes()),
        // Export a spell as a portable plan for the sentinel. A separate route from /spell because
        // it writes nothing to the node's behaviour and reads nothing about a run - it produces a
        // file for *another process*, and the two must not be confusable.
        "/spell/export" if method == "POST" => (200, "application/json", call("wa_spell_export", &[body.trim(), session]).into_bytes()),
        "/update" if method == "POST" => (200, "application/json", call("wa_update", &[body.trim(), session]).into_bytes()),
        // `/vault` in the window: store one key file (lua/core/keys.lua). The body carries the value,
        // so it is handed to Lua and never logged; the answer names the key and never echoes it.
        "/vault/key" if method == "POST" => (200, "application/json", call("wa_vault_key", &[body, session]).into_bytes()),
        "/spell" if method == "POST" => (200, "application/json", call("wa_spell_run", &[body.trim(), session]).into_bytes()),
        "/provider-management" if method == "GET" => (200,"application/json",call("wa_provider_management", &["{}", node.as_str(), session]).into_bytes()),
        "/provider-management" if method == "POST" => (200,"application/json",call("wa_provider_management", &[body, node.as_str(), session]).into_bytes()),
        "/provider" if method == "POST" => (200, "application/json", call("wa_set_provider", &[body.trim(), node.as_str(), session, &query_value(&query,"session_id")]).into_bytes()),
        "/model" if method == "POST" => (200, "application/json", call("wa_set_model", &[body.trim(), node.as_str(), session, &query_value(&query,"session_id")]).into_bytes()),
        "/reasoning" if method == "POST" => (200,"application/json",call("wa_set_reasoning",&[body.trim(),node.as_str(),session,&query_value(&query,"session_id")]).into_bytes()),
        "/chat" if method == "POST" => (200, "application/json", call("wa_reply", &[body, session, node.as_str()]).into_bytes()),
        // The module system: `/modules/` is its own page and `/modules/index.json` the listing beside
        // it, and a module's own files are under `/modules/<id>/<path>`. The id and the relative path
        // are split here because that is the shape the route takes, and *what may be reached* stays in
        // Lua: an id that is not a module directory is refused 404, the files of a module nobody
        // enabled are refused 403, and a path that tries to leave the directory is refused 400.
        //
        // The page is served at the *root* of that space because a module is its sibling - its
        // `entry_url` is relative to the page - so `/modules` redirects to `/modules/`. Served as a
        // page at both, the slashless one would resolve every panel one level outside the tree, and
        // the failure would look like a broken module rather than a missing slash.
        "/modules" => (301, "text/plain; charset=utf-8", b"/modules/".to_vec()),
        "/modules/" | "/modules/index.html" => module_reply(lua, "", "index.html", session),
        "/modules/index.json" => module_reply(lua, "", "index.json", session),
        route if route.starts_with("/modules/") => {
            let rest = &route["/modules/".len()..];
            match rest.split_once('/') {
                Some((id, relative)) => module_reply(lua, id, relative, session),
                // `/modules/<id>` is the module's own entry point, as an empty path is in the route.
                None => module_reply(lua, rest, "", session),
            }
        }
        _ => {
            if route == "/chat" || route == "/node/chat" {
                return None; // streaming
            }
            let relative = if route == "/" || route.is_empty() {
                "index.html".to_string()
            } else {
                route.trim_start_matches('/').to_string()
            };
            if let Some(answer) = crate::serve_static::fetch(&relative) {
                return match answer {
                    Ok(Some((status, bytes))) => Some((
                        status,
                        if status == 200 { crate::serve_static::content_type(&relative) } else { "text/plain" },
                        bytes,
                    )),
                    Ok(None) => Some((404, "text/plain; charset=utf-8", b"not found".to_vec())),
                    Err(error) => Some((503, "application/json", format!("{{\"error\":{}}}", json_escape(&error)).into_bytes())),
                };
            }
            let Some(file) = ui_file(ui, &relative) else {
                return Some((400, "text/plain", b"bad path".to_vec()));
            };
            return match std::fs::read(&file) {
                Ok(bytes) => Some((200, crate::serve_static::content_type(&relative), bytes)),
                Err(_) => Some((404, "text/plain; charset=utf-8", b"not found".to_vec())),
            };
        }
    };
    Some(reply)
}

/// One module-system request, in the route's positional shape: `wa_modules(op, id, path, session)`.
///
/// The route answers a `{status, content_type, body}` envelope, and the status is *kept*: whether an
/// unasked module is refused (403) or an unknown one is missing (404) is the module system's
/// decision, and re-deciding it here is how a route and the page that reads it come to disagree - the
/// page renders what it is told and the tests assert the route, so both have to answer the same
/// question. An envelope that cannot be read is a 500, never a silent empty 200: an empty listing is
/// a normal state of a node, so an unreadable answer that looked like one would hide a broken route.
fn module_reply(lua: &Core, id: &str, relative: &str, session: &str) -> Reply {
    let answer = match lua.call_string("wa_modules", &["file", id, relative, session]) {
        Ok(answer) => answer,
        Err(error) => {
            // As above: a Lua error can abandon a BEGIN on this interpreter's connection.
            lua.rollback();
            return (500, "application/json; charset=utf-8",
                format!("{{\"error\":{}}}", json_escape(&error)).into_bytes());
        }
    };
    let Ok(envelope) = serde_json::from_str::<serde_json::Value>(&answer) else {
        return (500, "application/json; charset=utf-8",
            b"{\"error\":\"module_route_did_not_answer_an_envelope\"}".to_vec());
    };
    let status = envelope.get("status").and_then(serde_json::Value::as_u64).unwrap_or(500) as u16;
    let body = envelope.get("body").and_then(serde_json::Value::as_str).unwrap_or("");
    let from_route = envelope.get("content_type").and_then(serde_json::Value::as_str).unwrap_or("");
    (status, module_content_type(from_route), body.as_bytes().to_vec())
}

/// The type of what a module serves: named by the route, mapped onto the `&'static str` a reply
/// carries. The vocabulary is the module system's (a module may hold css, svg or markdown); a type
/// this node does not know is served as bytes rather than guessed at, which is the same answer the
/// route gives for a file with no extension.
fn module_content_type(from_route: &str) -> &'static str {
    match from_route {
        "text/html; charset=utf-8" => "text/html; charset=utf-8",
        "text/css; charset=utf-8" => "text/css; charset=utf-8",
        "text/javascript; charset=utf-8" => "text/javascript; charset=utf-8",
        "application/json; charset=utf-8" => "application/json; charset=utf-8",
        "text/markdown; charset=utf-8" => "text/markdown; charset=utf-8",
        "image/svg+xml" => "image/svg+xml",
        "text/plain; charset=utf-8" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

/// The page's Content-Security-Policy, with a hash for each of its own inline scripts. Computed from the
/// bytes being served, so editing an inline script can never leave a stale hash that silently blocks it.
/// Scripts, styles, frames and connections come from this origin only; nothing may frame the UI from
/// elsewhere; WebAssembly may compile (the markdown renderer).
fn content_security_policy(html: &[u8]) -> String {
    use base64::Engine;
    let text = String::from_utf8_lossy(html);
    let mut hashes = String::new();
    let mut rest = text.as_ref();
    while let Some(open) = rest.find("<script") {
        let after = &rest[open..];
        let Some(close_tag) = after.find('>') else { break };
        let tag = &after[..close_tag];
        let body = &after[close_tag + 1..];
        let Some(end) = body.find("</script>") else { break };
        if !tag.contains("src=") {
            // HTML parsing normalizes CRLF and bare CR before CSP hashes inline
            // script text. Hash the browser's bytes, not Windows source endings.
            let script=body[..end].replace("\r\n","\n").replace('\r',"\n");
            let digest = ring::digest::digest(&ring::digest::SHA256, script.as_bytes());
            hashes.push_str(&format!(" 'sha256-{}'", base64::engine::general_purpose::STANDARD.encode(digest.as_ref())));
        }
        rest = &body[end..];
    }
    format!(
        "Content-Security-Policy: default-src 'self'; script-src 'self' 'wasm-unsafe-eval'{hashes}; \
         style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' data: blob:; \
         connect-src 'self'; worker-src 'self'; frame-src 'self'; frame-ancestors 'self'; \
         object-src 'none'; base-uri 'self'; form-action 'self'\r\n"
    )
}

fn respond(stream: &mut TcpStream, status: u16, content_type: &str, body: &[u8]) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        204 => "No Content",
        301 => "Moved Permanently",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        _ => "OK",
    };
    // A redirect carries where to go and no content: the body *is* the target. Every other status is
    // unchanged, so this costs the existing responses nothing.
    let (location, length) = if status == 301 {
        (format!("Location: {}\r\n", String::from_utf8_lossy(body)), 0)
    } else {
        (String::new(), body.len())
    };
    let policy = if content_type.starts_with("text/html") { content_security_policy(body) } else { String::new() };
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\n{location}Content-Type: {content_type}\r\nContent-Length: {length}\r\n\
         Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n{policy}Connection: close\r\n\r\n"
    );
    stream.write_all(head.as_bytes())?;
    if status != 301 {
        stream.write_all(body)?;
    }
    stream.flush()
}


#[cfg(test)]
mod content_type_tests {
    use crate::serve_static::content_type;
    #[test]
    fn inline_csp_hashes_browser_normalized_line_endings() {
        assert_eq!(super::content_security_policy(b"<script>one\r\ntwo\rthree</script>"),
            super::content_security_policy(b"<script>one\ntwo\nthree</script>"));
    }

    #[test]
    fn fonts_have_their_own_type() {
        // wa Icons and JetBrains Mono are served from ui/fonts as the SAME .ttf files wa setup fonts
        // installs (scripts/build-wa-icons.py), so the served type is the one that matches them.
        assert_eq!(content_type("fonts/waIcons-Regular.ttf"), "font/ttf");
        assert_eq!(content_type("fonts/JetBrainsMono-Regular.ttf"), "font/ttf");
        // A .woff2 still answers as a font, not as octets, in case one is ever staged by hand.
        assert_eq!(content_type("fonts/JetBrainsMono-Regular.woff2"), "font/woff2");
    }

    fn pwa_assets_have_browser_types() {
        assert_eq!(content_type("manifest.webmanifest"), "application/manifest+json; charset=utf-8");
        assert_eq!(content_type("icon-192.png"), "image/png");
    }
}

/// A content hash of the UI, not a timestamp.
///
/// This used to hash each file's mtime, so an install that rewrote *identical* files changed the version:
/// `upgrade.sh` copies every asset with `cp -f`, and every open page reloads on a version change. When that
/// reload landed in the same deploy's node restart, the webview navigated into a dead port and stuck on an
/// error page with no JavaScript - no heartbeat, no error report, a window that looked crashed but whose
/// process was alive. The version must change when the bytes change, and only then.
fn ui_version(ui: &std::path::Path) -> String {
    use std::hash::{Hash, Hasher};
    let mut entries: Vec<_> = std::fs::read_dir(ui)
        .map(|dir| dir.flatten().map(|entry| entry.path()).collect())
        .unwrap_or_default();
    entries.sort();
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    for path in entries {
        let Ok(metadata) = path.metadata() else { continue };
        if !metadata.is_file() {
            continue;
        }
        path.to_string_lossy().hash(&mut hasher);
        content_hash(&path, &metadata).hash(&mut hasher);
    }
    format!("{:x}", hasher.finish())
}

/// One file's content hash, cached by `(mtime, size)`. The version poll runs once a second per window, so
/// the bytes are read only when the file actually changed - which is exactly when the stamp moves.
fn content_hash(path: &std::path::Path, metadata: &std::fs::Metadata) -> u64 {
    use std::hash::{Hash, Hasher};
    type Stamp = (u64, u64);
    static CACHE: std::sync::OnceLock<std::sync::Mutex<std::collections::HashMap<std::path::PathBuf, (Stamp, u64)>>> =
        std::sync::OnceLock::new();
    let stamp: Stamp = (
        metadata
            .modified()
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|duration| duration.as_nanos() as u64)
            .unwrap_or(0),
        metadata.len(),
    );
    let cache = CACHE.get_or_init(|| std::sync::Mutex::new(std::collections::HashMap::new()));
    if let Ok(guard) = cache.lock() {
        if let Some((cached, hash)) = guard.get(path) {
            if *cached == stamp {
                return *hash;
            }
        }
    }
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    match std::fs::read(path) {
        Ok(bytes) => bytes.hash(&mut hasher),
        Err(_) => 0u8.hash(&mut hasher),
    }
    let hash = hasher.finish();
    if let Ok(mut guard) = cache.lock() {
        guard.insert(path.to_path_buf(), (stamp, hash));
    }
    hash
}

fn json_escape(value: &str) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| "\"error\"".into())
}

#[cfg(test)]
mod ui_version_tests {
    use super::ui_version;

    /// The regression: a deploy rewrites the UI with `cp -f` on every install, even when the bytes are
    /// unchanged. Hashing the mtime made that a new version, which forced every open page to reload - into
    /// the same deploy's node restart, where it stuck on an error page.
    #[test]
    fn the_version_tracks_content_not_timestamps() {
        let dir = std::env::temp_dir().join(format!("wa-ui-version-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("temp ui dir");
        let asset = dir.join("index.html");
        std::fs::write(&asset, b"<html>one</html>").expect("write");
        let first = ui_version(&dir);
        // Same bytes, newer mtime: the version must not move.
        std::thread::sleep(std::time::Duration::from_millis(30));
        std::fs::write(&asset, b"<html>one</html>").expect("rewrite");
        assert_eq!(ui_version(&dir), first, "identical content must keep the version");
        // Different bytes of the *same length* must still move it.
        std::thread::sleep(std::time::Duration::from_millis(30));
        std::fs::write(&asset, b"<html>two</html>").expect("change");
        assert_ne!(ui_version(&dir), first, "changed content must change the version");
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
mod module_route_tests {
    use super::module_content_type;

    /// The route names the type of what it serves and the reply carries a `&'static str`, so every
    /// type the route can name has to survive the mapping. Miss one and a module that serves markdown
    /// arrives as a download, with nothing failing anywhere.
    #[test]
    fn the_routes_own_types_survive_the_mapping() {
        for (from_route, expected) in [
            ("text/html; charset=utf-8", "text/html; charset=utf-8"),
            ("text/css; charset=utf-8", "text/css; charset=utf-8"),
            ("text/javascript; charset=utf-8", "text/javascript; charset=utf-8"),
            ("application/json; charset=utf-8", "application/json; charset=utf-8"),
            ("text/markdown; charset=utf-8", "text/markdown; charset=utf-8"),
            ("image/svg+xml", "image/svg+xml"),
            ("text/plain; charset=utf-8", "text/plain; charset=utf-8"),
        ] {
            assert_eq!(module_content_type(from_route), expected, "{from_route}");
        }
    }

    /// A type this node does not know is served as bytes, not as something that sniffs as safe - and
    /// an empty one is the same case, because the envelope may be missing the field entirely.
    #[test]
    fn an_unknown_type_is_bytes() {
        assert_eq!(module_content_type("application/x-shockwave-flash"), "application/octet-stream");
        assert_eq!(module_content_type(""), "application/octet-stream");
    }
}

#[cfg(test)]
mod read_route_tests {
    use super::{is_read_route, Request};

    fn request(method: &str, path: &str) -> Request {
        Request {
            method: method.into(),
            path: path.into(),
            session: String::new(),
            routing_session: String::new(),
            run_class: super::scheduler::RunClass::Interactive,
            run_id: 0,
            owner: String::new(),
            run_cancel: None,
            peer_verified: None,
            run_sockets: None,
            node_headers: Vec::new(),
            body: Vec::new(),
            accept_sse: false,
        }
    }

    /// The regression that cost two incidents: a read route not on the hand-maintained list was
    /// pinned to node-thread 0, and queued behind a run. A GET must be a read without anyone remembering.
    #[test]
    fn a_get_is_a_read_without_being_listed() {
        assert!(is_read_route(&request("GET", "/a-route-invented-after-this-test")));
        assert!(is_read_route(&request("GET", "/tools")));
        assert!(is_read_route(&request("GET", "/sync/head")));
        assert!(!is_read_route(&request("POST", "/a-write")));
        assert!(!is_read_route(&request("DELETE", "/a-delete")));
    }

    /// The controls answered by independent runtimes are reads too. They are POSTs, so the method
    /// rule alone would pin them to node-thread 0 - where a run could block its own cancellation.
    #[test]
    fn a_control_post_is_a_read() {
        assert!(is_read_route(&request("POST", "/operation")));
        assert!(is_read_route(&request("POST", "/operations")));
        assert!(is_read_route(&request("POST", "/mcp")));
        assert!(is_read_route(&request("POST", "/jobs")));
        assert!(is_read_route(&request("POST", "/provider-management")));
    }
}

#[cfg(test)]
mod compact_admission_tests {
    use super::{
        admission_for, compact_admission, compact_busy_from, is_compact_route, is_run_route,
        scheduler, Admission, Request, COMPACT_BUSY_BODY,
    };

    fn request(method: &str, path: &str) -> Request {
        Request {
            method: method.into(),
            path: path.into(),
            session: String::new(),
            routing_session: String::new(),
            run_class: scheduler::RunClass::Interactive,
            run_id: 0,
            owner: String::new(),
            run_cancel: None,
            peer_verified: None,
            run_sockets: None,
            node_headers: Vec::new(),
            body: Vec::new(),
            accept_sse: false,
        }
    }

    fn never_consulted_for_other_routes() -> bool {
        panic!("the compact guard must not be consulted for another route")
    }

    /// The incident: a live chat run on node-thread 0 made the old POST /compact wait in that
    /// thread's queue, so the node-wide guard never ran. The admission decision must be the
    /// established node_busy reply, made before any session or lane is chosen, for both a queued
    /// and a running run.
    #[test]
    fn a_live_run_answers_compact_before_any_lane() {
        let scheduler = scheduler::Scheduler::new(scheduler::Config::default());
        let scheduler::Decision::Run { run_id, .. } =
            scheduler.admit("thread-0", "alice", scheduler::RunClass::Interactive, |_, _| Some(0))
        else {
            panic!("the fixture run must be admitted");
        };
        assert!(!is_run_route(&request("POST", "/compact")), "idle compaction is never a run");
        assert!(compact_busy_from(&scheduler.run_ids()), "a queued run blocks compaction");

        let compact = request("POST", "/compact");
        assert_eq!(
            admission_for(&compact, || compact_busy_from(&scheduler.run_ids())),
            Admission::CompactBusy,
            "a queued run must be answered on the listener path"
        );

        scheduler.mark_running(run_id);
        assert!(compact_busy_from(&scheduler.run_ids()), "a running run blocks compaction");
        assert_eq!(
            admission_for(&compact, || compact_busy_from(&scheduler.run_ids())),
            Admission::CompactBusy,
            "a running run must not hide the guard behind its lane"
        );

        let reply = compact_admission(true).expect("a busy node is answered here");
        assert_eq!(reply.0, 200);
        assert_eq!(reply.1, "application/json");
        assert_eq!(reply.2.as_slice(), COMPACT_BUSY_BODY, "the established ok:false/error:node_busy shape");
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&reply.2).unwrap(),
            serde_json::json!({"ok": false, "error": "node_busy"})
        );

        scheduler.complete_run(run_id);
        assert!(!compact_busy_from(&scheduler.run_ids()), "a settled run does not block");
    }

    /// A second run admitted for the same conversation stays queued behind its writer. The node is
    /// still busy, so compaction must not summarize under either run.
    #[test]
    fn a_queued_run_also_answers_compact_before_any_lane() {
        let scheduler = scheduler::Scheduler::new(scheduler::Config::default());
        let first = match scheduler.admit("thread-0", "alice", scheduler::RunClass::Interactive, |_, _| Some(0)) {
            scheduler::Decision::Run { run_id, .. } => run_id,
            other => panic!("the first run must be admitted, got {other:?}"),
        };
        let second = match scheduler.admit("thread-0", "alice", scheduler::RunClass::Interactive, |_, _| Some(0)) {
            scheduler::Decision::Behind { run_id, .. } => run_id,
            other => panic!("the second run must queue behind its writer, got {other:?}"),
        };
        assert!(second > first);
        let runs = scheduler.run_ids();
        assert_eq!(runs.len(), 2);
        assert!(runs.iter().all(|(_, _, state)| *state == scheduler::RunState::Queued));
        assert!(compact_busy_from(&runs));
        assert_eq!(
            admission_for(&request("POST", "/compact"), || compact_busy_from(&runs)),
            Admission::CompactBusy
        );
        scheduler.mark_running(first);
        assert!(compact_busy_from(&scheduler.run_ids()));
    }

    /// Idle compaction is not a run and is not diverted to a control thread: it proceeds to the
    /// existing POST handler. That keeps the Lua 40% threshold and latest-main selection, keeps
    /// master authorization, and serializes the write with any run admitted later on the writer.
    #[test]
    fn idle_compaction_proceeds_to_the_existing_handler() {
        let scheduler = scheduler::Scheduler::new(scheduler::Config::default());
        let compact = request("POST", "/compact");
        assert!(is_compact_route(&compact));
        assert!(!is_run_route(&compact));
        assert_eq!(
            admission_for(&compact, || compact_busy_from(&scheduler.run_ids())),
            Admission::Direct,
            "the idle request keeps the existing dispatch path to the handler"
        );
        assert_eq!(compact_admission(false), None, "no busy reply: dispatch calls wa_compact");
    }

    /// Subagents are out by default: compaction is for the latest main session, and a working
    /// child never keeps that session over 40%. Only scheduler runs block the idle gate.
    #[test]
    fn an_active_subagent_does_not_block_main_compaction() {
        let no_runs: &[(String, u64, scheduler::RunState)] = &[];
        assert!(!compact_busy_from(no_runs), "no scheduler run means the main session may compact");
    }

    /// The fix must not move any other route: runs still go through the scheduler, reads/control
    /// still use the read dispatch, and writes stay on the writer lane.
    #[test]
    fn other_routes_keep_their_existing_admission() {
        assert_eq!(admission_for(&request("POST", "/chat"), never_consulted_for_other_routes), Admission::Run);
        assert_eq!(admission_for(&request("POST", "/node/chat"), never_consulted_for_other_routes), Admission::Run);
        assert_eq!(admission_for(&request("POST", "/runs"), never_consulted_for_other_routes), Admission::Run);
        assert_eq!(admission_for(&request("POST", "/run-events"), never_consulted_for_other_routes), Admission::Run);
        assert_eq!(admission_for(&request("GET", "/sessions"), never_consulted_for_other_routes), Admission::ReadControl);
        assert_eq!(admission_for(&request("POST", "/operation"), never_consulted_for_other_routes), Admission::ReadControl);
        assert_eq!(admission_for(&request("POST", "/subagents"), never_consulted_for_other_routes), Admission::ReadControl);
        assert_eq!(admission_for(&request("POST", "/shell"), never_consulted_for_other_routes), Admission::Direct);
        assert_eq!(admission_for(&request("POST", "/session/fork"), never_consulted_for_other_routes), Admission::Direct);
        assert!(!is_compact_route(&request("GET", "/compact")), "/compact is a POST-only control");
    }
}

#[cfg(test)]
mod peer_conversation_tests {
    use super::{peer_conversation, Request};

    fn request(body: &[u8], headers: Vec<(String, String)>) -> Request {
        Request {
            method: "POST".into(),
            path: "/node/chat".into(),
            session: String::new(),
            routing_session: String::new(),
            run_class: super::scheduler::RunClass::Background,
            run_id: 0,
            owner: String::new(),
            run_cancel: None,
            peer_verified: None,
            run_sockets: None,
            node_headers: headers,
            body: body.to_vec(),
            accept_sse: true,
        }
    }

    /// A peer run's conversation is the thread it named, else the *verified* peer's node id. It is
    /// never the raw header and never the local credential, and two calls from one peer must serialise
    /// rather than race on one transcript.
    #[test]
    fn a_peer_run_is_keyed_by_its_thread_or_its_verified_peer_id() {
        let with_thread = request(br#"{"text":"hi","thread":"peer-thread"}"#, vec![("x-wa-node".into(), "attacker-supplied".into())]);
        assert_eq!(peer_conversation(&with_thread, "node-1"), "peer-thread");
        // No thread: the verified node id wins, not the header the caller wrote.
        let without_thread = request(br#"{"text":"hi"}"#, vec![("x-wa-node".into(), "attacker-supplied".into())]);
        assert_eq!(peer_conversation(&without_thread, "node-1"), "peer:node-1");
        let anonymous = request(b"plain text", vec![]);
        assert_eq!(peer_conversation(&anonymous, ""), "");
    }
}

#[cfg(test)]
mod origin_tests {
    use super::{admit_origin, compact_blocks_on, scheduler, Request};

    fn request(method: &str, path: &str, headers: &[(&str, &str)]) -> Request {
        Request {
            method: method.into(),
            path: path.into(),
            session: String::new(),
            routing_session: String::new(),
            run_class: scheduler::RunClass::Interactive,
            run_id: 0,
            owner: String::new(),
            run_cancel: None,
            peer_verified: None,
            run_sockets: None,
            node_headers: headers.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
            body: Vec::new(),
            accept_sse: false,
        }
    }

    #[test]
    fn surface_stream_requires_local_consent() {
        let client = "0123456789abcdef0123456789abcdef";
        let mut req = request("POST", "/chat", &[("host", "localhost:8080"),
            ("origin", "http://localhost:8080"), ("x-wa-surface", client)]);
        assert_eq!(super::surface_client(&req, 8080), Some(client));
        assert_eq!(super::surface_client(&req, 8081), None);
        req.run_class = scheduler::RunClass::Background;
        assert_eq!(super::surface_client(&req, 8080), None);
        req.run_class = scheduler::RunClass::Interactive;
        req.node_headers.push(("x-wa-surface".into(), client.into()));
        assert_eq!(super::surface_client(&req, 8080), None);
        req.node_headers.pop();
        req.node_headers[1].1 = "http://proxy:8080".into();
        assert_eq!(super::surface_client(&req, 8080), None);
        req.node_headers[0].1 = "proxy:8080".into();
        assert_eq!(super::surface_client(&req, 8080), None);
    }

    #[test]
    fn only_a_queued_or_running_run_blocks_idle_compaction() {
        for state in [scheduler::RunState::Queued, scheduler::RunState::Running] {
            assert!(compact_blocks_on(state), "{state:?} must block /compact");
        }
        for state in [scheduler::RunState::Completed, scheduler::RunState::Cancelled, scheduler::RunState::Unknown, scheduler::RunState::NotStarted] {
            assert!(!compact_blocks_on(state), "{state:?} must not block /compact");
        }
    }

    /// The attack this closes: a page on any site POSTs a command to the local node with a
    /// `text/plain` body (no preflight), or rebinds its own name to 127.0.0.1.
    #[test]
    fn a_foreign_page_cannot_reach_an_api_route() {
        let cross = request("POST", "/shell", &[("host", "127.0.0.1:8799"), ("origin", "https://evil.example"), ("sec-fetch-site", "cross-site")]);
        assert!(admit_origin(&cross, 8799).is_err());
        let no_fetch_meta = request("POST", "/chat", &[("host", "127.0.0.1:8799"), ("origin", "https://evil.example")]);
        assert!(admit_origin(&no_fetch_meta, 8799).is_err());
        let rebound = request("GET", "/sessions", &[("host", "evil.example:8799")]);
        assert!(admit_origin(&rebound, 8799).is_err());
        let rebound_static = request("GET", "/app.js", &[("host", "evil.example:8799")]);
        assert!(admit_origin(&rebound_static, 8799).is_err());
    }

    #[test]
    fn the_own_page_local_tools_and_signed_peers_still_pass() {
        let page = request("POST", "/chat", &[("host", "127.0.0.1:8799"), ("origin", "http://127.0.0.1:8799"), ("sec-fetch-site", "same-origin")]);
        assert!(admit_origin(&page, 8799).is_ok());
        let curl = request("GET", "/health", &[("host", "localhost:8799")]);
        assert!(admit_origin(&curl, 8799).is_ok());
        let link = request("GET", "/", &[("host", "127.0.0.1:8799"), ("sec-fetch-site", "cross-site")]);
        assert!(admit_origin(&link, 8799).is_ok());
        let peer = request("POST", "/node/call", &[("host", "10.0.0.5:8799")]);
        assert!(admit_origin(&peer, 8799).is_ok());
    }
}

#[cfg(test)]
mod ui_file_tests {
    use super::ui_file;

    /// On Windows `Path::join` with an absolute or prefixed path replaces the base, so a request for
    /// `/C:/Users/x/.wasm-agent/env` used to read that file. Each form is refused on every platform.
    #[test]
    fn a_request_cannot_name_a_file_outside_the_ui() {
        let ui = std::env::temp_dir();
        for bad in ["../etc/passwd", "a/../../b", "C:/Users/x/.wasm-agent/env", "\\\\server\\share\\x", "/etc/passwd", "sub\\..\\x"] {
            assert!(ui_file(&ui, bad).is_none(), "{bad} must be refused");
        }
        assert!(ui_file(&ui, "index.html").is_some());
        assert!(ui_file(&ui, "icons/icon-192.png").is_some());
    }
}
