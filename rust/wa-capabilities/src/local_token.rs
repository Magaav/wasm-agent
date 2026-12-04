//! The node's local token: one random value per boot that a same-machine client presents to be the master.
//!
//! WHAT IT IS. `serve::run` writes it right after the port is bound and before any service starts, to
//! `<state_root>/run/local-token-<port>` (the directory 0700, the file 0600, written to an exclusive temp file
//! and renamed into place). It is 64 lowercase hex characters from `ring`'s `SystemRandom`, lowercase because
//! the request parser lowercases a header line before it reads `x-wa-session`. A request that presents it in
//! `X-WA-Session` reaches Lua as `""`, the master path that already exists; the comparison is constant time.
//! Every boot writes a new one, and a clean exit (a return, `exit`, SIGTERM, SIGINT, SIGHUP) removes the file on
//! unix; a signal the node inherited as ignored (nohup, setsid) stays ignored and does not remove it. On Windows
//! a clean exit leaves the file behind; that is harmless, because the next boot rotates the token and a stale
//! file names a value no live process accepts.
//!
//! WHERE IT NEVER GOES. Not into any environment variable (the node's own or a child's), and not into a log:
//! the log names the PATH only. It lives in this process's memory and in that one file.
//!
//! WHAT IT CLOSES AND WHAT IT DOES NOT (the record for the series this begins). Once every client sends it and
//! the node stops treating a missing credential as the master, a caller has to be able to READ that file:
//! another uid on the machine cannot, a listener on a wide bind does not hand the master to whoever reaches it,
//! `/login` no longer mints the master for anyone who asks, and a route with no check of its own sits behind
//! it. It does NOT confine anything running as this node's own user: a same-uid process - including a tool
//! child the agent starts - can read the file and present it. "The agent's shell is confined" is not a claim
//! this makes; that needs a separate restriction on exec children.
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

static TOKEN: OnceLock<String> = OnceLock::new();
static TOKEN_PATH: OnceLock<PathBuf> = OnceLock::new();

/// Where the token of the node on `port` lives under this process's state root.
pub fn token_path(port: u16) -> PathBuf {
    wa_host_support::paths::state_root().join("run").join(format!("local-token-{port}"))
}

/// 64 lowercase hex characters from the system's CSPRNG.
fn generate() -> Result<String, String> {
    use ring::rand::SecureRandom;
    let mut bytes = [0u8; 32];
    ring::rand::SystemRandom::new().fill(&mut bytes).map_err(|_| "the system random source failed".to_string())?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

/// Write `token` to `path`: the parent directory is made (and kept) 0700, the token goes into a temp file
/// opened with O_EXCL and mode 0600, and a rename puts it in place, so no reader ever sees a partial file or a
/// file with a wider mode.
fn write_token(path: &Path, token: &str) -> Result<(), String> {
    use std::io::Write;
    let dir = path.parent().ok_or_else(|| format!("{} has no parent directory", path.display()))?;
    if let Some(root) = dir.parent() { wa_host_support::paths::private_dir(root); }
    std::fs::create_dir_all(dir).map_err(|error| format!("mkdir {}: {error}", dir.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|error| format!("chmod 0700 {}: {error}", dir.display()))?;
    }
    let name = path.file_name().and_then(|name| name.to_str()).unwrap_or("local-token");
    let temp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
    // A temp file left by a dead process with this pid is ours to replace; O_EXCL below still refuses a race.
    let _ = std::fs::remove_file(&temp);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&temp).map_err(|error| format!("create {}: {error}", temp.display()))?;
    let written = file.write_all(format!("{token}\n").as_bytes()).and_then(|_| file.sync_all());
    drop(file);
    if let Err(error) = written {
        let _ = std::fs::remove_file(&temp);
        return Err(format!("write {}: {error}", temp.display()));
    }
    std::fs::rename(&temp, path).map_err(|error| {
        let _ = std::fs::remove_file(&temp);
        format!("rename into {}: {error}", path.display())
    })
}

/// Make this boot's token for the node on `port` and write its file. Called once, after the bind. The answer
/// is the file's path (never the token).
pub fn install(port: u16) -> Result<PathBuf, String> {
    if TOKEN.get().is_some() { return Err("the local token is already installed in this process".to_string()); }
    let token = generate()?;
    let path = token_path(port);
    write_token(&path, &token)?;
    let _ = TOKEN.set(token);
    let _ = TOKEN_PATH.set(path.clone());
    #[cfg(unix)]
    unix_cleanup::arm(&path);
    Ok(path)
}

/// Constant-time equality: every byte is compared whatever the earlier ones were. The length is not secret
/// (it is always 64), so a length mismatch answers at once.
fn equal(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() { return false; }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) { diff |= x ^ y; }
    std::hint::black_box(diff) == 0
}

/// Does `presented` equal this boot's token? False when no token was installed.
pub fn matches(presented: &str) -> bool {
    match TOKEN.get() {
        Some(token) if !presented.is_empty() => equal(presented.as_bytes(), token.as_bytes()),
        _ => false,
    }
}

/// The credential a request carries, as Lua sees it: this boot's token becomes `""` (the master path);
/// anything else passes unchanged.
pub fn credential_for_lua(presented: String) -> String {
    if matches(&presented) { String::new() } else { presented }
}

/// Remove this boot's file, if it is still this boot's (another boot's file is left alone).
pub fn remove() {
    let (Some(path), Some(token)) = (TOKEN_PATH.get(), TOKEN.get()) else { return };
    if let Ok(text) = std::fs::read_to_string(path) {
        if equal(text.trim().as_bytes(), token.as_bytes()) { let _ = std::fs::remove_file(path); }
    }
}

/// Removal on a clean exit: `atexit` covers a return from `main` and every `std::process::exit`; the signal
/// handler covers SIGTERM/SIGINT/SIGHUP, unlinks (async-signal-safe), restores the default action and raises
/// the same signal again, so the process still dies exactly the way it would have without the handler. It is
/// installed only where the inherited disposition is the default: a signal the parent ignored stays ignored.
#[cfg(unix)]
mod unix_cleanup {
    use std::os::unix::ffi::OsStrExt;
    use std::sync::atomic::{AtomicPtr, Ordering};

    static PATH: AtomicPtr<libc::c_char> = AtomicPtr::new(std::ptr::null_mut());

    extern "C" fn at_exit() { super::remove(); }

    extern "C" fn on_signal(signal: libc::c_int) {
        let path = PATH.load(Ordering::SeqCst);
        unsafe {
            if !path.is_null() { libc::unlink(path); }
            libc::signal(signal, libc::SIG_DFL);
            libc::raise(signal);
        }
    }

    pub(super) fn arm(path: &std::path::Path) {
        let Ok(c_path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else { return };
        PATH.store(c_path.into_raw(), Ordering::SeqCst);
        unsafe {
            libc::atexit(at_exit);
            let handler = on_signal as extern "C" fn(libc::c_int) as libc::sighandler_t;
            for signal in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
                // ONLY OVER THE DEFAULT ACTION. A node started under nohup/setsid (or any parent that set a signal
                // to SIG_IGN) survives that signal today; a handler here would unlink, reset to the default and
                // re-raise, and so kill it. An inherited ignore, or a handler someone else installed, is left alone.
                let mut current: libc::sigaction = std::mem::zeroed();
                if libc::sigaction(signal, std::ptr::null(), &mut current) != 0 { continue; }
                if current.sa_flags & libc::SA_SIGINFO != 0 || current.sa_sigaction != libc::SIG_DFL { continue; }
                let mut action: libc::sigaction = std::mem::zeroed();
                action.sa_sigaction = handler;
                action.sa_flags = libc::SA_RESTART;
                libc::sigemptyset(&mut action.sa_mask);
                libc::sigaction(signal, &action, std::ptr::null_mut());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn generated_tokens_are_64_lowercase_hex_and_differ() {
        let a = super::generate().unwrap();
        let b = super::generate().unwrap();
        assert_eq!(a.len(), 64);
        assert!(a.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)));
        assert_ne!(a, b);
    }

    #[test]
    fn equal_is_exact() {
        assert!(super::equal(b"abc", b"abc"));
        assert!(!super::equal(b"abc", b"abd"));
        assert!(!super::equal(b"abc", b"ab"));
        assert!(!super::matches(""));
    }

    #[cfg(unix)]
    #[test]
    fn the_file_is_0600_in_a_0700_dir() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state").join("run").join("local-token-1");
        super::write_token(&path, "00ff").unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "00ff\n");
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(path.parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);
        // A second boot replaces it in place.
        super::write_token(&path, "11ee").unwrap();
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "11ee\n");
    }
}
