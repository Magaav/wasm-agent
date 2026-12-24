//! `wa` host: a Rust binary with vendored Lua, SQLite, HTTP and WASM plugins.
//!
//! The agent logic lives in Lua (`lua/`); this host only provides capabilities
//! (sqlite, http, wasmtime, sha256, uuid, time, files). No Python anywhere.
//!
//! Since the split (docs/KERNEL.md) this binary is only the wiring: it resolves HOME, opens the
//! interpreter, dispatches the CLI and hands the run to a library crate. The capabilities themselves
//! live in `wa-capabilities`, the wasm runtime in `wa-kernel-runtime`, the policy in
//! `wa-governance`, the console in `wa-term`, the transport in `wa-rendezvous` and the Lua ABI,
//! paths and shared JSON answer in `wa-host-support`.
use wa_capabilities::{capabilities, client_bridge, core_bridge, core_component, graph, host, plugins, ripgrep, serve, subagents};
use wa_capabilities::host::Host;
use rusqlite::Connection;
// `wa dev` (docs/SERVICE-COMPONENTS.md): build a component crate and swap the running instance.
// The binary's own identity: `wa --build-info` and `wa --contains <commit>` (build_info.rs). Declared with
// the other CLI modules because main dispatches it, before the node is touched.
mod build_info;
mod dev;
mod mesh_transport;
#[cfg(any(target_os = "macos", all(test, unix)))]
mod mac_terminal;
// `wa release verify` (rust/wa-host/src/release.rs): signed releases, checked before this node installs
// any release asset. Dispatched before the interpreter for the same reason `wa vault` is - a node whose
// tree is broken must still be able to answer whether a release it was handed is signed by a key it
// trusts.
mod release;
// The floor of the split: the Lua ABI, the host's paths and the shared JSON answer (docs/KERNEL.md).
use wa_host_support::lua::Lua;
use wa_host_support::paths::{private_dir, resolve_home};
// Node identity and its transport: the CLI dispatches `rendezvous`/`binding` commands through them.
use wa_rendezvous::{binding_runtime, node, rendezvous};
use std::ffi::{c_int, c_void};
use std::path::PathBuf;
use std::sync::Mutex;

// Generated from the Lua tree at build time: new modules ship without a second registry edit.
include!(concat!(env!("OUT_DIR"), "/embedded.rs"));

/// Source for one of the entry modules the host loads itself.
///
/// `dofile` prefers the on-disk copy when WASM_AGENT_LUA_ROOT is set, but these
/// two are read straight from the binary - so editing `lua/core/init.lua` had no
/// effect at all, which is exactly how a self-evolution run lost its budget: it
/// added a command, ran it, saw "unknown command", and went looking through the
/// Rust host for the reason. Dev mode has to cover every entry point or it is a
/// trap.
fn core_source(name: &str) -> String {
    if let Some(root) = lua_root() {
        return std::fs::read_to_string(format!("{root}/{name}")).unwrap_or_else(|error| {
            // The rule `dofile`'s bootstrap already follows, for the same reason: a set-but
            // unreadable root is an error, not a fallback. Falling back here would run
            // `lua/core/init.lua` - or server.lua, or subagents.lua - out of the binary while the
            // operator believes they are running the checkout, and the run would not say so.
            eprintln!("lua_root_unreadable: {root}/{name}: {error}");
            std::process::exit(2);
        });
    }
    match installed_tree() {
        Some(tree) => tree.files.get(name).cloned().unwrap_or_else(|| embedded(name).to_string()),
        None => embedded(name).to_string(),
    }
}

/// Whether `name` is a module of the Lua tree this binary carries: a relative `lua/...*.lua` name, with no
/// `..` and no absolute prefix. It is the one shape a `WA_SCRIPT` path may have when it is not a file on
/// this machine (a loopback canary's task, an installed node's own module), and it is what decides whether
/// the carried tree is asked for the source instead of a panic (Fable 24/11, G).
fn is_lua_tree_name(name: &str) -> bool {
    name.starts_with("lua/")
        && name.ends_with(".lua")
        && !name.contains("..")
        && !std::path::Path::new(name).is_absolute()
}

/// An installed Lua tree: Lua-only deploys install `lua-core/` beside the binary instead of
/// recompiling it (scripts/deploy.sh fast path). It replaces the compiled-in copy - not dev mode:
/// no WASM_AGENT_LUA_ROOT semantics, no checkout paths - and only when its manifest verifies:
/// every file's sha256, and the capability digest equal to this binary's own (a Lua change that
/// needs a host capability this binary lacks must not run on it). Anything else: the compiled-in
/// copy, with the reason on stderr once.
struct LuaTree {
    commit: String,
    files: std::collections::BTreeMap<String, String>,
}

fn lua_tree_dir() -> Option<std::path::PathBuf> {
    if let Ok(dir) = std::env::var("WA_LUA_TREE") {
        return (!dir.is_empty()).then(|| PathBuf::from(dir));
    }
    Some(std::env::current_exe().ok()?.parent()?.join("lua-core"))
}

fn load_lua_tree() -> Result<LuaTree, String> {
    let dir = lua_tree_dir().ok_or("no install directory")?;
    let manifest = std::fs::read_to_string(dir.join("manifest.txt")).map_err(|_| "no manifest".to_string())?;
    let (mut digest, mut commit, mut files) = (String::new(), String::new(), std::collections::BTreeMap::new());
    for line in manifest.lines() {
        if let Some(value) = line.strip_prefix("capabilities ") {
            digest = value.trim().to_string();
        } else if let Some(value) = line.strip_prefix("commit ") {
            commit = value.trim().to_string();
        } else if let Some((hash, name)) = line.split_once("  ") {
            if name.contains("..") || name.starts_with('/') {
                return Err(format!("unsafe path {name}"));
            }
            let text = std::fs::read_to_string(dir.join(name)).map_err(|_| format!("missing {name}"))?;
            let actual: String = ring::digest::digest(&ring::digest::SHA256, text.as_bytes()).as_ref().iter().map(|b| format!("{b:02x}")).collect();
            if actual != hash.trim() {
                return Err(format!("hash mismatch {name}"));
            }
            files.insert(name.to_string(), text);
        }
    }
    if digest != capabilities::digest() {
        return Err("capability digest differs from this binary (the tree needs a rebuild)".into());
    }
    if !files.contains_key("lua/core/init.lua") {
        return Err("incomplete tree (no lua/core/init.lua)".into());
    }
    Ok(LuaTree { commit, files })
}

/// WHAT TREE THIS PROCESS RUNS, for `wa --build-info` and for the Lua part's interface check (Fable 25/11):
/// the installed tree's commit and a digest of its bytes, or ("embedded", "") when the compiled-in copy is what
/// runs. The digest is over the same files the loader verified, in a stated order, so two nodes can compare it.
pub(crate) fn lua_tree_report() -> (String, String) {
    match installed_tree() {
        Some(tree) => {
            let mut names: Vec<&String> = tree.files.keys().collect();
            names.sort();
            let mut hasher = ring::digest::Context::new(&ring::digest::SHA256);
            for name in names {
                hasher.update(name.as_bytes());
                hasher.update(b"=");
                if let Some(text) = tree.files.get(name) {
                    let one = ring::digest::digest(&ring::digest::SHA256, text.as_bytes());
                    hasher.update(one.as_ref());
                }
                hasher.update(b"\n");
            }
            let digest: String = hasher.finish().as_ref().iter().map(|b| format!("{b:02x}")).collect();
            (tree.commit.clone(), digest)
        }
        None => ("embedded".to_string(), String::new()),
    }
}

/// The product version the Lua tree in force names (build_info::product_version): the dev root when
/// WASM_AGENT_LUA_ROOT is set, else the installed tree the loader verified; None when neither can be read.
pub(crate) fn tree_product_version() -> Option<String> {
    const NAME: &str = "lua/core/build_identity.lua";
    let text = match lua_root() {
        Some(root) => std::fs::read_to_string(format!("{root}/{NAME}")).ok()?,
        // load_lua_tree, not installed_tree: the same verification without the "installed tree ignored" notice on
        // stderr - `wa --version` is read by scripts (rollback-node.sh) whose first line must stay theirs.
        None => load_lua_tree().ok()?.files.get(NAME)?.clone(),
    };
    build_info::parse_product_version(&text)
}

fn installed_tree() -> Option<&'static LuaTree> {
    static TREE: std::sync::OnceLock<Option<LuaTree>> = std::sync::OnceLock::new();
    TREE.get_or_init(|| match load_lua_tree() {
        Ok(tree) => Some(tree),
        Err(reason) => {
            if reason != "no manifest" {
                eprintln!("lua: installed tree ignored ({reason}); using the compiled-in core");
            }
            None
        }
    })
    .as_ref()
}

/// The Lua root in force, if there is one: `WASM_AGENT_LUA_ROOT` set to something
/// that can name a directory. The entry modules, `dofile`'s bootstrap rule and the
/// notice a script run prints when its modules come from the binary all ask here, so
/// they cannot disagree about which copy of the Lua is being loaded.
fn lua_root() -> Option<String> {
    let root = std::env::var("WASM_AGENT_LUA_ROOT").ok()?;
    let trimmed = root.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn embedded(name: &str) -> &'static str {
    EMBEDDED
        .iter()
        .find(|(key, _)| *key == name)
        .map(|(_, source)| *source)
        .unwrap_or_else(|| panic!("missing embedded module: {name}"))
}

fn flag(args: &[String], name: &str) -> Option<String> {
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        if arg == name {
            return iter.next().cloned();
        }
        if let Some(value) = arg.strip_prefix(&format!("{name}=")) {
            return Some(value.to_string());
        }
    }
    None
}

fn db_path(args: &[String]) -> String {
    flag(args, "--db").unwrap_or_else(|| {
        // The node home by the product rule, never by the environment: the host reads the same file.
        let home = wa_host_support::paths::resolve_home();
        format!("{home}/.wasm-agent/memory.db")
    })
}

/// The agent-core component a `core = "component"` node serves from (docs/KERNEL.md, "A2.4").
///
/// `WA_AGENT_CORE_WASM` names it explicitly; otherwise the installed component
/// (`<components dir>/agent-core.wasm`, where a deploy puts a pinned build) is used, and a checkout
/// that has run `scripts/build-agent-core.sh` falls back to its own build. Absent is `None`, and the
/// caller refuses to start rather than serve the native core while the operator asked for the other.
fn agent_core_wasm() -> Option<PathBuf> {
    if let Ok(path) = std::env::var("WA_AGENT_CORE_WASM") {
        if !path.is_empty() {
            let path = PathBuf::from(path);
            return path.is_file().then_some(path);
        }
    }
    let installed = wa_host_support::paths::component_dir().join("agent-core.wasm");
    if installed.is_file() {
        return Some(installed);
    }
    let built = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../components/agent-core/target/wasm32-wasip2/release/agent_core.wasm");
    built.is_file().then_some(built)
}

/// Open one interpreter's own SQLite connection to the node's database.
///
/// A file-backed database is opened normally, so every interpreter sees the same
/// WAL and only committed rows cross a transaction boundary. An in-memory database
/// gets a SHARED-CACHE URI, because plain `:memory:` would silently give each
/// interpreter its own empty database - a split ledger that looks correct from
/// inside each interpreter.
fn open_db(path: &str) -> Connection {
    let in_memory = path.is_empty() || path == ":memory:" || path == "file::memory:" || path == "file::memory:?cache=shared";
    let database = if in_memory {
        format!("file:wa-memory-{}?mode=memory&cache=shared", std::process::id())
    } else {
        path.to_string()
    };
    let flags = rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE
        | rusqlite::OpenFlags::SQLITE_OPEN_CREATE
        | rusqlite::OpenFlags::SQLITE_OPEN_URI;
    let connection = Connection::open_with_flags(&database, flags).expect("open database");
    // One policy for every store (`rust/wa-sqlite`, docs/HOST.md "contention"): `busy_timeout`
    // first, then WAL, `synchronous=FULL` and foreign keys - with a bounded retry, because
    // switching the journal mode is a write and two interpreters booting at the same moment is the
    // ordinary case on a busy node. A store that cannot be tuned must not take the node down with
    // it: the connection is still usable, the failure is named on stderr, and the next connection
    // tries again. The old `.expect("pragma")` turned a momentary lock into a dead process.
    if let Err(error) = wa_sqlite::tune(&connection) {
        eprintln!("[db] pragmas not applied to {database}: {error}");
    }
    connection
}

/// Load KEY=VALUE pairs from ~/.wasm-agent/env without overwriting real env.
/// Returns what it read so the Lua core can see the same values through
/// `host.getenv` (see the note on ENV_OVERRIDES in host.rs).
fn load_env_file() -> Vec<(String, String)> {
    let home = std::env::var("HOME").unwrap_or_default();
    let mut loaded = Vec::new();
    let Ok(text) = std::fs::read_to_string(format!("{home}/.wasm-agent/env")) else {
        return loaded;
    };
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some((key, value)) = line.split_once('=') {
            let key = key.trim();
            let value = value.trim().trim_matches(|c| c == '"' || c == '\'');
            if !key.is_empty() && std::env::var(key).is_err() {
                std::env::set_var(key, value);
                loaded.push((key.to_string(), value.to_string()));
            }
        }
    }
    loaded
}

/// A READER THAT WALKED AWAY IS NOT A CRASH (Fable, 25/11).
///
/// MEASURED on this node: `wa --version | (a reader that closes its end)`, `wa --build-info | …` and
/// `wa features | …` printed
/// `thread 'main' panicked at library/std/src/io/stdio.rs:…: failed printing to stdout: Broken pipe (os error 32)`
/// and exited 101, and `wa call <node> … | head -1` did the same. Closing the pipe is what `head` is FOR; the print
/// macros unwrap their write, so an ordinary pipeline reads to a person as a crash.
///
/// ONE HOOK, SO EVERY PRINTING COMMAND IS COVERED: the subcommands that print from Rust all go through those macros,
/// and a rule at each `println!` would be one rule per call site, remembered or not. Only the stdout print path is
/// quietened - `std` formats the payload as `failed printing to stdout: <io::Error>`, and an EPIPE there exits 141
/// (128 + SIGPIPE, the shell's own convention for this) with NOTHING on stderr. Every other stdout write error, every
/// panic anywhere else, keeps the default handler and its message: a reader that left is not the same fact as "the
/// node went away", and `wa call`'s connection errors must keep saying so.
///
/// The words are matched because that is the shape `std` hands a hook: the payload of a print-macro panic is a
/// formatted String, not the `io::Error`. `os error 32` is EPIPE on every platform this binary builds for, and
/// "Broken pipe" is kept as a second witness for a build whose strerror is localised.
fn quiet_when_the_reader_leaves() {
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let payload = info.payload();
        let text = payload
            .downcast_ref::<String>()
            .map(|value| value.as_str())
            .or_else(|| payload.downcast_ref::<&str>().copied())
            .unwrap_or("");
        if text.contains("failed printing to stdout")
            && (text.contains("os error 32") || text.contains("Broken pipe"))
        {
            std::process::exit(141);
        }
        previous(info);
    }));
}

// The packaged Windows CLI, guest shim and managed launcher meet here. A
// preview must not initialize the node or read its provider configuration.
#[cfg(any(windows, test))]
fn terminal_profile_mode(args: &[String]) -> Option<&'static str> {
    let [verb, target, rest @ ..] = args else { return None };
    if target != "terminal" {
        return None;
    }
    match (verb.as_str(), rest) {
        ("doctor", []) => Some("Doctor"),
        ("setup", []) => Some("Apply"),
        ("setup", [flag]) if flag == "--preview" => Some("Preview"),
        ("setup", [flag]) if flag == "--undo" => Some("Undo"),
        ("setup" | "doctor", _) => Some("Usage"),
        _ => None,
    }
}

#[cfg(windows)]
fn run_terminal_profile(mode: &str) -> i32 {
    if mode == "Usage" {
        eprintln!("usage: wa setup terminal [--preview|--undo] | wa doctor terminal");
        return 2;
    }
    let Some(script) = std::env::current_exe().ok()
        .and_then(|exe| exe.parent().map(|p| p.join("scripts/terminal-profile.ps1")))
        .filter(|p| p.is_file()) else {
        eprintln!("terminal_profile_missing: update the Windows package; bare wa is still available");
        return 1;
    };
    let Some(root) = std::env::var_os("SystemRoot").map(std::path::PathBuf::from).filter(|p| p.is_absolute()) else {
        eprintln!("terminal_profile: SystemRoot unavailable");
        return 1;
    };
    match std::process::Command::new(root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
        .args(["-NoProfile", "-NonInteractive", "-File"])
        .arg(script).args(["-Mode", mode]).status()
    {
        Ok(status) => status.code().unwrap_or(1),
        Err(error) => { eprintln!("terminal_profile: {error}"); 1 }
    }
}

#[test]
fn windows_terminal_profile_routes_only_exact_actions() {
    let route = |s: &str| terminal_profile_mode(&s.split_whitespace().map(String::from).collect::<Vec<_>>());
    for (args, expected) in [
        ("setup terminal", "Apply"), ("doctor terminal", "Doctor"),
        ("setup terminal --undo", "Undo"), ("setup terminal --preview", "Preview"),
        ("setup terminal --preview extra", "Usage"), ("doctor terminal --undo", "Usage"),
        ("setup terminal --bad", "Usage"),
    ] {
        assert_eq!(route(args), Some(expected));
    }
    for args in ["", "setup", "setup fonts", "doctor", "chat terminal"] {
        assert_eq!(route(args), None);
    }
}

fn main() {
    quiet_when_the_reader_leaves();
    let args: Vec<String> = std::env::args().skip(1).collect();
    #[cfg(windows)]
    if let Some(mode) = terminal_profile_mode(&args) {
        std::process::exit(run_terminal_profile(mode));
    }
    // The binary answering for itself, before anything else can fail: `--build-info` is what every install
    // path writes its record from, and `--contains` is what a deploy asks the running binary before it
    // replaces it. Both must work on a node whose home, env file, database or Lua tree is broken - a
    // rollback runs exactly there - so they are dispatched here, above the home resolution.
    if args.first().is_some_and(|arg| arg == "--build-info") {
        print!("{}", build_info::render());
        return;
    }
    if args.first().is_some_and(|arg| arg == "--contains") {
        let asked = args.get(1).cloned().unwrap_or_default();
        if asked.is_empty() || asked.starts_with("--") {
            eprintln!("usage: wa --contains <commit>    does this build contain that commit? 0 yes, 1 no, 2 unknown");
            std::process::exit(2);
        }
        std::process::exit(build_info::contains_command(&asked));
    }

    // A profile preview must not create a node, open its DB or load env files.
    #[cfg(target_os = "macos")]
    if let Some(code) = mac_terminal::dispatch(&args) {
        std::process::exit(code);
    }

    // A virgin home must still be absent at init and contain only the pending identity
    // at install. Ordinary startup creates memory.db and would invalidate both checks.
    if matches!(args.as_slice(), [fleet, verb, ..] if fleet == "fleet" && verb == "first-enroll") {
        std::process::exit(wa_mesh::fleetkey::run(&args).unwrap_or(2));
    }

    // ONE DOCUMENT (console-stream-2, phase B): `wa:terminal` was removed - it had no consumer but its own fixture,
    // and it started a SECOND `wa-term` (`screen::document`) painting an invisible transcript. The console's own
    // wire (`screen.rs`, one `wa-term` per console) is the only terminal program this binary starts.
    // `wa:process` is granted by the kernel runtime; the supervisor seam it runs on is THIS binary's, installed
    // here because the kernel runtime cannot reach the node's own client.
    wa_kernel_runtime::process_world::install(Box::new(wa_capabilities::operations::SupervisorRunner));
    // `wa dev` before anything that touches the node. It builds and runs a component crate from its
    // own `.wa-dev/` directory, so it needs no database, no graph, no Lua tree, and - since it is a
    // development loop - no node environment file either: a dev run must not pick up a node's
    // secrets. It exits on its own when told `--once`; in watch mode it owns the terminal.
    if args.first().is_some_and(|arg| arg == "dev") {
        if args.iter().any(|arg| arg == "--help" || arg == "-h") {
            println!("usage: wa dev <component-dir> [--once] [--config <json>] [--net <host:port>] [--release] [--restart]
  build a component crate on change and hot-swap the running instance (docs/SERVICE-COMPONENTS.md)");
            return;
        }
        std::process::exit(dev::run(&args[1..]));
    }
    // Publish the resolved home through HOME before anything reads it: the Lua
    // core, the node key, the plugin directory and the config file all derive
    // their paths from HOME, so one resolution here fixes them together.
    let home = resolve_home();
    // THE HOME BEFORE THE OVERRIDE IS KEPT, BY NAME (item 3 of the node-ops round).
    //
    // MEASURED 19/11: this line rewrites HOME to whatever WASM_AGENT_HOME says, so inside a node
    // HOME == WASM_AGENT_HOME always - and the scratch-home guards in the Lua rows, which compare
    // WASM_AGENT_HOME against HOME, could never fail. A row launched with WASM_AGENT_HOME=/home/<user>
    // therefore wrote the operator's real ~/.wasm-agent and every guard passed it. The operator's own
    // home is a fact about the process that STARTED this one, so it is recorded before it is overwritten
    // and read back by scripts/lib/scratch-home.lua. Unset when the two agree: a marker that always
    // exists says nothing.
    if let Ok(original) = std::env::var("HOME") {
        let original = original.trim();
        if !original.is_empty() && original != home {
            std::env::set_var("WA_HOME_BEFORE_OVERRIDE", original);
        }
    }
    std::env::set_var("HOME", &home);
    let from_file = load_env_file();
    // One answer to "which vault is this node's", bound before any command reads it: `wa vault …`
    // (the engine, through the variable) and `wa fleet … --key vault:<name>` (wa-mesh's signer, through
    // the same variable) must open the same vault, and neither of them guesses a directory. An
    // operator's own WASM_AGENT_VAULT_DIR is never touched.
    wa_capabilities::vault_cli::bind_default_dir();
    // `wa vault …` (docs/VAULT.md "The vault as a component"): the operator's own command about this
    // node's secrets. Dispatched here, before the database, the graph index, the Lua interpreter and
    // the ripgrep install are touched, because it needs none of them: a node whose Lua tree is broken
    // or whose database is locked must still be able to say `wa vault list`, and the command's `--dir`
    // default is the node's vault directory (bound above). Until this line existed, `wa vault list`
    // fell through to the Lua CLI and answered `unknown command: vault` on every node that had the
    // engine (found live, 08/11).
    if args.first().is_some_and(|arg| arg == "vault") {
        if let Some(code) = wa_capabilities::vault_cli::run_node(&args) {
            host::restore_input();
            std::process::exit(code);
        }
    }
    // `wa ssh <node> [-- <cmd>]` (docs/VAULT.md "Fleet SSH recovery"): the deterministic way into a node
    // whose wa is down. Dispatched here for the same reason as `wa vault`: it must not need this node's
    // database, interpreter or mesh - only the vault, the roster (`wa nodes --json`) and ssh.
    if args.first().is_some_and(|arg| arg == "ssh") {
        if let Some(code) = wa_capabilities::vault_cli::run_ssh(&args) {
            host::restore_input();
            std::process::exit(code);
        }
    }
    // `wa release verify --sums <dir> [--key <file>]`: is this release signed by a key this node trusts?
    // It answers before the database, the interpreter and the network are touched, because the callers are
    // the deploy paths that are about to install the bytes it is about (scripts/lib/release-signing.sh,
    // scripts/lib/node-binaries.sh, scripts/upgrade.sh).
    if args.first().is_some_and(|arg| arg == "release") {
        host::restore_input();
        // None is "this node does not answer that form": a fleet command (--node), which falls through to
        // the Lua CLI exactly as an unrecognised option does. There is no release subcommand in the Lua
        // tree, so the fleet form is reached here, before the interpreter, and the Lua side of it lives
        // in lua/core/release_trust.lua (called from init.lua by its own word).
        if let Some(code) = release::run(&args[1..]) {
            std::process::exit(code);
        }
    }
    // A detached launcher must not change the node's worktree/branch identity.
    // The deployment gate writes this explicit location; CLI one-shot commands
    // still use their caller's cwd, and scratch binaries have no such marker.
    if args.first().is_some_and(|arg| arg == "serve") {
        if let Some(marker) = std::env::current_exe().ok().and_then(|p| p.parent().map(|dir| dir.join("runtime-worktree.txt"))) {
            if let Ok(path) = std::fs::read_to_string(marker) {
                if let Err(error) = std::env::set_current_dir(path.trim()) {
                    eprintln!("runtime_worktree_unavailable: {error}"); std::process::exit(2);
                }
            }
        }
    }
    // `wa --interface`: the host DECLARES the Lua interface it offers, so a Lua part can be refused by name before
    // a pointer ever names it (Fable 25/11, lua-core-is-a-signed-part item 3). It is the same digest the tree
    // manifest carries as `capabilities`, answered before the interpreter and the database are touched.
    if args.first().is_some_and(|arg| arg == "--interface") {
        println!("{}", capabilities::digest());
        return;
    }
    if args.first().is_some_and(|arg| arg == "--capability-digest") {
        println!("{}", capabilities::digest());
        return;
    }
    // `wa features [--json]` (docs/FEATURES.md): the node's feature switches - per feature, the
    // installed sha, whether it is enabled, where that came from (env/policy/default), which path is
    // live (component/native) and why - from the one resolver the Lua gates and `services features`
    // read. It answers before the interpreter boots (like `--capability-digest`) because it needs no
    // model, no ledger and no node, and it must be answerable on a node whose core will not start.
    // `HOME` is already resolved above, so `policy_path()` and the component directory are the ones a
    // running node would use.
    // A VERB IS NOT THE TABLE (Fable 24/11, G). `wa features canary [name|json]` and every other verb are
    // the Lua core's (`lua/core/features_cli.lua`), and this fast path swallowed them: on this laptop's
    // installed build 53bb69b1, `wa features canary self-wake` printed only the table and exited 3, and
    // `wa features canary json` printed the table too - the exact command the release step asks every node
    // (`lua/core/land.lua`, ask_node -> "wa features canary json", parsed by canary_answer), so the fleet's
    // canary collect could never be answered by an installed node.
    //
    // So this path answers only the shapes it implements - `features` with no argument, or with `--json` -
    // and anything else falls through to the interpreter, which is the one place those verbs live. The
    // fast path keeps its property (it needs no model, no ledger and no node) for the two shapes it keeps.
    let features_verb = args.iter().skip(1).any(|arg| !arg.starts_with('-'));
    if !features_verb && args.first().is_some_and(|arg| arg == "features") {
        let policy = wa_features::policy_path();
        let list = wa_features::status_all();
        // The mesh's own switch (docs/MESH.md), beside the table: `mesh_component` says which *code*
        // decides a peer call, this says whether the mesh is in use - on by default when a roster
        // verifies against the pinned key, off (the legacy path) otherwise.
        let mesh_paths = wa_mesh::host_call::Paths::resolve();
        let mesh = wa_mesh::gate::cached(&mesh_paths.policy);
        if !args.iter().any(|arg| arg == "--json") {
            print!("{}", wa_features::status_text(&list, &policy));
            println!("mesh: {} ({})", if mesh.enabled { "on" } else { "off" }, mesh.label());
            if let Some(problem) = &mesh.problem {
                println!("mesh error: {problem}");
            }
        } else {
            let mut document = wa_features::status_value(&list, &policy);
            document["mesh"] = serde_json::json!({
                "enabled": mesh.enabled,
                "source": mesh.label(),
                "problem": mesh.problem,
                "policy": mesh_paths.policy.to_string_lossy(),
            });
            println!("{document}");
        }
        // A feature that is on with nothing behind it is not a failure of this command (the node
        // still runs, natively) - but the exit status says so, so a script that enables a feature can
        // check that the path it asked for is the path it got.
        std::process::exit(if list.iter().any(|s| s.enabled && s.active.as_str() == "native") { 3 } else { 0 });
    }
    if args.first().is_some_and(|arg| arg == "--lua-tree") {
        match load_lua_tree() {
            Ok(tree) => println!("installed lua tree: commit {} ({} files) at {}", tree.commit, tree.files.len(), lua_tree_dir().map(|d| d.display().to_string()).unwrap_or_default()),
            Err(reason) => println!("compiled-in lua core ({reason})"),
        }
        return;
    }
    // One name for these bytes, stated once, before any surface can ask for it: the welcome box, the
    // update banner and /health read it back through host.build_identity(), and --version prints the
    // same string here. It is the commit (with +dirty), or the release the node was installed from, or
    // the pin it is held at - never the crate's version number, which was the same 0.1.0 on every node
    // whatever it had been built from (Victor, 18/11).
    let install_dir = std::env::var("WA_INSTALL_DIR").ok().filter(|dir| !dir.is_empty())
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::Path::new(&home).join(".local/bin"));
    // The pin ledger holds records for the WHOLE fleet, so the composer is told which node is
    // reading it: a pin for another node must not mark these bytes "(pinned)". The name is the one
    // this node announces (wa-rendezvous resolves it, so a guest is not named after its directory),
    // and the id only when a key already exists - a --version run is a read and must not mint one.
    let state_dir = std::path::Path::new(&home).join(".wasm-agent");
    let node_name = node::local_name(&state_dir.to_string_lossy());
    let node_id = node::existing_node_id().unwrap_or_default();
    let identity = build_info::install_label(&state_dir, &install_dir, &node_name, &node_id);
    wa_capabilities::host::set_build_identity(&identity, build_info::COMMIT, build_info::DIRTY);
    // AND THE RECIPE FOR ASKING AGAIN, for the surfaces that must not report a stale install (fonts-install item
    // 4): /health is answered by a process that was started BEFORE scripts/upgrade.sh wrote the record naming
    // these bytes, so its boot label names the release it replaced. The recipe is registered here rather than
    // called here because the composition lived in this crate, and wa-capabilities (which answers /health) cannot
    // depend on it - see host::set_live_build_label.
    {
        let state = state_dir.clone();
        let install = install_dir.clone();
        let name = node_name.clone();
        let id = node_id.clone();
        wa_capabilities::host::set_live_build_label(move || {
            build_info::install_label(&state, &install, &name, &id)
        });
    }
    if args.iter().any(|arg| arg == "--version" || arg == "-v") {
        // BOTH FACTS, from the same two sources the welcome line uses: the product version (the tree's VERSION
        // file, embedded at build time) and the bytes' own name (commit, release tag or pin). A version alone
        // says nothing about WHICH bytes - that was the 18/11 lie - and a sha alone does not say which release
        // a person is running (Victor, 23/11).
        // THE `v` IS THE ONE build_info::display_label ADDS, never a literal here: a label that already
        // names a release (`v0.1.1`, the tag `scripts/linux/bootstrap.sh` writes into installed.txt) is
        // printed as it is. A literal `v{}` printed `vv0.1.1` on every node installed from the public
        // channel, measured 24/11 (scripts/test-version-prints-once.sh).
        println!("wasm-agent v{} \u{00b7} {}", build_info::product_version(),
            build_info::display_label(&identity));
        return;
    }
    // Every node and node-thread gets rg, including service launches with a sparse PATH. Installation
    // happens before model execution and a failure is said out loud - but it no longer stops the node:
    // offline, firewalled or with GitHub down, exiting here put a service into a restart loop it could
    // never leave, while the `grep` tool has its own built-in search and only a bare `rg` in `bash` needs it.
    if let Err(error) = ripgrep::ensure(std::path::Path::new(&home)) {
        eprintln!("ripgrep_unavailable: {error:#} (continuing: the grep tool does not need it; `rg` in bash will fail)");
    }

    // The host consumes --db; the Lua core gets the rest.
    let mut lua_args: Vec<String> = Vec::new();
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        if arg == "--db" {
            iter.next();
            continue;
        }
        if arg.starts_with("--db=") {
            continue;
        }
        lua_args.push(arg.clone());
    }

    let db = db_path(&args);
    std::env::set_var("WASM_AGENT_DB", &db);
    // Hand the Lua core the same view the host resolved, in one place.
    host::set_env_file_keys(from_file.iter().map(|(key, _)| key.clone()).collect());
    let mut resolved: std::collections::HashMap<String, String> = from_file.into_iter().collect();
    resolved.insert("HOME".to_string(), home.clone());
    resolved.insert("WASM_AGENT_DB".to_string(), db.clone());
    host::set_env_overrides(resolved);
    // The graph lives beside the ledger and indexes the runtime worktree (the node's cwd), which is
    // the source this binary is actually running from. Both are overridable for tests and dev.
    let graph_root = std::env::var("WA_GRAPH_ROOT")
        .ok()
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));
    let graph_db = std::env::var("WA_GRAPH_DB")
        .ok()
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(format!("{home}/.wasm-agent/graph.db")));
    graph::configure(graph_root.clone(), graph_db.clone());
    if let Some(parent) = std::path::Path::new(&db).parent() {
        private_dir(parent);
    }
    // Every interpreter gets its OWN SQLite connection to the same WAL database.
    // One shared connection made a transaction an interpreter held open visible to
    // every other interpreter, and let a rollback there erase a peer's committed
    // row. The plugin runtime and the client bridge are process-wide, so they are
    // shared behind an Arc; only the database connection is per-interpreter.
    let plugin_registry = plugins::PluginRegistry::load(&plugins::plugin_dir());
    let shared_plugins = std::sync::Arc::new(Mutex::new(plugin_registry));
    let bridge = std::sync::Arc::new(client_bridge::Bridge::new());
    let shared_client = bridge.clone();

    // One boot sequence, called once per interpreter. Each call opens its own
    // connection and boxes a Host that the interpreter owns and drops with itself,
    // so a retired node-thread leaves no connection and no open transaction behind.
    let boot_args = lua_args.clone();
    let db_for_boot = db.clone();
    let boot_state = move || -> Lua {
    let connection = open_db(&db_for_boot);
    let host: Box<Host> = Box::new(Host {
        db: Mutex::new(connection),
        plugins: shared_plugins.clone(),
        client: shared_client.clone(),
    });
    // A pointer into the box's allocation; moving the box into the interpreter does
    // not move the Host, so every host function's upvalue stays valid for the
    // interpreter's whole life.
    let host_ptr = (&*host) as *const Host as *mut c_void;
    let mut lua = Lua::new();
    lua.push_table();
    // Every `host.*` function comes from the one registry in `capabilities.rs`. Registration and
    // the inventory are the same act: a capability this list does not name cannot be called, so
    // the CLI, `/health` and the codemode sandbox cannot drift from what is actually registered.
    capabilities::register(&lua, host_ptr);
    lua.set_global("host");

    lua.push_table();
    for (index, arg) in boot_args.iter().enumerate() {
        lua.push_string(arg);
        lua.raw_seti((index + 1) as c_int);
    }
    lua.set_global("args");

    // The shipping copy: the verified installed Lua tree when there is one, else compiled in.
    lua.push_table();
    for (name, source) in EMBEDDED {
        lua.push_string(source);
        lua.set_field(-2, name);
    }
    if let Some(tree) = installed_tree() {
        for (name, source) in &tree.files {
            lua.push_string(source);
            lua.set_field(-2, name);
        }
    }
    lua.set_global("EMBEDDED");
    // The vault's files, from this binary only: no installed tree overlays them (lua/core/vault_install.lua).
    lua.push_table();
    for (name, source) in VAULT_FILES {
        lua.push_string(source);
        lua.set_field(-2, name);
    }
    lua.set_global("VAULT_FILES");
    // `dofile` reads the embedded copy by default, so `wa` is one self-contained
    // binary. With WASM_AGENT_LUA_ROOT set it prefers the files on disk instead,
    // which is what lets an agent iterate on the Lua core without a rebuild (and
    // therefore without a Rust toolchain, e.g. on a Windows node).
      // A set-but-unreadable root is an error, not a fallback. Falling back would run
      // the copy baked into the binary while the operator believes they are testing
      // the files on disk - which is how two tests in the image branch passed while
      // loading code that did not contain the feature they were testing. The fallback
      // stays for the shipping case, where no root is set at all.
    let bootstrap = format!(
        "{}\n         pcall(function() dofile('lua/core/path_guard.lua').install(host) end)",
        "LOADED_SOURCES = {}; DOFILE_CHUNKS = {}; DOFILE_COMPILES = 0; DOFILE_HASHES = 0; LOADED_SOURCES_OUT = host.getenv('WA_LOADED_SOURCES_OUT'); if LOADED_SOURCES_OUT == '' then LOADED_SOURCES_OUT = nil end; function dofile(path) local root = host.getenv('WASM_AGENT_LUA_ROOT'); local key, text, name; if root and root ~= '' then key = root .. '/' .. path; text = host.read_file(key); if not text then error('lua_root_unreadable: ' .. key) end; name = '@' .. key else key = path; text = EMBEDDED[path]; if not text then error('embedded module missing: ' .. tostring(path)) end; name = '@' .. path end; local cached = DOFILE_CHUNKS[key]; if cached and cached.text == text then return cached.chunk() end; LOADED_SOURCES[path] = host.sha256(text); if LOADED_SOURCES_OUT and host.append_file then pcall(host.append_file, LOADED_SOURCES_OUT, path .. '\\n') end; DOFILE_HASHES = DOFILE_HASHES + 1; DOFILE_COMPILES = DOFILE_COMPILES + 1; local chunk = assert(load(text, name)); DOFILE_CHUNKS[key] = { text = text, chunk = chunk }; return chunk() end"
    );
    // Every interpreter gets the path guard before anything runs in it, and this is the one place that
    // reaches all of them: `boot_state` builds the main interpreter, every pool node-thread, every
    // subagent child and every `--core-component` run. It used to be installed by `lua/core/init.lua`
    // alone, which the `WA_SCRIPT` runner never loads - a script run executes the file directly - so
    // `host.exec` there had NO wrapper at all. That is the path that wiped the operator's home on 11/11
    // while the guard's own unit test was green: measured on the shipped binary, with the tree Lua root
    // and with embedded modules alike, `pcall(host.exec, 'rm -rf "$HOME"')` under `WA_SCRIPT` returned
    // code 0 and the home was gone. The same call now answers `blocked_by=path_guard` and the canary in
    // `scripts/test-path-guard-canary.lua` survives.
    //
    // Installed from the same module the CLI loads, so there is one rule and not two, and `pcall` keeps a
    // binary whose tree predates the module running its scripts: the guard is then simply absent, and
    // the canary names that gap instead of every script failing.
    if let Err(error) = lua.do_string(&bootstrap, "bootstrap") {
        eprintln!("lua error: {error}");
        std::process::exit(1);
    }
        lua.own(host as Box<dyn std::any::Any + Send>);
        lua
    };
    let lua = boot_state();

    // A fresh, initialized interpreter: the boot sequence plus the modules an
    // interpreter needs to answer a request or run a subagent. Built once and
    // shared so `serve`, ordinary CLI runs and the subagent runtime cannot drift.
    // The factory is registered with the runtime here, before any command runs,
    // so a child is never left unable to build its own interpreter.
    let interpreter_factory: std::sync::Arc<dyn Fn() -> Lua + Send + Sync> = std::sync::Arc::new(move || {
        let state = boot_state();
        // A pool node-thread or a child interpreter must never take the process down
        // with it: an interpreter that cannot load its module reports the failure
        // and runs on, so a spawned child settles as failed rather than killing
        // the parent and every sibling. The main serve interpreter still exits on
        // a broken module above.
        if let Err(error) = state.do_string(&core_source("lua/core/server.lua"), "lua/core/server.lua") {
            eprintln!("lua error: {error}");
        }
        if let Err(error) = state.do_string(&core_source("lua/core/subagent.lua"), "lua/core/subagent.lua") {
            eprintln!("lua error: {error}");
        }
        state
    });
    binding_runtime::set_factory(interpreter_factory.clone());
    // The bound transport's worker lane (`rust/wa-rendezvous/src/binding_runtime.rs`): execution and
    // its bound are `wa-capabilities`', the signed answer is this crate's, and only this binary names
    // both. Without it a relayed request would be polled and never run - the tick says so plainly.
    // A relayed call that carries a mesh envelope is decided *here*, before the lane starts: the lane
    // used to ask `host.mesh_call({admit})` from inside its own worker and a mesh envelope never came
    // back (docs/MESH-MODULE.md, "Known defect"). The decision is pure roster computation, so it needs
    // no interpreter; an admitted call goes to the lane with the admission in a header, a refused one
    // is answered without starting anything.
    // The mesh's relay hop gets this node's TLS stack: `wa-mesh` stays plaintext (the rendezvous binary
    // shares that crate) and an `https` relay is reachable instead of being written to in cleartext.
    wa_mesh::http::set_transport(mesh_transport::transport());
    let lua_serve = binding_runtime::lua_serve(interpreter_factory.clone());
    let serve: binding_runtime::Serve = std::sync::Arc::new(move |request: &serde_json::Value| {
        match wa_mesh::host_call::pre_admit_relayed(request) {
            None => lua_serve(request),
            Some(Err((status, body))) => (status, body),
            Some(Ok(admission)) => {
                let mut admitted = request.clone();
                let mut headers = admitted.get("headers").cloned().unwrap_or_else(|| serde_json::json!({}));
                if let Some(map) = headers.as_object_mut() {
                    map.insert(
                        "x-wa-mesh-admission".to_string(),
                        serde_json::Value::String(admission.to_string()),
                    );
                }
                admitted["headers"] = headers;
                lua_serve(&admitted)
            }
        }
    });
    binding_runtime::set_lane(binding_runtime::RelayLane {
        serve,
        context: std::sync::Arc::new(|cancel, deadline, owner| {
            wa_capabilities::serve::install_relay_context(cancel, deadline, owner)
        }),
        respond: std::sync::Arc::new(binding_runtime::relay_respond),
    });
    let factory_for_subagents = interpreter_factory.clone();
    subagents::set_factory(Box::new(move || factory_for_subagents()));

    // The same run inside the agent-core component: every `host.*` crosses wa:kernel/host.call
    // into this interpreter (core_component.rs, docs/KERNEL.md "A2.1").
    if lua_args.first().is_some_and(|arg| arg == "--core-component") {
        if lua_root().is_none() {
            eprintln!("lua root unset: using embedded modules; edits under lua/ are NOT under test");
        }
        let code = core_component::run_cli(lua, &lua_args[1..]);
        host::restore_input();
        std::process::exit(code);
    }
    // WA_SCRIPT IS THIS PROCESS'S, AND ONLY THIS PROCESS'S.
    //
    // It used to stay in the environment, so EVERY child `wa` the script started also ran the script
    // instead of its own command. Measured twice on 20/11: a `wa land` run with WA_SCRIPT set forked
    // itself recursively (hundreds of `wa`, CPU at 95 C), and a test row's `wa nodes probe` child re-ran
    // the whole test and printed "remote refusals ok" where a probe answer was expected. The variable is
    // now read once here and removed from this process's environment BEFORE any interpreter runs, so the
    // children a script starts (host.exec, an operation, a subagent) inherit nothing of it.
    //
    // A reader that needs "is this a script run" (lua/core/server.lua's housekeeping tick) asks the
    // process, not the environment: host.script_run() answers the flag set here, in this process only.
    let script = std::env::var("WA_SCRIPT").ok();
    std::env::remove_var("WA_SCRIPT");
    if script.is_some() {
        wa_capabilities::serve::set_script_run(true);
    }
    if let Some(script) = script {
        // Say which copy of the Lua this run will load, before it loads any.
        //
        // With no root, `dofile` resolves every module from the copy compiled into this binary, so
        // a focused test written to exercise an edit under `lua/` runs green while never loading
        // that edit - one node-thread lost a whole green run (28 checks) to the binary's own
        // `update.lua`, and the only tell was a line number in a message. One line on stderr, once,
        // and only for a script run: an installed node runs without a root by design, and a root
        // that IS set is still preferred for the modules, so there is nothing to warn about then.
        if lua_root().is_none() {
            eprintln!("lua root unset: using embedded modules; edits under lua/ are NOT under test");
        }
        // THE SCRIPT A CHILD IS ASKED TO RUN MAY NOT BE ON THIS FILESYSTEM (Fable 24/11, G). A loopback
        // canary spawns the node with `WA_SCRIPT=lua/core/canaries/tasks/<name>.lua`, a path inside the lua
        // tree; on a checkout that is a file, and on an INSTALLED node the very same module lives in this
        // binary (or in the installed lua tree) and nowhere on disk. MEASURED on the installed build
        // 53bb69b1, run from a directory that is not a checkout: every loopback canary died with
        //   "read lua/core/canaries/tasks/self-wake.lua: No such file or directory (os error 2)"
        // so the canary verb could not answer on a node at all. The file is still preferred when it is
        // there (that is what a test editing `lua/` runs), and a name that is in neither is an error that
        // names the path - never a silent substitute.
        let source = match std::fs::read_to_string(&script) {
            Ok(source) => source,
            Err(error) if is_lua_tree_name(&script) => {
                eprintln!("script {script}: {error}; reading the same module from the lua tree this binary carries");
                core_source(&script)
            }
            Err(error) => panic!("read {script}: {error}"),
        };
        if let Err(error) = lua.do_string(&source, &script) {
            host::restore_input();
            eprintln!("lua error: {error}");
            std::process::exit(1);
        }
        host::restore_input();
        return;
    }

    let command = lua_args.first().map(String::as_str).unwrap_or("");
    // A server command asked for help must answer and exit, never start: `wa rendezvous --help`
    // used to bind its port and block in accept() forever - and an agent reading usage before using a
    // command (which is what it should do) then hung its own run on a tool call that never returns.
    if (command == "serve" || command == "rendezvous")
        && lua_args.iter().skip(1).any(|arg| arg == "--help" || arg == "-h")
    {
        if command == "serve" {
            println!("usage: wa serve [--port 8799] [--ui <dir>] [--client-port 8800] [--core native|component]\n  run this node's HTTP server and web UI (blocks until stopped)\n  --core component runs every turn, subagent and node-thread interpreter from the agent-core\n  instance pool (docs/KERNEL.md, A2.4); the default is native");
        } else {
            println!("usage: wa rendezvous [--port 8890] [--bind 127.0.0.1] [--db <path>]\n  run a rendezvous server that nodes register with (blocks until stopped)");
        }
        return;
    }

    // THE DOOR’S STATIC TIER (slice 1 of ready-serve-own-program.md): this binary in a second mode, owning
    // the UI file bytes the door answers before admission. Its own process, its own files.
    if command == "serve-static" {
        if lua_args.iter().skip(1).any(|arg| arg == "--help" || arg == "-h") {
            println!("usage: wa serve-static [--root <ui dir>] [--port 8792] [--rendezvous <file>]\n  serve the web UI files as their own program (blocks until stopped)\n  the node reaches it through <home>/.wasm-agent/serve-static.json, which this program writes (no environment variable decides it)");
            return;
        }
        let port = flag(&lua_args, "--port").and_then(|value| value.parse().ok()).unwrap_or(8792);
        let root = flag(&lua_args, "--root").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("ui"));
        let home = wa_host_support::paths::resolve_home();
        let rendezvous = flag(&lua_args, "--rendezvous").map(PathBuf::from).unwrap_or_else(|| {
            PathBuf::from(home).join(".wasm-agent/serve-static.json")
        });
        if let Err(error) = wa_capabilities::serve_static::serve(root, port, rendezvous) {
            eprintln!("serve-static: {error}");
            std::process::exit(1);
        }
        return;
    }
    if command == "serve" {
        if let Err(error) = lua.do_string(&core_source("lua/core/server.lua"), "lua/core/server.lua") {
            eprintln!("lua error: {error}");
            std::process::exit(1);
        }
        if let Err(error) = lua.do_string(&core_source("lua/core/subagent.lua"), "lua/core/subagent.lua") {
            eprintln!("lua error: {error}");
            std::process::exit(1);
        }
        let port = flag(&lua_args, "--port").and_then(|value| value.parse().ok()).unwrap_or(8799);
        let ui = flag(&lua_args, "--ui")
            .or_else(|| std::env::var("WASM_AGENT_UI").ok())
            .unwrap_or_else(|| "ui".to_string());
        let client_port = flag(&lua_args, "--client-port")
            .or_else(|| std::env::var("WASM_AGENT_CLIENT_PORT").ok())
            .and_then(|value| value.parse().ok())
            .unwrap_or(8800);
        client_bridge::serve(client_port, bridge.clone());
        binding_runtime::set_serving();
        if binding_runtime::present() {
            if let Err(error)=binding_runtime::transport("serve"){eprintln!("binding_transport:{error}");std::process::exit(2);}
        } else {
            // A node that is already serving when it is bound must still begin ticking once
            // `binding.json` appears: `/bind` on a live node writes it after this point, and a bind
            // driven from a CLI exits with the request merely submitted. Without this the node serves
            // forever with the registry saying `accepted` and no outbound runtime at all - no
            // pending->accepted flip, no `/register`, `active`/`registered` false (measured 2026-11-01).
            std::thread::Builder::new().name("wa-binding-appear".into()).spawn(|| {
                loop {
                    std::thread::sleep(std::time::Duration::from_secs(2));
                    if !binding_runtime::present() { continue; }
                    // Never exits the node from here: it is already serving, so a refused lease is a
                    // reported state, not a reason to take the UI down.
                    match binding_runtime::transport("serve") {
                        Ok(_)=>return,
                        Err(error)=>{eprintln!("binding_transport:{error}"); std::thread::sleep(std::time::Duration::from_secs(15));}
                    }
                }
            }).ok();
        }
        if let Ok(rendezvous_url) = std::env::var("WASM_AGENT_RENDEZVOUS") {
            if !rendezvous_url.is_empty() {
                node::spawn_heartbeat(rendezvous_url);
            }
        }
        // The pool builds its own interpreters on demand from the factory registered above, so what it needs is a way to make one
        // rather than a pile of them up front. The host pointer travels as a usize because it is a leaked raw
        // pointer for the life of the process; a newtype with an unsafe Send would be the same claim with
        // more ceremony.
        let factory_for_serve = interpreter_factory.clone();
        // Which Lua core answers this node (docs/KERNEL.md, "A2.4"): the native interpreter, or the
        // agent-core component on an instance pool. Resolved once, here, and said out loud at startup -
        // a node that believes it runs one core and runs the other is the failure this switch must not
        // allow. An unknown value is refused; it is never served as the default.
        let (core_mode, core_source) = match core_bridge::CoreMode::resolve(flag(&lua_args, "--core").as_deref()) {
            Ok(answer) => answer,
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(2);
            }
        };
        let mut core_pool = None;
        if core_mode == core_bridge::CoreMode::Component {
            let Some(wasm) = agent_core_wasm() else {
                eprintln!(
                    "core_component_unavailable: core = \"component\" but no agent-core.wasm was found \
                     (set WA_AGENT_CORE_WASM, or build it with bash scripts/build-agent-core.sh)"
                );
                std::process::exit(2);
            };
            let config = core_bridge::node_pool_config(serve::node_thread_slots(), subagents::configured_concurrency());
            match core_bridge::CoreBridge::open(interpreter_factory.clone(), &wasm, config) {
                Ok(bridge) => {
                    eprintln!(
                        "[serve] core = component ({core_source}): {} ({} instances warm, at most {}), {} compiled from {}",
                        wasm.display(),
                        config.warm,
                        config.max_instances,
                        bridge.opened_ms(),
                        bridge.compiled_from()
                    );
                    core_pool = Some(bridge);
                }
                Err(error) => {
                    eprintln!("core_component_failed: {error:#}");
                    std::process::exit(2);
                }
            }
        } else {
            eprintln!("[serve] core = native ({core_source})");
        }
        // Keep the graph fresh for the life of the node. The scheduler does the initial index on its
        // own thread (through the graph component), so a large tree never delays the port coming up.
        graph::watch_configured();
        // A subagent turn is an interpreter of its own; on the component core it is a lease from the
        // same pool, so the whole node runs one kind of core (docs/KERNEL.md, "A2.4").
        if let Some(bridge) = core_pool {
            subagents::set_runner(std::sync::Arc::new(move |receipt: &str| {
                let core = bridge.lease().map_err(|error| format!("core_bridge_pool: {error}"))?;
                let text = core.call_string("wa_subagent_run", &[receipt])?;
                serde_json::from_str(&text).map_err(|error| format!("subagent_result_not_json: {error}"))
            }));
        }
        let first = match core_pool {
            Some(bridge) => match bridge.lease() {
                Ok(core) => core_bridge::Core::Component(core),
                Err(error) => {
                    eprintln!("core_component_failed: {error}");
                    std::process::exit(2);
                }
            },
            None => core_bridge::Core::Native(lua),
        };
        serve::run(first, Box::new(move || factory_for_serve()), port, PathBuf::from(ui), core_pool);
        return;
    }

    if command == "rendezvous" {
        let port = flag(&lua_args, "--port").and_then(|value| value.parse().ok()).unwrap_or(8890);
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
        let db = flag(&lua_args, "--db")
            .unwrap_or_else(|| format!("{home}/.wasm-agent/rendezvous.db"));
        if let Some(parent) = std::path::Path::new(&db).parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let bind = flag(&lua_args, "--bind").unwrap_or_else(|| "127.0.0.1".into());
        rendezvous::run(&bind, port, &db);
        return;
    }

    if command == "fleet" {
        // `keygen`, `sign` and `show` are the operator's tools over the roster (docs/MESH.md §1) and
        // live in `wa-mesh` beside the canonical bytes they sign. `push-roster` is not one of them:
        // it needs the node's identity, its policy and its relay, so it falls through to the Lua CLI
        // (`lua/core/fleet.lua`), which dispatches exactly as before.
        if let Some(code) = wa_mesh::fleetkey::run(&lua_args) {
            host::restore_input();
            std::process::exit(code);
        }
    }

    if command == "node" {
        match node::Identity::load() {
            Ok(identity) => {
                if lua_args.get(1).map(String::as_str) == Some("sign") {
                    let message = lua_args.get(2).cloned().unwrap_or_default();
                    println!("{}", identity.sign(&message));
                } else {
                    println!(
                        "{}",
                        serde_json::json!({
                            "node_id": identity.node_id,
                            "public_key": identity.public_key,
                        })
                    );
                }
            }
            Err(error) => {
                eprintln!("node identity: {error}");
                std::process::exit(1);
            }
        }
        return;
    }

    if let Err(error) = lua.do_string(&core_source("lua/core/subagent.lua"), "lua/core/subagent.lua") {
        eprintln!("lua error: {error}");
        std::process::exit(1);
    }
    if let Err(error) = lua.do_string(&core_source("lua/core/init.lua"), "lua/core/init.lua") {
        host::restore_input();
        eprintln!("lua error: {error}");
        std::process::exit(1);
    }
    host::restore_input();
}

#[cfg(test)]
mod db_tests {
    use super::*;

    /// Each interpreter owns its own connection to the same WAL file, so a
    /// transaction one holds open is invisible to another; closing a connection
    /// rolls back a transaction it left open; and repeated open/close is clean.
    #[test]
    fn per_interpreter_connections_are_isolated_and_drop_rolls_back() {
        let dir = std::env::temp_dir().join(format!("wa-db-life-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let path = dir.join("memory.db").to_string_lossy().to_string();
        {
            let setup = open_db(&path);
            setup.execute_batch("CREATE TABLE IF NOT EXISTS t(k TEXT PRIMARY KEY)").unwrap();
        }
        // Repeated create/drop: the pool spawns and retires interpreters all day.
        for _ in 0..8 {
            let connection = open_db(&path);
            let _: i64 = connection.query_row("SELECT COUNT(*) FROM t", [], |row| row.get(0)).unwrap();
        }
        let a = open_db(&path);
        let b = open_db(&path);
        a.execute_batch("BEGIN IMMEDIATE").unwrap();
        a.execute("INSERT INTO t(k) VALUES('a')", []).unwrap();
        let visible: i64 = b.query_row("SELECT COUNT(*) FROM t WHERE k='a'", [], |row| row.get(0)).unwrap();
        assert_eq!(visible, 0, "an uncommitted row must not be visible on another interpreter's connection");
        a.execute_batch("ROLLBACK").unwrap();
        // A transaction left open is rolled back when the interpreter's connection closes.
        a.execute_batch("BEGIN IMMEDIATE").unwrap();
        a.execute("INSERT INTO t(k) VALUES('b')", []).unwrap();
        drop(a);
        let after: i64 = b.query_row("SELECT COUNT(*) FROM t WHERE k='b'", [], |row| row.get(0)).unwrap();
        assert_eq!(after, 0, "closing a connection must roll back its open transaction");
        // A statement error is RETURNED, not forced into a rollback: the caller can
        // recover inside the transaction. BEGIN; INSERT A; a bad statement; INSERT B;
        // explicit ROLLBACK must remove BOTH rows. A forced rollback here would have
        // ended the transaction, made INSERT B autocommit, and left it behind.
        b.execute_batch("BEGIN IMMEDIATE").unwrap();
        b.execute("INSERT INTO t(k) VALUES('c')", []).unwrap();
        let bad = b.execute("INSERT INTO no_such_table(k) VALUES('x')", []);
        assert!(bad.is_err(), "a bad statement must return an error");
        assert!(!b.is_autocommit(), "a returned statement error must not end the transaction");
        b.execute("INSERT INTO t(k) VALUES('d')", []).unwrap();
        b.execute_batch("ROLLBACK").unwrap();
        let recovered: i64 = b.query_row("SELECT COUNT(*) FROM t", [], |row| row.get(0)).unwrap();
        assert_eq!(recovered, 0, "an explicit rollback must remove both rows, not leave the second autocommitted");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// `:memory:` must be one shared database, not a silent per-interpreter split.
    #[test]
    fn an_in_memory_database_is_shared_not_split() {
        let first = open_db(":memory:");
        let second = open_db(":memory:");
        first.execute_batch("CREATE TABLE IF NOT EXISTS mem(k TEXT PRIMARY KEY)").unwrap();
        first.execute("INSERT INTO mem(k) VALUES('x')", []).unwrap();
        let seen: i64 = second.query_row("SELECT COUNT(*) FROM mem", [], |row| row.get(0)).unwrap();
        assert_eq!(seen, 1, "an in-memory database must be shared across interpreters");
    }
}
