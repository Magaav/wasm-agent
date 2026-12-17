//! The node's side of the operations runner: a wire client (`ready-operations-slice-2.md`, stage B).
//!
//! The runner moved to its own program (`wa-operations-supervisor`). What is left here is the seam the rest of
//! the node already called - `control`, `foreground`, `health`, `health_scope_for`, `elsewhere_count`,
//! `observe_owned_child` - with the same names and the same JSON, answered by that program over the loopback
//! wire slice 1 built, behind a token in a 0600 rendezvous file.
//!
//! **The node starts it.** A node that never names a supervisor still gets one: the first call spawns
//! `wa-operations-supervisor` (beside this binary, else on PATH) with a rendezvous under the agent home, waits
//! for it to announce, and then answers the call exactly as the in-process runner used to. There is no
//! in-process fallback left to fall back TO - the code is gone from this binary - so a supervisor that cannot
//! be reached is a NAMED refusal, never a quiet second copy of the work.

use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;

/// The switch. A node may name a supervisor it started itself (`--rendezvous <file>`); unset means this node
/// spawns one on first use.
/// The supervisor writes this file under the node home and the node reads it: a FILE, never an environment
/// variable (Fable: no env override in product code, ever). `wa-operations-supervisor` defaults its
/// `--rendezvous` to the same path, so the two sides meet without an operator flag.
pub const RENDEZVOUS: &str = "operations-supervisor.json";
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// A `foreground` call runs to its own budget (up to 24 h for a build), so the reader must outlast it: the
/// verb's bound is enforced in the supervisor, and a client timeout here would report a running command as
/// unreachable.
const READ_TIMEOUT: Duration = Duration::from_secs(86_400);
const SPAWN_WAIT: Duration = Duration::from_secs(15);

#[derive(Debug, Clone)]
struct Target {
    address: String,
    port: u16,
    token: String,
    /// The process that started this supervisor (`--owner-pid`), when one did; None is an operator's service.
    owner_pid: Option<u32>,
    /// WHICH EXEC of that process started it (`--owner-exec`, 13/12). None on a supervisor older than the field.
    owner_exec: Option<String>,
}

/// THIS PROCESS IMAGE's identity (mission connector-token-via-vault, 3b). An exec keeps the pid - `/restart` is one -
/// so `owner_pid == own pid` was also true of the supervisor the PREVIOUS image started, and the restarted process
/// adopted it with the old image's environment: measured on avell 13/12, two supervisors per chat, the open chats
/// reading a token the node had long replaced. The identity is made once per image (a static does not survive exec),
/// so a supervisor started before this image's exec is never this image's.
fn exec_identity() -> &'static str {
    static IDENTITY: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    IDENTITY.get_or_init(|| {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
        format!("{}-{nanos:x}", std::process::id())
    })
}

fn environ(name: &str) -> String { std::env::var(name).unwrap_or_default() }

fn home() -> PathBuf {
    PathBuf::from(if environ("HOME").is_empty() { ".".into() } else { environ("HOME") })
}

/// The rendezvous this node uses: the one it was told about, else the one its own supervisor writes.
fn rendezvous_path() -> PathBuf {
    // The file the program writes; absent means the node keeps the work in process (the caller finds out by
    // the same path it always did - it cannot connect). No environment variable decides this.
    home().join(".wasm-agent").join(RENDEZVOUS)
}

fn explicitly_off() -> bool {
    // Nothing in the environment can ask for in-process any more: the file's presence is the only signal, and
    // a caller that cannot reach the program behaves as it always did.
    false
}

fn read_rendezvous(path: &std::path::Path) -> Result<Target, String> {
    let raw = std::fs::read_to_string(path).map_err(|error| format!("read {}: {error}", path.display()))?;
    let value: Value = serde_json::from_str(&raw).map_err(|error| format!("parse {}: {error}", path.display()))?;
    if value["schema"].as_u64() != Some(1) {
        return Err(format!("{}: schema is {}", path.display(), value["schema"]));
    }
    Ok(Target {
        address: value["address"].as_str().unwrap_or_default().to_string(),
        port: value["port"].as_u64().and_then(|port| u16::try_from(port).ok()).unwrap_or(0),
        token: value["token"].as_str().unwrap_or_default().to_string(),
        owner_pid: value["owner_pid"].as_u64().and_then(|pid| u32::try_from(pid).ok()),
        owner_exec: value["owner_exec"].as_str().map(str::to_string),
    })
}

/// Where the supervisor program is: beside this binary first (a release ships them together), else PATH.
fn program() -> Option<PathBuf> {
    let name = if cfg!(windows) { "wa-operations-supervisor.exe" } else { "wa-operations-supervisor" };
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let beside = dir.join(name);
            if beside.is_file() { return Some(beside); }
        }
    }
    let path = std::env::var("PATH").ok()?;
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(name);
        if candidate.is_file() { return Some(candidate); }
    }
    None
}

/// Start the supervisor if the rendezvous does not already answer, and answer its target.
fn target() -> Result<Target, String> {
    let path = rendezvous_path();
    if let Ok(existing) = read_rendezvous(&path) {
        // ONLY OUR OWN, OR NOBODY'S (29/11). A supervisor builds every child's environment from its OWN
        // environment and reads the grant policy (tool_env_allow) once, both inherited from the process that
        // started it. Adopting another process's supervisor therefore ran this node's tools with that
        // process's environment and grants - test-tool-env-allow measured a granted GH_TOKEN withheld - and
        // tied this node's operations to that process's lifetime (test-federated-connector-read: a short
        // script's exit took the long-lived node's supervisor, and its read session, with it). A supervisor
        // with no owner is an operator's service, started for sharing, and is still adopted.
        // AND OUR OWN EXEC (13/12): an owned supervisor is adopted only by the image that started it, never across an exec.
        let adoptable = match existing.owner_pid {
            None => true,
            Some(owner) => owner == std::process::id() && existing.owner_exec.as_deref() == Some(exec_identity()),
        };
        if adoptable && post(&existing, "beat_age", &json!({})).is_ok() {
            return Ok(existing);
        }
        // Another process's supervisor, or a stale file: start one of our own (the file then names it).
    }
    if explicitly_off() {
        return Err(format!(
            "operations_supervisor_off: the supervisor is disabled and the runner is not in this binary any more ({})",
            path.display()
        ));
    }
    let program = program().ok_or_else(|| "operations_supervisor_missing: wa-operations-supervisor is neither beside this binary nor on PATH".to_string())?;
    if let Some(parent) = path.parent() { let _ = std::fs::create_dir_all(parent); }
    let _ = std::fs::remove_file(&path);
    let mut command = std::process::Command::new(&program);
    // A free port every time: a supervisor started by an earlier node may still be alive (it owns the children
    // that outlived it), and a fixed default would make the new one fail to bind and exit silently.
    command.arg("--port").arg("0");
    // Who owns it. The supervisor exits when THIS process is gone, so a node that dies without a chance to clean
    // up (kill -9, a crashed worker) does not leave its supervisor behind to adopt orphans of its own.
    command.arg("--owner-pid").arg(std::process::id().to_string());
    command.arg("--rendezvous").arg(&path);
    // Which image of this process it belongs to, and its lifeline: the supervisor's stdin is a pipe whose only writer
    // is this image (Rust opens it close-on-exec), so it reads EOF when this process execs or ends, and then exits once
    // the operations it holds have settled - a superseded supervisor never outlives its work or keeps an old
    // environment alive for the next image to find.
    command.arg("--owner-exec").arg(exec_identity());
    // Nothing to scrub any more: there is no environment variable, so the child cannot think it is a client
    // of itself. Its rendezvous is the `--rendezvous` argument above, which is the same file both sides read.
    command.stdin(std::process::Stdio::piped());
    let log = std::fs::OpenOptions::new().create(true).append(true).open(home().join(".wasm-agent/operations-supervisor.log"));
    match log {
        Ok(file) => {
            let copy = file.try_clone().map_err(|error| error.to_string())?;
            command.stdout(std::process::Stdio::from(file));
            command.stderr(std::process::Stdio::from(copy));
        }
        Err(_) => { command.stdout(std::process::Stdio::null()); command.stderr(std::process::Stdio::null()); }
    }
    let child = command.spawn().map_err(|error| format!("operations_supervisor_spawn: {}: {error}", program.display()))?;
    own(child);
    let deadline = std::time::Instant::now() + SPAWN_WAIT;
    loop {
        if let Ok(started) = read_rendezvous(&path) {
            if post(&started, "beat_age", &json!({})).is_ok() { return Ok(started); }
        }
        if std::time::Instant::now() > deadline {
            return Err(format!("operations_supervisor_unavailable: {} did not announce within {}s", path.display(), SPAWN_WAIT.as_secs()));
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// The supervisor this process talks to, resolved on first use and AGAIN after a call that cannot connect
/// (29/11: it was a once-for-ever cache, and a process whose supervisor had gone refused every later call with
/// "Connection refused"). Only a failed CONNECT is retried, once - any other failure is the call's own answer,
/// so a foreground command can never run twice.
static TARGET: Mutex<Option<Target>> = Mutex::new(None);
const UNREACHABLE: &str = "operations_supervisor_unreachable: ";

fn cached_target() -> Result<Target, String> {
    let mut held = TARGET.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some(target) = held.as_ref() { return Ok(target.clone()); }
    let fresh = target()?;
    *held = Some(fresh.clone());
    Ok(fresh)
}

fn forget_target(dead: &Target) {
    let mut held = TARGET.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if held.as_ref().is_some_and(|target| target.port == dead.port && target.token == dead.token) { *held = None; }
}

/// THE SUPERVISOR THIS PROCESS STARTED IS RELEASED WHEN THIS PROCESS EXITS (06/12).
///
/// MEASURED on avell 06/12: `wa factory` starts a supervisor to run its git commands, prints, and exits; the
/// supervisor's watchdog notices the dead owner on its next 500 ms tick. For that half second it is a process in
/// the caller's group, and the agent's shell tool - which fails a command that leaves one behind - reported
/// `wa factory` and `wa session park` as failures every time. On an ordinary exit the owner now tells its
/// supervisor it is leaving and waits for it (bounded), so nothing of ours outlives the command. A death that
/// runs no exit handler (kill -9, an exec) is still the watchdog's.
static OWNED: Mutex<Option<std::process::Child>> = Mutex::new(None);
static RELEASE_ONCE: std::sync::Once = std::sync::Once::new();
const RELEASE_WAIT: Duration = Duration::from_millis(1500);

fn own(child: std::process::Child) {
    if let Ok(mut held) = OWNED.lock() { *held = Some(child); }
    RELEASE_ONCE.call_once(|| {
        // SAFETY: `release_owned` is an `extern "C"` function that takes nothing and unwinds nothing.
        // Windows has no libc dependency here; there the supervisor's watchdog releases it (see above).
        #[cfg(unix)]
        unsafe { libc::atexit(release_owned); }
    });
}

extern "C" fn release_owned() {
    // try_lock: an exit handler must never wait on a lock a dying thread may hold.
    let Ok(mut held) = OWNED.try_lock() else { return };
    let Some(mut child) = held.take() else { return };
    let target = TARGET.try_lock().ok().and_then(|cached| cached.clone());
    match target {
        Some(target) => { let _ = post_within(&target, "owner_exit", &json!({}), Duration::from_millis(500)); }
        // It never announced itself: there is nothing to ask, so it is stopped.
        None => { let _ = child.kill(); }
    }
    let deadline = std::time::Instant::now() + RELEASE_WAIT;
    loop {
        match child.try_wait() {
            Ok(Some(_)) | Err(_) => return,
            Ok(None) if std::time::Instant::now() > deadline => return,
            Ok(None) => std::thread::sleep(Duration::from_millis(5)),
        }
    }
}

fn post(target: &Target, verb: &str, args: &Value) -> Result<Value, String> {
    post_within(target, verb, args, READ_TIMEOUT)
}

fn post_within(target: &Target, verb: &str, args: &Value, read_timeout: Duration) -> Result<Value, String> {
    let address: std::net::SocketAddr = format!("{}:{}", target.address, target.port)
        .parse()
        .map_err(|error| format!("address {}: {error}", target.address))?;
    let mut stream = TcpStream::connect_timeout(&address, CONNECT_TIMEOUT.min(read_timeout)).map_err(|error| format!("{UNREACHABLE}{error}"))?;
    stream.set_read_timeout(Some(read_timeout)).map_err(|error| error.to_string())?;
    stream.set_write_timeout(Some(CONNECT_TIMEOUT.min(read_timeout))).map_err(|error| error.to_string())?;
    let body = json!({"schema": 1, "verb": verb, "args": args}).to_string();
    let request = format!(
        "POST /call HTTP/1.1\r\nhost: {}\r\nx-wa-operations-token: {}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
        target.address, target.token, body.len(), body
    );
    stream.write_all(request.as_bytes()).and_then(|_| stream.flush()).map_err(|error| error.to_string())?;
    let mut answer = Vec::new();
    let _ = (&mut stream).take(64 * 1024 * 1024).read_to_end(&mut answer);
    let split = answer.windows(4).position(|window| window == b"\r\n\r\n").ok_or_else(|| "operations_supervisor_no_answer".to_string())?;
    let envelope: Value = serde_json::from_slice(&answer[split + 4..])
        .map_err(|error| format!("operations_supervisor_answer_unreadable: {error}"))?;
    if envelope["ok"].as_bool() == Some(true) {
        return Ok(envelope["value"].clone());
    }
    Err(envelope["error"].as_str().unwrap_or("operations_supervisor_refused").to_string())
}

/// One verb, through the node's supervisor.
/// THE NODE KEEPS BEATING WHILE IT WAITS (29/11). In process, the runner beat the node (`NodeFacts::beat`) while it
/// waited on a command; across the wire a foreground call blocks on this socket for the whole command, and the
/// node's own beat stopped - host heartbeat_tests::a_running_command_keeps_beating measured 7 s, past the 2 s at
/// which /health says ok:false and the window calls the node offline. A ticker beats every 400 ms for as long
/// as one call is in flight, and stops when it returns.
fn beating<T>(work: impl FnOnce() -> T) -> T {
    let done = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = done.clone();
    let ticker = std::thread::spawn(move || {
        while !flag.load(std::sync::atomic::Ordering::Acquire) {
            std::thread::park_timeout(Duration::from_millis(400));
            if flag.load(std::sync::atomic::Ordering::Acquire) { break; }
            crate::serve::beat();
        }
    });
    let answer = work();
    done.store(true, std::sync::atomic::Ordering::Release);
    ticker.thread().unpark();
    let _ = ticker.join();
    answer
}

pub fn call(verb: &str, args: &Value) -> Result<Value, String> {
    beating(|| call_now(verb, args))
}

fn call_now(verb: &str, args: &Value) -> Result<Value, String> {
    // The node names a git variable it carries before the supervisor spawns anything with the call
    // (wa_operation::report_inherited_git_env): once per name and node pid, on this process's stderr.
    wa_operation::report_inherited_git_env();
    let target = cached_target()?;
    match stamped_post(&target, verb, args) {
        Err(error) if error.starts_with(UNREACHABLE) => {
            forget_target(&target);
            stamped_post(&cached_target()?, verb, args)
        }
        other => other,
    }
}

fn stamped_post(target: &Target, verb: &str, args: &Value) -> Result<Value, String> {
    // WHOSE THREAD ASKED (29/11). In process, the runner read the calling thread's task owner (`run:<id>`, a
    // child's session) and it took precedence over the caller's `owner` field. Since 03579b19c the runner is
    // another process and has no such thread, so every operation was recorded under the Lua-stamped owner, and
    // `/health` could never match a lane's run to the operation it waits on (health-waiting-on-op went red).
    // The owner travels with the call now, and the supervisor holds it for that call alone.
    // The same is true of the two facts a shell child's environment is built from (29/11): the thread's
    // PROVENANCE (a run of a session is `orchestrator`, a subagent task `child` - the commit guard in
    // .githooks/pre-commit reads it as WASM_AGENT_PROVENANCE) and whether this thread is IN A TURN
    // (WASM_AGENT_IN_TURN). Asked of the supervisor's own process they were always empty and false, so no shell
    // child carried either since 03579b19c (host heartbeat_tests: shell_child_carries_the_provenance_the_host_knows).
    match args {
        Value::Object(fields) => {
            let mut stamped = fields.clone();
            if let Some(owner) = crate::subagents::current_owner() {
                stamped.insert("task_owner".into(), Value::String(owner));
            }
            if let Some(provenance) = crate::subagents::current_provenance() {
                stamped.insert("task_provenance".into(), Value::String(provenance.into()));
            }
            // THE CHILD'S `build` GRANT (docs/EVOLUTION-PLAN.md section 1) travels beside the provenance, for
            // the same reason: the shell's environment is built in the runner's process, so the one fact the
            // runner cannot read for itself is the grant its own thread was given. Absent means not granted.
            stamped.insert("task_build_lock".into(), Value::Bool(crate::subagents::current_build_lock()));
            stamped.insert("task_in_turn".into(), Value::Bool(crate::serve::in_turn()));
            post(target, verb, &Value::Object(stamped))
        }
        _ => post(target, verb, args),
    }
}

// ---- the surface the node already called, with the same names and the same JSON ------------------------
pub fn control(action: &str, args: &Value, _shell: &(String, String)) -> Result<Value, String> {
    call("control", &json!({"action": action, "args": args}))
}

pub fn foreground(
    program: &str,
    flag: &str,
    command: &str,
    cwd: &str,
    seconds: u64,
    context: &Value,
    stdin: Option<&str>,
) -> Result<Value, String> {
    call("foreground", &json!({"program": program, "flag": flag, "command": command, "cwd": cwd,
                              "seconds": seconds, "context": context, "stdin": stdin}))
}

pub fn health() -> Value {
    call("health", &json!({})).unwrap_or_else(|error| json!([{"error": error}]))
}

pub fn health_scope(session: &str) -> Value { health_scope_for(session, true, "") }

pub fn health_scope_for(session: &str, node_wide: bool, owner: &str) -> Value {
    call("health_scope", &json!({"session": session, "node_wide": node_wide, "owner": owner}))
        .unwrap_or_else(|error| json!({"error": error}))
}

pub fn elsewhere_count(session: &str) -> usize {
    call("elsewhere_count", &json!({"session": session}))
        .ok()
        .and_then(|value| value.as_u64())
        .unwrap_or(0) as usize
}

/// A claimed resource's process, observed by the process that owns it.
pub fn observe_owned_child(id: &str, pid: u32, owner: &str) -> Result<Value, String> {
    call("owned_child", &json!({"id": id, "pid": pid, "owner": owner}))
}

/// The supervisor's own heartbeat, for `/health`'s stall view.
pub fn beat_age_ms() -> Option<u64> {
    call("beat_age", &json!({})).ok().and_then(|value| value["beat_age_ms"].as_u64())
}

/// The process world's runner: the supervisor seam, offered to `wa:process`.
///
/// `wa-kernel-runtime` owns the world and cannot reach this crate, so the node hands it over at startup and the
/// world asks here for every spawn and every record read - one owner of the supervisor (law 17).
pub struct SupervisorRunner;

impl wa_kernel_runtime::process_world::Runner for SupervisorRunner {
    fn foreground(
        &self,
        program: &str,
        line: &str,
        context: &serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        foreground(program, "-c", line, "/", 300, context, None)
    }

    fn call(&self, method: &str, args: serde_json::Value) -> Result<serde_json::Value, String> {
        call(method, &args)
    }
}
