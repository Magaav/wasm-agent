//! wa-ledger: a test row's verdict, kept against the inputs the row really used (06/12/2026).
//!
//! THE LAW IT SERVES (Victor, 06/12): nothing runs twice when once is enough. A row that passed is not run
//! again while everything it asked the filesystem about is unchanged - in this worktree, in another one, on
//! main after the merge, at the health run, at the release. One store, so a verdict made at proof time is a
//! HIT everywhere the same inputs are.
//!
//!   wa-ledger run  --tree <dir> --name <row> [--input k=v]... [--ignore <prefix>]... [--alias <copy>=<original>]... -- <command...>
//!   wa-ledger why  --tree <dir> --name <row> [--input k=v]...
//!   wa-ledger check --tree <dir> --name <row> [--input k=v]... [--embedded k=v]... (exit 0 = need not run)
//!   wa-ledger store --tree <dir> --name <row> [--input k=v]... [--ignore p]... --trace <file> --seconds <n>
//!   wa-ledger compare-lua <prior.rec> <current.rec> (report only)
//!   wa-ledger stats
//!
//! `check` and `store` are `run` in two halves, for a runner whose rows are shell functions it must start itself.
//!
//! `run`: when a stored green record of <row> has every input unchanged it prints `ledger: HIT` and exits 0
//! without running. Otherwise it says which input moved, runs the command under the recorder
//! (trace/watrace.c, $WA_LEDGER_TRACER), and stores a record if - and only if - the command exited 0.
//! A red row is never stored: it runs again every time. The command's own exit code is this program's.
//!
//! WHAT AN INPUT IS. Every path the row asked about: inside the tree it is kept relative to the tree and by
//! CONTENT (a file's sha256, a directory's sorted listing, or `-` for "was not there" - absence is an input);
//! outside the tree it is kept absolute and by size and modification time. Paths the row itself wrote, the
//! temp directories, /proc, /dev, /sys, every `--ignore` prefix and Git's immutable object store are not
//! inputs. `--input k=v` adds what no path can say (the digest of the binary a row runs from a scratch path).
//!
//! GIT IS ASKED, NOT READ. A commit rewrites .git/index and moves a ref whatever it changed. When every git
//! process a row started inside the tree asked a READ-ONLY question (ls-files, rev-parse, status, diff, log ...),
//! the input is that question (`Q:`) and its answer now; the files git itself read under .git are then not
//! inputs. One git command outside the list, or one whose environment redirects the repository, and the row
//! falls back to the files - which is slower and still sound.
//!
//! WHAT IT TRUSTS, and so what must be judged: that the recorder saw every question. `judge-trace.sh` holds
//! it against strace; a row with an empty trace is never stored.
//!
//! No dependency, on purpose: `rustc -O src/main.rs` builds it, and it is in no lock file.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{exit, Command};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

// ---- sha256 (FIPS 180-4), so the tool needs nothing but a compiler ----------------------------------------
const K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
    0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
    0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
    0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
    0xc67178f2,
];

struct Sha256 { state: [u32; 8], buffer: Vec<u8>, length: u64 }

impl Sha256 {
    fn new() -> Self {
        Sha256 {
            state: [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19],
            buffer: Vec::with_capacity(128),
            length: 0,
        }
    }
    fn block(&mut self, chunk: &[u8]) {
        let mut w = [0u32; 64];
        for i in 0..16 { w[i] = u32::from_be_bytes([chunk[i * 4], chunk[i * 4 + 1], chunk[i * 4 + 2], chunk[i * 4 + 3]]); }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let mut v = self.state;
        for i in 0..64 {
            let s1 = v[4].rotate_right(6) ^ v[4].rotate_right(11) ^ v[4].rotate_right(25);
            let ch = (v[4] & v[5]) ^ (!v[4] & v[6]);
            let t1 = v[7].wrapping_add(s1).wrapping_add(ch).wrapping_add(K[i]).wrapping_add(w[i]);
            let s0 = v[0].rotate_right(2) ^ v[0].rotate_right(13) ^ v[0].rotate_right(22);
            let maj = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
            let t2 = s0.wrapping_add(maj);
            v[7] = v[6]; v[6] = v[5]; v[5] = v[4]; v[4] = v[3].wrapping_add(t1);
            v[3] = v[2]; v[2] = v[1]; v[1] = v[0]; v[0] = t1.wrapping_add(t2);
        }
        for i in 0..8 { self.state[i] = self.state[i].wrapping_add(v[i]); }
    }
    fn update(&mut self, data: &[u8]) {
        self.length += data.len() as u64;
        self.buffer.extend_from_slice(data);
        let whole = self.buffer.len() / 64 * 64;
        let pending: Vec<u8> = self.buffer.drain(..whole).collect();
        for chunk in pending.chunks(64) { self.block(chunk); }
    }
    fn hex(mut self) -> String {
        let bits = self.length * 8;
        let mut tail = std::mem::take(&mut self.buffer);
        tail.push(0x80);
        while tail.len() % 64 != 56 { tail.push(0); }
        tail.extend_from_slice(&bits.to_be_bytes());
        for chunk in tail.chunks(64) { self.block(chunk); }
        self.state.iter().map(|x| format!("{:08x}", x)).collect()
    }
}

fn sha_bytes(data: &[u8]) -> String { let mut h = Sha256::new(); h.update(data); h.hex() }

fn sha_file(path: &Path) -> Option<String> {
    let mut file = fs::File::open(path).ok()?;
    let mut h = Sha256::new();
    let mut buffer = vec![0u8; 1 << 16];
    loop {
        let n = file.read(&mut buffer).ok()?;
        if n == 0 { break; }
        h.update(&buffer[..n]);
    }
    Some(h.hex())
}

// ---- what a path is worth, now ---------------------------------------------------------------------------
/// `listed` asks for a directory's listing (the row enumerated it); otherwise a directory is only "there".
fn digest_tree(path: &Path, listed: bool) -> String {
    match fs::symlink_metadata(path) {
        Err(_) => "-".into(),
        Ok(meta) if meta.file_type().is_symlink() => {
            let target = fs::read_link(path).map(|t| t.to_string_lossy().into_owned()).unwrap_or_default();
            match fs::metadata(path) {
                Ok(m) if m.is_file() => format!("l:{}:{}", target, sha_file(path).unwrap_or_else(|| "?".into())),
                Ok(m) if m.is_dir() => format!("l:{}:{}", target, if listed { listing(path) } else { "D".into() }),
                _ => format!("l:{}:-", target),
            }
        }
        Ok(meta) if meta.is_dir() => if listed { listing(path) } else { "D".into() },
        // A WORKTREE'S `.git` IS A POINTER (15/12): one line naming where its git directory is, different in every
        // worktree, so a row proven in one missed in all others on ".git changed" (2313 misses that day). Where
        // the directory is says nothing about the tree; what the row read THROUGH it is recorded as W: below.
        Ok(meta) if meta.is_file() && path.file_name().map(|n| n == ".git").unwrap_or(false) && gitdir_pointer(path).is_some() => "w".into(),
        Ok(meta) if meta.is_file() => format!("f:{}", sha_file(path).unwrap_or_else(|| "?".into())),
        Ok(_) => "o".into(),
    }
}

/// The git directory a worktree's `.git` file points at, canonical; None for a real `.git` directory or anything else.
fn gitdir_pointer(dot_git: &Path) -> Option<String> {
    let text = fs::read_to_string(dot_git).ok()?;
    let target = text.lines().next()?.strip_prefix("gitdir: ")?.trim();
    let target = if Path::new(target).is_absolute() { PathBuf::from(target) } else { dot_git.parent()?.join(target) };
    fs::canonicalize(target).ok().map(|p| p.to_string_lossy().into_owned())
}

fn listing(path: &Path) -> String {
    let mut names: Vec<String> = match fs::read_dir(path) {
        Ok(entries) => entries.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect(),
        Err(_) => return "-".into(),
    };
    // A listing is an input for what the TREE holds. Build output and a neighbour row's half-written temp file
    // are not the tree: with them in, a listing moved between two runs of the same commit (measured 06/12:
    // `rust/` changed under five slow rows and each ran twice).
    names.retain(|n| !(n == "target" || n == "node_modules" || n == "__pycache__" || n.ends_with(".tmp") || n.starts_with(".tmp")));
    names.sort();
    format!("d:{}", sha_bytes(names.join("\n").as_bytes()))
}

/// A file in a worktree's own git directory, by CONTENT: two worktrees' HEADs naming the same branch are the same
/// input although each was written at its own time (size and mtime, digest_outside's rule, said they differ).
fn digest_own_git(path: &Path) -> String {
    match fs::metadata(path) {
        Err(_) => "-".into(),
        Ok(meta) if meta.is_dir() => "D".into(),
        Ok(_) => format!("f:{}", sha_file(path).unwrap_or_else(|| "?".into())),
    }
}

fn digest_outside(path: &Path) -> String {
    match fs::metadata(path) {
        Err(_) => "-".into(),
        Ok(meta) if meta.is_dir() => "D".into(),
        Ok(meta) => format!("m:{}:{}.{}", meta.len(), meta.mtime(), meta.mtime_nsec()),
    }
}

/// THE RUST SOURCES AS ONE DECLARED INPUT. A row that starts cargo or rustc cannot be judged by what it read: a
/// build that is already fresh reads no source at all, so its trace would name none and a later source change
/// would be a false HIT. For such a row the whole of rust/, wit/ and the lock files is the input, by the index
/// plus the content of every path git calls modified or untracked there.
fn rust_sources(tree: &Path) -> String {
    let git = |args: &[&str]| -> Vec<u8> {
        Command::new("git").arg("-C").arg(tree).args(args).output().map(|o| o.stdout).unwrap_or_default()
    };
    let scope = ["--", "rust", "wit", "Cargo.lock", "components.lock"];
    let mut h = Sha256::new();
    let mut index = vec!["ls-files", "-s"]; index.extend_from_slice(&scope);
    h.update(&git(&index));
    let mut status = vec!["status", "--porcelain", "--untracked-files=all"]; status.extend_from_slice(&scope);
    let dirty = git(&status);
    h.update(&dirty);
    for line in String::from_utf8_lossy(&dirty).lines() {
        if line.len() > 3 { h.update(sha_file(&tree.join(&line[3..])).unwrap_or_default().as_bytes()); }
    }
    format!("g:{}", h.hex())
}

/// The git subcommands that only ANSWER: they change no ref, no index and no working file. Anything else makes
/// the row fall back to the files git read.
fn git_reads_only(sub: &str, rest: &[String]) -> bool {
    let has = |flag: &str| rest.iter().any(|a| a == flag);
    match sub {
        "rev-parse" | "ls-files" | "status" | "diff" | "diff-tree" | "diff-index" | "diff-files" | "log" | "show"
        | "cat-file" | "merge-base" | "for-each-ref" | "describe" | "rev-list" | "ls-tree" | "show-ref" | "name-rev"
        | "check-ignore" | "check-attr" | "var" | "version" | "grep" | "blame" | "shortlog" | "count-objects"
        | "merge-tree" | "ls-remote" | "is-ancestor" => true,
        "hash-object" => !has("-w"),
        "config" => has("--get") || has("--get-all") || has("--list") || has("-l") || has("--get-regexp")
            || rest.iter().filter(|a| !a.starts_with('-')).count() == 1,
        "branch" => has("--show-current") || has("--list") || has("-a") || has("-r") || has("--contains") || rest.is_empty(),
        "symbolic-ref" => rest.iter().filter(|a| !a.starts_with('-')).count() <= 1,
        "worktree" => rest.first().map(|a| a == "list").unwrap_or(false),
        "remote" => rest.is_empty() || has("-v") || rest.first().map(|a| a == "get-url" || a == "show").unwrap_or(false),
        "tag" => rest.is_empty() || has("-l") || has("--list") || has("--points-at") || has("--contains"),
        "stash" => rest.first().map(|a| a == "list").unwrap_or(false),
        _ => false,
    }
}

/// One git process as the recorder saw it: where it stood and what it was asked. `None` when the question is
/// not about this tree (a scratch repository); `Err` when it is and cannot be asked again safely.
fn git_question(tree: &str, cwd: &str, argv: &[String], redirected: bool) -> Option<Result<String, String>> {
    let mut dir = normal(cwd);
    let mut i = 1;
    let mut globals: Vec<String> = Vec::new();
    while i < argv.len() {
        let a = argv[i].as_str();
        if a == "-C" && i + 1 < argv.len() {
            let to = &argv[i + 1];
            dir = if to.starts_with('/') { normal(to) } else { normal(&format!("{}/{}", dir, to)) };
            i += 2;
        } else if a == "-c" && i + 1 < argv.len() { globals.push("-c".into()); globals.push(argv[i + 1].clone()); i += 2; }
        else if a == "--no-pager" || a == "--no-optional-locks" || a == "--literal-pathspecs" || a == "--no-replace-objects" { i += 1; }
        else if a.starts_with("--git-dir") || a.starts_with("--work-tree") || a.starts_with("--namespace") || a.starts_with("--exec-path") {
            let inside = dir == tree || dir.starts_with(&format!("{}/", tree)) || a.contains(tree);
            return if inside { Some(Err(format!("git was given {}", a))) } else { None };
        } else { break; }
    }
    let inside = dir == tree || dir.starts_with(&format!("{}/", tree));
    if !inside { return None; }
    if redirected { return Some(Err("a git process ran with its repository redirected by the environment".into())); }
    if i >= argv.len() { return Some(Ok(String::new())); } // bare `git`: asks nothing
    let sub = argv[i].as_str();
    let rest = &argv[i + 1..];
    if !git_reads_only(sub, rest) { return Some(Err(format!("git {} is not a read-only question", sub))); }
    let relative = if dir == tree { String::new() } else { dir[tree.len() + 1..].to_string() };
    let mut parts: Vec<String> = vec![relative];
    parts.extend(globals);
    for a in &argv[i..] { parts.push(a.replace(tree, "{TREE}")); }
    Some(Ok(parts.join("\x1f")))
}

/// Ask git the recorded question again, in this tree, and digest the answer (its output and its exit code).
fn git_answer(question: &str, tree: &Path) -> String {
    let tree_text = tree.to_string_lossy().into_owned();
    let mut parts = question.split('\x1f');
    let relative = parts.next().unwrap_or("");
    let args: Vec<String> = parts.map(|a| a.replace("{TREE}", &tree_text)).collect();
    let dir = if relative.is_empty() { tree.to_path_buf() } else { tree.join(relative) };
    if !dir.is_dir() { return "-".into(); }
    let mut command = Command::new("git");
    command.current_dir(&dir).args(&args).env("GIT_OPTIONAL_LOCKS", "0").env("GIT_TERMINAL_PROMPT", "0").env_remove("LD_PRELOAD").env_remove("WA_TRACE_FILE");
    for name in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_NAMESPACE", "GIT_PAGER", "PAGER"] { command.env_remove(name); }
    command.stdin(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    match command.output() {
        Err(_) => "?".into(),
        Ok(out) => {
            let text = String::from_utf8_lossy(&out.stdout).replace(&tree_text, "{TREE}");
            format!("q:{}:{}", out.status.code().unwrap_or(-1), sha_bytes(text.as_bytes()))
        }
    }
}

/// Lexical normalisation: the recorder writes what the row asked, `..` and `.` included.
fn normal(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part { "" | "." => {}, ".." => { parts.pop(); }, other => parts.push(other) }
    }
    format!("/{}", parts.join("/"))
}

// ---- a record -------------------------------------------------------------------------------------------
#[derive(Default)]
struct Record { seconds: f64, at: u64, inputs: BTreeMap<String, String> }

fn read_record(path: &Path) -> Option<(Record, String)> {
    let text = fs::read_to_string(path).ok()?;
    let mut record = Record::default();
    for line in text.lines() {
        let mut cols = line.splitn(3, '\t');
        match (cols.next(), cols.next(), cols.next()) {
            (Some("secs"), Some(v), _) => record.seconds = v.parse().unwrap_or(0.0),
            (Some("at"), Some(v), _) => record.at = v.parse().unwrap_or(0),
            (Some("i"), Some(key), Some(value)) => { record.inputs.insert(key.to_string(), value.to_string()); }
            _ => {}
        }
    }
    Some((record, text))
}

/// The current digest of one recorded input key: `T<listed>:<relative>`, `A:<absolute>` or `X:<name>`.
fn current(key: &str, tree: &Path, extra: &BTreeMap<String, String>) -> String {
    if let Some(rest) = key.strip_prefix("T1:") { return digest_tree(&tree.join(rest), true); }
    if let Some(rest) = key.strip_prefix("T0:") { return digest_tree(&tree.join(rest), false); }
    if let Some(rest) = key.strip_prefix("A:") { return digest_outside(Path::new(rest)); }
    // W: a file in THIS tree's own git directory (a worktree's HEAD, index, ...), read again in the tree asked about.
    if let Some(rest) = key.strip_prefix("W:") {
        return match gitdir_pointer(&tree.join(".git")) { Some(dir) => digest_own_git(&Path::new(&dir).join(rest)), None => "-".into() };
    }
    if let Some(rest) = key.strip_prefix("X:") { return extra.get(rest).cloned().unwrap_or_else(|| "-".into()); }
    if key == "G:rust" { return rust_sources(tree); }
    if let Some(rest) = key.strip_prefix("Q:") { return git_answer(rest, tree); }
    "?".into()
}

/// None when every input still has its recorded digest; otherwise the first one that moved, said plainly.
fn first_moved(record: &Record, tree: &Path, extra: &BTreeMap<String, String>,
               rejected: &mut Vec<(String, String)>, observed: Option<&mut Option<(String, String)>>) -> Option<String> {
    for (key, was) in &record.inputs {
        let now = current(key, tree, extra);
        if &now != was {
            if let Some(slot) = observed { *slot = Some((key.clone(), now.clone())); }
            rejected.push((key.clone(), was.clone()));
            let what = if was == "-" { "appeared" } else if now == "-" { "is gone" } else { "changed" };
            if let Some(question) = key.strip_prefix("Q:") {
                let mut parts = question.split('\x1f');
                let relative = parts.next().unwrap_or("");
                let asked: Vec<&str> = parts.collect();
                return Some(format!("git {} answers differently{}", asked.join(" "), if relative.is_empty() { String::new() } else { format!(" in {}", relative) }));
            }
            return Some(format!("{} {}", &key[key.find(':').map(|i| i + 1).unwrap_or(0)..], what));
        }
    }
    None
}

struct Args { tree: PathBuf, name: String, extra: BTreeMap<String, String>, maybe: BTreeMap<String, String>, ignore: Vec<String>, alias: Vec<(String, String)>, command: Vec<String>, trace: Option<PathBuf>, seconds: f64 }

fn parse(mut argv: Vec<String>) -> Args {
    let mut args = Args { tree: PathBuf::from("."), name: String::new(), extra: BTreeMap::new(), maybe: BTreeMap::new(), ignore: Vec::new(), alias: Vec::new(), command: Vec::new(), trace: None, seconds: 0.0 };
    let mut i = 0;
    while i < argv.len() {
        let take = |i: &mut usize, argv: &Vec<String>| -> String { *i += 1; argv.get(*i).cloned().unwrap_or_else(|| usage("a flag is missing its value")) };
        match argv[i].as_str() {
            "--tree" => args.tree = PathBuf::from(take(&mut i, &argv)),
            "--name" => args.name = take(&mut i, &argv),
            "--ignore" => args.ignore.push(normal(&take(&mut i, &argv))),
            "--alias" => {
                let pair = take(&mut i, &argv);
                let (from, to) = pair.split_once('=').unwrap_or_else(|| usage("--alias takes <copy>=<original>"));
                // The original is matched against --tree, which is canonical; so is a copy the tracer saw by its real path.
                let canon = |p: &str| fs::canonicalize(p).map(|c| c.to_string_lossy().into_owned()).unwrap_or_else(|_| normal(p));
                args.alias.push((canon(from), canon(to)));
            }
            "--trace" => args.trace = Some(PathBuf::from(take(&mut i, &argv))),
            "--seconds" => args.seconds = take(&mut i, &argv).parse().unwrap_or(0.0),
            "--input" => {
                let pair = take(&mut i, &argv);
                let (k, v) = pair.split_once('=').unwrap_or_else(|| usage("--input takes name=value"));
                args.extra.insert(k.to_string(), v.to_string());
            }
            "--embedded" => {
                let pair = take(&mut i, &argv);
                let (k, v) = pair.split_once('=').unwrap_or_else(|| usage("--embedded takes name=value"));
                args.maybe.insert(k.to_string(), v.to_string());
            }
            "--" => { args.command = argv.split_off(i + 1); break; }
            other => usage(&format!("unknown argument {}", other)),
        }
        i += 1;
    }
    if args.name.is_empty() { usage("--name <row> is required"); }
    args.tree = fs::canonicalize(&args.tree).unwrap_or_else(|_| usage("--tree does not exist"));
    args
}

fn usage(why: &str) -> ! {
    eprintln!("wa-ledger: {}\n  wa-ledger run  --tree <dir> --name <row> [--input k=v]... [--ignore <prefix>]... -- <command...>\n  wa-ledger why  --tree <dir> --name <row> [--input k=v]...\n  wa-ledger compare-lua <prior.rec> <current.rec>\n  wa-ledger stats", why);
    exit(2)
}

fn store() -> PathBuf {
    if let Ok(dir) = std::env::var("WA_LEDGER_STORE") { if !dir.is_empty() { return PathBuf::from(dir); } }
    let home = std::env::var("WASM_AGENT_HOME").or_else(|_| std::env::var("HOME")).unwrap_or_else(|_| "/tmp".into());
    Path::new(&home).join(".wasm-agent").join("ledger")
}

fn now() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0) }

fn journal(event: &str, name: &str, seconds: f64, why: &str) {
    let dir = store();
    let _ = fs::create_dir_all(&dir);
    // ONE write per line: rows run in parallel, and a line written in pieces interleaved with its neighbour's.
    let line = format!("{}\t{}\t{}\t{:.3}\t{}\n", now(), event, name, seconds, why.replace('\t', " ").replace('\n', " "));
    if let Ok(mut file) = fs::OpenOptions::new().create(true).append(true).open(dir.join("journal.tsv")) {
        let _ = file.write_all(line.as_bytes());
    }
}

// Diagnostics for check only. A private file per lookup (not per row) survives
// only until fast-result joins the final attempt. No journal or verdict input.
struct LookupBinding { dir: PathBuf, proof: String, attempt: String }
impl LookupBinding {
    fn new() -> Option<Self> {
        let proof = std::env::var("WA_LEDGER_SHADOW_PROOF_ID").ok()?;
        let attempt = std::env::var("WA_LEDGER_LOOKUP").ok()?;
        let dir = std::env::var("WA_LEDGER_TRACES").ok()?;
        if proof.is_empty() || dir.is_empty() || attempt.is_empty() || attempt.len() > 64
            || !attempt.bytes().all(|b| b.is_ascii_digit() || b == b'.') { return None; }
        Some(Self { dir: dir.into(), proof, attempt })
    }
    fn save(&self, row: &str, facts: &str) {
        use std::os::unix::fs::OpenOptionsExt;
        if facts.is_empty() || facts.len() > 256 * 1024 { return; }
        let key = sha_bytes(format!("{}\0{}\0{}", self.proof, row, self.attempt).as_bytes());
        let sum = sha_bytes(format!("{key}\0{facts}").as_bytes());
        if let Ok(mut f) = fs::OpenOptions::new().write(true).create_new(true).mode(0o600)
            .open(self.dir.join(format!("{key}.lookup"))) {
            let _ = f.write_all(format!("{sum}\n{facts}").as_bytes());
        }
    }
}

// A concurrent publish/prune or unreadable listing cannot establish absence.
fn directory_stamp(dir: &Path) -> Option<(u64, u64, i64, i64)> {
    let m = fs::symlink_metadata(dir).ok()?;
    m.is_dir().then(|| (m.dev(), m.ino(), m.ctime(), m.ctime_nsec()))
}
fn missing_row(dir: &Path) -> bool {
    let absent = |p: &Path| fs::symlink_metadata(p).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound);
    let Some(rows) = dir.parent() else { return false; };
    absent(dir) && (directory_stamp(rows).is_some() || absent(rows))
}

// Compare only what the lookup knew. A skipped path or Git question stays
// unknown; never run `current` again. Same pseudonyms as the F1 shadow.
fn miss_inputs(file: &Path, body: &str, args: &Args, merged: &BTreeMap<String, String>,
               moved: Option<(String, String)>) -> Option<String> {
    let baseline = file.file_stem()?.to_str()?;
    let (stamp, digest) = baseline.split_once('-')?;
    if stamp.len() != 20 || !stamp.bytes().all(|b| b.is_ascii_digit()) { return None; }
    if !fs::symlink_metadata(file).ok()?.is_file() || body.len() > 512 * 1024 || !body.ends_with('\n')
        || digest != &sha_bytes(body.as_bytes())[..16] { return None; }
    let (row, inputs) = input_table(body).ok()?;
    if row != args.name || inputs.is_empty() || inputs.len() > 1024 { return None; }
    let mut out = format!("{baseline}\n");
    for (k, was) in &inputs {
        // first_moved visits the sorted table until its first mismatch.
        let now = match (k.strip_prefix("X:"), &moved) {
            (Some(name), _) => merged.get(name),
            (_, Some((key, value))) if k == key => Some(value),
            (_, Some((key, _))) if k < key => Some(was),
            _ => None,
        };
        let key = match k.as_str() {
            "X:artifact-mode" | "X:artifact-sources" | "X:artifact-non-lua-embeds" | "X:bin" | "X:runner"
            | "X:row" | "X:embedded" | "X:env" | "G:rust" => k.clone(),
            _ => match k.split_once(':') {
                Some((prefix @ ("T0" | "T1" | "A" | "W" | "Q" | "X"), _)) => format!("{prefix}:{}", sha_bytes(k.as_bytes())),
                _ => return None,
            },
        };
        let encode = |s: Option<&String>| match s {
            Some(v) if comparison_status(k, s, s) == "same" => sha_bytes(v.as_bytes()),
            _ => "?".into(),
        };
        out.push_str(&format!("{key}\t{}\t{}\n", encode(Some(was)), encode(now)));
    }
    Some(out)
}

/// Newest first. Returns the record that is valid now, or why none is.
fn lookup(args: &Args, promote: bool, mut facts: Option<&mut String>) -> Result<Record, String> {
    let dir = store().join("rows").join(sha_bytes(args.name.as_bytes()));
    let before = facts.as_ref().and_then(|_| directory_stamp(&dir));
    let mut files: Vec<PathBuf> = match fs::read_dir(&dir) {
        Ok(entries) => entries.filter_map(|entry| {
            match entry {
                Ok(e) if e.path().extension().is_some_and(|x| x == "rec") => Some(e.path()),
                // Also reject diagnostic evidence during a concurrent store (.tmp).
                _ => { facts = None; None }
            }
        }).collect(),
        Err(e) => {
            if facts.is_some() && e.kind() == std::io::ErrorKind::NotFound && before.is_none() && missing_row(&dir) {
                if let Some(out) = facts { *out = "no_prior\n".into(); }
            }
            return Err("no record of this row yet".into());
        }
    };
    if files.is_empty() {
        if before.is_some() && before == directory_stamp(&dir) {
            if let Some(out) = facts { *out = "no_prior\n".into(); }
        }
        return Err("no record of this row yet".into());
    }
    files.sort();
    files.reverse();
    let mut why = None;
    let mut identity = None;
    let mut merged = args.maybe.clone();
    merged.extend(args.extra.clone());
    // Up to 24 historical versions often fail on exactly the same input. A mismatch
    // can only reject another candidate during this lookup. Never cache a pass:
    // every hit must still read and validate all inputs, including Git answers.
    let mut rejected = Vec::new();
    let mut baseline = None;
    let mut observed = None;
    for file in &files {
        if let Some((record, body)) = read_record(file) {
            // Reject incompatible branches before hashing files or replaying Git. Required
            // inputs must be present; embedded inputs still bind only records naming them.
            if let Some(name) = args.extra.keys().find(|k| !record.inputs.contains_key(&format!("X:{}", k))) {
                if facts.is_some() && baseline.is_none() { baseline = Some((file, body)); }
                identity.get_or_insert_with(|| format!("input {} was not part of that record", name));
                continue;
            }
            if let Some((key, _)) = record.inputs.range("X:".to_owned()..)
                .take_while(|(k, _)| k.starts_with("X:"))
                .find(|(k, v)| merged.get(&k[2..]) != Some(*v)) {
                if facts.is_some() && baseline.is_none() { baseline = Some((file, body)); }
                identity.get_or_insert_with(|| format!("{} changed", &key[2..]));
                continue;
            }
            if rejected.iter().any(|(key, value)| record.inputs.get(key) == Some(value)) { continue; }
            // Prefer the first identity-compatible candidate, as the MISS line does.
            let capture = facts.is_some() && why.is_none();
            if capture { baseline = Some((file, body)); }
            match first_moved(&record, &args.tree, &merged, &mut rejected, capture.then_some(&mut observed)) {
                None => {
                    // Keep a proven hot variant through churn on other branches. Never
                    // refresh on `why`, a failed validation or a mere identity match.
                    if promote && file != &files[0] {
                        let _ = fs::File::open(file).and_then(|f| f.set_modified(SystemTime::now()));
                    }
                    return Ok(record);
                }
                Some(moved) => { why.get_or_insert(moved); }
            }
        } else { facts = None; }
    }
    if let (Some(out), Some((file, body))) = (facts, baseline) {
        if before.is_some() && before == directory_stamp(&dir) {
            *out = miss_inputs(file, &body, args, &merged, observed).unwrap_or_default();
        }
    }
    let reason = match why {
        Some(moved) => format!("{} (newest matching declared inputs", moved),
        None => format!("{} (no matching declared inputs", identity.unwrap_or_else(|| "no readable record".into())),
    };
    Err(format!("{} of {} record(s))", reason, files.len()))
}

fn ignored(path: &str, ignore: &[String]) -> bool {
    const ALWAYS: [&str; 4] = ["/proc", "/dev", "/sys", "/tmp"];
    ALWAYS.iter().any(|p| path == *p || path.starts_with(&format!("{}/", p)))
        || ignore.iter().any(|p| path == p || path.starts_with(&format!("{}/", p)))
}

fn run(args: Args) -> ! {
    if args.command.is_empty() { usage("run needs -- <command...>"); }
    let why = match lookup(&args, true, None) {
        Ok(record) => {
            println!("ledger: HIT {} - passed with these {} input(s) unchanged, {:.1} s not spent", args.name, record.inputs.len(), record.seconds);
            journal("hit", &args.name, record.seconds, "");
            exit(0)
        }
        Err(why) => why,
    };
    println!("ledger: MISS {} - {}", args.name, why);
    let tracer = std::env::var("WA_LEDGER_TRACER").unwrap_or_default();
    let scratch = std::env::temp_dir().join(format!("wa-ledger-{}-{}", std::process::id(), now()));
    let _ = fs::create_dir_all(&scratch);
    let trace = scratch.join("trace");
    let mut command = Command::new(&args.command[0]);
    command.args(&args.command[1..]);
    if !tracer.is_empty() && Path::new(&tracer).is_file() {
        let preload = match std::env::var("LD_PRELOAD") { Ok(old) if !old.is_empty() => format!("{}:{}", tracer, old), _ => tracer.clone() };
        command.env("LD_PRELOAD", preload).env("WA_TRACE_FILE", &trace);
    }
    let started = Instant::now();
    let status = command.status();
    let seconds = started.elapsed().as_secs_f64();
    let code = match status { Ok(s) => s.code().unwrap_or(1), Err(e) => { eprintln!("wa-ledger: cannot start {}: {}", args.command[0], e); 127 } };
    let mut note = String::from(&why);
    if code == 0 {
        if let Err(cannot) = keep(&trace, &args, seconds) { println!("ledger: NOT STORED {} - {}", args.name, cannot); note = format!("{}; not stored: {}", note, cannot); }
    }
    journal(if code == 0 { "miss" } else { "red" }, &args.name, seconds, &note);
    let _ = fs::remove_dir_all(&scratch);
    exit(code)
}

/// Write the record of one green run: its inputs as they are now, from the trace the recorder left.
fn keep(trace: &Path, args: &Args, seconds: f64) -> Result<usize, String> {
    let (inputs, observed) = record_from(trace, args)?;
    let dir = store().join("rows").join(sha_bytes(args.name.as_bytes()));
    fs::create_dir_all(&dir).map_err(|e| format!("cannot make {}: {}", dir.display(), e))?;
    let mut body = format!("name\t{}\nsecs\t{:.3}\nat\t{}\n", args.name, seconds, now());
    for (key, value) in &inputs { body.push_str(&format!("i\t{}\t{}\n", key, value)); }
    // Metadata only. Not an `i` line: neither the presence nor the value can
    // satisfy (or add) a lookup input. Old records simply have no prediction.
    if args.name.starts_with("lua:scripts/") {
        if let Some(key) = shadow_key() { body.push_str(&format!("shadow-v2\t{key}:{observed}\n")); }
    }
    // Named by time and content, so two worktrees storing at once never collide and newest sorts last.
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let file = dir.join(format!("{:020}-{}.rec", nanos, &sha_bytes(body.as_bytes())[..16]));
    let temp = dir.join(format!(".{}-{}.tmp", std::process::id(), nanos));
    fs::write(&temp, body).and_then(|_| fs::rename(&temp, &file)).map_err(|e| format!("cannot write {}: {}", file.display(), e))?;
    prune(&dir);
    Ok(inputs.len())
}

/// `check`: the runner asks before it runs a row. Exit 0 and one line when the row need not run.
fn check(args: Args) -> ! {
    let binding = LookupBinding::new();
    let mut facts = String::new();
    match lookup(&args, true, binding.as_ref().map(|_| &mut facts)) {
        Ok(record) => {
            println!("ledger: HIT {} - passed with these {} input(s) unchanged, {:.1} s not spent", args.name, record.inputs.len(), record.seconds);
            journal("hit", &args.name, record.seconds, "");
            exit(0)
        }
        Err(why) => {
            if let Some(binding) = binding { binding.save(&args.name, &facts); }
            println!("ledger: MISS {} - {}", args.name, why); journal("why", &args.name, 0.0, &why); exit(1) }
    }
}

/// `store`: the runner ran the row itself, under the recorder, and it passed.
fn store_verb(args: Args) -> ! {
    let trace = args.trace.clone().unwrap_or_else(|| usage("store needs --trace <file>"));
    match keep(&trace, &args, args.seconds) {
        Ok(count) => { journal("miss", &args.name, args.seconds, &format!("stored {} input(s)", count)); exit(0) }
        Err(cannot) => { println!("ledger: NOT STORED {} - {}", args.name, cannot); journal("miss", &args.name, args.seconds, &format!("not stored: {}", cannot)); exit(1) }
    }
}

/// Keep the 24 most recently used records of a row: enough for the branches in flight, bounded for ever.
fn prune(dir: &Path) {
    let mut files: Vec<PathBuf> = fs::read_dir(dir).map(|e| e.filter_map(|x| x.ok()).map(|x| x.path()).filter(|p| p.extension().map(|x| x == "rec").unwrap_or(false)).collect()).unwrap_or_default();
    // Recency is only an eviction hint. Lookup still uses creation order and full validation.
    files.sort_by_cached_key(|p| (p.metadata().and_then(|m| m.modified()).ok(), p.clone()));
    while files.len() > 24 { let _ = fs::remove_file(files.remove(0)); }
}

fn record_from(trace: &Path, args: &Args) -> Result<(BTreeMap<String, String>, bool), String> {
    let text = fs::read(trace).map_err(|_| "the recorder left no trace (no $WA_LEDGER_TRACER, or the command cannot be preloaded)".to_string())?;
    let text = String::from_utf8_lossy(&text);
    let tree = args.tree.to_string_lossy().into_owned();
    let tree_prefix = format!("{}/", tree);
    let mut written: BTreeSet<String> = BTreeSet::new();
    let mut asked: BTreeMap<String, bool> = BTreeMap::new(); // path -> was it listed
    let mut by_other: BTreeSet<String> = BTreeSet::new();    // paths a process that is NOT git asked about
    let mut git_pids: BTreeSet<String> = BTreeSet::new();
    let mut questions: BTreeSet<String> = BTreeSet::new();
    let mut git_refused: Option<String> = None;
    let mut product_pids: BTreeSet<String> = BTreeSet::new(); // processes that ARE the product binary (`wa`)
    let mut read_tree_lua: BTreeSet<String> = BTreeSet::new(); // ... and the ones that opened the tree's own Lua
    let script = args.name.strip_prefix("lua:").map(|s| format!("{tree_prefix}{s}"));
    let mut script_reads = BTreeSet::new();
    let mut lua_reads = BTreeSet::new();
    let tree_lua = format!("{}/lua/", tree);
    // Two passes: a git process's own line is written by its constructor, before any path it asks about.
    for line in text.lines() {
        let cols: Vec<&str> = line.splitn(4, '\t').collect();
        if cols.len() == 4 && cols[0] == "g" {
            git_pids.insert(cols[2].to_string());
            let mut fields = cols[3].split('\x1f');
            let cwd = fields.next().unwrap_or("");
            let argv: Vec<String> = fields.map(|a| a.to_string()).collect();
            if cols[1] != "0" && git_question(&tree, cwd, &argv, false).is_some() {
                git_refused.get_or_insert("a git line was cut or its repository was redirected".into());
                continue;
            }
            match git_question(&tree, cwd, &argv, false) {
                None => {}
                Some(Ok(question)) => { if !question.is_empty() { questions.insert(question); } }
                Some(Err(why)) => { git_refused.get_or_insert(why); }
            }
        }
    }
    let mut lines = 0usize;
    let mut builds = false;
    for line in text.lines() {
        let mut cols = line.splitn(4, '\t');
        let (kind, _ok, pid, path) = match (cols.next(), cols.next(), cols.next(), cols.next()) { (Some(k), Some(o), Some(i), Some(p)) => (k, o, i, p), _ => continue };
        lines += 1;
        if kind == "g" { continue; }
        // SQLite is handed `file:/abs/path?mode=ro`; the recorder sees a relative name and joins it to the cwd.
        let path = match path.find("/file:/") {
            Some(at) => { let rest = &path[at + 6..]; normal(rest.split('?').next().unwrap_or(rest)) }
            None => normal(path),
        };
        // A COPY IS ITS ORIGINAL (15/12). fast.sh stages the tree's Lua into a per-run scratch directory and every
        // `wa` reads it there, so the record named a path the next run never has ("wa-fast-lua-XXXX/... is gone",
        // 2100 misses that day) and no process "opened the tree's own Lua" - the binary's bytes became every row's
        // input, and one Lua edit re-ran every row on "bin changed" (8845). `--alias <copy>=<original>` names a
        // read of the copy by the tracked file it was copied from; a path only the copy has (its manifest.txt,
        // derived from the files and the commit) is not an input.
        let path = match args.alias.iter().find(|(from, _)| path == *from || path.starts_with(&format!("{}/", from))) {
            Some((from, to)) => {
                let original = format!("{}{}", to, &path[from.len()..]);
                if !Path::new(&original).exists() { continue; }
                original
            }
            None => path,
        };
        // Static wa cannot be observed by LD_PRELOAD. Even when a helper
        // opened the script, it cannot vouch for the actual Lua interpreter.
        if kind == "o" && _ok == "1" {
            if script.as_ref() == Some(&path) { script_reads.insert(pid.to_string()); }
            if path.starts_with(&tree_lua) && path.ends_with(".lua") { lua_reads.insert(pid.to_string()); }
        }
        if kind == "o" && path.starts_with(&tree_lua) { read_tree_lua.insert(pid.to_string()); }
        if kind == "x" {
            if path.rsplit('/').next().unwrap_or("") == "wa" { product_pids.insert(pid.to_string()); }
            let program = path.rsplit('/').next().unwrap_or("");
            if program == "cargo" || program == "rustc" { builds = true; }
        }
        if kind == "w" { written.insert(path); continue; }
        if !git_pids.contains(pid) { by_other.insert(path.clone()); }
        let listed = asked.entry(path).or_insert(false);
        if kind == "d" { *listed = true; }
    }
    if lines == 0 { return Err("the trace is empty: nothing this row did was seen".into()); }
    let mut inputs: BTreeMap<String, String> = BTreeMap::new();
    let store_root = normal(&store().to_string_lossy());
    let store_prefix = format!("{}/", store_root);
    // Git's own reading of a repository is replaced by its questions when every question could be asked again.
    let git_asked = git_refused.is_none();
    let own_gitdir = gitdir_pointer(&args.tree.join(".git"));
    let in_git_dir = |path: &str| path.contains("/.git/") || path.ends_with("/.git");
    for (path, listed) in &asked {
        if written.contains(path) { continue; }
        // What ONLY git asked about - under .git, or a tracked file it stat'ed to answer `status` - is covered by
        // asking the question again (measured by this crate's own test: `git status scripts/` stats docs/ too).
        if git_asked && !by_other.contains(path) && (in_git_dir(path) || path.starts_with(&tree_prefix)) { continue; }
        if path == &tree { continue; }
        if let Some(relative) = path.strip_prefix(&tree_prefix) {
            // Git's object store is content-addressed and append-only: an object that is there never changes,
            // and what a row learns from it is decided by the refs and HEAD it also read, which ARE inputs.
            if relative.starts_with(".git/objects/") || relative == ".git/objects" { continue; }
            // `.git/wa-*` is the factory's own bookkeeping (results, kept evidence, proofs): it moves on every run
            // and says nothing about the tree under test.
            if relative.starts_with(".git/wa-") { continue; }
            // Whether a build-output directory is THERE says what was built on this machine, not what the tree is
            // (measured 06/12: a 229 s row ran again on "rust/target is gone"). A file a row reads INSIDE one is
            // still an input, by content.
            let leaf = relative.rsplit('/').next().unwrap_or("");
            if leaf == "target" || leaf == "node_modules" || leaf == "__pycache__" { continue; }
            // A row that builds has the Rust sources as its input (G:rust below); what cargo left in a target
            // directory is that input's shadow, and it moves whenever anything builds.
            if builds && (relative.contains("/target/") || relative.ends_with("/target") || relative.starts_with("target/")) { continue; }
            let key = format!("T{}:{}", if *listed { 1 } else { 0 }, relative);
            let value = digest_tree(Path::new(path), *listed);
            inputs.insert(key, value);
        } else {
            if ignored(path, &args.ignore) { continue; }
            // The ledger's own store is never an input: a row that reads the node home would otherwise miss on the
            // journal line its neighbour just wrote.
            if path.starts_with(&store_prefix) || path == store_root.as_str() { continue; }
            if builds && (path.contains("/target/") || path.ends_with("/.rustc_info.json")) { continue; }
            if let Some(relative) = own_gitdir.as_ref().and_then(|d| path.strip_prefix(&format!("{}/", d))) {
                inputs.insert(format!("W:{}", relative), digest_own_git(Path::new(path)));
                continue;
            }
            inputs.insert(format!("A:{}", path), digest_outside(Path::new(path)));
        }
    }
    for (name, value) in &args.extra { inputs.insert(format!("X:{}", name), value.clone()); }
    if builds { inputs.insert("G:rust".into(), rust_sources(&args.tree)); }
    // THE COPY OF THE LUA TREE INSIDE THE BINARY IS AN INPUT ONLY FOR A ROW THAT USED IT. The binary embeds
    // lua/core, so every Lua edit is a new binary (measured 06/12: one module changed and 366 rows ran again on
    // "bin changed"). A row whose `wa` processes all opened the tree's own Lua read THAT, and those files are its
    // inputs by content; a `wa` process that opened none ran the embedded copy, which no path names - so the
    // binary's bytes are its input.
    if product_pids.iter().any(|pid| !read_tree_lua.contains(pid)) {
        for (name, value) in &args.maybe { inputs.insert(format!("X:{}", name), value.clone()); }
    }
    if git_asked { for question in &questions { inputs.insert(format!("Q:{}", question), git_answer(question, &args.tree)); } }
    let observed = product_pids.iter().any(|pid| script_reads.contains(pid) && lua_reads.contains(pid));
    Ok((inputs, observed))
}

// Compare explicit snapshots, not cache candidates. In particular this must not
// call lookup/current: the report neither searches for a hit nor replays Git questions.
fn comparison_record(path: &str) -> Result<(String, BTreeMap<String, String>), String> {
    let body = fs::read_to_string(path).map_err(|e| e.to_string())?;
    comparison_body(&body)
}

fn comparison_body(body: &str) -> Result<(String, BTreeMap<String, String>), String> {
    let pair = input_table(body)?;
    if !pair.0.starts_with("lua:scripts/") || !pair.0.ends_with(".lua") {
        return Err("expected a Lua row name (lua:scripts/….lua)".into());
    }
    Ok(pair)
}

fn input_table(body: &str) -> Result<(String, BTreeMap<String, String>), String> {
    let mut name = None;
    let mut inputs = BTreeMap::new();
    for line in body.lines() {
        match line.splitn(3, '\t').collect::<Vec<_>>().as_slice() {
            ["name", value] if name.is_none() => name = Some(*value),
            ["secs" | "at" | "shadow-v1" | "shadow-v2", _] => (),
            ["i", key, value] if !key.is_empty() => {
                if inputs.insert((*key).to_owned(), (*value).to_owned()).is_some() {
                    return Err("duplicate input key".into());
                }
            }
            _ => return Err("malformed record line".into()),
        }
    }
    let name = name.ok_or("missing row name")?;
    Ok((name.to_owned(), inputs))
}

fn comparison_status(key: &str, prior: Option<&String>, current: Option<&String>) -> &'static str {
    let known = |value: &str| {
        if value.is_empty() || matches!(value, "?" | "-" | "unknown") { return false; }
        if key.starts_with("X:") { return true; }
        if key.starts_with("T0:") || key.starts_with("T1:") || key.starts_with("W:") {
            return value != "f:?" && !(value.starts_with("l:") && (value.ends_with(":?") || value.ends_with(":-")));
        }
        key.starts_with("A:") || key.starts_with("Q:") || key == "G:rust"
    };
    match (prior, current) {
        (Some(a), Some(b)) if known(a) && known(b) => if a == b { "same" } else { "changed" },
        _ => "unknown",
    }
}

fn compare_lua(argv: &[String]) {
    let [prior, current] = argv else { usage("compare-lua needs prior and current record paths"); };
    let (row, prior) = comparison_record(prior).unwrap_or_else(|e| usage(&format!("prior: {e}")));
    let (current_row, current) = comparison_record(current).unwrap_or_else(|e| usage(&format!("current: {e}")));
    if row != current_row { usage("compare-lua requires two records for the same row"); }
    println!("ledger: input comparison for {row:?} (report only; not a reuse verdict)");
    let keys: BTreeSet<&str> = prior.keys().chain(current.keys()).map(String::as_str)
        .chain(["X:bin", "X:runner", "X:row", "X:env"]).collect();
    for key in keys {
        // Values may contain environment data. Report only the key and classification.
        println!("{}\t{key:?}", comparison_status(key, prior.get(key), current.get(key)));
    }
}

fn digest(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn shadow_key() -> Option<String> {
    let key = std::env::var("WA_LEDGER_SHADOW_KEY").ok()?;
    let (host, environment) = key.split_once(':')?;
    (digest(host) && digest(environment)).then_some(key)
}

// Called separately, AFTER a real miss, never by lookup. Ask only about
// the latest stored green. Don't promote records, replay Git, journal, or
// let the hypothetical answer affect the exit status of `check`.
fn shadow(args: &Args) -> Option<String> {
    let key = shadow_key()?;
    let (host, environment) = key.split_once(':')?;
    let dir = store().join("rows").join(sha_bytes(args.name.as_bytes()));
    let mut newest = None;
    for (i, entry) in fs::read_dir(dir).ok()?.enumerate() {
        if i >= 64 { return None; }
        let file = entry.ok()?.path();
        if file.extension().is_some_and(|e| e == "rec") { newest = newest.max(Some(file)); }
    }
    let file = newest?;
    let meta = fs::symlink_metadata(&file).ok()?;
    if !meta.is_file() || meta.len() > 512 * 1024 { return None; }
    let body = fs::read_to_string(&file).ok()?;
    // In particular, never trust a truncated set of reads.
    if !file.file_stem()?.to_str()?.ends_with(&format!("-{}", &sha_bytes(body.as_bytes())[..16])) { return None; }
    let (row, inputs) = comparison_body(&body).ok()?;
    let mut stamps = body.lines().filter_map(|line| line.strip_prefix("shadow-v2\t"));
    let mut stamp = stamps.next()?.split(':');
    let (prior_host, prior_env, observed) = (stamp.next()?, stamp.next()?, stamp.next()?);
    if stamps.next().is_some() || stamp.next().is_some() || !digest(prior_host) || !digest(prior_env)
        || row != args.name || inputs.len() > 1024 { return None; }
    let script = row.strip_prefix("lua:")?;
    let env = |name| std::env::var(name).ok().filter(|s| digest(s));
    let compiled = env("WA_LEDGER_COMPILED")?;
    let notes = env("WA_LEDGER_NOTES")?;
    let previous = inputs.get("X:artifact-sources")?;
    let bin = |src: &str| sha_bytes(format!("compiled={src}\nnotes={notes}\n").as_bytes());
    if inputs.get("X:artifact-mode")? != "tree" || inputs.get("X:row")? != "none"
        || !digest(previous) || previous == &compiled || inputs.get("X:artifact-non-lua-embeds")? != &notes
        || inputs.get("X:bin")? != &bin(previous) || env("WA_LEDGER_BIN_SHA")? != bin(&compiled)
        || inputs.get("X:runner")? != &env("WA_LEDGER_RUNNER_SHA")? { return None; }

    // Optional complete comparison for Factory, even for inconclusive measurements.
    // Pseudonymize paths and values, retaining categories, equality and unknowns.
    // Unsupported inputs suppress the comparison. Never replay Git questions.
    let export = std::env::var_os("WA_LEDGER_SHADOW_PROOF_ID").is_some();
    let mut evidence = String::new();
    if export {
        evidence = format!("\t{}\nX:env\t{prior_env}\t{environment}", file.file_stem()?.to_str()?);
    }
    let mut unknown = observed != "true" || environment != prior_env
        || !inputs.get(&format!("T0:{script}")).and_then(|s| s.strip_prefix("f:")).is_some_and(digest);
    let mut changed = false;
    for (k, was) in &inputs {
        let (key, now) = match k.as_str() {
            "X:artifact-mode" | "X:row" | "X:artifact-non-lua-embeds" | "X:runner" => (k.clone(), was.clone()),
            "X:artifact-sources" => (k.clone(), compiled.clone()),
            "X:bin" => (k.clone(), bin(&compiled)),
            _ if k.starts_with("T0:") || k.starts_with("T1:") || k.starts_with("A:") => {
                if unknown && !export { return None; }
                let (prefix, path) = k.split_once(':')?;
                let path = Path::new(path);
                if path.is_absolute() != (prefix == "A") || path.components().any(|c| c == std::path::Component::ParentDir) { return None; }
                let now = current(k, &args.tree, &args.extra);
                let supported = |s: &str| s == "D" || s.starts_with("m:") || s.starts_with("f:") || s.starts_with("d:");
                if !supported(was) || !supported(&now) { unknown = true; }
                match comparison_status(k, Some(was), Some(&now)) {
                    "same" => (), "changed" => changed = true, _ => unknown = true,
                }
                (if export { format!("{prefix}:{}", sha_bytes(k.as_bytes())) } else { String::new() }, now)
            }
            _ => return None,
        };
        if export {
            let encode = |s: &String| if comparison_status(k, Some(s), Some(s)) == "same" {
                sha_bytes(s.as_bytes())
            } else { "?".into() };
            evidence.push_str(&format!("\n{key}\t{}\t{}", encode(was), encode(&now)));
        }
    }
    let prediction = if unknown { "unknown" } else if changed { "changed" }
        else if prior_host == host { "reuse" } else { "linked" };
    Some(format!("{prediction}{evidence}"))
}

fn why(args: Args) -> ! {
    match lookup(&args, false, None) {
        Ok(record) => { println!("ledger: {} would be a HIT ({} input(s) unchanged, {:.1} s)", args.name, record.inputs.len(), record.seconds); exit(0) }
        Err(why) => { println!("ledger: {} would RUN - {}", args.name, why); exit(1) }
    }
}

fn stats() -> ! {
    let text = fs::read_to_string(store().join("journal.tsv")).unwrap_or_default();
    let (mut hits, mut misses, mut reds, mut saved, mut spent) = (0u64, 0u64, 0u64, 0f64, 0f64);
    for line in text.lines() {
        let cols: Vec<&str> = line.split('\t').collect();
        if cols.len() < 4 { continue; }
        let seconds: f64 = cols[3].parse().unwrap_or(0.0);
        match cols[1] { "hit" => { hits += 1; saved += seconds; } "miss" => { misses += 1; spent += seconds; } "red" => { reds += 1; spent += seconds; } _ => {} }
    }
    println!("ledger: {} hit(s) saved {:.0} s; {} miss(es) and {} red run(s) spent {:.0} s; store {}", hits, saved, misses, reds, spent, store().display());
    exit(0)
}

fn main() {
    let mut argv: Vec<String> = std::env::args().skip(1).collect();
    if argv.is_empty() { usage("a verb is required"); }
    let verb = argv.remove(0);
    match verb.as_str() {
        "run" => run(parse(argv)),
        "why" => why(parse(argv)),
        "compare-lua" => compare_lua(&argv),
        "shadow" => println!("{}", shadow(&parse(argv)).as_deref().unwrap_or("unknown")),
        "check" => check(parse(argv)),
        "store" => store_verb(parse(argv)),
        "stats" => stats(),
        other => usage(&format!("unknown verb {}", other)),
    }
}
