//! An operation owns execution, output, cancellation and settlement. A job is an automation rule,
//! not a process. See docs/OPERATIONS.md. No model, Lua state, HTTP or UI is needed to supervise it.
mod process;
#[cfg(target_os="linux")]
mod surface;
pub mod blocked;
pub mod shell_env;
mod redact;
mod index;
mod legacy;
pub mod quarantine;
use process::Process;
use redact::Redactor;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{self, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Condvar, Mutex, OnceLock,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

/// Names a tool or operation child must **never** inherit from the node's own environment.
///
/// The node's environment holds its provider credentials and its admin tokens, and `Command` passes the
/// environment on unless somebody says otherwise - so the `bash` tool, an `operation start` and a hook
/// command could read the node's own keys with `env`, print them into their output (which is captured in
/// a transcript) and use them. That is session isolation's finding 5, and the fix is here because this is
/// the one boundary every tool child crosses (`Spec::env` is *added* on top - a tool explicitly granted a
/// name gets it back by naming it in `spec.env`, which is applied after the removal).
///
/// The list is a policy, not a secret: a `*_API_KEY` name is denied by shape, and the rest by exact name.
/// Anything added here must also be named in `docs/missions/reports/session-isolation.md`.
/// The git-environment rule moved to a leaf crate the node can link on its own.

/// The `GIT_*` names a tool child may keep: every one of them changes how git behaves, none of them can
/// choose a repository, an index or a working tree.
///
/// MEASURED 24/11 (`docs/missions/reports/session-isolation-git.md`): a commit made by the deploy-hold
/// worker landed in another live session's worktree - 783ae80c in whatsapp-read's `wt47`, carrying that
/// worktree's staged `components.lock` and its HEAD, while the command itself said `cd <its own wt> &&
/// git commit`. An explicit `cd` beats any working directory, so only git's own environment can do that,
/// and this was the boundary that let it through: the child inherited the node's environment minus
/// `DENY_ENV`, which names credentials and no git variable at all. Git exports `GIT_DIR` and
/// `GIT_INDEX_FILE` to every hook it runs, so a node started from under a git hook hands them to every
/// session it serves - for the life of that node, in every worktree at once.
///
/// The rule is the FAMILY, not a list of the names we know: a `GIT_*` name this list does not carry is
/// withheld, so a name git invents next year cannot re-open it. Withheld today, by shape:
/// `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`,
/// `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_NAMESPACE`, `GIT_PREFIX`, `GIT_QUARANTINE_PATH`,
/// `GIT_CEILING_DIRECTORIES`, `GIT_DISCOVERY_ACROSS_FILESYSTEM`, `GIT_GRAFT_FILE`, `GIT_SHALLOW_FILE`.
/// A session that needs one of those says so in the command (`git --git-dir=... --work-tree=...`) where
/// its own transcript shows it, instead of inheriting it from a machine.
///
/// What is kept, and why each is not a way to pick a repository: the config SOURCE
/// (`GIT_CONFIG_GLOBAL`/`_SYSTEM`/`_NOSYSTEM`/`_PARAMETERS`/`_COUNT`/`_KEY_*`/`_VALUE_*`) - measured
/// 24/11, `core.worktree` in a global config or in `GIT_CONFIG_PARAMETERS` does NOT move
/// `rev-parse --show-toplevel`, git reads it from the repository's own config; the transport
/// (`GIT_SSH*`); the prompt (`GIT_TERMINAL_PROMPT`, `GIT_ASKPASS`); the pager/editor and the trace
/// switches. The identity and date names are NOT kept: a commit's author is the repository's
/// configured identity (`AGENTS.md`), and a name or date inherited from a hook would stamp a session's
/// commit with something nobody asked for.
pub const GIT_ENV_KEEP: &[&str] = &[
    "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT", "GIT_TERMINAL_PROMPT", "GIT_ASKPASS", "GIT_SSH", "GIT_SSH_COMMAND",
    "GIT_SSH_VARIANT", "GIT_PAGER", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_MERGE_AUTOEDIT",
    "GIT_MERGE_VERBOSITY", "GIT_FLUSH", "GIT_ADVICE", "GIT_OPTIONAL_LOCKS", "GIT_TRACE",
    "GIT_TRACE_PACKET", "GIT_TRACE_PERFORMANCE", "GIT_TRACE_SETUP", "GIT_TRACE_SHALLOW",
    "GIT_TRACE_CURL", "GIT_TRACE_CURL_NO_DATA", "GIT_TRACE2", "GIT_TRACE2_EVENT",
    "GIT_TRACE2_PERF", "GIT_TRACE_REDACT",
];
/// Remove the git names that choose a repository from a command the NODE runs itself (disk.rs reads a
/// worktree and removes one through `git -C <path>`), before it is spawned.
///
/// The tool child is scrubbed at its own spawn (`scrub_inherited_env`); the node's own git calls were not,
/// and they are the more dangerous half: `git -C <worktree> worktree remove --force` with a `GIT_DIR`
/// inherited from a hook removes a DIFFERENT worktree's registration, and a change list read through it
/// shows another session's files. One rule, both callers: whatever `GIT_ENV_KEEP` does not carry is gone.
pub fn scrub_git_env(command: &mut std::process::Command) {
    for (name, _) in std::env::vars_os() {
        let name = name.to_string_lossy().to_string();
        if git_env_withheld(&name.to_ascii_uppercase()) { command.env_remove(&name); }
    }
}
/// Is this a `GIT_*` name a tool child must not inherit? The keep list is consulted by exact name for the
/// listed names, and by prefix for the two families git spells per entry (`GIT_CONFIG_KEY_<n>` and
/// `GIT_CONFIG_VALUE_<n>`, which a config count indexes).
fn git_env_withheld(name: &str) -> bool {
    if !name.starts_with("GIT_") {
        return false;
    }
    !GIT_ENV_KEEP.iter().any(|kept| *kept == name) && !git_config_entry(name)
}
/// `GIT_CONFIG_KEY_<n>` / `GIT_CONFIG_VALUE_<n>`: the entries `GIT_CONFIG_COUNT` indexes. Kept with the count
/// (measured 14/12: the count was kept and its entries withheld, so every git command a child ran on a node
/// whose environment configures git this way failed with "missing config key GIT_CONFIG_KEY_0" - 19 land
/// and release rows red at their fixture's `git init`).
fn git_config_entry(name: &str) -> bool {
    ["GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"].iter().any(|family| {
        name.strip_prefix(family).is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    })
}
/// Say it once per (name, serving pid): the node's own environment carries a git name that could choose the
/// repository every child of it commits in (see `GIT_ENV_KEEP`). Naming the serving pid and its command line
/// is the point - the next occurrence names its own source instead of costing an investigation like the one
/// in `docs/missions/reports/session-isolation-git.md`.
fn report_git_env_withheld(name: &str) {
    let key = format!("{}|{}", std::process::id(), name);
    let reported = REPORTED_GIT_ENV.get_or_init(|| Mutex::new(std::collections::HashSet::new()));
    let mut seen = match reported.lock() { Ok(guard) => guard, Err(poisoned) => poisoned.into_inner() };
    if !seen.insert(key) {
        return;
    }
    drop(seen);
    eprintln!(
        "[tool-env] withheld {name} from a tool child: this node's own environment carries it, and it can point a git command at another repository - the child runs with it removed, whatever directory it cd's into. Reported once per name and serving process: pid {} cmdline {}",
        std::process::id(),
        serving_cmdline()
    );
}

/// THE NODE'S HALF OF THE REPORT (29/11). Since 03579b19c (26/11) the children are spawned by
/// `wa-operations-supervisor`, a separate program whose stderr is its own log, so the line
/// `scrub_inherited_env` writes named the supervisor's pid and went to a file nobody reads - and the node
/// that carries the git name, the process an investigation needs, said nothing. The node calls this as it
/// hands a start to the supervisor: the same rule, the same once-per-(name, pid) line, on the node's stderr.
pub fn report_inherited_git_env() {
    for (name, _) in std::env::vars_os() {
        let name = name.to_string_lossy().to_string();
        if denied_env(&name) && git_env_withheld(&name.to_ascii_uppercase()) {
            report_git_env_withheld(&name);
        }
    }
}

pub const DENY_ENV: &[&str] = &[
    "WA_VAULT_ADMIN_TOKEN",
    "WASM_AGENT_VAULT_ADMIN_TOKEN",
    "WASM_AGENT_PROMPT_CACHE_KEY",
    "WASM_AGENT_LLM_API_KEY",
    "GH_TOKEN",
    "GITHUB_TOKEN",
    // Also denied by shape ("*_TOKEN"), and kept here so the report can name it exactly: a provider that
    // hands its credential in ANTHROPIC_AUTH_TOKEN must not be readable from a tool child.
    "ANTHROPIC_AUTH_TOKEN",
];

/// The deny SHAPES: a name this node's policy has not re-granted is withheld when it ends in one of these.
///
/// A list of exact names is a list that is always one release behind: every new provider invents a
/// variable ("*_API_KEY", "*_TOKEN"), and a session could read a model's own key by printing "env" in a
/// bash child. The shape is the rule; DENY_ENV only names what the shape cannot reach (a "*_KEY" that is
/// not an API key) and what must stay listed for a reader and for the report.
pub const DENY_ENV_SUFFIXES: &[&str] = &[
    "_API_KEY", "_TOKEN", "_SECRET", "_PASSWORD",
    // The two AWS/GCP spellings that carry a credential and end in neither "key" nor "token" (item 7):
    // `AWS_SECRET_ACCESS_KEY` ends in "_ACCESS_KEY", and a `*_PRIVATE_KEY` is a signing key by name.
    "_SECRET_ACCESS_KEY", "_PRIVATE_KEY",
];


/// The node's own re-grant: the names its policy lists under "tool_env_allow" in policy.json.
///
/// Process-wide because the policy is: one node, one file, one answer for every child it starts
/// (rust/wa-capabilities reads the file and calls set_env_allow once, on the manager it builds).
static ENV_ALLOW: OnceLock<Vec<String>> = OnceLock::new();

pub fn set_env_allow(names: Vec<String>) {
    let normalized: Vec<String> = names.iter().map(|name| name.trim().to_ascii_uppercase())
        .filter(|name| !name.is_empty()).collect();
    let _ = ENV_ALLOW.set(normalized);
}

fn env_allow() -> &'static [String] {
    ENV_ALLOW.get().map(Vec::as_slice).unwrap_or(&[])
}

/// Is this environment name one the node keeps to itself? Exact names above, plus every provider key,
/// which is the one shape that keeps working when a new provider appears.
pub(crate) fn denied_env(name: &str) -> bool {
    let upper = name.to_ascii_uppercase();
    let named = upper == "API_KEY"
        || DENY_ENV_SUFFIXES.iter().any(|suffix| upper.ends_with(suffix))
        || DENY_ENV.iter().any(|denied| *denied == upper)
        // A git name that could choose the repository, the index or the working tree is withheld by
        // FAMILY (see `GIT_ENV_KEEP`): that is the class of accident where one session's command
        // commits in another session's worktree.
        || git_env_withheld(&upper);
    // A per-node allow-list re-grants the exact names its operator listed, and nothing by shape: an
    // allowed GH_TOKEN does not allow every *_TOKEN name.
    named && !env_allow().iter().any(|allowed| *allowed == upper)
}

/// The names this node's own environment carries that a tool child will NOT inherit, in a stable order.
///
/// The notice a caller reads has to name the variable and where to re-grant it, or an openclaw node whose
/// "gh" needs GH_TOKEN sees only "it is set in my shell and not in the child" and has nothing to act on.
/// Empty when the node has no secret in its environment (the ordinary case).
pub fn withheld_env() -> Vec<String> {
    let mut names: Vec<String> = std::env::vars_os()
        .map(|(name, _)| name.to_string_lossy().to_string())
        .filter(|name| !name.is_empty() && denied_env(name))
        .collect();
    names.sort();
    names.dedup();
    names
}

/// The sentence an operation carries when the node withheld something from it.
pub fn withheld_note(names: &[String]) -> String {
    let what = if names.len() == 1 {
        "this node's own environment carries it, and it matches the tool environment deny rule"
    } else {
        "this node's own environment carries them, and they match the tool environment deny rule"
    };
    format!("withheld_from_tool_children: {} - {}. To hand one to tool children on this node, list its exact name in policy.json under tool_env_allow (a shape is never re-granted, only the name you list).", names.join(", "), what)
}


/// The `GIT_*` names this serving process has already reported, so a node that hands its children a redirect
/// says so ONCE per name instead of on every spawn (a session starts hundreds of children a minute, and a
/// line per spawn would bury the node's own log). The key carries the pid as well as the name: the report is
/// about ONE serving process, and a restarted node owes its reader the line again.
static REPORTED_GIT_ENV: OnceLock<Mutex<std::collections::HashSet<String>>> = OnceLock::new();

/// This process's own command line, so a reader of the log line can tell WHICH node exported the name.
/// `/proc/self/cmdline` is NUL-separated and is what the kernel records; the argument list is the fallback
/// for a platform without it.
fn serving_cmdline() -> String {
    #[cfg(target_os = "linux")]
    {
        if let Ok(raw) = std::fs::read("/proc/self/cmdline") {
            let text = String::from_utf8_lossy(&raw).replace('\0', " ");
            let text = text.trim().to_string();
            if !text.is_empty() {
                return text;
            }
        }
    }
    std::env::args().collect::<Vec<_>>().join(" ")
}


/// Remove the denied names from a child's inherited environment. Called by both platform spawns before
/// `spec.env` is applied, so a granted name can still be handed over explicitly.
/// The same scrub for a command this crate does not spawn: the CLI's `!` mode runs the reader's command in the
/// foreground of the terminal (`host.terminal_run`), and the node's secrets stay out of it all the same.
pub fn scrub_env(command: &mut std::process::Command) { scrub_inherited_env(command) }

#[allow(dead_code)]
/// The variable a session's operation carries its session id in (factory-boring item 10). Read by
/// `scripts/lib/lane-guard.mjs` callerSession and `lua/core/factory_door.lua`; not a lane marker
/// (`LANE_MARKERS`): it says which session asked, not that the caller was spawned.
pub const OPERATION_SESSION_ENV: &str = "WA_OPERATION_SESSION";

/// The session id an operation's process carries, or None for a sessionless one (then the name is
/// removed, so no process inherits a stale id from the node that started it).
pub(crate) fn operation_session_env(spec: &Spec) -> Option<&str> {
    let session = spec.session.trim();
    if session.is_empty() || session.contains('\0') { None } else { Some(session) }
}

pub(crate) fn scrub_inherited_env(command: &mut std::process::Command) {
    for (name, _) in std::env::vars_os() {
        let name = name.to_string_lossy().to_string();
        if denied_env(&name) {
            command.env_remove(&name);
            // A git name that could choose a repository is also SAID, once per serving process, with the pid
            // and command line of the node that carries it.
            if git_env_withheld(&name.to_ascii_uppercase()) { report_git_env_withheld(&name); }
        }
    }
}

const CLEANUP_MS: u64 = 1000;

/// The longest a stopped operation may take to settle after its own deadline - and the reason a waiter's
/// alarm (the `overdue` flag below) is not allowed to ring before it has run out
/// (change/bash-field-parity-timeout-race, #286).
///
/// ONE OWNER NAMES THE TIMEOUT OUTCOME: the operation's own settle answers `deadline_exceeded`, and this is
/// the whole allowance it is given to do that once the deadline has passed, built from the parts the
/// supervisor actually spends, so it cannot drift from them:
///   * the poll that notices the deadline (at most one idle poll, IDLE_POLL_CEILING_MS),
///   * stopping the process group (STOP_GRACE_MS, then the survivor look, SURVIVOR_LOOK_MS),
///   * draining what the command left behind (CLEANUP_MS, measured from the stop).
const SETTLE_AFTER_DEADLINE_MS: u64 =
    IDLE_POLL_CEILING_MS + process::STOP_GRACE_MS + process::SURVIVOR_LOOK_MS + CLEANUP_MS;

/// How long past that allowance a waiter may call the supervisor stuck.
///
/// The flag it feeds (`overdue`) is relayed as `operation_supervisor_overdue` by the foreground bash loop
/// (rust/wa-operations-runner), the `operation` await, and lua/core/codemode_pending.lua. It used to be
/// CLEANUP_MS alone - that is, `deadline + CLEANUP_MS`, which is EARLIER than the settle allowance above by
/// the whole cost of the stop - so a command that used its drain allowance answered "the supervisor is
/// overdue" to one poll and `deadline_exceeded` to the next. MEASURED 01/12 (mission
/// bash-field-parity-timeout-race, #286): the `timeout_seconds = 1` row of scripts/test-bash-field-parity.lua
/// got one code on one route and the other code on the next, red twice in the landing queue and green
/// twice on main. The alarm keeps its meaning - the supervisor has stopped making progress - and only its
/// ORDER changes: a whole further cleanup allowance, so a busy machine can lose a second of wall time to
/// other work and the operation still names its own outcome first.
const OVERDUE_MARGIN_MS: u64 = CLEANUP_MS;

/// The ceiling of the supervisor's idle poll (see the backoff in `execute`): 5 ms while output flows,
/// backing off to this while a long command is silent.
const IDLE_POLL_CEILING_MS: u64 = 25;

/// How many operations one node tracks at once, live or not yet retired (18/11 round 2, finding 6).
///
/// The registry used to grow until nothing could be retired and then answer no bound at all: a settled
/// operation stayed in the map until an admission happened to find 128 entries, and 128 unsettled ones
/// had no ceiling. Now every admission retires the settled entries whose state is already on disk, and
/// past this many tracked operations the answer is a named refusal BEFORE anything is created - so work
/// is never half-admitted, and 16 code-mode handles per session, each starting a few operations, fit
/// with room for the node's own shells.
const MAX_TRACKED: usize = 128;

/// How long a wait sleeps before it polls an operation this process does not own (review r2, item 2).
///
/// An operation in this process has a condvar and is woken the instant it settles; one that is not has
/// only a file to read, so the wait has to be the clock. 100 ms is short enough that a settling
/// operation is noticed at once by a human reading the transcript and long enough that a long wait is
/// four syscalls a second instead of a saturated core. The floor keeps a zero budget from spinning.
pub const FOREIGN_POLL_MIN: Duration = Duration::from_millis(100);
pub const FOREIGN_POLL_MAX: Duration = Duration::from_millis(1000);

pub const COMMAND_OUTPUT_IDLE_MS: u64 = 100;
const VIEW_BYTES: usize = 24 * 1024;
const MAX_ACTIVE: usize = 8;
/// How many of those slots ONE session may hold.
///
/// The cap was node-wide only, so a single session could take all 8 and every other session's shell was
/// refused `operation_capacity` until one of them settled - and a read-MCP session holds a slot for up to
/// 3600 s (session isolation, finding 7).
///
/// TWO THINGS, and the first round implemented only the first: (a) a share of 6 for the session that asks
/// (a sessionless start counts against its runtime owner instead of against nobody), and (b) two slots that
/// no workload may occupy at all (CONTROL_RESERVE), admitted only for a start marked control - which is
/// how "cancel the runaway" is still possible while every session holds its share. The queue itself is
/// untouched: this is an admission check, not a scheduler.
const PER_SESSION_MAX: usize = MAX_ACTIVE - CONTROL_RESERVE;

/// The slots a workload may never take and a control call may: the node's own status/list/cancel and its
/// short reads are admitted into these two while every other start is refused.
const CONTROL_RESERVE: usize = 2;

/// How long a start may run and still be a CONTROL call.
///
/// The reserve exists so the node can still ask a short question while every workload slot is busy; it is
/// not a parking space for long work (session isolation, item 4 round 4). A read-MCP session holds its
/// process for up to 3600 s, and the first version of the reserve marked it `control=true` - so a
/// connector's read session could occupy the whole reserve for an hour, and the "cancel the runaway"
/// path had nothing left to run in. A start past this bound is a WORKLOAD whatever it asks for, with its
/// own share and its own cap.
pub const CONTROL_MAX_SECONDS: u64 = 60;
static SEQUENCE: AtomicU64 = AtomicU64::new(0);
#[derive(Clone)]
pub struct Spec {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: String,
    /// Trusted dispatcher provenance; absent for legacy/native callers.
    pub cwd_requested: Option<String>,
    pub cwd_source: Option<String>,
    /// Required bindings must never use the legacy missing-directory fallback.
    pub require_cwd: bool,
    pub env: Vec<(String, String)>,
    pub timeout: Duration,
    pub output_limit: usize,
    pub owner: String,
    /// The **session** that asked for this work, when one did, recorded beside the owner.
    ///
    /// `owner` is the runtime's own identity for the work (`run:<run id>` for a served run,
    /// `worker:<n>` for a shell outside one, a child session's id for a subagent task). None of those
    /// is the conversation the work was asked in, and the conversation is what owns the surface
    /// (session isolation, findings 1 and 2): another session may not read, wait on or cancel it. Empty
    /// means nobody can claim it, and an operation nobody can claim is nobody's - unknown is not yes.
    pub session: String,
    /// When a foreground shell exits leaving live descendants, adopt them as a running
    /// operation instead of failing. Off by default: a deliberately started operation is
    /// already background, and only the `bash` tool wants this.
    pub promote_descendants: bool,
    /// Is this operation backgrounded - work nobody is waiting for? Only a backgrounded command runs at
    /// low CPU priority (18/11 round 2, finding 9): a call the caller actively awaits keeps the node's
    /// own priority, because it is competing with nothing but the work that asked for it.
    pub background: bool,
    /// Text fed to the command's standard input, then closed (`bash {stdin=...}`). `None` means the
    /// child's stdin is the null device, which is what every start had before this field existed. The
    /// caller bounds the text (lua/core/tools.lua, STDIN_MAX_BYTES); this side only carries it.
    pub stdin: Option<String>,
    /// WHERE THE STOP FACTS GO, when the caller named a record (28/11, the orchestrator's decision: the runner
    /// writes them). The one owner of the process is the only place that OBSERVES the signal and the survivors,
    /// so it is the only place that can say how the group ended without asking the caller to wait. Absent for
    /// every operation nobody pointed at a record: nothing is written and nothing changes.
    pub stop_record: Option<std::path::PathBuf>,
    /// This start is a CONTROL call: the node's own short read (an MCP connector read, a catalogue
    /// probe), not a workload. It is the only kind of start admitted into the two reserved slots, so a
    /// session that holds its whole share cannot stop the node from asking a question
    /// (session isolation, finding 7). Set by the node's own read paths, never by a model argument.
    pub control: bool,
}
impl Spec {
    pub fn command(program: impl Into<String>, args: Vec<String>) -> Self {
        Self {
            program: program.into(),
            args,
            cwd: String::new(),
            cwd_requested: None,
            cwd_source: None,
            require_cwd: false,
            env: vec![],
            timeout: Duration::from_secs(300),
            output_limit: 8 * 1024 * 1024,
            owner: String::new(),
            session: String::new(),
            promote_descendants: false,
            background: false,
            stdin: None,
            stop_record: None,
            control: false,
        }
    }
}
/// The node's running operations, and the gate a new one waits on (18/11, item 1.6 of
/// change/harness-next-a).
///
/// MAX_ACTIVE is the node's CPU cap: past it a new operation used to be REFUSED with
/// operation_capacity, which threw away work the caller had already planned while the process it
/// wanted was only waiting for a core. It now QUEUES: the operation is admitted (durably, with its
/// receipt) and its supervisor waits here for a slot, recording state:"queued" and queued_ms so the
/// wait is visible, and giving the wait back to its own deadline so a queued command is not already
/// half-expired when it starts. Only a cancel or a queue wait longer than the operation's own deadline
/// ends a queued operation, and each of those is named.
static RUNNING: Mutex<usize> = Mutex::new(0);
static FREED: Condvar = Condvar::new();
struct Slot;
impl Slot {
    /// Take one of the node's slots, waiting for one if all of them are busy. The entry carries the
    /// cancel flag and the deadline, and the wait is recorded on the operation as it happens.
    fn acquire(entry: &Arc<Entry>, dir: &Path, control: bool) -> io::Result<Slot> {
        let queued_at = Instant::now();
        let mut announced = false;
        // TWO SLOTS NO WORKLOAD MAY TAKE, decided in the queue rather than by refusing the start: the
        // per-session share alone did not keep the node able to ask a question (two sessions at four each
        // fill all eight while neither is over its share), and refusing a workload at admission threw
        // away work the queue exists to keep. So a workload waits while only CONTROL_RESERVE slots are
        // left, and a CONTROL start - the node's own short read - may take them (session isolation,
        // item 7 round 2). This is the reserve's one home: it is the same gate for every caller.
        let ceiling = if control { MAX_ACTIVE } else { MAX_ACTIVE - CONTROL_RESERVE };
        loop {
            let mut running = RUNNING.lock().map_err(error)?;
            if *running < ceiling {
                *running += 1;
                drop(running);
                let queued_ms = queued_at.elapsed().as_millis() as u64;
                if queued_ms > 0 {
                    // The queue is not the command's fault: give the wait back to its deadline so a
                    // command that sat in the queue still gets the time it was promised.
                    entry.deadline_ms.fetch_add(queued_ms, Ordering::AcqRel);
                    let mut state = entry.state.lock().unwrap_or_else(|e| e.into_inner());
                    state["queued_ms"] = json!(queued_ms);
                    if state["state"] == "queued" {
                        state["state"] = json!("accepted");
                    }
                    let snapshot = state.clone();
                    drop(state);
                    let _ = atomic_json(&dir.join("state.json"), &snapshot);
                    let _ = entry.index.record(&snapshot);
                }
                return Ok(Slot);
            }
            if !announced {
                announced = true;
                let mut state = entry.state.lock().unwrap_or_else(|e| e.into_inner());
                state["state"] = json!("queued");
                state["queued_because"] = json!("operation_capacity");
                state["queue_depth"] = json!(*running);
                state["queue_limit"] = json!(ceiling);
                if !control && *running >= MAX_ACTIVE - CONTROL_RESERVE {
                    state["queue_reserve"] = json!(CONTROL_RESERVE);
                    state["queue_reserve_note"] = json!(format!(
                        "{} of {MAX_ACTIVE} operation slots are in use and {CONTROL_RESERVE} of them are kept for control calls (status, list, cancel, short reads); this operation waits for a workload slot to free", *running));
                }
                let snapshot = state.clone();
                drop(state);
                let _ = atomic_json(&dir.join("state.json"), &snapshot);
                let _ = entry.index.record(&snapshot);
            }
            if entry.cancel.load(Ordering::Acquire) {
                return Err(error("cancelled"));
            }
            if entry.started.elapsed()
                >= Duration::from_millis(entry.deadline_ms.load(Ordering::Acquire))
            {
                return Err(error("operation_queue_timeout"));
            }
            drop(FREED.wait_timeout(running, Duration::from_millis(250)).map_err(error)?);
        }
    }
}
impl Entry {
    /// What this operation is waiting on, when the kernel can say (item 1, 23/11): `None` when it is
    /// simply running, which is the honest answer for work that is computing.
    ///
    /// Cached for `BLOCKED_SCAN` because `snapshot` is called on every 25 ms wait slice of a foreground
    /// call, and a /proc scan per slice would be a cost nobody asked for. The cache is per operation and
    /// the answer is recomputed after the interval, so a waiter that gives up one lock and queues behind
    /// another is followed within a second.
    fn blocked_reason(&self) -> Option<Value> {
        let mut cache = self.blocked.lock().ok()?;
        if let Some((at, held)) = cache.as_ref() {
            if at.elapsed() < BLOCKED_SCAN {
                return held.clone();
            }
        }
        let pid = self
            .owned_child
            .lock()
            .ok()?
            .as_ref()
            .and_then(|child| child["process_id"].as_u64())?;
        let found = blocked::lock_wait(pid as u32);
        *cache = Some((Instant::now(), found.clone()));
        found
    }
}
impl Drop for Slot {
    fn drop(&mut self) {
        if let Ok(mut running) = RUNNING.lock() {
            *running = running.saturating_sub(1);
        }
        FREED.notify_all();
    }
}
struct Entry {
    #[cfg(target_os="linux")]
    surface: Mutex<Option<surface::Channel>>,
    owned_child: Mutex<Option<Value>>,
    index: Arc<index::Index>,
    cancel: AtomicBool,
    /// Lower this operation's CPU priority as soon as it is spawned (18/11 round 3, item 5). A code
    /// mode call that goes pending asks for this before the supervisor has necessarily spawned the
    /// child - a wait_s:0 call goes pending at once - so the request is a flag the spawn site reads,
    /// not a call that has to win a race with the start.
    demote: AtomicBool,
    /// Was this start the node's own short read? Only such a start may take the two slots a workload
    /// waits for (session isolation, item 7 round 2). Read by the queue, which runs on the supervisor
    /// thread after the Spec is gone.
    control: bool,
    state: Mutex<Value>,
    settled: Condvar,
    started: Instant,
    /// Milliseconds. Mutable because adopting a descendant tree extends the deadline,
    /// and `snapshot` must read it without taking the state lock.
    deadline_ms: AtomicU64,
    /// What this operation's process tree is parked on, and when it was last looked at (item 1, 23/11).
    /// A /proc scan on every 25 ms wait slice would be a cost nobody asked for, so the answer is kept for
    /// `BLOCKED_SCAN` and recomputed after it: a lock wait lasts minutes, and one scan per second still
    /// follows a waiter that moves to another lock.
    blocked: Mutex<Option<(Instant, Option<Value>)>>,
}
#[derive(Clone)]
pub struct Manager {
    index: Arc<OnceLock<Arc<index::Index>>>,
    root: PathBuf,
    entries: Arc<Mutex<HashMap<String, Arc<Entry>>>>,
    /// The node's own secret values, redacted from every operation's output before it is
    /// written or returned. Empty unless a caller opts in with `with_env_secrets`.
    secrets: Arc<Vec<Vec<u8>>>,
    /// The directory a shell may start in when the caller's directory is gone. `None` means the
    /// environment's home, resolved when a substitution is actually needed.
    fallback: Option<PathBuf>,
    /// The registry ceiling this manager enforces (MAX_TRACKED unless a test asks for a smaller one).
    tracked_limit: usize,
}
/// How long one answer about a blocked process tree is reused (item 1, 23/11). A lock wait lasts minutes,
/// so a second is fresh enough, and it keeps a 25 ms wait loop from scanning /proc forty times a second.
const BLOCKED_SCAN: Duration = Duration::from_secs(1);

fn error(message: impl ToString) -> io::Error {
    io::Error::other(message.to_string())
}
/// What a shell will actually start in, and what to say when that is not what the caller named.
///
/// A caller names either a recorded directory (`Spec.cwd`) or nothing at all, meaning "the node's
/// own working directory". Both can stop existing while the process that recorded them keeps
/// running: a session worktree is released, a deploy worktree is pruned, and nothing tells the
/// next shell. On unix a shell whose starting directory is gone does not fail cleanly at its
/// command - it prints `shell-init: error retrieving current directory` and then treats every
/// relative path as unresolvable, so work that would have succeeded dies on the way in and the
/// result carries no reason. The directory is therefore decided here, in the one place every
/// caller passes through, and any substitution is recorded on the operation so the result can
/// never look as if the recorded directory had been used.
struct StartDirectory {
    /// What the spawned process gets. Empty still means "inherit the node's own directory".
    used: String,
    /// What the caller named, kept verbatim for the record.
    requested: String,
    /// Present exactly when `used` is not what the caller named.
    substitution: Option<Value>,
}
fn is_usable_directory(path: &Path) -> bool {
    path.is_dir()
}
/// Directories a shell may start in when the caller's is gone, best first: what the host named
/// explicitly (the agent home), then the home the environment reports, then the filesystem root.
fn fallback_candidates(explicit: Option<&Path>) -> Vec<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(path) = explicit {
        candidates.push(path.to_path_buf());
    }
    for key in ["HOME", "USERPROFILE"] {
        if let Ok(value) = std::env::var(key) {
            if !value.trim().is_empty() {
                candidates.push(PathBuf::from(value));
            }
        }
    }
    candidates.push(PathBuf::from("/"));
    candidates
}
fn substitute(requested: &str, reason: &str, detail: &str, explicit: Option<&Path>) -> StartDirectory {
    let used = fallback_candidates(explicit)
        .into_iter()
        .find(|candidate| is_usable_directory(candidate));
    let Some(used) = used else {
        // No candidate directory exists, so there is nothing honest to substitute: the caller's
        // value is kept (the spawn reports its own failure) and the reason is recorded rather
        // than a made-up destination.
        return StartDirectory {
            used: requested.to_string(),
            requested: requested.to_string(),
            substitution: Some(json!({"requested":requested,"used":Value::Null,"reason":reason,"detail":detail})),
        };
    };
    let used = used.to_string_lossy().to_string();
    StartDirectory {
        used: used.clone(),
        requested: requested.to_string(),
        substitution: Some(json!({"requested":requested,"used":used,"reason":reason,"detail":detail})),
    }
}
/// Decide the directory a shell starts in. `node_cwd` is this process's own directory as its
/// caller resolved it, which may be unknown (deleted on unix) or stale; an empty `requested`
/// means the node's own directory.
fn resolve_start_directory(
    requested: &str,
    node_cwd: Option<&Path>,
    explicit_fallback: Option<&Path>,
) -> StartDirectory {
    if !requested.is_empty() {
        let path = Path::new(requested);
        if is_usable_directory(path) {
            return StartDirectory {
                used: requested.to_string(),
                requested: requested.to_string(),
                substitution: None,
            };
        }
        return if path.exists() {
            substitute(
                requested,
                "requested_starting_directory_is_not_a_directory",
                "the starting directory this call recorded is not a directory",
                explicit_fallback,
            )
        } else {
            substitute(
                requested,
                "recorded_starting_directory_missing",
                "the starting directory this call recorded no longer exists",
                explicit_fallback,
            )
        };
    }
    match node_cwd {
        Some(path) if is_usable_directory(path) => StartDirectory {
            used: path.to_string_lossy().to_string(),
            requested: String::new(),
            substitution: None,
        },
        _ => substitute(
            "",
            "node_working_directory_unavailable",
            "this call named no directory and the node's own working directory is gone",
            explicit_fallback,
        ),
    }
}
/// The sentence an operator reads in a result. It names both directories, because "it ran
/// somewhere else" without saying where is the same silence the substitution is meant to break.
fn substitution_note(substitution: &Value) -> String {
    let requested = substitution["requested"].as_str().unwrap_or("");
    let reason = substitution["reason"].as_str().unwrap_or("unknown");
    let detail = substitution["detail"].as_str().unwrap_or("unknown");
    let named = if requested.is_empty() {
        "the node's own working directory".to_string()
    } else {
        requested.to_string()
    };
    match substitution["used"].as_str() {
        Some(used) => format!(
            "cwd_substituted ({reason}): {detail}, so this shell did not start in {named}; it \
             started in {used} instead, and every relative path and command-level cd resolved from \
             {used}, not from the recorded directory."
        ),
        None => format!(
            "cwd_unavailable ({reason}): {detail}, and no fallback directory exists on this node, \
             so the shell was spawned with the recorded directory anyway and may fail before it \
             runs anything."
        ),
    }
}
const TIMING_PHASES: [&str; 6] = [
    "setup_ms",
    "accepted_record_ms",
    "spawn_ms",
    "execution_ms",
    "drain_cleanup_ms",
    "output_sync_ms",
];
fn timing_payload() -> Value {
    json!({"schema_version":1,"clock":"monotonic","complete":false,
        "setup_ms":null,"accepted_record_ms":null,"spawn_ms":null,"execution_ms":null,
        "drain_cleanup_ms":null,"output_sync_ms":null,"measured_ms":0,"unattributed_ms":0,
        "total_ms":0,"final_state_record_excluded":true})
}
fn phase(entry: &Entry, name: &str, elapsed: Duration) {
    entry.state.lock().unwrap()["timing"][name] = json!(elapsed.as_millis() as u64);
}
fn finish_timing(state: &mut Value, total_ms: u64) {
    let measured = TIMING_PHASES
        .iter()
        .filter_map(|name| state["timing"][name].as_u64())
        .fold(0u64, u64::saturating_add);
    let complete = TIMING_PHASES
        .iter()
        .all(|name| state["timing"][name].as_u64().is_some())
        && measured <= total_ms;
    state["timing"]["complete"] = json!(complete);
    state["timing"]["measured_ms"] = json!(measured);
    state["timing"]["unattributed_ms"] = json!(total_ms.saturating_sub(measured));
    state["timing"]["total_ms"] = json!(total_ms);
}
/// The form of `path` a raw Win32 call accepts past MAX_PATH. `std::fs` adds the `\\?\` prefix on its
/// own; a direct `MoveFileExW` does not, so a deep home made the rename fail with ERROR_PATH_NOT_FOUND
/// (os error 3) after the temporary file had been written - a sentinel return delivery under the release
/// gate's private install, 04/11. Only absolute drive or UNC paths long enough to need it are changed;
/// the verbatim form skips `/` and `.` normalisation, so separators are made `\\` first.
#[cfg(windows)]
pub(crate) fn long_path(path: &Path) -> std::ffi::OsString {
    let text = path.as_os_str().to_string_lossy();
    if text.len() < 240 || text.starts_with(r"\\?\") {
        return path.as_os_str().to_owned();
    }
    let text = text.replace('/', "\\");
    if text.as_bytes().get(1) == Some(&b':') && text.as_bytes().get(2) == Some(&b'\\') {
        format!(r"\\?\{text}").into()
    } else if let Some(rest) = text.strip_prefix(r"\\") {
        format!(r"\\?\UNC\{rest}").into()
    } else {
        path.as_os_str().to_owned()
    }
}

#[cfg(all(windows, test))]
mod long_path_tests {
    use super::*;
    #[test]
    fn long_absolute_paths_become_verbatim_and_short_ones_stay() {
        let short = Path::new(r"C:\Users\a\x.json");
        assert_eq!(long_path(short), short.as_os_str());
        let deep = format!(r"C:\Users\Victor\{}\delivery.json", "d".repeat(260));
        assert_eq!(long_path(Path::new(&deep)), std::ffi::OsString::from(format!(r"\\?\{deep}")));
        let mixed = format!("C:/Users/Victor/{}/x.json", "d".repeat(260));
        assert!(!long_path(Path::new(&mixed)).to_string_lossy().contains('/'));
        let unc = format!(r"\\server\share\{}", "d".repeat(260));
        assert!(long_path(Path::new(&unc)).to_string_lossy().starts_with(r"\\?\UNC\server\share\"));
        // The real thing: write past MAX_PATH and read it back.
        let base = std::env::temp_dir().join(format!("wa-long-path-{}", std::process::id()));
        let mut dir = base.clone();
        while dir.as_os_str().len() < 250 { dir = dir.join("segment-of-a-deep-tree"); }
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("delivery-with-a-long-name.json");
        atomic_json(&file, &serde_json::json!({"ok": true})).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), r#"{"ok":true}"#);
        std::fs::remove_dir_all(base).unwrap();
    }
}

/// Is the process that owns this operation still alive?
///
/// The proof is its lease file: the index holds BEGIN EXCLUSIVE on the lease for as long as the process
/// lives, so a lease that cannot be locked belongs to a dead owner. A missing file is dead too. Anything
/// we cannot decide answers FALSE - unknown is not yes, and calling live work lost is the failure this
/// exists to stop.
fn owner_lease_held(root: &Path, boot: &str) -> bool {
    if !boot.starts_with("boot-") || boot.len() > 100
        || !boot.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        return false;
    }
    let path = root.join(format!("{boot}.lease.sqlite"));
    if !path.is_file() { return false; }
    match rusqlite::Connection::open_with_flags(&path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE) {
        Ok(lease) => {
            let _ = lease.busy_timeout(std::time::Duration::ZERO);
            // Locked by a live process means held. If we could take it, that owner is gone.
            lease.execute_batch("BEGIN EXCLUSIVE").is_err()
        }
        Err(_) => false,
    }
}

pub fn atomic_json(path: &Path, value: &Value) -> io::Result<()> {
    let temporary = path.with_extension(format!(
        "{}.{}.tmp",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temporary)?;
    file.write_all(serde_json::to_string(value)?.as_bytes())?;
    file.sync_all()?;
    drop(file);
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        use windows_sys::Win32::Storage::FileSystem::{
            MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
        };
        let from: Vec<u16> = long_path(&temporary).encode_wide().chain(Some(0)).collect();
        let to: Vec<u16> = long_path(path).encode_wide().chain(Some(0)).collect();
        if unsafe {
            MoveFileExW(
                from.as_ptr(),
                to.as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        } == 0
        {
            let e = io::Error::last_os_error();
            let _ = fs::remove_file(temporary);
            return Err(e);
        }
    }
    #[cfg(not(windows))]
    {
        fs::rename(&temporary, path)?;
        File::open(path.parent().unwrap())?.sync_all()?;
    }
    Ok(())
}
impl Manager {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self {
            index: Arc::new(OnceLock::new()),
            root: root.into(),
            entries: Arc::new(Mutex::new(HashMap::new())),
            secrets: Arc::new(Vec::new()),
            fallback: None,
            tracked_limit: MAX_TRACKED,
        }
    }
    /// A manager with a smaller registry ceiling, so a test can reach the ceiling and the refusal
    /// without starting MAX_TRACKED real operations (which would hold every CPU slot the node has and
    /// starve the other tests that run in the same process).
    pub fn with_tracked_limit(root: impl Into<PathBuf>, limit: usize) -> Self {
        let mut manager = Self::new(root);
        manager.tracked_limit = limit.clamp(2, MAX_TRACKED);
        manager
    }
    /// Redact the node's own secret values from every operation's output. The values come
    /// from the process environment, which the host resolved from the config file, so this
    /// sees the same names `lua/core/redact.lua` redacts at the transcript boundary.
    pub fn with_env_secrets(mut self) -> Self {
        self.secrets = Arc::new(redact::env_secrets());
        self
    }
    /// An explicit secret list, for tests and callers that resolve their own values.
    pub fn with_secrets(mut self, secrets: Vec<String>) -> Self {
        self.secrets = Arc::new(secrets.into_iter().map(String::into_bytes).collect());
        self
    }
    /// Name the directory a shell may start in when the caller's directory is gone. The agent
    /// home is the right answer for every caller in this repository, so it is passed explicitly
    /// rather than guessed from the process's own directory - which is the thing that may be gone.
    pub fn with_fallback_cwd(mut self, path: impl Into<PathBuf>) -> Self {
        self.fallback = Some(path.into());
        self
    }
    pub fn start(&self, spec: Spec) -> io::Result<String> {
        self.admit(spec, #[cfg(target_os="linux")] None)
    }

    fn admit(&self, mut spec: Spec, #[cfg(target_os="linux")] surface: Option<surface::Channel>) -> io::Result<String> {
        shell_env::configure_spec(&mut spec)?;
        if spec.timeout.is_zero()
            || spec.timeout > Duration::from_secs(86400)
            || spec.output_limit == 0
            || spec.output_limit > 64 * 1024 * 1024
        {
            return Err(error("invalid_operation_budget"));
        }
        // The starting directory is decided before the accepted record is written, so the record,
        // the output and the result all carry where the shell really ran rather than what was
        // asked for. An omitted cwd records the usable actual node directory;
        // cwd_requested retains the distinction between explicit and inherited cwd.
        if spec.require_cwd && (spec.cwd.is_empty() || !is_usable_directory(Path::new(&spec.cwd))) {
            return Err(error("session_workspace_unavailable: required launch directory is unavailable"));
        }
        let node_cwd = std::env::current_dir().ok();
        let start_directory = resolve_start_directory(
            &spec.cwd,
            node_cwd.as_deref(),
            self.fallback.as_deref(),
        );
        // The directory can disappear between validation and resolution. A required
        // binding must refuse even if the legacy resolver found a usable fallback.
        if spec.require_cwd && start_directory.substitution.is_some() {
            return Err(error("session_workspace_unavailable: required launch directory is unavailable"));
        }
        spec.cwd = start_directory.used.clone();
        // Execution uses the effective directory, but the recorded `cwd` keeps the primary
        // contract (scripts/test-start-directory.lua): a call that named no directory records
        // "", and a call that named one records where it ran. The explicit-request and
        // real-directory distinction is carried by cwd_requested and effective_cwd.
        // ONE exception, and it is the point of it: a call that named no directory but started in the
        // SESSION'S OWN worktree records that worktree. It ran in a real path that another session's
        // release has to know about, and recording "" threw that path away - the row then matched every
        // path or none, depending on who asked (session isolation, item 8 round 2).
        let recorded_cwd = if !start_directory.requested.is_empty() || spec.cwd_source.as_deref() == Some("session_workspace") {
            spec.cwd.clone()
        } else {
            String::new()
        };
        let index = self.index()?;
        // Past MAX_ACTIVE running operations a new one QUEUES in its supervisor (Slot::acquire below)
        // instead of being refused: the caller's work is admitted, recorded and run when a core frees,
        // and the wait is named on the operation. The registry itself stays bounded.
        let limit = self.tracked_limit;
        // WHOSE share this start counts against: the session that asked, or - for a start that names no
        // session (a read-MCP session, a worker, the node's own tooling) - the runtime OWNER it did name.
        // Counting every sessionless start against one bucket, or against nobody, let those starts bypass
        // the share entirely (session isolation, item 7 round 2).
        let cap_key = if !spec.session.is_empty() { spec.session.clone() } else { spec.owner.clone() };
        let mut entries = self.entries.lock().map_err(error)?;
        // A settled operation is retired on the next admission (its state is on disk, so snapshot, wait,
        // read and cancel keep answering), and the registry has a ceiling that REFUSES BY NAME instead of
        // growing (18/11 round 2, finding 6). Retiring only entries whose state was persisted means a
        // settle whose write failed is never dropped from the record that still holds it.
        entries.retain(|_, entry| {
            let state = entry.state.lock().unwrap_or_else(|e| e.into_inner());
            if state["settled"].as_bool().unwrap_or(false) != true {
                return true;
            }
            // A settle whose own record could not be written is the one state the registry is the LAST
            // copy of: it is kept until a caller has read it (snapshot marks persistence_error_reported
            // when it answers one) and retired at the next admission after that (18/11 round 3, item 6),
            // instead of holding a registry slot for ever the first time a disk write failed.
            // Retire unless this is the one entry the registry must still hand out: a settle whose own
            // record could not be written and that nobody has read yet.
            !(state.get("persistence_error").is_none() || state["persistence_error_reported"] == true)
        });
        if entries.len() >= limit {
            return Err(error("operation_registry_full"));
        }
        let mut live = 0usize;
        let mut mine = 0usize;
        for entry in entries.values() {
            let state = entry.state.lock().unwrap_or_else(|e| e.into_inner());
            if state["settled"].as_bool().unwrap_or(false) { continue; }
            live += 1;
            let key = match state["session"].as_str().filter(|session| !session.is_empty()) {
                Some(session) => session,
                None => state["owner"].as_str().unwrap_or(""),
            };
            if !cap_key.is_empty() && key == cap_key { mine += 1; }
        }
        // The node's cap is the supervisor's QUEUE (Slot::acquire below): a start past MAX_ACTIVE is
        // admitted and waits there instead of being refused, so `live >= MAX_ACTIVE` is never an
        // admission answer here. What is decided at admission is whose share this is: one session - or
        // one runtime owner, for a start that names no session - may not take more than
        // PER_SESSION_MAX of the node's slots, running or queued, and the refusal says whose share it
        // is (session isolation, finding 7). One admission path: retire, ceiling, share, then the queue.
        if !spec.control && !cap_key.is_empty() && mine >= PER_SESSION_MAX {
            return Err(error(format!(
                "operation_capacity_shared: this session already holds {mine} operation slots (its share is {PER_SESSION_MAX} of {MAX_ACTIVE}); settle or cancel one, or wait for it to finish"
            )));
        }
        let id = format!(
            "op-{}-{}-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_micros(),
            std::process::id(),
            SEQUENCE.fetch_add(1, Ordering::Relaxed)
        );
        let dir = self.root.join(&id);
        let mut state = json!({"operation_id":id,"owner":spec.owner,"session":spec.session,"cwd":recorded_cwd,"cwd_requested":start_directory.requested,"state":"accepted","settled":false,"timeout_ms":spec.timeout.as_millis() as u64,"cleanup_budget_ms":CLEANUP_MS,"containment":Process::containment(),"cpu_priority":Process::priority(spec.background),"stdout_path":dir.join("stdout").to_string_lossy(),"stderr_path":dir.join("stderr").to_string_lossy(),"output_bytes":0,"timing":timing_payload()});
        if let Some(requested) = &spec.cwd_requested {
            state["cwd_requested"] = json!(requested);
        }
        if let Some(source) = &spec.cwd_source {
            state["cwd_source"] = json!(source);
        }
        // Which of the node's own variables this child will NOT inherit, and where to re-grant one: a deny
        // list a caller cannot see looks like a bug ("gh says the token is empty") rather than a policy
        // (session isolation, finding 5 round 2).
        let withheld = withheld_env();
        if !withheld.is_empty() {
            state["env_withheld"] = json!(withheld);
            state["env_withheld_note"] = json!(withheld_note(&withheld));
        }
        state["owner_boot"] = json!(index.boot);
        state["owner_process_id"] = json!(std::process::id());
        state["effective_cwd"] = json!(fs::canonicalize(&spec.cwd)?.to_string_lossy().replace('\\', "/"));
        index.record(&state)?; // Admission is indexed durably before any process can run.
        if let Some(substitution) = &start_directory.substitution {
            state["cwd_substitution"] = substitution.clone();
            state["cwd_note"] = json!(substitution_note(substitution));
        }
        let entry = Arc::new(Entry {
            #[cfg(target_os="linux")]
            surface: Mutex::new(surface),
            owned_child: Mutex::new(None),
            index,
            cancel: AtomicBool::new(false),
            demote: AtomicBool::new(false),
            control: spec.control,
            state: Mutex::new(state),
            settled: Condvar::new(),
            started: Instant::now(),
            deadline_ms: AtomicU64::new(spec.timeout.as_millis() as u64),
            blocked: Mutex::new(None),
        });
        entries.insert(id.clone(), entry.clone());
        drop(entries);
        let secrets = self.secrets.clone();
        let result = std::thread::Builder::new()
            .name("operation".into())
            .spawn(move || {
                let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    // Persist admission before any external effect, but never hold the control
                    // registry/state mutex across filesystem I/O.
                    fs::create_dir_all(&dir)?;
                    let accepted = entry.state.lock().unwrap().clone();
                    let accepted_record_started = Instant::now();
                    atomic_json(&dir.join("state.json"), &accepted)?;
                    phase(
                        &entry,
                        "accepted_record_ms",
                        accepted_record_started.elapsed(),
                    );
                    if entry.cancel.load(Ordering::Acquire) {
                        return Err(error("cancelled"));
                    }
                    // One of the node's slots, waited for if the node is busy (and the command runs at
                    // low CPU priority: Process::spawn). Acquired here, after admission, so the caller
                    // holds its receipt immediately and the wait belongs to the operation.
                    let slot = Slot::acquire(&entry, &dir, entry.control)?;
                    if entry.started.elapsed() >= Duration::from_millis(entry.deadline_ms.load(Ordering::Acquire)) {
                        return Err(error("deadline_exceeded"));
                    }
                    let outcome = execute(&spec, &dir, &entry, &secrets);
                    drop(slot);
                    outcome
                }));
                #[cfg(target_os="linux")]
                entry.surface.lock().unwrap_or_else(|e| e.into_inner()).take();
                let failure = match outcome {
                    Ok(Ok(())) => None,
                    Ok(Err(e)) => Some(e.to_string()),
                    Err(_) => Some("operation_supervisor_panicked".into()),
                };
                if let Some(reason) = failure {
                    let waited_ms = entry.started.elapsed().as_millis() as u64;
                    let queued_out = reason == "operation_queue_timeout";
                    let mut s = entry
                        .state
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .clone();
                    s["state"] = json!(if reason == "cancelled" {
                        "cancelled"
                    } else {
                        "failed"
                    });
                    s["settled"] = json!(true);
                    s["ok"] = json!(false);
                    s["error"] = json!(reason);
                    s["cleanup"] = json!("unknown");
                    s["output_complete"] = json!(false);
                    if queued_out {
                        // A queued operation that never got a slot settles BY NAME, with the queue facts
                        // on the record (18/11 round 2, finding 6): error names the reason, queue_state
                        // says it was the queue, and queue_waited_ms is how long it waited. The script
                        // that holds the handle reads this through wait(op), and a reader who opens the
                        // operation later reads the same fields - nothing about it is lost.
                        s["queue_state"] = json!("timed_out");
                        s["queue_waited_ms"] = json!(waited_ms);
                        s["queue_note"] = json!(format!(
                            "this operation was admitted and queued for a free slot for {waited_ms} ms; its own deadline ran out first, so it never started"));
                    }
                    let total_ms = entry.started.elapsed().as_millis() as u64;
                    s["elapsed_ms"] = json!(total_ms);
                    finish_timing(&mut s, total_ms);
                    if let Err(e) = atomic_json(&dir.join("state.json"), &s) {
                        s["persistence_error"] = json!(e.to_string());
                    }
                    if let Err(e) = entry.index.record(&s) {
                        s["persistence_error"] = json!(e.to_string());
                    }
                    *entry.state.lock().unwrap_or_else(|e| e.into_inner()) = s;
                    entry.settled.notify_all();
                }
            });
        if let Err(e) = result {
            self.entries.lock().unwrap().remove(&id);
            return Err(e);
        }
        Ok(id)
    }
    fn index(&self) -> io::Result<Arc<index::Index>> {
        // Competing first admissions may each create a lease; only one index is
        // retained. SQLite serializes schema creation and admission transactions.
        if let Some(index) = self.index.get() { return Ok(index.clone()); }
        let opened = Arc::new(index::Index::open(&self.root)?);
        let _ = self.index.set(opened);
        Ok(self.index.get().unwrap().clone())
    }
    pub fn import_index(&self, evidence: &str) -> io::Result<Value> { self.index()?.import(evidence) }
    pub fn relevant(&self, cwd: &str, after: &str, limit: usize, session: &str, node_wide: bool) -> io::Result<Value> {
        self.index()?.relevant(cwd, after, limit, session, node_wide)
    }
    pub fn reconcile(&self, args: &Value) -> io::Result<Value> { self.index()?.reconcile(args) }
    pub fn adjudicate_legacy(&self,args:&Value)->io::Result<Value>{self.index()?.adjudicate_legacy(args)}
    pub fn allocation_safety(&self,args:&Value)->io::Result<Value>{self.index()?.allocation_safety(args)}
    pub fn quarantine_retire(&self,args:&Value)->io::Result<Value>{self.index()?.quarantine_retire(args)}
    pub fn identity(&self)->io::Result<Value>{Ok(json!({"owner_boot":self.index()?.boot,"process_id":std::process::id(),"creation_stamp":legacy::creation(std::process::id())?,"cwd":std::env::current_dir()?.to_string_lossy()}))}
    /// Live in-memory launch linkage; durable PID annotations never authorize this.
    pub fn observe_owned_child(&self,id:&str,pid:u32,owner:&str)->io::Result<Value>{
        let entry=self.entries.lock().map_err(error)?.get(id).cloned().ok_or_else(||error("operation_not_owned_live"))?;
        let observed=entry.owned_child.lock().map_err(error)?.clone().ok_or_else(||error("operation_child_generation_unavailable"))?;
        let state=entry.state.lock().map_err(error)?;
        if state["settled"]==true || entry.cancel.load(Ordering::SeqCst) || state["owner"]!=owner || observed["process_id"]!=pid {
            return Err(error("operation_child_or_owner_mismatch"));
        }
        let creation=legacy::creation(pid)?.ok_or_else(||error("operation_child_exited"))?;
        if observed["creation_stamp"]!=creation {return Err(error("operation_child_generation_changed"));}
        Ok(json!({"operation_id":id,"owner":owner,"child":observed}))
    }
    pub fn snapshot(&self, id: &str) -> io::Result<Value> {
        validate_id(id)?;
        if let Some(entry) = self.entries.lock().map_err(error)?.get(id).cloned() {
            let mut state = entry.state.lock().map_err(error)?.clone();
            let elapsed = entry.started.elapsed();
            // THIS answer is the report (18/11 round 3, item 6): a settle whose own record could not be
            // written lives only in the registry, so it is kept until somebody has read it and retired at
            // the next admission after that. The flag is set on the entry, not only on this copy.
            if state["settled"] == true && state.get("persistence_error").is_some()
                && state["persistence_error_reported"] != true
            {
                state["persistence_error_reported"] = json!(true);
                if let Ok(mut held) = entry.state.lock() {
                    held["persistence_error_reported"] = json!(true);
                }
            }
            if state["settled"] != true {
                state["elapsed_ms"] = json!(elapsed.as_millis() as u64);
                state["remaining_ms"] = json!(entry
                    .deadline_ms
                    .load(Ordering::Acquire)
                    .saturating_sub(elapsed.as_millis() as u64));
                state["shell_exited"] = json!(state["process_exit_code"].is_number());
                state["waiting_for"] = json!(if state["state"] == "draining" {
                    "output_and_cleanup"
                } else if state["promoted"] == true {
                    "descendants"
                } else {
                    "command"
                });
                // WHAT IT IS WAITING ON, when the kernel says so (item 1, 23/11). A suite queued behind
                // another mission's ~/Work/missions/.suite.lock answered a bare "running" for 20-50
                // minutes, and the worker spent its turns probing with ps. `blocked_on` is the fact and
                // `blocked_note` the sentence a reader can quote; both are absent for work that is simply
                // computing, which is the usual case.
                if let Some(blocked) = entry.blocked_reason() {
                    state["blocked_on"] = blocked.clone();
                    if let Some(note) = blocked["note"].as_str() {
                        state["blocked_note"] = json!(note);
                    }
                }
                if let Some(process_exit) = state["process_exit_elapsed_ms"].as_u64() {
                    let last = state["post_exit_last_output_elapsed_ms"]
                        .as_u64()
                        .unwrap_or(process_exit);
                    state["output_idle_ms"] =
                        json!((elapsed.as_millis() as u64).saturating_sub(last));
                }
            }
            // ONE OWNER NAMES THE TIMEOUT OUTCOME (#286): the operation itself answers `deadline_exceeded`
            // within SETTLE_AFTER_DEADLINE_MS of its deadline, so the waiter's alarm may only ring once
            // that allowance is spent. Both used to be `deadline + CLEANUP_MS`, which made the code a
            // caller got depend on whether its poll fell before or after the operation's own settle.
            state["overdue"] = json!(
                !state["settled"].as_bool().unwrap_or(false)
                    && elapsed
                        > Duration::from_millis(entry.deadline_ms.load(Ordering::Acquire))
                            + Duration::from_millis(SETTLE_AFTER_DEADLINE_MS + OVERDUE_MARGIN_MS)
            );
            return Ok(state);
        }
        // A RECORD THAT IS NOT THERE IS NAMED (29/11): it answered the bare "No such file or directory (os error 2)",
        // and the pending layer could not tell "this operation does not exist any more" from a transient error, so
        // a handle whose record was pruned stayed "running" and was polled every 2 s for eleven days (34 handles on
        // the live node). operation_not_found is a fact a caller can act on.
        let bytes = fs::read(self.root.join(id).join("state.json")).map_err(|failure| {
            if failure.kind() == io::ErrorKind::NotFound {
                io::Error::new(io::ErrorKind::NotFound, "operation_not_found: this node holds no record for that id (it finished long enough ago to be pruned, or it never started here)")
            } else {
                failure
            }
        })?;
        let mut state: Value = serde_json::from_slice(&bytes)?;
        // A SECOND PROCESS REATTACHES (item 3, review 19/11). This used to answer outcome_unknown for
        // every operation not in THIS process's memory, so a resumed turn could not await the work its
        // own session started and could not read its final result. Measured on avell (which runs the BASE
        // binary), the result was simply gone to the resumed turn.
        //
        // The owner's liveness is a fact on disk: its lease file is held with BEGIN EXCLUSIVE for exactly
        // as long as the owning process lives (rust/wa-operation/src/index.rs). So:
        //   * an operation that SETTLED left its own record - read it, that is the result;
        //   * an owner whose lease we CAN lock is gone, and the work is genuinely unknown;
        //   * an owner whose lease is still held is ALIVE: this is a reattach, and the answer says so
        //     instead of pretending the work was lost.
        if state["settled"] != true {
            let owner_live = state["owner_boot"].as_str()
                .is_some_and(|boot| owner_lease_held(&self.root, boot));
            if owner_live {
                state["reattached"] = json!(true);
                state["owner_live"] = json!(true);
                state["reattached_note"] = json!("this operation belongs to a live process this manager is not attached to; the state below is the owner's own record and its output streams are readable. Await it again, or read its output by id. Do not replay it.");
            } else {
                // THE OWNER IS GONE AND THE WORK NEVER SETTLED. The outcome is unknown - it may have been
                // killed with its owner, or it may have finished just before (item 2, 23/11) - but that is
                // not the same as "nothing is known". Measured in the worker ledger: this answer carried
                // `output_bytes: 0` and no paths, so the only way to the output that HAD been written was
                // to walk ~/.wasm-agent/operations/<id>/ by hand, and finished suites were re-run to get a
                // result the disk already held.
                //
                // So the record keeps everything it had (the last state the owner wrote, its exit code if it
                // recorded one, its timing) and the DISK is asked what it still holds: the two output streams
                // and their sizes. Nothing here is a claim that the work succeeded, and nothing is replayed.
                state["last_recorded_state"] = state["state"].clone();
                state["state"] = json!("outcome_unknown");
                state["settled"] = json!(true);
                state["ok"] = json!(false);
                state["error"] =
                    json!("operation_owner_not_attached; it may still be active elsewhere; reconcile effects, never replay blindly");
                state["cleanup"] = json!("unknown");
                let dir = self.root.join(id);
                for stream in ["stdout", "stderr"] {
                    let path = dir.join(stream);
                    let bytes = fs::metadata(&path).map(|meta| meta.len()).unwrap_or(0);
                    state[format!("{stream}_path")] = json!(path.to_string_lossy());
                    state[format!("{stream}_bytes")] = json!(bytes);
                }
                state["output_bytes"] = json!(
                    state["stdout_bytes"].as_u64().unwrap_or(0)
                        + state["stderr_bytes"].as_u64().unwrap_or(0));
                state["output_readable"] = json!(true);
                // The texts are SPELLED (Fable, 23/11): a reader must be able to copy the call out of the
                // sentence, so the read is named as the script's one stream call, `read("<id>", {offset})`
                // (bash contract step 5: a model is given one command tool and one handle), not as prose.
                state["owner_gone_note"] = json!(
                    "the process that started this operation is gone and the operation never reported an outcome: its state above is the last one that process recorded. The output it wrote is on disk at stdout_path/stderr_path and is readable by id: read(\"<id>\", {offset}). The exit code is only known if the record carries one. Nothing was replayed and no success is claimed.");
            }
        }
        Ok(state)
    }
    /// How many operations this node currently tracks (running, queued or settled-but-not-yet-retired).
    /// Diagnostics and tests: the bound is MAX_TRACKED and it is enforced at admission.
    pub fn tracked(&self) -> usize {
        self.entries.lock().map(|entries| entries.len()).unwrap_or(0)
    }
    pub fn list(&self) -> Value {
        let ids: Vec<String> = self.entries.lock().unwrap().keys().cloned().collect();
        json!(ids
            .iter()
            .filter_map(|id| self.snapshot(id).ok())
            .map(|mut state| {
                if let Some(fields) = state.as_object_mut() {
                    fields.remove("stdout");
                    fields.remove("stderr");
                }
                state
            })
            .collect::<Vec<_>>())
    }
    pub fn cancel(&self, id: &str) -> io::Result<Value> {
        validate_id(id)?;
        if let Some(entry) = self.entries.lock().map_err(error)?.get(id) {
            entry.cancel.store(true, Ordering::Release);
        }
        self.snapshot(id)
    }
    /// Lower a running operation's CPU priority now that nobody is waiting for it (18/11 round 3,
    /// item 5). Code mode calls this the moment a call GOES PENDING, so the fact is decided after the
    /// start instead of guessed before it: a wait_s:0 call that the script resumes at once keeps the
    /// node's own priority, and a call left to run on its own yields one step.
    ///
    /// Best effort, and said: the request is a flag the spawn site applies (a wait_s:0 call goes
    /// pending before its child exists), a command that already exited keeps the priority it had, and a
    /// node that refuses the renice records it under cpu_priority_error - the work itself is never
    /// disturbed by any of it. Answers the operation's state, which now names the priority it runs at.
    pub fn background(&self, id: &str) -> io::Result<Value> {
        validate_id(id)?;
        let entry = self
            .entries
            .lock()
            .map_err(error)?
            .get(id)
            .cloned()
            .ok_or_else(|| error("operation_not_attached"))?;
        entry.demote.store(true, Ordering::Release);
        let pid = entry
            .owned_child
            .lock()
            .map_err(error)?
            .as_ref()
            .and_then(|child| child.get("process_id"))
            .and_then(Value::as_u64);
        let mut failure = None;
        if let Some(pid) = pid {
            if let Err(error) = Process::demote(pid as u32) {
                failure = Some(error.to_string());
            }
        }
        {
            let mut held = entry.state.lock().map_err(error)?;
            if held["settled"] != true {
                held["cpu_priority"] = json!(Process::demoted_priority());
                held["background"] = json!(true);
                if let Some(why) = failure {
                    held["cpu_priority_error"] = json!(why);
                }
            }
        }
        // Persisted by the settle that is already going to write this record (it reads the same state),
        // never by a second writer that could race it.
        self.snapshot(id)
    }
    pub fn read(&self, id: &str, stream: &str, offset: u64, limit: usize) -> io::Result<Value> {
        validate_id(id)?;
        if stream != "stdout" && stream != "stderr" {
            return Err(error("invalid_operation_stream"));
        }
        let path = self.root.join(id).join(stream);
        let mut file = match File::open(&path) {
            Ok(file) => file,
            Err(problem) => {
                // start() admits before its supervisor creates output files. A read during
                // that interval is pending output, not a missing executable/provider fault.
                // Only a live attached pre-setup admission can prove this distinction.
                let entry = self.entries.lock().map_err(error)?.get(id).cloned();
                let pending = if let Some(entry) = entry {
                    let state = entry.state.lock().map_err(error)?;
                    state["state"] == "accepted" && state["settled"] == false
                        && state["timing"]["setup_ms"].is_null()
                } else { false };
                if problem.kind() == io::ErrorKind::NotFound && pending {
                    return Ok(json!({"operation_id":id,"stream":stream,"offset":offset,
                        "next_offset":offset,"content":"","text_lossy":false,
                        "available_bytes":0,"pending_output":true,
                        "note":"accepted operation has not initialized this output stream yet"}));
                }
                // Initialization may have completed between the failed open and state
                // observation. Re-open once; never retry execution or hide a lost file.
                match File::open(&path) {
                    Ok(file) if problem.kind() == io::ErrorKind::NotFound => file,
                    _ => return Err(io::Error::new(problem.kind(), format!(
                        "operation_output_open_failed: operation={id} stream={stream} path={}: {problem}",
                        path.display()))),
                }
            }
        };
        file.seek(SeekFrom::Start(offset))?;
        let mut data = vec![0; limit.clamp(1, VIEW_BYTES)];
        let n = file.read(&mut data)?;
        data.truncate(n);
        let content = String::from_utf8_lossy(&data);
        let text_lossy = matches!(content, std::borrow::Cow::Owned(_));
        let mut page = json!({"operation_id":id,"stream":stream,"offset":offset,"next_offset":offset+n as u64,
            "content":content,"text_lossy":text_lossy,"available_bytes":file.metadata()?.len()});
        // Byte cursors can bisect UTF-8, and process output can be binary. Preserve
        // the compatible text view, but never present replacement characters as exact bytes.
        if text_lossy {
            use base64::Engine;
            page["content_base64"] = json!(base64::engine::general_purpose::STANDARD.encode(&data));
        }
        Ok(page)
    }
    pub fn wait(&self, id: &str, budget: Duration) -> io::Result<Value> {
        validate_id(id)?;
        let entry = self.entries.lock().map_err(error)?.get(id).cloned();
        if let Some(entry) = entry {
            let state = entry.state.lock().map_err(error)?;
            let (state, _) = entry
                .settled
                .wait_timeout_while(state, budget, |s| s["settled"] != true)
                .map_err(error)?;
            drop(state);
            return self.snapshot(id);
        }
        // A FOREIGN OPERATION IS POLLED, NOT BUSY-LOOPED (review r2, item 2). An operation that is not in
        // THIS process's memory has no condvar to wait on, so this used to fall straight through to
        // snapshot() and answer at once. The await loop in wa-capabilities calls this in a `loop`, so a
        // foreign operation that never settles became a hot spin: a core burned at 100% for the whole
        // wait, on a node that was already busy. The poll is now the wait: sleep the budget (bounded,
        // whole milliseconds, never zero) and answer one snapshot. 4 polls a second instead of millions,
        // and the caller's own deadline still bounds the total.
        // SNAPSHOT FIRST, SLEEP ONLY IF THE WORK HAS NOT SETTLED (review r3, B2): a foreign operation
        // that finished while nobody looked answers at once instead of paying the poll interval.
        let state = self.snapshot(id)?;
        if state["settled"] == true { return Ok(state); }
        // WHOLE MILLISECONDS: Duration cannot be fractional, and a caller's sub-millisecond budget
        // must not truncate to a zero sleep - which would be the spin this exists to stop.
        let nap = Duration::from_millis(budget.min(FOREIGN_POLL_MAX).max(FOREIGN_POLL_MIN).as_millis() as u64);
        std::thread::sleep(nap);
        self.snapshot(id)
    }
}
fn validate_id(id: &str) -> io::Result<()> {
    if !id.starts_with("op-")
        || id.len() > 100
        || id.bytes().any(|c| !c.is_ascii_alphanumeric() && c != b'-')
    {
        Err(error("invalid_operation_id"))
    } else {
        Ok(())
    }
}
/// The byte budget of the in-memory view handed to a caller, per stream. It is the same total
/// as before head retention existed; only its *split* is new.
///
/// Why the beginning is kept: a caller that parses the first line of a command's output used to
/// lose it silently once the stream passed the budget, because the view was a pure tail. That
/// refused a healthy repository over a clipped `git worktree list` twice in one day. The view now
/// keeps the first `VIEW_HEAD_BYTES` and the last `VIEW_TAIL_BYTES` and names the elided middle,
/// so clipping is visible in the text itself and not only in a flag a caller may not read. The
/// complete stream is still on disk (`stdout_path`/`stderr_path`); a caller that needs *all* of
/// an unbounded output must ask a bounded command or read that file (docs/HOST.md).
const VIEW_HEAD_BYTES: usize = 8 * 1024;
const VIEW_TAIL_BYTES: usize = VIEW_BYTES - VIEW_HEAD_BYTES;

/// A bounded, honest view of one stream: its beginning, its end, and how much of the middle was
/// dropped. `total` counts every accepted byte, including bytes no longer retained here.
#[derive(Default)]
struct View {
    head: Vec<u8>,
    tail: Vec<u8>,
    total: u64,
}
impl View {
    fn new() -> Self {
        Self::default()
    }
    fn push(&mut self, data: &[u8]) {
        self.total += data.len() as u64;
        let take = (VIEW_HEAD_BYTES - self.head.len()).min(data.len());
        self.head.extend_from_slice(&data[..take]);
        self.push_tail(&data[take..]);
    }
    fn push_tail(&mut self, data: &[u8]) {
        if data.is_empty() {
            return;
        }
        self.tail.extend_from_slice(data);
        if self.tail.len() > VIEW_TAIL_BYTES {
            self.tail.drain(..self.tail.len() - VIEW_TAIL_BYTES);
        }
    }
    fn retained(&self) -> usize {
        self.head.len() + self.tail.len()
    }
    fn elided(&self) -> u64 {
        self.total - self.retained() as u64
    }
    /// Render the text a caller sees. Each part is decoded on its own so a multi-byte character
    /// cut at the head/tail splice costs one replacement character at the cut, not a mangled tail.
    /// The elision marker is a whole line outside the byte budget and no git/porcelain output line
    /// can start with it, so a line-oriented caller can skip it by name.
    fn text(&self) -> String {
        let head = String::from_utf8_lossy(&self.head);
        if self.elided() == 0 {
            return format!("{head}{}", String::from_utf8_lossy(&self.tail));
        }
        format!(
            "{head}\n[{} bytes elided by the host: this view keeps the first {} and last {} of {} bytes, and the whole stream is in the operation's output file]\n{}",
            self.elided(),
            self.head.len(),
            self.tail.len(),
            self.total,
            String::from_utf8_lossy(&self.tail)
        )
    }
}
fn execute(spec: &Spec, dir: &Path, entry: &Entry, secrets: &[Vec<u8>]) -> io::Result<()> {
    let mut files = [
        File::create(dir.join("stdout"))?,
        File::create(dir.join("stderr"))?,
    ];
    // One redactor per stream: the carry buffer is per-stream state.
    let mut redactors = [Redactor::new(secrets), Redactor::new(secrets)];
    let accepted_record_ms = entry.state.lock().unwrap()["timing"]["accepted_record_ms"]
        .as_u64()
        .unwrap_or(0);
    let setup_total = entry.started.elapsed();
    phase(
        entry,
        "setup_ms",
        setup_total.saturating_sub(Duration::from_millis(accepted_record_ms)),
    );
    let spawn_started = Instant::now();
    #[cfg(target_os="linux")]
    let receiver = entry.surface.lock().map_err(error)?.as_mut().and_then(|s| s.receiver.take());
    let process_result = Process::spawn(spec, #[cfg(target_os="linux")] receiver);
    phase(entry, "spawn_ms", spawn_started.elapsed());
    let mut process = process_result?;
    // Missing observations narrow the new read-only accessor; they never change
    // ordinary launch/settlement behavior (a short command can already have exited).
    if let Some(pid)=process.owned_id() {
        if let Ok(Some(stamp))=legacy::creation(pid) {
            *entry.owned_child.lock().unwrap()=Some(json!({"process_id":pid,"creation_stamp":stamp}));
        }
        // Nobody was waiting for this work before it started (Manager::background): the priority is
        // lowered here, at the one moment the pid exists. A failure is recorded on the operation, never
        // thrown at the work: the command runs either way.
        if entry.demote.load(Ordering::Acquire) {
            match Process::demote(pid) {
                Ok(()) => entry.state.lock().unwrap()["cpu_priority"] = json!(Process::demoted_priority()),
                Err(error) => {
                    entry.state.lock().unwrap()["cpu_priority_error"] = json!(error.to_string())
                }
            }
        }
    }
    let execution_started = Instant::now();
    entry.state.lock().unwrap()["state"] = json!("running");
    let mut views = [View::new(), View::new()];
    let mut eof = [false, false];
    let mut bytes = 0usize;
    let (mut idle_ms, mut idle_bytes) = (5u64, 0usize);
    let mut published: Option<(usize, Option<i32>, bool)> = None;
    let mut code = None;
    let mut reason = None;
    let mut cleanup = None;
    let mut stopped = None;
    let mut drain_started = None;
    let mut parent_exit = None;
    // Set once when a foreground shell's descendants are adopted rather than failed.
    let mut promoted = false;
    let mut execution_recorded = false;
    let mut buffer = [0u8; 8192];
    loop {
        // Bounded work per iteration: a noisy child cannot starve cancellation or its deadline.
        for index in 0..2 {
            for _ in 0..8 {
                if eof[index] {
                    break;
                }
                match process.read(index == 1, &mut buffer) {
                    Ok(Some(0)) => {
                        // End of stream: flush what was held back for a possible split secret.
                        let flushed = redactors[index].finish();
                        if !flushed.is_empty() {
                            files[index].write_all(&flushed)?;
                            views[index].push(&flushed);
                        }
                        eof[index] = true;
                        break;
                    }
                    Ok(Some(n)) => {
                        let keep = n.min(spec.output_limit.saturating_sub(bytes));
                        // Redact before the write: the file and the in-memory view hold no
                        // secret, and there is no raw window on disk at all.
                        let clean = redactors[index].push(&buffer[..keep]);
                        files[index].write_all(&clean)?;
                        views[index].push(&clean);
                        bytes += keep;
                        let output_at = entry.started.elapsed().as_millis() as u64;
                        let mut state = entry.state.lock().unwrap();
                        state["last_output_elapsed_ms"] = json!(output_at);
                        if code.is_some() {
                            state["post_exit_last_output_elapsed_ms"] = json!(output_at);
                        }
                        if keep < n {
                            reason.get_or_insert("output_limit_exceeded".to_string());
                            break;
                        }
                    }
                    Ok(None) => break,
                    Err(e) => {
                        reason.get_or_insert(format!("output_read_failed:{e}"));
                        eof[index] = true;
                        break;
                    }
                }
            }
        }
        if code.is_none() {
            code = process.code()?;
            if code.is_some() {
                parent_exit = Some(Instant::now());
                let mut state = entry.state.lock().unwrap();
                state["process_exit_elapsed_ms"] =
                    json!(entry.started.elapsed().as_millis() as u64);
            }
        }
        if stopped.is_none() {
            if entry.cancel.load(Ordering::Acquire) {
                reason.get_or_insert("cancelled".into());
            }
            if entry.started.elapsed()
                >= Duration::from_millis(entry.deadline_ms.load(Ordering::Acquire))
            {
                reason.get_or_insert("deadline_exceeded".into());
            }
            if code.is_some() && reason.is_none() {
                process.cleanup_auxiliaries()?;
            }
            // Launchers (notably Git's bin/bash.exe) may signal before their real shell finishes
            // closing stdio. One shared 50ms drain allowance, inside the absolute deadline, not per pipe.
            let descendants = code.is_some() && process.descendants()?;
            let exited = code.is_some()
                && ((!descendants && eof.iter().all(|v| *v))
                    || parent_exit.unwrap().elapsed() >= Duration::from_millis(50));
            if promoted && stopped.is_none() && reason.is_none() {
                // Do not restart the completion path on every supervisor poll. The command
                // has already exited; only output, descendants, cancellation and its original
                // deadline remain relevant.
                if eof.iter().all(|v| *v) && !process.descendants()? {
                    cleanup = Some("self_exited");
                    stopped = Some(Instant::now());
                    entry.state.lock().unwrap()["state"] = json!("draining");
                }
            } else if exited || reason.is_some() {
                if !execution_recorded {
                    phase(entry, "execution_ms", execution_started.elapsed());
                    execution_recorded = true;
                }
                if drain_started.is_none() {
                    drain_started = Some(Instant::now());
                }
                // A shell that exits leaving live descendants is normally a failure: the result
                // would no longer be the whole story of what the command did. When the caller
                // asked to promote instead, the descendants are *adopted* - the job object still
                // owns them, so they cannot outlive this node, and the operation stays running
                // under a longer deadline. The caller gets a receipt that names the process
                // instead of a result that hides it.
                if descendants && spec.promote_descendants && reason.is_none() {
                    if !promoted {
                        promoted = true;
                        let mut state = entry.state.lock().unwrap();
                        state["promoted"] = json!(true);
                        state["state"] = json!("running");
                        state["command_completed"] = json!(true);
                    }
                } else if promoted && reason.is_none() {
                    // The adopted tree ended on its own. Nothing was terminated, so do not
                    // report a cleanup that did not happen.
                    cleanup = Some("self_exited");
                    stopped = Some(Instant::now());
                    entry.state.lock().unwrap()["state"] = json!("draining");
                } else {
                    if descendants {
                        reason.get_or_insert("background_descendants: use an explicit operation and keep its shell waiting".into());
                    }
                    // A STOP ASKS FIRST (week 1, "Esc stops what it started"): a cancel or a deadline
                    // ends the command's whole process group with TERM, then KILL after the stated
                    // grace, and the record says which signal it took and whether anything was still
                    // listed after it. Every other end of a command keeps the old abrupt kill: those are
                    // a refusal (a shell that left descendants behind) and this process going away.
                    let stop_asked = matches!(reason.as_deref(), Some("cancelled") | Some("deadline_exceeded"));
                    let outcome = if stop_asked {
                        let asked = process.stop();
                        if let Ok(ref what) = asked {
                            let facts = json!({
                                "signal": what.signal,
                                "grace_ms": what.grace_ms,
                                "needed_kill": what.needed_kill,
                                "survivors": what.survivors,
                                // THE OWNER CONFIRMS (30/11): nothing listed after the kill is the group gone. The
                                // caller's answer may have come back before it could confirm (STOP_CONFIRM_MS).
                                "confirmed": !what.survivors,
                            });
                            entry.state.lock().unwrap()["stop"] = facts.clone();
                            // AND THE CALLER'S OWN RECORD (28/11). The Esc answer carries a count and a record id and
                            // never waits; the facts behind that id are written HERE, by the owner that observed the
                            // signal, so a reader of the record does not have to ask this process anything. A failure
                            // is not the work's problem: the kill already happened and the record keeps its state.
                            if let Some(path) = spec.stop_record.as_ref() {
                                let mut said = facts.clone();
                                said["op"] = json!(dir.file_name().map(|n| n.to_string_lossy().to_string()));
                                if let Some(parent) = path.parent() {
                                    let _ = fs::create_dir_all(parent);
                                }
                                if let Ok(text) = serde_json::to_vec(&said) {
                                    let _ = fs::write(path, text);
                                }
                            }
                        }
                        asked.map(|_| ())
                    } else {
                        process.terminate()
                    };
                    cleanup = Some(match outcome {
                        Ok(()) => "terminated",
                        Err(e) => {
                            reason.get_or_insert(format!("cleanup_failed:{e}"));
                            "unknown"
                        }
                    });
                    stopped = Some(Instant::now());
                    entry.state.lock().unwrap()["state"] = json!("draining");
                }
            }
        }
        // An adopted tree settles when it is finally gone: every pipe closed and nothing
        // left in the job. Until then the operation is genuinely still running.
        if promoted && stopped.is_none() && eof.iter().all(|v| *v) && !process.descendants()? {
            break;
        }
        // Published only when something changed: this ran (lock + three JSON writes) 200 times a second
        // for the whole life of every operation.
        let observed = (bytes, code, eof.iter().all(|v| *v));
        if published != Some(observed) {
            published = Some(observed);
            let mut state = entry.state.lock().unwrap();
            state["output_bytes"] = json!(bytes);
            state["process_exit_code"] = json!(code);
            state["output_streams_closed"] = json!(observed.2);
        }
        if let Some(at) = stopped {
            // Windows can observe its contained tree. POSIX groups only prove signal delivery;
            // zombies/escaped groups need stronger platform containment (see OPERATIONS.md).
            let tree_done = !cfg!(windows) || !process.descendants()?;
            if eof.iter().all(|v| *v) && code.is_some() && tree_done {
                break;
            }
            if at.elapsed() >= Duration::from_millis(CLEANUP_MS) {
                reason.get_or_insert("cleanup_incomplete".into());
                cleanup = Some("unknown");
                break;
            }
        }
        // 5 ms while output is flowing, backing off to 25 ms while a long command is silent, so a
        // day-long build does not cost 200 wakeups a second.
        idle_ms = if bytes == idle_bytes { (idle_ms * 2).min(IDLE_POLL_CEILING_MS) } else { 5 };
        idle_bytes = bytes;
        std::thread::sleep(Duration::from_millis(idle_ms));
    }
    // Flush whatever a stream still held back for a possible split secret. A stream that did
    // not reach EOF - cancelled, deadline, or the drain allowance - still gets its tail
    // written, and end of stream means no match can extend further. `finish` is idempotent,
    // so a stream already flushed at EOF contributes nothing here.
    for (index, redactor) in redactors.iter_mut().enumerate() {
        let flushed = redactor.finish();
        if !flushed.is_empty() {
            files[index].write_all(&flushed)?;
            views[index].push(&flushed);
            bytes += flushed.len();
        }
    }
    if let Some(started) = drain_started {
        phase(entry, "drain_cleanup_ms", started.elapsed());
    }
    let sync_started = Instant::now();
    for file in &mut files {
        file.sync_all()?;
    }
    phase(entry, "output_sync_ms", sync_started.elapsed());
    let complete = eof.iter().all(|v| *v)
        && !reason
            .as_ref()
            .is_some_and(|s| s.starts_with("output_") || s == "cleanup_incomplete");
    let ok = reason.is_none() && code == Some(0) && complete;
    let mut state = entry.state.lock().unwrap().clone();
    state["state"] = json!(if ok {
        "completed"
    } else if reason.as_deref() == Some("cancelled") {
        "cancelled"
    } else {
        "failed"
    });
    state["settled"] = json!(true);
    state["ok"] = json!(ok);
    state["error"] = json!(reason);
    state["code"] = json!(if ok {
        0
    } else {
        code.filter(|c| *c != 0).unwrap_or(-1)
    });
    state["process_exit_code"] = json!(code);
    state["output_complete"] = json!(complete);
    // An adopted tree ended on its own; nothing was terminated, and saying "unknown"
    // would read as a cleanup that did not happen.
    state["cleanup"] = json!(cleanup.unwrap_or(if promoted { "self_exited" } else { "unknown" }));
    state["promoted"] = json!(promoted);
    if !process.auxiliary_cleanup().is_empty() {
        state["auxiliary_cleanup"] = json!(process.auxiliary_cleanup());
        state["cleanup"] = json!("compiler_helpers_terminated");
    }
    let stdout_view = views[0].text();
    let stderr_view = views[1].text();
    state["stdout"] = json!(stdout_view);
    state["stderr"] = json!(stderr_view);
    // Truncation is a property of the view, not a guess from lengths: `stdout`/`stderr` keep the
    // beginning and the end, and these fields say so. `output_truncated` keeps its old meaning for
    // every caller that already reads it (some of a stream was not included).
    state["stdout_truncated"] = json!(views[0].elided() > 0);
    state["stderr_truncated"] = json!(views[1].elided() > 0);
    state["stdout_elided_bytes"] = json!(views[0].elided());
    state["stderr_elided_bytes"] = json!(views[1].elided());
    state["output_truncated"] = json!(views[0].elided() > 0 || views[1].elided() > 0);
    let total_ms = entry.started.elapsed().as_millis() as u64;
    state["elapsed_ms"] = json!(total_ms);
    finish_timing(&mut state, total_ms);
    if let Err(e) = atomic_json(&dir.join("state.json"), &state) {
        state["ok"] = json!(false);
        state["error"] = json!(format!("operation_record_failed:{e}"));
        state["persistence_error"] = json!(e.to_string());
    }
    if let Err(e) = entry.index.record(&state) {
        state["ok"] = json!(false);
        state["persistence_error"] = json!(e.to_string());
    }
    *entry.state.lock().unwrap() = state;
    entry.settled.notify_all();
    Ok(())
}

#[cfg(test)]
mod tests;
