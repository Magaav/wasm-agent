//! The operations supervisor as its own program (`ready-operations-slice-2.md`, stage B).
//!
//! It owns what the node must stop carrying: one supervised external execution with an identity, an owner, an
//! absolute budget, output cursors, cancellation and a terminal outcome. The node reaches it over the loopback
//! wire slice 1 built, with the same JSON in and out.
//!
//! What it can answer for itself it does (`facts.rs`): the pure file questions, the disk cap, the progress rows
//! (one file per owner, the same store the node reads), and its own run/cancel flags. What it cannot know - the
//! node's in-turn marker, its subagent context, its relay deadline - the node sends with the request.
mod facts;
mod server;

use std::path::PathBuf;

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


/// The parent this supervisor started under, read once. Already gone (`getppid() == 1`) means the starter went
/// before we looked: exit now. NOT `PR_SET_PDEATHSIG` any more (29/11): the signal killed the supervisor before it
/// could write down what it was holding, so every operation it ran stayed "accepted" in its record for ever and
/// read as live work (test-federated-connector-read). The watchdog below polls the parent instead and settles first.
#[cfg(target_os = "linux")]
fn parent_now() -> u32 {
    extern "C" {
        fn getppid() -> i32;
    }
    unsafe { getppid() as u32 }
}

#[cfg(not(target_os = "linux"))]
fn parent_now() -> u32 { 0 }

fn starting_parent() -> u32 {
    let parent = parent_now();
    if cfg!(target_os = "linux") && parent == 1 {
        eprintln!("[operations-supervisor] parent already gone; exiting");
        std::process::exit(0);
    }
    parent
}

/// The owner is gone: stop every operation this supervisor still holds, give each record a moment to say so,
/// and exit. Nobody can wait on these operations any more, and a record left "accepted" or "running" would
/// read as live work to every later reader of the operations directory.
pub(crate) fn settle_and_exit(why: String) -> ! {
    let manager = wa_operations_runner::operations::manager();
    let open = |listing: &serde_json::Value| -> Vec<String> {
        listing.as_array().map(|states| states.iter()
            .filter(|state| state["settled"] != true)
            .filter_map(|state| state["operation_id"].as_str().map(str::to_string)).collect()).unwrap_or_default()
    };
    let held = open(&manager.list());
    for id in &held { let _ = manager.cancel(id); }
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while !open(&manager.list()).is_empty() && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    let left = open(&manager.list());
    eprintln!("[operations-supervisor] {why}; stopped {} operation(s){}; exiting", held.len(),
        if left.is_empty() { String::new() } else { format!(", {} not settled within 5 s: {}", left.len(), left.join(" ")) });
    std::process::exit(0);
}

/// Is `pid` still there? `kill(pid, 0)` is the portable-enough test: no signal is sent, an error means gone.
#[cfg(target_os = "linux")]
fn alive(pid: u32) -> bool {
    extern "C" {
        fn kill(pid: i32, sig: i32) -> i32;
    }
    unsafe { kill(pid as i32, 0) == 0 }
}

#[cfg(not(target_os = "linux"))]
fn alive(_pid: u32) -> bool { true }

/// The watchdog (ddb054720's two belts, one loop): the STARTER is gone when this process was re-parented, and the
/// named OWNER is gone when `kill(pid, 0)` fails - which covers a `kill -9` too. Either one settles and exits.
fn watch(parent: u32, owner: Option<u32>) {
    std::thread::spawn(move || loop {
        std::thread::sleep(std::time::Duration::from_millis(500));
        if parent != 0 && parent_now() != parent {
            settle_and_exit(format!("parent {parent} is gone"));
        }
        if let Some(pid) = owner {
            if !alive(pid) { settle_and_exit(format!("owner {pid} is gone")); }
        }
    });
}

/// THE OWNER'S IMAGE IS GONE (13/12): stdin is a pipe only the starting image writes, close-on-exec, so EOF means it
/// exec'd (a /restart) or exited. A restarted process starts its own supervisor with its own environment and never
/// adopts this one, so nothing new will arrive here: the operations already running finish - they are not cancelled,
/// an exec is not a death - and then this process exits.
fn watch_owner_image() {
    std::thread::spawn(|| {
        use std::io::Read;
        let mut stdin = std::io::stdin();
        let mut buffer = [0u8; 64];
        loop {
            match stdin.read(&mut buffer) {
                Ok(0) => break,
                Ok(_) => continue,
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        let manager = wa_operations_runner::operations::manager();
        let open = || manager.list().as_array().map(|states| states.iter().filter(|state| state["settled"] != true).count()).unwrap_or(0);
        let held = open();
        while open() > 0 { std::thread::sleep(std::time::Duration::from_millis(200)); }
        eprintln!("[operations-supervisor] the owner's image is gone (exec or exit); {held} operation(s) were open and have settled; exiting");
        std::process::exit(0);
    });
}

fn main() {
    let parent = starting_parent();
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|arg| arg == "--help" || arg == "-h") {
        println!("usage: wa-operations-supervisor [--port 8791] [--rendezvous <file>] [--owner-pid <pid>] [--owner-exec <id>]\n  own this node's supervised operations (blocks until stopped)\n  the node reaches it through <home>/.wasm-agent/operations-supervisor.json, which this program writes (no environment variable decides it)");
        return;
    }
    let port = flag(&args, "--port").and_then(|value| value.parse().ok()).unwrap_or(8791);
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    let rendezvous = flag(&args, "--rendezvous")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(home).join(".wasm-agent/operations-supervisor.json"));
    // The facts go in BEFORE any verb can ask for one: an operation that ran on the defaults would record no
    // progress row and check no disk cap, which is a silent difference from the node's own path.
    wa_operations_runner::node::install(&facts::SupervisorFacts);
    let owner = flag(&args, "--owner-pid").and_then(|value| value.parse::<u32>().ok());
    let owner_exec = flag(&args, "--owner-exec");
    watch(parent, owner);
    if owner_exec.is_some() { watch_owner_image(); }
    if let Err(error) = server::serve(rendezvous, port, owner, owner_exec) {
        eprintln!("operations-supervisor: {error}");
        std::process::exit(1);
    }
}
