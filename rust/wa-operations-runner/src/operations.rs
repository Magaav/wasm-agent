//! Lua's policy stays in Lua; process ownership and cancellation stay outside its interpreter.
use serde_json::{json, Value};
use std::{sync::OnceLock, time::Duration};
use wa_operation::{Manager, Spec};

/// The kernel's vault, opened on first use and kept for the life of the process. A FAILED open is not
/// kept: this slot used to be a OnceLock of an Option, so the first None - a keystore created a moment
/// later, a policy file the operator fixed, a keyring that became available - was cached as "no vault
/// here" for the rest of the process, and every connector naming a vault_env entry answered
/// vault_unavailable until the node restarted. The slot now holds a vault only when there is one, so
/// a launch retries an open that failed and a node that recovers needs no restart.
static VAULT: std::sync::Mutex<Option<wa_kernel_runtime::vault_host::VaultService>> = std::sync::Mutex::new(None);

/// Fill the slot with open() if it is empty, and say whether it holds something. The opener is a
/// parameter so the retry rule is testable without a vault: a failure is tried again on the next
/// call, a success is not re-opened.
fn ensure_cached<T>(slot: &std::sync::Mutex<Option<T>>, open: impl FnOnce() -> Option<T>) -> bool {
    let mut guard = match slot.lock() { Ok(guard) => guard, Err(poisoned) => poisoned.into_inner() };
    if guard.is_none() { *guard = open(); }
    guard.is_some()
}

/// One vault entry's value for a child's environment. The entry NAME travels through Lua and the
/// definition; the value is put in the child's environment here and never returned to the
/// interpreter, a request file or a transcript.
///
/// It opens the slot through `ensure_cached`, the one function the retry rule is tested on. This
/// function used to carry its own copy of that rule, so `vault_cache_tests` proved something about a
/// helper the launch path never called (review, 19/11). One rule, one function - and the test that
/// runs the launch path itself is `the_launch_path_opens_the_vault_through_the_one_retry_rule`.
fn vault_value(entry: &str) -> Result<String, String> {
    vault_value_with(&VAULT, || wa_kernel_runtime::vault_host::VaultService::from_env().ok(), |service| {
        service.use_by_ref(entry).map(|value| value.to_string())
            .ok_or_else(|| format!("vault_entry_missing:{entry}: store it with `wa vault set {entry} --stdin`"))
    })
}

/// The launch path's vault read, with its opener and its lookup injected, so the retry rule is tested
/// on the function that injects the value and not on a helper beside it: a failed open is not
/// remembered (the vault may be created a moment later) and an open vault is not reopened.
fn vault_value_with<T>(slot: &std::sync::Mutex<Option<T>>, open: impl FnOnce() -> Option<T>,
                       read: impl FnOnce(&T) -> Result<String, String>) -> Result<String, String> {
    if !ensure_cached(slot, open) {
        return Err("vault_unavailable: this node's vault does not open (wa vault status)".into());
    }
    let guard = match slot.lock() { Ok(guard) => guard, Err(poisoned) => poisoned.into_inner() };
    let service = guard.as_ref()
        .ok_or("vault_unavailable: this node's vault does not open (wa vault status)")?;
    read(service)
}

// ---- the approval a connector that names a vault entry carries -------------------------------
//
// (docs/VAULT.md, 18/11.) A `vault_env` definition is the operator's, and the approval is a digest over
// what the launch IS: the program, the directory it runs in, its arguments, the plain environment it
// asks for, EVERY file it can run or load (v3: the closure of what those files import in turn, the
// interpreter the launch spawns, and every argument resolved from the connector's own directory) and the
// vault names it asks for. Until this existed the approval was one boolean in memory.db while
// the scripts it runs live in a directory the agent can write, so an approved connector's script could
// be replaced afterwards and the value handed to the new code. The digest is recomputed HERE, from the
// bytes on disk, immediately before a value is read; a mismatch refuses the launch.
//
// The canonical text is shared with `lua/core/mcp.lua` (`M.vault_approval_text`): one form, two
// implementations, and each side's tests pin the same digest of the same fixture. Every field is
// percent-escaped (a `%` and two uppercase hex digits for any byte outside [A-Za-z0-9._~/:@+,=-]) so a
// newline, a space or a tab inside an argument cannot forge a line.
fn approval_field(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for byte in text.bytes() {
        let keep = byte.is_ascii_alphanumeric()
            || matches!(byte, b'.' | b'_' | b'~' | b'/' | b':' | b'@' | b'+' | b',' | b'=' | b'-');
        if keep { out.push(byte as char) } else { out.push_str(&format!("%{byte:02X}")) }
    }
    out
}

/// The form of the canonical text. A row approved under an older one is refused rather than compared
/// against a digest it could never match: v2 added the launch's directory and its plain (non-vault)
/// environment, and v3 adds the interpreter the launch spawns and the arguments resolved from its own
/// directory; the file list is the CLOSURE of the code the connector loads.
pub const APPROVAL_FORM: &str = "mcp-vault-approval/v4";

pub fn approval_text(program: &str, cwd: &str, env: &[(String, String)], args: &[String],
                 files: &[(String, String)], vault: &[String], native: Option<(&str, &str)>) -> String {
    let mut text = format!("{APPROVAL_FORM}\n");
    text.push_str(&format!("program {}\n", approval_field(program)));
    text.push_str(&format!("cwd {}\n", approval_field(cwd)));
    // Sorted by name, so the digest says the same thing whatever order a caller built the list in.
    let mut ordered = env.to_vec();
    ordered.sort();
    for (name, reference) in ordered {
        text.push_str(&format!("env {}\n", approval_field(&format!("{name}={reference}"))));
    }
    for arg in args { text.push_str(&format!("arg {}\n", approval_field(arg))); }
    for (path, sha) in files { text.push_str(&format!("file {} {}\n", approval_field(path), sha.to_lowercase())); }
    // The operator's own voucher for a native binary (/mcp <id> on --native): one line, only when one was
    // recorded, so a connector approved without one hashes to the text it always did.
    if let Some((path, sha)) = native {
        text.push_str(&format!("native {} {}\n", approval_field(path), sha.to_lowercase()));
    }
    for name in vault { text.push_str(&format!("vault {}\n", approval_field(name))); }
    text
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    use ring::digest::{digest, SHA256};
    digest(&SHA256, bytes).as_ref().iter().map(|byte| format!("{byte:02x}")).collect()
}

/// An absolute path whose extension says it is a script: the launch's own arguments the approval must
    // `\` and `"` escape to two units, so a quote-heavy command reaches the bound sooner.
pub fn is_script_path(value: &str) -> bool {
    const SCRIPTS: [&str; 11] = ["mjs", "cjs", "js", "lua", "sh", "bash", "py", "rb", "pl", "ps1", "bat"];
    let bytes = value.as_bytes();
    let absolute = value.starts_with('/')
        || (bytes.len() > 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':'
            && (bytes[2] == b'\\' || bytes[2] == b'/'));
    if !absolute { return false; }
    std::path::Path::new(value).extension().and_then(|ext| ext.to_str())
        .is_some_and(|ext| SCRIPTS.iter().any(|known| ext.eq_ignore_ascii_case(known)))
}

// ---- the shapes whose coverage cannot be proven ------------------------------------------------
//
// (This round's second hole.) The digest used to hash "an absolute argument with a script extension" plus
// the runtime, so a relative 'conn.mjs' (which node resolves from the cwd), an extensionless program
// ('~/bin/conn'), a package runner ('npx', 'uvx') and every imported module were code the approval never
// named. The console refuses to APPROVE such a connector (lua/core/mcp.lua, M.vault_manifest's
// 'problems'); the same shapes are refused here, from the bytes on disk, so an approval that predates
// the rule cannot launch either.
pub const PLATFORM_ROOTS: [&str; 15] = ["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/lib/",
    "/usr/lib64/", "/usr/libexec/", "/lib/", "/lib64/", "/usr/local/bin/", "/usr/local/sbin/",
    "/opt/homebrew/", "/nix/store/", "/snap/", "/System/"];
const PACKAGE_RUNNERS: [&str; 8] = ["npx", "uvx", "bunx", "pipx", "npm", "pnpm", "yarn", "corepack"];
const SCRIPT_EXTENSIONS: [&str; 11] = ["mjs", "cjs", "js", "lua", "sh", "bash", "py", "rb", "pl", "ps1", "bat"];

pub fn is_absolute_path(value: &str) -> bool {
    let bytes = value.as_bytes();
    value.starts_with('/')
        || (bytes.len() > 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':'
            && (bytes[2] == b'\\' || bytes[2] == b'/'))
}

fn basename(path: &str) -> String {
    path.rsplit(['/', '\\']).next().unwrap_or(path).to_lowercase()
}

/// A program under one of these is a CANDIDATE for being the platform's (the interpreter the connector
/// runs ON), not the connector's own code: /usr/bin/node is replaced by a package manager, never by the
/// agent. A prefix alone is not the answer - see platform_owned below.
pub fn platform_root(path: &str) -> bool {
    let normalized = path.replace('\\', "/").to_lowercase();
    PLATFORM_ROOTS.iter().any(|root| normalized.starts_with(root))
}

/// The directory above a normalized absolute path.
fn parent_of(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind('/') {
        Some(0) => "/".into(),
        Some(index) => trimmed[..index].to_string(),
        None => String::new(),
    }
}

/// Root-owned and not group/other-writable: what a package manager's upgrade leaves behind. On a host
/// with no uid to read (Windows) the prefix rule is the answer, and docs/VAULT.md says so.
pub fn owned_by_root(path: &str) -> bool {
    let Ok(metadata) = std::fs::metadata(path) else { return false };
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.uid() != 0 { return false; }
        if metadata.mode() & 0o022 != 0 { return false; }
        true
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        true
    }
}

/// The platform's own program: under a platform root, root-owned, not group/other-writable, and every
/// directory above it the same (a writable directory lets anyone replace the file inside it).
///
/// This round's fifth finding: /usr/local/bin and /opt/homebrew belong to the USER on macOS, so a
/// homebrew interpreter was called the platform's and received the vault values unhashed.
pub fn platform_owned(path: &str) -> bool {
    if !platform_root(path) { return false; }
    let real = real_path(path);
    if !owned_by_root(&real) { return false; }
    let mut dir = parent_of(&real);
    let mut guard = 0;
    while !dir.is_empty() && dir != "/" && guard < 64 {
        if !owned_by_root(&dir) { return false; }
        dir = parent_of(&dir);
        guard += 1;
    }
    true
}

/// A path with symlinks resolved and separators normalized: the form two sides of a comparison must
/// agree on, because /tmp is a symlink on some machines and the digest names what is really there.
pub fn real_path(path: &str) -> String {
    std::fs::canonicalize(path)
        .map(|value| value.to_string_lossy().replace('\\', "/"))
        .unwrap_or_else(|_| path.replace('\\', "/"))
}

/// What a name an argument carries resolves to.
///
/// Round 7: the list of implied extensions was .mjs, .js, .cjs, /index.* - not node's own order, and not
/// even the extensions node implies. Measured on node 26: `node ./a` with only a.mjs beside it fails with
/// "Cannot find module", and with a.mjs AND a.js it runs a.js. So the old list could name a file nothing
/// runs, and a file that does run stayed unhashed - the value went to the file the digest never saw.
#[derive(Debug)]
enum Resolved {
    One(String),
    /// More than one file answers to the same name: which one runs is node's priority, not the approval's,
    /// so the launch is refused rather than resolved (approving `server` with only server.js there, and
    /// adding server.mjs afterwards, must not hand the value to the file nobody hashed).
    Ambiguous(Vec<String>),
    /// Nothing is there, or a relative name has no directory to resolve it from (the launch's own cwd is
    /// not the approval's to assume).
    None,
}

/// The extensions node implies for a name with none, in node's own order (lib/internal/modules/cjs/loader:
/// the exact name, then these), and the files a directory it names is read from.
const NODE_FILE_EXT: [&str; 3] = [".js", ".json", ".node"];
const NODE_INDEX_EXT: [&str; 3] = ["/index.js", "/index.json", "/index.node"];

fn push_file(found: &mut Vec<String>, path: &str) {
    if std::path::Path::new(path).is_file() { found.push(path.to_string()); }
}

/// The package.json main of a directory, resolved the way the name that named the directory is resolved.
fn package_main(dir: &str, depth: u32, found: &mut Vec<String>) {
    if depth > 2 { return; }
    let Ok(text) = std::fs::read_to_string(format!("{dir}/package.json")) else { return };
    let Ok(document) = serde_json::from_str::<Value>(&text) else { return };
    let Some(main) = document["main"].as_str().filter(|value| !value.is_empty()) else { return };
    let target = if is_absolute_path(main) {
        main.replace('\\', "/")
    } else {
        format!("{}/{}", dir.trim_end_matches('/'), main)
    };
    push_file(found, &target);
    for extension in NODE_FILE_EXT { push_file(found, &format!("{target}{extension}")); }
    if std::path::Path::new(&target).is_dir() {
        for extension in NODE_INDEX_EXT { push_file(found, &format!("{target}{extension}")); }
        package_main(&target, depth + 1, found);
    }
}

/// Every file node would consider for this name, in node's own order.
fn node_candidates(target: &str) -> Vec<String> {
    let mut found = Vec::new();
    push_file(&mut found, target);
    if std::path::Path::new(target).extension().is_none() {
        for extension in NODE_FILE_EXT { push_file(&mut found, &format!("{target}{extension}")); }
    }
    if std::path::Path::new(target).is_dir() {
        package_main(target, 0, &mut found);
        for extension in NODE_INDEX_EXT { push_file(&mut found, &format!("{target}{extension}")); }
    }
    found
}

fn resolve_argument(cwd: &str, value: &str) -> Resolved {
    let target = if is_absolute_path(value) {
        value.replace('\\', "/")
    } else if cwd.is_empty() {
        return Resolved::None;
    } else {
        format!("{}/{}", cwd.trim_end_matches('/'), value)
    };
    let mut found = node_candidates(&target);
    if found.len() == 1 { return Resolved::One(found.remove(0)); }
    if found.len() > 1 { return Resolved::Ambiguous(found); }
    Resolved::None
}

/// One file answers to the name, or the launch is refused: two files that both answer to it are a launch
/// whose program is chosen by node's priority rather than by the digest the operator gave.
fn ambiguous_refusal(value: &str, found: &[String]) -> String {
    format!("vault_approval_argument_ambiguous:{value}: more than one file answers to this name ({}), so which one this launch runs is node's own choice rather than the approval's, and nothing was launched and no value was read. Name the file it must run by its absolute path: /mcp <id> probe, then /mcp <id> on", found.join(", "))
}

// ---- the allow-list: what a vault connector may RUN, judged by what the file IS (round 8) --------
//
// Rounds 6-7 refused interpreters by NAME and each review found another name, another wrapper or another
// copy under a different name. A name is not a program: python3, python3.11, pypy, a copy of python called
// `py`, `env node conn.mjs` and `timeout 30 node conn.mjs` all run code this digest cannot follow, and none
// of them is refused by a list that names only the first. So the rule is inverted: the program's REALPATH
// (symlinks resolved) must be one of the two families this digest CAN follow, and the file must be a NATIVE
// executable (ELF, Mach-O or PE) rather than a script wearing that name. Everything else is refused.
// The one exception is a native binary the OPERATOR vouched for at approval time (`/mcp <id> on --native`,
// recorded with its sha256 in the approval): the digest cannot see what a native binary loads.

/// The programs a vault connector may run: node, and the POSIX shells the digest follows. Judged by the
/// program's realpath, never by the path the definition happened to spell.
pub const ALLOWED_PROGRAMS: [&str; 5] = ["node", "nodejs", "sh", "bash", "dash"];

/// Interpreters whose module system this digest cannot follow: each loads a module or a package from a
/// search path (a python package, a ruby gem, a perl module, a lua rock) that is not a file an approval
/// names. NOT the rule any more (the allow-list is), but an ARGUMENT that resolves to one of these is
/// refused too: `node ./bin/python3 script.py` runs python from a file the digest would otherwise name.
/// The same list is in lua/core/mcp.lua, compared case-insensitively on both sides and pinned by ONE
/// shared table in scripts/test-mcp-vault-approval.lua.
pub const REFUSED_INTERPRETERS: [&str; 33] = ["python", "python2", "python3", "pypy", "pypy3",
    "perl", "ruby", "php", "lua", "luajit", "tclsh", "expect", "deno", "bun", "qjs", "quickjs",
    "ts-node", "tsx", "java", "jjs", "pwsh", "powershell", "julia", "elixir", "escript", "erl",
    "rscript", "groovy", "scala", "kotlin", "swift", "dotnet", "mono"];

/// Wrappers: each one RUNS the program that follows it, so the file an approval names is not the file that
/// runs. `sh -c 'env ...'` is already refused as inline code; this is `program=/usr/bin/env`, and an
/// argument that resolves to one of them.
pub const REFUSED_WRAPPERS: [&str; 17] = ["env", "nice", "ionice", "timeout", "setsid", "stdbuf",
    "xargs", "sudo", "doas", "nohup", "chrt", "taskset", "unshare", "firejail", "bwrap", "flock", "time"];

/// A versioned name is the same interpreter (python3.11, perl5.36, ruby3.2, php8.2).
fn stem_of(name: &str) -> &str {
    name.trim_end_matches(|character: char| character.is_ascii_digit() || character == '.')
}

/// Interpreter or wrapper, from a name: the kind, and the name that matched. Compared case-insensitively,
/// because a Rust list matched `Rscript` only by accident while the Lua list lowercased (round 8's
/// finding 5: one shared table, one case rule).
pub fn refused_interpreter_or_wrapper(name: &str) -> Option<(&'static str, &'static str)> {
    let clean = name.trim_end_matches(".exe").to_ascii_lowercase();
    let stem = stem_of(&clean).to_string();
    if let Some(known) = REFUSED_WRAPPERS.iter().find(|known| **known == clean || **known == stem) {
        return Some(("wrapper", known));
    }
    if let Some(known) = REFUSED_INTERPRETERS.iter().find(|known| **known == clean || **known == stem) {
        return Some(("interpreter", known));
    }
    None
}

/// A file's kind from its leading bytes, or None when the host cannot say. A name is never the answer: a
/// copy of python called `node`, or a `#!/bin/sh` wrapper called `bash`, is exactly what a list of names
/// cannot refuse.
pub fn file_magic(path: &str) -> Option<String> {
    let value = crate::node::file_magic_value(path);
    value["magic"].as_str().map(str::to_string)
}

fn native_executable(path: &str) -> bool {
    matches!(file_magic(path).as_deref(), Some("elf") | Some("macho") | Some("pe"))
}

/// The operator's own voucher for a native binary (`/mcp <id> on --native`): {path, sha256}, recorded in
/// the approval. Its bytes are in the digest like any other approved file, so replacing the binary voids
/// the approval.
fn native_voucher(approval: &Value) -> Option<(String, String)> {
    let native = approval.get("native")?;
    let path = native["path"].as_str().unwrap_or_default();
    if path.is_empty() { return None; }
    Some((real_path(path), native["sha256"].as_str().unwrap_or_default().to_lowercase()))
}

/// The one judgement about a PROGRAM, made in the console and again here from the bytes on disk.
/// `vouched` is the realpath the approval's `--native` record names, or None.
pub fn program_refusal(program: &str, vouched: Option<&str>) -> Option<String> {
    let name = basename(program).trim_end_matches(".exe").to_string();
    if PACKAGE_RUNNERS.contains(&name.as_str()) {
        return Some(format!("vault_approval_package_runner:{program}: this connector's program is a package runner ({name}), whose code comes from a cache or a registry rather than from files an approval can name, so nothing was launched and no value was read. Give it its own absolute program at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
    }
    if !is_absolute_path(program) {
        return Some(format!("vault_approval_program_not_absolute:{program}: this connector's program is a bare name, which is resolved through PATH rather than named by the digest, so nothing was launched and no value was read. Name the absolute path of its interpreter or binary: /mcp <id> probe, then /mcp <id> on"));
    }
    // The name of what the path RESOLVES to, so a symlink or another name cannot choose another answer.
    // real_path falls back to the path itself when the file is not there, which is why an interpreter is
    // named as one before existence is asked: `/usr/bin/python3` is an interpreter whether or not this
    // host installed it at that path, and that is the sentence the operator has to act on.
    let real = real_path(program);
    let real_name = basename(&real).trim_end_matches(".exe").to_string();
    // The two families are refused BEFORE the voucher is looked at: --native vouches for a NATIVE BINARY
    // the allow-list has no opinion about, not for python3 or env. A wrapper is refused even when vouched
    // for (a voucher checked first turned /usr/bin/env into an approved program).
    if let Some((kind, matched)) = refused_interpreter_or_wrapper(&real_name) {
        if kind == "wrapper" {
            return Some(format!("vault_approval_program_wrapper:{program}: this connector's program resolves to {real}, which is a wrapper ({matched}) that runs another program, so the file the approval names is not the file that runs, and nothing was launched and no value was read. Run the connector under node or a POSIX shell: /mcp <id> probe, then /mcp <id> on"));
        }
        if kind == "interpreter" {
            return Some(format!("vault_approval_program_not_allowed:{program}: this connector's program resolves to {real}, which is an interpreter ({matched}) whose modules and packages this digest cannot follow, so nothing was launched and no value was read. A vault connector runs node or a POSIX shell, judged by the program's realpath, or a native binary the operator vouches for with /mcp <id> on --native: /mcp <id> probe, then /mcp <id> on"));
        }
    }
    if vouched == Some(real.as_str()) {
        // The voucher is about a FILE, and about a NATIVE EXECUTABLE: a script under the voucher is the
        // same interpreter in disguise the allow-list exists to refuse.
        if native_executable(&real) { return None; }
        return Some(format!("vault_approval_program_native_not_executable:{program}: this connector's program resolves to {real}, which the operator vouched for with --native but which is not a native executable: --native approves a native binary, never a script, so nothing was launched and no value was read. Name the real interpreter: /mcp <id> probe, then /mcp <id> on"));
    }
    // A path that is not a file is not a coverage problem: saying `not_covered` for a program that is
    // simply absent sent the operator to approve a file that does not exist (the Lua side says "cannot
    // be read" for the same fact).
    if !std::path::Path::new(program).exists() {
        return Some(format!("vault_approval_program_missing:{program}: this connector's program is not a file on this node, so nothing was launched and no value was read. Name the absolute path of its interpreter or binary: /mcp <id> probe, then /mcp <id> on"));
    }
    if ALLOWED_PROGRAMS.contains(&real_name.as_str()) {
        if native_executable(&real) { return None; }
        return Some(format!("vault_approval_program_not_native:{program}: this connector's program resolves to {real}, which is named {real_name} but is not a native executable: a script or a plain file under an allowed name is an interpreter in disguise, so nothing was launched and no value was read. Name the real interpreter, or record a native binary at the operator's terminal with /mcp <id> on --native: /mcp <id> probe, then /mcp <id> on"));
    }
    Some(format!("vault_approval_program_not_allowed:{program}: this connector's program resolves to {real}, which is not node or a POSIX shell (sh, bash, dash), so nothing was launched and no value was read. A vault connector runs node or a POSIX shell, judged by the program's realpath, or a native binary the operator vouches for with /mcp <id> on --native: /mcp <id> probe, then /mcp <id> on"))
}

/// An ARGUMENT that resolves to an interpreter or a wrapper is refused the same way: the digest can name
/// the file, but not what running it runs.
fn argument_refusal(value: &str, target: &str) -> Option<String> {
    let real = real_path(target);
    let name = basename(&real).trim_end_matches(".exe").to_string();
    let (kind, _) = refused_interpreter_or_wrapper(&name)?;
    Some(format!("vault_approval_argument_not_allowed:{value}: this connector's argument resolves to {real}, which is a {kind} whose code this digest cannot name, so nothing was launched and no value was read. Name a script file instead: /mcp <id> probe, then /mcp <id> on"))
}

/// An option that names a FILE rather than a value.
fn path_option(name: &str) -> bool {
    matches!(name, "--require" | "-r" | "--import" | "--loader" | "--experimental-loader"
        | "--env-file" | "--config")
}

/// A flag that makes an interpreter run a STRING, matched before an '=' and through a short cluster.
fn code_flag(flags: &[&str], value: &str) -> Option<String> {
    // Round 8: the flag is compared BEFORE an '=', and a short cluster is split (-pe is -p and -e), so
    // one argument cannot smuggle two flags past a list that compares whole strings. A long option is
    // never split: --print is one flag, not --p, --r, --i, --n, --t.
    let head = value.split('=').next().unwrap_or(value);
    if flags.contains(&head) { return Some(head.to_string()); }
    let bytes = head.as_bytes();
    if bytes.len() > 2 && bytes[0] == b'-' && bytes[1] != b'-' {
        for index in 1..bytes.len() {
            let short = format!("-{}", bytes[index] as char);
            if flags.contains(&short.as_str()) { return Some(format!("{short} (in {head})")); }
        }
    }
    None
}

const JS_INLINE_FLAGS: [&str; 4] = ["-e", "--eval", "-p", "--print"];
const SH_INLINE_FLAGS: [&str; 2] = ["-c", "--command"];
const CODE_FLAGS: [&str; 13] = ["-c", "-e", "-E", "-m", "-p", "-r", "--eval", "--print", "--command",
    "-command", "-encodedcommand", "--module", "--require"];

/// The family a program belongs to, for the flags that mean \"run this string\": decided from the REALPATH,
/// so a symlink or another name cannot choose another family's rules.
pub fn interpreter_family(program: &str) -> &'static str {
    let name = basename(&real_path(program)).trim_end_matches(".exe").to_string();
    match name.as_str() {
        "node" | "nodejs" => "js",
        "sh" | "bash" | "dash" | "zsh" | "ksh" => "sh",
        other if refused_interpreter_or_wrapper(other).is_some() => "other",
        _ => "unknown",
    }
}

/// A flag that makes the interpreter run a STRING: the one shape no digest of files can name.
pub fn inline_flag(program: &str, value: &str) -> Option<String> {
    match interpreter_family(program) {
        "js" => code_flag(&JS_INLINE_FLAGS, value),
        "sh" => code_flag(&SH_INLINE_FLAGS, value),
        _ => code_flag(&CODE_FLAGS, value),
    }
}

/// This round's second and third findings, from the approval's own data: every argument is resolved the
/// way node resolves it, and each one that names a file must be a file the approval covers. An argument
/// that may name a file and cannot be resolved is refused, because a file that is not there when the
/// operator approved the connector can be there when it launches. An inline string is refused outright.
fn argument_problem(cwd: &str, program: &str, args: &[String], covered: &[String]) -> Result<(), String> {
    let mut pending = String::new();
    for value in args {
        let option = value.starts_with('-') && value.len() > 1;
        if option {
            if let Some(flag) = inline_flag(program, value) {
                return Err(format!("vault_approval_inline_code:{flag}: this connector runs inline code ({value}), which no digest of files can name, so nothing was launched and no value was read. Give it a script file: /mcp <id> probe, then /mcp <id> on"));
            }
        }
        if option {
            let (name, inline) = match value.split_once('=') {
                Some((name, inline)) if name.starts_with("--") => (name.to_string(), Some(inline.to_string())),
                _ => (value.clone(), None),
            };
            if let Some(inline) = inline {
                if path_option(&name) {
                    let target = match resolve_argument(cwd, &inline) {
                        Resolved::One(target) => target,
                        Resolved::Ambiguous(found) => return Err(ambiguous_refusal(&inline, &found)),
                        Resolved::None => return Err(format!("vault_approval_file_not_found:{inline}: this connector names a file ({inline}, after {name}) that is not there, so nothing was launched and no value was read. Give its absolute path: /mcp <id> probe, then /mcp <id> on")),
                    };
                    if !covered.iter().any(|path| real_path(path) == real_path(&target)) {
                        return Err(format!("vault_approval_argument_not_covered:{target}: this connector runs a file the approval does not name, so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
                    }
                }
            }
            pending = name;
            continue;
        }
        match resolve_argument(cwd, value) {
            Resolved::One(target) => {
                if let Some(problem) = argument_refusal(value, &target) { return Err(problem); }
                if !covered.iter().any(|path| real_path(path) == real_path(&target)) {
                    return Err(format!("vault_approval_argument_not_covered:{target}: this connector runs a file the approval does not name, so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
                }
            }
            Resolved::Ambiguous(found) => return Err(ambiguous_refusal(value, &found)),
            Resolved::None if !pending.is_empty() && !path_option(&pending) => {}
            Resolved::None if !pending.is_empty() => {
                return Err(format!("vault_approval_file_not_found:{value}: this connector names a file ({value}, after {pending}) that is not there, so nothing was launched and no value was read. Give its absolute path: /mcp <id> probe, then /mcp <id> on"));
            }
            Resolved::None if looks_like_path(value) => {
                return Err(format!("vault_approval_path_not_absolute:{value}: this connector runs a path relative to its own directory, which the digest cannot name, so nothing was launched and no value was read. Name its absolute path: /mcp <id> probe, then /mcp <id> on"));
            }
            Resolved::None => {
                return Err(format!("vault_approval_argument_unresolved:{value}: this connector's argument may name a file this digest cannot resolve from its own directory, so nothing was launched and no value was read. Give its absolute path: /mcp <id> probe, then /mcp <id> on"));
            }
        }
        pending.clear();
    }
    Ok(())
}

/// A path-shaped argument is one the launch could read: it has a separator, or it carries a script
/// extension. A URL is data, never a local path.
pub fn looks_like_path(value: &str) -> bool {
    if value.is_empty() || value.contains("://") { return false; }
    if value.contains('/') || value.contains('\\') { return true; }
    std::path::Path::new(value).extension().and_then(|ext| ext.to_str())
        .is_some_and(|ext| SCRIPT_EXTENSIONS.iter().any(|known| ext.eq_ignore_ascii_case(known)))
}

/// Why a program cannot be covered, or None when it can: the ALLOW-LIST of round 8, judged by the
/// program's realpath and by what the file IS, with no voucher (the console's own question, before an
/// operator has recorded one).
pub fn program_shape_problem(program: &str) -> Option<String> {
    program_refusal(program, None)
}

/// Nothing is launched and no value is read unless the launch matches the approval the operator gave.
/// Each refusal names what is wrong and what to do, because the reader of a refusal is the one who can
/// approve the connector again.
/// The bytes the approval was checked against, path and sha256, so the same bytes can be checked AGAIN
/// after the spawn (recheck_after_spawn): the window between this hash and the child's open is the one
/// this round's fourth finding names.
type VerifiedFiles = Vec<(String, String)>;

pub fn approval_problem(approval: &Value, launch: &Spec) -> Result<VerifiedFiles, String> {
    let expected = approval["sha256"].as_str().unwrap_or_default().trim().to_string();
    if expected.is_empty() {
        return Err("vault_approval_required: this connector names a vault entry but carries no approval digest, so no value was read and nothing was launched. A vault connector is approved at the operator's own terminal: /mcp <id> probe, then /mcp <id> on".into());
    }
    if approval["form"].as_str().unwrap_or_default() != APPROVAL_FORM {
        return Err("vault_approval_digest_form: this connector's approval predates the fields that say what it covers (its directory, its plain environment and every file it can load), so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".into());
    }
    let program = approval["program"].as_str().unwrap_or_default().to_string();
    let cwd = approval["cwd"].as_str().unwrap_or_default().to_string();
    let args: Vec<String> = approval["args"].as_array()
        .map(|list| list.iter().filter_map(|value| value.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    let mut env: Vec<(String, String)> = approval["env"].as_array()
        .map(|list| list.iter().map(|entry| (
            entry["name"].as_str().unwrap_or_default().to_string(),
            entry["ref"].as_str().unwrap_or_default().to_string())).collect())
        .unwrap_or_default();
    env.sort();
    let mut vault: Vec<String> = approval["vault"].as_array()
        .map(|list| list.iter().filter_map(|value| value.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    vault.sort();
    // Round 9: the voucher is read BEFORE the files, because the console puts the vouched binary in that
    // list (lua/core/mcp.lua, M.vault_manifest). Reading it after the loop answered `vault_approval_
    // unreadable` - "a script this connector was approved with" - for a native binary that is gone, and
    // left `vault_approval_native_unreadable` reachable only by an approval the console never writes.
    let voucher = native_voucher(approval);
    let vouched_path = voucher.as_ref().map(|(path, _)| real_path(path));
    let mut files: Vec<(String, String)> = Vec::new();
    for entry in approval["files"].as_array().map(Vec::as_slice).unwrap_or_default() {
        let path = entry.as_str().unwrap_or_default();
        if path.is_empty() {
            return Err("vault_approval_required: this connector carries an approval with no script list, so no value was read. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".into());
        }
        // Round 9: the vouched BINARY is hashed by STREAM (crate::node::file_digest), never read whole.
        // A native interpreter is up to half a gigabyte, and reading it into memory to hash it is an
        // allocation an approval check must not make; the scripts are small and stay as they were.
        let vouched_here = vouched_path.as_deref() == Some(real_path(path).as_str());
        let digest = if vouched_here {
            match crate::node::file_digest(path) {
                Ok(digest) => Some(digest),
                Err(reason) => {
                    return Err(format!("vault_approval_native_unreadable:{path}: the native binary this connector was approved on cannot be read now ({reason}), so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> on --native"));
                }
            }
        } else {
            std::fs::read(path).ok().map(|bytes| sha256_hex(&bytes))
        };
        let Some(digest) = digest else {
            return Err(format!("vault_approval_unreadable:{path}: a script this connector was approved with cannot be read now, so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
        };
        files.push((path.to_string(), digest));
    }
    files.sort_by(|left, right| left.0.cmp(&right.0));
    // The digest is only worth something if it covers what is being STARTED: every script on this
    // launch's own command line must be one of the files it names.
    for arg in launch.args.iter() {
        if !is_script_path(arg) { continue; }
        if !files.iter().any(|(path, _)| path == arg) {
            return Err(format!("vault_approval_script_not_covered:{arg}: this launch runs a script the approval does not cover, so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
        }
    }
    // ... and the same for the connector's own command: a relative path is resolved from its cwd, and a
    // program outside the platform's roots is its own code. Round 8: the operator's own voucher for a
    // native binary is read here, and it has to name the bytes that are there NOW - replacing the binary
    // is a `vault_approval_mismatch`, not a launch.
    if let Some((path, sha)) = voucher.as_ref() {
        // Streaming, for the same reason as the file list: this is a native binary, not a script.
        let Ok(digest) = crate::node::file_digest(path) else {
            return Err(format!("vault_approval_native_unreadable:{path}: the native binary this connector was approved on cannot be read now, so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> on --native"));
        };
        if !digest.eq_ignore_ascii_case(sha) {
            return Err(format!("vault_approval_native_changed:{path}: the native binary this connector was approved on is not the bytes the operator vouched for, so nothing was launched and no value was read. A native binary's own loads are outside this digest; approve it again with /mcp <id> on --native"));
        }
        if !files.iter().any(|(known, _)| real_path(known) == real_path(path)) {
            return Err(format!("vault_approval_native_not_covered:{path}: the native binary this connector was approved on is not in the files the approval names, so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> on --native"));
        }
    }
    let vouched = voucher.as_ref().map(|(path, _)| path.as_str());
    if let Some(problem) = program_refusal(&program, vouched) { return Err(problem); }
    // Every argument, resolved the way node resolves it: the file a bare word names is a file this
    // launch runs, and an inline string is a file no digest can name (argument_problem).
    let covered: Vec<String> = files.iter().map(|(path, _)| path.clone()).collect();
    argument_problem(&cwd, &program, &args, &covered)?;
    let program_vouched = vouched == Some(real_path(&program).as_str());
    if !platform_owned(&program) && !program_vouched && !files.iter().any(|(path, _)| path == &program) {
        return Err(format!("vault_approval_program_not_covered:{program}: this connector's own program is not a file the approval names, so nothing was launched and no value was read. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
    }
    // The interpreter the launch SPAWNS is the process the values are put in, and it is not always the
    // definition's program (node_program in lua/core/mcp.lua): it must be the platform's own or a file
    // this approval names. WA_NODE may name anything, and <data>/node belongs to the agent's user.
    let spawned = real_path(&launch.program);
    // The spawned interpreter is subject to the same allow-list as the connector's own program: WA_NODE
    // may name a python, a wrapper, or a copy of node that is only a shell script.
    if let Some(problem) = program_refusal(&spawned, None) { return Err(problem); }
    if !platform_owned(&spawned) && !files.iter().any(|(path, _)| real_path(path) == spawned) {
        return Err(format!("vault_approval_interpreter_not_covered:{spawned}: the interpreter this launch puts the value in is neither the platform's own nor a file the approval names, so nothing was launched and no value was read. Name it at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
    }
    let native_line = voucher.as_ref().map(|(path, sha)| (real_path(path), sha.clone()));
    let digest = sha256_hex(approval_text(&program, &cwd, &env, &args, &files, &vault,
        native_line.as_ref().map(|(path, sha)| (path.as_str(), sha.as_str()))).as_bytes());
    if !digest.eq_ignore_ascii_case(&expected) {
        return Err(format!("vault_approval_mismatch: this connector's program, arguments or scripts changed after the operator approved it, so nothing was launched and no value was read (approved {expected}, now {digest}). Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
    }
    Ok(files)
}

/// The same files, hashed AGAIN after the spawn: a rewrite in the window between the check and the
/// child's first open is not caught by either hash alone, so the operation is killed and its result is
/// never read. It does not make the window zero (the child may already have run); docs/VAULT.md says
/// exactly that, and what remains is a rewrite that must land inside a few milliseconds.
pub fn recheck_after_spawn(files: &VerifiedFiles) -> Option<String> {
    for (path, expected) in files.iter() {
        match crate::node::file_digest(path) {
            Ok(now) if now.eq_ignore_ascii_case(expected) => {}
            _ => return Some(format!("vault_approval_changed_since_check:{path}: a file this connector runs changed between the check and the launch, so the operation was killed - the value had already been put in its environment at launch, so treat it as exposed and rotate it if this change was not yours. Approve it again at the operator's terminal: /mcp <id> probe, then /mcp <id> on")),
        }
    }
    None
}

// ---- the request file the child reads, and why the kernel has to seal it ------------------------
//
// (This round's first hole.) lua/core/mcp.lua writes the whole launch to <data>/mcp/requests/<uuid>.json
// and the client spawns server.program / args / cwd FROM THAT FILE, with the vault values in its
// environment - but the approval above describes the connector's command, and nothing compared the two.
// The file is also writable by the agent (until this round it was not even in secret_guard), so a
// background loop could rewrite server.program between the console's write and the child's read and
// choose the program that got the value.
//
// Two halves close it:
//   * the kernel reads the file, checks its server against the approval the operator gave, and hands the
//     child the sha256 of the EXACT bytes it checked (WA_MCP_REQUEST_FILE / WA_MCP_REQUEST_SHA256);
//   * the child (scripts/mcp-client.mjs, scripts/mcp-session.mjs) hashes the bytes it read, once, and
//     refuses mcp_request_changed_since_approval unless they are those bytes - so a rewrite after this
//     check cannot reach a spawn.
const REQUEST_FLAGS: [&str; 2] = ["--request-file", "--seed-file"];
const REQUEST_MAX_BYTES: usize = 2 * 1024 * 1024;

fn request_flag(args: &[String]) -> Option<String> {
    for (index, arg) in args.iter().enumerate() {
        if REQUEST_FLAGS.contains(&arg.as_str()) {
            if let Some(path) = args.get(index + 1) { if !path.is_empty() { return Some(path.clone()); } }
        }
    }
    None
}

fn string_list(value: Option<&Value>) -> Vec<String> {
    value.and_then(|list| list.as_array())
        .map(|list| list.iter().filter_map(|item| item.as_str().map(str::to_string)).collect())
        .unwrap_or_default()
}

/// The server a request names must be the command the operator approved, and every path in it must be
/// one the approval covers. This is the check the approval was missing: it describes the connector's
/// command, and the child spawns whatever the file says.
pub fn request_server_problem(bytes: &[u8], approval: &Value) -> Result<(), String> {
    let unreadable = || "vault_request_unreadable: the request this launch reads is not a JSON object a launch can be checked against, so nothing was launched and no value was read. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".to_string();
    let text = std::str::from_utf8(bytes).map_err(|_| unreadable())?;
    let request: Value = serde_json::from_str(text).map_err(|_| unreadable())?;
    let server = request.get("server").filter(|value| value.is_object()).ok_or_else(unreadable)?;
    if server["transport"].as_str() != Some("stdio") {
        return Err("vault_request_transport_not_checked: this request does not name a stdio connector, whose command the approval covers, so nothing was launched and no value was read. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".into());
    }
    let program = server["program"].as_str().unwrap_or_default();
    let approved_program = approval["program"].as_str().unwrap_or_default();
    if program != approved_program {
        return Err(format!("vault_request_program_mismatch: the request this launch reads names a program ({program}) the operator did not approve ({approved_program}), so nothing was launched and no value was read. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
    }
    let args = string_list(server.get("args"));
    if args != string_list(approval.get("args")) {
        return Err("vault_request_arguments_mismatch: the request this launch reads runs a command line the operator did not approve, so nothing was launched and no value was read. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".into());
    }
    let cwd = server.get("cwd").and_then(|value| value.as_str()).unwrap_or_default();
    if cwd != approval["cwd"].as_str().unwrap_or_default() {
        return Err("vault_request_cwd_mismatch: the request this launch reads runs in a directory the operator did not approve, so nothing was launched and no value was read. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".into());
    }
    // The environment the child hands the server is the operator's too: the definition's own references
    // plus one self-reference per vault entry the kernel injects. Another name here is another variable
    // the connector reads - or one it drops.
    let mut expected: Vec<(String, String)> = approval["env"].as_array()
        .map(|list| list.iter().map(|entry| (
            entry["name"].as_str().unwrap_or_default().to_string(),
            entry["ref"].as_str().unwrap_or_default().to_string())).collect())
        .unwrap_or_default();
    for name in string_list(approval.get("vault")) { expected.push((name.clone(), name)); }
    expected.sort();
    let mut observed: Vec<(String, String)> = server.get("env").and_then(|value| value.as_object())
        .map(|map| map.iter().map(|(name, reference)| (
            name.clone(), reference.as_str().unwrap_or_default().to_string())).collect())
        .unwrap_or_default();
    observed.sort();
    if observed != expected {
        return Err("vault_request_environment_mismatch: the request this launch reads hands the connector an environment the operator did not approve, so nothing was launched and no value was read. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".into());
    }
    // Round 9: the operator's voucher is part of the SAME judgement here as in approval_problem. Without
    // it a vouched native binary passed the approval and was refused by this check, so `/mcp <id> on
    // --native` could not work end to end (the review's first item).
    let voucher = native_voucher(approval);
    let vouched = voucher.as_ref().map(|(path, _)| path.as_str());
    if let Some(problem) = program_refusal(program, vouched) { return Err(problem); }
    let files = string_list(approval.get("files"));
    // The same resolution the console applies when it records the approval, in this request's own words:
    // the file a bare argument names is a file this request runs (a bare word is a file beside the
    // connector when one is there), and an inline string is refused.
    if let Err(problem) = argument_problem(cwd, program, &args, &files) {
        return Err(problem.replacen("vault_approval_", "vault_request_", 1)
            .replace("this connector", "this request"));
    }
    let program_vouched = vouched == Some(real_path(program).as_str());
    if !platform_owned(program) && !program_vouched && !files.iter().any(|path| path == program) {
        return Err(format!("vault_request_program_not_covered:{program}: this request's program is not a file the approval names, so nothing was launched and no value was read. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on"));
    }
    Ok(())
}

/// Seal the request file a launch reads: check its server against the approval (a vault launch only) and
/// hand the child the sha256 of these exact bytes. A vault launch that names no request file is refused -
/// the approval covers a command, and there is nothing to compare that command against.
pub fn seal_request(launch: &mut Spec, approval: &Value, vault_launch: bool) -> Result<(), String> {
    let Some(path) = request_flag(&launch.args) else {
        return if vault_launch {
            Err("vault_request_unnamed: this vault connector's launch names no request file, so there is nothing to check the approved command against and nothing was launched. Approve the connector again at the operator's terminal: /mcp <id> probe, then /mcp <id> on".into())
        } else { Ok(()) };
    };
    let bytes = std::fs::read(&path)
        .map_err(|_| format!("mcp_request_unreadable:{path}: the request this launch reads is gone, so nothing was launched"))?;
    if bytes.len() > REQUEST_MAX_BYTES {
        return Err(format!("mcp_request_too_large:{path}: the request is larger than a launch reads ({} bytes), so nothing was launched", bytes.len()));
    }
    if vault_launch { request_server_problem(&bytes, approval)?; }
    // The same value twice is one variable: a request that names one of these itself cannot override it.
    launch.env.retain(|(name, _)| name != "WA_MCP_REQUEST_FILE" && name != "WA_MCP_REQUEST_SHA256");
    launch.env.push(("WA_MCP_REQUEST_FILE".into(), path));
    launch.env.push(("WA_MCP_REQUEST_SHA256".into(), sha256_hex(&bytes)));
    Ok(())
}


fn command_result(manager: &Manager, id: &str, mut state: Value) -> Value {
    let code = state["process_exit_code"].as_i64().unwrap_or(-1);
    if let Ok(page) = manager.read(id, "stdout", 0, 24 * 1024) {
        state["stdout"] = page["content"].clone();
        state["stdout_truncated"] =
            json!(page["available_bytes"].as_u64().unwrap_or(0) > 24 * 1024);
    }
    if let Ok(page) = manager.read(id, "stderr", 0, 8 * 1024) {
        state["stderr"] = page["content"].clone();
        let available = page["available_bytes"].as_u64().unwrap_or(0);
        state["stderr_bytes"] = json!(available);
        state["stderr_truncated"] = json!(available > 8 * 1024);
    }
    state["command_completed"] = json!(true);
    state["command_code"] = json!(code);
    state["command_ok"] = json!(code == 0);
    state["completion_scope"] = json!("command");
    state["operation_settled"] = state["settled"].clone();
    state["ok"] = json!(code == 0);
    state["code"] = json!(code);
    state["output_complete"] = json!(state["output_streams_closed"] == true);
    state["note"] = json!(format!(
        "the shell command completed with exit code {code}; descendants remain supervised as operation {id} under the original command timeout. Their work is not complete, and they may produce more output. Observe or await full settlement only if the task depends on them."
    ));
    // IT SAYS SO IN THE SAME RESULT (item 4, 23/11). A foreground shell whose descendants were ADOPTED used
    // to answer a state that carried `promoted: true` deep in it and a note about "descendants", so a reader
    // that looked for the ordinary command answer saw a result that had quietly turned into a background
    // operation (ledger notes 106, 148, 151, 170). The sentence names the fact, the SECOND it happened at,
    // the operation to await and the output so far, which is everything a caller needs to continue.
    if state["promoted"] == true {
        let milliseconds = state["foreground_return_elapsed_ms"]
            .as_u64()
            .or_else(|| state["elapsed_ms"].as_u64())
            .unwrap_or(0);
        state["moved_to_background"] = json!(true);
        state["moved_to_background_after_ms"] = json!(milliseconds);
        state["moved_to_background_note"] = json!(promoted_note(id, milliseconds, code));
    }
    state
}

/// The one sentence a promotion answers, so `bash`, `operation await` and the code-mode handle all say the
/// same thing about the same event (item 4, 23/11).
fn promoted_note(id: &str, milliseconds: u64, code: i64) -> String {
    let seconds = milliseconds as f64 / 1000.0;
    // SPELLED (Fable, 23/11): the sentence names the call a reader copies, `wait("op-...")`, not the prose
    // "await it".
    format!(
        "moved to the background after {seconds:.1}s: operation {id}, wait(\"{id}\"). The shell itself exited with code {code} and its descendants are still supervised under the original timeout; stdout/stderr below are what they had written when this answer was taken, and more may follow."
    )
}
/// The names this node's policy re-grants to tool children: "tool_env_allow": ["GH_TOKEN", ...] in the
/// grant policy file (wa_features::policy_path). Read here, once, because this is where the one manager
/// every tool child crosses is built; the deny list itself lives in wa-operation.
fn tool_env_allow() -> Vec<String> {
    let path = wa_features::policy_path();
    let Ok(raw) = std::fs::read_to_string(&path) else { return Vec::new() };
    let Ok(value) = serde_json::from_str::<serde_json::Value>(&raw) else { return Vec::new() };
    value["tool_env_allow"].as_array().map(|items| items.iter()
        .filter_map(|item| item.as_str().map(str::to_string)).collect()).unwrap_or_default()
}

pub fn manager() -> &'static Manager {
    static MANAGER: OnceLock<Manager> = OnceLock::new();
    MANAGER.get_or_init(|| {
        // A name the operator lists is handed to tool children again; every other name the deny rule
        // matches stays withheld (session isolation, finding 5 round 2).
        wa_operation::set_env_allow(tool_env_allow());
        let home = std::path::PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into()));
        Manager::new(home.join(".wasm-agent/operations"))
            // A shell whose recorded directory is gone starts in the agent home, and says so in
            // its result, instead of inheriting a directory that no longer exists (a released
            // worktree is the ordinary way this happens). See `Manager::with_fallback_cwd`.
            .with_fallback_cwd(home)
        // A command the agent runs can print the node's own key; the operation's stdout is
        // written as it arrives, so redact before the write, not only in the transcript.
        .with_env_secrets()
    })
}
// The preserved draft used script files. A named refusal is the narrower safe route:
// no script with changed $0 semantics or credential-bearing command artifact is executed.
//
// The inline bound is not a style rule. Git-Bash on Windows silently CUTS a `-c` string at
// 8192 bytes: a 9000-byte command ran, did nothing and exited 0, so the refusal has to stay
// below that. What changes here is that an over-long command is no longer refused - it is
// staged to a private file and executed as `bash <file>`, the exact route the refusal used
// to tell the caller to take by hand. Bytes are preserved verbatim, and the result says
// `staged_script` so the one semantic difference ($0 is the script path, not "bash") is
// visible rather than implied.
const WINDOWS_INLINE_COMMAND_BUDGET: usize = 8192;
// Still bounded: a staged script is a real file, not an unbounded dump.
const STAGED_COMMAND_LIMIT: usize = 1 << 20;

pub(crate) struct Launch {
    pub program: String,
    pub args: Vec<String>,
    pub staged: Option<std::path::PathBuf>,
}

fn command_line_overflow(program: &str, flag: &str, command: &str) -> bool {
    let escaped = |s: &str| s.encode_utf16().map(|c| if c == 34 || c == 92 { 2 } else { 1 }).sum::<usize>();
    cfg!(windows) && escaped(program) + escaped(flag) + escaped(command) + 520 > WINDOWS_INLINE_COMMAND_BUDGET
}

fn commands_dir() -> std::path::PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    std::path::PathBuf::from(home).join(".wasm-agent/commands")
}

fn stage_command(command: &str) -> Result<std::path::PathBuf, String> {
    stage_command_in(&commands_dir(), command)
}

fn stage_command_in(dir: &std::path::Path, command: &str) -> Result<std::path::PathBuf, String> {
    use std::io::Write;
    std::fs::create_dir_all(dir).map_err(|e| format!("shell_command_stage_failed: {e}"))?;
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let path = dir.join(format!("command-{}-{stamp}.sh", std::process::id()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&path).map_err(|e| format!("shell_command_stage_failed: {e}"))?;
    file.write_all(command.as_bytes())
        .map_err(|e| format!("shell_command_stage_failed: {e}"))?;
    Ok(path)
}

// Inline when it fits; otherwise the same bytes run from a staged script file.
fn command_launch(program: &str, flag: &str, command: &str) -> Result<Launch, String> {
    if command.len() > STAGED_COMMAND_LIMIT {
        return Err(format!(
            "shell_command_too_long: {} bytes; a staged script is capped at {STAGED_COMMAND_LIMIT} bytes - write the script yourself and run it by path",
            command.len()
        ));
    }
    if !command_line_overflow(program, flag, command) {
        return Ok(Launch { program: program.into(), args: vec![flag.into(), command.into()], staged: None });
    }
    let path = stage_command(command)?;
    Ok(Launch { program: program.into(), args: vec![path.to_string_lossy().into_owned()], staged: Some(path) })
}
fn spec(launch: &Launch, cwd: &str, seconds: u64, owner: String, promote: bool, background: bool) -> Spec {
    configure_spec(
        Spec::command(launch.program.clone(), launch.args.clone()),
        cwd,
        seconds,
        owner,
        promote,
        background,
    )
}
/// The kinds an operation can be, and what each one's default deadline is when the caller gives none.
///
/// Measured on wasm_the_first (2026-11-10): a supervised build was killed at the 300 s default because the
/// caller passed no `timeout_seconds` at all - the deadline existed, was applied, and was never said. `bash`
/// documents its own 300 s in the tool description, but `operation start` promised a supervised long command
/// and silently gave it the short one. The default now follows what the command IS, and every start that used
/// a default says so in its receipt (`timeout_source`, `timeout_kind`, `timeout_notice`), so nobody has to
/// learn it from a kill.
pub(crate) const OPERATION_KINDS: [&str; 4] = ["command", "build", "test", "deploy"];

pub(crate) fn default_operation_timeout_seconds(kind: &str) -> u64 {
    match kind {
        "build" => 5400,
        "test" => 3600,
        "deploy" => 3600,
        _ => 300,
    }
}

/// THE WORDS A SHELL WOULD ACTUALLY RUN, not every word on the line.
///
/// MEASURED 01/12 (mission main-health-fixture-and-home, main-health at e36aa170, this node's root at
/// 85.1% full): the land fixture's own setup step ran
/// `chmod +x scripts/publish-node-binaries.sh scripts/publish-artifacts-branch.sh ...` through `host.exec`,
/// the NAME "publish-node-binaries" was read as build work, and the disk cap refused the chmod of a
/// script - a command that allocates nothing - with
/// `{"error":"disk_cap: ... so new build work is refused by name"}`. Eight rows went red at
/// "fixture: exec bits failed (1)" and the cause was invisible, because a refusal with no streams carries
/// no message (scripts/lib/land-row.lua now names it too). A name in the ARGUMENT list decides nothing:
/// only the command position does - each segment's program, and the script a runner or a subcommand is
/// asked to run.
fn command_words(command: &str) -> Vec<String> {
    // Words that run the word after them (`bash scripts/fast.sh`, `sudo bash deploy.sh`).
    const RUNNERS: [&str; 21] = [
        "bash", "sh", "zsh", "dash", "fish", "lua", "luajit", "node", "deno", "bun", "python", "python3",
        "perl", "ruby", "pwsh", "powershell", "env", "sudo", "doas", "nohup", "exec",
    ];
    // Programs whose SECOND word names the work (`cargo build`, `wa update`).
    const SUBCOMMAND: [&str; 9] = ["cargo", "npm", "pnpm", "yarn", "make", "zig", "go", "wa", "git"];
    // Shell keywords that may sit in front of a segment's program.
    const LEADING: [&str; 9] = ["do", "then", "else", "if", "while", "until", "!", "{", "}"];
    let text = command.replace(['\n', ';', '|', '&', '(', ')', '`'], "\n");
    let mut words = Vec::new();
    for segment in text.split('\n') {
        let tokens: Vec<String> = segment
            .split_whitespace()
            .map(|token| token.trim_matches(|c| c == '\'' || c == '"').to_string())
            .collect();
        let mut head: Vec<String> = Vec::new();
        for token in tokens {
            // `WA_FOO=1 bash x` sets a variable; `--flag=value` is an argument and never a program.
            let assignment = token.contains('=')
                && !token.starts_with('-')
                && token.split('=').next().is_some_and(|name| {
                    !name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
                });
            if head.is_empty() {
                if LEADING.contains(&token.as_str()) || assignment { continue }
                head.push(token);
                continue;
            }
            let previous = head.last().map(|word| word.to_ascii_lowercase()).unwrap_or_default();
            if RUNNERS.contains(&previous.as_str()) {
                if !assignment { head.push(token) }
                continue;
            }
            if SUBCOMMAND.contains(&previous.as_str()) && head.len() == 1 {
                head.push(token);
            }
            break;
        }
        if !head.is_empty() { words.push(head.join(" ").to_ascii_lowercase()) }
    }
    words
}

/// What this operation is: the caller's explicit `kind`, or a conservative read of its command line.
/// An explicit kind is validated; an inference is only ever used to pick a default, and the receipt says
/// which one was used, so a wrong guess costs time and never silently shortens the caller's intent.
pub(crate) fn operation_kind(args: &Value, command: &str) -> Result<&'static str, String> {
    if let Some(kind) = args["kind"].as_str().filter(|kind| !kind.is_empty()) {
        return OPERATION_KINDS.iter().copied().find(|known| *known == kind)
            .ok_or_else(|| format!("operation_kind_unknown:{kind}: expected one of {}", OPERATION_KINDS.join(", ")));
    }
    let words = command_words(command);
    let head = |needle: &str| words.iter().any(|word| word.contains(needle));
    if ["cargo build", "build-window.sh", "codemode-build", "publish-node-binaries", "build-components", "build-plugins"]
        .iter().any(|needle| head(needle)) {
        return Ok("build");
    }
    if ["deploy.sh", "upgrade.sh", "install.sh", "wa update"].iter().any(|needle| head(needle)) {
        return Ok("deploy");
    }
    if ["test.sh", "fast.sh", "cargo test", "test-", "bench-"].iter().any(|needle| head(needle)) {
        return Ok("test");
    }
    Ok("command")
}

pub fn configure_spec(mut spec: Spec, cwd: &str, seconds: u64, owner: String, promote: bool, background: bool) -> Spec {
    spec.cwd = cwd.into();
    spec.timeout = Duration::from_secs(seconds);
    // A foreground `bash` adopts a descendant tree it cannot wait for; a deliberately
    // started operation is already background and never needs to.
    spec.promote_descendants = promote;
    // Low CPU priority is for work nobody waits for (18/11 round 2, finding 9): the caller says which
    // this is, because the fact has to be known before the process is created.
    spec.background = background;
    // A child's operation is owned by the child session/run, not by whatever
    // interpreter slot happens to be on this thread, so settlement is attributable.
    spec.owner = crate::node::current_owner().unwrap_or(owner);
    if crate::node::in_turn() || crate::node::current_provenance() == Some("child") {
        spec.env.push(("WASM_AGENT_IN_TURN".into(), "1".into()));
    } // naming-check: allow (installed deploy scripts)
    // Who this process is, so a guard can decide by role. The host knows it from the thread's own
    // task context (a run of a session is `orchestrator`, a subagent task is `child`), and the
    // commit guard in `.githooks/pre-commit` reads it: that is what lets the node's orchestrator
    // session land on `main` while a child cannot get there by exporting the old
    // `WASM_AGENT_ALLOW_MAIN` flag, which said nothing about who was committing. Pushed beside the
    // turn boolean so the bash tool and `operation start` cannot disagree about the answer.
    //
    // Pushed for *every* shell, including an explicit empty value when this thread has no task
    // context, because the marker is inherited: `wa-operation` adds `spec.env` without `env_clear`,
    // so a shell started from a run's own shell hands `orchestrator` down to everything below it. An
    // empty value stops a host-started shell from passing on a marker the *host* did not just
    // decide - and the hook reads empty exactly as it reads unset (the human path). It does not
    // reach a process that never re-enters the host: a terminal, an external agent runtime or a node
    // restarted from an orchestrator shell keeps what it inherited. That residual trust boundary is
    // named in `.githooks/pre-commit` rather than papered over.
    spec.env.push((
        "WASM_AGENT_PROVENANCE".into(),
        crate::node::current_provenance().unwrap_or_default().to_string(),
    ));
    // ---- a child's `build` grant (docs/EVOLUTION-PLAN.md section 1) ------------------------------
    // The node-wide build lock is still the lock: a granted child QUEUES for it, and a child that was not
    // granted is REFUSED BY NAME by `scripts/lib/build-target.sh` (`build_lock_not_granted`) instead of
    // queueing on a permission nobody gave it. The marker is pushed for every shell, like the provenance,
    // because it is inherited: empty for a session's own run (nothing here restricts it), `queue` for a
    // granted child, `refuse` for one that was not.
    let build_lock = if crate::node::current_provenance() == Some("child") {
        if crate::node::current_build_lock() { "queue" } else { "refuse" }
    } else {
        ""
    };
    spec.env.push(("WASM_AGENT_BUILD_LOCK".into(), build_lock.to_string()));
    // ---- one root (`docs/ONEROOT.md`): scratch and the shared build cache -----------------------
    // Every child the node spawns - the `bash` tool, `operation start`, a build, a test, a landing,
    // a component build - gets `TMPDIR` inside the node's one root, so a temp file an agent writes is
    // something `wa clean` can find and one disk cap covers. Measured 12/11: `/tmp` was 98 % full on
    // the `work` node and broke deploys while the node's own state root sat at 0.4 GB.
    //
    // It is set unconditionally, including when the caller's environment already names a TMPDIR: the
    // promise is "everything an agent creates lives under one root", and a child that honoured an
    // inherited `/tmp` would break exactly that promise. When the root's `tmp/` cannot be created
    // there is nothing honest to point at, so the inherited value is left alone and the child is not
    // told a directory exists that does not.
    let tmp = wa_host_support::paths::tmp_dir();
    if tmp.is_dir() {
        let text = tmp.to_string_lossy().to_string();
        for name in ["TMPDIR", "TEMP", "TMP"] {
            spec.env.push((name.into(), text.clone()));
        }
    }
    // `CARGO_TARGET_DIR` IS DELIBERATELY NOT SET HERE.
    //
    // The operator's rule 2 asked for one shared build cache, and this was first implemented as one
    // `CARGO_TARGET_DIR` for every child. Measured on 12/11, that is **wrong**, not merely slow: with
    // two worktrees building into one target dir, cargo decided a `libwa_host_support-*.rlib` built from
    // the OTHER tree was fresh (its mtime was newer than this tree's source) and the build failed with
    // `cannot find function state_root in module wa_host_support::paths`. Cargo's freshness is
    // mtime-based and does not know which checkout a unit id came from (the measurement is in
    // `docs/ONEROOT.md`).
    //
    // Per-TREE target dirs under the root (`crate::node::disk_build_island`) are the safe shape, but they
    // cannot be chosen here: this function sees the child's *starting* directory, and `cd other-tree &&
    // cargo build` - an ordinary thing for an agent to type - would compile one tree into another tree's
    // island and re-create exactly that failure. So the node sets no CARGO_TARGET_DIR implicitly, and
    // the build entry points that DO know their tree (`scripts/lib/fast-binary.sh` for the fast path,
    // the deploy scripts for a deploy) point at the island themselves. `wa clean` judges those islands
    // by the tree named in `build/<island>/tree`. The dedupe a shared cache was meant to give needs a
    // compiler cache (sccache) with per-tree targets; it is proposed in `docs/ONEROOT.md`, not claimed.
    spec
}
/// The disk cap, checked before new heavy work starts (`docs/ONEROOT.md`, rule 4).
///
/// A build, a test or a deploy is what a full disk kills half way - `os error 112` in the middle of a
/// gate, after the clone, the turn and the resolution were paid for (`scripts/check-disk-floor.sh`
/// measured that on 30/9). So the same check runs where that work starts: `operation start` for a
/// supervised build/test/deploy, and the `bash` tool when its command is one. Under the cap it is one
/// measurement; over it, the node runs `wa clean` first and says so; still over, the work is refused
/// by name (`disk_cap`) with the numbers, rather than filling the disk.
///
/// Cheap kinds (`command`) are not gated: a `git status` on a full disk is not the thing that made
/// deploys fail, and refusing it would make the node unable to tell the operator what is going on.
fn cap_guard(command: &str) -> Result<(), String> {
    let kind = operation_kind(&Value::Null, command)?;
    if kind == "command" {
        return Ok(());
    }
    let root = wa_host_support::paths::state_root();
    crate::node::disk_guard_cached(&root, kind).map(|_| ())
}

fn launch_context(mut spec: Spec, context: &Value) -> Spec {
    spec.cwd_requested = context["requested"].as_str().map(String::from);
    spec.cwd_source = context["source"].as_str().map(String::from);
    spec.require_cwd = context["required"] == true;
    // WHOSE work this is (session isolation, finding 2). The session that asked travels with the
    // request (`lua/core/tools.lua`'s `launch_cwd`), so the record says which conversation owns the
    // operation and another session's `status`/`read`/`wait`/`cancel` can be refused by it. Empty is
    // left empty - an operation nobody names is nobody's, rather than everybody's.
    if spec.session.is_empty() {
        spec.session = context["session"].as_str().unwrap_or("").to_string();
    }
    // WHERE THE STOP FACTS GO (28/11): the caller's own record, named in the same context that already carries
    // the tool and the session. The supervision thread is the one owner that sees the signal, so it writes
    // them; the caller's answer never waits for this.
    spec.stop_record = context["stop_record"].as_str()
        .filter(|path| !path.is_empty())
        .map(std::path::PathBuf::from);
    spec
}
/// One tick of a long call's row (`docs/TOOL-PROGRESS.md`): the tail of the operation's two output
/// streams, parsed and published for the session-status-content row.
///
/// It runs on every pass of a wait loop, which is safe because `crate::tool_progress` bounds itself -
/// at most four writes a second and a grow-only byte cursor - and it reads the output *file*, which
/// `wa-operation` already wrote without the node's secrets. Nothing here is on the result path: the
/// state this loop returns is untouched by it.
fn progress_tick(state: &Value, tool: &str) {
    let Some(id) = state["operation_id"].as_str() else { return };
    let Some(stdout) = state["stdout_path"].as_str() else { return };
    // Whose call this is: the session that asked for the operation, recorded on it. The row is published
    // to that session's own file, so another session's reader can neither draw it nor read its output
    // (session isolation, finding 1). No session, no row: a call nobody can name is nobody's.
    let Some(owner) = state["session"].as_str().filter(|session| !session.is_empty()) else { return };
    let stderr = state["stderr_path"].as_str().unwrap_or("");
    let elapsed = state["elapsed_ms"].as_u64().unwrap_or(0) as f64 / 1000.0;
    crate::node::progress_tick(id, tool, crate::node::now_epoch() - elapsed, stdout, stderr, owner);
}

/// One line about a CANCELLED foreground call, on the CLI's own stderr when WASM_AGENT_CANCEL_TRACE=1.
///
/// The stop path had no number anywhere: main-health saw a local shell take 1041 ms to give the prompt
/// back (23/11, load ~10) and nothing in the ledger or the operation record could say which of its parts
/// that was. This is the one line that can, and it costs nothing unless asked for.
fn cancel_trace(text: &str) {
    if std::env::var("WASM_AGENT_CANCEL_TRACE").ok().as_deref() == Some("1") {
        eprintln!("[operation] cancel: {text}");
    }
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
    let launch = command_launch(program, flag, command)?;
    // Before the work is paid for, not after it dies on a full disk.
    cap_guard(command)?;
    let staged = launch.staged.clone();
    // The caller's `stdin` text travels with the spec, so the ONE spawn path feeds it (process.rs).
    let mut launched = spec(
        &launch,
        cwd,
        seconds,
        format!("worker:{}", crate::node::node_thread_id()),
        true,
        // A foreground shell: the run waits for this call, so it runs at the node own priority
        // (18/11 round 2, finding 9).
        false,
    );
    launched.stdin = stdin.map(|text| text.to_string());
    let id = manager()
        .start(launch_context(launched, context))
        .map_err(|e| e.to_string())?;
    // The name the reader knows this call by: the `bash` tool's own name, sent with the launch
    // (`lua/core/tools.lua`), so the row says `⟳ bash` and not `⟳ worker:7`.
    let tool = context["tool"].as_str().filter(|name| !name.is_empty()).unwrap_or("bash").to_string();
    loop {
        let mut state = manager()
            // 25 ms, not 100 (change/esc-stops-now, item 2): this is how long an interrupt waits for the
            // foreground shell to be noticed, and the whole stop has a 300 ms budget that the reader's
            // own 120 ms lone-Esc lookahead already spends a third of (measured: 306 ms before,
            // 214 ms after). A wait of a running command is a condvar timeout, not a spin.
            .wait(&id, Duration::from_millis(25))
            .map_err(|e| e.to_string())?;
        progress_tick(&state, &tool);
        if state["settled"] == true {
            crate::node::progress_finish(&id);
            if state["error"] == "deadline_exceeded" {
                let stderr = state["stderr"].as_str().unwrap_or("");
                state["stderr"] = json!(format!("{stderr}\n{}", deadline_note(seconds, &state)));
            }
            if let Some(path) = staged.as_ref() {
                state["staged_script"] = json!(path.to_string_lossy());
                state["staged_script_note"] = json!("the command was too long for the Windows command line and ran from this staged file; $0 is the file path");
                // Settled means the shell has finished, so the staged bytes can go. A failure
                // here is not the caller's problem: the file stays under ~/.wasm-agent/commands.
                let _ = std::fs::remove_file(path);
            }
            return Ok(state);
        }
        // The shell exited leaving live descendants, so they were adopted rather than
        // failed. Return the receipt now: the operation keeps running under the
        // supervisor, and the caller is told which process it now owns.
        if state["promoted"] == true
            && (state["output_streams_closed"] == true
                || state["output_idle_ms"].as_u64().unwrap_or(0)
                    >= wa_operation::COMMAND_OUTPUT_IDLE_MS)
        {
            state["foreground_return_elapsed_ms"] = state["elapsed_ms"].clone();
            if let Some(path) = staged.as_ref() {
                // Still running: the shell may read this file again, so it stays until settled.
                state["staged_script"] = json!(path.to_string_lossy());
                state["staged_script_note"] = json!("the command was too long for the Windows command line and ran from this staged file; $0 is the file path, and the file is kept while the operation runs");
            }
            crate::node::progress_finish(&id);
            return Ok(command_result(manager(), &id, state));
        }
        if state["overdue"] == true {
            crate::node::progress_finish(&id);
            let _ = manager().cancel(&id);
            return Ok(
                json!({"operation_id":id,"ok":false,"code":-1,"error":"operation_supervisor_overdue","cleanup":"unknown","output_complete":false}),
            );
        }
        // A cancelled run or child cancels its operation too - AND DOES NOT WAIT FOR IT TO SETTLE.
        //
        // Measured 23/11 at load ~27, twenty runs of the cancelled-shell stop (the pty row's bash
        // scenario): the settle lands in 4-33 ms and the 1000 ms cap this loop used to carry was never
        // reached - so that cap was never the 1041 ms main-health saw. It was still the reader's time
        // spent on bookkeeping, and a stop that waits even 4 ms watching a receipt waits for something the
        // supervisor already owns: manager().cancel raises the flag, the operation's own thread sees it,
        // SIGKILLs the process group and closes its pipes behind this call. The receipt says so
        // ("cleanup": "supervised") instead of claiming a settle it did not watch, and a caller that does
        // need the settle reads the operation (status/wait) rather than holding the run for it.
        if crate::node::run_cancel_requested() {
            // The split, when the trace is on: how long the KEY took to reach this line (the reader's own
            // 120 ms lone-Esc lookahead plus this loop's poll), and how long the cancel work itself took.
            // A stop that is slow for a reason outside those two is the unwind and the redraw, which the
            // row measures from the outside.
            let interrupt_ms = crate::node::cli_interrupt_millis();
            let notice_ms = if interrupt_ms == 0 { 0 } else {
                crate::node::epoch_millis().saturating_sub(interrupt_ms)
            };
            let cancel_started = std::time::Instant::now();
            crate::node::progress_finish(&id);
            let _ = manager().cancel(&id);
            cancel_trace(&format!(
                "part=foreground settled=0 notice_ms={} issued_ms={} total_ms={} waited=0 cap_hit=0 cleanup=supervised",
                notice_ms,
                cancel_started.elapsed().as_millis(),
                if interrupt_ms == 0 { 0 } else {
                    crate::node::epoch_millis().saturating_sub(interrupt_ms)
                }));
            return Ok(json!({"operation_id":id,"ok":false,"error":"run_cancelled",
                "state":"cancelled","cleanup":"supervised","output_complete":false,
                "cleanup_note":"the shell is cancelled and its supervisor finishes the kill; this run did not wait for it"}));
        }
        // This is the waiting interpreter observing the supervisor, not a helper beating forever.
        crate::node::beat();
    }
}
/// Who is asking, and how far they may reach.
///
/// An operation's `owner` has been recorded since the runtime existed and was never compared with the
/// caller: `list` answered with every operation on the node, and `status`, `read`, `wait`, `await` and
/// `cancel` answered for any id - and the ids are guessable (`op-<micros>-<pid>-<n>`), so "you cannot
/// find it" was not a boundary either (session isolation, finding 2). Lua decides *who* the session is
/// and whether it holds a node scope (`lua/core/session_scope.lua`); this decides what the runtime does
/// with that answer, which is the half that must not be skippable by a caller that forgets.
pub(crate) struct Caller { session: String, node: bool, owner: String }

impl Caller {
    pub(crate) fn from(args: &Value) -> Self {
        Self {
            session: args["session"].as_str().unwrap_or("").to_string(),
            node: args["node_scope"] == true,
            // The runtime owner this caller started work under (lua/core/tools.lua stamps
            // ctx.session_id or the user id; a node tool names its own). It is the cap key and the
            // ownership key for a caller that is not a session (item 7, round 2).
            owner: args["owner"].as_str().unwrap_or("").to_string(),
        }
    }
    /// The node's own supervisor (the sentinel's node-wide reads) names no session and no node scope:
    /// it is the one caller that is not a session at all.
    pub(crate) fn node_wide(&self) -> bool { self.node }
    /// An operation is the caller's when the caller IS a session and the operation recorded that same
    /// session. An operation whose session is empty (or that only recorded the runtime's `owner`) belongs
    /// to nobody the caller can claim: unknown is not yes.
    pub(crate) fn owns(&self, state: &Value) -> bool {
        if self.node { return true; }
        let owner = state["session"].as_str().unwrap_or("");
        // A session may act on what it recorded, and on nothing else - and a session can never claim an
        // operation that recorded no session at all.
        if self.session.is_empty() {
            // A SESSIONLESS CALLER IS NOT A NODE-WIDE CALLER (item 7, round 2). Round 1 answered "every
            // operation that recorded no session is mine", which is the same "everything on the node"
            // answer this finding removed, only spelled with an empty session. The honest rule is the
            // runtime OWNER: a sessionless caller owns the work started under its own owner (worker:N, a
            // read-MCP session, a user id) and nothing else. A caller that names no owner at all owns the
            // rows that also name none - which is the node's own supervisor and nothing wider.
            let runtime_owner = state["owner"].as_str().unwrap_or("");
            if self.owner.is_empty() {
                // A caller that names NO owner is this process's own tooling (a script, host.exec, the
                // sentinel). It owns the rows nobody named: an empty owner, and the runtime's own
                // foreground identity (worker:<n>), which no caller can choose and no session can be. It
                // still does not own a row a session named, nor one another NAMED owner started (a
                // read-MCP session, a user id, a worker of another process).
                // The runtime's own foreground identity counts only for a row that named NO session: a
                // bash a session started is promoted with owner worker:<n> AND its session, and it is that
                // session's row, not the node tooling's.
                // A `worker:<n>` row belongs to the caller only when <n> is the node thread the
                // caller is RUNNING ON (item 2, round 5). Round 2/4 matched any `worker:*`: one
                // sessionless script owned every thread's foreground shell, on a node where several
                // scripts run at once. The identity is the caller's own and no caller can choose it,
                // so this is narrower, not wider - measured against the four rows that depend on it
                // (test-exec-timeout, test-bash-long-command, test-workspace-cwd, this mission's row).
                let own_thread = format!("worker:{}", crate::node::node_thread_id());
                return runtime_owner.is_empty()
                    || (runtime_owner.starts_with("worker:") && owner.is_empty()
                        && runtime_owner == own_thread);
            }
            return runtime_owner == self.owner;
        }
        owner == self.session
    }
    /// The refusal, named: what it is, whose it is, and the one way to reach it.
    pub(crate) fn refusal(&self, id: &str) -> Value {
        json!({
            "operation_id": id,
            "error": "operation_not_yours",
            "effect": "none",
            "not_your_operation": true,
            "note": format!("operation {id} is not your operation: another session owns it. Only an explicit node scope (scope:\"node\", operator only) may read or act on it."),
        })
    }
}

/// Split the node's operations into the caller's and a COUNT of everybody else's.
///
/// ONLY UNSETTLED WORK COUNTS (session isolation, item 3 round 4). A settled operation is not running
/// anywhere, and counting it made `node: N ops elsewhere` a lifetime total that never went down. The
/// sentence says "ops", so the count is operations and not sessions either: four unsettled operations in
/// one other session are four, which is exactly what a per-session progress file could not say (it counted
/// one file per session). One rule, used by `list` and by `health_scope`, pinned by
/// `a_settled_operation_is_not_counted_elsewhere`.
///
/// SETTLEMENT NARROWS THE COUNT, NOT THE CALLER'S OWN LIST (item 1, round 5). Round 4 skipped every
/// settled row before it asked whose it was, so the caller's own FAILED operation vanished from its own
/// `list` the moment it settled - and a failure is the one row a caller must be able to read
/// back. Ownership decides what is mine; `settled` decides only whether it counts as running
/// elsewhere.
pub(crate) fn split_elsewhere(caller: &Caller, items: &[Value]) -> (Vec<Value>, usize) {
    let mut mine = Vec::new();
    let mut elsewhere = 0usize;
    for state in items {
        if caller.owns(state) {
            // MINE IS OWNERSHIP'S ANSWER, SETTLED OR NOT (item 1, round 5): a caller reads back what it
            // ran, and its own failed operation is the row it most needs.
            mine.push(state.clone());
        } else if state["settled"] != true {
            // ELSEWHERE IS A COUNT OF WORK, so a settled row is not counted: it is running nowhere.
            elsewhere += 1;
        }
    }
    (mine, elsewhere)
}

/// `Some(state)` when the caller may act on `id`, `Some` from `snapshot` only if it owns it. `None`
/// means "not yours" and the caller answers with [Caller::refusal].
pub(crate) fn owned(caller: &Caller, id: &str) -> Result<Option<Value>, String> {
    let state = manager().snapshot(id).map_err(|e| e.to_string())?;
    Ok(if caller.owns(&state) { Some(state) } else { None })
}

/// Item 5 (19/11): an unknown field on `operation` start is refused BY NAME, before anything is
/// admitted. Measured 19/11: a caller passing `timeout_ms` (the plausible spelling of
/// `timeout_seconds`) got no complaint at all and silently the kind's 300 s default, so a long job died
/// on a deadline nobody chose and nothing said so. An allow-list, never a block-list: a field start does
/// not read is a field the caller believes applied.
fn start_fields_refused(args: &Value) -> Result<(), String> {
    // EVERY key start() READS belongs here. `vault_env` and `vault_approval` were missing (review r3):
    // start() reads both - approval_problem (:1384) and seal_request (:1398) - and real callers send them
    // (lua/core/mcp.lua, lua/core/mcp_session.lua), so every vault-backed MCP launch was refused
    // operation_unknown_field on this branch while it worked on main. start_fields_match_the_reads()
    // below parses the args[..] reads out of this function and fails if the list ever drifts again.
    const START_FIELDS: &[&str] = &["action", "id", "owner", "session", "node_scope", "scope",
        "command", "program", "cwd", "_launch_cwd", "kind", "timeout_seconds", "background", "stdin",
        "control", "tool", "args", "replay_of", "wait_for", "stream", "offset", "limit", "after",
        "evidence", "output", "include_output", "max_bytes", "wait_ms",
        "vault_env", "vault_approval"];
    let Some(object) = args.as_object() else { return Ok(()) };
    let mut unknown: Vec<&str> = object.keys().map(|key| key.as_str())
        .filter(|key| !START_FIELDS.contains(key)).collect();
    if unknown.is_empty() { return Ok(()); }
    unknown.sort_unstable();
    Err(format!(
        "operation_unknown_field: {} - start reads none of these, so nothing was launched. The deadline is timeout_seconds (1-86400); an unknown field is refused rather than silently given the default.",
        unknown.join(", ")))
}

pub fn control(action: &str, args: &Value, shell: &(String, String)) -> Result<Value, String> {
    // THE SUPERVISOR (slice 1 of ready-operations-own-program.md): when the node names one, the verb is
    // answered by the process that owns the children, and the answer - including a refusal - is the
    // supervisor's own. Unset is the default, and then this line does nothing at all.
    if let Some(answer) = crate::node::forward(action, args) {
        return answer;
    }
    let id = args["id"].as_str().unwrap_or("");
    let caller = Caller::from(args);
    #[cfg(target_os = "linux")]
    let surface_start = action == "surface_start";
    #[cfg(target_os = "linux")]
    let action = if surface_start || action == "surface_circles" {
        if caller.node || caller.session.is_empty() || caller.owner != format!("surface:{}", caller.session) {
            return Err("surface_session_required".into());
        }
        if surface_start {
            if args.get("vault_env").is_some() || args.get("command").is_some() || args["cwd"] != "/" {
                return Err("surface_presenter_required".into());
            }
            "start"
        } else {
            if owned(&caller, id)?.is_none() { return Ok(caller.refusal(id)); }
            manager().surface_circles(id, &caller.session, &args["layers"]).map_err(|e| e.to_string())?;
            return Ok(json!({"operation_id":id,"queued":true}));
        }
    } else { action };
    let result = match action {
        "start" => {
            if args.get("replay_of").is_some(){return Err("operation_replay_forbidden: inspect original and make a separately authorized decision".into());}
            start_fields_refused(args)?;
            let owner = args["owner"].as_str().unwrap_or("").to_string();
            // Backgrounded unless the caller says it waits for this call: an explicit start hands back a
            // receipt and the caller moves on, and a code-mode pending call the script is actively
            // awaiting passes background=false so it keeps the node own priority (18/11 round 2,
            // finding 9).
            let background = args["background"].as_bool().unwrap_or(true);
            let command_hint = args["command"].as_str().unwrap_or("");
            let requested_seconds = args["timeout_seconds"].as_u64();
            let default_kind = if requested_seconds.is_none() {
                Some(operation_kind(args, command_hint)?)
            } else {
                // An explicit kind with an explicit timeout is still validated, so a typo cannot look applied.
                if args["kind"].as_str().is_some_and(|kind| !kind.is_empty()) {
                    let _ = operation_kind(args, command_hint)?;
                }
                None
            };
            let seconds = requested_seconds
                .unwrap_or_else(|| default_operation_timeout_seconds(default_kind.unwrap_or("command")));
            // The disk cap, before a supervised build/test/deploy is admitted (docs/ONEROOT.md).
            cap_guard(command_hint)?;
            let cwd=args["cwd"].as_str().unwrap_or("");
            let mut staged_script: Option<std::path::PathBuf> = None;
            let launch=if let Some(program)=args["program"].as_str() {
                if args.get("command").is_some() {return Err("program_and_command_are_exclusive".into());}
                let name=if cfg!(windows) && !program.ends_with(".exe") {format!("{program}.exe")} else {program.to_string()};
                let executable=if std::path::Path::new(&name).is_absolute() {
                    if !std::path::Path::new(&name).is_file() {return Err("program_not_found".into());}
                    name
                } else {
                    if name.contains('/') || name.contains('\\') {return Err("program_requires_native_absolute_path_or_path_name".into());}
                    crate::node::which_on_path(&name).ok_or("program_not_found_on_path")?
                };
                let argv=args["args"].as_array().ok_or("program_args_required")?.iter()
                    .map(|arg|arg.as_str().map(String::from).ok_or("program_args_must_be_strings"))
                    .collect::<Result<Vec<_>,_>>()?;
                configure_spec(Spec::command(executable,argv),cwd,seconds,owner,false,background)
            } else {
                let command=args["command"].as_str().filter(|s|!s.is_empty()).ok_or("command_required")?;
                let prepared = command_launch(&shell.0, &shell.1, command)?;
                staged_script = prepared.staged.clone();
                spec(
                    &prepared,
                    cwd,
                    seconds,
                    owner,
                    false,
                    background,
                )
            };
            // `vault_env` ({ENV: entry}): the kernel puts a node-vault entry in the child's environment, so a
            // connector's credential is used by reference and never passes through Lua, a request file or a
            // transcript (operator 17/11 "its credential should be in the vault"). Only the kernel's own
            // callers send it (the MCP client and session); the generic operation route strips it.
            let mut launch = launch;
            // The bytes a caller wants fed to the command's standard input. `bash {stdin=...}` reaches an
            // adopted command through here, so the field is read once and carried by the spec to the one
            // spawn path (wa-operation/src/process.rs) - never re-interpreted per caller.
            if let Some(text) = args["stdin"].as_str() {
                launch.stdin = Some(text.to_string());
            }
            let vault_launch = args.get("vault_env").and_then(|value| value.as_object()).is_some();
            let mut verified: VerifiedFiles = Vec::new();
            if let Some(map) = args.get("vault_env").and_then(|value| value.as_object()) {
                // The approval comes FIRST: a launch whose program, arguments or scripts no longer
                // match what the operator approved reads no value at all (docs/VAULT.md). It answers the
                // bytes it verified, so the same bytes are checked again after the spawn.
                verified = approval_problem(args.get("vault_approval").unwrap_or(&Value::Null), &launch)?;
                for (name, entry) in map {
                    let valid = !name.is_empty() && name.chars().next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
                        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_');
                    if !valid { return Err(format!("vault_env_invalid_name:{name}")); }
                    let entry = entry.as_str().ok_or("vault_env_entry_must_be_a_string")?;
                    let value = vault_value(entry)?;
                    launch.env.retain(|(key, _)| key != name);
                    launch.env.push((name.clone(), value));
                }
            }
            // The command a vault launch's child actually SPAWNS lives in the request file, not on this
            // command line: check it against the same approval and seal the exact bytes the child must
            // read (the first hole of this round, docs/VAULT.md).
            seal_request(&mut launch, args.get("vault_approval").unwrap_or(&Value::Null), vault_launch)?;
            let mut admitted = launch_context(launch, &args["_launch_cwd"]);
            // A CONTROL start (the node's own SHORT read) is the only kind admitted into the two slots
            // no workload may hold (item 7, round 2). lua/core/tools.lua clears this key on a model call,
            // so it comes from the node's read paths only.
            //
            // AND SHORT IS PART OF THE RULE (session isolation, item 4 round 4): the reserve is what keeps
            // the node able to ask a question while every workload slot is busy, so a start that runs for
            // longer than CONTROL_MAX_SECONDS cannot hold one - a read-MCP session (3600 s) parked two
            // reserved slots for an hour in round 3. A long start that asks for the reserve is demoted to
            // a workload and TOLD, because a silently changed admission is a misleading result.
            let asked_control = args["control"] == true;
            let control_refused = reserve_refused(asked_control, seconds);
            admitted.control = asked_control && !control_refused;
            // The session that asked owns what it started, even when the launch context did not carry it
            // (`launch_cwd` does; a caller that passes its own provenance may not).
            if admitted.session.is_empty() {
                admitted.session = args["session"].as_str().unwrap_or("").to_string();
            }
            #[cfg(target_os = "linux")]
            let started = if surface_start {
                if admitted.session != caller.session { return Err("surface_session_mismatch".into()); }
                manager().start_surface(admitted)
            } else { manager().start(admitted) };
            #[cfg(not(target_os = "linux"))]
            let started = manager().start(admitted);
            let id = started.map_err(|e| e.to_string())?;
            // The files were hashed BEFORE this spawn and the child opens them after it: a rewrite that
            // lands in that window is caught by neither hash alone. The same bytes are hashed again now,
            // and a mismatch kills the operation instead of returning its result (this round's fourth
            // finding; docs/VAULT.md states the residual window rather than denying it).
            if let Some(problem) = recheck_after_spawn(&verified) {
                let _ = manager().cancel(&id);
                return Err(problem);
            }
            let state = manager().snapshot(&id).map_err(|e| e.to_string())?;
            let mut receipt = json!({"operation_id":id,"state":"accepted","settled":false,"note":"Launch receipt, not execution success. Observe this operation; do not launch it again. Keep background commands in the foreground of this shell (or use wait)."});
            // No silent deadline. A caller that named one gets `timeout_source: caller`; a caller that did
            // not gets the kind's default AND a sentence saying which default was used and how to raise it.
            match default_kind {
                Some(kind) => {
                    receipt["timeout_source"] = json!("default");
                    receipt["timeout_kind"] = json!(kind);
                    receipt["timeout_ms"] = json!(seconds * 1000);
                    receipt["timeout_notice"] = json!(format!(
                        "no timeout_seconds was given: this {kind} operation uses the {kind} default of {seconds}s. Pass timeout_seconds (1-86400) to set it explicitly; when it runs out the operation is killed and reported deadline_exceeded."));
                }
                None => {
                    receipt["timeout_source"] = json!("caller");
                    receipt["timeout_ms"] = json!(seconds * 1000);
                }
            }
            if let Some(path) = staged_script.as_ref() {
                receipt["staged_script"] = json!(path.to_string_lossy());
                receipt["staged_script_note"] = json!("the command was too long for the Windows command line and ran from this staged file; $0 is the file path, the script is not removed while the operation may still read it");
            }
            if control_refused {
                receipt["control_refused"] = json!(format!(
                    "a start of {seconds}s is a workload, not a control call: the two reserved slots are kept for short calls (status, list, cancel, short reads, at most {}s)",
                    wa_operation::CONTROL_MAX_SECONDS));
            }
            // WHOSE OPERATION IT IS, AS THE NODE RECORDED IT (mission federated-connector-read, 24/11).
            // A caller names an owner on the start, but the runtime owner of THIS THREAD can decide it
            // instead (`configure_spec`: a relayed call is owned by `relay:<rid>`, a child task by its
            // child session), and nothing ever told the caller which name won. A connector's read session
            // asks for `mcp-read-session` and then names that same name on its own wait - and over the
            // relay its operation had recorded `relay:<rid>`, so the wait was refused
            // `operation_not_yours`: every federated connector read failed with
            // `mcp_session_startup_failed` while leaving a 3600 s session running (measured on two scratch
            // nodes: main -> main, main -> v0.1.1 and v0.1.1 -> v0.1.1 all identically).
            // The answer is not to widen who owns what - it is to ANSWER what was recorded, so a caller can
            // observe the operation it just started by the name the node actually holds.
            for key in ["cwd", "cwd_requested", "cwd_source", "effective_cwd", "cwd_substitution", "cwd_note", "owner", "session"] {
                if let Some(value) = state.get(key) { receipt[key] = value.clone(); }
            }
            return Ok(receipt);
        }
        // Every operation this session owns, and a count of the ones it does not. It used to answer
        // with every operation on the node, which is how one session's build showed up as another's
        // (session isolation, finding 2).
        "list" => {
            let items = manager().list().as_array().cloned().unwrap_or_default();
            let (mine, elsewhere) = split_elsewhere(&caller, &items);
            let count = mine.len();
            let note = if elsewhere == 0 { String::new() } else {
                format!("{elsewhere} other operation(s) on this node belong to other sessions; an explicit node scope (scope:\"node\", operator only) is the only way to see them")
            };
            return Ok(json!({"ok":true,"operations":mine,"operations_count":count,
                "operations_elsewhere":elsewhere,"node_scope":caller.node_wide(),"note":note}));
        }
        // Relevance is a question about a *path*; `"*"` is the question about the whole node, so it is
        // the operator's alone (session isolation, findings 2 and 8).
        "relevant" => {
            let cwd = args["cwd"].as_str().unwrap_or("");
            // `"*"` is the whole node, so it is the node scope's question and nobody else's - not a
            // session's, and not a sessionless caller's either: a caller that is not a session is not
            // node-wide (item 7, round 2). The release path asks about ONE path and needs no scope.
            if cwd == "*" && !caller.node_wide() {
                return Ok(json!({"ok":false,"error":"relevant_node_scope_required","effect":"none",
                    "note":"relevant with cwd:\"*\" asks about every path on the node: it needs an explicit node scope (scope:\"node\", operator only)"}));
            }
            manager().relevant(cwd, args["after"].as_str().unwrap_or(""), args["limit"].as_u64().unwrap_or(64).min(256) as usize,
                    caller.session.as_str(), caller.node_wide())
                .map(|mut answer| {
                    // The session travels into relevance so an operation that recorded no directory is
                    // relevant only to the session that ran it (session isolation, finding 8).
                    answer["session"] = json!(caller.session);
                    answer
                })
        }
        "index" => manager().import_index(args["evidence"].as_str().unwrap_or("")),
        "reconcile" => {
            // A reconciliation settles an operation whose owning PROCESS is gone - there is no session
            // left to compare against, and the caller is deciding about effects it did not run. That is
            // the operator's action, so it needs the explicit node scope, which is audited in Lua
            // (session isolation, finding 2).
            // NOT EVEN A SESSIONLESS CALLER reconciles without the scope (item 7, round 2): settling an
            // operation nobody is left to answer for is the operator's act, and the node's own reconciler
            // process holds the scope on its own behalf (it passes node_scope itself, and the audit line
            // names the tool). What the empty session bought was a path around the decision.
            if !caller.node_wide() {
                return Ok(json!({"ok":false,"error":"reconcile_node_scope_required","effect":"none",
                    "note":"reconciling settles an operation whose owner process is gone, so the request names no live session: it needs an explicit node scope (scope:\"node\", operator only)"}));
            }
            manager().reconcile(args)
        }
        "quarantine_retire" => {
            if crate::node::in_turn() || std::env::var("WASM_AGENT_IN_TURN").as_deref()==Ok("1") || std::env::var("WA_QUARANTINE_EXECUTOR").as_deref()!=Ok("1") {return Err("quarantine_requires_explicit_external_executor".into());}
            manager().quarantine_retire(args)
        },
        "legacy_adjudicate" => {
            if crate::node::in_turn() || std::env::var("WASM_AGENT_IN_TURN").ok().as_deref()==Some("1") || std::env::var("WA_LEGACY_EXTERNAL_EXECUTOR").ok().as_deref()!=Some("1") {return Err("legacy_adjudication_requires_external_reviewed_executor".into());}
            manager().adjudicate_legacy(args)
        },
        "allocation_safety" => manager().allocation_safety(args),
        "identity" => manager().identity(),
        // Owned by the session that started it, or refused by name (session isolation, finding 2).
        "status" => match owned(&caller, id)? {
            Some(state) => Ok(state),
            None => Ok(caller.refusal(id)),
        },
        // Nobody is waiting for this operation any more: lower its CPU priority now that the fact is
        // known (18/11 round 3, item 5). The answer is the operation's state, with the priority it now
        // runs at; a failure to renice is recorded on that state, never turned into a failed call.
        // The same ownership rule as every other action: another session's operation is refused by name.
        "background" => match owned(&caller, id)? {
            Some(_) => manager().background(id),
            None => Ok(caller.refusal(id)),
        },
        "await" => {
            if owned(&caller, id)?.is_none() { return Ok(caller.refusal(id)); }
            // Foreground bash can complete while its adopted descendants remain supervised.
            // Default to the command boundary for those operations; explicit operation start
            // and wait_for=settled retain full process-tree settlement semantics.
            let wait_for = args["wait_for"].as_str().unwrap_or("command");
            if wait_for != "command" && wait_for != "settled" {
                return Err("invalid_wait_for:expected_command_or_settled".into());
            }
            let tool = args["tool"].as_str().filter(|name| !name.is_empty()).unwrap_or("operation");
            // THE WAIT IS HONOURED, and it is BOUNDED (verification r2, MUST 3).
            //
            // This loop used to ignore wait_ms entirely: it returned only when the operation settled, so a
            // relayed await held the relay connection and a peer slot until the RELAY deadline (~35 s) and
            // then reported a timeout - the held-slot pattern of the 19/11 storm. wait_ms is the caller's
            // own bound, clamped to the operation tool's documented maximum (10 s) and defaulting to 1 s;
            // past it the answer is the state as it stands, which is exactly what action "wait" answers.
            let budget = Duration::from_millis(args["wait_ms"].as_u64().unwrap_or(1000).min(10_000));
            let started = std::time::Instant::now();
            loop {
                let left = budget.saturating_sub(started.elapsed());
                let state = manager()
                    .wait(id, left.min(Duration::from_millis(250)))
                    .map_err(|e| e.to_string())?;
                progress_tick(&state, tool);
                if state["settled"] == true {
                    crate::node::progress_finish(id);
                    return Ok(state);
                }
                if wait_for == "command"
                    && state["promoted"] == true
                    && (state["output_streams_closed"] == true
                        || state["output_idle_ms"].as_u64().unwrap_or(0)
                            >= wa_operation::COMMAND_OUTPUT_IDLE_MS)
                {
                    return Ok(command_result(manager(), id, state));
                }
                if crate::node::run_cancel_requested() {
                    return Ok(json!({"operation_id":id,"ok":false,"settled":false,
                        "error":"await_interrupted","outcome":"still_running",
                        "note":"The wait was interrupted; the independently supervised operation was not canceled. Inspect it or await again. Do not rerun it."}));
                }
                if state["overdue"] == true {
                    return Ok(json!({"operation_id":id,"ok":false,"settled":false,
                        "error":"operation_supervisor_overdue","outcome":"unknown",
                        "note":"No replay or inferred success. Inspect or explicitly cancel/recover."}));
                }
                if started.elapsed() >= budget {
                    // The caller's own wait is over: answer the state as it stands. A caller that wants to
                    // keep watching asks again, and no call holds a relay connection while it waits.
                    return Ok(state);
                }
                crate::node::beat();
            }
        }
        "cancel" => {
            if owned(&caller, id)?.is_none() { return Ok(caller.refusal(id)); }
            let stopped = manager().cancel(id);
            // A cancelled call is over: its row goes with it.
            crate::node::progress_finish(id);
            stopped
        }
        // A caller polling an operation is the other place that owns its tail for a while (the
        // `operation` tool's own loop, the window's `/operation` read): refresh the row while it
        // waits, so a long call that the model is watching says what it is doing.
        "wait" => {
            if owned(&caller, id)?.is_none() { return Ok(caller.refusal(id)); }
            let budget = Duration::from_millis(args["wait_ms"].as_u64().unwrap_or(1000).min(10000));
            let started = std::time::Instant::now();
            loop {
                let state = manager()
                    .wait(id, budget.min(Duration::from_millis(250)))
                    .map_err(|e| e.to_string())?;
                progress_tick(&state, args["tool"].as_str().filter(|name| !name.is_empty()).unwrap_or("operation"));
                if state["settled"] == true { crate::node::progress_finish(id); return Ok(state); }
                if started.elapsed() >= budget { return Ok(state); }
            }
        }
        // An operation's output IS its content: reading another session's stdout is the leak this whole
        // check exists to close, so the read is refused before a byte of the file is opened.
        "read" => match owned(&caller, id)? {
            Some(_) => manager().read(
                id,
                args["stream"].as_str().unwrap_or("stdout"),
                args["offset"].as_u64().unwrap_or(0),
                args["limit"].as_u64().unwrap_or(8192) as usize,
            ),
            None => Ok(caller.refusal(id)),
        },
        _ => return Err("unknown_operation_action".into()),
    };
    result.map_err(|e| e.to_string())
}
/// One operation as a viewer may see it: the numbers, never the output. `session` is the conversation
/// that owns it, so a viewer can tell its own work from the node's without reading anybody's tail.
fn health_row(state: &Value) -> Value {
    json!({"operation_id":state["operation_id"],"owner":state["owner"],"session":state["session"],
        "state":state["state"],"elapsed_ms":state["elapsed_ms"],"timeout_ms":state["timeout_ms"],
        "cleanup_budget_ms":state["cleanup_budget_ms"],"overdue":state["overdue"],
        "output_bytes":state["output_bytes"]})
}

/// The node's own view: every unsettled operation. This is the supervisor's question ("is anything
/// overdue?") and it names no viewer, so it stays node-wide - the sentinel reads it, and the id/owner
/// it carries is a fact about this node, not about a session's work.
pub fn health() -> Value {
    let entries = manager().list();
    json!(entries.as_array().unwrap().iter().filter(|s|s["settled"]!=true).map(health_row).collect::<Vec<_>>())
}

/// One session's view: the operations IT owns, and how many others are running.
///
/// `/health` answered with every operation on the node and no owner filter, so a window drew another
/// session's operation as its own - and, with one row per node (finding 1), the tail of its output too
/// (session isolation, finding 9). The aggregate is a count: no id, no owner, no session of anybody
/// else's.
pub fn health_scope(session: &str) -> Value {
    health_scope_for(session, true, "")
}

/// The same answer, for the caller the ROUTE decided this request is (session isolation, item 6 round 4).
///
/// `node_wide` is not read from the query string any more: `lua/core/server.lua`'s
/// `wa_health_scope` resolves the request's credential and says which view it may have. A caller with no
/// credential at all is the node supervisor's own view - the sentinel's "is anything overdue?" question -
/// and an authenticated caller with no conversation named sees the work under its own owner, never the
/// node's.
pub fn health_scope_for(session: &str, node_wide: bool, owner: &str) -> Value {
    let caller = Caller { session: session.to_string(), node: node_wide, owner: owner.to_string() };
    // The same rule as `list`: only unsettled operations are elsewhere, and one rule serves both.
    let items = manager().list().as_array().cloned().unwrap_or_default();
    let (ops, elsewhere) = split_elsewhere(&caller, &items);
    // /health IS A NOW-VIEW: the caller's own operations THAT ARE RUNNING. `list` keeps a settled
    // row so a caller can read back what it ran (item 1, round 5); a health page that listed finished
    // work would answer "what is this node doing" with its history.
    let mine: Vec<Value> = ops.iter().filter(|s| s["settled"] != true).map(health_row).collect();
    json!({"session": session, "operations": mine, "operations_elsewhere": elsewhere,
        "operations_scope": if session.is_empty() { "node" } else { "session" }})
}

/// Is a start that ASKED for the reserved control slots refused them, because it is not short?
///
/// The reserve keeps the node able to ask a short question while every workload slot is busy, so a start
/// that lives longer than `wa_operation::CONTROL_MAX_SECONDS` is a workload however it asks (session
/// isolation, item 4 round 4). One rule, one function, pinned by
/// `a_long_start_cannot_take_the_reserved_control_slots`.
pub(crate) fn reserve_refused(asked_control: bool, seconds: u64) -> bool {
    asked_control && seconds > wa_operation::CONTROL_MAX_SECONDS
}

/// The count the progress row draws: the OTHER sessions' unsettled operations, for `session`.
///
/// The editor's row cannot reach this manager itself (wa-term is a leaf that knows nothing of the
/// runtime), so the host asks here and hands the number to `wa_term::tool_progress::current`
/// (session isolation, item 3 round 4). A settled operation is not counted, and one session holding four
/// unsettled operations is counted as four.
pub fn elsewhere_count(session: &str) -> usize {
    let caller = Caller { session: session.to_string(), node: session.is_empty(), owner: String::new() };
    let items = manager().list().as_array().cloned().unwrap_or_default();
    split_elsewhere(&caller, &items).1
}

/// What a deadline can honestly say.
///
/// This message used to assert a cause - "a call to this node's own busy session cannot serve
/// itself; use an independent route" - which the record cannot support: everything that outlives
/// its bound lands here, including a read-only `grep` that never addressed this node at all. A
/// printed cause is a fact-shaped thing, so it was quoted onward as a finding; a false one costs
/// the round twice. What the operation *does* know is where its time went - `timing` is measured
/// in phases - so the note reports exactly that, and nothing it did not measure.
fn deadline_note(seconds: u64, state: &Value) -> String {
    let phase = |name: &str| state["timing"][name].as_u64();
    let mut phases = Vec::new();
    for (name, label) in [
        ("setup_ms", "setup"),
        ("spawn_ms", "spawn"),
        ("execution_ms", "executing"),
        ("drain_cleanup_ms", "cleanup"),
    ] {
        if let Some(ms) = phase(name) {
            phases.push(format!("{label} {ms}ms"));
        }
    }
    let account = if phases.is_empty() {
        "no phase breakdown was recorded".to_string()
    } else {
        phases.join(", ")
    };
    match state["elapsed_ms"].as_u64() {
        Some(total) => format!(
            "the command did not finish within {seconds}s; its operation was terminated after {total}ms ({account})."
        ),
        None => format!(
            "the command did not finish within {seconds}s; its operation was terminated ({account})."
        ),
    }
}

#[cfg(test)]
mod elsewhere_count_tests {
    use super::{split_elsewhere, Caller};
    use serde_json::json;

    /// Item 3 (round 4): "elsewhere" counts the OTHER sessions' UNSETTLED OPERATIONS.
    ///
    /// It used to count live progress files - one per session - so four unsettled operations in one
    /// other session were announced as "node: 1 op elsewhere", and a settled operation went on being
    /// counted for as long as its file survived. A settled operation is running nowhere.
    #[test]
    fn a_settled_operation_is_not_counted_elsewhere() {
        let caller = Caller { session: "session-a".into(), node: false, owner: String::new() };
        let items = vec![
            json!({"operation_id":"op-1","session":"session-b","settled":false}),
            json!({"operation_id":"op-2","session":"session-b","settled":false}),
            json!({"operation_id":"op-3","session":"session-b","settled":false}),
            json!({"operation_id":"op-4","session":"session-b","settled":false}),
            json!({"operation_id":"op-5","session":"session-b","settled":true}),
            json!({"operation_id":"op-6","session":"session-a","settled":false}),
        ];
        let (mine, elsewhere) = split_elsewhere(&caller, &items);
        assert_eq!(elsewhere, 4, "four unsettled operations of ONE other session are four");
        assert_eq!(mine.len(), 1, "and the caller's own unsettled operation is its own");
        assert_eq!(mine[0]["operation_id"], json!("op-6"));
    }

    /// Item 4 (round 4): only SHORT control calls may take the reserved slots.
    ///
    /// Round 3 marked the read-MCP session `control=true` and it lives 3600 s, so it could hold both
    /// reserved slots for an hour and the "cancel the runaway" path had nothing left to run in. A long
    /// start is a workload, whatever it asks for.
    #[test]
    fn a_long_start_cannot_take_the_reserved_control_slots() {
        use super::reserve_refused;
        assert!(reserve_refused(false, 3600) == false, "a workload takes no reserve anyway");
        assert!(reserve_refused(true, 5) == false, "a short control call keeps the reserve");
        assert!(reserve_refused(true, wa_operation::CONTROL_MAX_SECONDS) == false, "the bound itself is short");
        assert!(reserve_refused(true, wa_operation::CONTROL_MAX_SECONDS + 1), "one second past it is a workload");
        assert!(reserve_refused(true, 3600), "the read-MCP session's 3600 s start is a workload");
    }

    /// A node-wide caller owns everything, and a settled row is still not running anywhere: the count
    /// stays a count of WORK, not of the caller's reach.
    ///
    /// Item 1 (round 5) moved the settled filter from the WHOLE answer to the count alone, so this row
    /// now owns BOTH: it reads back the one it ran - settled rows included - and still counts zero
    /// elsewhere, because a settled operation is running nowhere.
    #[test]
    fn a_node_wide_caller_still_counts_only_unsettled_work_elsewhere() {
        let caller = Caller { session: "".into(), node: true, owner: String::new() };
        let items = vec![
            json!({"operation_id":"op-1","session":"session-b","settled":false}),
            json!({"operation_id":"op-2","session":"session-b","settled":true}),
        ];
        let (mine, elsewhere) = split_elsewhere(&caller, &items);
        assert_eq!(mine.len(), 2, "a node-wide caller owns every row, settled or not");
        let ids: Vec<&str> = mine.iter().filter_map(|s| s["operation_id"].as_str()).collect();
        assert!(ids.contains(&"op-1") && ids.contains(&"op-2"), "both ids are listed: {ids:?}");
        assert_eq!(elsewhere, 0, "and nothing is elsewhere to it");
    }

    /// ITEM 1 (round 5): a caller's OWN SETTLED OPERATION STAYS IN ITS OWN LIST.
    ///
    /// Round 4's `split_elsewhere` skipped every settled row before it asked whose it was, so a session
    /// that ran a command which FAILED could not read the failure back: it vanished from `list` the
    /// instant it settled. The count is the only thing settlement narrows.
    #[test]
    fn the_callers_own_failed_operation_stays_in_its_list() {
        let caller = Caller { session: "session-a".into(), node: false, owner: String::new() };
        let items = vec![
            json!({"operation_id":"op-failed","session":"session-a","state":"failed","settled":true}),
            json!({"operation_id":"op-theirs-settled","session":"session-b","state":"failed","settled":true}),
            json!({"operation_id":"op-theirs-live","session":"session-b","state":"running","settled":false}),
        ];
        let (mine, elsewhere) = split_elsewhere(&caller, &items);
        assert_eq!(mine.len(), 1, "exactly the caller's own row is its list");
        assert_eq!(mine[0]["operation_id"], json!("op-failed"));
        assert_eq!(mine[0]["state"], json!("failed"), "and it still says how it failed");
        assert_eq!(elsewhere, 1, "another session's SETTLED row is not counted as running");
    }

    /// The Fleet View's incident line needs an id, and a settled operation row carries
    /// `operation_id` - never `id`. The incident read `entry.id`, so a real failure was announced as
    /// "operation ? settled as failed" (item 1, round 5).
    #[test]
    fn a_settled_operation_row_names_its_id_as_operation_id() {
        let caller = Caller { session: "session-a".into(), node: false, owner: String::new() };
        let items = vec![json!({"operation_id":"op-failed","session":"session-a","state":"failed",
            "settled":true,"finished_at":1750000000000u64})];
        let (mine, _) = split_elsewhere(&caller, &items);
        assert_eq!(mine[0]["operation_id"], json!("op-failed"));
        assert!(mine[0].get("id").is_none(), "the row has no bare `id` field to read instead");
    }

    /// ITEM 2 (round 5): a sessionless, ownerless caller owns a `worker:<n>` row ONLY when <n> is
    /// the node thread it is itself running on.
    ///
    /// Rounds 2-4 matched `worker:*`, so ONE sessionless script owned EVERY thread's foreground
    /// shell on a node where several scripts run at once. Narrowing it to the caller's own thread
    /// keeps the row usable - the same caller must cancel and read back what host.exec adopted -
    /// without handing it a sibling thread's work. Measured: the rows that depend on it run green
    /// (test-exec-timeout 39 checks, test-bash-long-command 10, this mission's row 132).
    #[test]
    fn a_sessionless_caller_owns_only_its_own_threads_worker_row() {
        let own = format!("worker:{}", crate::node::node_thread_id());
        let caller = Caller { session: String::new(), node: false, owner: String::new() };
        let mine = json!({"operation_id":"op-own","owner":own,"session":"","settled":false});
        assert!(caller.owns(&mine), "the caller's own thread's row is its own: {own}");
        let sibling = json!({"operation_id":"op-sibling","owner":"worker:424242","session":"","settled":false});
        assert!(!caller.owns(&sibling), "another node thread's row is NOT owned by an ownerless caller");
        let named = json!({"operation_id":"op-read-mcp","owner":"mcp-read-session","session":"","settled":false});
        assert!(!caller.owns(&named), "and neither is a row another NAMED owner started");
        let empty = json!({"operation_id":"op-none","owner":"","session":"","settled":false});
        assert!(caller.owns(&empty), "a row nobody named is the node tooling's own");
        let a_session = json!({"operation_id":"op-sess","owner":own,"session":"session-a","settled":false});
        assert!(!caller.owns(&a_session), "a session's row is that session's, whatever thread adopted it");
    }
}

#[cfg(test)]
mod deadline_note_tests {
    use super::deadline_note;
    use serde_json::json;

    // What the reader gets is the measurement, in the order the operation spends it.
    #[test]
    fn the_note_reports_the_measured_phases() {
        let state = json!({
            "elapsed_ms": 61005,
            "timing": {"setup_ms": 8712, "spawn_ms": 10, "execution_ms": 51182, "drain_cleanup_ms": 1000}
        });
        assert_eq!(
            deadline_note(60, &state),
            "the command did not finish within 60s; its operation was terminated after 61005ms \
             (setup 8712ms, spawn 10ms, executing 51182ms, cleanup 1000ms)."
        );
    }

    // The sentence this replaced was printed for *every* deadline and read onward as a
    // diagnosis. It must not come back in any form.
    #[test]
    fn the_note_never_names_a_cause() {
        let state = json!({"elapsed_ms": 300006, "timing": {"execution_ms": 299000}});
        let note = deadline_note(300, &state);
        assert!(!note.contains("busy session"), "{note}");
        assert!(!note.contains("independent route"), "{note}");
        assert!(note.contains("executing 299000ms"), "{note}");
    }

    // An operation killed before a phase was measured says what is known rather than inventing.
    #[test]
    fn a_missing_breakdown_is_stated_not_invented() {
        let state = json!({"elapsed_ms": 5000});
        assert_eq!(
            deadline_note(4, &state),
            "the command did not finish within 4s; its operation was terminated after 5000ms \
             (no phase breakdown was recorded)."
        );
    }
}

#[cfg(test)]
mod command_launch_tests {
    use super::{
        command_launch, command_line_overflow, stage_command_in, STAGED_COMMAND_LIMIT,
        WINDOWS_INLINE_COMMAND_BUDGET,
    };

    #[test]
    fn short_commands_stay_inline() {
        let launch = command_launch("bash", "-c", "echo short").expect("short command launches");
        assert!(launch.staged.is_none());
        assert_eq!(launch.args, vec!["-c".to_string(), "echo short".to_string()]);
    }

    // The measured trap: Git-Bash cuts a `-c` string at 8192 bytes, so a 10 KB command
    // must run from a staged file instead of being put on the command line.
    #[test]
    fn a_multi_kb_command_is_staged_instead_of_refused() {
        let command = format!("#{}\necho REACHED\n", "x".repeat(10_000));
        assert_eq!(command_line_overflow("bash", "-c", &command), cfg!(windows));
        let launch = command_launch("bash", "-c", &command).expect("a 10 KB command must launch");
        if cfg!(windows) {
            let path = launch.staged.as_ref().expect("over-long command must be staged");
            assert_eq!(std::fs::read_to_string(path).unwrap(), command, "staged bytes are exact");
            assert_eq!(launch.args, vec![path.to_string_lossy().into_owned()], "bash <file>");
            let _ = std::fs::remove_file(path);
        } else {
            assert!(launch.staged.is_none(), "no command-line limit to work around");
        }
    }

    #[test]
    fn staged_bytes_are_exact_and_private() {
        let dir = std::env::temp_dir().join(format!("wa-command-stage-{}", std::process::id()));
        let body = "echo 'aspas \" e $VAR'\r\necho segunda linha\n";
        let path = stage_command_in(&dir, body).expect("stage");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), body);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        }
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn absurd_scripts_are_still_refused_by_name() {
        let command = "x".repeat(STAGED_COMMAND_LIMIT + 1);
        let error = match command_launch("bash", "-c", &command) {
            Ok(_) => panic!("a 1 MiB command must refuse"),
            Err(error) => error,
        };
        assert!(error.contains("shell_command_too_long"), "{error}");
    }

    // `` and `"` escape to two units, so a quote-heavy command reaches the bound sooner.
    #[test]
    fn counts_quoting_overhead_towards_the_bound() {
        let command = "\"".repeat(WINDOWS_INLINE_COMMAND_BUDGET / 2 + 10);
        assert_eq!(command_line_overflow("bash", "-c", &command), cfg!(windows));
    }
}

/// No silent deadline. A caller that gives no `timeout_seconds` gets a default chosen by what the command
/// IS, and the receipt says so; an explicit timeout is used as given. Measured on wasm_the_first
/// (2026-11-10): a supervised build died at the 300 s command default because its caller passed nothing -
/// the deadline was real, applied, and never mentioned.
#[cfg(test)]
mod operation_deadline_tests {
    use super::{default_operation_timeout_seconds, operation_kind};
    use serde_json::json;

    #[test]
    fn the_default_follows_the_kind_of_work() {
        assert_eq!(default_operation_timeout_seconds("build"), 5400);
        assert_eq!(default_operation_timeout_seconds("test"), 3600);
        assert_eq!(default_operation_timeout_seconds("deploy"), 3600);
        assert_eq!(default_operation_timeout_seconds("command"), 300);
        assert_eq!(default_operation_timeout_seconds("something-else"), 300);
    }

    #[test]
    fn a_command_is_classified_from_what_it_runs() {
        assert_eq!(operation_kind(&json!({}), "cargo build --release --offline").unwrap(), "build");
        assert_eq!(operation_kind(&json!({}), "bash scripts/build-window.sh").unwrap(), "build");
        assert_eq!(operation_kind(&json!({}), "bash scripts/fast.sh").unwrap(), "test");
        assert_eq!(operation_kind(&json!({}), "cargo test --offline -p wa-host").unwrap(), "test");
        assert_eq!(operation_kind(&json!({}), "bash scripts/deploy.sh").unwrap(), "deploy");
        assert_eq!(operation_kind(&json!({}), "git status").unwrap(), "command");
        assert_eq!(operation_kind(&json!({}), "rm -rf /tmp/x").unwrap(), "command");
        // A name in the ARGUMENT list is not the work (measured 01/12, mission
        // main-health-fixture-and-home): the land fixture's own setup step, refused by the disk cap at
        // "fixture: exec bits failed (1)" because the chmod named scripts/publish-node-binaries.sh.
        assert_eq!(operation_kind(&json!({}),
            "chmod +x scripts/publish-node-binaries.sh scripts/publish-artifacts-branch.sh scripts/sign-release.sh scripts/publish-linux-channel.sh scripts/check-linux-channel-fresh.sh scripts/verify-fresh-install.sh").unwrap(), "command");
        assert_eq!(operation_kind(&json!({}), "chmod +x scripts/test-fast-skip-count.sh").unwrap(), "command");
        assert_eq!(operation_kind(&json!({}), "ls -l scripts/deploy.sh scripts/fast.sh").unwrap(), "command");
        assert_eq!(operation_kind(&json!({}), "cat scripts/build-window.sh").unwrap(), "command");
        assert_eq!(operation_kind(&json!({}), "git add -A && git commit -q -m base").unwrap(), "command");
        // ...and the positions that DO decide it, so the guard is narrowed and not gone.
        assert_eq!(operation_kind(&json!({}), "scripts/publish-node-binaries.sh --all").unwrap(), "build");
        assert_eq!(operation_kind(&json!({}), "bash scripts/test-fast-skip-count.sh").unwrap(), "test");
        assert_eq!(operation_kind(&json!({}), "WA_FAST_JOBS=4 bash scripts/fast.sh").unwrap(), "test");
        assert_eq!(operation_kind(&json!({}), "(cd rust && cargo build --release)").unwrap(), "build");
        assert_eq!(operation_kind(&json!({}), "sudo bash scripts/deploy.sh --yes").unwrap(), "deploy");
        assert_eq!(operation_kind(&json!({}), "for f in a b; do bash scripts/build-window.sh; done").unwrap(), "build");
        assert_eq!(operation_kind(&json!({}), "true 2>/dev/null && bash scripts/fast.sh --quick").unwrap(), "test");
    }

    #[test]
    fn an_explicit_kind_wins_and_a_wrong_one_is_refused() {
        assert_eq!(operation_kind(&json!({"kind": "build"}), "git status").unwrap(), "build");
        let error = operation_kind(&json!({"kind": "everything"}), "git status").unwrap_err();
        assert!(error.starts_with("operation_kind_unknown:everything"), "{error}");
        assert!(error.contains("expected one of command, build, test, deploy"), "{error}");
    }
}

/// Item 5 (19/11): the timeout notice is impossible to miss because a misspelled field is refused,
/// not silently given the default. Pinned here without spawning anything.
#[cfg(test)]
mod start_field_tests {
    use super::start_fields_refused;
    use serde_json::json;

    /// The measured case: `timeout_ms` is not `timeout_seconds`, and the caller must be told so by name.
    #[test]
    fn an_unknown_field_is_refused_by_name() {
        let error = start_fields_refused(&json!({"action":"start","command":"make","timeout_ms":60000}))
            .unwrap_err();
        assert!(error.starts_with("operation_unknown_field: timeout_ms"), "{error}");
        assert!(error.contains("nothing was launched"), "{error}");
        assert!(error.contains("timeout_seconds (1-86400)"), "the refusal names the field that sets it: {error}");
    }


/// Review r3 (A1): the allow-list must cover EVERY key start() reads, not the ones a reader remembered.
///
/// This does not restate the list - it PARSES the args[..] reads out of control()'s own source and
/// requires each to be listed. A field added to start() without START_FIELDS fails here by name, which
/// is exactly the drift that shipped \`vault_env\` and \`vault_approval\` missing while start() read both
/// (lua/core/mcp.lua sends them; every vault-backed MCP launch was refused operation_unknown_field).
#[test]
fn start_fields_cover_every_key_start_reads() {
    let source = include_str!("operations.rs");
    // The start() arm of control(): from its opening to the end of the match arm.
    let begin = source.find("        \"start\" => {").expect("the start arm");
    let end = source[begin..].find("\n        \"cancel\" => {").map(|i| begin + i).unwrap_or(source.len());
    let arm = &source[begin..end];
    // Every key read as args[..], args[..], or args.get(..) in that arm.
    let mut read: Vec<&str> = Vec::new();
    for marker in ["args[\"", "args.get(\""] {
        let mut from = 0;
        while let Some(at) = arm[from..].find(marker) {
            let key_at = from + at + marker.len();
            let room = arm.len() - key_at;
            let span = &arm[key_at..key_at + room.min(64)];
            if let Some(close) = span.find('\"') {
                let key = &span[..close];
                if !key.is_empty() && key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
                    read.push(key);
                }
            }
            from = key_at;
        }
    }
    read.sort_unstable();
    read.dedup();
    assert!(!read.is_empty(), "the parser must find the reads it is judging");
    // The list start_fields_refused() enforces, read out of the same source.
    let list_begin = source.find("const START_FIELDS: &[&str] = &[").expect("START_FIELDS");
    let list_end = source[list_begin..].find("];").map(|i| list_begin + i).expect("the list ends");
    let list_text = &source[list_begin..list_end];
    let missing: Vec<&&str> = read.iter().filter(|key| !list_text.contains(&format!("\"{key}\""))).collect();
    assert!(missing.is_empty(),
        "start() reads these keys but START_FIELDS does not list them (a launch that sends one is refused operation_unknown_field): {missing:?}");
}

    /// Every field a real start carries is accepted, including the ones the Lua layer and the
    /// code-mode pending layer stamp - a refusal here would break the callers it is meant to help.
    #[test]
    fn the_fields_real_callers_send_are_accepted() {
        assert!(start_fields_refused(&json!({"action":"start","command":"cargo build",
            "cwd":"/tmp","timeout_seconds":60,"background":true,"_launch_cwd":{"source":"node"},
            "owner":"session-1","session":"session-1","node_scope":false,"tool":"bash"})).is_ok());
        assert!(start_fields_refused(&json!({"action":"start","program":"/bin/echo","args":["hi"]})).is_ok());
        assert!(start_fields_refused(&json!({"action":"start","command":"sleep 1","wait_for":"settled",
            "scope":"node","output":true,"max_bytes":4096})).is_ok());
        assert!(start_fields_refused(&json!({})).is_ok(), "a non-object is not a start to judge");
    }

    /// Several unknown fields are all named, in a stable order, so the caller fixes them in one edit.
    #[test]
    fn every_unknown_field_is_named() {
        let error = start_fields_refused(&json!({"zebra":1,"command":"x","alpha":2})).unwrap_err();
        assert!(error.contains("alpha, zebra"), "{error}");
        assert!(!error.contains("command,"), "a known field is not named: {error}");
    }
}

/// The vault slot's retry rule, without a vault: what a launch does the second time an open failed.
#[cfg(test)]
mod vault_cache_tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn a_failed_open_is_tried_again_on_the_next_call() {
        let slot: std::sync::Mutex<Option<u8>> = std::sync::Mutex::new(None);
        let attempts = AtomicUsize::new(0);
        // The first launch: the vault does not open (the keystore is not there yet).
        let open_failing = || { attempts.fetch_add(1, Ordering::SeqCst); None };
        assert!(!ensure_cached(&slot, open_failing), "the launch is told there is no vault");
        assert_eq!(attempts.load(Ordering::SeqCst), 1);
        // The second launch: it opens now. The failure was NOT remembered, which is the whole fix.
        let open_working = || { attempts.fetch_add(1, Ordering::SeqCst); Some(7u8) };
        assert!(ensure_cached(&slot, open_working), "the next launch opens the vault, no restart needed");
        assert_eq!(attempts.load(Ordering::SeqCst), 2);
        assert_eq!(*slot.lock().unwrap(), Some(7));
    }

    #[test]
    fn a_vault_that_opened_is_not_reopened_on_every_launch() {
        let slot: std::sync::Mutex<Option<u8>> = std::sync::Mutex::new(Some(1));
        let attempts = AtomicUsize::new(0);
        let open = || { attempts.fetch_add(1, Ordering::SeqCst); Some(2u8) };
        assert!(ensure_cached(&slot, open));
        assert!(ensure_cached(&slot, open));
        assert_eq!(attempts.load(Ordering::SeqCst), 0, "an open vault is reused, never reopened");
        assert_eq!(*slot.lock().unwrap(), Some(1), "and the second opener never runs");
    }

    // The launch path itself, not a helper beside it: `vault_value` opens the slot through
    // `ensure_cached`, so a failure is retried on the next launch and an open vault is reused.
    #[test]
    fn the_launch_path_opens_the_vault_through_the_one_retry_rule() {
        let slot: std::sync::Mutex<Option<u8>> = std::sync::Mutex::new(None);
        let attempts = AtomicUsize::new(0);
        let missing = super::vault_value_with(&slot,
            || { attempts.fetch_add(1, Ordering::SeqCst); None }, |value: &u8| Ok(value.to_string()));
        assert!(missing.unwrap_err().starts_with("vault_unavailable"), "a launch with no vault says so");
        assert_eq!(attempts.load(Ordering::SeqCst), 1);
        let opened = super::vault_value_with(&slot,
            || { attempts.fetch_add(1, Ordering::SeqCst); Some(7u8) }, |value: &u8| Ok(format!("v{value}")));
        assert_eq!(opened.unwrap(), "v7", "the next launch opens the vault: no restart needed");
        assert_eq!(attempts.load(Ordering::SeqCst), 2);
        let reused = super::vault_value_with(&slot,
            || { attempts.fetch_add(1, Ordering::SeqCst); Some(9u8) }, |value: &u8| Ok(value.to_string()));
        assert_eq!(reused.unwrap(), "7", "an open vault is reused, never reopened");
        assert_eq!(attempts.load(Ordering::SeqCst), 2);
    }
}

/// The approval a connector that names a vault entry carries (docs/VAULT.md): the digest covers the
/// program, the arguments, every script file the connector runs, and the environment names it asks for.
/// These are the adversarial directions the review named: a script edited after the approval, changed
/// arguments, a launch running a script the approval does not name, and a missing approval.
#[cfg(test)]
mod promotion_says_so {
    use super::*;
    use crate::node::shell_config;

    fn scratch_home_or_refuse() -> std::path::PathBuf {
        let home = std::path::PathBuf::from(std::env::var("HOME").unwrap_or_default());
        let text = home.to_string_lossy().to_string();
        let scratch = text.contains("tmp") || text.contains("temp") || text.contains("scratch")
            || text.contains("TMP");
        let real = text.ends_with("/.wasm-agent");
        assert!(scratch && !real,
            "refusing to run: this test starts real operations, so HOME must be a scratch or temp \
             directory and never the node's own ~/.wasm-agent (got {text})");
        home
    }

    #[test]
    fn a_promoted_shell_says_in_the_same_result_that_it_moved_to_the_background() {
        let _home = scratch_home_or_refuse();
        let shell = shell_config();
        // The shell prints, leaves a live descendant behind, and EXITS: that is the promotion.
        let result = super::foreground(
            &shell.0, &shell.1,
            "echo first-line; (sleep 3; echo later) & exit 0",
            "", 60, &serde_json::json!({"tool": "bash"}), None,
        ).expect("the foreground path answers");
        let id = result["operation_id"].as_str().expect("operation id").to_string();
        assert_eq!(result["promoted"], serde_json::json!(true),
            "the fixture must actually promote, or this test proves nothing: {result}");
        assert_eq!(result["moved_to_background"], serde_json::json!(true),
            "the result carries the fact in its own field: {result}");
        let note = result["moved_to_background_note"].as_str().unwrap_or("");
        assert!(note.starts_with("moved to the background after "),
            "the sentence names the move: {note}");
        assert!(note.contains(&format!("operation {id}, wait(\"{id}\")")),
            "and the CALL that waits for it, spelled, in the same sentence: {note}");
        assert!(note.contains("more may follow"),
            "and that the output is not complete: {note}");
        assert!(result["moved_to_background_after_ms"].is_u64(),
            "the seconds it happened at are measured, not guessed: {result}");
        assert!(result["stdout"].as_str().unwrap_or("").contains("first-line"),
            "and the output so far travels with the sentence: {result}");
        // Stop this test's own work: cancel reaches the adopted tree, and a test that left a `sleep` behind
        // would hold the node's next run.
        let _ = super::control("cancel", &serde_json::json!({"id": id, "session": ""}), &shell);
        let stopped = super::control("wait", &serde_json::json!({"id": id, "wait_ms": 10000, "session": ""}), &shell)
            .unwrap_or(serde_json::json!({}));
        assert_eq!(stopped["settled"], serde_json::json!(true),
            "the cancelled promotion settled, so nothing of this test is left running: {stopped}");
    }
}
