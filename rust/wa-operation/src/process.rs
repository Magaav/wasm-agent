//! Nonblocking output and process containment. No reader threads, read_to_end, or unbounded wait.
use crate::Spec;
use std::io;
/// The niceness an operation's command runs at (18/11, item 1.6): one step below the node's own, so a
/// long build, a test suite or a promoted background call cannot starve the session that is waiting on
/// it. It is a niceness, so raising it never needs privilege and an idle node still runs the command at
/// full speed - the command only yields when something else wants the CPU. WASM_AGENT_OPERATION_NICE
/// overrides it; 0 keeps the inherited priority.
#[cfg(unix)]
pub fn operation_nice() -> i32 {
    std::env::var("WASM_AGENT_OPERATION_NICE")
        .ok()
        .and_then(|value| value.trim().parse::<i32>().ok())
        .map(|nice| nice.clamp(0, 19))
        .unwrap_or(10)
}
/// HOW A STOPPED COMMAND IS ENDED (week 1, "Esc stops what it started").
///
/// A stop is not the same act as a refusal: the reader pressed Esc on a command that may be halfway
/// through writing a file, and SIGKILL gives that command no chance to put anything down. So a stop asks
/// first - SIGTERM to the whole process group - and gives the group this long to go, then KILLs what is
/// left. Short on purpose: a person who pressed Esc is entitled to the machine back, and the row that
/// measures this product promises a usable prompt inside 300 ms, with the work gone behind it.
pub const STOP_GRACE_MS: u64 = 250;

/// How long a stop watches for survivors right after the KILL (see `Process::stop`).
///
/// Named rather than written where it is used, because it is not only the stop's own business: it is
/// the second half of what a stopped operation spends before it can settle, so the waiter's alarm is
/// derived from it as well (rust/wa-operation/src/lib.rs, SETTLE_AFTER_DEADLINE_MS).
pub const SURVIVOR_LOOK_MS: u64 = 100;

/// What a stop did, in the words the operation's own record carries back to the caller.
pub struct Stopped {
    /// "TERM" when the group went on the polite signal, "KILL" when the grace ran out first, and "NONE"
    /// when the group was already gone when the stop was asked for.
    pub signal: &'static str,
    /// The grace the group was given between TERM and KILL, in milliseconds.
    pub grace_ms: u64,
    /// Whether the group was STILL non-empty when the grace expired, so the KILL was needed.
    pub needed_kill: bool,
    /// Whether the group was still non-empty shortly after the KILL. Something that escaped the group,
    /// sits in the kernel, or is a zombie nobody has reaped yet answers true here: the record then says
    /// a process was still listed rather than claiming a clean kill it did not see.
    pub survivors: bool,
}

#[cfg(windows)]
#[path = "windows.rs"]
mod platform;
#[cfg(windows)]
pub use platform::Process;

/// The bytes of a child's standard input, as a file the child inherits and this process unlinks at once.
///
/// A pipe would be the obvious carrier and is the wrong one here: the supervisor has no writer thread by
/// design, and `write_all` into a pipe blocks as soon as the text outgrows the pipe buffer (64 KiB on Linux)
/// while the child is not reading yet - a background command that never reads stdin would wedge the manager.
/// A file has no such state: the child reads the bytes and then EOF, exactly as a shell heredoc does.
#[cfg(unix)]
fn stdin_file(text: &str) -> io::Result<std::fs::File> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.as_nanos()).unwrap_or(0);
    let path = std::env::temp_dir().join(format!("wa-stdin-{}-{}", std::process::id(), stamp));
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?;
    file.write_all(text.as_bytes())?;
    file.flush()?;
    drop(file);
    let read = std::fs::File::open(&path)?;
    // Unlinked while the descriptor is open: safe on unix, and no crash leaves the text under TMPDIR.
    let _ = std::fs::remove_file(&path);
    Ok(read)
}

#[cfg(unix)]
pub struct Process {
    child: std::process::Child,
    pub stdout: Option<std::process::ChildStdout>,
    pub stderr: Option<std::process::ChildStderr>,
    group: i32,
    terminated: bool,
}
#[cfg(unix)]
impl Process {
    pub fn owned_id(&self)->Option<u32>{Some(self.child.id())}
    pub fn spawn(spec: &Spec, #[cfg(target_os="linux")] receiver: Option<std::os::unix::net::UnixDatagram>) -> io::Result<Self> {
        use std::os::unix::{io::AsRawFd, process::CommandExt};
        use std::process::{Command, Stdio};
        let mut command = Command::new(&spec.program);
        command
            .args(&spec.args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        // `stdin` is the caller's text or, as before this field existed, the null device.
        command.stdin(match spec.stdin.as_deref() {
            Some(text) => Stdio::from(stdin_file(text)?),
            None => Stdio::null(),
        });
        if !spec.cwd.is_empty() {
            command.current_dir(&spec.cwd);
        }
        // The node's own provider/admin secrets never reach a tool child (see `crate::DENY_ENV`). Removed
        // BEFORE `spec.env` is applied, so a tool that was explicitly granted a name still gets it.
        crate::scrub_inherited_env(&mut command);
        for (k, v) in &spec.env {
            command.env(k, v);
        }
        // THE SESSION THAT ASKED, EXPORTED (factory-boring item 10, measured 14/12): `wa factory land` run from
        // a managed operation answered "session unknown" - the lineage reader (scripts/lib/lane-guard.mjs
        // callerSession) found no operation record close enough to the shell's start. The shell now carries the
        // id of the session that asked for it; a sessionless operation carries none, never its parent's.
        match crate::operation_session_env(spec) {
            Some(session) => { command.env(crate::OPERATION_SESSION_ENV, session); }
            None => { command.env_remove(crate::OPERATION_SESSION_ENV); }
        }
        // Low CPU priority for the command (see operation_nice), and ONLY for a backgrounded one
        // (18/11 round 2, finding 9): a call the caller is actively awaiting keeps the node's own
        // priority, so a foreground build runs as fast as the node can run it. Best effort on purpose:
        // an environment that refuses the call leaves the command at the node's own priority.
        let nice = if spec.background { operation_nice() } else { 0 };
        // NO CONTROLLING TERMINAL (14/12, `!sudo` froze the TUI). The command leads a session of its own:
        // a new process group as before (`process_group(0)`, which a stop signals as a whole), and no tty.
        // With the chat's tty still the command's, `sudo`, `ssh` or a git credential prompt opened
        // /dev/tty from a background process group, was stopped by SIGTTOU/SIGTTIN (state T), and the
        // call waited for a process that could never go on until the exec timeout. Without a tty the same
        // prompt fails at once with its own words ("sudo: a terminal is required ..."). A command that
        // needs the reader's terminal is run by the CLI's `!` mode, which hands the terminal over
        // (`host.terminal_run`). setsid() cannot fail here: a freshly forked child leads no group yet.
        #[cfg(target_os="linux")]
        if let Some(socket) = receiver.as_ref() {
            use std::os::fd::AsRawFd;
            let fd = socket.as_raw_fd();
            if fd < 3 { return Err(io::Error::other("surface_invalid_fd")); }
            command.env("WA_SURFACE_FD", fd.to_string());
            // Clear CLOEXEC only after fork, never in the multithreaded supervisor.
            unsafe {
                command.pre_exec(move || {
                    if libc::fcntl(fd, libc::F_SETFD, 0) < 0 { return Err(io::Error::last_os_error()); }
                    Ok(())
                });
            }
        }
        unsafe {
            command.pre_exec(move || {
                if libc::setsid() < 0 { return Err(io::Error::last_os_error()); }
                if nice > 0 { libc::setpriority(libc::PRIO_PROCESS, 0, nice); }
                Ok(())
            });
        }
        let mut child = command.spawn()?;
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        let result = Self {
            group: child.id() as i32,
            terminated: false,
            child,
            stdout,
            stderr,
        };
        for fd in [
            result.stdout.as_ref().unwrap().as_raw_fd(),
            result.stderr.as_ref().unwrap().as_raw_fd(),
        ] {
            let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
            if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0
            {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(result)
    }
    pub fn code(&mut self) -> io::Result<Option<i32>> {
        Ok(self.child.try_wait()?.map(|s| s.code().unwrap_or(-1)))
    }
    pub fn terminate(&mut self) -> io::Result<()> {
        // Do not signal a numeric PGID again after successful cleanup: after reaping,
        // that number may be recycled while evidence is being persisted.
        if self.terminated {
            return Ok(());
        }
        if unsafe { libc::kill(-self.group, libc::SIGKILL) } < 0 {
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(libc::ESRCH) {
                return Err(error);
            }
        }
        self.terminated = true;
        Ok(())
    }
    /// END A COMMAND A PERSON STOPPED: TERM to the whole process group, then KILL after the stated
    /// grace (STOP_GRACE_MS), and what it took, for the record.
    ///
    /// The group is spawned as its own process group (process_group(0) in spawn), so ONE signal reaches
    /// the shell AND everything it started - the sleep 30 behind a stopped command, a build's children -
    /// which is the defect this exists for: before it, a stop ended the prompt and left the work running
    /// to its own end.
    ///
    /// The direct child is reaped while the grace runs, because an unreaped child is still a member of
    /// the group and kill(-pgid, 0) would keep saying "alive" about a corpse: without the reap the grace
    /// would always run out and every stop would be reported as needing the kill.
    pub fn stop(&mut self) -> io::Result<Stopped> {
        let grace = std::time::Duration::from_millis(STOP_GRACE_MS);
        let gone = Stopped { signal: "NONE", grace_ms: STOP_GRACE_MS, needed_kill: false, survivors: false };
        // Do not signal a numeric PGID again after successful cleanup: after reaping, that number may be
        // recycled while evidence is being persisted.
        if self.terminated {
            return Ok(gone);
        }
        match unsafe { libc::kill(-self.group, libc::SIGTERM) } {
            0 => {}
            _ => {
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(libc::ESRCH) {
                    return Err(error);
                }
                self.terminated = true;
                return Ok(gone);
            }
        }
        let started = std::time::Instant::now();
        while started.elapsed() < grace {
            let _ = self.child.try_wait();
            if !self.descendants()? {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        let _ = self.child.try_wait();
        let needed_kill = self.descendants()?;
        if needed_kill && unsafe { libc::kill(-self.group, libc::SIGKILL) } < 0 {
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(libc::ESRCH) {
                return Err(error);
            }
        }
        self.terminated = true;
        let mut survivors = false;
        if needed_kill {
            // 100 ms is enough for a reparented zombie to be reaped on a healthy node, and short enough
            // that a truthful "still there" costs the stop nothing worth measuring.
            let killed_at = std::time::Instant::now();
            survivors = true;
            while killed_at.elapsed() < std::time::Duration::from_millis(SURVIVOR_LOOK_MS) {
                let _ = self.child.try_wait();
                survivors = self.descendants()?;
                if !survivors {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
        }
        Ok(Stopped {
            signal: if needed_kill { "KILL" } else { "TERM" },
            grace_ms: STOP_GRACE_MS,
            needed_kill,
            survivors,
        })
    }
    pub fn descendants(&self) -> io::Result<bool> {
        let rc = unsafe { libc::kill(-self.group, 0) };
        if rc == 0 {
            return Ok(true);
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::ESRCH) {
            Ok(false)
        } else {
            Err(error)
        }
    }
    pub fn cleanup_auxiliaries(&mut self) -> io::Result<()> { Ok(()) }
    pub fn auxiliary_cleanup(&self) -> &[String] { &[] }
    pub fn containment() -> &'static str {
        "posix_process_group"
    }
    /// Lower a RUNNING operation's CPU priority, after the fact (18/11 round 3, item 5).
    ///
    /// A call that has gone pending is work nobody is waiting for any more, and that is the only fact
    /// that should put it one step below the node. The command is its own process group (spawn sets
    /// process_group(0)), so ONE PRIO_PGRP call covers the shell and everything it started. Best
    /// effort in the sense that matters: a group that has already exited is not an error about the
    /// work, and a node that refuses the call keeps the priority it had - the caller records that.
    pub fn demote(pid: u32) -> io::Result<()> {
        let nice = operation_nice();
        if nice <= 0 {
            return Ok(());
        }
        if unsafe { libc::setpriority(libc::PRIO_PGRP, pid, nice) } < 0 {
            let error = io::Error::last_os_error();
            if error.raw_os_error() == Some(libc::ESRCH) {
                return Ok(());
            }
            return Err(error);
        }
        // The leader itself, in case it is already a session of its own.
        unsafe {
            libc::setpriority(libc::PRIO_PROCESS, pid, nice);
        }
        Ok(())
    }
    /// The priority name the record carries after a demote (see priority()).
    pub fn demoted_priority() -> String {
        Self::priority(true)
    }
    /// What the operation's own record says about the CPU priority it runs at: the node's own for a
    /// call somebody waits for, one step lower for a backgrounded one.
    pub fn priority(background: bool) -> String {
        match if background { operation_nice() } else { 0 } {
            0 => "default".to_string(),
            nice => format!("nice+{nice}"),
        }
    }
    pub fn read(&mut self, stderr: bool, buffer: &mut [u8]) -> io::Result<Option<usize>> {
        use std::io::Read;
        let result = if stderr {
            match self.stderr.as_mut() {
                Some(p) => p.read(buffer),
                None => return Ok(Some(0)),
            }
        } else {
            match self.stdout.as_mut() {
                Some(p) => p.read(buffer),
                None => return Ok(Some(0)),
            }
        };
        match result {
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => Ok(None),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => Ok(None),
            other => other.map(Some),
        }
    }
}
#[cfg(unix)]
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.terminate();
        // Never block the supervisor on reaping. Normally code() already reaped it.
        let _ = self.child.try_wait();
    }
}
