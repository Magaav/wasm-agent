//! The node's own tty: the funnel every screen byte goes through, the hold the launch animation keeps
//! it in, and raw mode.
//!
//! MOVED OUT OF `wa-term` in the last slice of `wa-term-own-program`. It is I/O, not display: the
//! drawing lives in the terminal program (`rust/wa-term/src/bin/wa-term.rs`) and answers frames, and
//! this module is what puts a frame on the operator's screen. Keeping it here is what lets the node
//! stop linking the drawing crate without carrying a second tty writer.
//!
//! The bytes are unchanged from the code it replaced (`wa_term::terminal_editor::{write, write_now,
//! hold, release, try_raw}`), and so is the order they go out in: the hold is one flag on the one
//! funnel, and the raw mode restores the terminal AND the stderr it diverted when it drops.
use std::io::{self, IsTerminal, Write};
use std::sync::Mutex;

static OUTPUT: Mutex<()> = Mutex::new(());

/// While the opening owns the screen, every write is KEPT instead of drawn: the animation is on the
/// alternate screen, and a frame of the chat written into it would land on top of the rain. `hold`
/// starts keeping them and `release` hands back exactly what was kept, in order.
///
/// The hold lives here because this function is the one funnel every console write goes through - the
/// view's `terminal_write`, the transcript's frames, the ticker and the editor's own rows - so one
/// flag covers them all.
static HELD: Mutex<Option<String>> = Mutex::new(None);

pub fn hold() { *HELD.lock().unwrap_or_else(|e| e.into_inner()) = Some(String::new()); }

/// Stop keeping writes, answering what was kept (empty when nothing was).
pub fn release() -> String {
    HELD.lock().unwrap_or_else(|e| e.into_inner()).take().unwrap_or_default()
}

pub fn write(text: &str) -> io::Result<()> {
    {
        let mut held = HELD.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(buffer) = held.as_mut() {
            buffer.push_str(text);
            return Ok(());
        }
    }
    write_now(text)
}

/// The same funnel with the hold ignored: the opening's own frames, and the writes that give the
/// screen back at the very end of it.
pub fn write_now(text: &str) -> io::Result<()> {
    if text.is_empty() { return Ok(()); }
    // ONLY A TERMINAL IS SYNCHRONIZED. A piped `wa chat` (a worker, a script, `printf hi | wa chat --once`)
    // writes plain lines to whoever reads them, and an escape in front of its first line is a changed
    // answer, not a smoother frame: wrapping a pipe turned scripts/test-piped-start.mjs red and the
    // landing was reverted (2d209b2a5, 13/12). The bytes into a pipe are exactly what they were before.
    let framed = frame_output(text, io::stdout().is_terminal(), cfg!(windows));
    let _guard = OUTPUT.lock().unwrap_or_else(|e| e.into_inner());
    let mut out = io::stdout().lock();
    out.write_all(framed.as_bytes())?;
    out.flush()
}

fn frame_output(text: &str, terminal: bool, windows: bool) -> String {
    if !terminal { return text.to_string(); }
    // A Windows console can be a tty with VT processing off (cooked input).
    // Don't inject DEC 2026 there or forward a pair from the Lua view.
    if windows { return without_sync(text); }
    synchronized(text)
}

fn without_sync(text: &str) -> String {
    if text.contains("\x1b[?2026") { text.replace(SYNC_START, "").replace(SYNC_END, "") } else { text.to_string() }
}

/// DEC private mode 2026, synchronized output: between `SYNC_START` and `SYNC_END` the terminal holds
/// what it is given and paints it as ONE update. Every write that reaches the screen goes out through
/// `write_now`, so wrapping it here is what makes each frame complete when it is shown - a frame that
/// rewrites the transcript, the box and the footer can no longer be painted half old, half new (the
/// "quick broken frame" after Enter, mission console-stream phase 1). A terminal that does not know the
/// mode ignores both sequences.
///
/// A write that already carries its own pair (the Lua plain layout, `cli_view.lua` SYNC_START) is
/// unwrapped first: an inner `SYNC_END` would end the update early and let the rest paint unsynchronized.
pub const SYNC_START: &str = "\x1b[?2026h";
pub const SYNC_END: &str = "\x1b[?2026l";

pub fn synchronized(text: &str) -> String {
    let body = without_sync(text);
    let mut out = String::with_capacity(body.len() + SYNC_START.len() + SYNC_END.len());
    out.push_str(SYNC_START);
    out.push_str(&body);
    out.push_str(SYNC_END);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_console_omits_sync_controls_and_pipes_are_unchanged() {
        assert_eq!(frame_output("welcome", true, true), "welcome");
        let body = "\x1b[2Jwelcome";
        let frame = format!("{SYNC_START}{body}{SYNC_END}");
        assert_eq!(frame_output(&frame, true, true), body);
        assert_eq!(frame_output(&frame, false, true), frame);
        assert_eq!(frame_output(&frame, true, false), frame);
    }

    #[test]
    fn every_write_is_one_synchronized_update() {
        let frame = "\x1b[1;1H\x1b[2Ka row\x1b[2;1H\x1b[2Kthe box";
        let out = synchronized(frame);
        assert!(out.starts_with(SYNC_START) && out.ends_with(SYNC_END), "{out:?}");
        assert_eq!(out.matches(SYNC_START).count(), 1);
        assert_eq!(out.matches(SYNC_END).count(), 1);
        assert_eq!(&out[SYNC_START.len()..out.len() - SYNC_END.len()], frame, "the frame itself is unchanged");
    }

    #[test]
    fn a_write_that_brings_its_own_pair_is_wrapped_once() {
        // write_at_editor puts \x1b[?25l before the Lua view's own pair and the cursor after it: the
        // inner end must not close the update before the cursor row is in it.
        let lua = format!("\x1b[?25l{SYNC_START}rows{SYNC_END}\x1b[5;3H\x1b[?25h");
        let out = synchronized(&lua);
        assert_eq!(out.matches(SYNC_START).count(), 1, "{out:?}");
        assert_eq!(out.matches(SYNC_END).count(), 1, "{out:?}");
        assert!(out.ends_with(&format!("\x1b[?25h{SYNC_END}")), "{out:?}");
    }
}

#[cfg(unix)]
pub struct RawMode(libc::termios, Option<libc::c_int>);
#[cfg(unix)]
pub fn try_raw() -> Option<RawMode> {
    // A redirected stdin is a line stream, not a terminal: do not change it.
    let mut old = unsafe { std::mem::zeroed() };
    if unsafe { libc::tcgetattr(0, &mut old) } != 0 { return None; }
    let mut raw = old;
    unsafe { libc::cfmakeraw(&mut raw) };
    if unsafe { libc::tcsetattr(0, libc::TCSANOW, &raw) } != 0 { return None; }
    Some(RawMode(old, divert_stderr()))
}
/// The terminal's own mode for a while and raw again after (`host.terminal_run`: a command the reader typed
/// reads its password with the line discipline it expects). The stderr diversion stays as it is.
#[cfg(unix)]
impl RawMode {
    pub fn cooked(&self) { unsafe { libc::tcsetattr(0, libc::TCSANOW, &self.0); } }
    pub fn raw_again(&self) {
        let mut raw = self.0;
        unsafe { libc::cfmakeraw(&mut raw); libc::tcsetattr(0, libc::TCSANOW, &raw); }
    }
}
#[cfg(unix)]
impl Drop for RawMode {
    fn drop(&mut self) {
        unsafe { libc::tcsetattr(0, libc::TCSANOW, &self.0); }
        if let Some(saved) = self.1.take() { unsafe { libc::dup2(saved, 2); libc::close(saved); } }
    }
}

/// While the editor owns the screen, nothing else may write to it: a background thread's
/// `eprintln!` (the graph indexer's progress, a `[lua]` log line) would land in the middle of the
/// chat or the input box, at whatever row the cursor was on. A terminal stderr is pointed at
/// `~/.wasm-agent/logs/cli-stderr.log` until the editor stops; a stderr already redirected by the
/// caller is theirs and is left alone. Returns the saved descriptor that Drop puts back.
#[cfg(unix)]
fn divert_stderr() -> Option<libc::c_int> {
    use std::os::unix::io::IntoRawFd;
    if unsafe { libc::isatty(2) } != 1 { return None; }
    let dir = std::path::PathBuf::from(wa_host_support::paths::resolve_home()).join(".wasm-agent").join("logs");
    std::fs::create_dir_all(&dir).ok()?;
    let log = std::fs::OpenOptions::new().create(true).append(true).open(dir.join("cli-stderr.log")).ok()?;
    let saved = unsafe { libc::dup(2) };
    if saved < 0 { return None; }
    let fd = log.into_raw_fd();
    let moved = unsafe { libc::dup2(fd, 2) };
    unsafe { libc::close(fd); }
    if moved < 0 { unsafe { libc::close(saved); } return None; }
    Some(saved)
}

#[cfg(windows)]
pub struct RawMode {
    handle: *mut std::ffi::c_void, mode: u32, codepage: u32,
    output: *mut std::ffi::c_void, output_mode: u32,
}
#[cfg(windows)]
unsafe impl Send for RawMode {} // the handle belongs to this process for its entire life
#[cfg(windows)]
pub fn try_raw() -> Option<RawMode> {
    use std::ffi::c_void;
    extern "system" {
        fn GetStdHandle(kind: u32) -> *mut c_void;
        fn GetConsoleMode(handle: *mut c_void, mode: *mut u32) -> i32;
        fn SetConsoleMode(handle: *mut c_void, mode: u32) -> i32;
        fn GetConsoleCP() -> u32;
        fn SetConsoleCP(codepage: u32) -> i32;
    }
    unsafe {
        let handle = GetStdHandle(0xffff_fff6); // STD_INPUT_HANDLE
        let mut mode = 0;
        if handle.is_null() || GetConsoleMode(handle, &mut mode) == 0 { return None; }
        // Disable line/echo/processed input. VT input gives escape sequences for arrows
        // through the same byte stream as UTF-8 text; keep the other console flags.
        let raw = (mode & !(0x0001 | 0x0002 | 0x0004)) | 0x0200;
        if SetConsoleMode(handle, raw) == 0 { return None; }
        let output = GetStdHandle(0xffff_fff5);
        let mut output_mode = 0;
        if GetConsoleMode(output, &mut output_mode) == 0 || SetConsoleMode(output, output_mode | 0x0005) == 0 {
            SetConsoleMode(handle, mode);
            return None;
        }
        let codepage = GetConsoleCP();
        if SetConsoleCP(65001) == 0 {
            SetConsoleMode(handle, mode);
            SetConsoleMode(output, output_mode);
            return None;
        }
        Some(RawMode { handle, mode, codepage, output, output_mode })
    }
}
#[cfg(windows)]
impl Drop for RawMode {
    fn drop(&mut self) {
        use std::ffi::c_void;
        extern "system" {
            fn SetConsoleMode(handle: *mut c_void, mode: u32) -> i32;
            fn SetConsoleCP(codepage: u32) -> i32;
        }
        unsafe {
            SetConsoleMode(self.handle, self.mode);
            SetConsoleMode(self.output, self.output_mode);
            SetConsoleCP(self.codepage);
        }
    }
}
#[cfg(not(any(unix, windows)))]
pub struct RawMode;
#[cfg(not(any(unix, windows)))]
pub fn try_raw() -> Option<RawMode> { None }
