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


/// The parent this supervisor started under, read once at startup. A parent that is already gone (`getppid() == 1`)
/// means the starter went before we looked: exit now rather than wait for a check that cannot change.
///
/// WHY A POLL AND NOT `PR_SET_PDEATHSIG` (29/11). The signal killed the supervisor the moment its starter exited,
/// with no chance to ask whether anyone else still used it - and a home is shared: a short-lived `wa` script that
/// happened to start the supervisor took it down under the long-lived node that had adopted it, with that node's
/// operations inside (test-federated-connector-read: the relay's read session left "accepted" for ever, and every
/// later call refused with "Connection refused"). The watchdog below asks the same question every 500 ms and exits
/// only when nobody this supervisor served is alive.
#[cfg(target_os = "linux")]
fn starting_parent() -> u32 {
    extern "C" {
        fn getppid() -> i32;
    }
    let parent = unsafe { getppid() } as u32;
    if parent == 1 {
        eprintln!("[operations-supervisor] parent already gone; exiting");
        std::process::exit(0);
    }
    parent
}

#[cfg(target_os = "linux")]
fn parent_now() -> u32 {
    extern "C" {
        fn getppid() -> i32;
    }
    unsafe { getppid() as u32 }
}

#[cfg(not(target_os = "linux"))]
fn starting_parent() -> u32 { 0 }

#[cfg(not(target_os = "linux"))]
fn parent_now() -> u32 { 0 }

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

/// The watchdog (ddb054720, both belts in one loop): this supervisor's STARTER is gone when its parent changed
/// (re-parented to init or a subreaper), and its named OWNER is gone when `kill(pid, 0)` fails - which also covers a
/// `kill -9`. Either one ends the supervisor only when no other process it served is still alive
/// (`facts::clients_alive`): a supervisor nobody uses is not left behind, and one a live node uses is not taken from
/// it by whoever happened to start it.
fn watch(parent: u32, owner: Option<u32>) {
    std::thread::spawn(move || loop {
        std::thread::sleep(std::time::Duration::from_millis(500));
        let starter_gone = parent != 0 && parent_now() != parent;
        let owner_gone = owner.is_some_and(|pid| !alive(pid));
        if (starter_gone || owner_gone) && !facts::clients_alive(alive) {
            eprintln!("[operations-supervisor] {} is gone and no process it served is alive; exiting",
                if owner_gone { format!("owner {}", owner.unwrap_or(0)) } else { format!("parent {parent}") });
            std::process::exit(0);
        }
    });
}

fn main() {
    let parent = starting_parent();
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|arg| arg == "--help" || arg == "-h") {
        println!("usage: wa-operations-supervisor [--port 8791] [--rendezvous <file>] [--owner-pid <pid>]\n  own this node's supervised operations (blocks until stopped)\n  the node reaches it through <home>/.wasm-agent/operations-supervisor.json, which this program writes (no environment variable decides it)");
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
    if let Some(owner) = owner { facts::note_client(owner); }
    watch(parent, owner);
    if let Err(error) = server::serve(rendezvous, port) {
        eprintln!("operations-supervisor: {error}");
        std::process::exit(1);
    }
}
