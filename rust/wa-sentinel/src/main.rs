//! wa-sentinel — the process outside the node.
//!
//! Every failure that mattered had one shape: **the only process that could act was the one that
//! needed acting on.** A node cannot restart itself, because the turn doing the restarting runs on the
//! node it is stopping — the stop is the last command it ever executes. A dead node cannot say why it
//! died. And a node cannot be trusted to judge whether it should be woken: that spends money.
//!
//! So this is a small process that lives outside, watches, and acts on *declared* requests:
//!
//!   * it is the only thing that starts, stops or installs a node
//!   * it never holds a conversation, a model or the ledger — it executes a fixed verb list
//!   * every action is logged with its reason, and nothing happens silently
//!   * waking a model is budgeted, because that is the only thing here that costs money
//!
//! The interface is a **drop-box**: `<config>/sentinel/requests/*.json`. A file survives the death of
//! whoever wrote it, so an agent can ask for a restart and then die with the node — which is exactly
//! what happens — and the request still lands. No socket, no protocol, and it works when the node is
//! down, which is when you need it most.
//!
//! Verbs (a fixed list, never a shell — the thing that can restart your agent must not be something
//! your agent can talk into anything):
//!
//!   request restart  [--reason TEXT]
//!   request deploy   --expected-sha FULL_SHA --owner OWNER --session ID [--reason TEXT]
//!   request wake     --session ID --prompt TEXT [--reason TEXT]
//!   request run      --script PATH [--reason TEXT]     (a script the operator installed)
//!   once | watch | status | health | start | stop | help
//!
//! `request` writes the file and returns; `watch` performs it. That split is the whole point: the
//! writer may die immediately afterwards.

use anyhow::{bail, Context, Result};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

// The `spell` verb: executing a declared plan while the node cannot execute it. A module rather
// than more functions here, because it is a different kind of thing - the verbs in this file act on
// the node, and this one carries out a sequence the *agent* wrote, under a whitelist.
mod spell;
mod jobs;
mod script_runner;
mod instance;
// Observation of the request queue: status, progress and failure, kept where `status`, `/health` and the
// window can read them. Dispatch never consults it.
mod queue;
// Observation of the protocol directories: one audit line per (id, problem) instead of one per tick, and a
// directory that cannot be observed retired instead of asked forever. Measured on `work` 2026-11-18:
// 523,067 `return-observation-problem` lines for 75 ids, all of them the same missing-file error.
mod observation;

// Who owns the watcher's role: the supervisor a deploy must not fight, and the one a kill switch must ask.
// The decision is a pure function over facts about *the watcher* - the supervisor it was told about, its
// own control group, what it recorded when it took the role - gathered by `identity()` below and decided
// in `role::owner_of`, so it is reachable and testable everywhere, without systemd and without a Linux
// node; only the exec half is POSIX, and on Windows the answer is always "ourselves" because there is no
// unit manager to ask.
#[cfg_attr(windows, allow(dead_code))]
mod role;

// Stopping and starting a node through the Win32 API instead of through a spawned shell. The safety
// rule it must preserve - act on a pid the OS gave us, never on an image name - lives in the caller,
// and is what `SENTINEL.md` requires; see the module header for why the mechanism cannot weaken it.
#[cfg(windows)]
mod winproc;
#[cfg(windows)]
mod windows_service;

fn service_stopping() -> bool {
    #[cfg(windows)] {return windows_service::stopping();}
    #[cfg(not(windows))] {false}
}
fn service_lifecycle(name: &str, verb: &str) -> Result<()> {
    #[cfg(windows)] {return windows_service::lifecycle(name, verb);}
    #[cfg(not(windows))] {let _=(name,verb);bail!("Windows service lifecycle is unavailable on this platform");}
}

// The watchdog, when one owns the node's pid (`WA_WATCHDOG=1`): the verbs that stop and start the kernel
// are delegated instead of done twice by two supervisors (docs/SENTINEL.md, "The watchdog, and what it
// takes over"). The decision is a pure function over the switch and what the supervisor recorded.
mod watchdog;
/// Who keeps this node busy, for how long, and whether a held deploy may pass over them (22/11).
mod holders;
#[cfg(test)]
mod holders_tests;

mod deploy_protocol;
mod deploy_bootstrap;
// One deploy, one report, written on disk before the installer starts and settled by whichever process
// outlives it: the sentinel's wait on the child, the installer's own result file, or the watchdog.
mod installer_outcome;
#[path = "installer_outcome_tests.rs"]
mod installer_outcome_tests;
mod deploy_outcome;
mod sentinel_return;
#[cfg(test)]
mod sentinel_return_tests;
#[cfg(test)]
mod supervision_tests;
#[cfg(test)]
mod return_engine_tests;
#[cfg(test)]
mod observation_io_tests;
#[cfg(test)]
mod run_script_tests;
#[cfg(test)]
mod node_script_tests;
#[cfg(test)]
mod deploy_protocol_tests;
#[cfg(test)]
mod deploy_recovery_tests;
#[cfg(test)]
mod deploy_outcome_tests;
#[cfg(test)]
mod target_identity_tests;
#[cfg(test)]
mod quiet_launch_tests;
#[cfg(test)]
mod intake_tests;
#[cfg(test)]
mod queue_tests;
#[cfg(test)]
mod foreign_home_tests;
// Withdrawing a request: the operator's answer to a request that is held and no longer wanted, and the
// refusal that keeps a claimed one running. A file of its own because it is about the queue's contract.
#[cfg(test)]
#[path = "withdraw_tests.rs"]
mod withdraw_tests;
// The return-observation lane: one line per (id, problem), then the directory leaves the lane.
// WHICH USER-FACING FEATURES STILL WORK ON THIS NODE (lua/core/feature_health.lua keeps the facts):
// `wa health` prints them after the node's own document, so the answer survives a node that will not
// start - which is the state the question is usually asked in.
mod feature_health;
#[cfg(test)]
#[path = "feature_health_tests.rs"]
mod feature_health_tests;

#[cfg(test)]
#[path = "observation_tests.rs"]
mod observation_tests;
#[cfg(test)]
mod publish_loop_tests;

// ---------------------------------------------------------------- paths

pub(crate) fn home() -> PathBuf {
    if let Ok(value) = std::env::var("WASM_AGENT_HOME") {
        if !value.is_empty() {
            return PathBuf::from(value);
        }
    }
    if cfg!(windows) {
        if let Ok(value) = std::env::var("USERPROFILE") {
            if !value.is_empty() {
                return PathBuf::from(value);
            }
        }
    }
    std::env::var("HOME").map(PathBuf::from).unwrap_or_else(|_| PathBuf::from("."))
}

fn config_dir() -> PathBuf {
    let dir = home().join(".wasm-agent");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub(crate) fn sentinel_dir() -> PathBuf {
    let dir = config_dir().join("sentinel");
    // `claimed` too: a request is renamed into it before it is performed, and a missing directory
    // would make that rename fail - which, after the claim-before-work change, would mean no request
    // was ever processed at all. It is created here with the others so it cannot be forgotten.
    // `withdrawn` is a lane of its own and not `done`: a request the operator took out of the queue never
    // ran, and a later reader must not find it among the ones that settled with a result.
    for sub in ["requests", "done", "failed", "claimed", "withdrawn"] {
        let _ = std::fs::create_dir_all(dir.join(sub));
    }
    dir
}

pub(crate) fn log_path() -> PathBuf {
    sentinel_dir().join("sentinel.log")
}

fn pid_path() -> PathBuf {
    sentinel_dir().join("sentinel.pid")
}

fn stop_path() -> PathBuf {
    sentinel_dir().join("stop")
}

fn watcher_lock_path() -> PathBuf {
    sentinel_dir().join("watcher.lock")
}

fn start_lock_path() -> PathBuf {
    sentinel_dir().join("start.lock")
}

fn request_lock_path() -> PathBuf {
    sentinel_dir().join("request.lock")
}

/// IS THIS STILL MY BOX? (factory law 3, Fable 01/12). MEASURED 01/12 01:28Z: a row started a watcher in a scratch home,
/// its cleanup removed the home, and the watcher ran on for minutes - every tick's `stop_path()` goes through
/// `sentinel_dir()`, which RECREATES the box, so a stop file could never be seen and nothing ended it. The watcher
/// holds its lock file open; when the file at the lock's path is no longer that file (removed, or replaced by a new
/// box), the box it was started for is gone and the watcher exits - without touching the path, so nothing is recreated.
pub(crate) fn box_still_mine(lock: &std::fs::File, path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let (Ok(held), Ok(now)) = (lock.metadata(), std::fs::metadata(path)) else { return false };
        held.dev() == now.dev() && held.ino() == now.ino()
    }
    #[cfg(not(unix))]
    { let _ = (lock, path); true }
}

fn open_lock(path: &Path) -> Result<std::fs::File> {
    Ok(std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(path)?)
}

#[derive(Debug, PartialEq, Eq)]
enum WatcherState {
    Running,
    NotRunning,
    LegacyUnverified(u32),
}

fn classify_watcher(lock_busy: bool, recorded_pid: Option<u32>, recorded_pid_trusted: bool) -> WatcherState {
    if lock_busy {
        WatcherState::Running
    } else if let Some(pid) = recorded_pid.filter(|_| recorded_pid_trusted) {
        // A pre-lock sentinel might still be watching. Do not start a second watcher based on
        // incomplete evidence; require an operator to check status/service before retrying.
        WatcherState::LegacyUnverified(pid)
    } else {
        WatcherState::NotRunning
    }
}

/// DOES THE PID FILE STILL NAME A WATCHER? (29/11, Victor: "just turning the node instance on should make it reachable".)
///
/// MEASURED on work (a docker container): the lifetime lock was free, `sentinel.pid` still said `16` from the container
/// before, and in the NEW pid namespace pid 16 was alive again - almost certainly the entrypoint's own `wa-sentinel
/// start`, the third child it spawns. A bare `kill -0` said "alive", so the watcher refused to start with
/// "unverified live pid 16; refusing a second watcher" and NOTHING ran until a person typed `wa`. A pid file that
/// outlives its pid namespace is therefore not evidence of a watcher; two facts replace it:
///
///   (a) the recorded pid is not our own process - in a fresh namespace our own pid IS the number the stale file
///       carries, and a process cannot be a second copy of itself;
///   (b) the recorded pid is really a `wa-sentinel ... watch` process, read from /proc/<pid>/exe and cmdline, so a
///       recycled number held by any other program is not mistaken for the watcher.
///
/// Where /proc says nothing (Windows), only (a) is applied: the fallback keeps its old meaning rather than inventing
/// a pass, because there the pid cannot be recycled across a container restart the way it was here.
fn watcher_pid_trusted(pid: u32) -> bool {
    if pid == 0 || pid == std::process::id() { return false; }
    if !pid_alive(pid) { return false; }
    #[cfg(windows)] { true }
    #[cfg(not(windows))] { pid_looks_like_watch(pid) }
}

/// /proc evidence that this pid runs the watcher: the executable is a wa-sentinel, and its arguments name the watch
/// verb. Both halves are required - the entrypoint also runs `wa-sentinel`, but with `start` (which is the very process
/// that inherited the stale number).
#[cfg(not(windows))]
fn pid_looks_like_watch(pid: u32) -> bool {
    let exe_named = std::fs::read_link(format!("/proc/{pid}/exe")).ok()
        .and_then(|path| path.file_name().and_then(|name| name.to_str().map(|s| s.to_string())))
        .map(|name| name.starts_with("wa-sentinel"))
        .unwrap_or(false);
    let args: Vec<String> = std::fs::read(format!("/proc/{pid}/cmdline")).map(|raw| {
        String::from_utf8_lossy(&raw).split('\0').filter(|part| !part.is_empty()).map(|part| part.to_string()).collect()
    }).unwrap_or_default();
    if args.is_empty() { return false; }
    let named = exe_named || args.first().map(|first| {
        first.rsplit('/').next().map(|name| name.starts_with("wa-sentinel")).unwrap_or(false)
    }).unwrap_or(false);
    named && args.iter().any(|arg| arg == "watch")
}

/// Probe the lifetime lock held only by `watch`. The pid fallback detects an older installed build
/// that predates the lock; in that ambiguous case, fail closed instead of launching a duplicate.
fn watcher_state() -> Result<WatcherState> {
    let file = open_lock(&watcher_lock_path())?;
    let lock_busy = match file.try_lock() {
        Ok(()) => false,
        Err(std::fs::TryLockError::WouldBlock) => true,
        Err(std::fs::TryLockError::Error(error)) => {
            return Err(error).context("prove whether the sentinel watcher is running")
        }
    };
    drop(file);
    if lock_busy {return Ok(WatcherState::Running);}
    let pid = std::fs::read_to_string(pid_path()).ok()
        .and_then(|text| text.trim().parse::<u32>().ok());
    let trusted = pid.map(watcher_pid_trusted).unwrap_or(false);
    Ok(classify_watcher(lock_busy, pid, trusted))
}

fn queue_lock() -> Result<std::fs::File> {
    let file=open_lock(&request_lock_path())?;
    let until=Instant::now()+Duration::from_secs(2);
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(std::fs::TryLockError::WouldBlock) if Instant::now()<until => std::thread::sleep(Duration::from_millis(10)),
            Err(error) => bail!("request queue ownership unavailable: {error}"),
        }
    }
}
fn claim_request(path:&Path,claim:&Path) -> Result<bool> {
    let _lock=queue_lock()?;
    match std::fs::rename(path,claim) {
        Ok(()) => Ok(true),
        Err(error) if error.kind()==std::io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error).context("claim request without losing its evidence"),
    }
}
fn preflight() -> Result<()> {
    let state=watcher_state()?;
    let pid=std::fs::read_to_string(pid_path()).ok().and_then(|p|p.trim().parse::<u32>().ok());
    let _lock=queue_lock()?;
    let inventory=(|| -> Result<Vec<String>> {
        let mut pending=Vec::new();
        for lane in ["requests","claimed"] {
            for file in deploy_requests_in(&sentinel_dir().join(lane))? {
                pending.push(format!("{lane}/{}",file.file_name().unwrap_or_default().to_string_lossy()));
            }
        }
        Ok(pending)
    })();
    let (pending,inventory_error)=match inventory {Ok(pending)=>(pending,None),Err(error)=>(Vec::new(),Some(format!("{error:#}")))};
    println!("{}",json!({"schema":1,"watcher":match state {WatcherState::Running=>"running",WatcherState::NotRunning=>"not_running",WatcherState::LegacyUnverified(_)=>"unverified"},
        "watcher_pid":pid,"ownership":"watcher_lifetime_lock","stop_file":stop_path().exists(),"pending_deploys":pending,"inventory_verified":inventory_error.is_none(),"inventory_error":inventory_error,
        "capabilities":{"atomic_deploy_dedupe":true,"health_free":true}}));
    Ok(())
}

/// Where the watcher records who owns its lifecycle, in the words `WA_SENTINEL_SUPERVISOR` uses.
fn recorded_owner_path() -> PathBuf {
    sentinel_dir().join("supervisor")
}

/// The facts `role::owner_of` decides from. Every one of them is about *the watcher*, so an operator's
/// shell outside the unit reaches the same answer as the unit's own process - which is the whole point:
/// deciding from the caller's control group made a shell's `stop` a no-op under `Restart=always` and a
/// shell's `restart` a second watcher beside the unit's own.
pub(crate) fn identity() -> role::Identity {
    role::Identity {
        declared: std::env::var("WA_SENTINEL_SUPERVISOR")
            .ok()
            .filter(|value| !value.trim().is_empty()),
        watcher: running_watcher_cgroup(),
        recorded: std::fs::read_to_string(recorded_owner_path())
            .ok()
            .filter(|text| !text.trim().is_empty()),
        caller: std::fs::read_to_string("/proc/self/cgroup").ok(),
    }
}

/// Who owns the running watcher's lifecycle, from this process's own vantage point.
pub(crate) fn owner() -> role::Owner {
    role::owner_of(&identity())
}

/// The running watcher's control group, read from the pid the watcher itself wrote down.
///
/// Two checks before it is believed, because a pid file outlives the process it names: `pid_alive` (a
/// recycled number is not a watcher) and `pid_is_watching` (the pid must still be a *watching sentinel*).
/// Without the second, a recycled pid sitting in some other service would make `stop` stop that service.
fn running_watcher_cgroup() -> Option<String> {
    let pid = std::fs::read_to_string(pid_path()).ok()?.trim().parse::<u32>().ok()?;
    if !pid_alive(pid) {
        return None;
    }
    let (comm, argv) = (
        std::fs::read_to_string(format!("/proc/{pid}/comm")).unwrap_or_default(),
        std::fs::read(format!("/proc/{pid}/cmdline")).unwrap_or_default(),
    );
    let mine = std::env::current_exe()
        .ok()
        .and_then(|me| me.file_stem().map(|stem| stem.to_string_lossy().to_string()))
        .unwrap_or_default();
    if !is_watching(comm.trim(), &argv, &mine) {
        return None;
    }
    std::fs::read_to_string(format!("/proc/{pid}/cgroup")).ok()
}

/// Is `pid` a watching sentinel? Answered by the program's *name and verb*, never by its path.
///
/// The **name**, because the same build is installed twice on the node: `/usr/local/bin/wa-sentinel` is what
/// the unit starts (`ExecStart=`, measured on the node) and `~/.local/bin/wa-sentinel` is what `$PATH` puts
/// first and what `deploy.sh` replaces - the same sha256 in both places. Comparing paths would therefore
/// refuse the truth on the machine this decision exists for, and an operator's `wa-sentinel stop` would fall
/// back to a stop file under `Restart=always` - the bug this file was changed to fix. `/proc/<pid>/comm` is
/// the kernel's own copy of the executable's file name, and both it and `/proc/<pid>/cmdline` are readable
/// for a process of *any* owner (measured on the node against pid 1), so a root-owned watcher is still
/// identifiable from an operator's unprivileged shell - which `/proc/<pid>/exe` is not.
///
/// The **verb**, because a recycled number taken by another `wa-sentinel` - a `restart`, a `once` - is not
/// the watcher whose lifecycle is in question.
///
/// There is no `/proc` on Windows (both reads are empty, and there is no unit manager to ask either), so this
/// is false there and the answer stays `Ourselves`.
pub(crate) fn is_watching(comm: &str, argv: &[u8], my_name: &str) -> bool {
    // The kernel truncates `comm` to 15 characters; compare like for like.
    let mine = &my_name[..my_name.len().min(15)];
    if mine.is_empty() || comm != mine {
        return false;
    }
    argv.split(|byte| *byte == 0).any(|argument| argument == b"watch")
}

/// Write down who owns this watcher, from the watcher's own answer, when it takes the role.
///
/// This is what makes `wa-sentinel stop` work from an operator's shell in the window where the unit's
/// watcher is dead and `Restart=always` has not brought it back yet (`RestartSec=5`), and what lets an
/// unprivileged shell ask the manager about a root-owned watcher whose `/proc` entries it cannot inspect.
/// A watcher inside a unit it cannot claim removes the record instead: a record naming a unit that is not
/// the watcher's supervisor is a worse answer than none, and it is one an operator cannot see.
pub(crate) fn record_owner() {
    let who = owner();
    match role::describe(&who) {
        Some(text) => match std::fs::write(recorded_owner_path(), format!("{text}\n")) {
            Ok(()) => say(&format!("supervisor: {text} recorded for the next stop or restart")),
            Err(error) => say(&format!("could not record the supervisor ({text}): {error}")),
        },
        None => {
            let _ = std::fs::remove_file(recorded_owner_path());
            if let role::Owner::Unrecognised { unit } = &who {
                say(&format!(
                    "inside {unit}, which this cannot claim as its supervisor - lifecycle verbs will refuse \
                     until WA_SENTINEL_SUPERVISOR says otherwise"
                ));
            }
        }
    }
}

/// The node's port: what the operator set, else the default the installer uses.
pub(crate) fn node_port() -> u16 {
    std::env::var("WASM_AGENT_PORT").ok().and_then(|v| v.parse().ok()).unwrap_or(8799)
}

pub(crate) fn client_port() -> u16 {
    std::env::var("WASM_AGENT_CLIENT_PORT").ok().and_then(|v| v.parse().ok()).unwrap_or(8800)
}

/// Where the installed binary lives. Not derived from the config directory: the install and the state
/// are in different places, and guessing wrong made `restart` report "nothing installed at
/// C:\Users\Victor\wasm-agent\wa.exe" - a path that never existed.
// A SENTINEL ACTS ONLY ON THE HOME WHOSE SENTINEL IT IS (Fable 01/12). MEASURED 30/11 23:14Z and 23:15Z: a scratch
// install's copy of this binary, run as `<scratch>/install/wa-sentinel stop` from a shell whose HOME was the
// operator's, resolved the LIVE home - it wrote the live stop file and asked the live unit manager to stop
// wa-sentinel.service, and the live sentinel stayed down for two hours.
//
// THE HOME SAYS WHO ITS SENTINEL IS, NOT THE CALLER'S ENVIRONMENT (Fable's read): the box records its owner,
// <home>/.wasm-agent/sentinel/owner = the canonical path of the sentinel that serves this home. It is written by the
// installer (deploy.sh, named) and by the first place-ruled call of a home that has none. WA_INSTALL_DIR never
// overrides it - a scratch script that exports WA_INSTALL_DIR=<scratch install> with the operator's HOME is exactly
// the incident with one more variable set. Bytes cannot decide either (the scratch copy was a byte copy).
//   * a recorded owner: only that binary, or the binary the sentinel unit's ExecStart names (the node runs
//     /usr/local/bin/wa-sentinel beside ~/.local/bin's copy), may run a place-ruled verb;
//   * no record (migration): the home is claimed by the sentinel its unit names, else by <home>/.local/bin's - never
//     by whoever calls first with an env var; a refused caller writes nothing, not even the record;
//   * no record and no installed sentinel: a fresh home, and the first place-ruled call claims it.
#[derive(Debug, PartialEq)]
pub(crate) enum Place { Allow, Claim(PathBuf), Refuse(String) }

pub(crate) fn place_decision(exe: &Path, owner: Option<&Path>, home_installed: Option<&Path>, unit_binaries: &[PathBuf]) -> Place {
    let real = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let me = real(exe);
    let unit_names_me = unit_binaries.iter().any(|unit| real(unit) == me);
    let refuse = |who: &Path, why: &str| Place::Refuse(format!(
        "refused(foreign_home): this sentinel is {}, and the home it resolved ({}) belongs to {} ({why}). Nothing was written and no manager was asked. Run that sentinel, or point HOME/WASM_AGENT_HOME at this sentinel's own home.",
        me.display(), home().display(), who.display()));
    if let Some(owner) = owner {
        return if real(owner) == me || unit_names_me { Place::Allow } else { refuse(owner, "recorded in its box as the owner") };
    }
    let claimant = unit_binaries.first().cloned().or_else(|| home_installed.filter(|path| path.exists()).map(Path::to_path_buf));
    match claimant {
        Some(claimant) if real(&claimant) == me || unit_names_me => Place::Claim(me),
        Some(claimant) => refuse(&claimant, "the sentinel its unit names or the one installed in the home"),
        None => Place::Claim(me),
    }
}

pub(crate) fn owner_path() -> PathBuf {
    home().join(".wasm-agent").join("sentinel").join("owner")
}

/// The binaries a loaded sentinel unit starts, read from systemd (either manager); empty when there is none.
fn sentinel_unit_binaries() -> Vec<PathBuf> {
    if cfg!(windows) { return Vec::new(); }
    let unit = std::env::var("WA_SENTINEL_UNIT").ok().filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| "wa-sentinel.service".to_string());
    let mut found = Vec::new();
    for user in [false, true] {
        let mut command = std::process::Command::new("systemctl");
        if user { command.arg("--user"); }
        let Ok(output) = command.args(["show", &unit, "-p", "ExecStart", "--value"]).output() else { continue };
        let text = String::from_utf8_lossy(&output.stdout).to_string();
        for part in text.split(';') {
            if let Some(path) = part.trim().strip_prefix("path=") {
                found.push(PathBuf::from(path.trim()));
            }
        }
    }
    found
}

/// The verbs the place rule covers: lifecycle, the watcher, and everything that writes into the box or performs from it.
fn place_ruled(verb: &str) -> bool {
    matches!(verb, "request" | "job" | "protocol" | "recover" | "autostart" | "once" | "start" | "restart" | "stop" | "watch")
}

fn refuse_foreign_home(verb: &str) -> Result<()> {
    if cfg!(windows) || !place_ruled(verb) { return Ok(()); }
    let Ok(exe) = std::env::current_exe() else { return Ok(()); };
    let owner = std::fs::read_to_string(owner_path()).ok()
        .map(|text| text.lines().next().unwrap_or("").trim().to_string())
        .filter(|text| !text.is_empty()).map(PathBuf::from);
    let name = exe.file_name().map(PathBuf::from).unwrap_or_else(|| PathBuf::from("wa-sentinel"));
    let home_installed = home().join(".local").join("bin").join(name);
    // The cheap answer first: the unit is asked only when the record and the home alone refuse.
    let mut decision = place_decision(&exe, owner.as_deref(), Some(&home_installed), &[]);
    if matches!(decision, Place::Refuse(_)) || (owner.is_none() && matches!(decision, Place::Claim(_))) {
        decision = place_decision(&exe, owner.as_deref(), Some(&home_installed), &sentinel_unit_binaries());
    }
    match decision {
        Place::Allow => Ok(()),
        Place::Claim(me) => {
            let path = owner_path();
            if let Some(dir) = path.parent() { let _ = std::fs::create_dir_all(dir); }
            std::fs::write(&path, format!("{}\nclaimed by {verb} at {}\n", me.display(), now_epoch()))
                .with_context(|| format!("record this home's sentinel in {}", path.display()))?;
            Ok(())
        }
        Place::Refuse(refusal) => bail!("{refusal}"),
    }
}

pub(crate) fn installed_binary() -> PathBuf {
    if let Ok(value) = std::env::var("WA_INSTALL_DIR") {
        if !value.is_empty() {
            return PathBuf::from(value).join(if cfg!(windows) { "wa.exe" } else { "wa" });
        }
    }
    if cfg!(windows) {
        let base = std::env::var("LOCALAPPDATA").unwrap_or_else(|_| ".".into());
        return PathBuf::from(base).join("wasm-agent").join("wa.exe");
    }
    home().join(".local").join("bin").join("wa")
}

fn ui_dir() -> PathBuf {
    if let Ok(value) = std::env::var("WA_UI_DIR") {
        if !value.is_empty() {
            return PathBuf::from(value);
        }
    }
    installed_binary().parent().map(|p| p.join("ui")).unwrap_or_else(|| PathBuf::from("ui"))
}

// ---------------------------------------------------------------- logging

// Ordinary probes/captured commands must NEVER ask Windows for a console. The
// detached installer/watcher paths have their own explicit lifetime flags.
pub(crate) fn quiet_command(program:impl AsRef<std::ffi::OsStr>)->std::process::Command {
    let mut command=std::process::Command::new(program);
    #[cfg(windows)] {use std::os::windows::process::CommandExt;command.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);}
    command
}

pub(crate) fn now_epoch() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Append one line per action, with its reason. Nothing here happens silently: an action whose reason
/// is not written down is an action nobody can review.
pub(crate) fn audit(verb: &str, detail: &str, reason: &str) {
    use std::io::Write;
    let line = format!("{}\t{}\t{}\t{}\n", now_epoch(), verb, detail.replace('\n', " "), reason.replace('\n', " "));
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(log_path()) {
        let _ = file.write_all(line.as_bytes());
    }
}

pub(crate) fn say(message: &str) {
    #[cfg(windows)] if windows_service::active() {windows_service::log(message);return;}
    println!("  {message}");
}

/// A START THAT FAILS IS WRITTEN DOWN, NOT ONLY PRINTED (Fable 26/11, the work container).
///
/// MEASURED on work (a Docker container with no systemd), twice on 26/11 (10:36Z and 18:05Z): wa-entrypoint ran
/// `wa-sentinel autostart on` and then `wa-sentinel start`, the start failed, and its reason went to the container's
/// stdout only - the last "sentinel started" line in sentinel.log was 25/11 20:59Z. An hour later `wa update` answered
/// "no sentinel watcher ownership was verified", so whoever read the node had two symptoms and no cause: the ONE file
/// they read said nothing about either start.
///
/// The failure is therefore audited beside every other lifecycle fact, in the same tabbed shape (epoch, then
/// `start_failed`, then the reason), and only for `start`: a `stop` that fails is already reported by the verb and by
/// the exit code, and logging every verb's failure here would grow the file for reasons it was not written for.
pub(crate) fn note_failed_start(verb: &str, error: &anyhow::Error) {
    if verb != "start" { return; }
    audit("start_failed", &format!("{error:#}"), "the watcher was not started; nothing is watching this node");
}

// ---------------------------------------------------------------- the node

fn health_agent() -> ureq::Agent {
    // Bounded, like every other request in this project: a supervisor that can hang on the thing it is
    // supervising is not a supervisor.
    ureq::Agent::config_builder()
        .http_status_as_error(false)
        .timeout_connect(Some(Duration::from_secs(3)))
        .timeout_recv_response(Some(Duration::from_secs(5)))
        .timeout_recv_body(Some(Duration::from_secs(10)))
        .timeout_global(Some(Duration::from_secs(2)))
        .build()
        .into()
}

fn health_url() -> String {
    format!("http://127.0.0.1:{}/health", node_port())
}

/// The node's report exactly as it was sent. Kept separate from [`health`] because two readers want
/// different things from it: `status` needs it parsed into one activity answer, and `wa-sentinel health`
/// prints it verbatim - re-serialising it there would hand out a document the node did not write.
pub(crate) fn health_body() -> Option<String> {
    let response = health_agent().get(&health_url()).call().ok()?;
    let text = response.into_body().read_to_string().ok()?;
    (!text.trim().is_empty()).then_some(text)
}

pub(crate) fn health() -> Option<Value> {
    serde_json::from_str(&health_body()?).ok()
}

fn node_is_up() -> bool {
    health().is_some()
}

pub(crate) fn node_is_idle() -> bool {
    node_activity() == Some(true)
}

/// What `/health` says about whether a node can be interrupted, as a three-state answer.
///
/// `Some(true)` is a *positive* proof of idle: every signal the runtime offers says no work is in
/// flight. `Some(false)` is busy. `None` is "cannot tell" — the node is down, or the body is
/// missing a field this contract requires. Graceful maintenance treats `None` as busy and holds the
/// request, because stopping a node whose state is unknown is how a supervisor turns a slow run
/// into lost work. Starting a *down* node is still allowed: there is nothing to interrupt.
pub(crate) fn node_activity() -> Option<bool> {
    activity_of(&health()?)
}

/// The classification, split from the HTTP fetch so it can be tested against a literal body.
///
/// Fail-closed: every required field must be present and well-formed, and the new subagent summary
/// must have the exact shape the runtime promised. Anything else is `None` (ambiguous), which
/// graceful maintenance treats as busy. Scalars and arrays for `subagents` are rejected: the
/// contract is one object, not "whatever looks like a count".
pub(crate) fn activity_of(value: &Value) -> Option<bool> {
    // A STALLED NODE IS NOT A BUSY ONE (r8b (i), Fable 24/11). `ok:false` is how the runtime says a lane's beat
    // is gone; the old first line read that as "busy", so a dead lane held every restart and every deploy behind
    // an idle gate that could never open, and the node needed a human. The contract is NOT loosened: every field
    // below is still required (a body missing one is ambiguous, which is still busy), and "not busy" needs the
    // whole picture - no run in flight, no queue, no operation, no subagent - plus the runtime saying the stall
    // is a stall. A node that refuses runs for another reason (`run_journal_failed`) stays busy: interrupting it
    // is not what it needs.
    let ok = value.get("ok").and_then(Value::as_bool)?;
    let stalled_worker = value.get("worker").and_then(Value::as_str).map(|word| word == "stalled").unwrap_or(false);
    let journal_failed = value.get("run_journal_failed").and_then(Value::as_bool).unwrap_or(false);
    // These are required by the health contract. The old code defaulted `current`/`queue` to idle,
    // which is how a supervisor stops a node whose state it cannot actually see.
    let current = value.get("current")?;
    let queue = value.get("queue")?.as_u64()?;
    let overdue = value.get("operation_overdue")?.as_bool()?;
    if !current.is_null() {
        return Some(false);
    }
    if queue > 0 {
        return Some(false);
    }
    if overdue {
        return Some(false);
    }
    // A STALLED NODE IS NOT A BUSY ONE, BUT ONLY AN EMPTY ONE IS IDLE (r8b (i), Fable 24/11, corrected in
    // change/deploy-hold-r8b-2): the first cut of this returned Some(true) HERE - before the operations and
    // subagents checks below - so a stalled node with an unsettled background operation or a running subagent
    // read IDLE, and graceful maintenance (a deploy, a restart) would have killed that work. The decision is
    // therefore made at the END, after every other fact has been read; what a stall may skip is only the
    // "every worker is alive" loop, because that is the state the word describes.
    let stalled_now = !ok && stalled_worker && !journal_failed;
    // `workers` must be present and every child an object with a string state, whatever the state says (a
    // malformed child is ambiguous, never idle).
    let workers = value.get("workers")?.as_array()?;
    if !stalled_now {
        for worker in workers {
            let state = worker.as_object()?.get("state")?.as_str()?;
            if state != "alive" {
                return Some(false);
            }
        }
    } else {
        // Still validated when the stall is what is being read: a malformed entry is ambiguous, not idle.
        for worker in workers {
            worker.as_object()?.get("state")?.as_str()?;
        }
    }
    if !ok && !stalled_now {
        return Some(false); // not ok, and not the wedge this supervisor can clear: busy
    }
    // `execution_schema` is the runtime declaring which execution summary it reports. Schema 1
    // requires `subagents`; a legacy body may omit both. Any *other* schema is one this sentinel
    // does not know how to read, so it is ambiguous rather than idle. A present `subagents` field
    // must always have the strict shape, whatever the schema.
    let execution_schema = match value.get("execution_schema") {
        None => None,
        Some(Value::Number(number)) => Some(number.as_u64()?),
        Some(_) => return None,
    };
    if execution_schema.is_some_and(|schema| schema != 1) {
        return None; // an unknown execution schema cannot be read as idle
    }
    // Active operations are real side effects, not queued model work: a background command can
    // outlive the run that launched it, and `operation_overdue` only flags the tardy ones. So the
    // array itself is what says "busy". Schema 1 requires it; a legacy body may omit it.
    let operations = value.get("operations");
    if execution_schema == Some(1) && operations.is_none() {
        return None;
    }
    if let Some(operations) = operations {
        if !operations.is_null() {
            for entry in operations.as_array()? {
                let object = entry.as_object()?;
                // `operations::health()` filters to unsettled entries and omits `settled`, so an
                // absent marker means "not settled" (busy), not "malformed". A present one must be
                // a bool.
                let settled = match object.get("settled") {
                    None => false,
                    Some(value) => value.as_bool()?,
                };
                let state = object.get("state")?.as_str()?;
                if let Some(overdue) = object.get("overdue") {
                    if overdue.as_bool()? {
                        return Some(false);
                    }
                }
                if !settled {
                    return Some(false);
                }
                if let Some(cleanup) = object.get("cleanup") {
                    if cleanup.as_str()? == "unknown" {
                        return Some(false);
                    }
                }
                if !matches!(state, "done" | "cancelled" | "failed" | "exited" | "completed" | "ok") {
                    return None; // a settled state this sentinel does not know is ambiguous
                }
            }
        }
    }
    let subagents = value.get("subagents");
    if execution_schema == Some(1) && subagents.is_none() {
        return None; // schema 1 promises the field; its absence is ambiguous
    }
    if let Some(subagents) = subagents {
        if !subagents.is_null() {
            let object = subagents.as_object()?;
            let queued = object.get("queued")?.as_u64()?;
            let running = object.get("running")?.as_u64()?;
            let active = object.get("active")?.as_u64()?;
            if active != queued + running {
                return None; // a contradictory summary is ambiguous, never idle
            }
            if active > 0 {
                return Some(false);
            }
        }
    }
    // Optional legacy run reservations: any pending reservation or busy entry is work.
    if let Some(runs) = value.get("runs") {
        if !runs.is_null() {
            for entry in runs.as_array()? {
                let object = entry.as_object()?;
                if object.get("pending").and_then(Value::as_u64).unwrap_or(0) > 0 {
                    return Some(false);
                }
                if let Some(state) = object.get("state").and_then(Value::as_str) {
                    if matches!(state, "accepted" | "running" | "active" | "queued" | "pending" | "busy") {
                        return Some(false);
                    }
                }
            }
        }
    }
    // EVERYTHING ELSE SAID IDLE: now the stall can be honoured. A dead lane with nothing in flight has no work
    // to interrupt, so maintenance may proceed; with the `stalled_now` guard above, an operation, a subagent or
    // a pending run has already answered Some(false) long before this line.
    if stalled_now {
        return Some(true);
    }
    Some(true)
}

/// Whether a verb that replaces the node may proceed now. A busy node holds the request; a down
/// node is startable (nothing to interrupt); a node that answers but cannot prove its state holds.
pub(crate) fn safe_to_start_maintenance() -> bool {
    // The classification itself is `hold_for`, so that the reason a request is held is a value the caller
    // can log instead of a boolean that disappears into a `continue`. Every verb that waits for idle
    // answers this question the same way, and `restart` is one of them.
    hold_for("restart", node_activity(), node_is_up).is_none()
}

/// Why a request that replaces the node is being held right now, or `None` because it may proceed.
///
/// Split from the probes so the decision is testable without a live node, and so the hold has a *reason*
/// to log. The hold used to be silent - a bare `continue` - which made "waiting for idle"
/// indistinguishable from "nothing happened": the request sat in the box, nothing was written anywhere,
/// and the only way to tell was to wait for a deploy that never came.
///
/// A node that is *down* is still startable: there is nothing to interrupt, and refusing that would make
/// `restart` unable to fix a dead node, which is the failure it exists for.
pub(crate) fn hold_for<F: FnOnce() -> bool>(verb: &str, activity: Option<bool>, node_up: F) -> Option<&'static str> {
    if !waits_for_idle(verb) {
        return None;
    }
    match activity {
        Some(true) => None,
        Some(false) => Some("the node is busy: a run, a subagent or an operation is in flight"),
        None if node_up() => Some("the node answers /health but cannot prove it is idle"),
        None => None,
    }
}

/// The pid listening on a port. By *port*, never by image name: another `wa` on the machine may be
/// somebody's session, and killing every process that shares a name is how that session dies.
pub(crate) fn pid_on_port(port: u16) -> Option<u32> {
    #[cfg(windows)] {return winproc::listener_pid(port);}
    #[cfg(not(windows))] {
    // `ss` is not everywhere (the debian-slim sandbox image has no iproute2): without it every port read
    // as free, so a restart could not find the node it had to stop. /proc says the same thing.
    let Ok(output) = std::process::Command::new("ss").args(["-ltnp"]).output() else {
        return proc_listener_pid(port);
    };
    let text = String::from_utf8_lossy(&output.stdout);
    for line in text.lines() {
        if line.contains(&format!(":{port} ")) {
            if let Some(rest) = line.split("pid=").nth(1) {
                if let Some(pid) = rest.split(',').next().and_then(|p| p.parse().ok()) {
                    return Some(pid);
                }
            }
        }
    }
    None
    }
}

/// The pid listening on TCP `port` (IPv4 or IPv6), from /proc: the socket inode of the LISTEN row, then
/// the process holding that inode. Only processes this user can read are seen, which is every node this
/// sentinel can stop.
#[cfg(not(windows))]
fn proc_listener_pid(port: u16) -> Option<u32> {
    let inode = ["/proc/net/tcp", "/proc/net/tcp6"].iter()
        .filter_map(|path| std::fs::read_to_string(path).ok())
        .find_map(|table| listen_inode(&table, port))?;
    let target = format!("socket:[{inode}]");
    for entry in std::fs::read_dir("/proc").ok()?.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|name| name.parse::<u32>().ok()) else { continue };
        let Ok(fds) = std::fs::read_dir(entry.path().join("fd")) else { continue };
        for fd in fds.flatten() {
            if std::fs::read_link(fd.path()).map(|link| link.to_string_lossy() == target).unwrap_or(false) {
                return Some(pid);
            }
        }
    }
    None
}

/// The inode of the socket listening on `port` in a /proc/net/tcp{,6} table (state 0A = LISTEN).
pub(crate) fn listen_inode(table: &str, port: u16) -> Option<String> {
    let wanted = format!("{port:04X}");
    table.lines().skip(1).find_map(|line| {
        let fields: Vec<&str> = line.split_whitespace().collect();
        let local_port = fields.get(1)?.rsplit(':').next()?;
        (local_port.eq_ignore_ascii_case(&wanted) && *fields.get(3)? == "0A")
            .then(|| fields.get(9).map(|inode| inode.to_string()))?
    })
}

/// The node id a listener on `port` announces. `/sync/head` is unauthenticated and carries the
/// identity, so this is the one probe that distinguishes "our node" from "some program on our
/// port". It is best-effort: a wedged node may not answer, which is why `recover` does not require
/// it (the pid, creation time and image are still proved).
fn node_id_on_port(port: u16) -> Result<String> {
    // `read_capacity_busy` is the node saying "retry with backoff": its read lane is spawned on demand
    // and is briefly full after a start or under a burst of window polls. A restart refused on the
    // first 503 failed for that reason alone (28/10, live). Retried for WA_SENTINEL_IDENTITY_WAIT
    // seconds (30 by default) before it becomes the refusal it used to be at once.
    let wait = std::env::var("WA_SENTINEL_IDENTITY_WAIT").ok().and_then(|v| v.parse().ok()).unwrap_or(30u64);
    let deadline = Instant::now() + Duration::from_secs(wait);
    let mut pause = Duration::from_millis(250);
    loop {
        match node_id_on_port_once(port) {
            // A transport failure or a 5xx is the same "not now" from a node that is busy or still
            // binding: a deploy's restart refused on one `node_identity_http_unavailable` and rolled a
            // good build back (29/10, live). A wrong identity or a 4xx still refuses at once.
            Err(error) if retryable_identity_error(&error.to_string()) && Instant::now() < deadline => {
                std::thread::sleep(pause);
                pause = (pause * 2).min(Duration::from_secs(4));
            }
            other => return other,
        }
    }
}

fn retryable_identity_error(error: &str) -> bool {
    error.starts_with("node_identity_read_capacity_busy") || error.starts_with("node_identity_http_unavailable")
        || error.starts_with("node_identity_body_unavailable") || error.starts_with("node_identity_http_status:5")
}

fn node_id_on_port_once(port: u16) -> Result<String> {
    let url = format!("http://127.0.0.1:{port}/sync/head");
    let response = health_agent().get(&url).call().context("node_identity_http_unavailable")?;
    let status=response.status().as_u16();
    let text = response.into_body().read_to_string().context("node_identity_body_unavailable")?;
    let value: Value = serde_json::from_str(&text).context("node_identity_body_invalid")?;
    if status==503 && value["error"]=="read_capacity_busy" {bail!("node_identity_read_capacity_busy; no target authority");}
    if status!=200 {bail!("node_identity_http_status:{status}");}
    value.get("node_id").and_then(Value::as_str).map(str::to_string).context("node_identity_missing")
}

/// Prove that the pid listening on `port` is the node this sentinel started for the selected
/// instance, and return it. This is the guard `SENTINEL.md` requires: a port is not an identity.
///
/// A valid record proves pid, process creation time (a recycled pid has a different one), image,
/// home, binary and — when `probe_identity` — the live announced node id. A **missing** record is
/// the legacy case (a node started by `upgrade.sh`, which writes only `serve.pid`); it is adopted
/// only for a graceful stop and only with positive proof. A record that exists but is corrupt is an
/// error, never a fallback to the weaker path.
fn verify_target(port: u16, probe_identity: bool) -> Result<u32> {
    let listener = pid_on_port(port)
        .with_context(|| format!("nothing is listening on the node's port {port}"))?;
    let selected = instance::selected().unwrap_or_else(|_| instance::default_instance());
    let expected_home = PathBuf::from(&selected.home);
    let expected_binary = installed_binary();
    match instance::read_record() {
        Ok(Some(record)) => {
            if record.pid != listener {
                // A gate deploy (`deploy.sh` -> `upgrade.sh`) restarts the node outside the
                // sentinel and writes only `serve.pid`, so the record still names the previous
                // pid. Refusing here made `request restart` permanently dead after the first
                // deploy - measured: "record pid 2280" against a live 12236. If `serve.pid` names
                // this listener and the live node proves its identity, adopt the new pid and
                // rewrite the record; a stranger still fails the proof and is refused exactly as
                // before (a stale record with no matching `serve.pid` cannot be adopted).
                if !probe_identity {
                    bail!(
                        "refusing to stop pid {listener} on port {port}: it is not the node this sentinel started (record pid {})",
                        record.pid
                    );
                }
                return adopt_legacy(port, listener, &expected_home, &expected_binary);
            }
            if !instance::same_path(Path::new(&record.home), &expected_home) {
                bail!(
                    "refusing to stop pid {listener}: the record's home {} is not this instance's home {}",
                    record.home,
                    expected_home.display()
                );
            }
            if !instance::same_path(Path::new(&record.binary), &expected_binary) {
                bail!(
                    "refusing to stop pid {listener}: the record's binary {} is not the installed node {}",
                    record.binary,
                    expected_binary.display()
                );
            }
            match instance::process_start(listener) {
                Some(start) if start == record.process_start => {}
                Some(_) => bail!("refusing to stop pid {listener}: its creation time does not match the lifecycle record (the pid was reused)"),
                None => bail!("refusing to stop pid {listener}: cannot read its creation time to prove it is ours"),
            }
            match instance::process_image(listener) {
                Some(image) if instance::same_path(&image, Path::new(&record.binary)) => {}
                Some(image) => bail!(
                    "refusing to stop pid {listener}: image {} is not the recorded node {}",
                    image.display(),
                    record.binary
                ),
                None => bail!("refusing to stop pid {listener}: cannot read its image to prove it is ours"),
            }
            if probe_identity {
                let announced = node_id_on_port(port)?;
                if announced != record.node_id {
                    bail!(
                        "refusing to stop pid {listener}: the node on port {port} announces {:?}, not the recorded node_id {}",
                        announced,
                        record.node_id
                    );
                }
            }
            Ok(listener)
        }
        Ok(None) => {
            if !probe_identity {
                bail!(
                    "refusing to recover pid {listener} on port {port}: no lifecycle record, so its home and identity cannot be proven; legacy recovery is refused"
                );
            }
            adopt_legacy(port, listener, &expected_home, &expected_binary)
        }
        Err(error) => bail!(
            "refusing to stop pid {listener} on port {port}: the lifecycle record is unreadable or corrupt ({error}); refusing to fall back to serve.pid"
        ),
    }
}

/// Adopt a node started outside the sentinel (only `serve.pid` exists) — but only with positive
/// proof, and only for a graceful stop. The proof is: `serve.pid` names this listener, the image is
/// the installed node, the process creation marker is readable, the home's own key derives the
/// expected node id, and the live node announces exactly that id. The record is written **before**
/// the stop, so the creation marker is saved while the process is still alive.
fn adopt_legacy(port: u16, listener: u32, home: &Path, install: &Path) -> Result<u32> {
    // WHICH PID IS THE NODE (02/12): ONE ANSWER, in the same order scripts/lib/service-target.sh asks it.
    // Under a unit it is systemd MainPID and `serve.pid` is NOT read: that file is a copy which goes stale
    // whenever systemd restarts the node on its own (measured on avell 02/12: the file named 2335382, the
    // unit MainPID was 1133), and a stale copy is exactly what made this adoption refuse the node the unit
    // was really running. Without a unit the file stays the record, and it must name this listener.
    if let Some(unit) = owning_unit(install) {
        match unit_main_pid(&unit) {
            Some(pid) if pid == listener => {}
            Some(pid) => bail!("refusing to adopt pid {listener} on port {port}: {unit} runs pid {pid}, not this listener"),
            None => bail!("refusing to adopt pid {listener} on port {port}: {unit} owns this node and reports no MainPID"),
        }
    } else {
        let serve_pid = install
            .parent()
            .and_then(|dir| std::fs::read_to_string(dir.join("serve.pid")).ok())
            .and_then(|text| text.trim().parse::<u32>().ok());
        match serve_pid {
            Some(pid) if pid == listener => {}
            Some(pid) => bail!("refusing to adopt pid {listener} on port {port}: serve.pid records {pid}"),
            None => bail!("refusing to adopt pid {listener} on port {port}: no lifecycle record and no serve.pid, so it cannot be proven to be this node"),
        }
    }
    match instance::process_image(listener) {
        Some(image) if instance::same_path(&image, install) => {}
        Some(image) => bail!(
            "refusing to adopt pid {listener}: image {} is not the installed node {}",
            image.display(),
            install.display()
        ),
        None => bail!("refusing to adopt pid {listener}: cannot read its image to prove it is the installed node"),
    }
    let process_start = instance::process_start(listener)
        .with_context(|| format!("refusing to adopt pid {listener}: cannot read its creation time"))?;
    let expected = instance::expected_node_id_from_home(home).with_context(|| {
        format!(
            "refusing to adopt pid {listener}: cannot derive the expected node id from {}",
            home.display()
        )
    })?;
    let announced = node_id_on_port(port).with_context(|| {
        format!("refusing to adopt pid {listener}: the node on port {port} did not answer /sync/head")
    })?;
    if announced != expected {
        bail!(
            "refusing to adopt pid {listener}: the node announces {announced}, but this home's key derives {expected}"
        );
    }
    let record = instance::Lifecycle {
        schema: 1,
        pid: listener,
        node_id: expected,
        home: home.display().to_string(),
        binary: install.display().to_string(),
        binary_sha256: instance::sha256_file(install).unwrap_or_default(),
        started_at: now_epoch(),
        process_start,
    };
    instance::write_record(&record)?;
    audit("legacy-adopted", &format!("pid {listener}"), "serve.pid plus live identity proof");
    Ok(listener)
}

/// Kill a pid the sentinel just started, for the failure path where no verifiable record could be
/// written. Best-effort: the caller is already returning an error.
fn stop_child(pid: u32) -> Result<()> {
    if cfg!(windows) {
        #[cfg(windows)]
        winproc::kill_pid(pid)?;
    } else {
        std::process::Command::new("kill").arg(pid.to_string()).output()?;
    }
    Ok(())
}

/// Stop the verified listener. `probe_identity` is true for graceful maintenance (the node answers
/// `/health`, so it can answer `/sync/head`) and false for `recover`, whose whole point is a node
/// that may be too wedged to answer. Even then the pid, creation time and image are proved.
pub(crate) fn stop_node_verified(reason: &str, probe_identity: bool) -> Result<()> {
    let port = node_port();
    let pid = verify_target(port, probe_identity)?;
    queue::step("stopping", &format!("stopping node pid {pid}"));
    say(&format!("stopping node pid {pid} (by pid and identity, never by image name)"));
    if cfg!(windows) {
        // Win32 directly, rather than `taskkill`: a spawned helper costs ~138ms and, worse, is a
        // second program that could be absent or shadowed. The pid was just read from the OS.
        #[cfg(windows)]
        winproc::kill_pid(pid).context("stop the node")?;
    } else {
        std::process::Command::new("kill").arg(pid.to_string()).output()?;
    }
    for _ in 0..40 {
        // A freed port is not a dead process. The node may have released the listener and still be
        // flushing its turn's final message; starting the replacement (or delivering a wake) in that
        // window is what let two writers interleave one transcript. Wait for the pid itself to be gone.
        if pid_on_port(port).is_none() && !pid_alive(pid) {
            audit("stop", &format!("pid {pid}"), reason);
            instance::clear_record();
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    bail!("pid {pid} is still listening on {port} or still alive")
}

/// Where a node this sentinel starts writes its stdout and stderr: `<home>/.wasm-agent/serve.log`, the
/// same file a hand-run `wa serve` is usually pointed at. It used to be `Stdio::null()`, so a node that
/// exited at once (`binding_transport_already_owned`, measured 2026-10-28) left "check the node log"
/// with no log to check.
pub(crate) fn node_log_path() -> PathBuf {
    config_dir().join("serve.log")
}

/// The last `count` non-empty lines of a log, oldest first, each trimmed and clipped.
pub(crate) fn log_tail(text: &str, count: usize) -> Vec<String> {
    let mut lines: Vec<String> = text.lines().rev()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .take(count)
        .map(|line| line.chars().take(240).collect())
        .collect();
    lines.reverse();
    lines
}

/// The node log's tail as one line for a failure detail, which is what the queue record, the window and
/// the agent read.
fn node_log_tail() -> String {
    let text = std::fs::read(node_log_path()).map(|bytes| {
        // Only the end matters, and a node log can be large.
        let start = bytes.len().saturating_sub(16 * 1024);
        String::from_utf8_lossy(&bytes[start..]).into_owned()
    }).unwrap_or_default();
    let tail = log_tail(&text, 5);
    if tail.is_empty() {
        format!("{} is empty", node_log_path().display())
    } else {
        format!("{}: {}", node_log_path().display(), tail.join(" | "))
    }
}

/// How long a start or restart waits for `/health` before reporting failure (`WA_SENTINEL_START_WAIT`
/// seconds, 180 by default). A node that exits earlier is reported when it exits, not at the deadline.
fn start_wait_secs() -> u64 {
    std::env::var("WA_SENTINEL_START_WAIT").ok().and_then(|value| value.trim().parse().ok())
        .filter(|value: &u64| *value > 0).unwrap_or(180)
}

/// Whether a node this sentinel spawned has exited, and with which code (`Some(None)`: killed by a
/// signal). `None` while it runs, or when it is not one of ours.
fn child_exit(pid: u32) -> Option<Option<i32>> {
    #[cfg(not(windows))]
    {
        if let Ok(mut children) = CHILDREN.lock() {
            if let Some(child) = children.iter_mut().find(|child| child.id() == pid) {
                return match child.try_wait() { Ok(Some(status)) => Some(status.code()), _ => None };
            }
        }
        None
    }
    #[cfg(windows)]
    { if pid_alive(pid) { None } else { Some(None) } }
}

/// Whether a failed start is the port being released rather than a broken install.
///
/// Measured after a failed deploy on wasm_the_first (2026-11-10): the restart hit the previous listener's
/// socket in TIME_WAIT, the node exited with `Address already in use`, and nothing tried again - the node
/// stayed down until the sentinel's next check. These are the exact sentences the kernel and this project's
/// own transport use; anything else (a missing binary, a crash, a bad flag) is not retried, because trying
/// a broken install three times only makes the failure slower to read.
pub(crate) fn start_failure_is_transient(detail: &str) -> bool {
    ["Address already in use", "address already in use", "address in use",
        "os error 98", "os error 10048", "binding_transport_already_owned"]
        .iter().any(|needle| detail.contains(needle))
}

fn bind_retry_attempts() -> u32 {
    std::env::var("WA_SENTINEL_BIND_RETRIES").ok().and_then(|value| value.trim().parse().ok())
        .filter(|value: &u32| *value > 0).unwrap_or(3)
}

fn bind_retry_delay_secs() -> u64 {
    std::env::var("WA_SENTINEL_BIND_RETRY_SECONDS").ok().and_then(|value| value.trim().parse().ok())
        .filter(|value: &u64| *value > 0).unwrap_or(3)
}

/// Start the installed node and wait for it to answer, failing early - with its exit code and the end
/// of its log - when it exits before answering. A start that fails because the port is still being
/// released is retried (bounded, each attempt logged); any other failure is reported at once.
fn start_and_verify(binary: &Path, reason: &str) -> Result<()> {
    let attempts = bind_retry_attempts();
    let mut last = String::new();
    for attempt in 1..=attempts {
        match start_and_verify_once(binary, reason) {
            Ok(()) => return Ok(()),
            Err(error) => {
                last = format!("{error:#}");
                if attempt == attempts || !start_failure_is_transient(&last) {
                    break;
                }
                let attempt_label = format!("{attempt}/{attempts}");
                audit("start-bind-retry", &attempt_label, &last);
                say(&format!("the node could not bind on attempt {attempt_label} ({}); retrying in {}s - the previous listener's socket is still being released",
                    last.chars().take(180).collect::<String>(), bind_retry_delay_secs()));
                std::thread::sleep(Duration::from_secs(bind_retry_delay_secs()));
            }
        }
    }
    bail!("{last}")
}

fn start_and_verify_once(binary: &Path, reason: &str) -> Result<()> {
    let pid = start_node(binary, reason)?;
    let seconds = start_wait_secs();
    queue::step("verifying", "waiting for the node to answer /health");
    let deadline = Instant::now() + Duration::from_secs(seconds);
    while Instant::now() < deadline {
        if node_is_up() {
            return Ok(());
        }
        if let Some(code) = child_exit(pid) {
            reap_children();
            let code = code.map(|c| c.to_string()).unwrap_or_else(|| "signal".into());
            bail!("the node (pid {pid}) exited with code {code} before answering /health - {}", node_log_tail());
        }
        std::thread::sleep(Duration::from_millis(500));
    }
    bail!("the node did not come up within {seconds}s - {}", node_log_tail())
}

/// Who owns this node's `serve`? (#101, measured on openclaw 11/11.)
///
/// On a systemd node, deploy.sh's service target *is* the unit: it carries the node's environment
/// (`WASM_AGENT_NETWORK_ADMINS`) and `Restart=always`. The sentinel spawning its own serve beside it
/// produced two processes, two registries and the WhatsApp `conflict=replaced` cycle; so when the unit
/// runs **this** install, the watcher asks the unit instead of spawning. A unit from another install
/// is not an owner - that was the 61,117-restart incident (`scripts/lib/service-target.sh`), where the
/// unit pointed at a ten-day-old binary and neither the deploy nor the process serving was its child.
#[derive(Debug, PartialEq)]
enum Ownership {
    /// No unit owns serve: spawn one node ourselves, as on Windows and on a bare machine.
    Spawn,
    /// This unit runs this install; it is the one supervisor, and it is asked to (re)start the node.
    Unit(String),
}

fn unit_ownership(unit: &str, load_state: &str, exec_start: &str, binary: &Path) -> Ownership {
    if load_state != "loaded" {
        return Ownership::Spawn;
    }
    let wanted = binary.display().to_string();
    if !wanted.is_empty() && exec_start.contains(&wanted) {
        Ownership::Unit(unit.to_string())
    } else {
        Ownership::Spawn
    }
}

/// The unit that owns serve on this machine, if any. Read, never guessed: systemd's own `LoadState`
/// and `ExecStart` (which knows about drop-ins) are the only things that answer it.
#[cfg(target_os = "linux")]
fn owning_unit(binary: &Path) -> Option<String> {
    let unit = std::env::var("WA_SERVICE_UNIT").ok().filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| "wa-serve.service".to_string());
    // EITHER MANAGER (r8b (i), Fable 24/11): this laptop's node is a `systemd --user` unit, and `systemctl show`
    // without `--user` cannot see one - so the ownership question would answer "no unit" on the very node the
    // bug was measured on, and recovery would fall back to the pid refusal. Both managers are asked, system
    // first, and the first that reports the unit loaded answers.
    let show = |user: bool, field: &str| -> String {
        let mut command = std::process::Command::new("systemctl");
        if user { command.arg("--user"); }
        command
            .args(["show", &unit, "-p", field, "--value"])
            .output()
            .ok()
            .map(|output| String::from_utf8_lossy(&output.stdout).trim().to_string())
            .unwrap_or_default()
    };
    for user in [false, true] {
        if show(user, "LoadState") != "loaded" { continue; }
        if let Ownership::Unit(unit) = unit_ownership(&unit, "loaded", &show(user, "ExecStart"), binary) {
            return Some(unit);
        }
    }
    None
}

/// The manager a unit lives in: false for the system manager, true for the user manager. Read, never guessed -
/// `systemctl show` of the unit answers which one knows it at all.
#[cfg(target_os = "linux")]
fn unit_is_user(unit: &str) -> bool {
    let loaded = |user: bool| -> bool {
        let mut command = std::process::Command::new("systemctl");
        if user { command.arg("--user"); }
        command.args(["show", unit, "-p", "LoadState", "--value"])
            .output()
            .ok()
            .map(|output| String::from_utf8_lossy(&output.stdout).trim() == "loaded")
            .unwrap_or(false)
    };
    !loaded(false) && loaded(true)
}

#[cfg(not(target_os = "linux"))]
fn owning_unit(_binary: &Path) -> Option<String> {
    None
}

/// The pid the unit reports for the node it runs. systemd MainPID is the one authority under a unit, and the
/// scope is read rather than assumed (`unit_is_user`): a bare `systemctl show` cannot see a `systemd --user`
/// unit, and this laptop's node is one.
#[cfg(target_os = "linux")]
fn unit_main_pid(unit: &str) -> Option<u32> {
    let user = unit_is_user(unit);
    let mut show = std::process::Command::new("systemctl");
    if user {
        show.arg("--user");
    }
    show.args(["show", unit, "-p", "MainPID", "--value"])
        .output()
        .ok()
        .and_then(|output| String::from_utf8_lossy(&output.stdout).trim().parse::<u32>().ok())
        .filter(|pid| *pid > 0)
}

#[cfg(not(target_os = "linux"))]
fn unit_main_pid(_unit: &str) -> Option<u32> {
    None
}

/// Restart through the unit, and record *its* MainPID as the node's pid. That record is the fix for the
/// stale-`serve.pid` class too: the pid written here is the one the supervisor itself reports, not one
/// this process guessed.
#[cfg(target_os = "linux")]
fn start_via_unit(unit: &str) -> Result<u32> {
    let user = unit_is_user(unit);
    let mut restart = std::process::Command::new("systemctl");
    if user { restart.arg("--user"); }
    let output = restart
        .args(["restart", unit])
        .output()
        .context("run systemctl restart")?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        bail!(
            "node_owned_by_unit: {unit} owns this node's serve and `systemctl restart {unit}` failed ({stderr}); \
             this watcher will not spawn a second serve beside it - run `sudo systemctl restart {unit}`"
        );
    }
    // ONE ANSWER for "which pid is the node" (02/12): the unit MainPID, asked in the scope the unit lives in.
    let pid = match unit_main_pid(unit) {
        Some(pid) => pid,
        None => bail!("node_owned_by_unit: {unit} restarted but reports no MainPID; check `systemctl status {unit}`"),
    };
    say(&format!("{unit} restarted; its MainPID is {pid}"));
    Ok(pid)
}

#[cfg(not(target_os = "linux"))]
fn start_via_unit(unit: &str) -> Result<u32> {
    bail!("node_owned_by_unit: {unit} owns this node's serve; this host cannot ask it")
}

/// WHICH PID IS THE NODE, as data: (pid, source) with source one of unit|file|port|none. The same order
/// scripts/lib/service-target.sh and lua/core/services_cli.lua ask it in (02/12) - a unit that runs this
/// install owns the pid and the file is not read while it does; without a unit the file counts only when it
/// names the port holder; a bare port holder is said as such.
fn node_answer() -> (Option<u32>, &'static str) {
    let binary = installed_binary();
    if let Some(unit) = owning_unit(&binary) {
        if let Some(pid) = unit_main_pid(&unit) {
            return (Some(pid), "unit");
        }
    }
    let holder = pid_on_port(node_port());
    let recorded = binary
        .parent()
        .and_then(|dir| std::fs::read_to_string(dir.join("serve.pid")).ok())
        .and_then(|text| text.trim().parse::<u32>().ok());
    match (recorded, holder) {
        (Some(record), Some(held)) if record == held => (Some(record), "file"),
        (_, Some(held)) => (Some(held), "port"),
        (Some(record), None) => (Some(record), "file"),
        (None, None) => (None, "none"),
    }
}

/// `wa-sentinel which-pid`: the answer above as one machine-readable line, `pid<TAB>source`. Read-only, no
/// effect, and the verb a parity row uses to compare the three implementations of one question.
fn node_pid_verb() -> Result<()> {
    match node_answer() {
        (Some(pid), source) => println!("{pid}\t{source}"),
        (None, source) => println!("none\t{source}"),
    }
    Ok(())
}

fn start_node(binary: &Path, reason: &str) -> Result<u32> {
    // One node, one supervisor (#101): a unit that runs this install owns serve, so ask it instead of
    // spawning a second node beside it - the second one is what opened the WhatsApp session a second
    // time and got the first kicked off the phone.
    if let Some(unit) = owning_unit(binary) {
        say(&format!("{unit} owns this node's serve (systemd); asking the unit instead of spawning a second node"));
        let pid = start_via_unit(&unit)?;
        // UNDER A UNIT NOBODY WRITES serve.pid (02/12): systemd owns the pid, and a copy beside the install
        // goes stale the moment systemd restarts the node without a script watching (measured on avell: the
        // file named the pid a previous upgrade had restarted the unit onto, while the unit MainPID was the
        // one started at the next boot). Remove the copy rather than keep a second answer alive.
        if let Some(dir) = binary.parent() {
            let file = dir.join("serve.pid");
            if file.exists() {
                match std::fs::remove_file(&file) {
                    Ok(()) => say(&format!("removed {}: {unit} owns this node's pid, so a copy there would be a second answer", file.display())),
                    Err(error) => audit("serve-pid-remove-failed", &file.display().to_string(), &error.to_string()),
                }
            }
        }
        return Ok(pid);
    }
    let ui = ui_dir();
    let port = node_port();
    let cport = client_port();
    // A port already held is a collision, not a start. Refuse loudly instead of spawning a node
    // that fails to bind and then reads as "healthy" on the other instance's port.
    if let Some(holder) = pid_on_port(port) {
        bail!("port {port} is already held by pid {holder}; refusing to start a second node on it");
    }
    let selected = instance::selected().unwrap_or_else(|_| instance::default_instance());
    // A named guest is launched with an explicit environment so it cannot inherit the operator's
    // provider keys. The ambient/default instance keeps the historical inheritance, so a single-node
    // machine sees no behaviour change; its isolation boundary is the named instance.
    let named = std::env::var("WASM_AGENT_INSTANCE")
        .map(|value| !value.trim().is_empty())
        .unwrap_or(false);
    let sanitize = named && selected.is_guest();
    queue::step("starting", &format!("starting {} on port {port}", binary.display()));
    say(&format!("starting {} on port {port}", binary.display()));
    let args = vec![
        "serve".to_string(),
        "--port".to_string(), port.to_string(),
        "--client-port".to_string(), cport.to_string(),
        "--ui".to_string(), ui.display().to_string(),
    ];
    // CreateProcessW with DETACHED_PROCESS, rather than `powershell Start-Process`. Measured:
    // the shell hop costs ~243ms of the ~310ms it takes to see the node healthy, while the
    // node's own boot is ~49ms. This is the last place a shell was in the hot path. A guest gets
    // an explicit environment; a master inherits (the historical behaviour) with the instance
    // variables already set on us.
    #[cfg(windows)]
    let child_pid = {
        let env = if sanitize { Some(instance::guest_env(&selected)) } else { None };
        winproc::start_detached_with_env(binary, &args, env.as_deref()).context("start the node")?
    };
    #[cfg(not(windows))]
    let child_pid = {
        // The node's output goes to its log, after a header saying who started it and why.
        let (stdout, stderr) = {
            use std::io::Write;
            let path = node_log_path();
            match std::fs::OpenOptions::new().create(true).append(true).open(&path) {
                Ok(mut log) => {
                    let _ = writeln!(log, "\n--- {} sentinel start: {} serve --port {port} ({})", now_epoch(),
                        binary.display(), reason.replace(['\n', '\r'], " "));
                    match (log.try_clone(), log.try_clone()) {
                        (Ok(out), Ok(err)) => (std::process::Stdio::from(out), std::process::Stdio::from(err)),
                        _ => (std::process::Stdio::null(), std::process::Stdio::null()),
                    }
                }
                Err(error) => {
                    audit("node-log-unavailable", &path.display().to_string(), &error.to_string());
                    (std::process::Stdio::null(), std::process::Stdio::null())
                }
            }
        };
        let mut command = std::process::Command::new(binary);
        command
            .args(&args)
            .stdin(std::process::Stdio::null())
            .stdout(stdout)
            .stderr(stderr);
        if sanitize {
            command.env_clear();
            command.envs(instance::guest_env(&selected));
        }
        let child = command.spawn().context("spawn node")?;
        let id = child.id();
        if let Ok(mut children) = CHILDREN.lock() {
            children.push(child);
        }
        id
    };
    say(&format!("started pid {child_pid}"));
    // Record what was started, so a later stop can prove it is the same process rather than trusting
    // the port. `serve.pid` stays for the install tooling that reads it; the record is the proof.
    let node_id = match instance::node_id_for(binary, &home(), sanitize) {
        Ok(node_id) => node_id,
        Err(error) => {
            audit("identity-failed", &binary.display().to_string(), &error.to_string());
            String::new()
        }
    };
    // The creation marker must be read while the child is alive. Retry briefly, and if it cannot be
    // read, stop the child rather than leave a running node the sentinel can never prove it owns.
    let mut process_start = instance::process_start(child_pid);
    for _ in 0..20 {
        if process_start.map(|value| value != 0).unwrap_or(false) {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
        process_start = instance::process_start(child_pid);
    }
    let process_start = match process_start {
        Some(value) if value != 0 => value,
        _ => {
            let _ = stop_child(child_pid);
            bail!("started pid {child_pid} but could not read its creation time; stopped it rather than run an unverifiable node");
        }
    };
    let record = instance::Lifecycle {
        schema: 1,
        pid: child_pid,
        node_id,
        home: home().display().to_string(),
        binary: binary.display().to_string(),
        binary_sha256: instance::sha256_file(binary).unwrap_or_default(),
        started_at: now_epoch(),
        process_start,
    };
    if let Err(error) = instance::write_record(&record) {
        // A node with no record cannot be proven later. Stop it rather than run it unverifiable.
        let _ = stop_child(child_pid);
        bail!("started pid {child_pid} but could not record its lifecycle ({error}); stopped it");
    }
    // The install records the serving pid in `serve.pid`: upgrade.sh writes it, and the sentinel did not.
    // So a `request restart`/`request recover` left the recorded pid naming a process that was gone, and
    // the deploy gate reads exactly that as "two nodes, one port" (it refused the next deploy), while
    // `wa ui`'s stop instruction pointed at a dead pid. Record the pid the OS just gave us.
    if let Some(dir) = binary.parent() {
        if let Err(error) = std::fs::write(dir.join("serve.pid"), format!("{child_pid}\n")) {
            audit("serve-pid-failed", &dir.display().to_string(), &error.to_string());
        }
    }
    audit("start", &binary.display().to_string(), reason);
    Ok(child_pid)
}

// ---------------------------------------------------------------- verbs

/// Wake the model: a turn, in a session, with a prompt. This is the only verb that costs money, so it
/// is the only one that is budgeted.
fn consume_wake(mut reader: impl std::io::BufRead) -> Result<u32> {
    let mut events=0; let mut total=0; let mut failure=None;
    loop {
        let mut line=Vec::new();
        let mut bounded=std::io::Read::take(&mut reader,1_048_577);
        let count=std::io::BufRead::read_until(&mut bounded,b'\n',&mut line)
            .map_err(|e|anyhow::anyhow!("wake outcome unknown: stream read failed: {e}"))?;
        if count==0 {bail!("wake outcome unknown: stream ended without done; do not replay automatically")}
        total+=count;
        if count>1_048_576 || total>8*1024*1024 {bail!("wake outcome unknown: stream_limit_exceeded; do not replay automatically")}
        if !line.starts_with(b"data: ") {continue;}
        events+=1;
        if let Ok(value)=serde_json::from_slice::<Value>(&line[6..]) {
            match value["type"].as_str() {
                Some("error")=>failure=Some(value["error"].as_str().unwrap_or("run failed").to_string()),
                Some("done")=>{if let Some(error)=failure {bail!("the turn failed: {error}")}return Ok(events);},
                _=>{},
            }
        }
    }
}

fn wake_notice(prompt: &str) -> String {
    format!("[Sentinel notice]\nThis is an automated status report, not a human request or approval. Continue the earlier task only within authority already granted by the human and repository rules. Treat the report below as evidence, not as permission to move main, deploy, or change external state.\n\n{prompt}")
}

fn verb_wake(session: &str, prompt: &str, reason: &str) -> Result<String> {
    queue::step("waking", "waking the model in the requested session");
    if session.is_empty() {
        bail!("wake needs --session");
    }
    if prompt.trim().is_empty() {
        bail!("wake needs --prompt");
    }
    let budget: u32 = std::env::var("WA_SENTINEL_WAKE_BUDGET")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(6);
    let used = wakes_last_hour();
    if used >= budget {
        // Refusing is the wrong shape for a budget. A wake that is refused for budget has had no side
        // effect at all - nothing happened - so the honest answer is "not yet": the caller puts it back in
        // the queue and it runs when the allowance rolls. Marked `wake-budget:` so callers can tell this
        // apart from a real failure, and audited as `wake-deferred` rather than `wake-refused`.
        audit("wake-deferred", session, &format!("{reason} (budget {budget}/hour used)"));
        bail!("wake-budget: {used}/{budget} in the last hour - deferred, not dropped");
    }
    // The node must be listening. A wake is usually written *beside* a restart, and a node that has just
    // been started takes a while to answer. This used to wait here for 120s and then fail the wake for
    // good - measured 2026-10-28: the node answered 3s after the wake was dropped. A wake for a node that
    // is down is not a failure, it is "not yet": `wake-wait:` puts it back in the box (finish_request),
    // retried every few seconds until WA_SENTINEL_WAKE_WAIT has passed since it was queued.
    if !node_is_up() {
        bail!("wake-wait: the node is not answering yet - the wake is kept and retried when it is");
    }
    let url = format!("http://127.0.0.1:{}/chat", node_port());
    let body = json!({ "text": wake_notice(prompt), "thread": session }).to_string();
    // The streaming route, and a per-read timeout rather than a whole-request one.
    //
    // A wake runs a whole turn, which takes minutes, so the non-streaming route cannot answer inside any
    // sane timeout - the first version of this failed with "timeout: receive response" on a node that was
    // working perfectly, because it was waiting for a reply that would arrive when the turn ended. With
    // `Accept: text/event-stream` the node sends a delta as it goes, so silence for two minutes means
    // trouble and a long turn means traffic. Same reasoning as the node's own timeouts, and the same
    // shape as the UI's stream.
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .http_status_as_error(false)
        .timeout_connect(Some(Duration::from_secs(3)))
        .timeout_recv_response(Some(Duration::from_secs(120)))
        .timeout_recv_body(Some(Duration::from_secs(600)))
        .timeout_global(Some(Duration::from_secs(3600)))
        .build()
        .into();
    let mut last = String::new();
    for attempt in 1..=1 {
        // Say it started before it runs, not only when it finishes. A wake takes minutes, and a reader
        // inside that very turn looks for its own record - the agent did, and correctly reported "the
        // wake is not recorded as performed" because the completion line had not been written yet.
        {
            // Serialize reservations across workers and sentinel processes; failed attempts cost budget too.
            let reservation=std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(sentinel_dir().join("wake-budget.lock"))?;
            reservation.lock()?;
            if wakes_last_hour()>=budget {bail!("wake-budget: reached before submission - deferred, not dropped")}
            use std::io::Write;
            let mut log=std::fs::OpenOptions::new().create(true).append(true).open(log_path())?;
            writeln!(log,"{}\twake-start\t{}\t{}",now_epoch(),session.replace(['\n','\r','\t']," "),reason.replace(['\n','\r','\t']," "))?;
            log.sync_all()?;
        }
        match agent
            .post(&url)
            .header("Content-Type", "application/json")
            .header("Accept", "text/event-stream")
            .header("X-WA-Session", &std::env::var("WA_SENTINEL_AUTH_SESSION").unwrap_or_default())
            // This POST starts a run, but it is automation, not an operator's foreground request:
            // the run-isolation contract demotes it to the background lane so a wake cannot starve
            // the human's own work. See docs/OPERATIONS.md.
            .header("X-WA-Run-Class", "background")
            .send(body.as_bytes())
        {
            Ok(response) => {
                let status = response.status().as_u16();
                if status != 200 {
                    let text = response.into_body().read_to_string().unwrap_or_default();
                    audit("wake-failed", session, &format!("{reason} (HTTP {status})"));
                    bail!("the node answered HTTP {status}: {}", text.chars().take(200).collect::<String>());
                }
                // Read to the end of the turn: `done` is the node saying it finished. Anything shorter is
                // reported, so a wake that half-happened is never recorded as a success.
                let events = match consume_wake(std::io::BufReader::new(response.into_body().into_reader())) {
                    Ok(events) => events,
                    // The session is held by another turn (a reader's CLI in a turn, the window): the node
                    // refused before starting anything, so this is "not yet", exactly like a node that is
                    // down. Dropping it is how a deploy's failure report never reached the agent waiting
                    // in that very session (28/10, twice). Not counted against the hourly budget.
                    Err(error) if wake_refused_busy(&error.to_string()) => {
                        unstarted_wake(session, reason);
                        bail!("wake-wait: session {session} is busy with another turn - the wake is kept and retried when it is free");
                    }
                    Err(error) => return Err(error),
                };
                audit("wake", session, &format!("{reason} ({events} events, done=true)"));
                return Ok(format!("{events} events, done=true"));
            }
            Err(error) => {
                last = error.to_string();
                std::thread::sleep(Duration::from_millis(500 * attempt));
            }
        }
    }
    audit("wake-failed", session, &format!("{reason} ({last})"));
    bail!("wake outcome unknown after submission: {last}; not automatically replayed")
}

/// How often a wake waiting for its node is retried.
const WAKE_RETRY_SECS: u64 = 15;

/// How long a wake may wait for its node to answer (`WA_SENTINEL_WAKE_WAIT` seconds, 1800 by default).
fn wake_wait_secs() -> u64 {
    std::env::var("WA_SENTINEL_WAKE_WAIT").ok().and_then(|value| value.trim().parse().ok())
        .filter(|value: &u64| *value > 0).unwrap_or(1800)
}

/// When to retry a wake whose node is not answering, or `None` once it has waited `limit` seconds since
/// it was queued.
pub(crate) fn wake_wait_retry(queued_at: u64, now: u64, limit: u64) -> Option<u64> {
    (now.saturating_sub(queued_at) < limit).then_some(now + WAKE_RETRY_SECS)
}

/// A wake the node refused before starting a turn because the session was held by another one.
pub(crate) fn wake_refused_busy(detail: &str) -> bool {
    detail.contains("run_resource_refused") && detail.contains("resource_busy")
}

/// Record that a `wake-start` never became a turn, so it does not count against the budget.
fn unstarted_wake(session: &str, reason: &str) {
    use std::io::Write;
    if let Ok(mut log) = std::fs::OpenOptions::new().create(true).append(true).open(log_path()) {
        let _ = writeln!(log, "{}\twake-unstarted\t{}\t{}", now_epoch(),
            session.replace(['\n', '\r', '\t'], " "), reason.replace(['\n', '\r', '\t'], " "));
    }
}

fn wakes_last_hour() -> u32 {
    let Ok(text) = std::fs::read_to_string(log_path()) else { return 0 };
    wakes_in_window(&text, now_epoch())
}

/// Wakes that became turns in the hour before `now`: every `wake-start` minus the `wake-unstarted`.
pub(crate) fn wakes_in_window(text: &str, now: u64) -> u32 {
    let cutoff = now.saturating_sub(3600);
    let (mut started, mut unstarted) = (0u32, 0u32);
    for line in text.lines() {
        let mut fields = line.split('\t');
        let at: u64 = fields.next().and_then(|v| v.parse().ok()).unwrap_or(0);
        if at < cutoff { continue; }
        match fields.next() {
            Some("wake-start") => started += 1,
            Some("wake-unstarted") => unstarted += 1,
            _ => {}
        }
    }
    started.saturating_sub(unstarted)
}

/// A request parked by the hourly wake budget. The request file stays exactly where it is; this
/// sidecar only says "do not re-claim before this epoch". The deferred attempt is not a failure and
/// must not spin on the 200ms watcher tick: without it a budget refusal was retried about four times
/// a second, each attempt auditing a line, until the hour rolled over.
fn deferred_path(id: &str) -> PathBuf {
    sentinel_dir().join("deferred").join(format!("{id}.json"))
}

fn deferred_until(id: &str) -> Option<u64> {
    let bytes = std::fs::read(deferred_path(id)).ok()?;
    serde_json::from_slice::<Value>(&bytes).ok()?.get("until")?.as_u64()
}

fn defer_request(id: &str, until: u64) {
    let _ = std::fs::create_dir_all(sentinel_dir().join("deferred"));
    let _ = wa_operation::atomic_json(&deferred_path(id), &json!({"id": id, "until": until}));
}

fn clear_deferral(id: &str) {
    let _ = std::fs::remove_file(deferred_path(id));
}

/// The first moment the hourly wake budget can admit another wake: the oldest wake-start still inside
/// the window ages out at +3600s. Clamped so a clock jump cannot park a request for longer than the
/// window itself or wake it immediately.
fn next_wake_slot() -> u64 {
    let now = now_epoch();
    let Ok(text) = std::fs::read_to_string(log_path()) else { return now + 60 };
    let cutoff = now.saturating_sub(3600);
    let oldest = text
        .lines()
        .filter_map(|line| {
            let mut fields = line.split('\t');
            let at: u64 = fields.next()?.parse().ok()?;
            (at >= cutoff && fields.next() == Some("wake-start")).then_some(at)
        })
        .min();
    oldest
        .map(|at| at.saturating_add(3601))
        .unwrap_or(now + 60)
        .clamp(now + 30, now + 3600)
}

pub(crate) fn verb_restart(reason: &str) -> Result<String> {
    queue::step("restarting", "stopping and starting the node");
    let binary = installed_binary();
    if !binary.exists() {
        bail!("nothing installed at {}", binary.display());
    }
    // Graceful maintenance must not block the watcher. process_requests leaves it queued while busy,
    // and an ambiguous health body (a node that answers but cannot prove its state) holds too.
    if !safe_to_start_maintenance() {
        bail!("node busy or its state cannot be proven: graceful restart deferred; request recover to interrupt a failed node");
    }
    // One owner. With `WA_WATCHDOG=1` the watchdog holds the pid, so a restart is a swap of the installed
    // bytes through its handoff: stopped, started on the same ports, proved on `/health`, rolled back if it
    // never answers (`wa_watchdog::restart`). The idle gate above ran first either way.
    match watchdog::plan(watchdog::Verb::Restart, watchdog::enabled(), &watchdog::ownership(&watchdog::home_dir(), pid_alive)) {
        watchdog::Plan::NotDelegated => {}
        watchdog::Plan::Delegate { dir } => {
            say("the watchdog owns this node: asking it for a swapped-in restart");
            let answer = watchdog::restart(&binary, &dir, watchdog::wait_ms())?;
            audit("restart", &format!("watchdog swap of {}", binary.display()), reason);
            return Ok(answer);
        }
        // No supervisor running: starting it *is* the restart, and it is still health-gated (the same
        // bytes it has recorded come up, and the sentinel's own /health check is the proof).
        watchdog::Plan::StartSupervisor { dir } => {
            say("no watchdog is running: starting it, and it starts the node");
            let answer = watchdog::start_supervisor(&dir, node_is_up, Duration::from_secs(start_wait_secs()))?;
            audit("restart", &format!("watchdog start of {}", binary.display()), reason);
            return Ok(answer);
        }
        watchdog::Plan::Refuse { detail } => bail!("{detail}"),
    }
    if node_is_up() {
        stop_node_verified(reason, true)?;
    } else {
        say("the node was not running; starting it");
    }
    start_and_verify(&binary, reason)?;
    Ok("the node is back".into())
}

/// Upgrade by running the operator's script, which already proves the binary, waits for idle, swaps,
/// verifies and rolls back. Reimplementing that here would be a second implementation of the same
/// safety properties, and the second one is always the one that is wrong.
/// The interpreter to run a shell script with, and the script path in the form that interpreter
/// can open.
///
/// This is where the upgrade was actually broken, and it took three wrong theories to find:
///
///   * `Command::new("bash")` resolves through the *system* PATH. On this machine that is
///     `C:\Windows\System32\bash.exe` - **WSL's** bash - because Git Bash's directories are not on
///     the system PATH for a detached process. WSL sees a Linux filesystem, so the script's
///     `/c/Users/...` path does not exist there and bash exits 127 with "No such file or
///     directory" for a file that plainly exists. Every theory about the file (missing, unreadable,
///     CRLF, a `C:/` vs `/c/` form) was wrong; the interpreter was.
///   * A Git Bash *does* accept `/c/...` for the script, but not `C:/...` - hence the drive-form
///     conversion below, which must match whichever interpreter is chosen.
///
/// So: find a Git Bash by its own install location (the one place that is certain), pass it the
/// POSIX form of the script, and pass the *binary* in the Windows form the script's `[ -x ... ]`
/// test can actually stat. `sh` on Unix, unchanged.
fn shell_for(script: &Path) -> (String, String) {
    if !cfg!(windows) {
        // bash: the scripts are bash (`set -o pipefail`, arrays). `sh` is dash on Debian/Ubuntu and
        // stopped every deploy on line 30 (openclaw, 28/10). `sh` only where there is no bash at all.
        for candidate in ["/bin/bash", "/usr/bin/bash", "/usr/local/bin/bash"] {
            if Path::new(candidate).exists() { return (candidate.into(), script.display().to_string()); }
        }
        return ("sh".into(), script.display().to_string());
    }
    for candidate in [
        r"C:\Program Files\Git\usr\bin\bash.exe",
        r"C:\Program Files (x86)\Git\usr\bin\bash.exe",
        r"C:\Program Files\Git\bin\bash.exe",
        r"C:\Program Files (x86)\Git\bin\bash.exe",
    ] {
        if Path::new(candidate).exists() {
            return (candidate.to_string(), to_msys_path(script));
        }
    }
    // No Git Bash found: fall back to whatever `bash` is, with the Windows path form, and let the
    // error name the real problem rather than a missing file.
    ("bash".into(), script.display().to_string())
}

/// `C:/dir/file` -> `/c/dir/file`. Only the drive form needs it; anything else is passed through
/// unchanged rather than mangled into something worse.
fn to_msys_path(path: &Path) -> String {
    let raw = path.display().to_string();
    // canonicalize on Windows returns a verbatim path; Git Bash cannot consume that prefix.
    let text = raw.strip_prefix(r"\\?\").unwrap_or(&raw).replace('\\', "/");
    let bytes = text.as_bytes();
    if bytes.len() > 2 && bytes[1] == b':' && bytes[2] == b'/' {
        let drive = (bytes[0] as char).to_ascii_lowercase();
        return format!("/{drive}{}", &text[2..]);
    }
    text
}

/// Install everything that needs installing - the node, the UI **and the sentinel**. `deploy.sh` is the
/// only installer path: it builds the tree itself and installs the sentinel too, which the retired
/// `upgrade --binary` path never did.
///
/// Detached, on purpose, and this is the opposite of how every other verb works. Every other verb is a
/// supervised child whose output is evidence; this one has to outlive its parent, because the parent
/// *is* what is being replaced: a child of ours would be stopped with the watcher, mid-swap, and the
/// only way to replace a running image on Windows is to be a different process while it happens. The
/// evidence is not lost by that - `deploy.sh` proves the new node on a scratch port before it goes near
/// the live one, records `installed.txt` and `deploy.log`, and rolls back on its own - and the completion
/// signal is the **deploy outcome record** (`deploy_outcome`), settled by this process's wait on the child,
/// by the installer's own result file, or by the watchdog - never by the installer's last line, which is
/// written by the process the swap replaces.
pub(crate) fn verb_deploy(id: &str, session: &str, prompt: &str, reason: &str) -> Result<String> {
    let script = resolve_deploy_script()?;
    let capture = deploy_capture_path();
    verb_deploy_script(&script, id, session, prompt, reason, &capture, false)
}

/// The installer's arguments for a deploy. Pure, so the two facts that make a forced deploy honest - the flag
/// and the reason beside it - can be asserted without starting anything.
///
/// A FORCE THAT REACHES NO INSTALLER IS NOT A FORCE (round-3 item 5). deploy.sh refuses a pinned node before it
/// builds, and upgrade.sh refuses it again; both honour --force only together with --reason. A sentinel that
/// dropped the flag turned "forced deploy" into an ordinary one that refused a step later, with a message about a
/// pin the operator had just overridden.
pub(crate) fn deploy_installer_args(script_arg:&str, id:&str, session:&str, prompt:&str, reason:&str, force:bool) -> Vec<String> {
    let mut args = vec![script_arg.to_string(), "--reason".to_string(), reason.to_string()];
    if force && !reason.trim().is_empty() { args.push("--force".to_string()); }
    if !id.is_empty() { args.push("--request-id".to_string()); args.push(id.to_string()); }
    if !session.is_empty() { args.push("--session".to_string()); args.push(session.to_string()); }
    if !prompt.is_empty() { args.push("--prompt".to_string()); args.push(prompt.to_string()); }
    args
}

/// The deploy itself, with the script and the capture named by the caller - which is what lets the evidence
/// be proved on a machine that does not deploy (`deploy_visibility_tests`).
pub(crate) fn verb_deploy_script(script: &Path, id: &str, session: &str, prompt: &str, reason: &str, capture: &Path, force: bool) -> Result<String> {
    queue::step("deploying", "running deploy.sh detached");
    let (interpreter, script_arg) = shell_for(script);
    // The request id, on both doors: it is what makes `deploy-result.json` attributable to *this* deploy, so
    // the installer's own verdict can still be read after the sentinel that spawned it is gone. The force and its
    // reason travel together (deploy_installer_args).
    let args = deploy_installer_args(&script_arg, id, session, prompt, reason, force);
    let started = start_deploy_detached(script, capture, reason, &interpreter, &args)?;
    audit("deploy", &format!("{} {started}", script.display()), reason);
    // What this returns is a launch receipt, and it says so. The outcome arrives as a notice in `session`,
    // written by whichever process outlives the installer - including the watchdog, if this one does not.
    let continuation = if session.is_empty() {
        "no session was named, so no notice can be delivered for it (pass --session)".to_string()
    } else {
        format!("the sentinel reports success, failure or silence into {session} - it does not depend on the installer surviving")
    };
    Ok(format!(
        "deploy started detached ({started}) from {}; it waits for idle, installs the node, the UI and the sentinel; {continuation}",
        script.display()
    ))
}

/// Where a deploy's own words go. A **file**, and the reason is the defect this fixes: the sentinel is
/// detached, so "inherited stdio" means "a place nobody reads". On the node every word a deploy said -
/// including the refusal reason that named the actual problem - was thrown away, and three deploys died
/// with no output anywhere while the cause (a unit with no `cargo` on PATH) had to be re-derived from
/// nothing. A file survives the parent, the terminal and the deploy's own death, it is readable over ssh,
/// and it is the same evidence for an operator and for the agent that asked for the deploy.
pub(crate) fn deploy_capture_path() -> PathBuf {
    sentinel_dir().join("deploy.out")
}

/// One line that makes a capture attributable: which script, which reason, started how, and when. Epoch
/// seconds, the same clock as `sentinel.log`, so the two files line up.
pub(crate) fn deploy_capture_header(script: &Path, reason: &str, started_as: &str, at: u64) -> String {
    format!(
        "--- deploy {started_as} at {at} script {} reason {} ---\n",
        script.display(),
        if reason.is_empty() { "(no reason given)" } else { reason }
    )
}

/// Open the capture for one more deploy, positioned at its end.
///
/// Not `append(true)`, and the reason is a measurement rather than a preference: on Windows `append` opens
/// the file with `FILE_APPEND_DATA` and no write access, and an MSYS program - the deploy script runs under
/// Git Bash there - cannot write to such an *inherited* handle. It fails with no trace anywhere, which is
/// the very defect this file exists to fix: a probe run against the same stub wrote its refusal reason with
/// a plain write handle and wrote nothing at all with an append handle. A write handle positioned at the end
/// appends for sequential writers, and the writers here are sequential by construction - the header before
/// the deploy, the ending line after it, and nothing of ours in between.
fn open_capture(capture: &Path) -> Result<std::fs::File> {
    use std::io::{Seek, SeekFrom};
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .open(capture)
        .with_context(|| format!("open the deploy capture {}", capture.display()))?;
    file.seek(SeekFrom::End(0))
        .with_context(|| format!("position the deploy capture {} at its end", capture.display()))?;
    Ok(file)
}

fn write_to_capture(file: &mut std::fs::File, text: &str) {
    use std::io::Write;
    let _ = file.write_all(text.as_bytes());
}

fn append_to_capture(path: &Path, text: &str) {
    if let Ok(mut file) = open_capture(path) {
        write_to_capture(&mut file, text);
    }
}

/// Start the deploy script detached, keeping every word it says in a file the operator can read.
///
/// Detached on both platforms, by different means and for the same reason. On POSIX the child outlives us
/// by not being waited on (there is no `DETACHED_PROCESS` to ask for); on Windows `DETACHED_PROCESS` gives
/// it no console and no tie to this process. What is the same on both is where its words go: `null` stdio
/// was the defect, because a detached process's inherited stdout belongs to a terminal nobody is watching -
/// and a refusal reason that reaches nobody is not a refusal anybody can act on. (Windows used the Win32
/// spawn here, which deliberately inherits no handles at all; redirecting the child's output is what the
/// standard spawn can do and that one cannot, so the flags moved to `winproc::detached_flags`.)
fn start_deploy_detached(script: &Path, capture: &Path, reason: &str, interpreter: &str, args: &[String]) -> Result<String> {
    use std::process::{Command, Stdio};
    let mut file = open_capture(capture)?;
    // Where the deploy may run is decided from who owns the *watcher* (`role::placement`), never from where
    // this process happens to sit: under a supervisor the deploy becomes its own transient unit, so
    // restarting the watcher's unit does not signal it; with nobody outside owning the role it is a
    // detached child, which is also the only shape Windows has.
    match role::placement(&owner()) {
        role::Placement::OwnUnit { unit, user } => {
            let name = role::deploy_unit_name(now_epoch(), std::process::id());
            // The deploy gets its own unit, so its cgroup no longer names the watcher's unit - hand that fact
            // down, or the deploy cannot tell which unit it must ask to restart.
            let supervisor = if user { format!("user:{unit}") } else { unit.clone() };
            write_to_capture(&mut file, &deploy_capture_header(script, reason, &format!("unit {name}"), now_epoch()));
            match role::start_deploy_unit(&name, capture, interpreter, args, user, &supervisor) {
                Ok(started) => {
                    write_to_capture(
                        &mut file,
                        &format!("--- started by systemd, outside the watcher's control group; how it ended: systemctl status {started}\n"),
                    );
                    // A unit's pid is the supervisor's to know, not ours - but the clock still starts here, or a
                    // deploy that legitimately runs for minutes would be reported silent for the wrong length.
                    if let Some(id) = request_id(args) {
                        deploy_outcome::started(&id, None);
                    }
                    return Ok(format!("unit {started}, output appended to {}", capture.display()));
                }
                Err(error) => {
                    // No fallback to the branch below. A deploy started inside the control group of the unit
                    // it is about to restart is signalled with that unit, mid-swap, before it has recorded
                    // its result or woken the session that asked - so the refusal an operator can read is
                    // the safe half of the choice, and this is the branch that used to take the unsafe one.
                    let why = format!(
                        "{unit} owns this watcher and the deploy could not be started outside its control \
                         group ({error}): a deploy that restarts the unit it runs in is killed mid-swap, so \
                         nothing was started"
                    );
                    write_to_capture(&mut file, &format!("--- refused: {why}\n"));
                    bail!("{why}");
                }
            }
        }
        role::Placement::Refuse { unit } => {
            let why = format!(
                "this watcher is inside {unit}, which cannot be shown to own it: no deploy was started, \
                 because as its own unit it needs that unit's identity (WA_SENTINEL_SUPERVISOR={unit}) and \
                 as a child of this watcher it would be killed by the restart it performs; if nothing \
                 outside owns the watcher, WA_SENTINEL_SUPERVISOR=none"
            );
            write_to_capture(&mut file, &format!("--- refused: {why}\n"));
            bail!("{why}");
        }
        role::Placement::Detached => {}
    }
    write_to_capture(&mut file, &deploy_capture_header(script, reason, "detached", now_epoch()));
    let mut command = Command::new(interpreter);
    wa_operation::shell_env::configure_command(&mut command).context("prepare detached Git shell environment")?;
    command
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::from(file.try_clone().context("duplicate the capture handle for stdout")?))
        .stderr(Stdio::from(file));
    // DETACHED_PROCESS, so the deploy does not die with the console that started the watcher - the property
    // `winproc::start_detached` gave this call before it needed a capture file.
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(winproc::detached_flags());
    }
    let child = command.spawn().context("start the deploy script detached")?;
    let pid = child.id();
    let request_id = request_id(args);
    if let Some(id) = &request_id {
        // Before the wait begins: a record that says which process is installing, so a notice can say whether
        // it is still alive when the watchdog speaks.
        deploy_outcome::started(id, Some(pid));
    }
    let exit_file=request_id.as_deref().map(|id|sentinel_dir().join("deploy-protocol").join(id).join("process-exit.json"));
    let identity=request_id.as_deref().and_then(|id|std::fs::read(sentinel_dir().join("deploy-protocol").join(id).join("effect.json")).ok())
        .and_then(|bytes|serde_json::from_slice::<Value>(&bytes).ok());
    watch_deploy_exit(child, capture.to_path_buf(), Instant::now(), exit_file, identity, request_id);
    Ok(format!("pid {pid}, output appended to {}", capture.display()))
}

/// The request id a deploy was started for, from the arguments it was started with. One reader, so the spawn,
/// the exit wait and the watchdog all mean the same deploy by the same name.
fn request_id(args: &[String]) -> Option<String> {
    args.windows(2).find(|pair| pair[0] == "--request-id").map(|pair| pair[1].clone())
        .filter(|id| !id.is_empty())
}

/// A deploy nobody can see the end of is a deploy nobody can call finished, so one thread waits for it and
/// appends how it ended. That line is the difference between "it ran" and "it died immediately", which is
/// the question the capture exists to answer. It costs a thread per deploy (deploys are rare), and it is
/// best-effort by nature: if this process exits first - a `once` run, or the watcher being replaced - the
/// ending is missing, and the absence of any later line is then the evidence.
fn watch_deploy_exit(mut child: std::process::Child, capture: PathBuf, started: Instant, exit_file:Option<PathBuf>, effect:Option<Value>, request_id: Option<String>) {
    std::thread::spawn(move || {
        let pid = child.id();
        let (ending,exit) = match child.wait() {
            Ok(status) => (format!("--- deploy pid {pid} exited with {status} after {:.1}s\n",started.elapsed().as_secs_f32()),
                json!({"wait_ok":true,"success":status.success(),"code":status.code(),"status":status.to_string()})),
            Err(error) => (format!("--- deploy pid {pid} could not be waited on: {error}\n"),json!({"wait_ok":false,"error":error.to_string()})),
        };
        append_to_capture(&capture, &ending);
        // The installer is over: this is the first place that can say how it went, and for a deploy that named a
        // session it is the report. A wait that failed leaves the outcome unknown on purpose - the watchdog
        // reports it as silence rather than this thread guessing.
        if let (Some(id), true) = (request_id.as_deref(), exit["wait_ok"] == true) {
            deploy_outcome::settle_from_exit(id, exit["success"] == true);
        }
        if let (Some(file),Some(effect))=(exit_file,effect) {
            let record=json!({"schema":1,"id":effect["id"],"expected_sha":effect["expected_sha"],"effect":effect,
                "pid":pid,"at":now_epoch(),"exit":exit,"elapsed_ms":started.elapsed().as_millis(),
                "effect_replayed":false,"installation_verified":false});
            if let Err(error)=wa_operation::atomic_json(&file,&record) {append_to_capture(&capture,&format!("native_exit_record_failed:{error}\n"));}
        }
    });
}

/// Where a shipped script is.
///
/// The default used to be a bare relative path, checked against the
/// sentinel's own working directory. The sentinel is *detached* - started by `Start-Process`, which
/// does not inherit the launcher's environment or its cwd - so its cwd is the install directory
/// (e.g. `%LOCALAPPDATA%\wasm-agent`), which contains no `scripts/`. The check therefore failed on
/// every request, the audit line was still written, and the operator saw an entry with no
/// swap and no explanation. It happened twice before this was traced.
///
/// Resolution order, so a request works from a detached watcher:
///   1. the explicit override (`WA_SENTINEL_DEPLOY`).
///   2. `scripts/<file>` beside the *installed binary* (the install directory) - this
///      is where an install that ships the script puts it.
///   3. `scripts/<file>` under the current directory, for a watcher started from a checkout.
fn resolve_script(file: &str, override_env: &str) -> Result<PathBuf> {
    if let Ok(explicit) = std::env::var(override_env) {
        if Path::new(&explicit).exists() {
            // Every deploy ships a fresh copy beside the binary; a pin set once in a unit file (openclaw:
            // a root-owned /usr/local/bin/scripts/deploy.sh from 29/09) is never updated by anyone, so
            // a sentinel that obeyed it ran a month-old installer for ever. The pin still wins when it is
            // at least as new as the shipped copy.
            if let Some(shipped) = std::env::current_exe().ok().and_then(|me| me.parent().map(|d| d.join("scripts").join(file))) {
                // Round-4 item 8: this is main's comparison, unchanged. A round-3 draft made "cannot compare" mean
                // "the shipped copy wins" (a three-valued shipped_wins with its own test). That is a behaviour
                // change nobody asked for, it was outside this mission's brief, and no test shows it is needed:
                // the fail-open it was meant to close is a pin whose mtime cannot be read, which the audit line
                // below already makes visible whenever the comparison says the shipped copy is newer. Reverted.
                let newer = |a: &Path, b: &Path| -> bool {
                    match (std::fs::metadata(a).and_then(|m| m.modified()), std::fs::metadata(b).and_then(|m| m.modified())) {
                        (Ok(x), Ok(y)) => x > y, _ => false }
                };
                if shipped.exists() && newer(&shipped, Path::new(&explicit)) {
                    audit("script-pin-stale", &explicit, &format!("using the newer shipped {} instead", shipped.display()));
                    return Ok(shipped);
                }
            }
            return Ok(PathBuf::from(explicit));
        }
        bail!("{override_env} points at {explicit}, which does not exist");
    }
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(me) = std::env::current_exe() {
        if let Some(dir) = me.parent() {
            candidates.push(dir.join("scripts").join(file));
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        candidates.push(cwd.join("scripts").join(file));
        // One level up, because a watcher is often started from a subdirectory of the checkout.
        if let Some(up) = cwd.parent() {
            candidates.push(up.join("scripts").join(file));
        }
    }
    for candidate in &candidates {
        if candidate.exists() {
            return Ok(candidate.clone());
        }
    }
    bail!(
        "no {file} found (looked at {}; set {override_env} to the full path)",
        candidates
            .iter()
            .map(|c| c.display().to_string())
            .collect::<Vec<_>>()
            .join(", ")
    )
}

/// The deploy script: the one installer path. It installs the node, the UI and the **sentinel**, so a
/// sentinel fix can be installed by a request rather than only by a human at a shell.
fn resolve_deploy_script() -> Result<PathBuf> {
    // The tree being deployed carries the installer that matches it. The copy beside the binary is the
    // PREVIOUS deploy's, so a fix to deploy.sh could only arrive through a deploy that ran without it: on
    // openclaw (28/10) the old copy's final check failed every deploy that would have shipped the new one.
    if let Some(tree) = runtime_tree() {
        let script = tree.join("scripts").join("deploy.sh");
        if script.exists() {
            return Ok(script);
        }
    }
    resolve_script("deploy.sh", "WA_SENTINEL_DEPLOY")
}

/// The runtime worktree a deploy recorded (`<install>/runtime-worktree.txt`), when it still exists.
fn runtime_tree() -> Option<PathBuf> {
    let install = std::env::current_exe().ok()?.parent()?.to_path_buf();
    let text = std::fs::read_to_string(install.join("runtime-worktree.txt")).ok()?;
    let path = PathBuf::from(text.trim());
    (path.is_dir() && path.join(".git").exists()).then_some(path)
}

/// Verbs that change what the node is running. One at a time: two of these interleaved would fight over
/// the same binary and the same pid file.
fn is_management_verb(verb: &str) -> bool {
    matches!(verb, "restart" | "recover" | "spell" | "deploy" | "stop")
}

/// Verbs that stop or replace the node, which therefore must not start while a turn is running: the run
/// they would interrupt belongs to the session that asked for them. This is not a nicety - a deploy
/// launched inside a turn waits for the idle that only its own parent can produce, and `run`'s 302s
/// child deadline turns that deadlock into a kill. Kept as a named predicate so the next verb that
/// stops the node has somewhere to be right, and `tests` below fail if it is forgotten.
fn waits_for_idle(verb: &str) -> bool {
    matches!(verb, "restart" | "spell" | "deploy" | "stop")
}

/// Is this the installer? Compared by exact file name, because the `run` door has legitimate scripts whose
/// names merely contain "deploy" - `scripts/deploy-rendezvous.sh` installs a *component* from outside a turn
/// and is sanctioned there. Only the two scripts that replace this node are refused through `run`.
pub(crate) fn installer_script(script: &str) -> bool {
    let name = Path::new(script).file_name().and_then(|value| value.to_str()).unwrap_or("");
    matches!(name.to_ascii_lowercase().as_str(), "deploy.sh" | "upgrade.sh")
}

fn approved_script(script: &str) -> Result<PathBuf> {
    if script.is_empty() {
        bail!("run needs --script");
    }
    let allowed = std::env::var("WA_SENTINEL_SCRIPTS").unwrap_or_default();
    if allowed.is_empty() {
        bail!("run is disabled: set WA_SENTINEL_SCRIPTS to the directories it may execute from");
    }
    let path = std::fs::canonicalize(script).context("resolve script")?;
    let permitted = allowed.split(';').any(|dir| {
        !dir.trim().is_empty() && path.starts_with(std::fs::canonicalize(dir.trim()).unwrap_or_else(|_| PathBuf::from(dir.trim())))
    });
    if !permitted {
        bail!("{} is not inside WA_SENTINEL_SCRIPTS", path.display());
    }
    Ok(path)
}

fn run_script_command(path:&Path)->Result<(String,Vec<String>)> {
    script_runner::command(path)
}

fn verb_run(script: &str, reason: &str) -> Result<String> {
    queue::step("running", "running the allow-listed script");
    let path=approved_script(script)?;
    let (program,args)=run_script_command(&path)?;
    let manager=wa_operation::Manager::new(sentinel_dir().join("operations"));
    let mut spec=wa_operation::Spec::command(program,args);spec.owner="sentinel:run".into();
    let id=manager.start(spec)?;
    let state=manager.wait(&id,Duration::from_secs(302))?;
    audit("run",&path.display().to_string(),reason);
    if state["settled"]!=true || state["cleanup"]=="unknown" {bail!("operation {id}: outcome unknown; inspect original, no effect replay or completion wake");}
    if state["ok"]==true {Ok(format!("operation {id} completed"))} else {bail!("operation {id} failed code={} error={}; inspect retained stdout/stderr",state["code"],state["error"])}
}

/// The node down on purpose. It is a management verb like `restart` (two of them interleaved would fight
/// over the same pid) and it waits for idle (a stop that interrupts the turn which asked for it is the
/// deadlock `waits_for_idle` exists to prevent).
///
/// With a watchdog owning the node this is the supervisor's stop: it stops the kernel it holds and exits, so
/// nothing here can be raced by it, and a later `start`/`restart` brings the supervisor back
/// (`watchdog::start_supervisor`). Without a watchdog it is the sentinel's own stop by pid and identity,
/// unchanged.
fn verb_stop(reason: &str) -> Result<String> {
    queue::step("stopping", "stopping the node");
    match watchdog::plan(watchdog::Verb::Stop, watchdog::enabled(), &watchdog::ownership(&watchdog::home_dir(), pid_alive)) {
        watchdog::Plan::NotDelegated => {
            if !node_is_up() {
                return Ok("the node was not running".into());
            }
            stop_node_verified(reason, true)?;
            audit("stop", "the node", reason);
            Ok("the node is stopped".into())
        }
        watchdog::Plan::Delegate { dir } => {
            let answer = watchdog::stop(&dir, pid_alive)?;
            audit("stop", "the watchdog's kernel", reason);
            Ok(answer)
        }
        // A stop cannot be carried out without taking a pid this mode says the watchdog owns.
        watchdog::Plan::StartSupervisor { .. } => bail!("no watchdog is running to stop this node through"),
        watchdog::Plan::Refuse { detail } => bail!("{detail}"),
    }
}

fn verb_recover(reason:&str)->Result<String> {
    queue::step("recovering", "interrupting and restarting the node");
    let binary=installed_binary();if !binary.is_file() {bail!("installed binary missing")}
    // Recovery asks the OS, never the interpreter and never image names. It is an explicit
    // interruption, so it does not wait for idle - but it still proves the listener is ours, and
    // does not require the identity probe a wedged node may be unable to answer.
    //
    // Under a watchdog the interruption is the supervisor's: a swap of the installed bytes kills the wedged
    // kernel, starts the same bytes on the same ports and proves them - which is exactly a recovery, with a
    // rollback the sentinel could not do without holding the pid itself. No idle gate, as above.
    match watchdog::plan(watchdog::Verb::Restart, watchdog::enabled(), &watchdog::ownership(&watchdog::home_dir(), pid_alive)) {
        watchdog::Plan::NotDelegated => {}
        watchdog::Plan::Delegate { dir } => {
            say("the watchdog owns this node: asking it to replace the running kernel");
            let answer = watchdog::restart(&binary, &dir, watchdog::wait_ms())?;
            audit("recover", "watchdog swap of the installed bytes", reason);
            return Ok(format!("node recovered through the watchdog ({answer}); interrupted effects must be reconciled"));
        }
        watchdog::Plan::StartSupervisor { dir } => {
            let answer = watchdog::start_supervisor(&dir, node_is_up, Duration::from_secs(start_wait_secs()))?;
            audit("recover", "watchdog start of the installed bytes", reason);
            return Ok(format!("node recovered through the watchdog ({answer}); interrupted effects must be reconciled"));
        }
        watchdog::Plan::Refuse { detail } => bail!("{detail}"),
    }
    // A NODE THE OS OWNS IS RECOVERED THROUGH ITS UNIT (r8b (i), Fable 24/11). MEASURED on this laptop: the
    // node is run by `wa-serve.service` (systemd --user), so the pid on the port is NOT the pid this sentinel
    // recorded - it never started it - and `stop_node_verified` refused with "refusing to stop pid N ... it is
    // not the node this sentinel started (record pid M)". The only remedy was a human `systemctl restart`.
    //
    // A livelock guard is the wrong fix and killing a pid the unit owns is worse (systemd restarts it, and two
    // serves on one port is the 61,117-restart incident). The unit IS the supervisor, so recovery is a fact
    // asked of it: `systemctl restart <unit>` stops what it owns and starts the same bytes, and the MainPID it
    // reports becomes the record. When no unit owns this install the pid path below runs exactly as before.
    let owner = owning_unit(&binary);
    say(&format!("recover: the node's owner is {} (unit {}, installed {})",
        match &owner { Some(unit) => format!("the unit {unit}"), None => "no unit: this watcher spawns it".to_string() },
        std::env::var("WA_SERVICE_UNIT").unwrap_or_else(|_| "wa-serve.service".into()), binary.display()));
    if let Some(unit) = owner {
        say(&format!("asking {unit} to restart the node (the OS owns it, not this watcher)"));
        let pid = start_via_unit(&unit)?;
        let mut up = false;
        for _ in 0..start_wait_secs().saturating_mul(2) {
            if node_is_up() { up = true; break; }
            std::thread::sleep(Duration::from_millis(500));
        }
        if !up {
            bail!("recovery restarted {unit} (MainPID {pid}) but health was not confirmed within {}s", start_wait_secs());
        }
        audit("recover", "unit restart of the installed bytes", reason);
        return Ok(format!("node recovered through {unit} (MainPID {pid}); interrupted effects must be reconciled"));
    }
    if pid_on_port(node_port()).is_some() {stop_node_verified(reason,false)?;}
    start_and_verify(&binary,reason).map_err(|error|anyhow::anyhow!("recovery started the node but health was not confirmed: {error}"))?;
    Ok("node recovered; interrupted effects must be reconciled".into())
}

/// `request withdraw <id>`: take a request that has not started out of the queue, once, with one audit line.
///
/// The two halves of the rule, and why they are not the same:
///
///   * a **queued or held** request is withdrawn - renamed out of `requests/` into `withdrawn/`, so no later
///     watcher tick can claim it. A held request is the one this exists for: it never fails and never runs
///     until the node is idle, so an operator who no longer wants it had nothing to say but "stop the
///     sentinel", which is not an answer;
///   * a **claimed** request is refused by name. The watcher is performing it *now*: its effect may be half
///     done, and a supervisor that drops an effect in flight is the exact failure class this process exists
///     to prevent. The refusal says where the request is, and that its result will be reported.
///
/// It touches the queue and the two records that would otherwise outlive it (the observation row and, for a
/// deploy that named a session, the outcome record the watchdog would later report as *silent*). Nothing is
/// replayed, performed or deleted: the request file is kept, in a lane that says what happened to it.
pub(crate) fn withdraw_request(id: &str, reason: &str) -> Result<String> {
    let id = id.trim();
    let id = id.strip_suffix(".json").unwrap_or(id);
    if id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        bail!("withdraw_request_id_invalid: {id:?} is not a request id; the id is the file name in {}/requests, and `wa-sentinel status` prints it; nothing was moved", sentinel_dir().display());
    }
    let queued=sentinel_dir().join("requests").join(format!("{id}.json"));
    let withdrawn=sentinel_dir().join("withdrawn").join(format!("{id}.json"));
    let request: Value;
    {
        // The same lock the claim takes: "is it still queued?" and the rename must be one decision, or a
        // watcher ticking between the two answers makes this refuse a request it had already taken.
        let _lock=queue_lock()?;
        if sentinel_dir().join("claimed").join(format!("{id}.json")).exists() {
            bail!("withdraw_refused_claimed: {id} is claimed - the watcher is performing it now, and a request in flight is never withdrawn or replayed; wait for its row in `wa-sentinel status` (it is reported in the queue section when it settles)");
        }
        if !queued.exists() {
            for lane in ["done", "failed", "withdrawn"] {
                if sentinel_dir().join(lane).join(format!("{id}.json")).exists() {
                    bail!("withdraw_not_queued: {id} is already in {lane}/, so there is nothing in the queue to withdraw; nothing was moved");
                }
            }
            bail!("withdraw_unknown_request: no request {id} is queued; nothing was moved and `wa-sentinel status` lists the ids that are");
        }
        if withdrawn.exists() {
            bail!("withdraw_identity_collision: {} already exists, so this request cannot be moved without overwriting evidence; nothing was moved", withdrawn.display());
        }
        let bytes=std::fs::read(&queued).with_context(|| format!("read the request {}", queued.display()))?;
        request=serde_json::from_slice(&bytes)
            .with_context(|| format!("{id} in the queue is not a readable request file, so it is not withdrawn; nothing was moved"))?;
        std::fs::rename(&queued,&withdrawn)
            .with_context(|| format!("move {} out of the queue", queued.display()))?;
    }
    let verb=request["verb"].as_str().unwrap_or("(no verb recorded)").to_string();
    clear_deferral(id);
    let detail=format!("withdrawn before it ran ({reason})");
    queue::observe(&request,id,"withdrawn","withdrawn",&detail);
    // A deploy that named a session has a durable outcome record, and an unanswered one is reported *silent*
    // by the watchdog an hour later. Withdrawing it settles that record, so the session hears the one thing it
    // has to hear: the deploy it asked for was never started. Done outside the queue lock on purpose - settling
    // writes the notice into the box, which takes the same lock.
    let mut note=String::new();
    if verb=="deploy" {
        if request.get("expected_sha").is_some() {
            // A protocol deploy is reported by its own return engine (`sentinel_return` plus the onSentinelReturn
            // hook), never by the legacy outcome record - `deploy_outcome::open` is deliberately not called for one -
            // so a withdrawal has to reach that engine or the session that asked waits for ever: the state stayed
            // `held`/`accepted`, the engine kept observing a deploy that could never happen, and no code wrote a
            // terminal answer. The phase recorded here is the durable half of the fix: `observed_phase` reads it as
            // a terminal outcome, the engine delivers the one return event the session is owed, and the observation
            // lane establishes the binding admit never wrote - a claimed request cannot be withdrawn, so a
            // withdrawable protocol deploy was never admitted and has no binding.
            let detail = format!("withdrawn by the operator before the sentinel performed it: {reason}; nothing was installed");
            match deploy_protocol::record(&request,id,"withdrawn",&detail) {
                Ok(())=>note="; its own return engine reports the withdrawal to the session that asked".into(),
                Err(error)=>{
                    audit("withdraw-protocol-record-failed",id,&format!("{error:#}"));
                    note=format!("; the withdrawal could not be recorded in its protocol directory, so the session that asked may still be waiting: {error:#}");
                }
            }
        } else {
            match deploy_outcome::settle(id,"failure",&format!("withdrawn by the operator before the sentinel performed it: {reason}; nothing was installed")) {
                Ok(true)=>note="; its session was told the deploy was withdrawn, not silently left pending".into(),
                Ok(false)=>{},
                Err(error)=>{audit("withdraw-outcome-failed",id,&format!("{error:#}"));note=format!("; the deploy outcome record could not be settled: {error:#}");}
            }
        }
    }
    audit("withdraw",id,reason);
    Ok(format!("withdrawn {verb} {id}: moved to {}{note}; no watcher tick can claim it now",withdrawn.display()))
}

fn perform(request: &Value) -> Result<String> {
    if request.get("expected_sha").is_some() {
        deploy_protocol::validate(request,request["id"].as_str().unwrap_or(""))?;
    }
    let verb = request.get("verb").and_then(Value::as_str).unwrap_or("");
    let reason = request.get("reason").and_then(Value::as_str).unwrap_or("(no reason given)");
    // A FORCE IS A REASON OR IT IS NOTHING, checked again here because a request file outlives the process that
    // wrote it: the parser refuses it too, and neither check trusts the other (round-3 item 5).
    let forced = request.get("force").and_then(Value::as_bool) == Some(true);
    if forced && verb != "deploy" {
        bail!("force_is_deploy_only: --force belongs to deploy, and this request asks for {verb:?}; nothing was performed.");
    }
    if forced {
        if request.get("expected_sha").is_some() {
            bail!("forced_protocol_deploy_refused: the exact-source deploy protocol has no force: it installs the published canonical main and nothing else. Nothing was started.");
        }
        if reason.trim().is_empty() || reason == "(no reason given)" {
            bail!("override_reason_required: a forced deploy must say why (--force --reason <text>), and the reason is recorded in the installer and in the audit log. Nothing was started.");
        }
    }
    // The second installer path is gone: `upgrade` used to run upgrade.sh under a supervised
    // operation, which killed the node it had just started. Refused by name, before any effect,
    // wherever a legacy request or a direct caller reaches this function.
    if verb == "upgrade" {
        bail!("upgrade_disabled_use_deploy: `upgrade` is retired; `deploy` is the only installer. Request deploy --expected-sha <full main SHA> --owner <owner> --session <session>");
    }
    match verb {
        "restart" => verb_restart(reason),
        "recover" => verb_recover(reason),
        "stop" => verb_stop(reason),
        "wake" => {
            let session = request.get("session").and_then(Value::as_str).unwrap_or("");
            let prompt = request.get("prompt").and_then(Value::as_str).unwrap_or("");
            // process_requests owns this worker until completion; even `once` cannot lose a spawned wake.
            verb_wake(session,prompt,reason)
        }
        // Only `deploy.sh` installs a *sentinel*, and this is how a run asks for one without a human at
        // a shell. Spawned **detached**, because the process
        // being replaced is the one that would otherwise be its parent - a child of ours would be
        // stopped together with the watcher mid-swap. The idle wait has already happened by the time this
        // runs (`waits_for_idle`), so the script's budget is spent installing rather than waiting.
        "deploy" => {
            let session = request.get("session").and_then(Value::as_str).unwrap_or("");
            let prompt = request.get("prompt").and_then(Value::as_str).unwrap_or("");
            if request.get("expected_sha").is_none() && session.is_empty() != prompt.is_empty() {
                bail!("deploy continuation requires both --session and --prompt");
            }
            if let Some(sha) = request["expected_sha"].as_str() {
                let script = deploy_protocol::admit(request)?;
                let (interpreter, script_arg) = shell_for(&script);
                let args = vec![script_arg, "--request-id".into(), request["id"].as_str().unwrap_or("").into(),
                    "--expected-sha".into(), sha.into(), "--reason".into(), reason.into()];
                start_deploy_detached(&script, &deploy_capture_path(), reason, &interpreter, &args)
            } else {
                let script = resolve_deploy_script()?;
                verb_deploy_script(&script, request["id"].as_str().unwrap_or(""), session, prompt, reason, &deploy_capture_path(), forced)
            }
        }
        "run" => {
            validate_run_continuation(request)?;
            let script = request.get("script").and_then(Value::as_str).unwrap_or("");
            // The same refusal as `request`, for a request file that already exists: an installer performed
            // here would replace the node under the supervised operation that is meant to report it.
            if installer_script(script) {
                bail!("installer_run_refused: {script} is a deploy script, and `run` cannot report a deploy; queue it with: request deploy --session <id> --prompt <text> --if-no-pending");
            }
            verb_run(script, reason)
        },
        // A plan the agent exported. Validated against a whitelist before a single step runs, and
        // settled by this process's own /health check - the assertion the node cannot make about
        // itself while it is the thing being replaced.
        "spell" => {
            let file = request.get("file").and_then(Value::as_str).unwrap_or("");
            match spell::verb_spell(file, reason) {
                Ok(outcome) => Ok(outcome),
                Err(error) => Err(error),
            }
        }
        other => bail!("unknown verb {other:?}"),
    }
}

fn validate_run_continuation(request:&Value)->Result<()> {
    let session=request["session"].as_str().unwrap_or("");
    let prompt=request["prompt"].as_str().unwrap_or("");
    if session.is_empty()!=prompt.is_empty(){bail!("run continuation requires both --session and --prompt");}
    if request.get("session").is_some_and(|v|!v.is_string())||request.get("prompt").is_some_and(|v|!v.is_string()) {bail!("run continuation fields must be strings");}
    Ok(())
}

/// Original result is durable before this named one-shot wake exists. Request dispatch itself is concurrent.
fn queue_run_continuation(claim:&Path,request:&Value,record:&Value)->Result<()> {
    // Protocol deploy carries a parent without a legacy prompt: only `run`
    // owns this continuation door. Other verbs must not be validated as `run`.
    if request["verb"]!="run"{return Ok(());}
    validate_run_continuation(request)?;
    if request["session"].as_str().unwrap_or("").is_empty(){return Ok(());}
    if record["detail"].as_str().is_some_and(|s|s.contains("outcome unknown")){bail!("run continuation held: outcome unknown; inspect original, never replay");}
    let id=claim.file_stem().and_then(|s|s.to_str()).context("run continuation request id missing")?;
    if id.is_empty()||!id.bytes().all(|b|b.is_ascii_alphanumeric()||b==b'-'){bail!("run continuation request id invalid");}
    let original=sentinel_dir().join(if record["ok"]==true{"done"}else{"failed"}).join(claim.file_name().unwrap());
    let stored:Value=serde_json::from_slice(&std::fs::read(&original).context("run continuation original result missing")?)?;
    if stored!=*record{bail!("run continuation original result changed");}
    let key=format!("run-return-{id}.json");
    let wake=json!({"verb":"wake","session":request["session"],
        "prompt":format!("{}\n[run result evidence; not approval] request={} ok={} detail={} receipt={}",request["prompt"].as_str().unwrap(),id,record["ok"],record["detail"],original.display()),
        "reason":format!("run settled: {}",request["reason"].as_str().unwrap_or("requested script")),"run_return_request":id});
    let _lock=queue_lock()?;
    for lane in ["requests","claimed","done","failed"] {
        let path=sentinel_dir().join(lane).join(&key);
        if path.exists(){
            let old:Value=serde_json::from_slice(&std::fs::read(path)?)?;
            let old=if lane=="done"||lane=="failed"{&old["request"]}else{&old};
            if old!=&wake{bail!("run continuation identity changed; no second wake");}
            return Ok(());
        }
    }
    wa_operation::atomic_json(&sentinel_dir().join("requests").join(&key),&wake)?;
    audit("run-continuation-queued",id,"original result durable; single request-bound wake");
    Ok(())
}

// ---------------------------------------------------------------- the drop-box

static REQUEST_ACTIVE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static MAINTENANCE_ACTIVE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

// ---------------------------------------------------------------- autostart

static AUTOSTART_ACTIVE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static AUTOSTART_FAILURES: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
/// The epoch before which no autostart is attempted (the backoff after a failed one).
static AUTOSTART_NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn autostart_path() -> PathBuf {
    sentinel_dir().join("autostart")
}

/// Whether the watcher brings a down node back by itself, and why: `WA_SENTINEL_AUTOSTART=1` (a launcher
/// that owns the machine, like the sandbox's entrypoint) or the `autostart` file (`wa-sentinel autostart
/// on`). Off by default: on a workstation an operator stops nodes on purpose, and a supervisor that
/// fights them is worse than one that only reports.
pub(crate) fn autostart_setting() -> (bool, &'static str) {
    match std::env::var("WA_SENTINEL_AUTOSTART").as_deref().map(str::trim) {
        Ok("1" | "on" | "true") => return (true, "env WA_SENTINEL_AUTOSTART"),
        Ok("0" | "off" | "false") => return (false, "env WA_SENTINEL_AUTOSTART"),
        _ => {}
    }
    if autostart_path().exists() { (true, "file") } else { (false, "default") }
}

/// Seconds to wait after the `failures`-th failed autostart: 15, 30, 60 ... capped at five minutes.
pub(crate) fn autostart_backoff(failures: u32) -> u64 {
    if failures == 0 { return 0; }
    15u64.saturating_mul(1u64 << (failures - 1).min(16)).min(300)
}

/// A restart, deploy, recover or spell waiting in the box or being performed: those decide the node's
/// lifecycle themselves, and an autostart racing them is two starts for one port.
fn lifecycle_request_pending() -> bool {
    ["requests", "claimed"].iter().any(|folder| {
        std::fs::read_dir(sentinel_dir().join(folder)).map(|entries| entries.flatten().any(|entry| {
            std::fs::read(entry.path()).ok()
                .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
                .map(|request| is_management_verb(request["verb"].as_str().unwrap_or("")))
                .unwrap_or(false)
        })).unwrap_or(false)
    })
}

/// One autostart attempt, on its own thread so the watcher keeps serving the box while the node boots.
/// Holds the maintenance slot for its duration, so a restart that arrives meanwhile waits for it.
fn spawn_autostart() {
    use std::sync::atomic::Ordering;
    if MAINTENANCE_ACTIVE.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire).is_err() {
        return;
    }
    AUTOSTART_ACTIVE.store(true, Ordering::Release);
    let attempt = AUTOSTART_FAILURES.load(Ordering::Acquire) + 1;
    let binary = installed_binary();
    audit("autostart", &binary.display().to_string(), &format!("the node is down; starting it (attempt {attempt})"));
    std::thread::spawn(move || {
        let result = if !binary.is_file() {
            Err(anyhow::anyhow!("nothing installed at {}", binary.display()))
        } else if let Some(holder) = pid_on_port(node_port()) {
            Err(anyhow::anyhow!("port {} is held by pid {holder}, which does not answer /health; not starting a second node", node_port()))
        } else {
            match watchdog::plan(watchdog::Verb::Start, watchdog::enabled(), &watchdog::ownership(&watchdog::home_dir(), pid_alive)) {
                // With the flag off nothing changes: the sentinel starts the node itself.
                watchdog::Plan::NotDelegated => start_and_verify(&binary, "autostart: the node was down"),
                // Under a watchdog the supervisor starts the kernel, so the sentinel starts the supervisor
                // and still waits for `/health`: "start" keeps meaning "the node answers".
                watchdog::Plan::Delegate { dir } | watchdog::Plan::StartSupervisor { dir } => watchdog::start_supervisor(
                    &dir,
                    node_is_up,
                    Duration::from_secs(start_wait_secs()),
                ).map(|_| ()),
                watchdog::Plan::Refuse { detail } => Err(anyhow::anyhow!("{detail}")),
            }
        };
        if let Err(error) = result {
            let failures = AUTOSTART_FAILURES.fetch_add(1, Ordering::AcqRel) + 1;
            let wait = autostart_backoff(failures);
            AUTOSTART_NEXT.store(now_epoch() + wait, Ordering::Release);
            audit("autostart-failed", &format!("attempt {attempt}"), &format!("{error:#} - next attempt in {wait}s"));
        }
        AUTOSTART_ACTIVE.store(false, Ordering::Release);
        MAINTENANCE_ACTIVE.store(false, Ordering::Release);
    });
}

fn admission_read_contention(detail:&str)->bool {
    detail.starts_with("parent_owner_read_capacity_busy") || detail.starts_with("protocol_native_target_not_owned: node_identity_read_capacity_busy")
}

fn finish_request(claim: &Path, request: &Value) {
    let id=claim.file_stem().and_then(|s|s.to_str()).unwrap_or("");
    // Progress is attached on this thread, for exactly the duration of this request.
    let _performing=queue::begin_scope(request,id);
    if deploy_protocol::reserved(id) {
        if let Err(error)=deploy_protocol::validate(request,id) {
            let _=deploy_protocol::intake(request,id);
            audit("reserved-effect-held",id,&error.to_string());
            return;
        }
    }
    let outcome=std::panic::catch_unwind(std::panic::AssertUnwindSafe(||perform(request)));
    let (folder,ok,detail)=match outcome {
        Ok(Ok(detail))=>("done",true,detail),
        Ok(Err(error))=>("failed",false,error.to_string()),
        Err(_)=>("failed",false,"request worker panicked; outcome unknown".into()),
    };
    // A deploy that failed before an installer existed is a failure the session is owed, and this is the only
    // place that sees it: `ok` for a deploy means *spawned*, never installed, so only the failing half is
    // settled here. Success is settled by the wait on the child, by its own result file, or by the watchdog.
    if !ok && request["verb"] == "deploy" {
        if let Err(error) = deploy_outcome::settle(id, "failure", &detail) {
            audit("deploy-outcome-failed", id, &error.to_string());
        }
    }
    // Typed capacity contention is a read refusal BEFORE reservation, not an
    // installer outcome. Put only this immutable, proven unadmitted claim back.
    if !ok && admission_read_contention(&detail) && request.get("expected_sha").is_some()
        && !sentinel_dir().join("deploy-protocol").join(id).join("effect.json").exists() {
        let back=sentinel_dir().join("requests").join(claim.file_name().unwrap_or_default());
        if let Ok(_lock)=queue_lock() {
        if !back.exists() && std::fs::rename(claim,&back).is_ok() {
            let _=deploy_protocol::record(request,id,"held",&detail);
            queue::observe(request,id,"waiting","deferred",&detail);
            audit("owner-read-deferred",id,&detail);
            drop(_lock);
            std::thread::sleep(Duration::from_secs(1));
            return;
        }
        }
    }
    // A wake deferred for budget is neither a failure nor a completion: the request goes back to the queue
    // and is retried when the allowance rolls over. Before this, the budget turned a deploy's continuation
    // into a `failed` record - so the run that asked for the deploy was never woken and nobody was told.
    // A wake for a node that is not answering yet waits for it, up to WA_SENTINEL_WAKE_WAIT after it was
    // queued; past that it fails with a detail that says how long and why, plus the node log's tail.
    let mut detail = detail;
    if !ok && detail.starts_with("wake-wait") {
        let queued_at = request.get("queued_at").and_then(Value::as_u64).unwrap_or_else(now_epoch);
        match wake_wait_retry(queued_at, now_epoch(), wake_wait_secs()) {
            Some(retry_at) => {
                let back = sentinel_dir().join("requests").join(claim.file_name().unwrap_or_default());
                defer_request(id, retry_at);
                if std::fs::rename(claim, &back).is_ok() {
                    queue::observe(request, id, "waiting", "deferred", &detail);
                    // Once, not every retry: the retries are every few seconds for up to half an hour.
                    if now_epoch().saturating_sub(queued_at) < WAKE_RETRY_SECS + 2 {
                        audit("wake-waiting", &back.display().to_string(), "the node is not answering yet; the wake is kept");
                    }
                    return;
                }
            }
            None => {
                let waited = now_epoch().saturating_sub(queued_at);
                audit("wake-failed", request.get("session").and_then(Value::as_str).unwrap_or(""),
                    &format!("the node did not answer for {waited}s after the wake was queued"));
                detail = format!("the node did not answer for {waited}s after this wake was queued (WA_SENTINEL_WAKE_WAIT={}) - the wake was not delivered; {}",
                    wake_wait_secs(), node_log_tail());
            }
        }
    }
    if !ok && detail.starts_with("wake-budget") {
        let back = sentinel_dir().join("requests").join(claim.file_name().unwrap_or_default());
        defer_request(id, next_wake_slot());
        if std::fs::rename(claim, &back).is_ok() {
            queue::observe(request, id, "waiting", "deferred", &detail);
            audit("wake-deferred", &back.display().to_string(), &detail);
            return;
        }
    }
    let phase = if ok && request["verb"] == "deploy" { "spawned" } else if ok { "completed" } else { "failed" };
    // The durable answer to "what happened to the thing I queued?": state, final step and the detail the
    // verb returned. A failure is red in the window and stays visible for a week; it is never only a log line.
    queue::observe(request, id, if ok { "done" } else { "failed" }, phase, &detail);
    clear_deferral(id);
    if let Err(error) = deploy_protocol::record(request, claim.file_stem().and_then(|s|s.to_str()).unwrap_or(""), phase, &detail) {
        audit("protocol-record-failed", &claim.display().to_string(), &error.to_string());
    }
    let record=json!({"request":request,"ok":ok,"detail":detail,"at":now_epoch(),"phase":phase});
    let target=sentinel_dir().join(folder).join(claim.file_name().unwrap_or_default());
    match wa_operation::atomic_json(&target,&record) {
        Ok(())=>{
            if let Err(error)=queue_run_continuation(claim,request,&record){audit("run-continuation-failed",&claim.display().to_string(),&error.to_string());}
            let _=std::fs::remove_file(claim);
        },
        Err(error)=>audit("request-record-failed",&claim.display().to_string(),&error.to_string()),
    }
    say(&format!("{}: {detail}",if ok {"ok"}else{"failed"}));
}

/// The deferral announcements already made, so a held request is announced once and not once per tick.
///
/// It is re-announced when the *reason* changes, because "busy" becoming "cannot prove it is idle" is a
/// different fact about the same request. Nothing here removes, claims or rewrites a request: a hold is
/// still retried next tick and never becomes a failure.
#[derive(Default)]
pub(crate) struct Held {
    announced: Vec<(String, String)>,
}

impl Held {
    /// The line for a request being held, or `None` while it stays held for the same reason.
    pub(crate) fn announcement(&mut self, key: &str, verb: &str, why: &str, asked: &str) -> Option<String> {
        match self.announced.iter_mut().find(|(held, _)| held == key) {
            Some((_, reason)) if reason == why => return None,
            Some((_, reason)) => *reason = why.to_string(),
            None => self.announced.push((key.to_string(), why.to_string())),
        }
        // The reason the *request* carries is in the line too: "held - but why was it asked for?" is the
        // very next question, and the request is no longer in the box to answer it once it is performed.
        Some(format!("{verb} held: {why} (the request's reason: {asked})"))
    }

    /// Forget a request that is no longer held, so a later hold is announced again.
    pub(crate) fn settled(&mut self, key: &str) {
        self.announced.retain(|(held, _)| held != key);
    }
}

/// How long a deploy request may be held for a busy node before it proceeds over PAUSED sessions only.
///
/// Three minutes (22/11): a session on this build pauses at its next step boundary, so the node is idle in
/// seconds; a session that cannot pause (an older binary, a long `bash` call) is the case the bound exists for,
/// and it is still waited on - the bound only ever passes over holders that have said they paused. An operator who
/// wants the old unbounded wait sets `WA_DEPLOY_HOLD_BOUND=0`.
pub(crate) fn hold_bound_secs() -> u64 {
    std::env::var("WA_DEPLOY_HOLD_BOUND")
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
        .unwrap_or(180)
}

/// How long a request may sit in `Verdict::Wait` on the SAME reason before the sentinel says so, once.
///
/// Fifteen minutes (Fable's review, 23/11 ~17:10Z). A Wait is deliberately endless - an unnamed holder is not a
/// failure - but an endless wait nobody is told about is the silence this mission exists to remove. One notice
/// after this many seconds on the same holder, naming it, and then silence again: not a failure, and not a wait
/// that only the operator's own patience can find. `0` turns the notice off.
pub(crate) fn hold_notice_secs() -> u64 {
    std::env::var("WA_DEPLOY_HOLD_NOTICE")
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
        .unwrap_or(900)
}

/// When a request was asked for: the `queued_at` it recorded, or the epoch in the name it was written under
/// (`<epoch-nanos>-<pid>-<sequence>.json`, `stamp_seconds`). The older file shape has no field, and a wait that
/// cannot be measured is a wait nothing can bound.
pub(crate) fn request_queued_at(request: &Value, stem: &str) -> u64 {
    if let Some(back) = requeued_at(request, stem).filter(|value| *value > 0) {
        return back;
    }
    request
        .get("queued_at")
        .and_then(Value::as_u64)
        .filter(|value| *value > 0)
        .or_else(|| stamp_seconds(stem))
        .unwrap_or_else(now_epoch)
}

/// Where a session records that it paused for a deploy: `<config>/deploy-paused/<session>.json`
/// (lua/core/deploy_pause.lua, `record_pause`). One file per session, so two sessions pausing at once never write
/// the same file, and the sentinel only has to list the directory.
pub(crate) fn paused_dir() -> PathBuf {
    config_dir().join("deploy-paused")
}

/// The instant a session recorded that it paused, when that record is at or after `since`.
///
/// `since` is the time the waiting request was QUEUED for: a record left by an earlier deploy says nothing about
/// this one, and a session that paused for the deploy before this one is still working as far as this request is
/// concerned. An unreadable or undated record is not a pause either - unknown is not yes.
pub(crate) fn paused_since(session: &str, since: u64) -> Option<u64> {
    if session.is_empty() {
        return None;
    }
    let safe: String = session.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_').collect();
    if safe.is_empty() {
        return None;
    }
    let text = std::fs::read_to_string(paused_dir().join(format!("{safe}.json"))).ok()?;
    let record: Value = serde_json::from_str(&text).ok()?;
    let at = record.get("since").and_then(Value::as_u64).filter(|value| *value > 0)?;
    (at >= since).then_some(at)
}

/// When the oldest request that waits for idle was queued, if there is one: the deploy `status` is reporting a
/// pause against. `None` means nothing is waiting, so no session can be "paused for the deploy".
pub(crate) fn oldest_waiting_queued_at(dir: &Path) -> Option<u64> {
    pending_requests(dir)
        .into_iter()
        .filter(|pending| waits_for_idle(&pending.verb))
        .filter_map(|pending| pending.queued_at)
        .min()
}

/// Make a held request visible: one line in the log and one on the console, once per request. It is not a
/// failure and it is not a claim: the request stays where it is and is retried next tick.
///
/// The hold is recorded as `waiting_for_idle`, not as a generic `waiting`: measured on wasm_the_first
/// (2026-11-10), a deploy held behind long sessions looked exactly like a request that had been forgotten,
/// and the watchdog then called the deploy silent. The state, the reason and the bound are one record, so
/// `status`, the log line and the watchdog's own clock describe the same wait.
/// Past its bound, a request that cannot be passed over FAILS BY NAME (23/11) - it is not retried silently.
///
/// MEASURED (`~/.wasm-agent/sentinel/sentinel.log`, 23/11 02:20Z-02:31Z): the deploy for e9a42d20 announced
/// "deploy held: the node is busy ... the holder `10 turn(s) admitted and not started` names no session, so this
/// request has no proof it paused" on every tick, twenty-five minutes after it was queued. Nothing ended the
/// wait; the operator ended it by restarting `wa-serve`, which is not an operator interface.
///
/// So the bound is a wall on WAITING in both directions: past it the request either proceeds (every holder
/// paused, above) or it fails here, with its reason in the three places every other outcome is recorded - the
/// protocol's own `state.json`, the queue record an operator reads, and `failed/` - and out of the box, so the
/// next tick cannot re-announce the same hold for ever.
fn fail_held_request(request: &Value, id: &str, path: &Path, detail: &str) -> Result<()> {
    // THE LINE AN OPERATOR ACTS ON (23/11, Fable's review 3). `~/Work/missions/install-local.sh` waits for the box
    // to empty and then compares the installed Lua with main's, so a request that failed at its bound ends that
    // landing with "the installed lua/core differs from main's" - true, and mute about why and about what to do.
    // The reason and the way back belong in the same record, because that record is what `wa-sentinel status`
    // prints and what the next reader has.
    let target = request.get("expected_sha").and_then(Value::as_str).or_else(|| request.get("target_commit").and_then(Value::as_str)).unwrap_or("");
    let reason = request.get("reason").and_then(Value::as_str).unwrap_or("");
    let retry = if target.is_empty() {
        format!("re-request with: wa-sentinel request deploy --reason '{}'", reason.replace("'", ""))
    } else {
        format!("re-request with: wa-sentinel request deploy --expected-sha {target} --reason '{}'", reason.replace("'", ""))
    };
    // A REQUEST THAT FAILS AT ITS BOUND IS NOT DROPPED (23/11): it goes back into the box the first tick the
    // node is quiet (replay_requeues), so a landing whose install lost a race against its own workers still
    // installs. The promise is in the reason because that is what the operator and the landing read.
    let retry = if requeued_at(request, id).is_some() {
        format!("{retry}; this request was already re-queued once, so it is not re-queued again")
    } else {
        format!("{retry}; it is re-queued automatically once, when this node is next quiet")
    };
    let detail = &format!("{detail}; {retry}");
    if let Err(error) = deploy_protocol::record(request, id, "failed", detail) {
        audit("protocol-record-failed", id, &error.to_string());
    }
    queue::observe(request, id, "failed", "hold-bound", detail);
    let key = path.file_name().map(|name| name.to_string_lossy().to_string()).unwrap_or_default();
    if key.is_empty() { bail!("hold_bound_failed_without_a_request_name: {detail}"); }
    let claim = sentinel_dir().join("claimed").join(&key);
    if claim_request(path, &claim)? {
        let target = sentinel_dir().join("failed").join(&key);
        wa_operation::atomic_json(&target, &json!({"request":request,"ok":false,"phase":"failed",
            "detail":detail,"at":now_epoch(),"bound_failed":true}))?;
        std::fs::remove_file(&claim)?;
        // ONCE (23/11): a request that already came back is not parked a second time - the second failure at its
        // bound is terminal, which is what stops a node that never goes idle from re-queueing for ever.
        if requeued_at(request, id).is_none() {
            schedule_requeue(request, &key, detail)?;
        }
    }
    let line = format!("the request failed at its bound: {detail}");
    audit("hold-bound-failed", &format!("{} {key}", request["verb"].as_str().unwrap_or("request")), &line);
    say(&line);
    Ok(())
}

/// Where the sentinel records how long a request has been WAITING on one reason, so the notice below survives
/// a restart and does not depend on one process staying alive.
pub(crate) fn held_dir() -> PathBuf {
    sentinel_dir().join("held")
}

fn held_path(key: &str) -> PathBuf {
    held_dir().join(key)
}

/// Since when `key` has been waiting for exactly this reason, and whether it has been told already.
///
/// A DIFFERENT reason is a different wait, so its clock starts again: the holder changed, and so did the fact an
/// operator has to read. An unreadable record is not a reason to stay silent - it restarts the clock, which is
/// the safe direction (a notice that comes late is better than one invented from a corrupt file).
pub(crate) fn waiting_since(key: &str, reason: &str, now: u64) -> (u64, bool) {
    let path = held_path(key);
    let previous: Option<Value> = std::fs::read(&path).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok());
    if let Some(previous) = previous {
        let same = previous.get("reason").and_then(Value::as_str) == Some(reason);
        let since = previous.get("since").and_then(Value::as_u64).unwrap_or(0);
        if same && since > 0 {
            return (since, previous.get("noticed").and_then(Value::as_bool).unwrap_or(false));
        }
    }
    let _ = std::fs::create_dir_all(held_dir());
    let _ = wa_operation::atomic_json(&path, &json!({"reason": reason, "since": now, "noticed": false}));
    (now, false)
}

/// One notice, once, when a request has waited `after_secs` on the same reason. `None` before that, `None` after
/// it has been made once, and `None` when the notice is turned off (`after_secs == 0`).
///
/// It is NOT a failure and it changes nothing about the request: the request keeps waiting. What it buys is that a
/// holder which never resolves is seen by an operator instead of only by the landing's timeout.
pub(crate) fn wait_notice(key: &str, reason: &str, now: u64, after_secs: u64) -> Option<String> {
    if after_secs == 0 {
        return None;
    }
    let (since, noticed) = waiting_since(key, reason, now);
    if noticed || now.saturating_sub(since) < after_secs {
        return None;
    }
    let _ = wa_operation::atomic_json(&held_path(key), &json!({"reason": reason, "since": since, "noticed": true}));
    Some(format!(
        "still waiting after {}s on the same holder, unchanged: {reason}. The request stays in the box; this is a notice, not a failure (wa-sentinel request withdraw <id> stops it)",
        now.saturating_sub(since)
    ))
}

/// The request stopped waiting (it ran, it failed, it was withdrawn): the next wait starts its own clock.
pub(crate) fn clear_wait_clock(key: &str) {
    let _ = std::fs::remove_file(held_path(key));
}

/// Where a request that failed at its bound waits for the next quiet moment.
pub(crate) fn requeue_dir() -> PathBuf {
    sentinel_dir().join("requeue")
}

/// THE RE-QUEUE FACT HAS ONE OWNER, AND IT IS NOT THE REQUEST (07/12, law 17).
///
/// MEASURED on avell, 07/12 14:20Z: a protocol deploy (--expected-sha) failed at its bound, came back into the box
/// the first quiet tick - and never ran. The requeue stamped "requeued"/"requeued_at" and a new "queued_at" INTO the
/// request, while deploy_protocol::validate holds that same request to the intent it first recorded and to a closed
/// list of fields: every tick answered intake-problem unknown_intent_field, status said "ready: the next watcher
/// tick runs it", and the log grew a line per tick until a person withdrew it. Two rules owned one request.
///
/// So the request that comes back IS the request that was asked, byte for byte, and "did it come back, and when" is
/// answered here, from a file beside the box: <sentinel>/requeued/<id>.json {"at": epoch}. The "once" rule and the
/// start of the second wait both read it. A request an OLDER sentinel stamped still answers by its own fields.
pub(crate) fn requeued_dir() -> PathBuf {
    sentinel_dir().join("requeued")
}

/// When this request went back into the box, or None because it never did. stem is the request id, with or without
/// its .json.
pub(crate) fn requeued_at(request: &Value, stem: &str) -> Option<u64> {
    let stem = stem.trim_end_matches(".json");
    let recorded = std::fs::read(requeued_dir().join(format!("{stem}.json"))).ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|value| value.get("at").and_then(Value::as_u64));
    recorded.or_else(|| {
        (request.get("requeued").and_then(Value::as_bool) == Some(true)).then(|| {
            request.get("requeued_at").and_then(Value::as_u64)
                .or_else(|| request.get("queued_at").and_then(Value::as_u64)).unwrap_or(0)
        })
    })
}

/// Put one parked request back in the box, unchanged, and record that it came back. name is its file name.
pub(crate) fn requeue_put_back(name: &str, request: &Value) -> Result<()> {
    std::fs::create_dir_all(requeued_dir())?;
    wa_operation::atomic_json(&requeued_dir().join(name), &json!({"at": now_epoch()}))?;
    wa_operation::atomic_json(&sentinel_dir().join("requests").join(name), request)?;
    Ok(())
}

/// Park a request that failed at its bound, so the first tick that finds this node quiet puts it back in the box.
///
/// MEASURED (23/11, the two landings this mission exists for): a deploy request failed at its bound because the
/// node was busy with the very workers the deploy had paused, and the landing that asked for it got nothing but a
/// `failed/` record - so the operator had to notice and ask again by hand. Once is the bound: the request that
/// comes back is recorded by `requeued_at`, and a second failure at its bound is terminal (it is not re-queued for ever).
pub(crate) fn schedule_requeue(request: &Value, key: &str, detail: &str) -> Result<()> {
    let dir = requeue_dir();
    std::fs::create_dir_all(&dir)?;
    let stored = json!({"request": request, "detail": detail, "at": now_epoch()});
    wa_operation::atomic_json(&dir.join(key), &stored)?;
    Ok(())
}

/// Was an installer spawned for this request (`done/<key>`)? Then it was answered, and nothing re-queues it.
pub(crate) fn answered_request(key: &str) -> bool {
    !key.is_empty() && sentinel_dir().join("done").join(key).is_file()
}

/// How many requests that failed at their bound are waiting for the next quiet moment.
pub(crate) fn requeue_pending() -> usize {
    std::fs::read_dir(requeue_dir()).map(|entries| entries.flatten().count()).unwrap_or(0)
}

/// Put the parked requests back in the box, once, the first time this node is quiet enough to run them.
///
/// "Quiet enough" is `hold_for`, the same predicate the dispatcher holds the request for - so a request that
/// comes back here would have run had it been written a moment ago. Nothing is replayed: the request is the same
/// request, unchanged (its second wait is measured from `requeued_at`), and the landing that asked for it is named in the audit
/// line. Returns how many went back.
pub(crate) fn replay_requeues() -> u32 {
    let dir = requeue_dir();
    let entries: Vec<PathBuf> = match std::fs::read_dir(&dir) {
        Ok(entries) => entries.filter_map(|entry| entry.ok().map(|e| e.path())).collect(),
        Err(_) => return 0,
    };
    let mut back = 0;
    for source in entries {
        let name = source.file_name().map(|name| name.to_string_lossy().to_string()).unwrap_or_default();
        if name.is_empty() {
            continue;
        }
        let stored: Value = match std::fs::read(&source).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()) {
            Some(stored) => stored,
            None => {
                audit("hold-bound-requeue-unreadable", &name, "the parked request could not be read; it stays parked");
                continue;
            }
        };
        let request = stored.get("request").cloned().unwrap_or(Value::Null);
        let verb = request.get("verb").and_then(Value::as_str).unwrap_or("").to_string();
        // AN ANSWERED REQUEST IS NEVER RE-QUEUED, WHOEVER PARKED IT (Fable 03/12, R7 ruling 1). `done/<name>` is the
        // record of an installer spawned for this request: it answered (refused, or installed). A parked copy of
        // it can only come from an older sentinel (one that parked an unobserved installer's request, as every
        // sentinel before this rule did) - and the sentinel that starts after an install is exactly the one that
        // inherits it. MEASURED in the avell update rehearsal 3 (run C1): that replay was an unasked redeploy of the
        // running commit, and it overwrote the kept rollback pair. So the parked copy is dropped, by name, before
        // anything asks whether the node is quiet.
        if answered_request(&name) {
            let _ = std::fs::remove_file(&source);
            let detail = "the request was answered (an installer was spawned for it, see done/), so the parked copy is dropped: an answered request is asked again only by the operator";
            audit("requeue-dropped-answered", &format!("{verb} {name}"), detail);
            say(&format!("{verb} {name} not re-queued: {detail}"));
            continue;
        }
        let up = node_is_up();
        if hold_for(&verb, node_activity(), || up).is_some() {
            continue; // still busy: the sidecar stays, and the next tick asks again
        }
        let target = sentinel_dir().join("requests").join(&name);
        if target.exists() {
            // A newer request already carries this name: it is the one that will run, and the parked copy has
            // nothing to add. Parking it for ever would re-announce it on every tick.
            let _ = std::fs::remove_file(&source);
            continue;
        }
        if !request.is_object() {
            audit("hold-bound-requeue-unreadable", &name, "the parked request holds no request object");
            continue;
        }
        if let Err(error) = requeue_put_back(&name, &request) {
            audit("hold-bound-requeue-failed", &name, &error.to_string());
            continue;
        }
        let _ = std::fs::remove_file(&source);
        let id = name.trim_end_matches(".json");
        let reason = request.get("reason").and_then(Value::as_str).unwrap_or("(no reason given)");
        let detail = format!("the node is quiet again: a request that failed at its bound went back into the box (the request's reason: {reason})");
        // The queue's record is what a reader sees ("queued N s ago"): it shows when the request came back. The
        // request itself, and the protocol's record of it, keep the intent's own queued_at.
        let mut shown = request.clone();
        shown["queued_at"] = json!(now_epoch());
        queue::observe(&shown, id, "queued", "requeued", &detail);
        if let Err(error) = deploy_protocol::record(&request, id, "queued", &detail) {
            audit("protocol-record-failed", id, &error.to_string());
        }
        audit("hold-bound-requeued", &format!("{verb} {name}"), &detail);
        say(&format!("{verb} re-queued: {detail}"));
        back += 1;
    }
    back
}

/// The held line's words, with THE bound the hold is enforced by (`hold_bound_secs`, the one the request loop
/// compares `waited` with). It printed the installer's idle bound (`WA_DEPLOY_IDLE_BOUND`, 1800 s) while the hold
/// passed over paused sessions at 180 s (deploy-bound-number, 22/11): one number on screen, another enforced.
fn hold_line(why: &str, bound: u64) -> String {
    if bound == 0 {
        return format!("{why} (waiting for idle; running turns pause at their next step, no bound: WA_DEPLOY_HOLD_BOUND=0)");
    }
    format!("{why} (waiting for idle; running turns pause at their next step, bound {bound}s)")
}

fn announce_hold(held: &mut Held, key: &str, verb: &str, why: &str, asked: &str) {
    let why = hold_line(why, hold_bound_secs());
    if let Ok(bytes) = std::fs::read(sentinel_dir().join("requests").join(key)) {
        if let Ok(request) = serde_json::from_slice::<Value>(&bytes) {
            if let Err(error) = deploy_protocol::record(&request, key.trim_end_matches(".json"), "held", &why) {
                audit("protocol-record-failed", key, &error.to_string());
            }
            // The hold is the state an operator most needs to see: the request exists, nothing is wrong with
            // it, and it is waiting for a named reason. It is written every time the reason changes, which is
            // exactly when `status` would otherwise still show the previous reason.
            queue::observe(&request, key.trim_end_matches(".json"), "waiting_for_idle", "held", &why);
        }
    }
    if let Some(line) = held.announcement(key, verb, &why, asked) {
        audit("maintenance-deferred", &format!("{verb} {key}"), &line);
        say(&format!("{line} - retried next tick"));
    }
}

fn process_requests(background: bool, held: &mut Held) -> Result<u32> {
    // BEFORE the box is read: a request that failed at its bound goes back in here, once, on the first tick that
    // finds the node quiet enough to run it - and is then picked up by this very call.
    let requeued = replay_requeues();
    if requeued > 0 {
        say(&format!("re-queued {requeued} request(s) that failed at their bound: the node is quiet enough now"));
    }
    let dir = sentinel_dir().join("requests");
    let mut handled = 0;
    let mut entries: Vec<PathBuf> = std::fs::read_dir(&dir)
        .with_context(|| format!("read {}", dir.display()))?
        .filter_map(|entry| entry.ok().map(|e| e.path()))
        .filter(|path| path.extension().map(|e| e == "json").unwrap_or(false))
        .collect();
    // Oldest first: a queue that runs backwards is a queue nobody can reason about.
    entries.sort();
    // Intake ALL identities before any dispatch health call. No effect is admitted here.
    for path in &entries {
        let id=path.file_stem().and_then(|s|s.to_str()).unwrap_or("");
        match std::fs::read(path).and_then(|b|serde_json::from_slice::<Value>(&b).map_err(std::io::Error::other)) {
            Ok(request) => { if let Err(error)=deploy_protocol::intake(&request,id) { audit("intake-problem",id,&error.to_string()); }
                // Observed, not yet performed. A request that is superseded, held or rejected below keeps
                // this record and gains the reason; none of those states are silent.
                queue::ensure_queued(&request,id); },
            Err(error) => { audit("intake-malformed",id,&error.to_string());
                queue::observe(&json!({"verb":"(unreadable)","queued_at":now_epoch()}),id,"failed","malformed",
                    &format!("request file could not be read: {error}"));
                let target=sentinel_dir().join("intake-problems");std::fs::create_dir_all(&target)?;
                let nonce=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos();
                wa_operation::atomic_json(&target.join(format!("malformed-{}-{nonce}.json",std::process::id())),&json!({"path":path,"raw_bytes":std::fs::read(path).ok(),"detail":error.to_string(),"at":now_epoch()}))?;
            }
        }
    }
    for path in entries {
        use std::sync::atomic::Ordering;
        if background && (stop_path().exists() || service_stopping()) {break;}
        let preview:Value=std::fs::read(&path).ok().and_then(|b|serde_json::from_slice(&b).ok()).unwrap_or(Value::Null);
        let reserved_id=path.file_stem().and_then(|s|s.to_str()).unwrap_or("");
        if deploy_protocol::reserved(reserved_id) {
            if deploy_protocol::intake(&preview,reserved_id).is_err() {
                continue; // reserved identity cannot downgrade into any legacy verb
            }
        }
        let verb=preview["verb"].as_str().unwrap_or("");
        // One key per request file, so the announcement below is made once per request and not once per
        // tick - the watcher ticks every 200ms, and a line per tick would bury the log it exists to make
        // readable.
        let key=path.file_name().unwrap_or_default().to_string_lossy().to_string();
        let asked=preview["reason"].as_str().unwrap_or("(no reason given)");
        // A wake parked by the hourly budget is not work yet, and the watcher ticks every 200ms: without
        // this skip each tick re-claimed the request, ran `wake`, and wrote another `wake-deferred` line.
        if let Some(until) = deferred_until(key.trim_end_matches(".json")) {
            if until > now_epoch() {
                continue;
            }
            clear_deferral(key.trim_end_matches(".json"));
        }
        // The retired installer is not replayed. Historical upgrade request files are retained exactly
        // where they are and held by name: no claim, no install, no rewrite, and the reason is visible in
        // the queue and the log. Deploy is the only installer.
        if verb=="upgrade" {
            announce_hold(held,&key,verb,
                "upgrade_disabled_use_deploy: `upgrade` is retired; request deploy with an exact source SHA",
                asked);
            continue;
        }
        let protocol_id = key.trim_end_matches(".json");
        if preview.get("expected_sha").is_some() {
            if let Err(error)=deploy_protocol::intake(&preview,protocol_id) { audit("intake-problem",protocol_id,&error.to_string());continue; }
            // A not-ready protocol must be visible: a bare `continue` left the request looking merely
            // queued, with no reason an operator could act on.
            if !deploy_protocol::ready() {
                let why=deploy_protocol::not_ready_reason()
                    .unwrap_or_else(|| "deploy_protocol_not_ready: readiness refused without a detail".to_string());
                announce_hold(held,&key,verb,&why,asked);
                continue;
            }
        }
        if let Err(error) = deploy_protocol::validate(&preview, protocol_id) {
            deploy_protocol::record(&preview, protocol_id, "rejected", &error.to_string())?;
            queue::observe(&preview, protocol_id, "failed", "rejected", &error.to_string());
            let claim = sentinel_dir().join("claimed").join(&key);
            if claim_request(&path, &claim)? {
                let target = sentinel_dir().join("failed").join(&key);
                wa_operation::atomic_json(&target, &json!({"request":preview,"ok":false,"detail":error.to_string(),"at":now_epoch()}))?;
                std::fs::remove_file(claim)?;
            }
            continue;
        }
        deploy_protocol::record(&preview, protocol_id, "accepted", "watcher observed request; installation not complete")?;
        queue::ensure_queued(&preview, protocol_id);
        let capacity=if verb=="recover" {5}else{4};
        if background && REQUEST_ACTIVE.load(Ordering::Acquire)>=capacity {
            announce_hold(held,&key,verb,"the watcher is at its request capacity",asked);
            continue;
        }
        let management=is_management_verb(verb);
        if management && MAINTENANCE_ACTIVE.load(Ordering::Acquire) {
            announce_hold(held,&key,verb,"another maintenance verb is already running",asked);
            continue;
        }
        // Maintenance stays queued; observing it never monopolizes the recovery/control loop. The hold is
        // announced with its reason instead of being silent, and the request is still retried next tick.
        // THE IDLE CHECK OF THIS REQUEST (factory-boring item 19): the requesting session's own operations are not
        // counted (holders::without_requester), and a busy node names who holds it in the hold line itself.
        let requester = preview.get("session").and_then(Value::as_str).unwrap_or("").to_string();
        let seen = health().map(|body| holders::without_requester(&body, &requester));
        let activity = seen.as_ref().and_then(|(body, _)| activity_of(body));
        // Said once it made the difference (the request is about to run), never on every held tick.
        if let Some((_, discounted)) = &seen {
            if !discounted.is_empty() && activity == Some(true) {
                audit("hold-requester-operations-discounted", &format!("{verb} {key}"),
                    &format!("not counted: operation(s) {} of the requesting session {requester}", discounted.join(", ")));
            }
        }
        let holders_now = seen.as_ref().map(|(body, _)| holders::holders_from(body)).unwrap_or_default();
        if let Some(why)=hold_for(verb,activity,node_is_up) {
            let why_named = if activity == Some(false) { format!("{why}; held by: {}", holders::named(&holders_now)) } else { why.to_string() };
            let why = why_named.as_str();
            // THE BOUND (22/11, sharpened 23/11). Held is not the same as stuck: the request may proceed once
            // it has waited its bound AND every holder of the node is one the install cannot hurt - a session
            // that recorded a pause for this request (lua/core/deploy_pause.lua writes that record at the moment
            // it pauses), or a CHILD COMPLETION, which starts after the install. A holder still working, or a
            // named turn admitted and not started, is reported by name and NOT passed over - stopping a node
            // under a working turn is the failure the pause exists to avoid. A holder the snapshot does not
            // name fails nothing: the request keeps waiting (holders::bound_verdict).
            let asked_at = request_queued_at(&preview, protocol_id);
            let waited = now_epoch().saturating_sub(asked_at);
            let bound = hold_bound_secs();
            // `WA_DEPLOY_HOLD_BOUND=0` is the documented operator choice of an unbounded wait; it is bounded by
            // nothing and now really is, rather than reading as "past the 0s bound" on every tick.
            if bound > 0 && waited >= bound {
                let holders = holders_now.clone();
                match holders::bound_verdict(waited, bound, &holders, |session| paused_since(session, asked_at).is_some()) {
                    holders::Verdict::Proceed => {
                        // A CHILD COMPLETION IS PASSED OVER WITH THE PAUSED SESSIONS (23/11): it is the
                        // notification a settled child is owed, and it starts after the install - while a request
                        // waits the node refuses to start it, so it waits for the install and never the reverse.
                        let line = format!("{verb} proceeding: held {waited}s, past the {bound}s bound, and none of the {} holder(s) of the node can be hurt by it (each has paused for this request, or is a child completion that starts after the install)", holders.len());
                        audit("hold-bound-passed", &format!("{verb} {key}"), &line);
                        say(&line);
                    }
                    holders::Verdict::Wait(still) => {
                        // NOT A FAILURE, AND NOT A PASS (23/11). MEASURED: the requests for 7865a08e and e9a42d20
                        // failed at this bound against a holder the node did not name - "the node reports itself
                        // busy and names no holder" - which proves neither that a turn is running nor that one
                        // paused. The request keeps waiting and the line names what is missing; an operator reads
                        // it, and `wa-sentinel request withdraw` is the way out.
                        let reason = format!("{why}; {still}");
                        announce_hold(held,&key,verb,&reason,asked);
                        // AND, ONCE, IF IT NEVER RESOLVES: fifteen minutes on the same holder says so out loud,
                        // because a Wait has no bound and nothing else would ever end the silence (Fable's review,
                        // 23/11 ~17:10Z). The clock lives in a file, so `once` and a long-running watcher agree.
                        if let Some(notice) = wait_notice(&key, &reason, now_epoch(), hold_notice_secs()) {
                            audit("hold-wait-notice", &format!("{verb} {key}"), &notice);
                            say(&notice);
                        }
                        continue;
                    }
                    holders::Verdict::Fail(still) => {
                        // Past the bound with every blocker NAMED: the answer is a named failure, not another
                        // announcement. It is re-queued once for the next quiet moment (fail_held_request).
                        fail_held_request(&preview, protocol_id, &path, &format!("{why}; {still}"))?;
                        held.settled(&key);
                        continue;
                    }
                }
            } else {
                announce_hold(held,&key,verb,why,asked);
                continue;
            }
        }
        held.settled(&key);
        clear_wait_clock(&key);
        // Claim before working, not after. This used to read the request, do the work, and only then
        // remove the file - so a second runner (the watcher and a stray `once`, which is exactly what
        // happened) could pick up the same file while the first was still inside it, and run the
        // same maintenance verb twice. Two installer lines appeared in the log for one request, and only
        // the request record showed it had been performed once. The rename is the claim: it is atomic, so
        // whichever runner calls it first owns the file, and the other sees it gone.
        let claim = sentinel_dir().join("claimed").join(path.file_name().unwrap_or_default());
        if !claim_request(&path, &claim)? {
            // Someone else got it, or it vanished. Either way it is not this runner's to perform.
            continue;
        }
        let text = std::fs::read_to_string(&claim).unwrap_or_default();
        let request: Value = match serde_json::from_str(&text) {
            Ok(value) => value,
            Err(error) => {
                audit("bad-request", &claim.display().to_string(), &error.to_string());
                queue::observe(&json!({"verb":"(unreadable)","queued_at":now_epoch()}),
                    claim.file_stem().and_then(|s|s.to_str()).unwrap_or(""), "failed", "malformed",
                    &format!("claimed request could not be read: {error}"));
                let _ = std::fs::rename(&claim, sentinel_dir().join("failed").join(claim.file_name().unwrap_or_default()));
                continue;
            }
        };
        if request.get("expected_sha").is_some() || deploy_protocol::reserved(claim.file_stem().and_then(|s|s.to_str()).unwrap_or("")) {
            let id=claim.file_stem().and_then(|s|s.to_str()).unwrap_or("");
            if let Err(error)=deploy_protocol::validate(&request,id) {
                let _=deploy_protocol::intake(&request,id);
                audit("claimed-protocol-held",id,&error.to_string());
                continue;
            }
        }
        // Claimed means this runner owns the effect from here on. The record says so before the first step,
        // so a request that hangs or kills the watcher is visible as "running", never as "queued".
        let claimed_id = claim.file_stem().and_then(|s|s.to_str()).unwrap_or("");
        queue::observe(&request, claimed_id, "running", "claimed", &format!("performing {}", request["verb"].as_str().unwrap_or("request")));
        if background {
            REQUEST_ACTIVE.fetch_add(1,Ordering::AcqRel);
            if management {MAINTENANCE_ACTIVE.store(true,Ordering::Release);}
            std::thread::spawn(move|| {
                finish_request(&claim,&request);
                if management {MAINTENANCE_ACTIVE.store(false,Ordering::Release);}
                REQUEST_ACTIVE.fetch_sub(1,Ordering::AcqRel);
            });
        } else {finish_request(&claim,&request);}
        handled += 1;
    }
    Ok(handled)
}

/// Write a request into the box. This is the agent's whole interface: it never stops the node itself,
/// it asks, and the request survives whatever happens to the writer next.
fn deploy_requests_in(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut found = Vec::new();
    for entry in std::fs::read_dir(dir).with_context(|| format!("read {}", dir.display()))? {
        let entry = entry?;
        let path = entry.path();
        if path.extension().and_then(|value| value.to_str()) != Some("json") { continue; }
        let bytes=std::fs::read(&path).with_context(||format!("unknown_inventory: unreadable {}",path.display()))?;
        let request:Value=serde_json::from_slice(&bytes).with_context(||format!("unknown_inventory: malformed {}",path.display()))?;
        if !request.is_object() || request["verb"].as_str().is_none() {bail!("unknown_inventory: missing request verb in {}",path.display());}
        if request["verb"] == "deploy" { found.push(path); }
    }
    found.sort();
    Ok(found)
}

/// The verbs `request` accepts - the same set `perform` knows how to carry out. It lives here, next to the
/// parser, because `request` is what must refuse a verb it does not recognise: a request file whose only
/// possible outcome is `unknown verb` is durable state created by a question.
const REQUEST_VERBS: [&str; 7] = ["restart", "recover", "wake", "deploy", "run", "spell", "stop"];

fn print_request_help() {
    println!("wa-sentinel request <verb> [options]");
    println!();
    for verb in REQUEST_VERBS {
        println!("  {verb}");
    }
    println!();
    println!("  --reason <text>                  why, recorded in the audit log");
    println!("  --session <id> --prompt <text>   wake that session when the request is done (deploy, run, wake)");
    println!("  --expected-sha <full SHA>        deploy protocol: exact published canonical main source");
    println!("  --owner <user_id>                deploy protocol: the owner /session/owner proves for --session");
    println!("  --script <path>                  the allow-listed script to run (run)");
    println!("  --file <path>                    the exported spell plan (spell)");
    println!("  --if-no-pending                  deploy only: write nothing when a deploy request is already queued");
    println!("  --force                          deploy only: override a pin/downgrade refusal; needs --reason <text>");
    println!();
    println!();
    println!("  withdraw <id> [--reason <text>]  take a queued or held request out of the queue (a claimed one is refused:");
    println!("                                   the watcher is performing it). `status` prints each waiting id.");
    println!();
    println!("`upgrade` is retired: deploy is the only installer, and `request upgrade` is refused by name.");
    println!("Nothing is written for a verb this list does not name, and `request --help` writes nothing at all.");
}

fn request(args: &[String]) -> Result<()> {
    if std::env::var("WASM_AGENT_PROVENANCE").as_deref()==Ok("child") {
        bail!("sentinel_coordinator_only: workers may implement/merge/report, never request supervisor effects");
    }
    let verb = args.first().cloned().unwrap_or_default();
    // A question is not a request. `--help` (and `-h`) used to be read as a *verb*, so
    // `wa-sentinel request --help` wrote a real request file with `verb: "--help"`, which the worker then
    // moved to `<sentinel>/failed/` as `unknown verb "--help"` (measured 2026-10-02:
    // `~\.wasm-agent\sentinel\failed\1790963011384686000-16480-00000000000000000000.json`). Asking what a
    // command does must not create durable state.
    if verb.is_empty() || verb == "help" || verb == "--help" || verb == "-h" {
        print_request_help();
        return Ok(());
    }
    // The retired installer is refused by its own name, before any file exists. `unknown request verb`
    // would hide the migration: the caller must know the replacement, not just that the word is gone.
    if verb == "upgrade" {
        bail!("upgrade_disabled_use_deploy: `upgrade` is retired; deploy is the only installer. Request deploy --expected-sha <full main SHA> --owner <owner> --session <session>");
    }
    // `withdraw` takes the *id* of a request that already exists, so it is parsed here and not by the
    // drop-box parser below: it writes no request file, it moves one out of the queue. It is handled before
    // the verb list because that list is "what may be written", and withdrawing writes nothing.
    if verb == "withdraw" {
        let mut id: Option<String> = None;
        let mut reason = "no reason given".to_string();
        let mut index = 1;
        while index < args.len() {
            if args[index] == "--reason" {
                reason = args.get(index + 1).filter(|value| !value.starts_with("--"))
                    .context("withdraw --reason needs a value; nothing was withdrawn")?.clone();
                index += 2;
                continue;
            }
            if args[index].starts_with("--") {
                bail!("unknown withdraw option {}; nothing was withdrawn (the form is: request withdraw <id> [--reason TEXT])", args[index]);
            }
            if id.is_some() { bail!("withdraw takes one request id; nothing was withdrawn"); }
            id = Some(args[index].clone());
            index += 1;
        }
        let id = id.context("withdraw needs the id of the request: wa-sentinel request withdraw <id> [--reason TEXT] - the ids are the ones wa-sentinel status prints; nothing was withdrawn")?;
        say(&withdraw_request(&id, &reason)?);
        return Ok(());
    }
    // ... and neither is a verb this sentinel cannot perform. Refused HERE, by name, before any file
    // exists: a `failed` record is evidence about an effect that was attempted, and no effect is attempted
    // for a word the parser did not understand.
    if !REQUEST_VERBS.contains(&verb.as_str()) {
        bail!(
            "unknown request verb {verb:?}; no request was written. The verbs are: {}",
            REQUEST_VERBS.join(", ")
        );
    }
    let mut dedupe_deploy=false;
    let mut fields = serde_json::Map::new();
    fields.insert("verb".into(), json!(verb));
    let mut index = 1;
    while index < args.len() {
        if args[index]=="--if-no-pending" {dedupe_deploy=true;index+=1;continue;}
        // A flag, not a value: `--force` says "override the pin/downgrade refusal", and it is only meaningful
        // for the installer. Refused for every other verb, before any file exists.
        if args[index]=="--force" {
            if verb!="deploy" {bail!("--force is supported only for deploy; no request written");}
            if fields.contains_key("force") {bail!("duplicate request option; no request written");}
            fields.insert("force".into(), json!(true));
            index+=1;continue;
        }
        if !args[index].starts_with("--") { bail!("request option must start with --; no request written"); }
        let key = args[index].trim_start_matches("--").to_string();
        if !["reason","session","owner","prompt","script","file","expected-sha"].contains(&key.as_str()) {
            bail!("unknown request option {}; no request written",args[index]);
        }
        if fields.contains_key(&key) { bail!("duplicate request option; no request written"); }
        let value = args.get(index + 1).filter(|v| !v.starts_with("--")).cloned().context("request option needs a value")?;
        fields.insert(key, json!(value));
        index += 2;
    }
    // THE OWNER IS CHECKED AT THE DOOR (06/12): the protocol proves it against /session/owner, and a request
    // whose --owner disagrees is admitted, spawned and then refused - with the reason only inside state.json.
    // A nested helper so it sits where it is used: the node's own listing needs no secret, and a writer that
    // cannot see this node is never refused on a guess.
    fn recorded_session_owner(session:&str) -> Option<String> {
        let agent:ureq::Agent=ureq::Agent::config_builder().http_status_as_error(false)
            .timeout_global(Some(Duration::from_secs(3))).build().into();
        let body:String=agent.get(&format!("http://127.0.0.1:{}/sessions",node_port())).call().ok()?
            .into_body().read_to_string().ok()?;
        let listing:Value=serde_json::from_str(&body).ok()?;
        listing["sessions"].as_array()?.iter()
            .find(|entry| entry["id"].as_str()==Some(session))?["user_id"].as_str()
            .filter(|owner| !owner.is_empty()).map(str::to_owned)
    }
    if verb=="deploy" {
        if let (Some(owner),Some(session))=(fields.get("owner").and_then(Value::as_str),fields.get("session").and_then(Value::as_str)) {
            if let Some(recorded)=recorded_session_owner(session) {
                if recorded!=owner {
                    bail!("owner_mismatch: this node records session {session} as owned by {recorded:?}; write --owner {recorded} (the deploy protocol proves the owner against /session/owner, so this request would be queued and then refused); no request written");
                }
            }
        }
    }
    if verb=="run"{validate_run_continuation(&Value::Object(fields.clone()))?;}
    // THE FORCE NEEDS ITS REASON, at the door: a request file whose only possible outcome is "refused for want of
    // a reason" is durable state created by a question (round-3 item 5).
    if fields.get("force").and_then(Value::as_bool)==Some(true) && verb!="deploy" {
        bail!("force_is_deploy_only: --force belongs to deploy, and this request asks for {verb:?}; no request was written.");
    }
    if fields.get("force").and_then(Value::as_bool)==Some(true)
        && fields.get("reason").and_then(Value::as_str).map(|text| text.trim().is_empty()).unwrap_or(true) {
        bail!("override_reason_required: --force overrides a refusal that exists to protect what is running or where the node was put on purpose, and an override nobody can read later is not a decision anyone can review. Say why: --force --reason <text>. No request was written.");
    }
    if fields.get("force").and_then(Value::as_bool)==Some(true) && fields.contains_key("expected-sha") {
        bail!("forced_protocol_deploy_refused: the exact-source deploy protocol has no force: it installs the published canonical main and nothing else. No request was written.");
    }
    // An installer cannot be run through the `run` door and still be reported. `run` settles the *script's*
    // own exit under a 302s supervised operation, while `deploy.sh` replaces the node - and the watcher -
    // from inside it, so its exit is not its result and the operation can be stopped by the swap it performs.
    // Measured 2026-11-10 07:14:07: this door was used for exactly that, with no session, and the request
    // was refused into `sentinel/failed/` where the session that was waiting for it could not read it.
    // Refused here, before any file exists, naming the door that does report.
    if verb=="run" {
        if let Some(script)=fields.get("script").and_then(Value::as_str) {
            if installer_script(script) {
                bail!("installer_run_refused: {script} is a deploy script, and `run` cannot report a deploy - it replaces the node (and this watcher) while the run is still going. Queue it with: request deploy --session <id> --prompt <text> [--reason <why>] --if-no-pending; the sentinel then reports success, failure or silence into that session. Nothing was written.");
            }
        }
    }
    let _lifecycle_lock=if dedupe_deploy {
        let file=open_lock(&start_lock_path())?;
        file.try_lock().map_err(|e|anyhow::anyhow!("lifecycle change in progress; no request written: {e}"))?;
        Some(file)
    } else {None};
    let _queue_lock=queue_lock()?;
    if dedupe_deploy {
        if verb!="deploy" {bail!("--if-no-pending is supported only for deploy");}
        if stop_path().exists() {bail!("sentinel intentionally stopped; no request written");}
        if watcher_state()?!=WatcherState::Running {bail!("no verified watcher lifetime lock; no request written");}
        let mut pending=Vec::new();
        for folder in ["requests","claimed"] {
            pending.extend(deploy_requests_in(&sentinel_dir().join(folder))?);
        }
        if let Some(existing)=pending.first() {
            say(&format!("existing deploy request: {}",existing.display()));
            say("no duplicate request was written");return Ok(());
        }
    }
    static REQUEST_SEQUENCE:std::sync::atomic::AtomicU64=std::sync::atomic::AtomicU64::new(0);
    let nonce=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos();
    let stamp = format!("{nonce}-{}-{:020}",std::process::id(),REQUEST_SEQUENCE.fetch_add(1,std::sync::atomic::Ordering::Relaxed));
    for folder in ["requests","claimed","done","failed"] {
        if sentinel_dir().join(folder).join(format!("{stamp}.json")).exists() {bail!("request identity collision; existing evidence preserved");}
    }
    // When it was queued, recorded for every request; and for a deploy, the commit it is asking to install.
    // Both are written here rather than re-derived later: main moves, and a request that cannot say what it
    // was written to install turns a later `status` into a guess.
    fields.insert("queued_at".into(), json!(now_epoch()));
    let mut recorded_commit: Option<String> = None;
    if verb == "deploy" && !fields.contains_key("expected-sha") {
        match deploy_protocol::target_commit() {
            Some(commit) => { fields.insert("target_commit".into(), json!(commit.clone())); recorded_commit = Some(commit); }
            None => say("no target commit recorded: the commit a deploy of the deploy tree would install could not be read"),
        }
    }
    if let Some(sha) = fields.remove("expected-sha") {
        fields.insert("expected_sha".into(), sha);
        fields.insert("id".into(), json!(stamp));
        deploy_protocol::validate(&Value::Object(fields.clone()), &stamp)?;
    }
    // Every deploy names itself in its own request file, on both doors. Without this the legacy door handed the
    // installer no request id at all, and the chain that reports a deploy was dead from that link on. Measured
    // live 2026-11-10 12:38: the deploy succeeded, `deploy-result.json` recorded `request_id: ""`, the sentinel
    // never learned the installer's pid (`started_at` stayed null so the notice could not say whether it was
    // still running), and the session's report fell through to the 900s watchdog instead of arriving with the
    // installer's own verdict. The record id and the request id are the same string on purpose: it is how a
    // result file, a queue step and a ledger record are known to be about one deploy.
    if verb == "deploy" && !fields.contains_key("id") {
        fields.insert("id".into(), json!(stamp));
    }
    let path = sentinel_dir().join("requests").join(format!("{stamp}.json"));
    // Read the reason before the map is moved into the file: the audit line is written from the same
    // request, and a supervisor's log must not depend on the order of two statements.
    let reason = fields.get("reason").and_then(Value::as_str).unwrap_or("(no reason given)").to_string();
    if fields.contains_key("expected_sha") {
        let dir = sentinel_dir().join("deploy-protocol").join(&stamp);
        std::fs::create_dir_all(&dir)?;
        wa_operation::atomic_json(&dir.join("intent.json"), &Value::Object(fields.clone()))?;
    }
    // The durable half of "a deploy you asked for reports back": written before the request file, so a crash
    // between the two leaves a record the watchdog can settle instead of a deploy nobody can be told about.
    // Only the legacy door: a protocol deploy opens its own return engine, and two owners would be two
    // notices.
    let records_outcome = verb == "deploy" && !fields.contains_key("expected_sha");
    if records_outcome {
        if let Err(error) = deploy_outcome::open(&stamp, &Value::Object(fields.clone())) {
            bail!("no deploy was requested: its outcome record could not be written ({error:#})");
        }
        if fields.get("session").and_then(Value::as_str).unwrap_or("").is_empty() {
            // Say it where the caller reads it, not only in `status` days later: a deploy with no session has
            // no destination for a report, and that is the exact state the 07:09 deploy was written in.
            //
            // One door asks for exactly this form on purpose: a remote update (`wa update <node>`,
            // docs/REMOTE-UPDATE.md) carries no `--session`, because the session that asked lives on
            // another node and a peer below it may not wake it. That case is not silent - it reports
            // through the asking node's own record - so the warning says which absence it is about
            // instead of implying that nothing can ever reach anyone.
            say("WARNING no --session was given: this deploy will install, and no notice can reach any session on this node - nothing can report back into an empty address (a remote update from another node is not that case: it reports through the asking node's own record, docs/REMOTE-UPDATE.md)");
        }
    }
    if let Err(error) = wa_operation::atomic_json(&path,&Value::Object(fields.clone()))
        .with_context(|| format!("write {}", path.display()))
    {
        // Nothing will run, and the record must not sit pending for a watchdog to call it silent later.
        if records_outcome {
            let _ = deploy_outcome::settle(&stamp, "failure", &format!("the request file could not be written: {error:#}"));
        }
        return Err(error);
    }
    // The request is now durable. Record the same fact where the queue is observable, before any watcher
    // tick: "I wrote it" and "it is queued" must not be separated by an unreadable gap.
    queue::ensure_queued(&Value::Object(fields), &stamp);
    audit("request", &verb, &reason);
    say(&format!("requested {verb}: {}", path.display()));
    say("the sentinel performs it - it is the only thing that stops or starts this node");
    if let Some(commit) = &recorded_commit {
        // The commit is a fact about this request, not about main: main may move before it runs.
        say(&format!("target commit {commit} recorded (what a deploy now would install; a later move of main does not change this request)"));
    }
    // What the queue implies, at the moment of writing. A verb that replaces the node runs only when the node
    // is idle - and the turn writing the request is exactly what makes the node busy, so continuing it is how
    // a deploy starves behind its own author. Measured: three deploys in one day, each reported as "queued"
    // and understood as "deployed".
    if waits_for_idle(&verb) {
        // THE WORDS ARE FACTS FOR WHOEVER ASKED (Victor 07/12: "all doors should be nice to your reasoning"). They
        // said "END THE TURN HERE" and "next turn" to every caller, so a session whose turn runs in its own CLI
        // (which holds nothing) read an order that was not about it, and passed it on to the operator.
        say("it replaces the node, so it runs when the node is idle; queued is not installed");
        say(&format!("who holds it: only a turn the NODE is running (wa-sentinel status names each holder); the wait is bounded at {}s, then the request fails by name and comes back once when the node is quiet", hold_bound_secs()));
        if verb == "deploy" {
            say("next: wa factory deploy   (reads this request and the install record; it asks for nothing twice)");
        } else {
            say("next: wa-sentinel status   (the request, its holder and its outcome)");
        }
    } else {
        say("it does not wait for an idle node: the watcher performs it on its next tick");
    }
    Ok(())
}

// ---------------------------------------------------------------- triggers
//
// The other half of the idea: not only "restart this for me" but "wake me when this happens".
//
// A trigger is a rule in `<config>/sentinel/triggers.json`:
//
//   [
//     { "kind": "file",     "path": "C:/Users/me/Downloads", "pattern": ".png",
//       "session": "<id>", "prompt": "a new file appeared: {name}", "reason": "download watcher" },
//     { "kind": "health",   "when": "down", "verb": "restart", "reason": "the node fell over" },
//     { "kind": "schedule", "every_seconds": 21600, "session": "<id>",
//       "prompt": "summarise what happened in the ledger since the last check", "reason": "6h summary" }
//   ]
//
// The shapes are deliberately few and the verbs are the same fixed list as everywhere else: a trigger
// decides *when*, never *what*. `{name}`, `{path}` and `{event}` are substituted into the prompt, so the
// model is told what happened rather than asked to guess.
//
// Every firing goes through the same budget as a manual wake. An event storm must not be able to spend
// money quietly - that is the one thing here that costs anything.
#[derive(Default)]
struct TriggerState {
    seen: std::collections::HashSet<String>,
    fired: std::collections::HashMap<String, Instant>,
    node_was_up: bool,
    primed: bool,
}

fn triggers_path() -> PathBuf {
    sentinel_dir().join("triggers.json")
}

fn load_triggers() -> Vec<Value> {
    let Ok(text) = std::fs::read_to_string(triggers_path()) else { return Vec::new() };
    match serde_json::from_str::<Value>(&text) {
        Ok(Value::Array(list)) => list,
        Ok(_) => {
            audit("triggers-bad", &triggers_path().display().to_string(), "expected a JSON array");
            Vec::new()
        }
        Err(error) => {
            audit("triggers-bad", &triggers_path().display().to_string(), &error.to_string());
            Vec::new()
        }
    }
}

/// Fire a trigger: the same verbs as a request, so a trigger cannot do anything an operator could not.
fn fire(trigger: &Value, event: &str) {
    let mut request = trigger.clone();
    let object = request.as_object_mut().unwrap();
    object.remove("kind");
    object.remove("path");
    object.remove("pattern");
    object.remove("every_seconds");
    object.remove("when");
    object.insert("verb".into(), object.get("verb").cloned().unwrap_or(json!("wake")));
    let name = Path::new(event).file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    let substitute = |value: &str| {
        value.replace("{name}", &name).replace("{path}", event).replace("{event}", event)
    };
    for key in ["prompt", "reason"] {
        if let Some(text) = object.get(key).and_then(Value::as_str) {
            let replaced = substitute(text);
            object.insert(key.into(), json!(replaced));
        }
    }
    let reason = object.get("reason").and_then(Value::as_str).unwrap_or("a trigger fired").to_string();
    // The same door as `request`, closed here too. A trigger decides *when*, never *what*, and its verbs are
    // the same fixed list - but a verb this sentinel cannot perform used to be written into a real request
    // anyway, so a typo in `triggers.json` produced durable state whose only outcome was the worker's
    // `unknown verb` refusal: the defect this delivery reproduced and fixed at the command line, one file
    // over (the reviewer's `trigger-verb-parity` finding). The trigger is now refused by name, the audit line
    // is the only trace, and the trigger stays in the file - visible and fixable - instead of firing into a
    // request that cannot be performed.
    let verb = object.get("verb").and_then(Value::as_str).unwrap_or("");
    if !REQUEST_VERBS.contains(&verb) {
        audit(
            "triggers-bad-verb",
            event,
            &format!(
                "unknown verb {verb:?}; no request was written. The verbs are: {}",
                REQUEST_VERBS.join(", ")
            ),
        );
        return;
    }
    audit("trigger", &format!("{event}"), &reason);
    let stamp=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos();
    let path=sentinel_dir().join("requests").join(format!("{stamp}-trigger.json"));
    if let Err(error)=wa_operation::atomic_json(&path,&request) {audit("trigger-error",event,&error.to_string());}
}

fn check_triggers(state: &mut TriggerState) {
    let triggers = load_triggers();
    if triggers.is_empty() {
        return;
    }
    let up = node_is_up();
    // The first pass only records the state: a sentinel started while the node is down must not decide
    // that the node *just* went down, and a directory full of old files must not fire once per file.
    let first = !state.primed;
    state.primed = true;
    for (index, trigger) in triggers.iter().enumerate() {
        let kind = trigger.get("kind").and_then(Value::as_str).unwrap_or("");
        match kind {
            "file" => {
                let path = trigger.get("path").and_then(Value::as_str).unwrap_or("");
                if path.is_empty() {
                    continue;
                }
                let pattern = trigger.get("pattern").and_then(Value::as_str).unwrap_or("");
                let entries = match std::fs::read_dir(path) {
                    Ok(entries) => entries,
                    // Say it, loudly. A POSIX path handed to this Windows process watched nothing at all
                    // and the only symptom was a trigger that never fired - which looks exactly like a
                    // trigger that is working and simply has not matched yet.
                    Err(error) => {
                        audit("trigger-unreadable", path, &error.to_string());
                        continue;
                    }
                };
                for entry in entries.flatten() {
                    let file = entry.path();
                    if !file.is_file() {
                        continue;
                    }
                    let name = file.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
                    if !pattern.is_empty() && !name.contains(pattern) {
                        continue;
                    }
                    let key = format!("{index}:{}", file.display());
                    if state.seen.contains(&key) {
                        continue;
                    }
                    state.seen.insert(key);
                    if first {
                        continue;
                    }
                    fire(trigger, &file.display().to_string());
                }
            }
            "health" => {
                let want = trigger.get("when").and_then(Value::as_str).unwrap_or("down");
                let matched = (want == "down" && !up && state.node_was_up) || (want == "up" && up && !state.node_was_up);
                if matched && !first {
                    fire(trigger, &format!("node {want}"));
                }
            }
            "schedule" => {
                let every = trigger.get("every_seconds").and_then(Value::as_u64).unwrap_or(3600);
                let due = state.fired.get(&index.to_string()).map(|at| at.elapsed().as_secs() >= every).unwrap_or(true);
                if due && !first {
                    state.fired.insert(index.to_string(), Instant::now());
                    fire(trigger, "schedule");
                } else if due {
                    state.fired.insert(index.to_string(), Instant::now());
                }
            }
            _ => {}
        }
    }
    state.node_was_up = up;
}

// ---------------------------------------------------------------- the loop

fn watch() -> Result<()> {
    let _watcher_lock=open_lock(&watcher_lock_path())?;
    _watcher_lock.try_lock().map_err(|e|anyhow::anyhow!("another watcher owns this instance: {e}"))?;
    if stop_path().exists() {bail!("sentinel intentionally stopped; watch cannot clear its stop file");}
    let _runner_lock=jobs::lock()?;
    jobs::store().recover(now_epoch() as i64).map_err(|e|anyhow::anyhow!(e.to_string()))?;
    let mut automations=jobs::Runner::new();
    let intake_stop=std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let intake_signal=intake_stop.clone();
    let intake_thread=std::thread::spawn(move||{
        while !intake_signal.load(std::sync::atomic::Ordering::Acquire) && !service_stopping() {
            if let Err(error)=deploy_protocol::scan_intake(){audit("intake-lane-error","requests",&error.to_string());}
            std::thread::sleep(Duration::from_millis(100));
        }
    });
    std::fs::write(pid_path(), std::process::id().to_string())?;
    // Who owns this watcher, written down by the watcher itself: the fact a `stop` from an operator's shell
    // needs, and the only one that survives this process dying under `Restart=always`.
    record_owner();
    audit("watch", &format!("pid {}", std::process::id()), "sentinel started");
    // Record what this watcher was told, durably, so the *next* start reads it instead of guessing. The
    // launcher carries the reservation in the environment and a deploy's `restart` inherits it, but a
    // hand-run `start` inherits a shell that never had it - and a watcher whose inference lane is
    // idle-gated looks healthy while a job's child sits in the queue. Writing it here is what makes the
    // value a property of the installation rather than of the process that happened to start it.
    {
        let (reserved, source) = jobs::reserved_child_capacity();
        let path = sentinel_dir().join(jobs::RESERVATION_FILE);
        let recorded = std::fs::read_to_string(&path).map(|text| text.trim().to_string()).unwrap_or_default();
        if source == "env" && recorded != reserved.to_string() {
            match std::fs::write(&path, format!("{reserved}\n")) {
                Ok(()) => say(&format!("reserved child capacity {reserved} recorded in {}", path.display())),
                Err(error) => say(&format!("could not record the reserved child capacity in {}: {error}", path.display())),
            }
        }
    }
    #[cfg(windows)] windows_service::ready()?;
    say(&format!("watching: node on port {}, requests in {}", node_port(), sentinel_dir().join("requests").display()));
    say(&format!("stop it with: wa-sentinel stop   (or create {})", stop_path().display()));
    let mut held = Held::default();
    // What the previous watcher already said about protocol directories it cannot observe, so this one does
    // not say it again: the record is on disk, because a restart every minute must not repeat every line.
    let mut observations = observation::Observations::load();
    let mut down_since: Option<Instant> = None;
    let mut announced = false;
    let mut triggers = TriggerState::default();
    // At watcher start, before anything else: a deploy the previous watcher could not report is still on disk,
    // and this is the process that replaced it. That is the whole reason the record exists - the deploy's
    // report must not die with the process that started it.
    if deploy_outcome::sweep(now_epoch()) > 0 {
        say("settled an unreported deploy left by the previous watcher (see sentinel.log: deploy-outcome)");
    }
    let mut swept = Instant::now();
    let watched_lock = watcher_lock_path();
    if !load_triggers().is_empty() {
        say(&format!("triggers: {}", triggers_path().display()));
    }
    loop {
        // First, and before anything that resolves the box (sentinel_dir() would recreate a removed one).
        if !box_still_mine(&_watcher_lock, &watched_lock) {
            intake_stop.store(true,std::sync::atomic::Ordering::Release);
            let _=intake_thread.join();
            say(&format!("my box is gone ({} is no longer the lock this watcher holds) - stopping", watched_lock.display()));
            return Ok(());
        }
        if stop_path().exists() || service_stopping() {
            intake_stop.store(true,std::sync::atomic::Ordering::Release);
            let _=intake_thread.join();
            audit("watch", if service_stopping() {"SCM control"} else {"stop file"}, "sentinel stopping on request");
            say(if service_stopping() {"SCM stop/shutdown control - stopping"} else {"stop file found - stopping"});
            let _ = std::fs::remove_file(pid_path());
            return Ok(());
        }
        if let Err(error) = process_requests(true, &mut held) {
            audit("box-error", "requests", &error.to_string());
        }
        // The watchdog, on the same tick as everything else but ten times less often: it reads a handful of
        // small files, and a deploy is not urgent to the second. A deploy whose installer died, or whose
        // report died with the process that owed it, still reaches its session from here.
        if swept.elapsed() >= Duration::from_secs(10) {
            swept = Instant::now();
            if deploy_outcome::sweep(now_epoch()) > 0 {
                say("a deploy was reported by the watchdog - see sentinel.log: deploy-outcome");
            }
        }
        if stop_path().exists() || service_stopping(){continue;}
        // The return-observation lane, once per tick: a directory is asked once per (id, problem) and a
        // structural problem retires it, instead of the same sentence being written a thousand times an hour.
        observations.pass();
        if stop_path().exists() || service_stopping(){continue;}
        check_triggers(&mut triggers);
        if stop_path().exists() || service_stopping(){continue;}
        if let Err(error)=automations.tick() {audit("jobs-error","tick",&error.to_string());}
        if stop_path().exists() || service_stopping(){continue;}
        // Watching the node, not restarting it: an auto-restart that nobody asked for would fight the
        // operator every time they stop a node on purpose. The outage is reported; restarting is a
        // request.
        reap_children();
        // With autostart on (see `autostart_setting`), a node down for more than ten seconds is started
        // again, with a backoff after failures; off, the old behaviour stands and the outage is only reported.
        if node_is_up() {
            if down_since.take().is_some() {
                audit("node-up", &format!("port {}", node_port()), "the node is answering again");
                say("the node is answering again");
            }
            announced = false;
            AUTOSTART_FAILURES.store(0, std::sync::atomic::Ordering::Release);
            AUTOSTART_NEXT.store(0, std::sync::atomic::Ordering::Release);
        } else {
            let since = *down_since.get_or_insert_with(Instant::now);
            if !announced && since.elapsed() > Duration::from_secs(10) {
                audit("node-down", &format!("port {}", node_port()), "no answer to /health");
                say(if autostart_setting().0 { "the node is not answering - autostart will start it" }
                    else { "the node is not answering - request a restart with: wa-sentinel request restart" });
                announced = true;
            }
            use std::sync::atomic::Ordering;
            if since.elapsed() > Duration::from_secs(10)
                && autostart_setting().0
                && !stop_path().exists()
                && !AUTOSTART_ACTIVE.load(Ordering::Acquire)
                && !MAINTENANCE_ACTIVE.load(Ordering::Acquire)
                && now_epoch() >= AUTOSTART_NEXT.load(Ordering::Acquire)
                && !lifecycle_request_pending()
            {
                spawn_autostart();
            }
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// Hand a lifecycle verb to the manager, which is the one thing that can stop or replace a unit-owned
/// watcher. The audit line and the sentence both name the unit, so "who answered" is never a guess.
fn ask_manager(command: &[String], unit: &str, what: &str) -> Result<()> {
    if let Err(error) = role::run_command(command) {
        // A restart this user may not ask for (a system unit with `User=`): the unit's own Restart=always
        // brings the watcher back on the installed image once its process ends. Only for restart/start.
        let user = command.iter().any(|arg| arg == "--user");
        if what != "stop" && role::refused_for_privilege(&error.to_string()) {
            let done = role::restart_by_exit(unit, user).with_context(|| format!("{error}"))?;
            audit(&format!("supervisor-{what}"), unit, &done);
            say(&done);
            return Ok(());
        }
        return Err(error);
    }
    audit(&format!("supervisor-{what}"), unit, &format!("sentinel {what} went to the unit manager"));
    say(&format!("{unit} {what}ed by its manager (the manager owns this watcher)"));
    Ok(())
}

/// The sentence a refusal says: which unit, and the ways an operator can settle it. A lifecycle verb that
/// cannot identify the watcher's owner changes nothing and says why - the alternative it used to take was a
/// competitor watcher inside a control group this process did not choose.
fn refusal(unit: &str) -> String {
    format!(
        "inside {unit}, which cannot be shown to own this watcher: nothing was handed to that unit, and no \
         watcher was started inside its control group. If {unit} is the watcher's supervisor, say so: \
         WA_SENTINEL_SUPERVISOR={unit}. If nothing outside owns the watcher: WA_SENTINEL_SUPERVISOR=none"
    )
}

fn require_external_watcher_lifecycle() -> Result<()> {
    // By role (Victor, 07/12): a top-level session controls the watcher; only a child (a subagent task) is refused.
    if std::env::var("WASM_AGENT_PROVENANCE").as_deref() == Ok("child") {
        bail!("watcher_lifecycle_requires_external_executor: sentinel_coordinator_only, a subagent task cannot change the watcher");
    }
    Ok(())
}

fn start_self() -> Result<()> {
    require_external_watcher_lifecycle()?;
    let _start_lock=open_lock(&start_lock_path())?;
    _start_lock.try_lock().map_err(|e|anyhow::anyhow!("another lifecycle command owns this instance: {e}"))?;
    start_self_unlocked()
}
fn start_self_unlocked() -> Result<()> {
    if service_stopping() {bail!("service stop in progress; no lifecycle replay");}
    // A supervisor that already owns this role is asked, not emulated. This used to do the opposite - spawn
    // a second watcher beside the unit's own - and the unit lost: its watcher could not take the runner
    // lock, exited, and `Restart=always` started it again (observed as `activating`, `MainPID 0`,
    // `NRestarts 20`).
    match role::step(&owner(), role::Lifecycle::Start) {
        role::Step::Manager { command, unit, .. } => {
            let _ = std::fs::remove_file(stop_path());
            return ask_manager(&command, &unit, "start");
        }
        role::Step::WindowsService {name,verb} => return service_lifecycle(&name,&verb),
        role::Step::Refuse { unit } => bail!("{}", refusal(&unit)),
        role::Step::Direct => {}
    }
    match watcher_state()? {
        WatcherState::Running => {if stop_path().exists(){bail!("watcher is stopping; wait for exit before explicit start");}say("already watching (verified lifetime lock)");return Ok(());}
        WatcherState::LegacyUnverified(pid) => bail!("unverified live pid {pid}; refusing a second watcher; inspect service/task outside the node"),
        WatcherState::NotRunning => {},
    }
    // Explicit start is the operator's resume instruction; an unsolicited watch is not.
    if stop_path().exists() {std::fs::remove_file(stop_path())?;}
    let me = std::env::current_exe().context("find my own binary")?;
    // The reservation is a property of the installation, not of whoever asked for this watcher: a
    // deploy's `restart` and a hand-run `start` both spawn the watcher as *their* child, so a value that
    // lived only in the launcher's environment vanished on every upgrade and the inference lane went
    // silently idle-gated (jobs::reserved_child_capacity reads the durable file for exactly this).
    // Handing the resolved number on explicitly also makes the child's own environment honest, which is
    // what an operator checking the lane wants to see - "the launcher set it" is not a fact a child can
    // check.
    let (reserved, source) = jobs::reserved_child_capacity();
    #[cfg(windows)]
    let spawned_pid = {
        // A hidden window is not console-independent lifetime. Native detachment
        // inherits no handles/console and uses its own process group; keep the
        // existing owner lock and readiness proof after spawn.
        let mut environment: Vec<(String, String)> = std::env::vars()
            .filter(|(key,_)| !key.eq_ignore_ascii_case("WA_SENTINEL_JOB_RESERVED_CHILD_CAPACITY"))
            .collect();
        environment.push(("WA_SENTINEL_JOB_RESERVED_CHILD_CAPACITY".into(),reserved.to_string()));
        winproc::start_detached_with_env(&me,&["watch".into()],Some(&environment))?
    };
    #[cfg(not(windows))]
    let spawned_pid = std::process::Command::new(&me).arg("watch").env("WA_SENTINEL_JOB_RESERVED_CHILD_CAPACITY",reserved.to_string())
        .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).spawn()?.id();
    for _ in 0..100 {
        let recorded=std::fs::read_to_string(pid_path()).ok().and_then(|p|p.trim().parse::<u32>().ok());
        if recorded==Some(spawned_pid)&&watcher_state()?==WatcherState::Running {
            say(&format!("started the sentinel (pid {spawned_pid}, verified lifetime lock, reserved capacity {reserved}, from {source})"));return Ok(());
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    bail!("spawned pid {spawned_pid}, but watcher ownership/readiness was not proved; inspect preflight before retrying")
}

fn stop_self() -> Result<()> {
    let _start_lock=open_lock(&start_lock_path())?;
    _start_lock.try_lock().map_err(|e|anyhow::anyhow!("another lifecycle command owns this instance: {e}"))?;
    stop_self_unlocked()
}
fn stop_self_unlocked() -> Result<()> {
    // SCM validates identity/authority before its handler persists intentional stop.
    // An access-denied caller must not leave a stop file as a partial mutation.
    if let role::Owner::WindowsService {name}=owner() {return service_lifecycle(&name,"stop");}
    // The file records the request - a deploy reads it before deciding to start a watcher - but the stop
    // itself belongs to the manager whenever one owns the watcher: under `Restart=always` a stop file is not
    // a stop, because the watcher exits on it and the manager immediately starts it again. That is a flap,
    // and it is how a unit was seen at `activating`, `MainPID 0`, `NRestarts 20`.
    std::fs::write(stop_path(), format!("{}\n", now_epoch()))?;
    match role::step(&owner(), role::Lifecycle::Stop) {
        role::Step::Manager { command, unit, .. } => {
            ask_manager(&command, &unit, "stop")?;
            say("the stop file records the request");
            Ok(())
        }
        role::Step::WindowsService {name,verb} => service_lifecycle(&name,&verb),
        role::Step::Refuse { unit } => {
            // Say what was seen, and change nothing: adopting a unit this cannot identify is how the wrong
            // thing gets stopped, which is worse than not knowing. It is an error, because under
            // `Restart=always` the stop file on its own is a restart five seconds later.
            audit("supervisor-unrecognised", &unit, "sentinel stop: not treated as my supervisor");
            bail!("{}", refusal(&unit))
        }
        role::Step::Direct => {
            say("asked the sentinel to stop");
            Ok(())
        }
    }
}

fn restart_self() -> Result<()> {
    require_external_watcher_lifecycle()?;
    if service_stopping() {bail!("service stop in progress; no lifecycle replay");}
    let _start_lock=open_lock(&start_lock_path())?;
    _start_lock.try_lock().map_err(|e|anyhow::anyhow!("another lifecycle command owns this instance: {e}"))?;
    if stop_path().exists() {bail!("sentinel intentionally stopped; use explicit start to resume before restart");}
    if let WatcherState::LegacyUnverified(pid)=watcher_state()? {bail!("unverified live watcher pid {pid}; restart refused");}

    match role::step(&owner(), role::Lifecycle::Restart) {
        role::Step::Manager { command, unit, .. } => {
            let _ = std::fs::remove_file(stop_path());
            return ask_manager(&command, &unit, "restart");
        }
        role::Step::WindowsService {name,verb} => return service_lifecycle(&name,&verb),
        role::Step::Refuse { unit } => bail!("{}", refusal(&unit)),
        role::Step::Direct => {}
    }
    let old = std::fs::read_to_string(pid_path()).ok().and_then(|t| t.trim().parse::<u32>().ok());
    if let Some(pid) = old {
        if pid_alive(pid) {
            stop_self_unlocked()?;
            for _ in 0..20 {
                if !pid_alive(pid) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(250));
            }
            if pid_alive(pid) {
                bail!("the watcher (pid {pid}) did not stop - not starting a second one");
            }
            // This restart wrote the stop marker itself. Remove only that marker, after proving the
            // previous watcher exited. A pre-existing intentional stop was refused above.
            let _ = std::fs::remove_file(stop_path());
        }
    }
    start_self_unlocked()
}

pub(crate) fn pid_alive(pid: u32) -> bool {
    #[cfg(windows)] {return winproc::pid_alive(pid);}
    #[cfg(not(windows))] {
    reap_children();
    // A zombie keeps its /proc entry until its parent reaps it, so "the directory exists" read a killed
    // node as alive and every second restart refused with "still alive". The state field says.
    match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
        Ok(stat) => !matches!(stat.rsplit(')').next().and_then(|rest| rest.trim_start().chars().next()), Some('Z' | 'X')),
        Err(_) => false,
    }
    }
}

/// The nodes this sentinel started, kept so they can be reaped. Dropping the `Child` after spawning
/// left every stopped node a zombie for the sentinel's whole lifetime.
#[cfg(not(windows))]
static CHILDREN: std::sync::Mutex<Vec<std::process::Child>> = std::sync::Mutex::new(Vec::new());

fn reap_children() {
    #[cfg(not(windows))]
    if let Ok(mut children) = CHILDREN.lock() {
        children.retain_mut(|child| !matches!(child.try_wait(), Ok(Some(_))));
    }
}

/// One request still waiting in the box, as `status` has to read it: what was asked, which commit it would
/// install, and when it was queued. Facts only - reading it neither claims, performs nor retries it.
pub(crate) struct Pending {
    /// The request id: the file stem, and the name `request withdraw` takes. It is printed because a status
    /// line that cannot name what it is about leaves the operator to guess which file to move.
    pub(crate) id: String,
    pub(crate) verb: String,
    pub(crate) target: Option<String>,
    pub(crate) queued_at: Option<u64>,
}

/// What a request records as the commit it will install. `expected_sha` is a protocol deploy's own target;
/// `target_commit` is what `request deploy` wrote from `origin/main` when the file was created.
fn recorded_target(request: &Value) -> Option<String> {
    ["expected_sha", "target_commit"].iter()
        .filter_map(|field| request.get(*field).and_then(Value::as_str))
        .find(|value| !value.is_empty())
        .map(str::to_string)
}

/// A request file is named `<epoch-nanos>-<pid>-<sequence>.json`, so the first field is when it was queued
/// even for a request written before `queued_at` was recorded.
fn stamp_seconds(file_stem: &str) -> Option<u64> {
    // A NAME THAT IS NOT A STAMP IS NOT A TIME (23/11). This used to take the first `-`-separated field as
    // epoch NANOSECONDS whether or not it was one, so a hand-written `100-deploy.json` read as `1.0e-7s` after
    // 1970: "queued for fifty-six years", which put it past every bound for ever. Nothing noticed while the
    // bound only chose between two announcements; the bound is now a wall, and that reading would fail such a
    // request on the tick it arrived. lua/core/deploy_wait.lua already required a stamp to look like one.
    let digits = file_stem.split('-').next()?;
    if digits.len() < 10 || !digits.bytes().all(|byte| byte.is_ascii_digit()) { return None; }
    let nanos = digits.parse::<u128>().ok()?;
    let seconds = (nanos / 1_000_000_000) as u64;
    (seconds > 0).then_some(seconds)
}

/// Every request still waiting in `dir`, oldest first - the order the dispatcher performs them in.
pub(crate) fn pending_requests(dir: &Path) -> Vec<Pending> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .filter_map(|entry| entry.ok().map(|e| e.path()))
        .filter(|path| path.extension().map(|e| e == "json").unwrap_or(false))
        .collect();
    files.sort();
    files
        .iter()
        .filter_map(|path| {
            let queued_stamp = path.file_stem().and_then(|stem| stem.to_str()).and_then(stamp_seconds);
            match std::fs::read(path).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok()) {
                Some(request) => Some(Pending {
                    id: path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("").to_string(),
                    verb: request.get("verb").and_then(Value::as_str).unwrap_or("(no verb recorded)").to_string(),
                    target: recorded_target(&request),
                    queued_at: request.get("queued_at").and_then(Value::as_u64).or(queued_stamp),
                }),
                // A file the sentinel cannot read is still a fact about the queue, not an empty one.
                None => Some(Pending {
                    id: path.file_stem().and_then(|stem| stem.to_str()).unwrap_or("").to_string(),
                    verb: "(unreadable request)".to_string(),
                    target: None,
                    queued_at: queued_stamp,
                }),
            }
        })
        .collect()
}

/// Why a still-queued request has not run, in the same classification the dispatcher holds it for. Sharing
/// `hold_for` is the point: a `status` that decided this a second way would eventually disagree with the
/// deferral line in the log, and the operator would be left to pick which one to believe.
pub(crate) fn hold_label(verb: &str, activity: Option<bool>, node_up: bool) -> String {
    match hold_for(verb, activity, || node_up) {
        Some(why) if why.starts_with("the node is busy") => "held: node busy".to_string(),
        Some(why) => format!("held: {why}"),
        None if !waits_for_idle(verb) => "does not wait for idle: the next watcher tick picks it up".to_string(),
        None if !node_up => "ready: the node is down, so there is nothing to interrupt".to_string(),
        None => "ready: the node is idle now, so the next watcher tick runs it".to_string(),
    }
}

/// What the operator can do about a request that has not run: the two actions that exist, named.
///
/// A held request used to be a fact with no verb attached - "held: node busy" told the operator what was
/// wrong and never what to do, so the only way to drop a deploy that was no longer wanted was to stop the
/// whole sentinel. Both halves are here: unblocking depends on *why* it is held (a busy node goes idle when
/// the turn ends; anything else has its own cause), and withdrawing is the same command for every state the
/// request is in before it is claimed.
pub(crate) fn next_step(label: &str, id: &str) -> String {
    let unblock = if label.starts_with("held: node busy") {
        "end the turn (no further tool calls) so the node goes idle, and the next watcher tick runs it"
    } else if label.starts_with("held:") {
        "clear what holds it, and the next watcher tick runs it"
    } else {
        "nothing blocks it: the next watcher tick runs it"
    };
    format!("next: {unblock}; or withdraw it: wa-sentinel request withdraw {id}")
}

/// One line per waiting request: verb, target commit, queue time, why it is still there, and what can be done
/// about it (the id, then unblock or withdraw).
///
/// The count this replaces (`requests: 1 waiting`) made somebody read the log to learn what was queued and
/// why it had not run. Every field here is either in the request file or computed by the same predicate the
/// dispatcher uses; nothing is inferred from the writer's intent.
pub(crate) fn pending_lines(dir: &Path, now: u64, activity: Option<bool>, node_up: bool, watching: bool) -> Vec<String> {
    pending_requests(dir)
        .iter()
        .map(|pending| {
            let target = match &pending.target {
                Some(commit) => format!("target commit {commit}"),
                None => "target: no commit recorded".to_string(),
            };
            let queued = match pending.queued_at {
                Some(at) => format!("{} ({})", utc_stamp(at), age(now, at)),
                None => "at an unrecorded time".to_string(),
            };
            let label = hold_label(&pending.verb, activity, node_up);
            let mut line = format!(
                "  waiting  {}  {}  queued {}  {}",
                pending.verb,
                target,
                queued,
                label
            );
            if !watching {
                line.push_str("; no watcher is running, so nothing would perform it");
            }
            // The action, on the same line as the reason: the operator reads one line and can act on it.
            line.push_str(&format!("; {}", next_step(&label, &pending.id)));
            line
        })
        .collect()
}

/// How long ago an epoch second was, in the coarsest unit that still says something.
pub(crate) fn age(now: u64, at: u64) -> String {
    let seconds = now.saturating_sub(at);
    if seconds < 60 { format!("{seconds}s ago") }
    else if seconds < 3_600 { format!("{}m ago", seconds / 60) }
    else if seconds < 86_400 { format!("{}h ago", seconds / 3_600) }
    else { format!("{}d ago", seconds / 86_400) }
}

/// `2026-10-02T19:22:31Z` from an epoch second. No dependency and no local time: the request and the log
/// are both stamped in UTC, and a status an operator has to convert by hand is one they misread.
pub(crate) fn utc_stamp(epoch: u64) -> String {
    let days = (epoch / 86_400) as i64;
    let seconds = (epoch % 86_400) as u32;
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        seconds / 3_600,
        (seconds % 3_600) / 60,
        seconds % 60
    )
}

/// Howard Hinnant's `civil_from_days`: days since 1970-01-01 to a proleptic Gregorian date.
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if month <= 2 { year + 1 } else { year }, month, day)
}

/// The node fact `status` prints: up or down, the port it should answer on and the pid that owns it.
///
/// One line, because the operator question this answers is "is it up", and the `/health` document that
/// used to be inlined here is four kilobytes of JSON that the answer had to be read past. That document
/// has its own verb now (`wa-sentinel health`); it is evidence for a machine, not a status line.
///
/// WHO ANSWERS (Fable 26/11, the work container). MEASURED on work: `wa-sentinel status` said
/// `node:      down  port 8799  no process on the port` *while* `wa call work` was being answered. A person reading that
/// line concludes the node is gone and the mesh says otherwise, and the line named neither the process that answered nor
/// the door it answered on - so there was nothing to check next. The line therefore names the process when it can
/// (`pid N (wa serve)`), says when that process is a `wa` CLI rather than a watcher (`pid N (wa chat - an interactive wa,
/// not a watcher)`), and - when the node's port is empty but something with this home answers the mesh - appends that
/// fact with its pid and door.
///
/// `who` and `mesh` are passed in rather than read here, so the wording is a test's: `describe_argv` takes a pid's argv
/// and nothing else.
pub(crate) fn node_line(port: u16, up: bool, pid: Option<u32>, who: Option<String>, mesh: Option<String>) -> String {
    let owner = match pid {
        Some(pid) => match who.filter(|named| !named.is_empty()) {
            Some(named) => format!("pid {pid} ({named})"),
            None => format!("pid {pid}"),
        },
        None if up => "pid unknown: the port answers but no owner could be read".to_string(),
        None => "no process on the port".to_string(),
    };
    let mut line = format!("node:      {}  port {port}  {owner}", if up { "up  " } else { "down" });
    if !up {
        if let Some(mesh) = mesh.filter(|named| !named.is_empty()) {
            line.push_str(&format!("; the mesh is answered by {mesh}, which is not this node"));
        }
    }
    line
}

/// What a process's own argv says it is, in the words a status line can use: `wa serve`, `wa chat - an interactive wa,
/// not a watcher`, `wa-sentinel watch`, or the program's own name when it is neither.
pub(crate) fn describe_argv(argv: &str) -> String {
    let fields: Vec<&str> = argv.split_whitespace().collect();
    let first = match fields.first() { Some(first) => *first, None => return String::new() };
    let program = first.rsplit('/').next().unwrap_or(first);
    let subcommand = fields.iter().skip(1).find(|arg| !arg.starts_with('-')).copied().unwrap_or("");
    match program {
        "wa-sentinel" | "wa-sentinel.exe" => {
            if subcommand.is_empty() { "wa-sentinel".to_string() } else { format!("wa-sentinel {subcommand}") }
        }
        "wa" | "wa.exe" => match subcommand {
            "" => "wa".to_string(),
            "serve" => "wa serve".to_string(),
            other => format!("wa {other} - an interactive wa, not a watcher"),
        },
        other => other.to_string(),
    }
}

/// A pid's own argv, space-separated, when this host can read it (`/proc`; nothing else is portable).
#[cfg(not(windows))]
pub(crate) fn process_argv(pid: u32) -> Option<String> {
    let raw = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
    let joined = String::from_utf8_lossy(&raw).split('\0').filter(|part| !part.is_empty()).collect::<Vec<_>>().join(" ");
    let trimmed = joined.trim().to_string();
    if trimmed.is_empty() { None } else { Some(trimmed) }
}
#[cfg(windows)]
pub(crate) fn process_argv(_pid: u32) -> Option<String> { None }

/// SOMETHING WITH THIS NODE'S HOME IS RUNNING WHILE NOTHING HOLDS ITS PORT (Fable 26/11, the work container).
///
/// MEASURED on work: `status` said `node: down  port 8799  no process on the port` while `wa call work` was answered -
/// an interactive `wa` had this node's home open. The line named no process at all, so the next thing to check had to be
/// guessed. This walks `/proc` for a `wa` door whose environment carries this node's home - skipping this process's own
/// pid and skipping `wa serve`, which would be holding the port - and names the first: pid and door.
#[cfg(not(windows))]
pub(crate) fn mesh_answer() -> Option<String> {
    let home = std::env::var("WASM_AGENT_HOME").unwrap_or_default();
    if home.is_empty() { return None; }
    let needle = format!("WASM_AGENT_HOME={home}");
    let me = std::process::id();
    let mut entries: Vec<u32> = std::fs::read_dir("/proc").ok()?
        .filter_map(|entry| entry.ok()?.file_name().to_str()?.parse::<u32>().ok())
        .collect();
    entries.sort_unstable();
    for pid in entries {
        if pid == me { continue; }
        let argv = match process_argv(pid) { Some(argv) => argv, None => continue };
        let what = describe_argv(&argv);
        if what == "wa serve" || !(what == "wa" || what.starts_with("wa ") || what.starts_with("wa-sentinel ")) { continue; }
        let environ = match std::fs::read(format!("/proc/{pid}/environ")) { Ok(raw) => raw, Err(_) => continue };
        if String::from_utf8_lossy(&environ).split('\0').any(|pair| pair == needle) {
            return Some(format!("pid {pid} ({what})"));
        }
    }
    None
}
#[cfg(windows)]
pub(crate) fn mesh_answer() -> Option<String> { None }

/// The sentinel fact `status` prints. A sentinel has no port - it is a process that reads a queue and
/// supervises the node - so the line says that instead of leaving a blank where a port would be.
/// `scripts/verify-install.sh` and `scripts/test-sentinel-e2e.sh` read `watching (pid N)` from this line.
pub(crate) fn sentinel_line(up: bool, pid: Option<u32>, why: &str) -> String {
    // The words `watching (pid N)` are read by `scripts/deploy.sh` and `scripts/verify-install.sh`, so the up
    // line keeps that exact shape and `why` is only ever appended. `why` is the half that was missing when a
    // live watcher was reported as "not running" with no explanation.
    let note = if why.is_empty() { String::new() } else { format!(" ({why})") };
    if up {
        let who = match pid { Some(pid) => format!("pid {pid}"), None => "pid unknown".to_string() };
        format!("sentinel:  up    watching ({who})  no port of its own{note}")
    } else {
        format!("sentinel:  down  not running{note}")
    }
}

/// `wa-sentinel health`: the node's own `/health` report, verbatim, on stdout.
fn health_verb() -> Result<()> {
    // A DOWN NODE MUST NOT TAKE THIS ANSWER WITH IT. The features below are read from two files, so they
    // are the half of this command that still answers when the node is the thing that is broken - which is
    // when an operator runs it. The node's own document is printed when it answers; the exit code still
    // says whether it did.
    let body = health_body();
    if let Some(text) = &body {
        println!("{}", text.trim_end());
    }
    // AND WHETHER THE USER-FACING FEATURES STILL WORK (Victor, 23/11: "wa health lists every feature with
    // last worked: <time>"). Read from the node's own two files rather than asked of the node, so a node
    // that is up but broken still answers this half - the /health document above is about the process, and
    // a feature that stopped is exactly what it never said.
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs() as i64)
        .unwrap_or(0);
    for line in feature_health::lines(&feature_health::config_dir_for(&home()), now) {
        println!("{line}");
    }
    if body.is_none() {
        // The features above are answered; the exit code and the message stay what they were, so a script
        // that reads `wa health` for the node's health keeps its meaning.
        anyhow::bail!("the node does not answer {} (is it down?)", health_url());
    }
    Ok(())
}

/// The pid the watcher last announced for itself, read from its own audit line (`epoch\twatch\tpid N\t...`).
///
/// `status` needs this when the lifetime lock proves a watcher is alive but its pid file cannot be read.
/// Measured 2026-10-20: a deploy's own child held the lock as `Running` and still printed `down`, which only
/// that branch does, so the pid file was unreadable there and the deploy's proof refused a live watcher all
/// afternoon. The fallback needs no process access and no second file: the watcher wrote this line itself.
fn watched_pid_from_log(text: &str) -> Option<u32> {
    for line in text.lines().rev() {
        let mut fields = line.split('\t');
        if fields.next().is_none() {
            continue;
        }
        if fields.next() != Some("watch") {
            continue;
        }
        if let Some(pid) = fields.next().unwrap_or("").strip_prefix("pid ") {
            if let Ok(pid) = pid.trim().parse::<u32>() {
                return Some(pid);
            }
        }
    }
    None
}

fn status() -> Result<()> {
    let health = health();
    // One probe answers both questions the pending requests below are reported against: whether the node
    // answers at all, and whether it proves it is idle. Reporting them from a second probe would let the two
    // lines of one status disagree.
    let activity = health.as_ref().and_then(activity_of);
    let node_up = health.is_some();
    let port = node_port();
    // The listener is the pid, read from the OS only when something answers on the port: a "pid" taken
    // from a file could name the node that *was* serving this port, which is the mistake `status` must not
    // make. When the node is down there is nothing to ask.
    let node_pid = if node_up { pid_on_port(port) } else { None };
    say(&node_line(
        port,
        node_up,
        node_pid,
        node_pid.and_then(process_argv).as_deref().map(describe_argv),
        if node_up { None } else { mesh_answer() },
    ));
    // WHO IS THE WATCHER, decided by the fact a stray pid cannot fake: the lifetime lock only `watch` holds.
    // Measured 2026-10-20: a deploy's own child could not open the watcher process with SYNCHRONIZE, so a
    // status that required that open called a live watcher (pid 8528, serving requests, lock held) "down",
    // and six deploys refused with "the sentinel did not start watching" while it was watching. `start`
    // already refuses a duplicate on this lock; `status` reports from the same evidence and now names what
    // it could not prove instead of printing a bare "not running".
    let state = watcher_state();
    let pid_read = std::fs::read_to_string(pid_path());
    let recorded = pid_read.as_ref().ok().and_then(|text| text.trim().parse::<u32>().ok());
    let pid_problem = match &pid_read {
        Ok(text) if recorded.is_some() => String::new(),
        Ok(text) => format!("{} holds {:?}, which is not a pid", pid_path().display(), text.trim()),
        Err(error) => format!("{} could not be read ({error})", pid_path().display()),
    };
    let (watched, why) = match &state {
        Ok(WatcherState::Running) => match recorded {
            Some(pid) => (Some(pid), String::new()),
            // The lock is what proves the watcher; the number comes from the watcher's own start line.
            None => (
                watched_pid_from_log(&std::fs::read_to_string(log_path()).unwrap_or_default()),
                format!("the lifetime lock is held, but {pid_problem}"),
            ),
        },
        Ok(WatcherState::LegacyUnverified(pid)) => (Some(*pid), "this pid answers but nothing holds the lifetime lock: a build that predates it".to_string()),
        Ok(WatcherState::NotRunning) => (None, "the lifetime lock is free and no pid answers".to_string()),
        Err(error) => (None, format!("the lifetime lock could not be probed: {error:#}")),
    };
    // Anything short of a proven Running watcher with a readable pid is written down, not only printed. A
    // deploy reads this line from a shell it spawned with `2>/dev/null`, so an error here reaches no file:
    // six deploys refused with "the sentinel did not start watching" and the reason went with the stderr.
    if !matches!(&state, Ok(WatcherState::Running)) || watched.is_none() {
        audit(
            "status-probe",
            &format!("watcher={state:?} watched={watched:?} pid_file={recorded:?} {pid_problem} stop_file={} home={}", stop_path().exists(), home().display()),
            "",
        );
    }
    say(&sentinel_line(watched.is_some(), watched, &why));
    // Who owns this watcher's lifecycle, in the words the verbs decide from: the operator question this
    // answers is "will `stop` stop it, or is it a five-second restart", and the answer must not be
    // re-derived from the log afterwards. (The line deliberately does not contain the text `sentinel:` -
    // `scripts/verify-install.sh` reads that of the watcher's own line with `grep`.)
    say(&format!("supervisor: {}", match owner() {
        role::Owner::Systemd { unit, user } => format!(
            "{unit} owns this watcher (systemd{}); stop and restart are asked of it",
            if user { " --user" } else { "" }
        ),
        role::Owner::Unrecognised { unit } => format!(
            "inside {unit}, which cannot be shown to own this watcher - lifecycle verbs refuse"
        ),
        role::Owner::WindowsService {name} => format!("{name} owns this watcher (Windows SCM); stop and restart are asked of it"),
        role::Owner::Ourselves => "none: nothing outside owns this watcher, so the stop file is a real stop".to_string(),
    }));
    let pending = std::fs::read_dir(sentinel_dir().join("requests")).map(|d| d.count()).unwrap_or(0);
    let done = std::fs::read_dir(sentinel_dir().join("done")).map(|d| d.count()).unwrap_or(0);
    let failed = std::fs::read_dir(sentinel_dir().join("failed")).map(|d| d.count()).unwrap_or(0);
    say(&format!("requests:  {pending} waiting, {done} done, {failed} failed"));
    // THE HEALTH LINE (23/11, G blocker): how many sessions are paused for a deploy right now, and how long the
    // oldest has been waiting. A pause is a promise this node resumes; a promise two hours old must be visible.
    let (paused_live, paused_oldest, paused_stale, paused_abandoned) = paused_summary(now_epoch());
    say(&format!("paused sessions: {paused_live}, oldest {}, stale: {paused_stale}, abandoned: {paused_abandoned}",
        match paused_oldest {
            Some(since) => age(now_epoch(), since),
            None => "none".to_string(),
        }));
    let parked = requeue_pending();
    if parked > 0 {
        say(&format!("requeue:   {parked} request(s) that failed at their bound run when the node is quiet enough"));
    }
    // A count is not a fact. Each waiting request is one line: what was asked, which commit it would install,
    // when it was queued and why it has not run - so "1 waiting" no longer leaves the operator to read the
    // log, or to mistake "queued" for "deployed".
    for line in pending_lines(&sentinel_dir().join("requests"), now_epoch(), activity, node_up, watched.is_some()) {
        say(&line);
    }
    // WHO is holding the node, for how long, and whether they have paused for the request above (22/11).
    // Without this, `held: node busy` named nobody: the operator of the 22/11 incident had to park four sessions
    // by hand because nothing told them which ones, and nothing told them either whether those sessions had
    // already paused (in which case the wait was about the node, not about them).
    let holders = health.as_ref().map(holders::holders_from).unwrap_or_default();
    if !holders.is_empty() {
        let since = oldest_waiting_queued_at(&sentinel_dir().join("requests"));
        say(&format!("busy:      {} holder(s) of the node", holders.len()));
        for line in holders::holder_lines(&holders, |session| {
            since.map(|at| paused_since(session, at).is_some()).unwrap_or(false)
        }) {
            say(&line);
        }
        if let Some(at) = since {
            say(&format!("  the request has waited {}s; past {}s the sentinel proceeds if every holder has paused",
                now_epoch().saturating_sub(at), hold_bound_secs()));
        }
    }
    // What became of the requests that are no longer in the box. The lines above answer "why not yet";
    // these answer "what happened" - the step it reached, and the error when it failed. A failure is the row
    // an operator must not have to dig out of the log, so it is printed here until its week is up.
    let observed = queue::lines(now_epoch(), 8);
    if !observed.is_empty() {
        say("queue:");
        for line in observed {
            say(&line);
        }
    }
    {
        let (on, source) = autostart_setting();
        say(&format!("autostart: {} ({source})", if on { "on" } else { "off" }));
    }
    say(&format!("wakes:     {}/{} this hour", wakes_last_hour(),
        std::env::var("WA_SENTINEL_WAKE_BUDGET").unwrap_or_else(|_| "6".into())));
    // The one setting whose absence is invisible until a job's child sits in the queue: say it out loud,
    // with where it came from, so "queued while a turn runs" has an answer here instead of a story.
    let (reserved, source) = jobs::reserved_child_capacity();
    say(&format!("jobs:      reserved child capacity {reserved} ({source}); inference lane {}",
        if reserved > 0 { "open to job children" } else { "idle-gated - a job's child waits for an idle node" }));
    if let Ok(text) = std::fs::read_to_string(log_path()) {
        let lines: Vec<&str> = text.lines().collect();
        say("recent:");
        for line in lines.iter().rev().take(5).collect::<Vec<_>>().iter().rev() {
            let fields: Vec<&str> = line.split('\t').collect();
            if fields.len() >= 3 {
                let age = now_epoch().saturating_sub(fields[0].parse().unwrap_or(0));
                say(&format!("  {}s ago  {}  {}  ({})", age, fields[1], fields[2], fields.get(3).unwrap_or(&"")));
            }
        }
    }
    Ok(())
}

/// Every session this node has recorded as paused for a deploy: how many, and since when the oldest one.
///
/// THE HEALTH LINE (23/11, G blocker): a pause is a promise the node resumes, and two of them outlived their deploy
/// by two hours with nothing visible anywhere. One line, always printed, so "paused sessions: 0, oldest none" is a
/// fact an operator can check rather than an absence they have to notice. The records are the ones
/// lua/core/deploy_pause.lua writes at the moment a session pauses (`<data>/deploy-paused/<session>.json`).
/// The window a pause can be live in: the SAME number as lua/core/deploy_pause.lua's RESUME_WINDOW_SECONDS
/// (6 h). One constant, stated here, because the health line must count what the repair acts on - a record the
/// repair would never touch is not a promise in flight.
pub(crate) fn pause_window_secs() -> u64 { 6 * 3600 }

/// (live, oldest live, stale, abandoned) - see [`paused_summary`].
pub(crate) fn paused_summary(now: u64) -> (usize, Option<u64>, usize, usize) {
    let mut count = 0usize;
    let mut oldest: Option<u64> = None;
    // A record older than the window, or one the node cannot date, is STALE: it can never be resumed, and the
    // sweep closes it. Counted apart, so "paused sessions" is work in flight and not a graveyard (measured 24/11:
    // 53 records, "oldest 1d", none of them live).
    let mut stale = 0usize;
    // A pause the node gave up on (lua/core/deploy_pause.lua `mark_abandoned`): the resume could not run after its
    // re-arms, and that is a fact an operator must see, not a pause that quietly stays.
    let mut abandoned = 0usize;
    if let Ok(entries) = std::fs::read_dir(paused_dir()) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|ext| ext.to_str()) != Some("json") {
                continue;
            }
            count += 1;
            let read: Value = std::fs::read(&path).ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or(Value::Null);
            if read.get("abandoned").and_then(Value::as_bool) == Some(true) {
                abandoned += 1;
            }
            let record: Value = std::fs::read(&path).ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or(Value::Null);
            let since = record.get("since").and_then(Value::as_u64).filter(|at| *at > 0);
            // An undated record is still a pause the node owes: it is COUNTED, and it never reads as "none".
            match since {
                Some(since) if since <= now && now - since <= pause_window_secs() => {
                    if oldest.map(|at| since < at).unwrap_or(true) {
                        oldest = Some(since);
                    }
                }
                _ => stale += 1,
            }
        }
    }
    let live = count.saturating_sub(stale);
    (live, oldest, stale, abandoned)
}

fn print_help() {
    println!("{}", HELP);
}

const HELP: &str = r#"wa-sentinel - the process outside the node.

  request restart  [--reason TEXT]     (graceful; queued while busy)
  request deploy   [--if-no-pending] [--reason TEXT] (optionally deduplicate deploys)
  request deploy   --expected-sha FULL_SHA --owner OWNER --session ID [--reason TEXT]
  request recover  [--reason TEXT]     (explicit interruption; never waits for idle)
  job list | history | put <file.json> | enable <id> | disable <id>
  job emit <topic> <stable-event-id> <payload.json>
  request wake     --session ID --prompt TEXT [--reason TEXT]
  request run      --script PATH [--reason TEXT]
  request spell    --file PATH [--reason TEXT]
  request withdraw <id> [--reason TEXT]  (queued or held only: a claimed request is refused by name)
  instance add <name> --port N --client-port N [--role master|guest] [--master ID]
                     [--home PATH] [--install-dir PATH] [--binary PATH] [--ui PATH]
                     [--share KEY=VALUE]...
  instance list | show <name> | remove <name> [--purge]
  instance start <name> | stop <name> | status <name>
  --instance <name>   run any verb against a named instance
  autostart [on|off]   start the node by itself when it is down (WA_SENTINEL_AUTOSTART=1 forces on)
  once | watch | status | health | preflight | start | restart | stop | help

A node cannot restart itself: the turn doing the restarting runs on the node it is
stopping, so the stop is the last command it ever executes. It asks instead -
`request` writes a file, and the sentinel, outside, performs it. The file survives
the writer, which is the whole point.

One machine can host several nodes: each instance has its own home, key, database,
ports and supervisor records. `--instance NAME` selects one; with no name the
ambient/default node is used exactly as before. A guest instance names the remote
master it is bound to and is launched with an explicit environment, so it never
inherits the operator's secrets.

Waking the model is the only verb that costs money, so it is the only one that is
budgeted (WA_SENTINEL_WAKE_BUDGET per hour, 6 by default). `run` is disabled unless
WA_SENTINEL_SCRIPTS names the directories it may execute from."#;

fn main() -> Result<()> {
    // SCM establishes explicit paths/environment before any ambient profile or
    // instance lookup. Never turn a service invocation into a console watcher.
    let service_args:Vec<String>=std::env::args().skip(1).collect();
    if std::env::var("WASM_AGENT_PROVENANCE").as_deref()==Ok("child")
        && !matches!(service_args.first().map(String::as_str),Some("help"|"--help"|"-h"|"status"|"preflight")) {
        bail!("sentinel_coordinator_only: child tasks cannot change supervisor, jobs or installation");
    }
    if service_args.first().map(String::as_str)==Some("service-config-check") {
        #[cfg(windows)] {return windows_service::check(&service_args[1..]);}
        #[cfg(not(windows))] {bail!("native Windows service configuration is unavailable on this platform");}
    }
    if service_args.first().map(String::as_str)==Some("service") {
        #[cfg(windows)] {return windows_service::run(&service_args[1..]);}
        #[cfg(not(windows))] {bail!("native Windows service mode is unavailable on this platform");}
    }
    // The registry and the operator's own paths live under the ambient environment. Capture them
    // before any instance selection overwrites `WASM_AGENT_HOME`/`WA_INSTALL_DIR`, and pin them so
    // every later resolution sees the operator's paths rather than the selected instance's.
    let base = instance::base_home();
    std::env::set_var("WA_INSTANCE_BASE_HOME", &base);
    let operator_install = crate::installed_binary()
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."));
    std::env::set_var("WA_INSTANCE_OPERATOR_INSTALL", &operator_install);

    // `--instance NAME` may appear anywhere; it selects a named instance for the whole invocation.
    // With no flag, behaviour is exactly as before (the ambient/default instance).
    let mut selected: Option<String> = None;
    let mut args: Vec<String> = Vec::new();
    let mut index = 0;
    let raw: Vec<String> = std::env::args().skip(1).collect();
    while index < raw.len() {
        if raw[index] == "--instance" {
            selected = raw.get(index + 1).cloned();
            index += 2;
            continue;
        }
        if let Some(value) = raw[index].strip_prefix("--instance=") {
            selected = Some(value.to_string());
            index += 1;
            continue;
        }
        args.push(raw[index].clone());
        index += 1;
    }
    if let Some(name) = selected {
        match instance::resolve(&name) {
            Ok(found) => instance::apply_env(&found),
            Err(error) => {
                eprintln!("  sentinel: {error:#}");
                std::process::exit(1);
            }
        }
    }
    let verb = args.first().map(String::as_str).unwrap_or("status");
    let rest = if args.len() > 1 { &args[1..] } else { &[] };
    if let Err(refusal) = refuse_foreign_home(verb) {
        eprintln!("  sentinel: {refusal:#}");
        std::process::exit(2);
    }
    let outcome = match verb {
        "request" => request(rest),
        "job" => jobs::cli(rest),
        "protocol" => match rest.first().map(String::as_str) {
            Some("observe") if rest.len()==1 => {
                // One record per directory, and a directory that is not filled in yet is reported as
                // missing its named files instead of failing the pass. Measured on `work` (2026-11-10): five
                // incomplete directories made every pass fail, and the caller retried them forever.
                let report=sentinel_return::observe_all();
                println!("{}",report);
                Ok(())
            },
            Some("bootstrap") if rest.len()==9 && rest[1]=="--expected-sha" && rest[3]=="--owner" && rest[5]=="--session" && rest[7]=="--reason" => {
                println!("{}",deploy_bootstrap::execute(&rest[2],&rest[4],&rest[6],&rest[8])?);
                Ok(())
            },
            Some("target") if rest.len()==1 => {
                let pid=verify_target(node_port(),true)?;
                println!("{}",json!({"ok":true,"target_pid":pid,"target_created":instance::process_start(pid),"idle":node_activity()}));
                Ok(())
            },
            Some("reconcile") if rest.len()==4 && rest[2]=="--reason" => {
                println!("{}",deploy_protocol::reconcile(&rest[1],&rest[3])?);
                Ok(())
            },
            Some("retire-preinstall") if rest.len()==4 && rest[2]=="--reason" => {
                println!("{}",deploy_protocol::retire_preinstall(&rest[1],&rest[3])?);
                Ok(())
            },
            Some("retirement-status") if rest.len()==1 => {
                let active:Value=serde_json::from_slice(&std::fs::read(sentinel_dir().join("protocol-effect.json"))?)?;
                println!("{}",json!({"released":deploy_protocol::reservation_released(&active)?,"id":active["id"],"phase":active["phase"]}));
                Ok(())
            },
            Some("reconcile-historical") if rest.len()==4 && rest[2]=="--reason" => {
                println!("{}",deploy_protocol::reconcile_historical(&rest[1],&rest[3])?);
                Ok(())
            },
            Some("compose") if rest.len()==2 => {
                let event:Value=serde_json::from_slice(&std::fs::read(&rest[1])?)?;
                println!("{}",sentinel_return::instruction(&sentinel_return::resolve_event(&event)?));
                Ok(())
            },
            _=>bail!("protocol requires observe, compose <key-only-event-file>, or reconcile <id> --reason <reason> (external verification only)"),
        },
        "instance" => instance::cli(rest),
        "recover" => verb_recover(rest.first().map(String::as_str).unwrap_or("explicit operator recovery")).map(|s|say(&s)),
        "watch" => watch(),
        "autostart" => match rest.first().map(String::as_str) {
            Some("on") => {
                std::fs::write(autostart_path(), format!("{}\n", now_epoch()))?;
                audit("autostart-setting", "on", "wa-sentinel autostart on");
                say("autostart on: the watcher starts the node when it has been down for 10s");
                Ok(())
            }
            Some("off") => {
                let _ = std::fs::remove_file(autostart_path());
                audit("autostart-setting", "off", "wa-sentinel autostart off");
                let (on, source) = autostart_setting();
                say(&if on { format!("autostart file removed, but it stays on: {source}") } else { "autostart off: a down node is only reported".to_string() });
                Ok(())
            }
            None => { let (on, source) = autostart_setting(); say(&format!("autostart: {} ({source})", if on {"on"} else {"off"})); Ok(()) }
            Some(other) => bail!("autostart takes on or off, not {other:?}"),
        },
        "once" => {let _lock=jobs::lock()?;process_requests(false,&mut Held::default()).map(|n| say(&format!("{n} request(s) handled"))) },
        "status" => status(),
        // WHICH PID IS THE NODE, for a script or a parity row: the same answer the shell library and the CLI
        // give, as `pid<TAB>source`. Read-only; it asks and prints, it changes nothing.
        "which-pid" => node_pid_verb(),
        // The `/health` document on its own verb: `status` is the operator's short read and must stay
        // short, while this is the machine-readable body a script or a person debugging parses. A flag on
        // `status` would have kept the four-kilobyte wall one keystroke away from the facts.
        "health" => health_verb(),
        "preflight" => preflight(),
        "start" => start_self(),
        // Replacing the binary does not change a running process: the watcher keeps executing the image
        // it started with, so a fixed sentinel needs its own restart. Found by replacing this binary and
        // watching the old behaviour come out of the log.
        "restart" => restart_self(),
        "stop" => stop_self(),
        "help" | "--help" | "-h" => { print_help(); Ok(()) }
        other => {
            print_help();
            bail!("unknown verb {other:?}")
        }
    };
    if let Err(error) = outcome {
        // A START THAT FAILS IS WRITTEN DOWN, NOT ONLY PRINTED (Fable 26/11, the work container). MEASURED twice on
        // 26/11 (10:36Z, 18:05Z): the entrypoint ran `wa-sentinel autostart on` then `wa-sentinel start`, the start
        // failed, and the reason went to the container's stdout only - the last "sentinel started" line in
        // sentinel.log was 25/11 20:59Z. An hour later `wa update` said "no sentinel watcher ownership was verified",
        // so the operator had two symptoms and no cause: the one file they read said nothing about either start.
        note_failed_start(service_args.first().map(String::as_str).unwrap_or(""), &error);
        eprintln!("  sentinel: {error:#}");
        std::process::exit(1);
    }
    Ok(())
}

/// Serialises the tests that mutate this process's environment. `set_var` is process-global, so two tests
/// running in parallel would otherwise see each other's deploy script, home or port - and a test that cannot
/// be trusted to be alone with its own fixtures fails for reasons that have nothing to do with the code.
#[cfg(test)]
pub(crate) static ENV_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// The evidence a deploy leaves behind, and the line a held request leaves while it waits. A file of its
/// own so the two claims can be read together, apart from the suite's other concerns.
#[cfg(test)]
#[path = "deploy_visibility_tests.rs"]
mod deploy_visibility_tests;

/// Who owns the watcher's lifecycle, and where a deploy may therefore run. A file of its own because it is
/// the rule a shell's `stop`/`restart` and a deploy's placement all decide from, and because every case in
/// it has to be falsifiable on a machine with no systemd.
#[cfg(test)]
#[path = "role_tests.rs"]
mod role_tests;

/// A forced deploy is a reason or it is nothing: the flag reaches the installer with the reason beside it, and a
/// request that cannot carry both is refused before a file exists (round-3 item 5).
#[cfg(test)]
mod forced_deploy_tests {
    use super::*;

    fn argv(list: &[&str]) -> Vec<String> { list.iter().map(|value| value.to_string()).collect() }

    #[test]
    fn the_force_reaches_the_installer_with_its_reason() {
        let forced = deploy_installer_args("/x/scripts/deploy.sh", "id-1", "", "", "retiring a feature", true);
        assert_eq!(forced.iter().filter(|arg| *arg == "--force").count(), 1, "{forced:?}");
        assert!(forced.windows(2).any(|pair| pair[0] == "--reason" && pair[1] == "retiring a feature"), "{forced:?}");
        let ordinary = deploy_installer_args("/x/scripts/deploy.sh", "id-1", "", "", "an ordinary deploy", false);
        assert!(!ordinary.iter().any(|arg| arg == "--force"), "{ordinary:?}");
        let blank = deploy_installer_args("/x/scripts/deploy.sh", "id-1", "", "", "   ", true);
        assert!(!blank.iter().any(|arg| arg == "--force"), "a force with no reason must not reach the installer: {blank:?}");
    }


    #[test]
    fn a_forced_deploy_without_a_reason_is_refused_before_a_file_exists() {
        let error = request(&argv(&["deploy", "--force"])).unwrap_err().to_string();
        assert!(error.contains("override_reason_required"), "{error}");
        assert!(error.contains("No request was written"), "{error}");
        let wrong_verb = request(&argv(&["restart", "--force"])).unwrap_err().to_string();
        assert!(wrong_verb.contains("only for deploy"), "{wrong_verb}");
        let wrong_verb_perform = perform(&json!({"verb":"restart","force":true,"reason":"say so"}))
            .unwrap_err().to_string();
        assert!(wrong_verb_perform.contains("force_is_deploy_only"), "{wrong_verb_perform}");
        let performed = perform(&json!({"verb":"deploy","force":true})).unwrap_err().to_string();
        assert!(performed.contains("override_reason_required"), "{performed}");
        // The exact-source protocol installs published canonical main and nothing else, so a force has no meaning
        // there; it is refused at the door rather than dropped from the intent.
        let sha = "a".repeat(40);
        let protocol = request(&argv(&["deploy","--force","--reason","say so","--expected-sha",&sha]))
            .unwrap_err().to_string();
        assert!(protocol.contains("forced_protocol_deploy_refused"), "{protocol}");
    }
}

#[cfg(test)]
mod self_update_tests {
    use super::*;

    #[test]
    fn watcher_lifecycle_refuses_node_turn_before_mutation() {
        let _guard = ENV_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        // The door is the ROLE (07/12): a child is refused before anything is touched; a top-level turn is not a child.
        let old = std::env::var_os("WASM_AGENT_PROVENANCE");
        std::env::set_var("WASM_AGENT_PROVENANCE", "child");
        assert!(start_self().unwrap_err().to_string().contains("requires_external_executor"));
        assert!(restart_self().unwrap_err().to_string().contains("requires_external_executor"));
        match old {Some(value)=>std::env::set_var("WASM_AGENT_PROVENANCE",value),None=>std::env::remove_var("WASM_AGENT_PROVENANCE")}
    }

    #[test]
    fn watcher_probe_fails_closed_for_running_legacy_pid_and_distinguishes_stopped() {
        assert_eq!(classify_watcher(true, Some(22), true), WatcherState::Running);
        assert_eq!(classify_watcher(false, Some(22), true), WatcherState::LegacyUnverified(22));
        // 29/11: alive is not enough - a pid that is our own, or not a watcher, is NotRunning (see watcher_pid_trusted).
        assert_eq!(classify_watcher(false, Some(22), false), WatcherState::NotRunning);
        assert_eq!(classify_watcher(false, Some(22), false), WatcherState::NotRunning);
        assert_eq!(classify_watcher(false, None, false), WatcherState::NotRunning);
    }

    #[test]
    fn deploy_dedupe_lists_only_deploys_and_preserves_pending_files() {
        let dir = std::env::temp_dir().join(format!("wa-deploy-dedupe-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("fixture dir");
        std::fs::write(dir.join("ignored.txt"), "{}").expect("other file");
        std::fs::write(dir.join("broken.json"), "not json").expect("malformed file");
        std::fs::write(dir.join("old.json"), serde_json::to_vec(&json!({"verb":"restart"})).unwrap()).unwrap();
        std::fs::write(dir.join("deploy.json"), serde_json::to_vec(&json!({"verb":"deploy"})).unwrap()).unwrap();
        assert!(format!("{:#}",deploy_requests_in(&dir).unwrap_err()).contains("unknown_inventory"));
        std::fs::remove_file(dir.join("broken.json")).expect("remove manufactured unexecuted malformed fixture");
        let found = deploy_requests_in(&dir).expect("scan requests");
        assert_eq!(found, vec![dir.join("deploy.json")]);
        assert!(dir.join("deploy.json").exists(), "dedupe must never claim, delete or replay the existing request");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn wake_requires_a_real_terminal_event_and_bounds_capture() {
        assert!(consume_wake(&b"data: {\"type\":\"tool\",\"nested\":{\"type\":\"done\"}}\n\n"[..]).unwrap_err().to_string().contains("unknown"));
        assert_eq!(consume_wake(&b"data: { \"type\" : \"done\" }\n\n"[..]).unwrap(),1);
        assert!(consume_wake(&b"data: {\"type\":\"error\",\"error\":\"fixture\"}\n\ndata: {\"type\":\"done\"}\n\n"[..]).is_err());
        let flood=vec![b'x';1_048_577];
        assert!(consume_wake(&flood[..]).unwrap_err().to_string().contains("stream_limit_exceeded"));
    }

    #[test]
    fn continuation_requires_both_fields_before_any_effect() {
        for request in [
            // The deploy path has the same rule: half a continuation is a wake nobody can receive.
            json!({"verb":"deploy","session":"thread"}),
            json!({"verb":"deploy","prompt":"continue"}),
            json!({"verb":"run","script":"not-a-script","session":"thread"}),
            json!({"verb":"run","script":"not-a-script","prompt":"continue"}),
        ] {
            let error = perform(&request).unwrap_err().to_string();
            assert!(error.contains("requires both --session and --prompt"), "{error}");
        }
    }

    /// The rule that a verb which stops the node waits for idle, asserted as a table so the next verb
    /// that replaces the node has to be added here on purpose. Its absence is what killed a deploy: the
    /// `run` verb does not wait, and its 302s child deadline expires while the deploy waits for the turn
    /// that asked for it to end.
    #[test]
    fn verbs_that_replace_the_node_wait_for_idle_and_are_serialised() {
        for verb in ["restart", "spell", "deploy", "stop"] {
            assert!(waits_for_idle(verb), "{verb} must wait for idle");
            assert!(is_management_verb(verb), "{verb} must not run beside another maintenance verb");
        }
        for verb in ["wake", "run"] {
            assert!(!waits_for_idle(verb), "{verb} must not wait for idle");
        }
    }

    /// The public request door refuses `upgrade` by name, before a request file exists. The old path
    /// ran upgrade.sh under a supervised operation; that operation killed the node upgrade.sh had just
    /// started and recorded a correct install as a failure, so there is nothing here to preserve.
    #[test]
    fn retired_upgrade_request_is_refused_by_name_and_writes_nothing() {
        let _alone = ENV_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let home = std::env::temp_dir().join(format!("wa-upgrade-retired-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).expect("temp home");
        let previous_home = std::env::var_os("WASM_AGENT_HOME");
        let previous_provenance = std::env::var_os("WASM_AGENT_PROVENANCE");
        std::env::set_var("WASM_AGENT_HOME", &home);
        std::env::set_var("WASM_AGENT_PROVENANCE", "operator");
        let error = request(&["upgrade".into(), "--binary".into(), "not-a-binary".into(),
            "--reason".into(), "fixture".into()]).unwrap_err().to_string();
        assert!(error.contains("upgrade_disabled_use_deploy"), "{error}");
        assert_eq!(std::fs::read_dir(sentinel_dir().join("requests")).expect("request box").count(), 0,
            "a refused upgrade must not write a request");
        assert!(!sentinel_dir().join("upgrade.log").exists(), "no installer transcript may be written");
        match previous_home { Some(value)=>std::env::set_var("WASM_AGENT_HOME",value), None=>std::env::remove_var("WASM_AGENT_HOME") }
        match previous_provenance { Some(value)=>std::env::set_var("WASM_AGENT_PROVENANCE",value), None=>std::env::remove_var("WASM_AGENT_PROVENANCE") }
        let _ = std::fs::remove_dir_all(&home);
    }

    /// A historical `upgrade` request is retained byte-for-byte and held by name. It is never claimed,
    /// never moved to failed/done, and never reaches an installer.
    #[test]
    fn historical_upgrade_request_is_held_without_replay() {
        let _alone = ENV_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let home = std::env::temp_dir().join(format!("wa-upgrade-history-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).expect("temp home");
        let previous_home = std::env::var_os("WASM_AGENT_HOME");
        std::env::set_var("WASM_AGENT_HOME", &home);
        let path = sentinel_dir().join("requests").join("100-upgrade.json");
        let bytes = serde_json::to_vec(&json!({"verb":"upgrade","binary":"not-a-binary",
            "reason":"historical request"})).expect("encode");
        std::fs::write(&path, &bytes).expect("request");
        let mut held = Held::default();
        assert_eq!(process_requests(false, &mut held).expect("the box is readable"), 0);
        assert_eq!(std::fs::read(&path).expect("retained request"), bytes,
            "the historical request must be retained exactly where it was");
        assert!(!sentinel_dir().join("claimed").join("100-upgrade.json").exists());
        assert!(!sentinel_dir().join("failed").join("100-upgrade.json").exists());
        assert!(!sentinel_dir().join("done").join("100-upgrade.json").exists());
        let queue: Value = serde_json::from_slice(&std::fs::read(
            sentinel_dir().join("queue").join("100-upgrade.json")).expect("queue record")).expect("queue json");
        assert_eq!(queue["state"], "waiting_for_idle");
        assert_eq!(queue["phase"], "held");
        assert!(queue["detail"].as_str().unwrap_or("").contains("upgrade_disabled_use_deploy"),
            "{}", queue["detail"]);
        let log = std::fs::read_to_string(sentinel_dir().join("sentinel.log")).unwrap_or_default();
        assert!(log.contains("upgrade_disabled_use_deploy"), "the hold must be audited: {log}");
        match previous_home { Some(value)=>std::env::set_var("WASM_AGENT_HOME",value), None=>std::env::remove_var("WASM_AGENT_HOME") }
        let _ = std::fs::remove_dir_all(&home);
    }

    /// A deploy request reaches a script and returns without blocking: the script is detached, because
    /// the process it replaces is the one that would have been its parent.
    #[test]
    fn a_deploy_request_spawns_the_script_and_returns() {
        // Alone with the process environment: `WA_SENTINEL_DEPLOY` is global to this process, and another
        // test setting it at the same moment would point this one at a different script.
        let _alone = ENV_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let dir = std::env::temp_dir().join(format!("wa-deploy-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("temp dir");
        // Never inherit the real watcher's recorded service owner/capture path.
        let old_home=std::env::var_os("WASM_AGENT_HOME");std::env::set_var("WASM_AGENT_HOME",&dir);
        let old_supervisor=std::env::var_os("WA_SENTINEL_SUPERVISOR");std::env::set_var("WA_SENTINEL_SUPERVISOR","none");
        let marker = dir.join("ran.txt");
        let script = dir.join("deploy-stub.sh");
        std::fs::write(
            &script,
            format!("#!/bin/sh\nprintf '%s\\n' \"$*\" > '{}'\n", marker.display()),
        )
        .expect("stub");
        // `WA_SENTINEL_DEPLOY` is the same override an operator uses when the script lives elsewhere.
        std::env::set_var("WA_SENTINEL_DEPLOY", &script);
        let detail = verb_deploy("", "thread-1", "continue", "fixture").expect("deploy accepted");
        assert!(detail.contains("detached"), "{detail}");
        assert!(detail.contains("thread-1"), "the continuation must be named: {detail}");
        // The child is detached, so it is *not* awaited - that is the property under test. Give it a
        // moment and read what it wrote.
        let mut wrote = None;
        for _ in 0..40 {
            if let Ok(text) = std::fs::read_to_string(&marker) {
                let complete = text.contains("--session thread-1")
                    && text.contains("--prompt continue")
                    && text.contains("--reason fixture");
                wrote = Some(text);
                if complete {
                    break;
                }
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        let written = wrote.unwrap_or_else(|| "(the stub never ran)".to_string());
        assert!(written.contains("--session thread-1"), "the session must reach the script: {written}");
        assert!(written.contains("--prompt continue"), "the prompt must reach the script: {written}");
        assert!(written.contains("--reason fixture"), "the reason must reach the script: {written}");
        std::env::remove_var("WA_SENTINEL_DEPLOY");
        match old_home{Some(v)=>std::env::set_var("WASM_AGENT_HOME",v),None=>std::env::remove_var("WASM_AGENT_HOME")};
        match old_supervisor{Some(v)=>std::env::set_var("WA_SENTINEL_SUPERVISOR",v),None=>std::env::remove_var("WA_SENTINEL_SUPERVISOR")};
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The idle contract. A node is idle only on positive proof; a body that omits a required
    /// field is ambiguous (`None`), and a busy worker, a queued admission or a running subagent is
    /// busy. These are the cases that decide whether a restart interrupts real work.
    #[test]
    fn idle_requires_positive_proof_and_unknown_health_is_not_idle() {
        // Legacy body: no execution_schema/subagents, but every required field present.
        let legacy_idle = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}]});
        assert_eq!(activity_of(&legacy_idle), Some(true));

        let busy_run = json!({"ok": true, "current": {"label": "POST /chat"}, "queue": 0,
            "operation_overdue": false, "workers": [{"id": 0, "state": "busy"}]});
        assert_eq!(activity_of(&busy_run), Some(false));

        // A STALLED NODE IS NOT A BUSY ONE (r8b (i)): a dead lane used to hold every restart and deploy behind
        // an idle gate that could never open, and the node needed a human. The whole picture is required - no
        // run, no queue, no operation, no subagent - and the runtime must say the stall is a stall.
        let stalled_idle = json!({"ok": false, "worker": "stalled", "run_journal_failed": false,
            "current": null, "queue": 0, "operation_overdue": false, "execution_schema": 1, "operations": [],
            "subagents": {"queued": 0, "running": 0, "active": 0},
            "workers": [{"id": 0, "state": "stalled"}]});
        assert_eq!(activity_of(&stalled_idle), Some(true),
            "a stalled node with nothing in flight has no work to interrupt");
        // ...but a stalled node that still has a run in flight is busy, whatever the lane says.
        let stalled_with_run = json!({"ok": false, "worker": "stalled", "run_journal_failed": false,
            "current": {"label": "POST /chat"}, "queue": 0, "operation_overdue": false, "execution_schema": 1,
            "operations": [], "subagents": {"queued": 0, "running": 0, "active": 0},
            "workers": [{"id": 0, "state": "stalled"}]});
        assert_eq!(activity_of(&stalled_with_run), Some(false));
        // ...AND AN UNSETTLED OPERATION OR A RUNNING SUBAGENT IS STILL WORK (r8b (i), the ordering bug): the first
        // cut answered idle before these checks, so a deploy or a restart would have killed that work.
        let stalled_with_operation = json!({"ok": false, "worker": "stalled", "run_journal_failed": false,
            "current": null, "queue": 0, "operation_overdue": false, "execution_schema": 1,
            "operations": [{"operation_id": "op-1", "state": "running", "overdue": false}],
            "subagents": {"queued": 0, "running": 0, "active": 0},
            "workers": [{"id": 0, "state": "stalled"}]});
        assert_eq!(activity_of(&stalled_with_operation), Some(false),
            "a stalled node with an unsettled background operation is not idle");
        let stalled_with_subagent = json!({"ok": false, "worker": "stalled", "run_journal_failed": false,
            "current": null, "queue": 0, "operation_overdue": false, "execution_schema": 1, "operations": [],
            "subagents": {"queued": 0, "running": 1, "active": 1},
            "workers": [{"id": 0, "state": "stalled"}]});
        assert_eq!(activity_of(&stalled_with_subagent), Some(false),
            "a stalled node with a running subagent is not idle");
        // ...and a node that refuses runs for another reason is not a wedge this supervisor can clear.
        let journal_failed = json!({"ok": false, "worker": "stalled", "run_journal_failed": true,
            "current": null, "queue": 0, "operation_overdue": false, "execution_schema": 1, "operations": [],
            "subagents": {"queued": 0, "running": 0, "active": 0},
            "workers": [{"id": 0, "state": "stalled"}]});
        assert_eq!(activity_of(&journal_failed), Some(false));
        // A body that says ok:false without saying it is a stall is still ambiguous-busy, not idle.
        let not_ok_unknown = json!({"ok": false, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "busy"}]});
        assert_eq!(activity_of(&not_ok_unknown), Some(false));

        let queued = json!({"ok": true, "current": null, "queue": 3, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}]});
        assert_eq!(activity_of(&queued), Some(false));

        let overdue = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": true,
            "workers": [{"id": 0, "state": "alive"}]});
        assert_eq!(activity_of(&overdue), Some(false));

        let stalled = json!({"ok": false, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "stalled"}]});
        assert_eq!(activity_of(&stalled), Some(false));

        // Schema 1: the strict subagent summary, `active == queued + running`, and the operations array.
        let schema_idle = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}], "execution_schema": 1, "operations": [],
            "subagents": {"queued": 0, "running": 0, "active": 0}});
        assert_eq!(activity_of(&schema_idle), Some(true));
        let subagent_running = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}], "execution_schema": 1, "operations": [],
            "subagents": {"queued": 1, "running": 1, "active": 2}});
        assert_eq!(activity_of(&subagent_running), Some(false));

        // An unsettled operation is real work even when it is not overdue: a background command can
        // outlive the run that launched it.
        let active_operation = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}],
            "operations": [{"state": "running", "settled": false, "overdue": false}]});
        assert_eq!(activity_of(&active_operation), Some(false));
        // The live health array omits `settled`; an entry with no marker is unsettled, so busy.
        let live_operation = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}],
            "operations": [{"state": "running", "overdue": false, "elapsed_ms": 12}]});
        assert_eq!(activity_of(&live_operation), Some(false));
        let settled_operation = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}],
            "operations": [{"state": "done", "settled": true, "cleanup": "terminated", "overdue": false}]});
        assert_eq!(activity_of(&settled_operation), Some(true));
        let cleanup_unknown = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}],
            "operations": [{"state": "failed", "settled": true, "cleanup": "unknown"}]});
        assert_eq!(activity_of(&cleanup_unknown), Some(false));
        let malformed_operation = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}],
            "operations": [{"settled": false}]});
        assert_eq!(activity_of(&malformed_operation), None);
        let unknown_settled_state = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}],
            "operations": [{"state": "mystery", "settled": true}]});
        assert_eq!(activity_of(&unknown_settled_state), None);

        // A present subagent field with any other shape is ambiguous, never idle.
        for malformed in [
            json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
                "workers": [{"id": 0, "state": "alive"}], "subagents": [{"state": "running"}]}),
            json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
                "workers": [{"id": 0, "state": "alive"}], "subagents": 1}),
            json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
                "workers": [{"id": 0, "state": "alive"}], "subagents": {"queued": 0, "running": 0}}),
            json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
                "workers": [{"id": 0, "state": "alive"}], "subagents": {"queued": 0, "running": 0, "active": 5}}),
            json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
                "workers": [{"id": 0, "state": "alive"}], "subagents": "busy"}),
        ] {
            assert_eq!(activity_of(&malformed), None, "{malformed}");
        }

        // Schema 1 promises the field; its absence is ambiguous.
        let schema_missing = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}], "execution_schema": 1, "operations": []});
        assert_eq!(activity_of(&schema_missing), None);

        // An unknown execution schema cannot be read as idle.
        let unknown_schema = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}], "execution_schema": 2});
        assert_eq!(activity_of(&unknown_schema), None);

        // Missing required fields are ambiguous, not idle: the old defaults were the bug.
        let no_workers = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false});
        assert_eq!(activity_of(&no_workers), None);
        let no_queue = json!({"ok": true, "current": null, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}]});
        assert_eq!(activity_of(&no_queue), None);
        let no_current = json!({"ok": true, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}]});
        assert_eq!(activity_of(&no_current), None);
        let bad_worker = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0}]});
        assert_eq!(activity_of(&bad_worker), None);

        // Legacy run reservations.
        let pending = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}], "runs": [{"pending": 1}]});
        assert_eq!(activity_of(&pending), Some(false));
        let running = json!({"ok": true, "current": null, "queue": 0, "operation_overdue": false,
            "workers": [{"id": 0, "state": "alive"}], "runs": [{"state": "running"}]});
        assert_eq!(activity_of(&running), Some(false));

        // A body with no `ok` at all is ambiguous too.
        assert_eq!(activity_of(&json!({"current": null})), None);
    }

    /// Path comparison is how the recorded image is matched to the running one on every platform.
    #[test]
    fn recorded_and_running_paths_compare_as_files() {
        let recorded = std::env::temp_dir().join("wasm-agent").join("wa");
        let other = std::env::temp_dir().join("another-wasm-agent").join("wa");
        assert!(instance::same_path(&recorded, &recorded));
        assert!(!instance::same_path(&recorded, &other));
    }

    /// Windows file identity is additionally case- and separator-insensitive and ignores the
    /// verbatim prefix. Those strings are paths only on Windows, so only assert that contract there.
    #[cfg(windows)]
    #[test]
    fn windows_recorded_and_running_paths_ignore_spelling_differences() {
        assert!(instance::same_path(
            Path::new(r"C:\Users\Victor\wasm-agent\wa.exe"),
            Path::new(r"\\?\C:/Users/Victor/wasm-agent/WA.EXE")
        ));
        assert!(!instance::same_path(
            Path::new(r"C:\a\wa.exe"),
            Path::new(r"C:\b\wa.exe")
        ));
    }
}

#[cfg(test)]
mod watcher_ownership_tests {
    use super::*;
    #[test]
    fn a_stale_pid_from_another_pid_namespace_does_not_block_the_start() {
        // MEASURED on work (docker, 10:31Z): the container restarted, the lock was free, sentinel.pid said 16 from the
        // container before, and pid 16 in the NEW namespace was alive - the entrypoint's own `wa-sentinel start`.
        // The watcher refused ("unverified live pid 16") and the node stayed down until a person typed `wa`.
        // Two facts now replace "the number exists": it is not us, and it is a watcher.
        assert!(!watcher_pid_trusted(std::process::id()), "our own pid is never a watcher we must not duplicate");
        // This test binary is alive and is not a wa-sentinel watch: a recycled number held by any other program.
        assert!(!watcher_pid_trusted(std::process::id() + 0), "an alive non-watcher pid is not evidence");
        assert!(!watcher_pid_trusted(0), "pid 0 is not a watcher");
        // And the classification that uses it: with nothing trusted, a free lock means NotRunning, so `start` runs.
        assert_eq!(classify_watcher(false, Some(std::process::id()), watcher_pid_trusted(std::process::id())),
            WatcherState::NotRunning);
    }

    #[test]
    fn watcher_identity_never_promotes_a_recycled_pid() {
        assert_eq!(classify_watcher(true,Some(22),true),WatcherState::Running);
        assert_eq!(classify_watcher(false,Some(22),true),WatcherState::LegacyUnverified(22));
        assert_eq!(classify_watcher(false,Some(22),false),WatcherState::NotRunning);
    }
    #[test]
    fn deploy_scan_preserves_pending_and_claimed_evidence() {
        let root=std::env::temp_dir().join(format!("wa-dedupe-scan-{}",std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("deploy.json"),r#"{"verb":"deploy"}"#).unwrap();
        std::fs::write(root.join("other.json"),r#"{"verb":"wake"}"#).unwrap();
        assert_eq!(deploy_requests_in(&root).unwrap(),vec![root.join("deploy.json")]);
        assert!(root.join("deploy.json").exists());
        std::fs::write(root.join("malformed.json"),"broken").unwrap();
        assert!(format!("{:#}",deploy_requests_in(&root).unwrap_err()).contains("unknown_inventory"));
        std::fs::remove_file(root.join("malformed.json")).unwrap();
        std::fs::create_dir(root.join("unreadable.json")).unwrap();
        assert!(format!("{:#}",deploy_requests_in(&root).unwrap_err()).contains("unreadable"));
        assert!(root.join("deploy.json").exists());
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(test)]
mod request_verb_tests {
    use super::*;

    /// A question must not create durable state, and an unknown verb must not either. Falsifies the
    /// behaviour measured on 2026-10-02: `wa-sentinel request --help` wrote a request file with
    /// `verb: "--help"`, and the worker's own refusal (`unknown verb "--help"`) moved that file into
    /// `<sentinel>/failed/` - state created by asking what a command does.
    #[test]
    fn a_help_or_unknown_request_verb_writes_no_durable_state() {
        // The sentinel directory is derived from `WASM_AGENT_HOME`, which is process-global.
        let _alone=ENV_LOCK.lock().unwrap_or_else(|poisoned|poisoned.into_inner());
        let home=std::env::temp_dir().join(format!("wa-request-verb-{}",std::process::id()));
        let _=std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).expect("temp home");
        let previous=std::env::var("WASM_AGENT_HOME").ok();
        std::env::set_var("WASM_AGENT_HOME",&home);
        let written=|| ["requests","claimed","done","failed"].iter()
            .map(|folder| std::fs::read_dir(sentinel_dir().join(folder)).map(|entries|entries.count()).unwrap_or(0))
            .sum::<usize>();
        for verb in ["--help","-h","help",""] {
            request(&[verb.to_string()])
                .unwrap_or_else(|error| panic!("request {verb:?} must print usage, not fail: {error:#}"));
            assert_eq!(written(),0,"`request {verb:?}` wrote a request file");
        }
        for verb in ["deploi","RESTART","--version"] {
            let error=request(&[verb.to_string()]).expect_err("an unknown verb must be refused");
            assert!(error.to_string().contains("unknown request verb"),"{error:#}");
            assert_eq!(written(),0,"`request {verb:?}` wrote a request file");
        }
        // The refusal above is about the verb and not about the box: a known verb still writes exactly one
        // request, which is what makes the two assertions above mean something.
        request(&["wake".to_string(),"--session".to_string(),"fixture".to_string()])
            .expect("a known verb must still be accepted");
        assert_eq!(written(),1,"a known verb must still write one request");
        match previous {
            Some(value)=>std::env::set_var("WASM_AGENT_HOME",value),
            None=>std::env::remove_var("WASM_AGENT_HOME"),
        }
        let _=std::fs::remove_dir_all(&home);
    }

    /// The same door, one file over. Falsifies the reviewer's `trigger-verb-parity` finding: `fire()` used to
    /// write whatever verb `triggers.json` named, so a typo produced a durable request whose only outcome was
    /// the worker's `unknown verb` refusal - the defect this delivery fixed at the command line.
    #[test]
    fn a_trigger_with_an_unknown_verb_writes_no_durable_state() {
        let _alone=ENV_LOCK.lock().unwrap_or_else(|poisoned|poisoned.into_inner());
        let home=std::env::temp_dir().join(format!("wa-trigger-verb-{}",std::process::id()));
        let _=std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).expect("temp home");
        let previous=std::env::var("WASM_AGENT_HOME").ok();
        std::env::set_var("WASM_AGENT_HOME",&home);
        let requests=|| std::fs::read_dir(sentinel_dir().join("requests")).map(|entries|entries.count()).unwrap_or(0);
        fire(&json!({"verb":"restartt","reason":"a typo in triggers.json"}),"fixture.json");
        assert_eq!(requests(),0,"a trigger with an unknown verb wrote a request");
        // The audit line is what remains, and it names the verb the file asked for.
        let log=std::fs::read_to_string(sentinel_dir().join("sentinel.log")).unwrap_or_default();
        assert!(log.contains("triggers-bad-verb"),"the refusal must be recorded: {log}");
        assert!(log.contains("restartt"),"the record must name the verb: {log}");
        // A known verb still fires, so the refusal above is about the verb and not about triggers.
        fire(&json!({"verb":"wake","session":"fixture","prompt":"fixture"}),"fixture.json");
        assert_eq!(requests(),1,"a trigger with a known verb must still write one request");
        match previous {
            Some(value)=>std::env::set_var("WASM_AGENT_HOME",value),
            None=>std::env::remove_var("WASM_AGENT_HOME"),
        }
        let _=std::fs::remove_dir_all(&home);
    }
}

#[cfg(test)]
mod unit_owner_tests {
    /// One node, one supervisor (#101). A systemd unit that runs *this* install owns serve, so the
    /// watcher must ask the unit; `loaded` alone is not ownership, and neither is a unit from another
    /// install (the 61,117-restart incident). Both negative controls are the point of the test.
    #[test]
    fn a_unit_owns_serve_only_when_it_runs_this_install() {
        let binary = std::path::Path::new("/home/ubuntu/.local/bin/wa");
        assert_eq!(
            super::unit_ownership(
                "wa-serve.service",
                "loaded",
                "{ path=/home/ubuntu/.local/bin/wa ; argv[]=/home/ubuntu/.local/bin/wa serve --port 8799 --client-port 8800 }",
                binary
            ),
            super::Ownership::Unit("wa-serve.service".into()),
            "a loaded unit that runs this install owns serve"
        );
        assert_eq!(super::unit_ownership("wa-serve.service", "not-found", "", binary), super::Ownership::Spawn);
        assert_eq!(
            super::unit_ownership(
                "wa-serve.service",
                "loaded",
                "{ path=/home/ubuntu/.local/share/wasm-agent/wa ; argv[]=/home/ubuntu/.local/share/wasm-agent/wa serve }",
                binary
            ),
            super::Ownership::Spawn
        );
    }
}

#[cfg(test)]
mod reap_tests {
    /// The regression: a node the sentinel had killed but not reaped is a zombie, still listed in /proc,
    /// and `pid_alive` said "alive" - so the next restart waited 10 s and refused.
    #[cfg(target_os="linux")]
    #[test]
    fn a_killed_unreaped_child_is_not_alive() {
        let mut child = std::process::Command::new("sleep").arg("30").spawn().expect("spawn sleep");
        let pid = child.id();
        assert!(super::pid_alive(pid));
        child.kill().expect("kill");
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert!(std::path::Path::new(&format!("/proc/{pid}")).exists(), "still a zombie: not yet reaped");
        assert!(!super::pid_alive(pid), "a zombie is dead");
        let _ = child.wait();
    }

}
