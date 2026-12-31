//! The interactive CLI's input row. This is a terminal capability, not agent logic:
//! Lua decides what to do with submitted lines. A reader thread owns keystrokes so it
//! can redraw a draft even while Lua is blocked in the model or a tool.
mod menu;
use menu::{Menu, Plan, Row};
pub(crate) use menu::Response;
use crate::scroll::bar::Bar;
use crate::selection::Mouse;
use crate::keymap;
use std::io::{self, Write};
use std::sync::Mutex;

static OUTPUT: Mutex<()> = Mutex::new(());

/// While the opening owns the screen (crate::opening), every write is KEPT instead of drawn: the
/// animation is on the alternate screen, and a frame of the chat written into it would land on top of
/// the rain. hold starts keeping them and release hands back exactly what was kept, in order.
///
/// The hold lives here because this function is the one funnel every console write goes through -
/// the view's terminal_write, the transcript's frames, the ticker and the editor's own rows - so one
/// flag covers them all, and the reader ends up on the bytes today's start writes, in the order
/// today's start writes them.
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
    let _guard = OUTPUT.lock().unwrap_or_else(|e| e.into_inner());
    let mut out = io::stdout().lock();
    out.write_all(text.as_bytes())?;
    out.flush()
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

#[derive(Debug, PartialEq)]
pub enum Action { None, Fleet, Submit(String), SubmitNow(String), Eof, Interrupt, Nav, PageUp, PageDown, Bottom,
    /// The draft's selection, for the host to put on the clipboard (OSC 52): Ctrl+C or Ctrl+Insert with
    /// text selected (operator 17/11: "ctrl+a should select whole text-area so we can copy it").
    Copy(String),
    /// Ctrl+V: the host reads the system clipboard ONCE - an image becomes `[Image #n]` in the draft
    /// (`insert_text`), and text is pasted at the cursor (`paste`), the two things pi and Claude Code
    /// do (operator 17/11, Victor 22/11).
    Paste,
    /// A bracketed paste ended; it put draft[start..cursor]. A file path dropped or pasted there is the host's
    /// to turn into an attachment (an image path becomes `[Image #n]`).
    Pasted(usize) }

/// A command the slash menu offers: its name (`/login`), whether it takes arguments, and its hint.
#[derive(Clone, Default)]
pub struct Command { pub name: String, pub args: bool, pub hint: String }

/// One agent THIS session spawned, as the strip draws it: the id it is known by, the state its own
/// session row records (`lua/core/child_state.lua`), and the last thing it SAID - already one line and
/// already cut by the node (`memory.children_of`, 300 characters), because a strip row is ONE screen row
/// and could not hold a paragraph. `commentary` = "" means the child has not spoken yet: the row then
/// carries its facts alone, which is a different picture from a commentary that is empty.
#[derive(Clone, Default, PartialEq, Eq, Debug)]
pub struct Child { pub id: String, pub state: String, pub commentary: String }

/// The facts a strip row carries before the commentary: `<child id> | <state>`.
fn child_head(child: &Child) -> String { format!("{} | {}", child.id.trim(), child.state.trim()) }

/// The most commands the slash menu shows at once; the window follows the selection.
const MENU_MAX: usize = 8;

/// The most agents the spawned-agents strip shows at once. With more, the third slot is the `...`
/// affordance row and Up/Down walk the window - the strip's own keys, and only while it holds the focus.
const CHILD_SLOTS: usize = 3;

/// The cells ` | ` takes between a strip row's facts: the separator its text is read in.
const SEPARATOR_CELLS: usize = 3;

#[derive(Default)]
pub struct Editor {
    chars: Vec<char>, cursor: usize, history: Vec<String>, history_at: Option<usize>, saved: String,
    escape: Vec<u8>, utf8: Vec<u8>, paste: bool, pub row: usize, pub width: usize, pub height: usize,
    last_interrupt: Option<std::time::Instant>,
    /// The slash menu: what it offers, which row is selected, and whether Esc closed it for this draft.
    pub commands: Vec<Command>, menu_at: usize, menu_hidden: bool,
    menu: Menu,
    /// The hint row under the box, as the view last set it (plain text; painted dim here), and what
    /// it shows right-aligned: the model in use.
    pub footer: String, pub footer_right: String,
    /// Whether the status line has its row (only while a run is in flight).
    pub status: bool,
    /// A sandbox rebuild in progress (crate::build_status). It shares the **session-status-content**
    /// row with `session_notice` - one line between the box and the footer - and replaces it while
    /// there is a build to show (29/10, then 08/11 for the row's position). "" = no build, so the
    /// notice (or the box) has the row.
    pub build: String,
    /// The **session-status-content** line's standing text: a transient session notice, plain text,
    /// painted yellow here (`lua/core/cli_view.lua` paints the same sentence in the canonical layout,
    /// `lua/core/update_banner.lua` owns the wording). "" = no notice, so the box keeps the row.
    pub session_notice: String,
    /// Lines submitted during the run that the agent has not taken yet: drawn above the status line
    /// (`Steering queued`), never into the chat, so a steer is not printed twice. The host sets it.
    pub queued: Vec<String>,
    /// The self-wake fact (`⏰ 2 wakes · next 14:05`, `lua/core/selfloop.lua`), on a row of its own
    /// directly above the session status bar. It used to be appended to the footer's numbers row, where
    /// it squeezed them; "" (no wake scheduled) means the row does not exist and the chat keeps it.
    pub wakes: String,
    /// THE SPAWNED-AGENTS STRIP: one row per agent THIS session spawned, handed over by the node from the
    /// session read's `children` block (`lua/core/memory.lua`'s `children_of`). It is drawn between the
    /// wake row and the session-status-content row, and every row is a `Status` row in the sense
    /// `crate::blocks` gives that name: clipped by cells at draw time, so its HEIGHT never changes however
    /// long the commentary is - the commentary slides instead (`carousel`).
    pub children: Vec<Child>,
    /// A children read that FAILED (the session read's `children_error`). It keeps a row of its own, so
    /// "this session spawned nothing" (no row at all) and "the node could not tell" (this row) are never the
    /// same picture.
    pub children_error: String,
    /// The strip's window (the index of its first visible agent), the phase of its right-to-left carousel,
    /// and whether it holds the focus: only then do Up/Down move the window instead of reaching the draft,
    /// its history and the transcript.
    children_at: usize, children_phase: usize, children_focus: bool,
    /// A one-keystroke note (`Interrupting…`, `Draft kept`): composed here, where the key that
    /// causes it is handled, and DRAWN on the transcript's notice row at the top of the window - not
    /// on the session status bar (`host::flush_editor_notice` hands it over; Victor, 23/11 11:20Z:
    /// "so we never lose vision of the session status bar"). The next key clears it, as before.
    pub notice: String,
    /// Undo/redo of the draft: each entry is the draft and cursor *before* a step. Consecutive typed
    /// characters are one step up to a word boundary, a paste is one step, and every delete, kill,
    /// completion or history recall is a step of its own.
    undo: Vec<Snapshot>, redo: Vec<Snapshot>, group: Option<Group>, group_cursor: usize, restored: bool,
    /// A `!` typed or pasted at the start of the draft (even before existing text) is taken as the
    /// mode rather than as text - the prompt and the dividers turn pink and the line is submitted as
    /// `!<command>`. Backspace on the empty draft or Esc leaves it.
    pub bash: bool,
    /// The selection's other end (the cursor is one end): Shift+arrows, Shift+Home/End, Ctrl+A and a mouse
    /// drag set it; any plain movement clears it; typing, Backspace and Delete replace what it covers.
    anchor: Option<usize>,
    /// Where the current bracketed paste began in the draft.
    paste_from: usize,
    /// The first draft line shown, while the wheel has moved the box away from the cursor's line
    /// (`wheel`). None = follow the cursor, which every key goes back to.
    scroll: Option<usize>,
}

#[derive(Clone)]
struct Snapshot { chars: Vec<char>, cursor: usize, bash: bool }
#[derive(Clone, Copy, PartialEq)]
enum Group { Typing, Paste }
/// The most undo steps kept; older ones are dropped first.
const UNDO_MAX: usize = 200;

// Normalize printable VT keys before the draft and panel interpret shortcuts.
fn slash_key(seq: &[u8]) -> bool {
    matches!(seq, b"\x1bOo" | b"\x1b[47u" | b"\x1b[47;1u" | b"\x1b[27;1;47~")
}

// Keep an unknown CSI pending through its final byte without accumulating its
// parameters. A fresh ESC resynchronizes even after an incomplete report.
fn discard_long_control(seq: &mut Vec<u8>, byte: u8) -> bool {
    if seq.len() <= 16 { return false; }
    if byte == 0x1b { seq.truncate(1); }
    else if (0x20..=0x3f).contains(&byte) { seq.truncate(16); }
    else { seq.clear(); }
    true
}

impl Editor {
    fn text(&self) -> String { self.chars.iter().collect() }
    fn replace(&mut self, text: &str) { self.chars = text.chars().collect(); self.cursor = self.chars.len(); }
    fn insert(&mut self, ch: char) {
        self.delete_selection();
        // Typing, bracketed paste and clipboard paste all insert here. Consume only
        // the mode prefix: the cursor still points before the original first cell.
        if ch == '!' && self.cursor == 0 && !self.bash {
            self.bash = true;
            return;
        }
        self.chars.insert(self.cursor, ch);
        self.cursor += 1;
    }
    fn snapshot(&self) -> Snapshot {
        Snapshot { chars: self.chars.clone(), cursor: self.cursor, bash: self.bash }
    }
    /// The selected range `[start, end)`, when there is one.
    /// The draft as it stands (its text, without bash mode's `!`): what the node shows and what the
    /// wire reads (`editor_state`).
    pub fn draft(&self) -> String { self.text() }
    /// The history the node recalls with Up/Down, newest last: the node keeps it in Lua's config and
    /// hands it over with the rest of the state.
    pub fn set_history(&mut self, history: Vec<String>) {
        self.history = history;
        self.history_at = None;
    }
    pub fn selection(&self) -> Option<(usize, usize)> {
        let anchor = self.anchor?;
        let cursor = self.cursor.min(self.chars.len());
        let anchor = anchor.min(self.chars.len());
        if anchor == cursor { return None; }
        Some((anchor.min(cursor), anchor.max(cursor)))
    }
    pub fn selected_text(&self) -> Option<String> {
        self.selection().map(|(a, b)| self.chars[a..b].iter().collect())
    }
    /// Remove the selected text; true when there was some.
    fn delete_selection(&mut self) -> bool {
        let Some((a, b)) = self.selection() else { self.anchor = None; return false };
        self.chars.drain(a..b);
        self.cursor = a;
        self.anchor = None;
        true
    }
    /// Select from `anchor` to `cursor` (a mouse drag in the box: both are draft indices).
    pub fn select(&mut self, anchor: usize, cursor: usize) {
        self.anchor = Some(anchor.min(self.chars.len()));
        self.cursor = cursor.min(self.chars.len());
    }
    /// Where the line holding `at` starts / ends (a line is what Shift+Enter or a pasted newline made).
    fn line_start(&self, at: usize) -> usize {
        let at = at.min(self.chars.len());
        self.chars[..at].iter().rposition(|&c| c == '\n').map(|i| i + 1).unwrap_or(0)
    }
    fn line_end(&self, at: usize) -> usize {
        let at = at.min(self.chars.len());
        self.chars[at..].iter().position(|&c| c == '\n').map(|i| at + i).unwrap_or(self.chars.len())
    }
    /// A movement: with `extend` (Shift held) the selection grows from where it started, else it ends.
    fn moved(&mut self, extend: bool, from: usize) {
        if extend { if self.anchor.is_none() { self.anchor = Some(from); } } else { self.anchor = None; }
    }
    /// Nothing typed and not in bash mode: a restart here loses nothing.
    pub fn draft_empty(&self) -> bool { self.chars.is_empty() && !self.bash }
    /// The draft as it is submitted: `!` in front of it in bash mode.
    fn line(&self) -> String { if self.bash { format!("!{}", self.text()) } else { self.text() } }
    /// A recalled `!command` comes back in bash mode, its `!` the mode again rather than text.
    fn recall(&mut self, text: &str) {
        match text.strip_prefix('!') { Some(rest) => { self.bash = true; self.replace(rest); } None => { self.bash = false; self.replace(text); } }
    }
    fn history(&mut self, up: bool) {
        self.anchor = None;
        if self.history.is_empty() { return; }
        if up {
            let next = self.history_at.map(|n| n.saturating_sub(1)).unwrap_or_else(|| {
                self.saved = self.line(); self.history.len() - 1
            });
            self.history_at = Some(next);
            let text = self.history[next].clone(); self.recall(&text);
        } else if let Some(n) = self.history_at {
            if n + 1 == self.history.len() { self.history_at = None; let text = self.saved.clone(); self.recall(&text); }
            else { self.history_at = Some(n + 1); let text = self.history[n + 1].clone(); self.recall(&text); }
        }
    }
    /// Where the cursor would be drawn for every index of the draft (0..=len), wrapped as `layout`
    /// wraps it. Without a width (tests, a pipe) only `\n` breaks a line.
    fn positions(&self) -> Vec<(usize, usize)> {
        let available = if self.width == 0 { usize::MAX } else { self.width.saturating_sub(BOX_CHROME) };
        let (mut line, mut col) = (0usize, 0usize);
        let mut out = Vec::with_capacity(self.chars.len() + 1);
        for &ch in &self.chars {
            if ch == '\n' { out.push((line, col)); line += 1; col = 0; continue; }
            let width = cell_width(ch);
            if col + width > available && col > 0 { line += 1; col = 0; }
            out.push((line, col)); col += width;
        }
        out.push((line, col));
        out
    }
    /// Up/Down inside a draft of several lines move the cursor a line, keeping its column; only on
    /// the first line (Up) or the last one (Down) do they walk the history. False: at that edge.
    fn move_line(&mut self, up: bool) -> bool {
        let positions = self.positions();
        let (line, col) = positions[self.cursor.min(positions.len() - 1)];
        let last = positions.last().map(|p| p.0).unwrap_or(0);
        let target = match up { true if line > 0 => line - 1, false if line < last => line + 1, _ => return false };
        let mut best = None;
        for (index, &(l, c)) in positions.iter().enumerate() {
            if l == target && (c <= col || best.is_none()) { best = Some(index); }
            if l > target { break; }
        }
        if let Some(index) = best { self.cursor = index; }
        true
    }
    /// One byte from the terminal. The slash menu gets the keys it owns first - arrows move its
    /// selection, Tab completes, Enter runs the selected command - and any edit reopens it. A draft
    /// recalled from the history is not an edit: the menu stays closed on it, so Down keeps walking
    /// the history after Up brought back a `/command`.
    pub fn feed(&mut self, byte: u8) -> Action {
        if let Some(text) = self.menu.take_copy(byte) { return Action::Copy(text); }
        self.menu.clear_pointer();
        // A key is about the cursor: the box goes back to showing its line.
        self.scroll = None;
        self.notice.clear();
        // Undo bookkeeping: a byte that extends the open group (the next letter of a word, the next
        // byte of a paste) needs no snapshot - the group's entry already holds the draft before it.
        let kind = if self.paste { Some(Group::Paste) }
            else if self.escape.is_empty() && byte >= 32 && byte != 127 { Some(Group::Typing) } else { None };
        let word_break = byte == b' ' && self.cursor > 0 && !self.chars[self.cursor - 1].is_whitespace();
        let extends = kind.is_some() && kind == self.group && self.cursor == self.group_cursor
            && !(kind == Some(Group::Typing) && word_break) && self.selection().is_none();
        let snapshot = if extends { None } else { Some(self.snapshot()) };
        let was_pasting = self.paste;
        let action = self.feed_inner(byte);
        if std::mem::take(&mut self.restored) { self.group_cursor = self.cursor; return action; }
        if let Some(snapshot) = snapshot.filter(|s| s.chars != self.chars || s.bash != self.bash) {
            if self.undo.len() == UNDO_MAX { self.undo.remove(0); }
            self.undo.push(snapshot);
            self.redo.clear();
            self.group = kind;
        } else if extends {
            self.redo.clear();
        } else if self.cursor != self.group_cursor || kind.is_none() {
            self.group = None; // the cursor moved, or a key that is not typing: the next letter starts a step
        }
        if !was_pasting && self.paste { self.group = None; } // a new paste never merges into the last one
        self.group_cursor = self.cursor;
        if matches!(action, Action::Submit(_) | Action::SubmitNow(_)) { self.undo.clear(); self.redo.clear(); self.group = None; }
        action
    }

    /// Ctrl+Z / Ctrl+Y (and Ctrl+Shift+Z where the terminal reports it): back to the draft before the
    /// last step, or forward again, cursor included. A recalled history entry becomes a plain draft.
    fn restore(&mut self, undo: bool) {
        self.anchor = None;
        let (from, to) = if undo { (&mut self.undo, &mut self.redo) } else { (&mut self.redo, &mut self.undo) };
        let Some(snapshot) = from.pop() else { return };
        to.push(Snapshot {
            chars: std::mem::replace(&mut self.chars, snapshot.chars), cursor: self.cursor,
            bash: std::mem::replace(&mut self.bash, snapshot.bash),
        });
        self.cursor = snapshot.cursor.min(self.chars.len());
        self.history_at = None;
        self.group = None;
        self.restored = true;
    }

    fn feed_inner(&mut self, byte: u8) -> Action {
        let before = self.chars.len();
        let before_text = if self.menu_rows() > 0 || self.chars.first() == Some(&'/') { Some(self.text()) } else { None };
        let before_history = self.history_at;
        if let Some(action) = self.menu_key(byte) { return action; }
        let action = self.feed_key(byte);
        if self.history_at != before_history {
            self.menu.first = None; self.menu_at = 0; self.menu_hidden = self.history_at.is_some();
        } else if self.chars.len() != before || before_text.is_some_and(|text| text != self.text()) {
            self.menu.first = None; self.menu_at = 0; self.menu_hidden = false;
        }
        action
    }

    fn menu_key(&mut self, byte: u8) -> Option<Action> {
        let items = self.menu_items();
        if items.is_empty() { return None; }
        // The menu's keys are rows of the same table (the Menu surface): the arrow that moves the
        // selection is the row the table calls Up/Down here, and the two keys the menu also owns are
        // Tab and Enter.
        if !self.escape.is_empty() {
            let mut sequence = self.escape.clone();
            sequence.push(byte);
            let act = keymap::menu_seq(&sequence)?;
            self.escape.clear();
            let n = items.len();
            if matches!(act, keymap::MenuAct::PageUp | keymap::MenuAct::PageDown) {
                let bar = self.menu_plan(&items, self.top()).bar;
                let step = crate::transcript::page_step(bar.track);
                let delta = if act == keymap::MenuAct::PageUp { -step } else { step };
                self.scroll_menu(bar, bar.first.saturating_add_signed(delta));
                return Some(Action::None);
            }
            self.menu_at = match act {
                keymap::MenuAct::MovePrev => (self.menu_at + n - 1) % n,
                keymap::MenuAct::MoveNext => (self.menu_at + 1) % n,
                _ => return None,
            };
            self.menu.first = None;
            return Some(Action::None);
        }
        if self.paste { return None; }
        let act = keymap::menu_byte(byte)?;
        self.menu.first = None;
        let chosen = self.commands[items[self.menu_at.min(items.len() - 1)]].clone();
        match act {
            keymap::MenuAct::Complete => {
                let text = if chosen.args { format!("{} ", chosen.name) } else { chosen.name.clone() };
                self.replace(&text); self.menu_hidden = chosen.args;
                Some(Action::None)
            }
            keymap::MenuAct::Run if chosen.args && self.text() != chosen.name => {
                let text = format!("{} ", chosen.name); self.replace(&text); self.menu_hidden = true;
                Some(Action::None)
            }
            keymap::MenuAct::Run => {
                let line = chosen.name.clone();
                self.chars.clear(); self.cursor = 0; self.history_at = None; self.menu_at = 0;
                self.history.push(line.clone());
                Some(Action::Submit(line))
            }
            _ => None,
        }
    }

    /// The commands that match the draft: it starts with `/` and holds no space yet.
    fn menu_items(&self) -> Vec<usize> {
        if self.bash || self.menu_hidden || self.commands.is_empty() || self.chars.first() != Some(&'/')
            || self.chars.iter().any(|c| c.is_whitespace()) { return Vec::new(); }
        let typed = self.text();
        let mut items: Vec<usize> = (0..self.commands.len()).filter(|&i| self.commands[i].name.starts_with(&typed)).collect();
        if items.is_empty() {
            let needle = typed.trim_start_matches('/').to_lowercase();
            items = (0..self.commands.len()).filter(|&i| self.commands[i].name.to_lowercase().contains(&needle)).collect();
        }
        items
    }
    pub fn menu_rows(&self) -> usize {
        let n = self.menu_items().len();
        if n == 0 { return 0; }
        n.min(MENU_MAX).min(self.top().saturating_sub(2))
    }

    fn menu_plan(&self, items: &[usize], top: usize) -> Plan {
        let track = items.len().min(MENU_MAX).min(top.saturating_sub(2));
        let selected = self.menu_at.min(items.len().saturating_sub(1));
        let follow = selected.saturating_sub(track.saturating_sub(1));
        let first = self.menu.first.unwrap_or(follow).clamp(follow, selected).min(items.len() - track);
        let bar = Bar::new(track, items.len(), first);
        let name_width = items.iter().map(|&i| self.commands[i].name.chars().count()).max().unwrap_or(0) + 3;
        let rows = items.iter().enumerate().skip(first).take(track).map(|(i, &index)| {
            let command = &self.commands[index];
            let name = clip_cells(&format!("{:<name_width$}", command.name), self.width);
            let room = self.width.saturating_sub(visible_cells(&name) + 1);
            let hint = clip_cells(&command.hint, room);
            let color = if i == selected { SELECTED } else { RESET };
            (format!("{color}{name}{RESET}{HINT}{hint}{RESET}"), None)
        }).collect();
        Plan { top: top - track, width: self.width.max(1), rows, offset: 0, cursor: None, bar }
    }

    fn scroll_menu(&mut self, bar: Bar, first: usize) {
        if bar.track == 0 { return; }
        let first = first.min(bar.total.saturating_sub(bar.track));
        self.menu.first = Some(first);
        self.menu_at = self.menu_at.clamp(first, first + bar.track - 1);
    }

    pub(crate) fn menu_mouse(&mut self, event: Mouse) -> Response {
        let plan = self.menu_plan(&self.menu_items(), self.top());
        match self.menu.mouse(event, &plan) {
            Response::Scroll(first) => { self.scroll_menu(plan.bar, first); Response::Handled }
            other => other,
        }
    }
    /// A lone Esc (the host saw nothing follow it): closes the slash menu for this draft.
    pub fn escape(&mut self) -> bool {
        let lone = self.escape.as_slice() == b"\x1b";
        if lone { self.escape.clear(); }
        if self.escape_closes() { return true; }
        lone
    }
    /// What Esc does inside the draft once the key itself is established (the terminal sent nothing
    /// after it): close the slash menu, else leave bash mode. True when it closed something.
    fn escape_closes(&mut self) -> bool {
        // The strip's focus first: it is the innermost thing Esc can give back, and giving it back must not
        // also close the slash menu or leave bash mode.
        if self.children_focus { self.children_focus = false; return true; }
        if self.menu_rows() > 0 { self.menu_hidden = true; return true; }
        if self.bash { self.bash = false; return true; }
        false
    }
    /// A landscape keyboard can leave four or five rows in Termux. Keep a transcript
    /// row and the footer; give the dividers and auxiliary rows to the draft.
    fn compact(&self) -> bool { matches!(self.row, 3 | 4) && self.width >= 12 && self.height > 0 }
    fn divider(&self) -> usize { usize::from(!self.compact()) }

    /// Last row of the box, including the divider when present.
    pub fn bottom(&self) -> usize {
        if self.compact() { return self.row; }
        self.row.saturating_sub(self.session_rows() + self.wakes_rows() + self.children_rows())
    }
    /// The footer row: the last row of the screen, which is the CLI's session status bar.
    pub fn footer_row(&self) -> usize { self.row + 1 }
    /// Inside a paste: an Esc here is the start of the paste's end marker, never the Esc key.
    pub fn pasting(&self) -> bool { self.paste }
    /// First row of the box, including the divider when present.
    fn top(&self) -> usize {
        let (lines, cursor) = self.layout();
        self.frame_geometry(lines.len(), cursor.0).2
    }
    /// Bottom up: footer, the session-status-content line, the box's bottom divider, the draft, the
    /// top divider, the slash menu (opening upward), the status line, then the output. The run's own
    /// status line stays above the box; the standing session line sits below it, between the box and
    /// the footer - the order the window has (text area, notice, status bar). Nothing is reserved that
    /// is not drawn, so the chat sits right on top of the input.
    pub fn status_row(&self) -> usize { self.top().saturating_sub(self.menu_rows() + 1) }
    /// The **session-status-content** row: ONE line directly below the CLI's text area and directly
    /// above the session status bar (the footer), shared by the build loader and the standing session
    /// notice (`build` wins, then `session_notice`). It exists only while one of them has something to
    /// say - an empty area takes no line, so the box keeps the row and there is never a blank gap above
    /// the status bar. The row is fixed at the last row before the footer, so it does not move when the
    /// draft grows, when the slash menu opens or while a run's status line shows.
    ///
    /// A tool call's progress is **not** one of its claimants (Victor, 2026-11-10): it belongs in that
    /// call's own block in the transcript (`crate::transcript::Transcript::live`), where the host's
    /// ticker rewrites it while Lua is blocked. The row is the update notice's.
    pub fn session_row(&self) -> usize { self.row.saturating_sub(self.wakes_rows() + self.children_rows()) }
    /// The self-wake row: ONE row directly above the session status bar (`footer_row`), so the fact cannot
    /// squeeze the numbers and cannot wrap them. It exists only while a wake is scheduled - nothing is
    /// reserved that is not drawn, so the chat keeps the row when there is none.
    pub fn wakes_row(&self) -> usize { self.row }
    fn wakes_rows(&self) -> usize { usize::from(!self.wakes.trim().is_empty()) }
    /// That row, rendered: the fact in the hint colour, clipped to the width so it can never wrap.
    pub fn wakes_content(&self) -> String {
        let text = self.wakes.trim();
        if text.is_empty() { return String::new(); }
        let text = clip_cells(text, self.width);
        if std::env::var_os("NO_COLOR").is_some() { text } else { format!("{HINT}{text}{RESET}") }
    }
    /// THE SPAWNED-AGENTS STRIP, between the wake row and the session-status-content row: one row per
    /// agent THIS session spawned, at most `CHILD_SLOTS` of them - the third slot being the `...` affordance
    /// row once there are more - and NOTHING when the session spawned none, so the chat keeps those rows.
    /// A read that failed keeps ONE row of its own: "none" and "unknown" must not draw the same picture.
    pub fn children_rows(&self) -> usize {
        if !self.children.is_empty() { return self.children.len().min(CHILD_SLOTS); }
        usize::from(!self.children_error.trim().is_empty())
    }
    /// The strip's first (topmost) screen row: directly above the wake row and directly below the
    /// session-status-content row, so the three facts under the box keep the order they are read in.
    pub fn children_row(&self) -> usize {
        self.row.saturating_sub(self.wakes_rows() + self.children_rows()) + 1
    }
    /// The window: the index of its first visible agent - clamped to what exists NOW, because a child that
    /// settles out of the list must not leave the window past its end - and how many agent rows it holds.
    fn children_window(&self) -> (usize, usize) {
        let agents = if self.children.len() > CHILD_SLOTS { CHILD_SLOTS - 1 } else { self.children.len() };
        let last = self.children.len().saturating_sub(agents);
        (self.children_at.min(last), agents)
    }
    /// Whether there is more than one window of agents to walk: the arrows are the strip's own only while
    /// it can move.
    pub fn children_scrollable(&self) -> bool { self.children.len() > CHILD_SLOTS }
    /// The first visible agent's index, as the window has it now, and how many agents there are.
    pub fn children_at(&self) -> usize { self.children_window().0 }
    pub fn children_total(&self) -> usize { self.children.len() }
    pub fn children_focused(&self) -> bool { self.children_focus }
    /// Hand the strip the keys, or take them back. A session with no strip has nothing to hand them to.
    pub fn focus_children(&mut self, on: bool) { self.children_focus = on && self.children_rows() > 0; }
    /// Move the window by `by` agents, clamped: the last window is the one whose last agent is the list's
    /// last. False when the picture did not change (nothing to walk, or already at the end asked for), so a
    /// caller redraws only when the strip moved.
    pub fn children_move(&mut self, by: isize) -> bool {
        if !self.children_scrollable() { return false; }
        let (at, agents) = self.children_window();
        let last = self.children.len().saturating_sub(agents) as isize;
        let want = (at as isize + by).clamp(0, last) as usize;
        if want == at { return false; }
        self.children_at = want;
        true
    }
    /// ONE tick of the carousel: a commentary wider than its row slides one cell leftwards, and the answer
    /// says whether anything on the strip has to be drawn again. The host calls this on the tick it already
    /// draws the status row on, so the two facts move to one clock; a strip whose commentary fits its row
    /// costs no frame at all.
    /// Whether a `tick` would move the strip - asked without moving it (the stream wire's clock asks this and lets the
    /// node make the one `editor_tick` call, so nothing changes between two calls of one of the node's frames).
    pub fn strip_moves(&self) -> bool { self.children.iter().any(|child| self.commentary_moves(child)) }

    pub fn tick(&mut self) -> bool {
        if !self.strip_moves() { return false; }
        self.children_phase = self.children_phase.wrapping_add(1);
        true
    }
    /// The cells a child's commentary gets: the width minus the facts the row carries before it.
    fn commentary_room(&self, child: &Child) -> usize {
        let head: usize = child_head(child).chars().map(cell_width).sum();
        self.width.saturating_sub(head + SEPARATOR_CELLS)
    }
    /// Whether this child's commentary is wider than the cells its row has for it: only then does it slide.
    fn commentary_moves(&self, child: &Child) -> bool {
        let room = self.commentary_room(child);
        let width: usize = child.commentary.trim().chars().map(cell_width).sum();
        room > 0 && width > room
    }
    /// The strip's rows, top first, painted: `<child id> | <state> | <last commentary>`, ONE screen row
    /// each. The commentary never wraps and never grows the row - it slides right to left inside the cells
    /// that are left over (`carousel`), advanced by `tick` - and a child that has not spoken draws its facts
    /// alone. The failed read's own row is yellow and says "unknown, not none", which is what it is.
    pub fn children_content(&self) -> Vec<String> {
        let rows = self.children_rows();
        if rows == 0 { return Vec::new(); }
        let plain = std::env::var_os("NO_COLOR").is_some();
        let paint = |text: String, role: &str| if plain { text } else { format!("{role}{text}{RESET}") };
        if self.children.is_empty() {
            let said = format!("agents: {} \u{b7} unknown, not none", self.children_error.trim());
            return vec![paint(clip_cells(&said, self.width), NOTICE_ROW)];
        }
        let (at, agents) = self.children_window();
        let role = if self.children_focus { SELECTED } else { HINT };
        let mut out = Vec::with_capacity(rows);
        for child in self.children.iter().skip(at).take(agents) {
            let head = child_head(child);
            let room = self.commentary_room(child);
            let said = child.commentary.trim();
            let text = if said.is_empty() { head } else { format!("{head} | {}", carousel(said, room, self.children_phase)) };
            out.push(paint(clip_cells(&text, self.width), role));
        }
        if self.children.len() > CHILD_SLOTS {
            // The third slot: the affordance. It points at the agents BELOW the window while there are any,
            // and at the ones above it once the window has reached the end of the list.
            let below = at + agents < self.children.len();
            let arrow = if below { "\u{2193}" } else { "\u{2191}" };
            out.push(paint(clip_cells(&format!("... {arrow}"), self.width), role));
        }
        out
    }
    fn session_rows(&self) -> usize { usize::from(self.has_session_content()) }
    fn has_session_content(&self) -> bool {
        !self.build.is_empty() || !self.session_notice.trim().is_empty()
    }
    /// That row, rendered: the loader's own line when a build is showing (it carries its colour and
    /// is already clipped), else the notice in the warning yellow, clipped to the width so the row
    /// can never wrap. "" = draw nothing (there is no row).
    pub fn session_content(&self) -> String {
        if !self.build.is_empty() { return self.build.clone(); }
        let notice = self.session_notice.trim();
        if notice.is_empty() { return String::new(); }
        let text = clip_cells(notice, self.width);
        if std::env::var_os("NO_COLOR").is_some() { return text; }
        // The commands in the sentence are bold - BOTH of them (Victor, 18/11): the notice reads
        // `Update available (<sha>) — /update here, or wa update in a terminal`, and the two things a
        // reader can do with it are those two. The words are `update_banner.COMMANDS`' list on the Lua
        // side, and this is the same emphasis in the renderer that owns the row when the native editor
        // does (a plain row, one colour, two bold words).
        let mut text = text.to_string();
        for word in ["/update", "wa update"] {
            if let Some(at) = text.find(word) {
                let end = at + word.len();
                text = format!("{}\x1b[1m{word}\x1b[22m{}", &text[..at], &text[end..]);
            }
        }
        format!("{NOTICE_ROW}{text}{RESET}")
    }
    /// The output region's last row: everything the bottom furniture draws is above it. The run's
    /// status line and the queued-steer rows are taken out of the chat here; the session-status-content
    /// row is below the box, so it costs the chat nothing.
    pub fn out_bottom(&self) -> usize {
        if self.compact() { return self.status_row(); }
        self.status_row().saturating_sub(usize::from(self.status) + self.queued_count())
    }
    /// How many rows the queued steers take above the status line (only while a run is in flight).
    fn queued_count(&self) -> usize {
        if !self.status || self.queued.is_empty() { 0 } else { self.queued.len().min(QUEUED_MAX) }
    }
    /// The queued lines as the web UI words them (`↪ Steering queued · next safe boundary`), each
    /// clipped to one row; a slash command is REPL control and runs after the run. More than
    /// `QUEUED_MAX`: the last row counts the rest.
    fn queued_rows(&self) -> Vec<String> {
        let count = self.queued_count();
        let mut rows = Vec::with_capacity(count);
        for (index, text) in self.queued.iter().take(count).enumerate() {
            if index + 1 == count && self.queued.len() > count {
                let more = self.queued.len() - index;
                rows.push(format!("{QUEUED}\u{21aa} {more} more queued{RESET}"));
                break;
            }
            let flat: String = text.trim().chars().map(|c| if c == '\n' || c == '\r' || c == '\t' { ' ' } else { c }).collect();
            let (label, meta) = if flat.starts_with('/') || flat.starts_with('!') { ("Queued", "after the run") } else { ("Steering queued", "next safe boundary") };
            let head = format!("\u{21aa} {label} \u{b7} {meta}: ");
            let room = self.width.saturating_sub(head.chars().map(cell_width).sum::<usize>());
            rows.push(format!("{QUEUED}\u{21aa} {label}{RESET}{HINT} \u{b7} {meta}: {RESET}{}", clip_cells(&flat, room)));
        }
        rows
    }

    fn feed_key(&mut self, byte: u8) -> Action {
        if !self.escape.is_empty() {
            self.escape.push(byte);
            if discard_long_control(&mut self.escape, byte) { return Action::None; }
            if slash_key(&self.escape) { self.escape.clear(); return self.feed_inner(b'/'); }
            // Every key the draft answers is a row of the table in `keymap`; this decoder only decides
            // when the bytes are one. An exact row performs its act, a prefix of a row waits for the
            // rest, and anything else is swallowed - an escape sequence nobody binds must never be
            // typed into the reader's prompt.
            if let Some(act) = keymap::draft_seq(&self.escape) {
                // Esc twice is the key itself, and its buffer still holds both bytes.
                if act == keymap::DraftAct::Escape { self.escape.clear(); self.escape_closes(); return Action::None; }
                self.escape.clear();
                return self.perform(act);
            }
            if keymap::draft_prefix(&self.escape) { return Action::None; }
            // ESC + one byte that begins no row is Alt+<key>: drop the ESC and keep the key.
            if self.escape.len() == 2 { self.escape.clear(); return self.feed_inner(byte); }
            // An escape sequence nobody binds: swallow it to its final byte, never insert it.
            if !(0x40..=0x7e).contains(&byte) { return Action::None; }
            self.escape.clear();
            return Action::None;
        }
        // Inside a paste every byte is data, Tab included: the table binds Tab to the strip's focus now,
        // and a pasted indentation is not a key.
        if self.paste && byte == b'\t' { self.insert('\t'); return Action::None; }
        if let Some(act) = keymap::draft_byte(byte) {
            if act != keymap::DraftAct::Type { return self.perform(act); }
        } else if byte < 32 || byte == 127 {
            // Inside a paste, Tab is data: code pasted from an editor keeps its indentation. Every
            // other control byte nobody binds is dropped.
            if self.paste && byte == b'\t' { self.insert('\t'); }
            return Action::None; // a control key nobody binds
        }
        // Any other character goes into the draft (the terminal sends it as UTF-8, byte by byte).
        self.utf8.push(byte);
        match std::str::from_utf8(&self.utf8) {
            Ok(text) => { let chars: Vec<char> = text.chars().collect(); self.utf8.clear(); for c in chars { self.insert(c); } }
            Err(error) if error.error_len().is_some() || self.utf8.len() > 4 => self.utf8.clear(),
            Err(_) => {}
        }
        Action::None
    }

    /// What a row of the table says the key does. The match is exhaustive: an act the table names
    /// cannot be left unimplemented, and a behaviour with no act cannot be reached by a key at all.
    fn perform(&mut self, act: keymap::DraftAct) -> Action {
        use keymap::DraftAct as A;
        match act {
            // Some terminals paste line breaks as CR. A paste can enter bash mode,
            // but it must not run a command before the reader presses Enter.
            A::Submit | A::SubmitNow if self.paste => { self.insert('\n'); Action::None }
            A::Submit => {
                let line = self.line(); self.chars.clear(); self.cursor = 0; self.history_at = None; self.bash = false; self.anchor = None;
                if !line.is_empty() && line != "!" && !carries_secret(&line) { self.history.push(line.clone()); }
                Action::Submit(line)
            }
            // Send now: the same draft, the same history, the same clearing - the only difference is
            // what the reader may do with the line while a run is in flight (docs/HOST.md).
            A::SubmitNow => match self.perform(A::Submit) {
                Action::Submit(line) => Action::SubmitNow(line),
                other => other,
            },
            A::Newline => { self.insert('\n'); Action::None } // Ctrl+J / Shift+Enter
            // A lone Esc only starts the sequence buffer: the console asks the terminal whether
            // anything follows it, and calls escape() when nothing does.
            A::Escape => { if self.escape.is_empty() { self.escape.push(0x1b); } Action::None }
            // Ctrl+C never touches the draft. During a run it interrupts the turn (raw mode turned the
            // terminal's own SIGINT off, so a runaway turn could otherwise only be stopped by killing
            // the terminal); on an empty line a second one within a second leaves. With a draft and no
            // run it only says how to clear or leave - quitting would throw the draft away. Ctrl+C with
            // text selected copies it (never interrupts, never touches the draft).
            A::Interrupt => {
                if self.selection().is_some() { return Action::Copy(self.selected_text().unwrap_or_default()); }
                if self.bash && self.chars.is_empty() { self.bash = false; return Action::None; }
                if !self.chars.is_empty() {
                    self.last_interrupt = None;
                    if self.status {
                        self.notice = "Interrupting\u{2026} (draft kept)".into();
                        Action::Interrupt
                    } else {
                        self.notice = "Draft kept \u{b7} ctrl+u clears it \u{b7} ctrl+z undoes".into();
                        Action::None
                    }
                } else {
                    let now = std::time::Instant::now();
                    let twice = self.last_interrupt.is_some_and(|at| now.duration_since(at) < std::time::Duration::from_secs(1));
                    self.last_interrupt = Some(now);
                    if twice { return Action::Eof; }
                    self.notice = if self.status { "Interrupting\u{2026} (ctrl+c again to quit)" } else { "ctrl+c again to quit" }.into();
                    Action::Interrupt
                }
            }
            A::Copy => match self.selected_text() { Some(text) => Action::Copy(text), None => Action::None },
            A::DeleteForward => { if !self.delete_selection() && self.cursor < self.chars.len() { self.chars.remove(self.cursor); } Action::None }
            A::Backspace => {
                if self.bash && self.chars.is_empty() { self.bash = false; }
                else if !self.delete_selection() && self.cursor > 0 { self.cursor -= 1; self.chars.remove(self.cursor); }
                Action::None
            }
            A::DeleteForwardOrLeave => {
                if self.chars.is_empty() { return Action::Eof; }
                if !self.delete_selection() && self.cursor < self.chars.len() { self.chars.remove(self.cursor); }
                Action::None
            }
            // Ctrl+K / Ctrl+U / Ctrl+W with a selection act on the SELECTION: every editor kills what is
            // selected, and with nothing selected these stay the line and word kills they always were.
            A::KillLine => { if !self.delete_selection() { self.chars.truncate(self.cursor); } Action::None }
            A::KillToStart => { if !self.delete_selection() { self.chars.drain(..self.cursor); self.cursor = 0; } Action::None }
            A::KillWord => {
                if !self.delete_selection() {
                    while self.cursor > 0 && self.chars[self.cursor - 1].is_whitespace() { self.cursor -= 1; self.chars.remove(self.cursor); }
                    while self.cursor > 0 && !self.chars[self.cursor - 1].is_whitespace() { self.cursor -= 1; self.chars.remove(self.cursor); }
                }
                Action::None
            }
            A::SelectAll => { if !self.chars.is_empty() { self.anchor = Some(0); self.cursor = self.chars.len(); } Action::None }
            A::Undo => { self.restore(true); Action::None } // raw mode turned SIGTSTP off
            A::Redo => { self.restore(false); Action::None }
            A::Paste => if self.paste { Action::None } else { Action::Paste },
            A::PasteStart => {
                // Replace the selection with the first pasted character, in the same undo step.
                self.paste_from = self.selection().map_or(self.cursor, |(a, _)| a);
                self.paste = true;
                Action::None
            }
            A::PasteEnd => { self.paste = false; Action::Pasted(self.paste_from.min(self.cursor)) }
            // A plain movement ends a selection; Left/Right land on its edge, as every editor does.
            A::Left if self.chars.is_empty() && !self.bash && !self.paste && !self.children_focus => Action::Fleet,
            A::Left => {
                if let Some((a, _)) = self.selection() { self.cursor = a; } else { self.cursor = self.cursor.saturating_sub(1); }
                self.anchor = None;
                Action::None
            }
            A::Right => {
                if let Some((_, b)) = self.selection() { self.cursor = b; } else { self.cursor = (self.cursor + 1).min(self.chars.len()); }
                self.anchor = None;
                Action::None
            }
            // THE STRIP'S OWN KEYS, WHILE IT HOLDS THEM: with the focus, Up/Down move its window by one
            // agent and never reach the draft or its history - and WITHOUT it they are the draft's, exactly
            // as they were before the strip existed.
            A::Up => {
                self.anchor = None;
                if self.children_focus { self.children_move(-1); return Action::None; }
                if !self.move_line(true) { self.history(true); } Action::None
            }
            A::Down => {
                self.anchor = None;
                if self.children_focus { self.children_move(1); return Action::None; }
                if !self.move_line(false) { self.history(false); } Action::None
            }
            // Tab hands the keys to the strip and takes them back. With nothing spawned there is no strip to
            // walk, so the key does nothing at all - it is never a mode with no subject.
            A::StripFocus => {
                if self.children_rows() > 0 { self.children_focus = !self.children_focus; }
                Action::None
            }
            // Home/End act on the line the cursor is on, not the whole draft (operator 17/11).
            A::LineStart => { self.anchor = None; self.cursor = self.line_start(self.cursor); Action::None }
            A::LineEnd => { self.anchor = None; self.cursor = self.line_end(self.cursor); Action::None }
            A::DocStart => { self.anchor = None; self.cursor = 0; Action::None }
            A::DocEnd => { self.anchor = None; self.cursor = self.chars.len(); Action::None }
            A::ExtendLeft => { self.moved(true, self.cursor); self.cursor = self.cursor.saturating_sub(1); Action::None }
            A::ExtendRight => { self.moved(true, self.cursor); self.cursor = (self.cursor + 1).min(self.chars.len()); Action::None }
            A::ExtendUp => { self.moved(true, self.cursor); if !self.move_line(true) { self.cursor = self.line_start(self.cursor); } Action::None }
            A::ExtendDown => { self.moved(true, self.cursor); if !self.move_line(false) { self.cursor = self.line_end(self.cursor); } Action::None }
            A::ExtendLineStart => { self.moved(true, self.cursor); self.cursor = self.line_start(self.cursor); Action::None }
            A::ExtendLineEnd => { self.moved(true, self.cursor); self.cursor = self.line_end(self.cursor); Action::None }
            A::HistoryPrev => { self.history(true); Action::None }
            A::HistoryNext => { self.history(false); Action::None }
            A::PageUp => Action::PageUp,
            A::PageDown => Action::PageDown,
            A::Bottom => Action::Bottom,
            A::Nav => Action::Nav,
            A::BashMode => { self.insert('!'); Action::None }
            // feed_key types the byte itself: the row is what makes "any other character" a fact the
            // list can state, not a behaviour this match has to re-state.
            A::Type => Action::None,
        }
    }
    /// The draft index under a screen cell of the input box (1-based row/col, as mouse reports give them),
    /// or None outside the box's text rows. The prompt's two columns sit before the text.
    pub fn index_at(&self, row: usize, col: usize) -> Option<usize> {
        if !self.drawable() { return None; }
        let (lines, cursor) = self.layout();
        let (first, shown, top) = self.frame_geometry(lines.len(), cursor.0);
        let text_top = top + self.divider();
        if row < text_top || row >= text_top + shown { return None; }
        let visual = first + (row - text_top);
        let starts = self.line_starts();
        let start = *starts.get(visual)?;
        let end = starts.get(visual + 1).copied().unwrap_or(self.chars.len());
        let want = col.saturating_sub(3); // col is 1-based; the prompt takes two cells
        let mut at = start;
        let mut used = 0usize;
        while at < end && self.chars[at] != '\n' {
            let width = cell_width(self.chars[at]);
            if used + width > want { break; }
            used += width;
            at += 1;
        }
        Some(at)
    }
    /// The draft text in `[a, b)`.
    pub fn slice(&self, a: usize, b: usize) -> String {
        let (a, b) = (a.min(self.chars.len()), b.min(self.chars.len()));
        if a >= b { return String::new(); }
        self.chars[a..b].iter().collect()
    }
    /// The cursor, as a draft index.
    pub fn cursor(&self) -> usize { self.cursor }
    /// Replace `[a, b)` with `text` (a dropped path becoming its `[Image #n]`); the cursor lands after it.
    pub fn replace_range(&mut self, a: usize, b: usize, text: &str) {
        let (a, b) = (a.min(self.chars.len()), b.min(self.chars.len()));
        if a > b { return; }
        self.chars.splice(a..b, text.chars());
        self.cursor = a + text.chars().count();
        self.anchor = None;
        self.scroll = None;
    }
    /// Text the host puts in the draft at the cursor (an `[Image #n]` token), as one undo step.
    pub fn insert_text(&mut self, text: &str) {
        let snapshot = self.snapshot();
        self.scroll = None;
        for ch in text.chars() { self.insert(ch); }
        if self.undo.len() == UNDO_MAX { self.undo.remove(0); }
        self.undo.push(snapshot);
        self.redo.clear();
        self.group = None;
        self.group_cursor = self.cursor;
    }
    /// The clipboard's text at the cursor, exactly as a bracketed paste puts one: the selection goes,
    /// its newlines stay lines, and the whole paste is ONE undo step (Ctrl+Z takes all of it back).
    /// The returned span is where it landed, so the host can attach a path to an image in it exactly
    /// as it does for a dropped one (`Action::Pasted`).
    pub fn paste(&mut self, text: &str) -> Action {
        if text.is_empty() { return Action::None; }
        let from = self.selection().map_or(self.cursor, |(a, _)| a);
        self.insert_text(text);
        Action::Pasted(from.min(self.cursor))
    }
    /// A press in the box: the cursor goes there and the selection ends (a drag then extends from it).
    pub fn click(&mut self, index: usize) { self.anchor = None; self.cursor = index.min(self.chars.len()); }
    /// The draft index each visual row of `layout` starts at (same wrapping rule), for drawing a selection
    /// and for turning a mouse position in the box into a draft index.
    pub fn line_starts(&self) -> Vec<usize> {
        let available = self.wrap_width();
        let mut starts = vec![0usize];
        let mut col = 0usize;
        for (index, &ch) in self.chars.iter().enumerate() {
            if ch == '\n' { starts.push(index + 1); col = 0; continue; }
            let width = cell_width(ch);
            if col + width > available && col > 0 { starts.push(index); col = 0; }
            col += width;
        }
        starts
    }
    /// The most draft rows the box shows: what the view asked for (`height`, three) as the floor, and
    /// 30% of the window's rows when that is more (40 rows -> 12, 12 rows -> 3). `row` is the row above
    /// the footer, so `row + 1` is the window's height: the limit follows a resize with no other state.
    /// Never more than the rows above the box's bottom border leave for it and its top border.
    pub fn max_rows(&self) -> usize {
        if self.compact() { return self.height.min(self.row - 1); }
        if self.height < 3 { return self.height; }
        self.height.max((self.row + 1) * 3 / 10).min(self.bottom().saturating_sub(2).max(self.height))
    }
    /// How many visual rows the draft wraps into at `available` cells (the rule `layout` applies).
    fn wrapped_lines(&self, available: usize) -> usize {
        let (mut lines, mut col) = (1usize, 0usize);
        for &ch in &self.chars {
            if ch == '\n' { lines += 1; col = 0; continue; }
            let width = cell_width(ch);
            if col + width > available && col > 0 { lines += 1; col = 0; }
            col += width;
        }
        lines
    }
    fn text_width(&self) -> usize {
        // Leave a cell for the caret even at the end of a full compact line.
        self.width.saturating_sub(BOX_CHROME + usize::from(self.compact()))
    }
    /// If the draft overflows, wrap one cell earlier to leave room for the scrollbar.
    pub fn overflows(&self) -> bool {
        self.wrapped_lines(self.text_width()) > self.max_rows()
    }
    fn wrap_width(&self) -> usize {
        self.text_width().saturating_sub(usize::from(self.overflows()))
    }
    /// Inclusive screen rows of the box. None when not drawn.
    pub fn box_rows(&self) -> Option<(usize, usize)> {
        if !self.drawable() { return None; }
        Some((self.top(), self.bottom()))
    }
    /// The wheel over the box: move the visible lines `rows` up or down, without moving the cursor.
    /// False when the draft fits (nothing to scroll) - the caller then leaves the wheel to the chat.
    pub fn wheel(&mut self, up: bool, rows: usize) -> bool {
        if !self.drawable() { return false; }
        let (lines, cursor) = self.layout();
        let (first, shown, _) = self.frame_geometry(lines.len(), cursor.0);
        if lines.len() <= shown { return false; }
        let last = lines.len() - shown;
        self.scroll = Some(if up { first.saturating_sub(rows) } else { (first + rows).min(last) });
        true
    }
    fn layout(&self) -> (Vec<String>, (usize, usize)) {
        let available = self.wrap_width();
        let mut lines = vec![String::new()];
        let (mut line, mut col) = (0usize, 0usize);
        let mut cursor = (0usize, 0usize);
        for (index, &ch) in self.chars.iter().enumerate() {
            if index == self.cursor { cursor = (line, col); }
            if ch == '\n' {
                lines.push(String::new()); line += 1; col = 0;
            } else {
                let width = cell_width(ch);
                if col + width > available && col > 0 {
                    lines.push(String::new()); line += 1; col = 0;
                    if index == self.cursor { cursor = (line, col); }
                }
                lines[line].push(ch); col += width;
            }
        }
        if self.cursor == self.chars.len() { cursor = (line, col); }
        (lines, cursor)
    }

    /// (First visible draft line, visible rows, first screen row including any divider).
    fn frame_geometry(&self, lines: usize, cursor_line: usize) -> (usize, usize, usize) {
        let shown = lines.clamp(1, self.max_rows().max(1));
        let follow = cursor_line.saturating_sub(shown - 1).min(lines.saturating_sub(shown));
        let first = self.scroll.map(|first| first.min(lines.saturating_sub(shown))).unwrap_or(follow);
        (first, shown, self.bottom().saturating_sub(shown - 1 + 2 * self.divider()))
    }

    fn drawable(&self) -> bool {
        self.width >= 12 && self.height > 0 && (self.compact() || self.bottom() > self.height.min(3) + 1)
    }

    /// Explicit placement avoids saved cursors moving with Windows scrollback.
    pub fn cursor_frame(&self) -> String {
        if !self.drawable() { return String::new(); }
        let (lines, cursor) = self.layout();
        let (first, shown, top) = self.frame_geometry(lines.len(), cursor.0);
        // The wheel moved the cursor's line out of the box: nothing to place (render hid the cursor).
        if cursor.0 < first || cursor.0 >= first + shown { return String::new(); }
        format!("\x1b[{};{}H", top + self.divider() + cursor.0 - first, self.left(cursor.0) + 1 + cursor.1)
    }
    /// Where a draft line's text starts: after `❯ ` on the first line, and under it on the others.
    fn left(&self, _line: usize) -> usize { BOX_LEFT }

    fn render_surroundings(&self, frame: &mut String, top: usize) {
        for (offset, row) in self.queued_rows().iter().enumerate() {
            frame.push_str(&format!("\x1b[{};1H\x1b[2K{row}", self.out_bottom() + 1 + offset));
        }
        // Between the status line (left alone: the ticker owns it) and the top divider.
        for row in self.status_row() + 1..top {
            frame.push_str(&format!("\x1b[{row};1H\x1b[2K"));
        }
        // Session-status-content, the row between the box and the footer: the build loader while a
        // build is in flight (it replaces the notice), the standing notice otherwise, nothing when
        // there is neither - and then the box's bottom border takes the row, which is what `bottom`
        // and `out_bottom` account for. Drawn before the box, so a shrinking box never erases it.
        // The rows below the box, bottom up: the session-status-content line, then the self-wake fact,
        // then the session status bar (the footer). Erased first, because a row that stops having a fact
        // must lose its text: the wake line disappears when the last wake fires.
        for row in self.bottom() + 1..self.footer_row() {
            frame.push_str(&format!("\x1b[{row};1H\x1b[2K"));
        }
        let session = self.session_content();
        if !session.is_empty() {
            frame.push_str(&format!("\x1b[{};1H\x1b[2K{session}", self.session_row()));
        }
        let wakes = self.wakes_content();
        if !wakes.is_empty() {
            frame.push_str(&format!("\x1b[{};1H\x1b[2K{wakes}", self.wakes_row()));
        }
        // The spawned-agents strip: between the wake row and the session-status-content row. Drawn from the
        // same rows `editor_state` answers with, so the rows a client reads and the rows a terminal shows
        // cannot disagree.
        let strip = self.children_row();
        for (offset, row) in self.children_content().iter().enumerate() {
            let at = strip + offset;
            if row.is_empty() || at == 0 || at > self.footer_row() { continue; }
            frame.push_str(&format!("\x1b[{at};1H\x1b[2K{row}"));
        }
    }

    /// The input box below the status line: a rounded border, `❯ ` on the first draft row, the
    /// draft wrapped inside it. Only the reserved rows are erased; the output scroll region never
    /// moves when Enter is pressed.
    pub fn render(&self) -> String {
        if !self.drawable() {
            // A CONSOLE TOO SHORT FOR THE BOX STILL HAS ITS STATUS BAR (Fable, 03/12). Below the rows
            // the frame needs, this used to return nothing at all: the node wrote a 40-row frame into
            // a 3-row terminal, the terminal clamped every row past the last onto the last, and
            // whichever writer went last owned the session status bar - measured idle, no key sent,
            // the bar rewritten at row 40 / column 77 of a 60x3 window every two seconds.
            //
            // The frame is laid out for the rows the console HAS now, so the ONE row that must
            // survive is drawn here at every height: the bar, at the last row and the console's
            // width. Nothing else of the box is: the rows above it are the transcript's (the pinned
            // request on the first of them), the session-status line and the self-wake row have no
            // row of their own down there, and the run's status line gives way (the host's ticker is
            // gated on the same floor, `wa-capabilities`'s `status_line_has_a_row`).
            return format!("\x1b[?25l{}", self.footer_frame());
        }
        let (lines, cursor) = self.layout();
        let starts = self.line_starts();
        let (first, shown, top) = self.frame_geometry(lines.len(), cursor.0);
        let items = self.menu_items();
        let mut frame = String::from("\x1b[?25l");
        let border = if self.bash { BASH } else { BORDER };
        if !self.compact() {
            self.render_surroundings(&mut frame, top);
            frame.push_str(&format!("\x1b[{top};1H\x1b[2K{border}{}{RESET}", "\u{2500}".repeat(self.width)));
        }
        let text_top = top + self.divider();
        for visual in 0..shown {
            let index = first + visual;
            let text = lines.get(index).map(String::as_str).unwrap_or("");
            frame.push_str(&format!("\x1b[{};1H\x1b[2K", text_top + visual));
            if index == 0 && self.bash { frame.push_str(&format!("{BASH}\x1b[1m!{RESET} ")); }
            else { frame.push_str(if index == 0 { PROMPT } else { "  " }); }
            if self.chars.is_empty() && index == 0 {
                let placeholder = if self.bash { BASH_PLACEHOLDER } else { PLACEHOLDER };
                let hint: String = clip_cells(placeholder, self.width.saturating_sub(BOX_CHROME));
                frame.push_str(&format!("{HINT}{hint}{RESET}"));
            } else if let Some((a, b)) = self.selection() {
                // The selection, drawn in reverse video over the characters it covers on this row.
                let start = starts.get(index).copied().unwrap_or(0);
                let mut at = start;
                for ch in text.chars() {
                    while at < self.chars.len() && self.chars[at] == '\n' && ch != '\n' { at += 1; }
                    let inside = at >= a && at < b;
                    if inside { frame.push_str("\x1b[7m"); }
                    frame.push(ch);
                    if inside { frame.push_str("\x1b[27m"); }
                    at += 1;
                }
            } else {
                frame.push_str(text);
            }
        }
        // The scrollbar, when the draft has more rows than the box: the transcript's own bar
        // (`scroll::bar`: same track, thumb and colours) on the box's last column, one cell per row.
        if lines.len() > shown {
            let bar = crate::scroll::bar::Bar::new(shown, lines.len(), first);
            for (visual, (glyph, colour)) in bar.cells().into_iter().enumerate() {
                frame.push_str(&format!("\x1b[{};{}H{colour}{glyph}{RESET}", text_top + visual, self.width));
            }
        }
        if !self.compact() {
            frame.push_str(&format!("\x1b[{};1H\x1b[2K{border}{}{RESET}", self.bottom(), "\u{2500}".repeat(self.width)));
        }
        // The footer under the box, and the slash menu above the input, opening upward toward the chat.
        frame.push_str(&self.footer_frame());
        if !items.is_empty() { self.menu_plan(&items, top).paint(&mut frame, &self.menu); }
        if cursor.0 >= first && cursor.0 < first + shown {
            frame.push_str(&format!("\x1b[{};{}H", text_top + cursor.0 - first, self.left(cursor.0) + 1 + cursor.1));
            frame.push_str("\x1b[?25h");
        }
        frame
    }

    /// The footer under the box: hints or the last run's numbers on the left, the model on the
    /// right. ONE composer, so the row the full frame draws and the row a console too short for the
    /// box draws cannot disagree about the bar.
    ///
    /// By CELLS, never by characters: this row carries Nerd Font icons and the footer's own number
    /// runs, and a row one cell too wide WRAPS - which moves the box and the chat above it (Victor,
    /// 19/11: the bounce is the row under the box changing height). The right part is placed at
    /// `width - its own width + 1`, which is only inside the terminal because the editor's width is
    /// the console's at every height (`wa-capabilities`'s `editor_geometry`).
    ///
    /// The footer is the SESSION STATUS BAR and nothing else: a transient message has the transcript's
    /// own row at the top of the window (`wa_term::transcript`'s notice row), so the row a reader
    /// watches for the run's numbers is never taken by a message (Victor, 23/11 11:20Z).
    fn footer_frame(&self) -> String {
        let right: String = clip_cells(&self.footer_right, self.width / 2);
        let right_width: usize = visible_cells(&right);
        let room = self.width.saturating_sub(right_width + if right.is_empty() { 0 } else { 1 });
        let bash_hint = BASH_FOOTER.to_string();
        let (color, text) = if self.bash { (BASH, &bash_hint) } else { (HINT, &self.footer) };
        let footer: String = clip_cells(text, room);
        let mut frame = format!("\x1b[{};1H\x1b[2K{color}{footer}{RESET}", self.footer_row());
        if !right.is_empty() {
            frame.push_str(&format!("\x1b[{};{}H{MODEL}{right}{RESET}", self.footer_row(), self.width - right_width + 1));
        }
        frame
    }
}

/// `❯ ` before the draft (Claude Code's prompt glyph, U+276F: three bytes, one cell); no side
/// borders and no padding - a divider above and below.
pub const PROMPT: &str = "\u{276f} ";
const BOX_LEFT: usize = 2;
const BOX_CHROME: usize = BOX_LEFT;
const BORDER: &str = "\x1b[38;2;136;136;136m";
/// Bash mode's colour: Claude Code's pink.
const BASH: &str = "\x1b[38;2;253;93;177m";
const BASH_PLACEHOLDER: &str = "Run a shell command";
const BASH_FOOTER: &str = "! for bash mode \u{b7} output goes into the context, no model turn \u{b7} esc to exit";
const HINT: &str = "\x1b[38;2;119;119;119m";
const SELECTED: &str = "\x1b[38;2;177;185;249m";
const MODEL: &str = "\x1b[38;2;153;153;153m";
const RESET: &str = "\x1b[0m";
const QUEUED: &str = "\x1b[38;2;215;119;87m";
/// The session-status-content row's notice colour: the view's `warning` role, in Rust because this
/// renderer draws that row when the native editor owns the screen.
const NOTICE_ROW: &str = crate::build_status::NOTICE;
/// `/vault <name> <value>` carries a key (lua/core/keys.lua): it is submitted, never kept for Up to
/// bring back. A bare `/vault <name>` holds nothing secret and is kept like any command.
pub fn carries_secret(line: &str) -> bool {
    let line = line.trim_start();
    line.strip_prefix("/vault").map(|rest| rest.starts_with(char::is_whitespace)
        && (rest.contains(':') || rest.split_whitespace().nth(1).is_some())).unwrap_or(false)
}

/// The most queued lines listed above the status line; the last row counts any beyond.
const QUEUED_MAX: usize = 3;
const PLACEHOLDER: &str = "Type a message, or / for commands";

/// One row of a panel's list.
///
/// `heading` is the name of the group this row STARTS (`/mcp`'s "wasm-agent built-in MCPs", "User MCPs"):
/// the renderer draws it as a row of its own, above this one, and no key ever selects it - the letters and
/// digits a page offers index OPTIONS, and a heading is not one.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PanelOption {
    pub label: String,
    pub hint: String,
    pub heading: Option<String>,
    /// What a CLICK on this row puts on the clipboard (`copy` in the spec): the full id behind a
    /// shortened row, a path, a command. None on every page that did not ask for one.
    pub copy: Option<String>,
}

/// What a row of a panel is, for the pointer: an option, or a line of a copy fence.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Hit { Option(usize), Line(usize) }

/// A panel over the bottom of the screen, the way Claude Code shows `/model` or `/usage`: a title, a
/// few lines, then a list to pick from or a field to type in, and Esc closes it. Lua describes it
/// (`host.panel`) and gets back what the reader chose; while it is open every keystroke is its own.
///
/// A secret field shows bullets and nothing else, never enters the editor's history and never
/// reaches the transcript: its text goes only into the result handed to the caller.
#[derive(Default)]
pub struct Panel {
    pub title: String, pub lines: Vec<String>, pub options: Vec<PanelOption>, pub selected: usize,
    /// Whether the rows are numbered. A menu is numbered; a page of groups is not (`/mcp`'s list, 24/11:
    /// "no numbering" - the number in front of a row is one thing the operator asked to be rid of).
    pub numbered: bool,
    /// A page taking the whole terminal, not just the box. Its optional read-only
    /// transcript has its own scroll position, never the chat's.
    fullscreen: bool,
    history: Option<crate::transcript::Transcript>,
    history_rows: Vec<String>,
    menu: Menu,
    pub input: Option<bool>, pub placeholder: String, pub hint: String,
    /// A field that keeps its spaces: what an `input: "line"` page types into. A `text` field drops
    /// whitespace (it has always been a name, a key or a path); a message draft is a sentence, and a
    /// sentence typed into a field that eats its spaces is not editable at all.
    pub spaces: bool,
    /// The letters a page offers as shortcuts, with the 1-based option each one means
    /// (`{"e": 2}`). Opt-in per page, so no other panel's keys change: pressing a letter on a list
    /// that did not name it still does nothing.
    pub keys: Vec<(u8, usize)>,
    /// The letters a page names as an ACTION rather than a row (`{"c": "copy"}`): pressing one asks
    /// the caller for it - `{"action": "key", "key": "copy", "index": <the row the reader was on>}`
    /// - and the panel is NOT finished by it, because the list is still there to pick from.
    pub key_actions: Vec<(u8, String)>,
    /// What a click on each of `lines` copies (`{"text": ..., "copy": ...}` in the spec): a COPY FENCE, the
    /// one the chat draws (`┌─ ⧉ title`, Victor's copy fence law 29/11). Parallel to `lines`; None for a
    /// line that copies nothing, which is every line a page gives as a plain string.
    pub line_copies: Vec<Option<String>>,
    text: Vec<char>, escape: Vec<u8>, paste: bool, utf8: Vec<u8>,
    pub result: Option<serde_json::Value>, pub width: usize, pub rows: usize,
}

impl Panel {
    pub fn from_spec(spec: &serde_json::Value, width: usize, rows: usize) -> Panel {
        let text = |key: &str| spec.get(key).and_then(|v| v.as_str()).unwrap_or("").to_string();
        // A line is a string, or `{"text", "copy"}`: a row of a copy fence, which a click (or Ctrl+Y) copies.
        let (lines, line_copies): (Vec<String>, Vec<Option<String>>) = spec.get("lines").and_then(|v| v.as_array())
            .map(|a| a.iter().map(|l| match l.as_str() {
                Some(text) => (text.to_string(), None),
                None => (l.get("text").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    l.get("copy").and_then(|v| v.as_str()).filter(|text| !text.is_empty()).map(str::to_string)),
            }).unzip()).unwrap_or_default();
        // One row, with the group it may START (`heading`): the renderer draws that name as a row of its
        // own above this one, and no key selects it. The field is absent on every page that has groups of
        // one, which is every page but `/mcp`'s list.
        let options: Vec<PanelOption> = spec.get("options").and_then(|v| v.as_array()).map(|a| a.iter().map(|o|
            PanelOption {
                label: o.get("label").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                hint: o.get("hint").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                // An EMPTY heading is kept: it is the blank row that sets a block of rows apart from the group
                // above it, and dropping it here would put the folded rows back among the connectors.
                heading: o.get("heading").and_then(|v| v.as_str()).map(str::to_string),
                copy: o.get("copy").and_then(|v| v.as_str()).filter(|text| !text.is_empty()).map(str::to_string),
            }).collect()).unwrap_or_default();
        // A page that does not say is numbered: every panel that existed before this field was one.
        let numbered = spec.get("numbered").and_then(|v| v.as_bool()).unwrap_or(true);
        let input = match spec.get("input").and_then(|v| v.as_str()) {
            Some("secret") => Some(true),
            Some("text") => Some(false),
            // A line of prose: spaces kept, Enter submits - the field `docs/APPROVE.md`'s edit page
            // needs, because a draft with its spaces removed is a different message.
            Some("line") => Some(false),
            _ => None,
        };
        let spaces = spec.get("input").and_then(|v| v.as_str()) == Some("line");
        // A page that starts with text already in its field (an edit in place, not a blank prompt).
        // A carriage return is dropped for the same reason the field is one line: it renders nothing
        // and would only be backspaced away.
        let value: Vec<char> = spec.get("value").and_then(|v| v.as_str()).unwrap_or("")
            .chars().filter(|c| *c != '\r' && (!c.is_control() || *c == '\n')).collect();
        // The letter shortcuts a page names, and only those: an entry that points at no option on
        // the page is dropped rather than made into a keystroke that does nothing.
        let keys: Vec<(u8, usize)> = spec.get("keys").and_then(|v| v.as_object()).map(|object| object
            .iter()
            .filter_map(|(letter, index)| {
                let byte = letter.as_bytes();
                let option = index.as_u64()? as usize;
                if byte.len() != 1 || option == 0 { return None; }
                Some((byte[0].to_ascii_lowercase(), option))
            })
            .collect()).unwrap_or_default();
        let key_actions: Vec<(u8, String)> = spec.get("keys_action").and_then(|v| v.as_object())
            .map(|object| object.iter().filter_map(|(letter, action)| {
                let byte = letter.as_bytes();
                if byte.len() != 1 { return None; }
                let name = action.as_str()?.to_string();
                if name.is_empty() { return None; }
                Some((byte[0].to_ascii_lowercase(), name))
            }).collect()).unwrap_or_default();
        let selected = spec.get("selected").and_then(|v| v.as_u64()).map(|n| (n as usize).saturating_sub(1)).unwrap_or(0)
            .min(options.len().saturating_sub(1));
        let hint = match text("hint") {
            h if !h.is_empty() => h,
            _ if input.is_some() => "Enter to save \u{b7} Esc to cancel".into(),
            _ if !options.is_empty() => "\u{2191}\u{2193} to move \u{b7} Enter to select \u{b7} Esc or \u{2190} to go back".into(),
            _ => "Esc or \u{2190} to go back".into(),
        };
        let fullscreen = spec.get("fullscreen").and_then(|v| v.as_bool()).unwrap_or(false);
        Panel { title: text("title"), lines, options, selected, numbered, fullscreen, input, placeholder: text("placeholder"), hint,
            spaces, keys, key_actions, line_copies, text: value, width, rows, ..Default::default() }
    }

    pub fn pasting(&self) -> bool { self.paste }

    /// The title, hint, dividers and field stay put. Only the body scrolls. Count the
    /// actual blanks and headings, not just options: both take space on the track.
    pub fn height(&self) -> usize {
        if self.fullscreen { return self.rows; }
        let extra = if self.input.is_some() { 2 } else if self.options.is_empty() { 0 } else {
            let headings: usize = self.options.iter().enumerate().filter_map(|(i, option)| {
                option.heading.as_ref().map(|h| usize::from(i > 0) + usize::from(!h.is_empty()))
            }).sum();
            1 + headings + self.options.len().min(PANEL_OPTIONS)
        };
        (6 + self.lines.len() + extra).min(self.rows.saturating_sub(2))
    }

    pub(crate) fn resize(&mut self, width: usize, rows: usize) {
        self.width = width;
        self.rows = rows;
        self.menu.clear_pointer();
        if !self.options.is_empty() { self.menu.first = None; }
    }

    pub(crate) fn take_copy(&mut self, byte: u8) -> Option<String> { self.menu.take_copy(byte) }

    fn finish(&mut self, value: serde_json::Value) { self.result = Some(value); }
    /// A lone Esc: back to the chat.
    pub fn escape(&mut self) { self.escape.clear(); self.finish(serde_json::json!({"action": "cancel"})); }

    pub fn feed(&mut self, byte: u8) {
        self.menu.clear_pointer();
        if !self.escape.is_empty() {
            self.escape.push(byte);
            if discard_long_control(&mut self.escape, byte) { return; }
            if slash_key(&self.escape) { self.escape.clear(); self.feed(b'/'); return; }
            let sequence = self.escape.clone();
            // The page's keys are rows of the same table (`keymap`, surface Panel): an exact sequence is its act,
            // an unknown one is swallowed to its final byte and never typed into the field.
            if let Some(act) = keymap::panel_seq(&sequence) { self.escape.clear(); self.perform(act, byte); return; }
            if sequence.len() == 2 && !matches!(byte, b'[' | b'O') { self.escape.clear(); return; } // Alt+key: ignored
            if sequence.len() >= 3 && (0x40..=0x7e).contains(&byte) { self.escape.clear(); return; }
            return;
        }
        if byte == 0x1b { self.escape.push(byte); return; } // the first byte of every sequence
        if let Some(act) = keymap::panel_byte(byte) { self.perform(act, byte); return; }
        // A page with no field offers its options: 1-9, and the letters the page itself named. With a
        // field, every printable byte is the text being typed.
        if self.input.is_none() {
            if let Some(act) = keymap::panel_digit(byte) { self.perform(act, byte); return; }
            // `key_actions` counts too: a page whose letters are ACTIONS (`c` copies, `r` renames) has
            // named its letters just as much as one whose letters pick rows.
            if !self.options.is_empty() || !self.key_actions.is_empty() {
                if let Some(act) = keymap::panel_letter() { self.perform(act, byte); return; }
            }
        }
        if byte < 32 || byte == 127 { return; }
        if self.input.is_none() { return; }
        self.utf8.push(byte);
        match std::str::from_utf8(&self.utf8) {
            // `spaces` is the difference between a field for a name and a field for a sentence: a
            // draft's spaces are part of the message.
            Ok(text) => {
                let chars: Vec<char> = if self.spaces { text.chars().filter(|c| !c.is_control()).collect() }
                    else { text.chars().filter(|c| !c.is_whitespace()).collect() };
                self.utf8.clear();
                self.text.extend(chars);
            }
            Err(error) if error.error_len().is_some() || self.utf8.len() > 4 => self.utf8.clear(),
            Err(_) => {}
        }
    }

    /// What a row of the table says a key does to this page. Exhaustive, as the draft's own match is.
    fn perform(&mut self, act: keymap::PanelAct, byte: u8) {
        use keymap::PanelAct as A;
        // Fleet does not number its rows. Loading and status pages are not
        // answers, and a pasted digit must never open a session.
        if self.fullscreen && matches!(act, A::ChooseDigit) { return; }
        if let Some(history) = self.history.as_mut() {
            match act {
                A::Choose => return history.sync(),
                A::Back => return self.finish(serde_json::json!({"action":"back"})),
                _ => {}
            }
        }
        match act {
            A::PageUp | A::PageDown => self.scroll_by_key(act == A::PageUp, true),
            A::Prev | A::Next if self.options.is_empty() || self.history.is_some() => {
                self.scroll_by_key(act == A::Prev, false);
            }
            A::Prev | A::Next => {
                let n = self.options.len();
                self.selected = if act == A::Prev { (self.selected + n - 1) % n } else { (self.selected + 1) % n };
                self.menu.first = None;
            }
            A::Back => { if self.text.is_empty() { self.escape(); } } // Left goes back unless a field has text
            A::Choose => {
                if self.input.is_some() {
                    let text: String = self.text.iter().collect();
                    self.finish(serde_json::json!({"action": "submit", "text": text.trim()}));
                } else if !self.options.is_empty() {
                    // A manual scroll can leave just the explanatory text visible. Never
                    // activate an invisible choice: the first Enter brings the marker back.
                    if self.menu.first.is_some() && !self.plan().rows.iter().any(|(_, hit)| *hit == Some(Hit::Option(self.selected))) {
                        self.menu.first = None;
                        return;
                    }
                    self.finish(serde_json::json!({"action": "select", "index": self.selected + 1}));
                } else if !self.fullscreen {
                    self.escape(); // a panel that only shows something: Enter closes it too
                }
            }
            A::Cancel => self.escape(),
            A::ChooseDigit => {
                let index = (byte - b'0') as usize;
                if index <= self.options.len() {
                    self.selected = index - 1;
                    self.finish(serde_json::json!({"action": "select", "index": index}));
                }
            }
            // A letter this page named as a shortcut (`keys`): [e] edits, [r] rejects, and a letter no
            // page named is still not a key.
            A::ChooseLetter => {
                let letter = byte.to_ascii_lowercase();
                if let Some((_, index)) = self.keys.iter().find(|(named, _)| *named == letter) {
                    if *index >= 1 && *index <= self.options.len() {
                        self.selected = index - 1;
                        self.finish(serde_json::json!({"action": "select", "index": *index}));
                    }
                } else if let Some((_, action)) = self.key_actions.iter().find(|(named, _)| *named == letter) {
                    // An ACTION letter: the reader asked for something to happen to the row they are on,
                    // not to pick it. It finishes the page like every other answer - a panel that keeps
                    // drawing while its answer is already with the caller reads keys and does nothing
                    // (measured: Esc and Enter were swallowed after `c`). The caller re-opens the list
                    // when it wants the reader back on it.
                    self.finish(serde_json::json!({"action": "key", "key": action,
                        "index": self.selected + 1}));
                }
            }
            A::Backspace => { if self.input.is_some() { self.text.pop(); } }
            A::ClearField => { if self.input.is_some() { self.text.clear(); } }
            // Ctrl+Y: what the page offers to copy - the row the reader is on when it carries an id, else
            // the page's copy fence. Answered as the copy key, so the caller has one path for both.
            A::Copy => {
                let row = self.options.get(self.selected).is_some_and(|option| option.copy.is_some());
                let line = self.line_copies.iter().position(Option::is_some);
                if row {
                    self.finish(serde_json::json!({"action": "key", "key": "copy", "index": self.selected + 1}));
                } else if let Some(line) = line {
                    self.finish(serde_json::json!({"action": "key", "key": "copy", "index": self.selected + 1, "line": line + 1}));
                }
            }
        }
    }

    /// One plan for rendering, pointer selection and click targets. Flatten the body
    /// before taking its window so even a page made entirely of lines can scroll.
    fn plan(&self) -> Plan {
        let w = self.width.max(1);
        let height = self.height();
        let inner = if self.fullscreen { height } else { height.saturating_sub(2) };
        let top = if self.fullscreen { 1 } else { self.rows.saturating_sub(inner) };
        let mut rows: Vec<Row> = Vec::new();
        let mut body: Vec<Row> = Vec::new();
        let mut footer: Vec<Row> = Vec::new();
        let mut cursor = None;
        let mut focus = 0;
        let gap = !self.fullscreen && inner >= 5 + 2 * usize::from(self.input.is_some());
        let fit = |text: &str| {
            let mut out = String::new(); let mut used = 0; let mut sequence = false;
            for ch in text.chars() {
                if sequence { out.push(ch); if ch.is_ascii_alphabetic() { sequence = false; } continue; }
                if ch == '\x1b' { out.push(ch); sequence = true; continue; }
                let cw = cell_width(ch); if used + cw > w { break; } out.push(ch); used += cw;
            }
            if out.contains('\x1b') { out.push_str(RESET); }
            out
        };
        let field = usize::from(self.input.is_some());
        if self.fullscreen || inner >= field + 2 {
            let colour = if self.fullscreen { PANEL } else { "" };
            rows.push((format!("{colour}\x1b[1m{}{RESET}", fit(&self.title)), None));
            if gap { rows.push(Default::default()); }
        }
        if self.history.is_some() {
            body.extend(self.history_rows.iter().map(|text| (text.clone(), None)));
        } else {
            for (index, text) in self.lines.iter().enumerate() {
                let copies = self.line_copies.get(index).is_some_and(Option::is_some);
                let mut shown = fit(text);
                if copies {
                    if let Some((row, _)) = crate::transcript::icon_after_corner(&shown) { shown = fit(&row); }
                }
                body.push((shown, copies.then_some(Hit::Line(index))));
            }
        }
        if let Some(secret) = self.input {
            if gap { footer.push(Default::default()); }
            let (text, col) = if self.text.is_empty() {
                (format!("{PROMPT}{HINT}{}{RESET}", self.placeholder), 2)
            } else if secret {
                let n = self.text.len();
                let dots = n.min(w.saturating_sub(20));
                (format!("{PROMPT}{}{HINT} ({n} characters){RESET}", "•".repeat(dots)), 2 + dots)
            } else {
                // Phone-sized fields edit at the end. Keep the newest cells and a cursor slot.
                let mut start = 0;
                if w < 48 {
                    let mut room = w.saturating_sub(BOX_LEFT + 1);
                    for (i, &ch) in self.text.iter().enumerate().rev() {
                        let cells = cell_width(ch);
                        if cells > room { start = i + 1; break; }
                        room -= cells;
                    }
                }
                let shown = fit(&format!("{PROMPT}{}", self.text[start..].iter().collect::<String>()));
                let used = visible_cells(&shown);
                (shown, used)
            };
            cursor = Some((footer.len(), (col + 1).min(w)));
            footer.push((fit(&text), None));
        } else if !self.options.is_empty() {
            if gap { body.push(Default::default()); }
            let label_width = self.options.iter().map(|o| o.label.chars().count()).max().unwrap_or(0) + 2;
            let digits = self.options.len().to_string().len();
            for (index, option) in self.options.iter().enumerate() {
                if let Some(heading) = option.heading.as_deref() {
                    if self.fullscreen { body.push((format!("{PANEL}{}{RESET}", fit(heading)), None)); }
                    else {
                        if index > 0 { body.push(Default::default()); }
                        if !heading.is_empty() { body.push((fit(heading), None)); }
                    }
                }
                let active = index == self.selected;
                if active { focus = body.len(); }
                let mark = if active { "❯" } else { " " };
                let head = if self.fullscreen { format!("{mark} {}  ", option.label) }
                    else if self.numbered { format!("{mark} {:>digits$}. {:<label_width$}", index + 1, option.label) }
                    else { format!("{mark} {:<label_width$}", option.label) };
                let head = fit(&head);
                let tail = clip_cells(&option.hint, w.saturating_sub(visible_cells(&head)));
                let line = if active { format!("{SELECTED}{head}{tail}{RESET}") }
                    else { format!("{head}{HINT}{tail}{RESET}") };
                body.push((line, Some(Hit::Option(index))));
            }
        }
        let hint = inner >= field + 3 || (self.fullscreen && inner >= 2);
        if gap { footer.push(Default::default()); }
        let offset = rows.len();
        let track = inner.saturating_sub(offset + footer.len() + usize::from(hint));
        let follow = focus.saturating_sub(if self.fullscreen { track / 2 } else { track.saturating_sub(1) });
        let first = self.menu.first.unwrap_or(follow).min(body.len().saturating_sub(track));
        let bar = self.history.as_ref().and_then(|h| h.bar()).unwrap_or(Bar::new(track, body.len(), first));
        rows.extend(body.into_iter().skip(first).take(track));
        rows.resize_with(offset + track, Default::default);
        if let Some((row, _)) = &mut cursor { *row += top + rows.len(); }
        rows.extend(footer);
        if hint {
            let mut text = self.hint.clone();
            if bar.scrolling() && !self.options.is_empty() {
                let count = format!("{}/{}", self.selected + 1, self.options.len());
                text = if self.fullscreen { format!("{count}  {text}") } else { format!("{text} · {count}") };
            }
            rows.push((format!("{HINT}{}{RESET}", fit(&text)), None));
        }
        rows.truncate(inner);
        Plan { top, width: w, rows, cursor, offset, bar }
    }

    fn scroll_by_key(&mut self, up: bool, page: bool) {
        let bar = self.plan().bar;
        let step = if page { crate::transcript::page_step(bar.track) } else { 1 };
        let delta = if up { -step } else { step };
        if let Some(history) = self.history.as_mut() { history.page(-delta); }
        else { self.scroll_to(bar.first.saturating_add_signed(delta).min(bar.total.saturating_sub(bar.track))); }
    }

    fn scroll_to(&mut self, first: usize) {
        self.menu.first = Some(first);
        // Keep Enter on a visible option when the window moves past the marker.
        if !self.options.is_empty() {
            let plan = self.plan();
            if let Some(nearest) = plan.rows.iter().filter_map(|(_, hit)| match hit {
                Some(Hit::Option(i)) => Some(*i), _ => None,
            }).min_by_key(|i| i.abs_diff(self.selected)) { self.selected = nearest; }
        }
    }

    pub(crate) fn mouse(&mut self, event: Mouse) -> Response {
        if self.result.is_some() { return Response::Handled; }
        let plan = self.plan();
        match self.menu.mouse(event, &plan) {
            Response::Scroll(first) => {
                if let Some(history) = self.history.as_mut() { history.page(plan.bar.first as isize - first as isize); }
                else { self.scroll_to(first); }
            }
            Response::Click(row) => { self.click(row); }
            answer => return answer,
        }
        Response::Handled
    }

    /// Which option a screen row (1-based) is, when it is one: what a click on this panel means.
    pub fn option_at(&self, screen_row: usize) -> Option<usize> {
        match self.hit_at(screen_row)? { Hit::Option(index) => Some(index), Hit::Line(_) => None }
    }

    fn hit_at(&self, screen_row: usize) -> Option<Hit> {
        if self.fullscreen { return None; }
        let plan = self.plan();
        plan.rows.get(screen_row.checked_sub(plan.top)?).and_then(|(_, hit)| *hit)
    }

    /// The text a click on this row copies, when the page gave that row one (`copy` in the spec): an
    /// option's id, or a copy fence's text.
    pub fn copy_at(&self, screen_row: usize) -> Option<String> {
        match self.hit_at(screen_row)? {
            Hit::Option(index) => self.options.get(index).and_then(|option| option.copy.clone()),
            Hit::Line(index) => self.line_copies.get(index).cloned().flatten(),
        }
    }

    /// A press on the page (Victor 29/11: /sessions click-to-copy, /login's link in a copy fence). A row that
    /// copies something answers the page the way its copy KEY does - `{"action": "key", "key": "copy", ...}` -
    /// so the caller copies and says so on its own page, by one path. `true` when the press was an answer.
    pub fn click(&mut self, screen_row: usize) -> bool {
        if self.result.is_some() { return false; }
        match self.hit_at(screen_row) {
            Some(Hit::Option(index)) if self.options.get(index).is_some_and(|option| option.copy.is_some()) => {
                self.selected = index;
                self.finish(serde_json::json!({"action": "key", "key": "copy", "index": index + 1, "via": "click"}));
                true
            }
            Some(Hit::Line(index)) if self.line_copies.get(index).is_some_and(Option::is_some) => {
                self.finish(serde_json::json!({"action": "key", "key": "copy", "index": self.selected + 1,
                    "line": index + 1, "via": "click"}));
                true
            }
            _ => false,
        }
    }

    /// A live refresh must not reset a split escape sequence or the reader's
    /// scrollback. Only the peer's new rows cross the wire after initial replay.
    pub fn refresh(&mut self, old: Option<Panel>, spec: &serde_json::Value) {
        if let Some(old) = old.filter(|p| p.fullscreen == self.fullscreen && spec["refresh"] == true) {
            self.menu = old.menu;
            self.escape = old.escape;
            self.paste = old.paste;
            self.history = old.history;
        }
        if self.fullscreen && spec["watch"] == true {
            let history = self.history.get_or_insert_with(Default::default);
            for line in &self.lines {
                history.block(false);
                history.write(&format!("{line}\n"));
            }
        }
    }

    pub fn frame(&mut self) -> String {
        if let Some(history) = self.history.as_mut() {
            let room = self.rows.saturating_sub(2);
            if room > 0 { self.history_rows = history.view(self.width.max(1), room); }
        }
        self.render()
    }

    pub fn render(&self) -> String {
        let plan = self.plan();
        let mut frame = String::from("\x1b[?25l");
        if !self.fullscreen && self.height() >= 2 {
            let divider = format!("{PANEL}{}{RESET}", "─".repeat(plan.width));
            for row in [plan.top - 1, self.rows] { frame.push_str(&format!("\x1b[{row};1H\x1b[2K{divider}")); }
        }
        plan.paint(&mut frame, &self.menu);
        if let Some((row, col)) = plan.cursor.filter(|(row, _)| plan.contains(*row)) {
            frame.push_str(&format!("\x1b[{row};{col}H\x1b[?25h"));
        }
        frame
    }
}

/// The most options a panel lists at once (a long model list scrolls).
const PANEL_OPTIONS: usize = 10;
const PANEL: &str = "\x1b[38;2;177;185;249m";

pub fn cell_width_of(ch: char) -> usize { cell_width(ch) }

/// The terminal cells `text` takes on screen: every character's width, escape sequences
/// counting none. The one measure of what "fits" means, beside the clip that enforces it.
pub fn visible_cells(text: &str) -> usize {
    let mut total = 0usize;
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' {
            if chars.peek() == Some(&'[') {
                chars.next();
                for c in chars.by_ref() { if ('@'..='~').contains(&c) { break; } }
            }
            continue;
        }
        total += cell_width(ch);
    }
    total
}

/// A right-to-left carousel: `text` sliding leftwards inside `room` cells, `phase` cells further along
/// each tick. The window walks the text and a three-cell gap, so after the last word there is a blank
/// before it starts again - a commentary wider than its row keeps moving, one that FITS ITS ROW SITS STILL
/// (there is nothing to read that the row does not already show). Never a newline, never more than `room`
/// cells: that is the `Status` block kind's contract (`crate::blocks`), and it is why a strip row's height
/// can never change.
pub fn carousel(text: &str, room: usize, phase: usize) -> String {
    if room == 0 { return String::new(); }
    let chars: Vec<char> = text.chars().collect();
    if chars.iter().map(|&ch| cell_width(ch)).sum::<usize>() <= room { return text.to_string(); }
    let period = chars.len() + CAROUSEL_GAP;
    let mut out = String::new();
    let mut used = 0usize;
    let mut at = phase % period;
    while used < room {
        let offset = at % period;
        let ch = if offset < chars.len() { chars[offset] } else { ' ' };
        let width = cell_width(ch);
        if used + width > room { break; }
        out.push(ch);
        used += width;
        at += 1;
    }
    out
}

/// The blank a carousel shows between the end of a commentary and its repeat: three cells, so two
/// sentences sliding past each other are never read as one.
const CAROUSEL_GAP: usize = 3;

pub fn clip_cells(text: &str, room: usize) -> String {
    let total = visible_cells(text);
    if total <= room { return text.to_string(); }
    let mut out = String::new(); let mut used = 0;
    let mut open_colour = false;
    let mut chars = text.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' {
            open_colour = true;
            out.push(ch);
            if chars.peek() == Some(&'[') {
                out.push(chars.next().unwrap());
                for c in chars.by_ref() { out.push(c); if ('@'..='~').contains(&c) { break; } }
            }
            continue;
        }
        let width = cell_width(ch);
        if used + width + 1 > room { break; }
        out.push(ch); used += width;
    }
    if room > 0 {
        out.push('\u{2026}');
        // The row was cut while a colour was open: close it AFTER the ellipsis, or the terminal paints
        // the mark - and whatever is drawn beside it - in a colour the row no longer claims.
        if open_colour { out.push_str(RESET); }
    }
    out
}

/// `text` cut to `room` terminal cells, ending in `…` when it was cut.
///
/// An escape sequence takes ZERO cells and is never cut in half: the footer can carry colour now
/// (the context ball's level, lua/core/cli_view.lua), and counting its bytes as characters would
/// clip a row that fits the terminal, while cutting inside one would print the rest as text
/// (Victor, 19/11: a status row measures what the terminal draws).
// The table is wa-text's (29/11, one owner for the three copies).
fn cell_width(ch: char) -> usize { wa_text::cell_width(ch) }

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_panel_line_with_colour_is_fitted_by_its_visible_cells() {
        let spec = serde_json::json!({"title": "Status", "lines": ["\x1b[38;2;1;2;3m\u{2588}\u{2588}\x1b[0m 5%"]});
        let panel = Panel::from_spec(&spec, 20, 30);
        let frame = panel.render();
        assert!(frame.contains("\x1b[38;2;1;2;3m\u{2588}\u{2588}\x1b[0m 5%"), "colour kept whole: {frame:?}");
        let narrow = Panel::from_spec(&serde_json::json!({"title": "t", "lines": [format!("\x1b[1m{}", "x".repeat(40))]}), 20, 30);
        assert!(narrow.render().contains(&format!("\x1b[1m{}\x1b[0m", "x".repeat(20))), "cut at 20 cells, then reset");
    }
    /// The rows a panel frame actually drew, as text: cursor moves split them, colour and erase sequences
    /// are dropped. This is how "nothing is wider than the terminal" is measured instead of assumed.
    fn drawn_rows(frame: &str) -> Vec<String> {
        let mut rows: Vec<String> = Vec::new();
        let mut current = String::new();
        let mut chars = frame.chars().peekable();
        while let Some(ch) = chars.next() {
            if ch != '\x1b' {
                current.push(ch);
                continue;
            }
            // A sequence: ESC [ params final-byte (or a two-character one we can ignore).
            if chars.peek() == Some(&'[') {
                chars.next();
                let mut params = String::new();
                let mut last = ' ';
                for next in chars.by_ref() {
                    last = next;
                    if last.is_ascii_alphabetic() { break; }
                    params.push(last);
                }
                if last == 'H' && params.ends_with(";1") {
                    rows.push(std::mem::take(&mut current));
                }
            }
        }
        rows.push(current);
        rows
    }

    #[test]
    fn a_balloon_at_80x24_moves_opens_and_closes_with_its_keys() {
        let spec = serde_json::json!({
            "title": "MCP connectors",
            "lines": ["4 connectors \u{b7} 3 here, 1 from peers \u{b7} 2 enabled"],
            "options": [
                {"label": "WhatsApp", "hint": "whatsapp \u{b7} connected \u{b7} 3 tools"},
                {"label": "Filesystem reads", "hint": "native_reads \u{b7} failed \u{b7} no tool"},
                {"label": "Back", "hint": "the list"},
            ],
            "selected": 1,
        });
        let mut panel = Panel::from_spec(&spec, 80, 22);
        let frame = panel.render();
        assert!(frame.contains("MCP connectors"), "the title is drawn");
        assert!(frame.contains("\u{276f}"), "the reader's row is marked");
        assert!(frame.contains("Esc or \u{2190} to go back"), "the hint row says how to leave: {frame:?}");
        // Down moves and wraps; Up wraps back.
        for &key in b"\x1b[B\x1b[B\x1b[B" { panel.feed(key); }
        assert_eq!(panel.selected, 0, "past the last row, the selection wraps to the first");
        for &key in b"\x1b[A" { panel.feed(key); }
        assert_eq!(panel.selected, 2, "and Up from the first lands on the last");
        // Enter picks the row the reader is on, 1-based, the way the client reads it.
        panel.feed(b'\r');
        assert_eq!(panel.result, Some(serde_json::json!({"action": "select", "index": 3})));
        // A lone Esc closes it: back to the chat, never cancelling the run behind it.
        let mut panel = Panel::from_spec(&spec, 80, 22);
        panel.feed(0x1b);
        panel.escape();
        assert_eq!(panel.result, Some(serde_json::json!({"action": "cancel"})));
    }

    /// A page of groups (`/mcp`'s list, 24/11): a heading is a row of its own above the row it starts, and
    /// it is never a choice; `numbered: false` is a list a reader scans rather than a menu to count.
    #[test]
    fn a_group_heading_is_a_row_of_its_own_and_never_a_choice() {
        let spec = serde_json::json!({
            "title": "MCP servers",
            "lines": ["3 servers"],
            "numbered": false,
            "options": [
                {"label": "\u{2714} WhatsApp", "hint": "8 tools", "heading": "wasm-agent built-in MCPs"},
                {"label": "\u{2714} Colmeio bills", "hint": "25 tools", "heading": "User MCPs"},
                {"label": "! Reports", "hint": "needs token"},
                {"label": "On other nodes - 2 hidden", "heading": ""},
                {"label": "1 retired"},
            ],
            "selected": 1,
        });
        let mut panel = Panel::from_spec(&spec, 80, 24);
        let frame = panel.render();
        let rows = drawn_rows(&frame);
        let at = |needle: &str| rows.iter().position(|row| row.contains(needle));
        let built_in = at("wasm-agent built-in MCPs").expect("the first heading is drawn");
        let whatsapp = at("WhatsApp").expect("its row is drawn");
        let user = at("User MCPs").expect("the second heading is drawn");
        let bills = at("Colmeio bills").expect("its row is drawn");
        assert!(built_in < whatsapp && whatsapp < user && user < bills, "each heading is above its group: {rows:?}");
        // The second heading gets a blank row of its own above it, so the groups read as two.
        assert_eq!(rows[user - 1], "", "a blank row separates the groups: {rows:?}");
        assert_eq!(rows[built_in - 1], "", "and the first heading sits under the title's own gap: {rows:?}");
        // THE RIGHT COLUMN IS ONE COLUMN, whatever glyph starts the row. The check mark is three bytes and one
        // cell; a renderer that pads by BYTES puts its hint two cells to the left of every other row's, which is
        // exactly what /mcp's 80-column text capture did before 24/11 (measured: head chars 28 vs 30). Cells
        // here, because a cell is what a terminal draws.
        let column_of = |needle: &str, hint: &str| -> usize {
            let row = rows.iter().find(|row| row.contains(needle)).unwrap_or_else(|| panic!("no row {needle}"));
            let at = row.find(hint).unwrap_or_else(|| panic!("no hint {hint} in {row:?}"));
            visible_cells(&row[..at]) + 1
        };
        assert_eq!(column_of("WhatsApp", "8 tools"), column_of("Reports", "needs token"),
            "the check row and the warning row start their hint in the same column: {rows:?}");
        assert_eq!(column_of("Colmeio bills", "25 tools"), column_of("Reports", "needs token"),
            "and so does every row between them: {rows:?}");
        // An EMPTY heading is a gap and nothing else: the folded rows sit under it, apart from the group
        // above, and no row of text is drawn for it.
        let folded = at("On other nodes").expect("the folded row is drawn");
        assert_eq!(rows[folded - 1], "", "a blank row sets the folded rows apart: {rows:?}");
        let above = rows[folded - 2].trim_end().to_string();
        assert!(above.contains("! Reports") && above.trim_end().ends_with("needs token"),
            "and nothing but the gap is drawn above them: {rows:?}");
        // Not numbered: the rows are a list, not a menu.
        assert!(!frame.contains("1. "), "nothing is numbered: {frame:?}");
        assert!(frame.contains("\u{276f}"), "the reader's row is still marked");
        // The keys index OPTIONS, so a heading never shifts them: Down from the first row lands on the
        // second, and Enter returns 2 - not 3, which is where a heading-as-option would have put it.
        panel.feed(b'\x1b');
        panel.feed(b'[');
        panel.feed(b'B');
        assert_eq!(panel.selected, 1, "the second option is selected, headings do not count");
        panel.feed(b'\r');
        assert_eq!(panel.result, Some(serde_json::json!({"action": "select", "index": 2})));
        // A page that says nothing about numbering keeps the numbers it always drew.
        let numbered = serde_json::json!({"title": "Menu", "options": [{"label": "one"}, {"label": "two"}]});
        let plain = Panel::from_spec(&numbered, 80, 24);
        assert!(plain.render().contains("1. one"), "a menu is still numbered");
    }

    #[test]
    fn a_balloon_in_a_narrow_terminal_never_draws_wider_than_it() {
        let spec = serde_json::json!({
            "title": "whatsapp \u{b7} WhatsApp",
            "lines": [
                "where: this node (local) \u{b7} transport native \u{b7} revision 42",
                "error:",
                "  401 unauthorized: the access token was rejected by the reports service, which is long",
            ],
            "options": [
                {"label": "Tools (3)", "hint": "names, approvals, inputs"},
                {"label": "Reconnect", "hint": "probe again, now"},
                {"label": "Turn off", "hint": "the model stops seeing its tools"},
                {"label": "Back", "hint": "the list"},
            ],
        });
        for &width in &[80usize, 40, 24] {
            // A 12-row terminal as well: the panel may take no more rows than there are.
            for &rows in &[24usize, 12] {
                let panel = Panel::from_spec(&spec, width, rows);
                let frame = panel.render();
                for row in drawn_rows(&frame) {
                    let wide = row.chars().count();
                    assert!(wide <= width, "{wide} cells at {width} columns: {row:?}");
                }
                assert!(panel.height() <= rows.saturating_sub(2).max(1), "the panel fits the screen");
            }
        }
        // The field variant, at the same widths: the bullets and the counter fit too.
        let field = Panel::from_spec(&serde_json::json!({"title": "Key", "input": "secret", "placeholder": "sk-..."}), 24, 24);
        for row in drawn_rows(&field.render()) {
            assert!(row.chars().count() <= 24, "field row: {row:?}");
        }
    }

    fn editor_at(width: usize) -> Editor {
        // A 24-row terminal: the status bar is the last row, so the editor's `row` is 23 and the footer 24.
        let mut editor = Editor::default();
        editor.row = 23;
        editor.width = width;
        editor.height = 1;
        editor
    }

    #[test]
    fn the_self_wake_row_sits_directly_above_the_status_bar_and_goes_away_when_empty() {
        let mut editor = editor_at(80);
        // Nothing scheduled: no wake row at all, and the box keeps the row above the status bar.
        assert_eq!(editor.footer_row(), 24, "the status bar is the last row");
        assert_eq!(editor.wakes_row(), 23);
        assert_eq!(editor.bottom(), 23);

        // A fact: its own row directly above the status bar, everything above it up by one.
        editor.wakes = "\u{23f0} 2 wakes \u{b7} next 14:05".into();
        assert_eq!(editor.footer_row() - editor.wakes_row(), 1, "directly above the status bar");
        assert_eq!(editor.session_row(), 22, "the row above that one");
        assert_eq!(editor.bottom(), 22, "and the box - so the chat moved up, not the bar");
        assert!(editor.out_bottom() < 22, "the output region lost the row, it is not drawn over");

        // A notice as well: two rows under the box, wake last (nearest the bar).
        editor.session_notice = "update available".into();
        assert_eq!(editor.session_row(), 22);
        assert_eq!(editor.bottom(), 21);
    }

    /// What each screen row ended up holding, by row number: cursor moves address the rows, and text is
    /// appended to the row the cursor is on (a row can be written in pieces - the footer's numbers, then the
    /// model at a column of its own), so this is the screen as the reader sees it.
    fn rows_by_number(frame: &str) -> std::collections::BTreeMap<usize, String> {
        let mut rows: std::collections::BTreeMap<usize, String> = std::collections::BTreeMap::new();
        let mut rest = frame;
        let mut row: Option<usize> = None;
        while !rest.is_empty() {
            if let Some(start) = rest.find('\x1b') {
                // Text before the sequence belongs to the row the cursor is on.
                if start > 0 {
                    if let Some(known) = row { rows.entry(known).or_default().push_str(&rest[..start]); }
                }
                let after = &rest[start + 2..];
                let end = after.find(|c: char| !(c.is_ascii_digit() || c == '[' || c == ';' || c == '?')).unwrap_or(after.len());
                let sequence = &after[..=end];
                if sequence.ends_with('H') {
                    if let Some(parsed) = sequence.trim_start_matches('[').trim_end_matches('H')
                        .split(';').next().and_then(|first| first.parse::<usize>().ok()) {
                        row = Some(parsed);
                    }
                }
                rest = &after[end + 1..];
                continue;
            }
            if let Some(known) = row { rows.entry(known).or_default().push_str(rest); }
            break;
        }
        rows
    }

    #[test]
    fn at_80x24_the_fact_is_on_its_own_row_and_the_status_bar_keeps_its_numbers() {
        let mut editor = editor_at(80);
        editor.footer = "\u{f0450}3 \u{2692}2 \u{2191}9 \u{2193}4 \u{f01bc}0.31%".into();
        editor.footer_right = "stub-model".into();
        // Without a wake: no wake text anywhere, and the status bar keeps its numbers and its model.
        let plain = rows_by_number(&editor.render());
        assert!(plain.values().all(|row| !row.contains("wakes")), "no wake text anywhere: {plain:?}");
        let bar = plain.get(&editor.footer_row()).cloned().unwrap_or_default();
        assert!(bar.contains("\u{f0450}3") && bar.contains("stub-model"), "the status bar: {bar:?}");

        // With a wake: one more row, directly above the status bar, and the numbers are untouched.
        editor.wakes = "\u{23f0} 2 wakes \u{b7} next 14:05".into();
        let with = rows_by_number(&editor.render());
        let bar = with.get(&24).cloned().unwrap_or_default();
        assert!(bar.contains("\u{f0450}3") && bar.contains("stub-model"),
            "the status bar keeps the numbers and the model: {bar:?}");
        assert!(!bar.contains("wakes"), "and no wake text on it: {bar:?}");
        let above = with.get(&23).cloned().unwrap_or_default();
        assert!(above.contains("2 wakes") && above.contains("next 14:05"),
            "the fact is on row 23, directly above the bar at 24: {above:?} in {with:?}");
        assert_eq!(with.get(&22).map(String::as_str), Some(&*"\u{2500}".repeat(80)),
            "the box's bottom divider moved up to row 22, so nothing overlaps it: {with:?}");
        assert_eq!(with.get(&23).map(String::as_str).map(|row| row.contains("wakes")), Some(true),
            "row 23 is the fact and nothing else: {with:?}");
        for row in with.values() {
            assert!(row.chars().count() <= 80, "nothing is wider than the terminal: {row:?}");
        }

        // It disappears again, and takes its row with it.
        editor.wakes = String::new();
        let gone = rows_by_number(&editor.render());
        assert!(gone.values().all(|row| !row.contains("wakes")), "the row is gone: {gone:?}");
        assert_eq!(gone.get(&23).map(String::as_str), Some(&*"\u{2500}".repeat(80)),
            "and the box's divider came back down to row 23: {gone:?}");
    }

    fn terminal_input_check(bytes: &[u8], expected: &str) {
        let mut e = Editor::default();
        type_bytes(&mut e, bytes);
        let mut p = Panel::from_spec(&serde_json::json!({"title":"Name", "input":"line"}), 60, 30);
        type_panel(&mut p, bytes);
        assert_eq!(e.text(), expected);
        assert_eq!(p.text.iter().collect::<String>(), expected);
    }
    #[test]
    fn terminal_input_slash_forms() {
        for key in [b"/".as_slice(), b"\x1bOo", b"\x1b[47u", b"\x1b[47;1u", b"\x1b[27;1;47~"] {
            terminal_input_check(&[key, b"help"].concat(), "/help");
        }
    }
    #[test]
    fn terminal_input_long_control() {
        for size in [18, 4096] {
            terminal_input_check(format!("a\x1b[{};34R/b", "1".repeat(size)).as_bytes(), "a/b");
        }
    }
    fn type_bytes(editor: &mut Editor, bytes: &[u8]) -> Action {
        let mut action = Action::None;
        for &byte in bytes { action = editor.feed(byte); }
        action
    }
    #[test]
    fn fleet_left_only_on_an_empty_chat_draft() {
        for left in [b"\x1b[D", b"\x1bOD"] {
            let mut e = Editor::default();
            assert_eq!(type_bytes(&mut e, left), Action::Fleet);
            e.insert_text("abc");
            assert_eq!(type_bytes(&mut e, left), Action::None);
            assert_eq!(e.cursor, 2);
            e.cursor = 0;
            assert_eq!(type_bytes(&mut e, left), Action::None);
            let mut bash = Editor::default();
            bash.bash = true;
            assert_eq!(type_bytes(&mut bash, left), Action::None);
            let mut paste = Editor::default();
            type_bytes(&mut paste, b"\x1b[200~");
            assert_eq!(type_bytes(&mut paste, left), Action::None);
        }
    }

    #[test]
    fn fleet_watch_scroll_survives_refresh_and_enter_returns_live() {
        let spec = serde_json::json!({"fullscreen":true,"watch":true,"lines":["first", "second", "third"]});
        let mut panel = Panel::from_spec(&spec, 48, 4);
        panel.refresh(None, &spec);
        assert!(panel.frame().contains("third"));
        for byte in b"\x1b[A" { panel.feed(*byte); }
        assert!(panel.frame().contains("first"));
        panel.feed(27);
        let more = serde_json::json!({"fullscreen":true,"watch":true,"refresh":true,"lines":["fourth"]});
        let mut live = Panel::from_spec(&more, 48, 4);
        live.refresh(Some(panel), &more);
        assert!(live.frame().contains("first"));
        for byte in b"[B" { live.feed(*byte); }
        assert!(!live.frame().contains("first"));
        live.feed(b'\r');
        let frame = live.frame();
        assert!(frame.contains("third") && frame.contains("fourth"));
        for byte in b"\x1b[D" { live.feed(*byte); }
        assert_eq!(live.result.unwrap()["action"], "back");
    }

    #[test]
    fn narrow_panel_input_tracks_the_tail_across_resize() {
        let value = format!("{}界end", "a".repeat(40));
        let spec = serde_json::json!({"title":"Edit", "input":"line", "value":value});
        let mut panel = Panel::from_spec(&spec, 80, 30);
        let desktop = panel.frame();
        panel.width = 32;
        panel.rows = 12;
        assert!(panel.frame().contains(&format!("{PROMPT}{}界end", "a".repeat(24))));
        panel.width = 80;
        panel.rows = 30;
        assert_eq!(panel.frame(), desktop);
    }

    #[test]
    fn fleet_panel_owns_every_row_and_keeps_the_choice_visible() {
        let options: Vec<_> = (1..=80).map(|i| serde_json::json!({"label":format!("session-{i:02}")})).collect();
        let spec = serde_json::json!({"fullscreen":true,"title":"Fleet","options":options,"numbered":false});
        let mut panel = Panel::from_spec(&spec, 48, 31);
        panel.feed(b'2');
        assert!(panel.result.is_none());
        assert_eq!(panel.height(), 31);
        assert!(panel.frame().contains("session-20"));
        for byte in b"\x1b[A" { panel.feed(*byte); }
        for (width, height) in [(48,31), (14,5), (90,100)] {
            panel.width = width;
            panel.rows = height;
            let frame = panel.frame();
            assert_eq!(frame.matches("\x1b[2K").count(), height);
            assert!(frame.contains("session-80"));
            assert!(frame.contains("\x1b[1;1H") && frame.contains(&format!("\x1b[{height};1H")));
        }
        panel.feed(b'\r');
        assert_eq!(panel.result.unwrap()["index"], 80);
    }

    /// Ctrl+Enter asks for the line NOW; Enter queues it. The chord is the reader's, so it is decided
    /// here, once, and the same act is reachable from the fallback chord (Ctrl+G) for a terminal whose
    /// Ctrl+Enter arrives as a plain Enter, and from the xterm form. docs/HOST.md has the rule.
    #[test]
    fn enter_queues_and_ctrl_enter_sends_now() {
        let mut e = Editor::default();
        e.insert_text("queued");
        assert_eq!(e.feed(b'\r'), Action::Submit("queued".into()), "Enter sends the draft as it always did");
        e.insert_text("now please");
        assert_eq!(type_bytes(&mut e, b"[13;5u"), Action::SubmitNow("now please".into()),
            "the kitty keyboard protocol's Ctrl+Enter sends now");
        e.insert_text("fallback");
        assert_eq!(e.feed(7), Action::SubmitNow("fallback".into()),
            "Ctrl+G is the same send-now for a terminal that reports Ctrl+Enter as a plain Enter");
        e.insert_text("xterm");
        assert_eq!(type_bytes(&mut e, b"[27;5;13~"), Action::SubmitNow("xterm".into()),
            "and so is xterm's modifyOtherKeys form");
        assert_eq!(e.text(), "", "a send-now line clears the draft exactly as Enter does");
    }

    #[test]
    fn bang_inserted_before_existing_text_is_the_mode_not_an_extra_cell() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"df -h\x1b[H!");
        assert!(e.bash && e.text() == "df -h" && e.cursor() == 0);
        e.feed(26);
        assert!(!e.bash && e.text() == "df -h", "undo the prefix without losing the command");
        e.feed(25);
        assert_eq!(e.feed(b'\r'), Action::Submit("!df -h".into()));
    }

    #[test]
    fn bang_pastes_are_drafts_until_enter_and_undo_in_one_step() {
        for clipboard in [true, false] {
            let mut e = Editor::default();
            let action = if clipboard { e.paste("!echo yes\necho ok") }
                else { type_bytes(&mut e, b"\x1b[200~!echo yes\necho ok\x1b[201~") };
            assert_eq!(action, Action::Pasted(0));
            assert!(e.bash && e.text() == "echo yes\necho ok");
            e.feed(26);
            assert!(e.draft_empty());
            e.feed(25);
            assert_eq!(e.feed(b'\r'), Action::Submit("!echo yes\necho ok".into()));
        }
        let mut e = Editor::default();
        type_bytes(&mut e, b"say ");
        e.paste("!hello");
        assert!(!e.bash && e.text() == "say !hello");
        e.select(0, e.cursor());
        e.paste("!!again");
        assert!(e.bash && e.text() == "!again", "only the first bang changes mode");
    }

    #[test]
    fn bang_paste_over_a_selection_never_submits_on_a_pasted_return() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"old text");
        e.select(0, e.cursor());
        type_bytes(&mut e, b"\x1b[200~!echo first");
        assert_eq!(e.feed(b'\r'), Action::None);
        assert_eq!(type_bytes(&mut e, b"echo second\x1b[201~"), Action::Pasted(0));
        assert!(e.bash && e.text() == "echo first\necho second");
        e.feed(26);
        assert!(!e.bash && e.text() == "old text");
    }

    #[test]
    fn bang_on_an_empty_draft_is_bash_mode_and_submits_with_its_bang() {
        let mut e = Editor::default();
        assert_eq!(e.feed(b'!'), Action::None);
        assert!(e.bash && e.text().is_empty(), "the ! is the mode, not text");
        type_bytes(&mut e, b"ls -la");
        assert_eq!(e.feed(b'\r'), Action::Submit("!ls -la".into()));
        assert!(!e.bash, "a submitted line leaves bash mode");
        type_bytes(&mut e, b"\x1b[A");
        assert!(e.bash && e.text() == "ls -la", "a recalled !command comes back in bash mode");
        let mut e = Editor::default();
        e.feed(b'!'); e.feed(127);
        assert!(!e.bash, "backspace on the empty draft leaves bash mode");
        e.feed(b'!'); e.escape.push(0x1b);
        assert!(e.escape() && !e.bash, "so does Esc");
        type_bytes(&mut e, b"a!b");
        assert!(!e.bash && e.text() == "a!b", "a ! inside a draft is just a character");
    }
    #[test]
    fn left_or_esc_closes_a_panel_and_enter_closes_one_that_only_shows() {
        let mut panel = Panel::from_spec(&serde_json::json!({"title": "Status", "lines": ["a", "b"]}), 80, 40);
        for &b in b"\x1b[D" { panel.feed(b); }
        assert_eq!(panel.result, Some(serde_json::json!({"action": "cancel"})));
        let mut panel = Panel::from_spec(&serde_json::json!({"title": "Status", "lines": ["a"]}), 80, 40);
        panel.feed(b'\r');
        assert_eq!(panel.result, Some(serde_json::json!({"action": "cancel"})));
        let mut panel = Panel::from_spec(&serde_json::json!({"title": "Key", "input": "secret"}), 80, 40);
        panel.feed(b'x');
        for &b in b"\x1b[D" { panel.feed(b); }
        assert_eq!(panel.result, None, "Left with typed text does not throw the text away");
    }
    #[test]
    fn a_vault_line_with_a_value_never_enters_the_history() {
        assert!(carries_secret("/vault github ghp_abc"));
        assert!(carries_secret("/vault github:example"));
        assert!(carries_secret("  /vault a b c"));
        assert!(!carries_secret("/vault github"), "a name alone is not a secret");
        assert!(!carries_secret("/vaults x y"));
        let mut e = Editor::default();
        type_bytes(&mut e, b"/vault github ghp_abc\r");
        type_bytes(&mut e, b"hello\r");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "hello");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "hello", "the vault line was never kept");
    }
    #[test]
    fn a_lone_escape_does_not_eat_the_next_key() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"\x1bab");
        assert_eq!(e.text(), "ab");
        type_bytes(&mut e, b"\x1b[D!");
        assert_eq!(e.text(), "a!b", "real sequences still work");
    }
    #[test]
    fn ctrl_c_never_wipes_the_draft() {
        let mut e = Editor::default(); e.row = 20; e.width = 60; e.height = 3;
        type_bytes(&mut e, b"draft");
        assert_eq!(e.feed(3), Action::None, "idle with a draft: nothing happens to it");
        assert_eq!(e.text(), "draft");
        assert!(e.notice.contains("Draft kept"), "and the note says how to clear it");
        assert!(!e.render().contains("Draft kept"), "drawn on the transcript's notice row, not here");
        assert_eq!(e.feed(3), Action::None, "a second one does not quit and lose the draft");
        assert_eq!(e.text(), "draft");
        e.status = true;
        assert_eq!(e.feed(3), Action::Interrupt, "during a run it interrupts the turn");
        assert_eq!(e.feed(3), Action::Interrupt, "again and again, never quitting over a draft");
        assert_eq!((e.text().as_str(), e.cursor), ("draft", 5), "the draft and cursor are untouched");
        assert!(e.notice.contains("Interrupting\u{2026} (draft kept)"), "composed, on its way to the notice row");
        assert!(!e.render().contains("Interrupting"), "and never on the session status bar");
        type_bytes(&mut e, b"!");
        assert!(!e.notice.contains("Interrupting"), "the notice lasts one keystroke");
    }
    /// A transient message never lands on the session status bar: it has the transcript's own row
    /// at the top of the window, so this row keeps the run's numbers and the model while a message
    /// is showing (Victor, 23/11 11:20Z).
    #[test]
    fn a_notice_never_takes_the_session_status_bar() {
        let mut e = Editor::default();
        e.row = 20; e.width = 60; e.height = 3;
        e.status = true;
        e.footer = "waiting for the model".into();
        e.footer_right = "v4.1".into();
        e.notice = "Interrupting\u{2026} (draft kept)".into();
        let frame = e.render();
        assert!(frame.contains("waiting for the model"), "the run's own line stays on its row: {frame}");
        assert!(frame.contains("v4.1"), "and the model with it: {frame}");
        assert!(!frame.contains("Interrupting"), "and the message is not here at all: {frame}");
    }

    #[test]
    fn ctrl_c_on_an_empty_line_interrupts_then_quits() {
        let mut e = Editor::default();
        assert_eq!(e.feed(3), Action::Interrupt, "an empty line interrupts the turn");
        assert_eq!(e.feed(3), Action::Eof, "a second Ctrl+C within a second quits");
    }
    #[test]
    fn ctrl_v_asks_for_a_clipboard_image_and_the_token_is_one_step() {
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"look at ");
        assert_eq!(e.feed(22), Action::Paste, "Ctrl+V asks the host for the clipboard, once");
        assert_eq!(type_bytes(&mut e, b"\x1b[118;5u"), Action::Paste, "and so does kitty's Ctrl+V");
        assert_eq!(type_bytes(&mut e, b"\x1bv"), Action::Paste, "Alt+V bypasses a terminal's Ctrl+V binding");
        assert_eq!(type_bytes(&mut e, b"\x1b[118;3u"), Action::Paste, "and so does kitty's Alt+V");
        e.insert_text("[Image #1]");
        assert_eq!(e.text(), "look at [Image #1]");
        e.feed(26);
        assert_eq!(e.text(), "look at ", "the inserted token is one undo step");
        // Inside a bracketed paste, byte 22 is data, never a command.
        type_bytes(&mut e, b"\x1b[200~a\x16b\x1b[201~");
        assert!(!e.text().contains("[Image"), "{}", e.text());
    }
    #[test]
    fn a_clipboard_text_paste_is_the_bracketed_paste_and_one_undo_step() {
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"look at ");
        assert_eq!(e.feed(22), Action::Paste, "Ctrl+V asks the host for the clipboard, once");
        assert_eq!(e.paste("one\ntwo\tthree"), Action::Pasted(8), "the span it wrote is the host's");
        assert_eq!(e.text(), "look at one\ntwo\tthree", "its newlines stay lines and its tab is data");
        assert_eq!(e.cursor, e.chars.len());
        e.feed(26);
        assert_eq!(e.text(), "look at ", "the whole paste is one undo step");
        assert_eq!(e.cursor, 8, "and the cursor goes back with it");
        assert_eq!(e.paste(""), Action::None, "an empty paste is nothing to undo");
        // A selection is replaced, and one undo brings back what it covered.
        type_bytes(&mut e, b"abc");
        type_bytes(&mut e, b"\x1b[1;2D\x1b[1;2D"); // Shift+Left twice: the last two characters
        assert_eq!(e.selection(), Some((9, 11)), "two characters are selected");
        assert_eq!(e.paste("XY"), Action::Pasted(9));
        assert_eq!(e.text(), "look at aXY", "the paste replaced them");
        e.feed(26);
        assert_eq!(e.text(), "look at abc", "and one undo brings them back");
    }
    #[test]
    fn a_bracketed_paste_keeps_its_tabs() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"\x1b[200~if x {\n\treturn 1;\n}\x1b[201~");
        assert_eq!(e.text(), "if x {\n\treturn 1;\n}", "pasted code keeps its indentation");
        e.feed(26);
        assert_eq!(e.text(), "", "and the paste is still one undo step");
    }
    #[test]
    fn home_and_end_move_within_the_line_and_shift_selects() {
        // Operator 17/11: Home/End act on the focused line, Ctrl+A selects all, Shift+arrows select.
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"first line\x1b\rsecond line");
        assert_eq!(e.cursor, e.chars.len());
        type_bytes(&mut e, b"\x1b[H");
        assert_eq!(e.cursor, 11, "Home goes to the start of the second line, not the draft");
        type_bytes(&mut e, b"\x1b[F");
        assert_eq!(e.cursor, e.chars.len(), "End goes to the end of that line");
        type_bytes(&mut e, b"\x1b[A\x1b[F");
        assert_eq!(e.cursor, 10, "End on the first line stops before its newline");
        // Shift+Left x4 selects "line", the four characters before the cursor.
        type_bytes(&mut e, b"\x1b[1;2D\x1b[1;2D\x1b[1;2D\x1b[1;2D");
        assert_eq!(e.selected_text().as_deref(), Some("line"));
        // Typing replaces the selection; one undo brings it back.
        type_bytes(&mut e, b"row");
        assert_eq!(e.text(), "first row\nsecond line");
        e.feed(26);
        assert_eq!(e.text(), "first line\nsecond line", "typing over a selection is one undo step");
        // Ctrl+A selects everything; Ctrl+C copies it instead of interrupting.
        e.feed(1);
        assert_eq!(e.selected_text().as_deref(), Some("first line\nsecond line"));
        assert!(matches!(e.feed(3), Action::Copy(ref t) if t == "first line\nsecond line"));
        assert_eq!(e.text(), "first line\nsecond line", "copying never touches the draft");
        // Ctrl+Insert copies too; Backspace deletes the selection; Ctrl+X redoes.
        assert!(matches!(type_bytes(&mut e, b"\x1b[2;5~"), Action::Copy(ref t) if t == "first line\nsecond line"), "Ctrl+Insert copies");
        e.feed(127);
        assert_eq!(e.text(), "", "Backspace deletes the selection");
        e.feed(26);
        assert_eq!(e.text(), "first line\nsecond line");
        e.feed(24);
        assert_eq!(e.text(), "", "Ctrl+X redoes");
    }
    #[test]
    fn ctrl_z_undoes_words_and_ctrl_y_redoes() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"hello world");
        e.feed(26); assert_eq!((e.text().as_str(), e.cursor), ("hello", 5), "one undo takes back the last word");
        e.feed(26); assert_eq!(e.text(), "", "and the next one the word before it");
        e.feed(26); assert_eq!(e.text(), "", "nothing left to undo is harmless");
        e.feed(25); assert_eq!(e.text(), "hello");
        e.feed(25); assert_eq!((e.text().as_str(), e.cursor), ("hello world", 11), "Ctrl+Y redoes, cursor and all");
        type_bytes(&mut e, b"\x1b[122;5u"); assert_eq!(e.text(), "hello", "kitty's Ctrl+Z undoes too");
        type_bytes(&mut e, b"\x1b[122;6u"); assert_eq!(e.text(), "hello world", "and Ctrl+Shift+Z redoes");
    }
    #[test]
    fn deletes_kills_pastes_and_recalls_are_steps() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"older\r");
        type_bytes(&mut e, b"abc def");
        type_bytes(&mut e, b"\x7f"); assert_eq!(e.text(), "abc de");
        type_bytes(&mut e, b"\x17"); assert_eq!(e.text(), "abc ", "Ctrl+W");
        type_bytes(&mut e, b"\x1b[200~pasted\ntext\x1b[201~"); assert_eq!(e.text(), "abc pasted\ntext");
        type_bytes(&mut e, b"\x1b[1;5H\x0b"); assert_eq!(e.text(), "", "Ctrl+Home (the draft's start; Ctrl+A selects all since 17/11) then Ctrl+K");
        e.feed(26); assert_eq!((e.text().as_str(), e.cursor), ("abc pasted\ntext", 0), "undo the kill, cursor where it was");
        e.feed(26); assert_eq!((e.text().as_str(), e.cursor), ("abc ", 4), "the whole paste is one step");
        e.feed(26); assert_eq!(e.text(), "abc de", "then the Ctrl+W");
        e.feed(26); assert_eq!(e.text(), "abc def", "then the Backspace");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "older", "a history recall...");
        e.feed(26); assert_eq!(e.text(), "abc def", "...is undone like any other step");
        type_bytes(&mut e, b"x");
        e.feed(25); assert_eq!(e.text(), "abc defx", "a new edit drops the redo branch");
        assert_eq!(type_bytes(&mut e, b"\r"), Action::Submit("abc defx".into()));
        e.feed(26); assert_eq!(e.text(), "", "a sent message is not undone back into the box");
    }
    #[test]
    fn moving_the_cursor_starts_a_new_undo_step() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"abc\x1b[Dx");
        assert_eq!(e.text(), "abxc");
        e.feed(26); assert_eq!((e.text().as_str(), e.cursor), ("abc", 2));
        e.feed(26); assert_eq!(e.text(), "");
    }
    #[test]
    fn the_prompt_glyph_is_one_cell() {
        assert_eq!(PROMPT, "\u{276f} ");
        assert_eq!(PROMPT.len(), 4, "three UTF-8 bytes and a space");
        assert_eq!(PROMPT.chars().map(cell_width).sum::<usize>(), BOX_LEFT, "but two cells: the draft starts at BOX_LEFT");
        let mut e = Editor::default(); e.row = 20; e.width = 24; e.height = 3;
        type_bytes(&mut e, b"abc");
        assert!(e.render().contains("\x1b[19;1H\x1b[2K\u{276f} abc"));
        assert_eq!(e.cursor_frame(), "\x1b[19;6H", "the cursor counts cells, not bytes");
    }
    /// The CLI's two status rows name their glyphs in `lua/core/cli_view.lua`'s `GLYPH` table, and this
    /// crate is the one that LAYS THOSE ROWS OUT - the box, its divider, the footer - so the widths that
    /// matter are the ones this function gives. Victor's terminal (18/11, JetBrainsMono Nerd Font) has
    /// every one of these, and draws it in ONE cell: a character measured two here moves every number
    /// after it, and a character the font does NOT have (the `\u{25d1}` and `\u{25f7}` these replaced) is
    /// drawn from a fallback face at another size, which is the defect this test keeps out.
    /// The footer can carry colour now (the context ball's level), so "fits" must be measured on what
    /// the terminal draws: an escape sequence takes no cells and is never cut in half (Victor, 19/11).
    #[test]
    fn a_coloured_row_is_measured_and_clipped_by_its_visible_cells() {
        let red = "\x1b[38;2;255;107;128m";
        let row = format!("{red}\u{f0aa5}\x1b[0m\x1b[38;2;119;119;119m 93.8%/1.0M");
        assert_eq!(visible_cells(&row), 12, "the escapes take no cells: {row:?}");
        let kept = clip_cells(&row, 40);
        assert_eq!(kept, row, "a row inside 40 cells is returned WHOLE, colour and all");
        assert_eq!(visible_cells(&clip_cells(&row, 6)), 6, "cut to 6 cells, ellipsis included");
        let cut = clip_cells(&row, 6);
        assert!(cut.starts_with(red), "the colour that opened the row is kept: {cut:?}");
        assert!(cut.contains('\u{2026}'), "and the cut is marked: {cut:?}");
        // THE RESET COMES AFTER THE MARK. A cut that leaves the colour open paints the ellipsis - and
        // whatever the terminal draws beside it - in a colour the row no longer claims.
        assert!(cut.ends_with("\u{2026}\x1b[0m"), "and the colour is closed after the mark: {cut:?}");
    }

    #[test]
    fn the_status_bar_glyphs_are_one_cell_each() {
        let glyphs = [
            ("\u{f0766}", "the context ball, empty (below 3%)"),
            ("\u{f0a9e}", "the context ball, one eighth"),
            ("\u{f0a9f}", "the context ball, a quarter"),
            ("\u{f0aa0}", "the context ball, three eighths"),
            ("\u{f0aa1}", "the context ball, half"),
            ("\u{f0aa2}", "the context ball, five eighths"),
            ("\u{f0aa3}", "the context ball, three quarters"),
            ("\u{f0aa4}", "the context ball, seven eighths"),
            ("\u{f0aa5}", "the full context ball, 100% and past the window"),
            ("\u{f0dfa}", "the run's steps"),
            ("\u{f051b}", "the run's elapsed clock"),
            ("\u{f0450}", "the session's turns"),
            ("\u{f01bc}", "the cache-hit rate"),
        ];
        for (glyph, what) in glyphs {
            assert_eq!(glyph.chars().count(), 1, "{what}: one character, not a sequence");
            assert_eq!(cell_width_of(glyph.chars().next().unwrap()), 1,
                "{what} takes exactly one terminal cell: {glyph:?}");
        }
        // The row they sit on is one cell per character, so its column count is its character count -
        // which is what keeps `\u{394}` and `\u{2191}` in the columns the next redraw expects, whatever
        // the clocks are doing.
        let bar = "\u{f0dfa}2\u{b7}5s \u{394}12.3k \u{2191}4.6k \u{2193}310 \u{f051b}1:51";
        assert_eq!(bar.chars().count(), 29, "the sample row: {bar:?}");
        assert_eq!(bar.chars().map(cell_width_of).sum::<usize>(), bar.chars().count(),
            "no character of the status row is zero or two cells: {bar:?}");
        assert_eq!(clip_cells(bar, 40), bar, "and it fits the 40 cells it asks for, whole");
    }
    #[test]
    fn a_queued_steer_sits_above_the_status_line() {
        let mut e = Editor::default(); e.row = 20; e.width = 80; e.height = 3;
        e.queued = vec!["use the new requirement".into()];
        assert_eq!(e.out_bottom(), 17, "idle: nothing is listed, the chat sits on the box");
        e.status = true;
        assert_eq!(e.status_row(), 17);
        assert_eq!(e.out_bottom(), 15, "a run: the status row and one queued row come out of the chat");
        let frame = e.render();
        assert!(frame.contains("\x1b[16;1H\x1b[2K\x1b[38;2;215;119;87m\u{21aa} Steering queued\x1b[0m"), "{frame:?}");
        assert!(frame.contains("next safe boundary: \x1b[0muse the new requirement"), "the UI's wording, then the text");
        e.queued = vec!["x".repeat(200), "/model".into(), "two".into(), "three".into()];
        assert_eq!(e.out_bottom(), 13, "at most three rows");
        let frame = e.render();
        assert!(frame.contains("\u{2026}"), "a long steer is clipped to the row");
        assert!(frame.contains("Queued\x1b[0m\x1b[38;2;119;119;119m \u{b7} after the run: \x1b[0m/model"), "a command waits for the run's end");
        assert!(frame.contains("\u{21aa} 2 more queued"), "the last row counts the rest");
        for line in e.queued_rows() {
            let shown: String = { let mut out = String::new(); let mut skip = false;
                for c in line.chars() { if c == '\x1b' { skip = true } else if skip { if c == 'm' { skip = false } } else { out.push(c) } } out };
            assert!(shown.chars().map(cell_width).sum::<usize>() <= 80, "{shown}");
        }
        e.queued.clear();
        assert_eq!(e.out_bottom(), 16, "taken by the agent: the rows go back to the chat");
    }
    #[test]
    fn edit_submit_history_and_multiline() {
        let mut e = Editor::default(); e.row = 24; e.width = 30; e.height = 3;
        type_bytes(&mut e, b"ac\x1b[Db");
        assert_eq!(e.text(), "abc");
        assert_eq!(type_bytes(&mut e, b"\r"), Action::Submit("abc".into()));
        assert!(!e.render().contains("abc"), "submitted text is gone immediately");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "abc");
        type_bytes(&mut e, b"\x1b[B"); assert_eq!(e.text(), "");
        type_bytes(&mut e, b"one\ntwo");
        assert_eq!(type_bytes(&mut e, b"\r"), Action::Submit("one\ntwo".into()));
    }
    #[test]
    fn paste_and_utf8_are_data_not_commands() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"\x1b[200~hello\nworld\x1b[201~");
        assert_eq!(e.text(), "hello\nworld");
        type_bytes(&mut e, " é".as_bytes()); assert_eq!(e.text(), "hello\nworld é");
        type_bytes(&mut e, b"\x1b[1;5H\x1b[3~"); assert_eq!(e.text(), "ello\nworld é");
    }
    #[test]
    fn multiline_is_visible_and_submit_resets_all_rows() {
        let mut e = Editor::default(); e.row = 12; e.width = 20; e.height = 3;
        type_bytes(&mut e, b"first\x1b[13;2usecond");
        assert!(e.render().contains("\u{276f} first") && e.render().contains("\x1b[2K  second"), "continuation lines start under the first line's text");
        assert_eq!(type_bytes(&mut e, b"\r"), Action::Submit("first\nsecond".into()));
        assert!(!e.render().contains("first") && !e.render().contains("second"));
    }
    #[test]
    fn orca_shift_enter_and_modified_enter_keep_the_draft() {
        for sequence in [b"\x1b\r".as_slice(), b"\x1b\n", b"\x1b[13;2u", b"\x1b[27;2;13~", b"\x1b[13;2~"] {
            let mut e = Editor::default();
            type_bytes(&mut e, b"first");
            assert_eq!(type_bytes(&mut e, sequence), Action::None);
            type_bytes(&mut e, b"second");
            assert_eq!(type_bytes(&mut e, b"\r"), Action::Submit("first\nsecond".into()));
        }
    }
    #[test]
    fn redraw_places_the_cursor_at_the_edited_multiline_draft() {
        let mut e = Editor::default(); e.row = 14; e.width = 20; e.height = 3;
        type_bytes(&mut e, b"first\x1b\rsecond\x1b[D\x1b[D");
        assert_eq!(e.cursor_frame(), "\x1b[13;7H");
        assert!(e.render().ends_with("\x1b[13;7H\x1b[?25h"));
        e.row = 24;
        assert_eq!(e.cursor_frame(), "\x1b[23;7H", "a resize moves the cursor with the draft");
    }
    #[test]
    fn the_box_hugs_the_draft_and_grows_upward() {
        let mut e = Editor::default(); e.row = 20; e.width = 24; e.height = 3;
        let empty = e.render();
        assert!(empty.contains("\x1b[18;1H\x1b[2K\x1b[38;2;136;136;136m\u{2500}"), "an empty draft: the top divider on row 18");
        assert!(empty.contains("\x1b[20;1H\x1b[2K\x1b[38;2;136;136;136m\u{2500}") && !empty.contains("\u{2502}"), "the bottom divider on the editor row, and no side borders");
        assert!(empty.contains(PLACEHOLDER.split(',').next().unwrap()), "an empty box shows the hint");
        assert_eq!(e.cursor_frame(), "\x1b[19;3H", "the cursor sits after `❯ `, at the edge");
        type_bytes(&mut e, b"one\ntwo");
        let two = e.render();
        assert!(two.contains("\x1b[17;1H\x1b[2K\x1b[38;2;136;136;136m\u{2500}"), "two rows: the top divider moves up one");
        assert_eq!(e.out_bottom(), 16, "and the output ends right above it: nothing reserved");
        assert!(!two.contains(PLACEHOLDER), "no hint once there is a draft");
    }
    #[test]
    fn a_rebuild_row_sits_between_the_box_and_the_footer_only_while_there_is_one() {
        let mut e = Editor::default(); e.row = 29; e.width = 60; e.height = 3;
        assert_eq!(e.out_bottom(), 26, "no build: the chat ends right on the input");
        e.build = "\u{27f3} building".into();
        assert_eq!((e.status_row(), e.session_row(), e.out_bottom()), (25, 29, 25),
            "a build takes the row under the box and pushes the box, not the chat, up one");
        assert!(e.render().contains("\x1b[29;1H\x1b[2K\u{27f3} building"), "and is drawn there");
        e.status = true;
        assert_eq!((e.status_row(), e.session_row(), e.out_bottom()), (25, 29, 24),
            "a run's status line keeps its own row above the box and the build stays under it");
    }

    // ---- session-status-content -----------------------------------------------------------
    // One line between the CLI's text area and its session status bar (the footer) for transient
    // session notices; the build loader replaces the notice on that same line; empty takes no line at
    // all. These are the twin of `lua/core/cli_view.lua`'s render tests (`scripts/test-cli-view.lua`)
    // and of the `build_status` ones: three renderers, one layout rule.
    // The sentence `lua/core/update_banner.lua` owns (M.LINE), with a sha in it.
    const SESSION_NOTICE: &str =
        "Update available (cccccccccccc) — /update here, or wa update in a terminal";

    #[test]
    fn no_notice_is_no_row_and_the_box_keeps_it() {
        let mut e = Editor::default(); e.row = 29; e.width = 60; e.height = 3;
        assert_eq!(e.session_content(), "");
        assert_eq!((e.bottom(), e.out_bottom()), (29, 26), "no row: the box sits on its row and the chat ends on the input");
        assert!(!e.render().contains("Update available"));
        // An empty notice and a whitespace one are both nothing.
        e.session_notice = "  \t ".into();
        assert_eq!((e.bottom(), e.out_bottom()), (29, 26), "whitespace is not a line");
    }

    #[test]
    fn the_notice_is_one_yellow_row_below_the_text_area_and_above_the_status_bar() {
        // Wide enough for the whole sentence: at 60 columns the second command is clipped away, and
        // this test is about the emphasis, not the clip (a_narrow_row_truncates_and_never_wraps).
        let mut e = Editor::default(); e.row = 29; e.width = 90; e.height = 3;
        e.session_notice = SESSION_NOTICE.into();
        assert_eq!((e.bottom(), e.session_row(), e.out_bottom()), (28, 29, 25),
            "the row under the box, the box one row higher, the chat one row shorter");
        let row = e.session_content();
        assert!(row.starts_with(crate::build_status::NOTICE), "painted the warning yellow: {row:?}");
        assert!(row.ends_with("\x1b[0m"));
        assert!(crate::selection::plain(&row) == SESSION_NOTICE, "the sentence is unchanged");
        // Both commands are bold, and nothing else is (Victor, 18/11): `/update` here, `wa update` in a
        // terminal. The list is `update_banner.COMMANDS` on the Lua side; this is the same emphasis.
        assert!(row.contains("\x1b[1m/update\x1b[22m"), "the /update word is bold: {row:?}");
        assert!(row.contains("\x1b[1mwa update\x1b[22m"), "and so is wa update: {row:?}");
        assert_eq!(row.matches("\x1b[1m").count(), 2, "two bold words, not three: {row:?}");
        let frame = e.render();
        assert!(frame.contains(&format!("\x1b[29;1H\x1b[2K{row}")), "drawn on the row under the box");
        assert_eq!(e.footer_row(), 30, "with the status bar still on the last row");
        // With a run in flight the status line is above the box and the notice never moves there.
        e.status = true;
        assert_eq!((e.status_row(), e.session_row(), e.out_bottom()), (25, 29, 24),
            "the run's own line is above the box, the notice below it");
        assert!(e.render().contains(&format!("\x1b[29;1H\x1b[2K{row}")));
    }

    #[test]
    fn a_build_replaces_the_notice_on_the_same_row() {
        let mut e = Editor::default(); e.row = 29; e.width = 60; e.height = 3;
        e.session_notice = SESSION_NOTICE.into();
        e.build = "\u{27f3} building wasm-agent \u{25b5}\u{2591}\u{258f} compiling serde".into();
        let frame = e.render();
        assert!(frame.contains("\u{27f3} building wasm-agent"), "the loader is drawn");
        assert!(!frame.contains("Update available"), "and the notice is gone from the same row");
        assert_eq!(e.session_row(), 29, "the row does not move when the loader replaces the notice");
        assert_eq!(e.out_bottom(), 25, "nor does the chat");
        // The build ends: the loader goes, the notice is back without moving anything.
        e.build.clear();
        let after = e.render();
        assert!(after.contains("Update available (cccccccccccc)") && !after.contains("building wasm-agent"));
        assert_eq!(e.session_row(), 29);
    }

    #[test]
    fn a_tool_calls_progress_never_takes_the_row() {
        // Victor, 2026-11-10: a running call says what it is doing inside its own block in the
        // transcript (`crate::transcript::Transcript::live`); this row is the update notice's, the
        // loader's and the result's. The row therefore has no third claimant to give it to.
        let mut e = Editor::default(); e.row = 29; e.width = 80; e.height = 3;
        assert_eq!(e.session_content(), "");
        let chat = e.out_bottom();
        // The notice owns it, and the row is exactly the notice's.
        e.session_notice = SESSION_NOTICE.into();
        assert_eq!(crate::selection::plain(&e.session_content()), SESSION_NOTICE);
        assert!(e.render().contains("Update available (cccccccccccc)"));
        // A build replaces the notice on the same row.
        e.build = "\u{27f3} building wasm-agent compiling serde".into();
        assert!(e.session_content().contains("building wasm-agent"));
        assert!(!e.render().contains("Update available"));
        // And with neither, there is no row at all - never a call's line standing in for one.
        e.build.clear();
        e.session_notice.clear();
        assert_eq!(e.session_content(), "");
        assert_eq!(e.out_bottom(), chat, "no row: the chat keeps the row it had");
        assert!(!e.render().contains("bash"), "nothing about a tool is drawn under the box");
    }

    #[test]
    fn a_narrow_row_truncates_and_never_wraps() {
        let mut e = Editor::default(); e.row = 29; e.width = 40; e.height = 3;
        e.session_notice = SESSION_NOTICE.into();
        let row = crate::selection::plain(&e.session_content());
        assert_eq!(row.chars().count(), 40, "clipped to the terminal's width: {row}");
        assert!(row.ends_with('\u{2026}'), "with an ellipsis");
        assert!(!row.contains('\n'), "one row, never wrapped");
        let frame = e.render();
        assert!(!frame.contains(&format!("\x1b[28;1H\x1b[2K{row}")), "the box's bottom border is not the notice's row");
    }
    fn commands() -> Vec<Command> {
        ["/help", "/login", "/logout-all", "/remember"].iter().map(|name| Command {
            name: name.to_string(), args: *name == "/remember", hint: format!("hint for {name}") }).collect()
    }
    #[test]
    fn slash_opens_the_menu_and_enter_runs_the_selection() {
        let mut e = Editor::default(); e.row = 29; e.width = 60; e.height = 3; e.commands = commands();
        assert_eq!(e.bottom(), 29, "no menu: the box sits above the footer");
        assert_eq!(e.status_row(), 26, "idle: the row above the top divider (no status row reserved)");
        assert_eq!(e.out_bottom(), 26, "so the output ends right on the input");
        e.status = true;
        assert_eq!(e.out_bottom(), 25, "a run gives the status line its own row");
        e.status = false;
        type_bytes(&mut e, b"/");
        assert_eq!(e.menu_rows(), 4, "`/` lists every command");
        assert_eq!(e.bottom(), 29, "the box stays where it is");
        assert_eq!(e.status_row(), 22, "the menu opens upward: two empty box rows, two from the output");
        let frame = e.render();
        assert!(frame.contains("\x1b[23;1H\x1b[2K\x1b[38;2;177;185;249m/help"), "first command right under the status line, at the edge");
        assert!(frame.contains("\x1b[26;1H\x1b[2K") && frame.contains("/remember"), "last one right above the box (top border on 27)");
        assert!(frame.contains("\x1b[30;1H"), "and the footer stays under the box");
        type_bytes(&mut e, b"lo");
        assert_eq!(e.menu_rows(), 2, "typing narrows it");
        type_bytes(&mut e, b"\x1b[B");
        assert_eq!(e.text(), "/lo", "arrows move the selection, not the history");
        assert_eq!(type_bytes(&mut e, b"\r"), Action::Submit("/logout-all".into()), "Enter runs the selected command");
        assert_eq!(e.menu_rows(), 0);
    }
    #[test]
    fn tab_completes_and_esc_closes_the_menu() {
        let mut e = Editor::default(); e.row = 29; e.width = 60; e.height = 3; e.commands = commands();
        type_bytes(&mut e, b"/rem\t");
        assert_eq!(e.text(), "/remember ", "a command with arguments completes with a space");
        assert_eq!(e.menu_rows(), 0, "and the menu gets out of the way of the arguments");
        let mut e = Editor::default(); e.row = 29; e.width = 60; e.height = 3; e.commands = commands();
        type_bytes(&mut e, b"/h");
        assert!(e.escape(), "Esc closes an open menu");
        assert_eq!(e.menu_rows(), 0);
        assert_eq!(e.text(), "/h", "and keeps the draft");
        type_bytes(&mut e, b"e");
        assert_eq!(e.menu_rows(), 1, "typing again reopens it");
    }
    #[test]
    fn a_panel_selects_cancels_and_keeps_a_secret_out_of_its_frame() {
        let spec = serde_json::json!({"title": "Sign in", "options": [{"label": "ChatGPT"}, {"label": "OpenCode Go"}]});
        let mut p = Panel::from_spec(&spec, 60, 30);
        assert!(p.render().contains("\u{276f} 1. ChatGPT"));
        type_panel(&mut p, b"\x1b[B\r");
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "select", "index": 2})));
        type_panel(&mut p, b"1");
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "select", "index": 1})), "a digit picks directly");
        p.escape();
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "cancel"})));
        let mut k = Panel::from_spec(&serde_json::json!({"title": "Key", "input": "secret"}), 60, 30);
        type_panel(&mut k, b"\x1b[200~sk-abcdef123456\n\x1b[201~");
        let frame = k.render();
        assert!(!frame.contains("abcdef") && frame.contains("(15 characters)"), "the frame shows bullets, never the key");
        type_panel(&mut k, b"\r");
        assert_eq!(k.result.take(), Some(serde_json::json!({"action": "submit", "text": "sk-abcdef123456"})));
    }
    fn type_panel(p: &mut Panel, bytes: &[u8]) { for &b in bytes { p.feed(b); } }

    /// The three things the approval balloon needs from a panel and no other page did (`docs/APPROVE.md`):
    /// a field that keeps a sentence's spaces, a field that starts with text in it (edit in place), and
    /// letters a page names as shortcuts. None of them changes a page that did not ask for it.
    #[test]
    fn a_line_field_keeps_its_spaces_and_starts_from_its_value() {
        let spec = serde_json::json!({"title": "Edit", "input": "line", "value": "bom dia, tudo bem?"});
        let mut p = Panel::from_spec(&spec, 60, 30);
        assert!(p.render().contains("bom dia, tudo bem?"), "the draft is in the field, editable in place");
        // Backspace once, type the rest: what is submitted is the whole edited sentence.
        type_panel(&mut p, &[127]);
        type_panel(&mut p, b"!\r");
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "submit", "text": "bom dia, tudo bem!"})));
        // A `text` field is unchanged: it is a name, a key or a path, and whitespace still never lands.
        let mut t = Panel::from_spec(&serde_json::json!({"title": "Name", "input": "text"}), 60, 30);
        type_panel(&mut t, b"a b c\r");
        assert_eq!(t.result.take(), Some(serde_json::json!({"action": "submit", "text": "abc"})));
    }

    #[test]
    fn only_a_page_that_names_its_letters_has_them() {
        let spec = serde_json::json!({
            "title": "Draft for Laura",
            "lines": ["bom dia"],
            "options": [{"label": "Send as is"}, {"label": "Edit the text"}, {"label": "Reject with a note"}],
            "keys": {"e": 2, "r": 3},
        });
        type_panel_action(&spec, b'r', 3);
        type_panel_action(&spec, b'E', 2);
        // A letter the page did not name does nothing at all, exactly as before this existed.
        let mut quiet = Panel::from_spec(&spec, 60, 30);
        type_panel(&mut quiet, b"z");
        assert_eq!(quiet.result, None, "an unnamed letter is not a key");
        // And a page with no `keys` field is untouched by the feature.
        let plain = serde_json::json!({"title": "Sign in", "options": [{"label": "ChatGPT"}]});
        let mut p = Panel::from_spec(&plain, 60, 30);
        type_panel(&mut p, b"c");
        assert_eq!(p.result, None, "a page that named no letter keeps none");
    }

    // A letter that names an ACTION (`keys_action`) answers with the row the reader was on and does NOT
    // pick it: `/sessions` copies the id of the row under the cursor without switching to it.
    #[test]
    fn a_letter_that_names_an_action_answers_with_the_row_it_was_on() {
        let spec = serde_json::json!({
            "title": "Sessions",
            "options": [{"label": "this one"}, {"label": "beta"}, {"label": "gamma"}],
            "selected": 2,
            "keys_action": {"c": "copy", "r": "rename"},
        });
        let mut p = Panel::from_spec(&spec, 60, 30);
        type_panel(&mut p, b"c");
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "key", "key": "copy", "index": 2})),
            "c asks for the action on the second row");
        // It finishes the page like any other answer (a panel that keeps drawing after its answer has gone
        // reads keys and does nothing), and the caller re-opens it on the same row.
        type_panel(&mut p, &[0x1b, b'[', b'B']);
        type_panel(&mut p, b"R");
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "key", "key": "rename", "index": 3})),
            "Down then R: the action follows the cursor, and the letter is case-blind");
        // A letter nobody named is still not a key.
        type_panel(&mut p, b"z");
        assert_eq!(p.result, None, "an unnamed letter does nothing");
    }

    // A CLICK lands on a screen row, and a row of options is not where the panel starts: the hit test
    // walks the same plan the renderer draws (one plan, never a second copy of the layout).
    #[test]
    fn a_click_on_a_row_finds_the_option_that_row_is() {
        let spec = serde_json::json!({
            "title": "Sessions",
            "lines": ["two here"],
            "options": [
                {"label": "alpha", "copy": "11111111-1111-1111-1111-111111111111"},
                {"label": "beta", "hint": "answered", "copy": "22222222-2222-2222-2222-222222222222"},
                {"label": "gamma"},
            ],
        });
        let p = Panel::from_spec(&spec, 60, 30);
        // Nine rows in a 30-row screen: title, blank, one line, blank, three options, blank, hint - so
        // the first option is screen row 21 + 4 and the hint is the last one.
        assert_eq!(p.option_at(25), Some(0), "the first option row");
        assert_eq!(p.copy_at(26).as_deref(), Some("22222222-2222-2222-2222-222222222222"), "beta copies its id");
        assert_eq!(p.copy_at(27), None, "a row with no copy payload copies nothing");
        assert_eq!(p.option_at(24), None, "the blank row above the options is not one");
        assert_eq!(p.option_at(29), None, "the hint row is not one");
    }

    // Victor 29/11: a click on a row that copies answers the page as its copy KEY does, so the caller copies
    // and confirms on its own page by one path; a click anywhere else is not an answer.
    #[test]
    fn a_click_on_a_copy_row_answers_the_copy_key_and_nothing_else_does() {
        let spec = serde_json::json!({
            "title": "Sessions",
            "lines": ["two here"],
            "options": [
                {"label": "alpha", "copy": "11111111-1111-1111-1111-111111111111"},
                {"label": "beta", "copy": "22222222-2222-2222-2222-222222222222"},
                {"label": "gamma"},
            ],
            "keys_action": {"c": "copy"},
        });
        let mut p = Panel::from_spec(&spec, 60, 30);
        assert!(!p.click(27), "gamma copies nothing: not an answer");
        assert!(!p.click(24), "the blank row above the options: not an answer");
        assert_eq!(p.result, None);
        assert!(p.click(26), "beta copies its id");
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "key", "key": "copy", "index": 2, "via": "click"})));
        assert_eq!(p.selected, 1, "and the cursor is on the row that was clicked");
    }

    // A COPY FENCE on a page (/login's link): the opening row carries the chat's own icon, placed by the same
    // function (`┌─ ⧉ title`), every row of it copies the text, and Ctrl+Y copies it from a page with a field.
    #[test]
    fn a_copy_fence_on_a_page_wears_the_chat_icon_and_copies_by_click_or_ctrl_y() {
        let link = "https://example.invalid/sign-in?state=abc";
        let spec = serde_json::json!({
            "title": "Sign in",
            "lines": [
                "Open this link.",
                {"text": "\u{250c}\u{2500} sign-in link", "copy": link},
                {"text": format!("\u{2502} {link}"), "copy": link},
                {"text": "\u{2514}\u{2500}", "copy": link},
            ],
            "input": "secret",
        });
        let mut p = Panel::from_spec(&spec, 60, 30);
        let frame = p.render();
        assert!(frame.contains("\u{250c}\u{2500} \u{29c9} sign-in link"), "the fence opens with the chat's icon: {frame:?}");
        assert_eq!(frame.matches('\u{29c9}').count(), 1, "one icon, on the opening row");
        let plan = p.plan();
        let top = plan.top - 1;
        let fence_rows: Vec<usize> = plan.rows.iter().enumerate()
            .filter(|(_, (_, hit))| matches!(hit, Some(Hit::Line(_)))).map(|(at, _)| top + 1 + at).collect();
        assert_eq!(fence_rows.len(), 3, "the three fence rows are copy targets: {fence_rows:?}");
        for row in &fence_rows { assert_eq!(p.copy_at(*row).as_deref(), Some(link), "row {row} copies the link"); }
        assert_eq!(p.copy_at(top + 3), None, "the plain line above the fence copies nothing");
        assert!(p.click(fence_rows[1]));
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "key", "key": "copy", "index": 1, "line": 3, "via": "click"})));
        // Ctrl+Y on the secret field: the page's fence, and the field is not typed into.
        p.feed(25);
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "key", "key": "copy", "index": 1, "line": 2})));
        p.feed(b'x');
        assert_eq!(p.result, None, "letters still go into the field");
    }

    fn type_panel_action(spec: &serde_json::Value, key: u8, expected: usize) {
        let mut p = Panel::from_spec(spec, 60, 30);
        type_panel(&mut p, &[key]);
        assert_eq!(p.result.take(), Some(serde_json::json!({"action": "select", "index": expected})),
            "{:?} picks option {expected}", key as char);
    }
    #[test]
    fn a_long_list_scrolls_with_the_selection() {
        let options: Vec<serde_json::Value> = (1..=37).map(|n| serde_json::json!({"label": format!("model-{n:02}")})).collect();
        let mut p = Panel::from_spec(&serde_json::json!({"title": "Select model", "options": options, "selected": 30}), 60, 30);
        let frame = p.render();
        assert!(frame.contains("\u{276f} 30. model-30") && !frame.contains(" 9. model-09"), "the selected model is on screen");
        assert!(!frame.contains("model-01") && frame.contains("30/37"), "ten at a time, with the position");
        type_panel(&mut p, b"\x1b[B\x1b[B");
        assert!(p.render().contains("\u{276f} 32. model-32"), "and the window follows the arrows");
        assert!(p.height() <= 30, "the panel fits the screen");
    }
    #[test]
    fn up_and_down_walk_the_messages_and_ctrl_up_goes_to_the_transcript() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"first\r"); type_bytes(&mut e, b"second\r");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "second", "Up: the previous message");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "first");
        type_bytes(&mut e, b"\x1b[B"); assert_eq!(e.text(), "second", "Down: the next one");
        type_bytes(&mut e, b"\x1b[B"); assert_eq!(e.text(), "", "and back to an empty draft");
        type_bytes(&mut e, b"/login\r"); type_bytes(&mut e, b"/help\r");
        e.commands = commands();
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "/help");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "/login", "a recalled command does not open the menu");
        type_bytes(&mut e, b"\x1b[B"); assert_eq!(e.text(), "/help", "so Down walks forward again");
        type_bytes(&mut e, b"\x1b[B"); assert_eq!(e.text(), "");
        e.commands.clear();
        assert_eq!(type_bytes(&mut e, b"\x1b[1;5A"), Action::Nav, "Ctrl+Up enters the transcript");
        assert_eq!(type_bytes(&mut e, b"\x1b[5~"), Action::PageUp);
        assert_eq!(type_bytes(&mut e, b"\x1b[6~"), Action::PageDown);
    }
    #[test]
    fn up_and_down_move_between_draft_lines_before_the_history() {
        let mut e = Editor::default(); e.row = 24; e.width = 30; e.height = 3;
        type_bytes(&mut e, b"older\r");
        type_bytes(&mut e, b"one\ntwo\nthree");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "one\ntwo\nthree", "Up on the last line moves up a line");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.cursor, 3, "column kept, clamped to the shorter line");
        type_bytes(&mut e, b"\x1b[A"); assert_eq!(e.text(), "older", "Up on the first line: the previous message");
        type_bytes(&mut e, b"\x1b[B"); assert_eq!(e.text(), "one\ntwo\nthree", "Down on the last line: forward, back to the draft");
        type_bytes(&mut e, b"\x1b[1;5H\x1b[B"); assert_eq!(e.cursor, 4, "Down from the first line moves a line");
    }
    #[test]
    fn the_box_grows_to_thirty_percent_of_the_window_then_scrolls_under_a_bar() {
        // A 40-row window: the limit is 12 rows (30% of 40), not the three the view asked for.
        let mut e = Editor::default(); e.row = 39; e.width = 80; e.height = 3;
        for i in 0..40 { if i > 0 { e.insert('\n'); } for ch in format!("line{i:02}").chars() { e.insert(ch); } }
        assert_eq!(e.max_rows(), 12);
        let (top, bottom) = e.box_rows().expect("drawn");
        assert_eq!(bottom - top - 1, 12, "twelve draft rows between the two rules");
        let frame = e.render();
        assert!(frame.contains("line39") && frame.contains("line28") && !frame.contains("line27"), "the last twelve lines: {frame:?}");
        for row in top + 1..bottom {
            assert!(frame.contains(&format!("\x1b[{row};80H")), "the bar's cell on row {row}, in the last column");
        }
        assert!(frame.contains(crate::scroll::bar::THUMB) && frame.contains(crate::scroll::bar::TRACK), "the transcript's glyphs");
        // The wheel moves the lines, not the cursor; with the cursor's line out of the box it is hidden.
        assert!(e.wheel(true, 3));
        let frame = e.render();
        assert!(frame.contains("line25") && frame.contains("line36") && !frame.contains("line37"), "{frame:?}");
        assert!(e.cursor_frame().is_empty() && !frame.contains("\x1b[?25h"), "no cursor is placed outside the box");
        assert_eq!(e.cursor(), e.chars.len(), "the wheel never moves the cursor");
        for _ in 0..40 { e.wheel(true, 3); }
        assert!(e.render().contains("\u{276f} line00"), "the wheel stops at the first line");
        // A key is about the cursor: its line comes back.
        let _ = e.feed(b'x');
        assert!(e.render().contains("line39x"));
        // The limit follows the window: 12 rows -> three, 10 rows -> three.
        e.row = 11; assert_eq!(e.max_rows(), 3);
        e.row = 9; assert_eq!(e.max_rows(), 3);
        // A draft that fits has no bar and leaves the wheel to the chat.
        let mut short = Editor::default(); short.row = 39; short.width = 80; short.height = 3;
        for ch in "one\ntwo".chars() { short.insert(ch); }
        assert!(!short.wheel(true, 3) && !short.overflows());
        assert!(!short.render().contains(crate::scroll::bar::TRACK));
    }
    #[test]
    fn long_draft_does_not_wrap_terminal() {
        // A 12-row window (row 11): the box's limit is three rows there (30% of 12 is 3), which is the
        // limit this test was written against; at 16 rows the limit is four and the draft would fit.
        let mut e = Editor::default(); e.row = 11; e.width = 12; e.height = 3;
        type_bytes(&mut e, b"abcdefghijklmnopqrstuvwxyz0123456789");
        // Four rows of text in a three-row box: the last column is the scrollbar's, so the draft wraps at
        // nine cells (it was ten before the box had a bar) and the last three rows are the ones shown.
        assert!(e.render().contains("stuvwxyz0") && e.render().contains("123456789") && e.render().contains("jklmnopqr"));
        assert!(!e.render().contains("\u{276f} abcdef"), "older rows scroll out of the editor");
        assert_eq!(type_bytes(&mut e, b"\r"), Action::Submit("abcdefghijklmnopqrstuvwxyz0123456789".into()));
    }
    #[test]
    fn the_footer_shows_the_model_on_the_right() {
        let mut e = Editor::default(); e.row = 20; e.width = 40; e.height = 3;
        e.footer = "/ for commands".into(); e.footer_right = "gpt-6-luna".into();
        let frame = e.render();
        assert!(frame.contains("\x1b[21;1H\x1b[2K\x1b[38;2;119;119;119m/ for commands"), "hints at the left edge");
        assert!(frame.contains("\x1b[21;31H\x1b[38;2;153;153;153mgpt-6-luna"), "the model ends at the right edge");
    }

    /// A CONSOLE TOO SHORT FOR THE BOX STILL DRAWS ITS STATUS BAR (Fable, 03/12). The pinned-request-pty
    /// row shrinks to 60x3, where 3 rows is below the box's floor: the bar is drawn on the last row at the
    /// console's width and nothing else of the box is. Before this, `render` returned NOTHING below the
    /// floor and the node kept drawing a 100-column, 40-row frame into the 3-row window: the bar's model
    /// was placed at column 77, the terminal clamped the cursor and wrapped it, and the row's assertion
    /// failed on a frame laid out for a window that no longer existed.
    #[test]
    fn a_short_console_draws_the_status_bar_and_nothing_else() {
        let mut e = Editor::default(); e.row = 2; e.width = 60; e.height = 3;
        e.footer = "/ for commands".into(); e.footer_right = "deepseek-v4.1-flash\u{b7}high".into();
        let frame = e.render();
        assert!(frame.contains("\x1b[3;1H\x1b[2K"), "the bar is on the last of the three rows: {frame:?}");
        // 24 cells of model in 60 columns: it starts at 60 - 24 + 1 and ends on the last column.
        assert!(frame.contains("\x1b[3;37H"), "the model is placed inside the console, not past it: {frame:?}");
        assert!(frame.contains("deepseek-v4.1-flash\u{b7}high"), "and is whole: {frame:?}");
        assert!(!frame.contains("\u{2500}"), "no box border at a console too short for the box: {frame:?}");
        assert!(!frame.contains("\u{276f}"), "and no draft row either: {frame:?}");
    }

    // ---- the twin-render contract -----------------------------------------------------------------
    // `lua/core/cli_view.lua` draws the same console as this editor, and on 2026-11-11 two rendering
    // bugs came from the twins disagreeing (the status-row geometry and `session_content`) rather than
    // from either being wrong alone. Both tests read `fixtures/twin-frames.json`: the Lua one is
    // scripts/test-twin-render.lua, and this is the Rust one, so a change to either renderer that the
    // other does not follow fails where it was made.
    fn strip_ansi(text: &str) -> String {
        let mut out = String::new();
        let mut skip = false;
        for ch in text.chars() {
            if ch == '\u{1b}' { skip = true; }
            else if skip { if ch == 'm' { skip = false; } }
            else { out.push(ch); }
        }
        out
    }

    #[test]
    fn twin_frames_agree_with_the_shared_fixture() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../fixtures/twin-frames.json");
        let text = std::fs::read_to_string(&path)
            .unwrap_or_else(|error| panic!("cannot read {}: {error}", path.display()));
        let fixture: serde_json::Value = serde_json::from_str(&text).expect("fixtures/twin-frames.json is valid JSON");
        let cases = fixture["cases"].as_array().expect("the fixture has cases");
        assert!(!cases.is_empty(), "the twin-render contract has no cases");
        for case in cases {
            let name = case["name"].as_str().expect("every case is named");
            let rows = case["rows"].as_u64().expect("rows") as usize;
            let width = case["width"].as_u64().expect("width") as usize;
            let mut editor = Editor::default();
            // The editor's `row` is the input row, which is the row above the footer.
            editor.row = rows - 1;
            editor.width = width;
            editor.height = 3;
            editor.session_notice = case["notice"].as_str().unwrap_or("").to_string();
            editor.build = case["build"].as_str().unwrap_or("").to_string();
            assert_eq!(editor.session_row(), rows - 1, "{name}: the session row is the row above the footer");
            assert_eq!(editor.footer_row(), rows, "{name}: the footer is the screen's last row");
            let drawn = strip_ansi(&editor.session_content());
            match case["session_text"].as_str() {
                Some(want) => assert_eq!(drawn, want, "{name}: session_content"),
                None => assert!(drawn.is_empty(), "{name}: nothing claims the row, so nothing is drawn (got {drawn:?})"),
            }
        }
    }

    /// The screen row the draft is drawn on, for an editor whose box sits at the bottom of an
    /// otherwise empty screen (no session row, no wakes row) with a draft of N text rows.
    fn draft_row(editor: &Editor, lines: usize) -> usize {
        editor.bottom() - lines
    }

    #[test]
    fn kill_keys_act_on_the_selection_when_there_is_one() {
        // Ctrl+K / Ctrl+U / Ctrl+W with text selected kill the selection, the way every editor does.
        // Without a selection they stay the line and word kills they were.
        for (key, label) in [(11u8, "Ctrl+K"), (21, "Ctrl+U"), (23, "Ctrl+W")] {
            let mut e = Editor::default();
            e.width = 80;
            type_bytes(&mut e, b"one two three");
            e.select(4, 7); // "two"
            assert_eq!(e.selected_text().as_deref(), Some("two"), "{label} starts from a selection");
            e.feed(key);
            assert_eq!(e.text(), "one  three", "{label} removes the selection, not the rest of the line");
            assert_eq!(e.cursor, 4, "{label} leaves the cursor where the selection began");
            assert_eq!(e.selection(), None, "{label} ends the selection");
            e.feed(26);
            assert_eq!(e.text(), "one two three", "{label} is one undo step");
        }
        // A selection made backwards behaves the same.
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"alpha beta gamma");
        e.select(10, 6); // "beta", selected right to left
        e.feed(21);
        assert_eq!(e.text(), "alpha  gamma", "Ctrl+U with a backwards selection kills it, not the prefix");
        // With nothing selected the three keys are unchanged.
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"abc def\x1b[D\x1b[D\x1b[D\x1b[D");
        e.feed(11);
        assert_eq!(e.text(), "abc", "Ctrl+K truncates at the cursor");
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"abc def\x1b[D\x1b[D\x1b[D\x1b[D");
        e.feed(21);
        assert_eq!(e.text(), " def", "Ctrl+U kills the prefix and keeps what follows the cursor");
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"abc def");
        e.feed(23);
        assert_eq!(e.text(), "abc ", "Ctrl+W kills the preceding word");
    }

    #[test]
    fn ctrl_x_and_ctrl_y_are_undo_and_redo_on_the_byte_and_from_kitty() {
        let mut e = Editor::default();
        e.width = 80;
        type_bytes(&mut e, b"hello world");
        e.feed(26);
        assert_eq!(e.text(), "hello", "Ctrl+Z (byte 26) undoes");
        e.feed(24);
        assert_eq!(e.text(), "hello world", "Ctrl+X (byte 24) redoes");
        e.feed(26);
        assert_eq!(e.text(), "hello");
        assert_eq!(type_bytes(&mut e, b"\x1b[121;5u"), Action::None, "kitty's Ctrl+Y is a key, not text");
        assert_eq!(e.text(), "hello world", "kitty's Ctrl+Y redoes");
        assert!(!e.text().contains("121"), "and it never lands in the draft");
        e.feed(26);
        assert_eq!(e.text(), "hello");
        assert_eq!(type_bytes(&mut e, b"\x1b[120;5u"), Action::None, "kitty's Ctrl+X is a key, not text");
        assert_eq!(e.text(), "hello world", "kitty's Ctrl+X redoes, as byte 24 does");
        assert!(!e.text().contains("120"), "and it never lands in the draft");
    }

    #[test]

    /// The other direction of the table's promise: a key the dispatcher handles must be a row.
    /// Every control byte with no row leaves the draft exactly as it was, any other character is
    /// text (the row that says so), and an escape sequence nobody binds is swallowed whole - so a
    /// binding added here and not to KEYMAP fails this test instead of drifting out of /keybindings.
    #[test]
    fn no_key_outside_the_table_does_anything() {
        for byte in 0u8..=127 {
            if crate::keymap::draft_byte(byte).is_some() { continue; }
            let mut e = Editor::default();
            type_bytes(&mut e, b"abc");
            let before = (e.text(), e.cursor(), e.bash, e.selected_text());
            let action = e.feed(byte);
            if byte >= 32 && byte != 127 {
                assert_eq!(e.text(), format!("abc{}", byte as char), "{} is a character, and it types", byte);
                assert_eq!(action, Action::None, "{} types, so it reports nothing", byte);
            } else {
                assert_eq!((e.text(), e.cursor(), e.bash, e.selected_text()), before,
                    "the control byte {byte} changed the draft but is not a row in /keybindings");
                assert_eq!(action, Action::None, "the control byte {byte} answers {action:?} but is not a row in /keybindings");
            }
        }
    }

    /// A terminal sends more sequences than a draft binds (a colour set, an unknown key). None of
    /// their bytes may reach the prompt, and none may become a key: the table names the keys, and
    /// everything else is swallowed to its final byte.
    #[test]
    fn an_escape_sequence_nobody_binds_is_swallowed() {
        let mut e = Editor::default();
        type_bytes(&mut e, b"ab");
        for sequence in [b"\x1b[38;5;9m".as_slice(), b"\x1b[99~", b"\x1b[1;9P", b"\x1bOz", b"\x1b[13;9u"] {
            type_bytes(&mut e, sequence);
            assert_eq!(e.text(), "ab", "{:?} left bytes in the draft", String::from_utf8_lossy(sequence));
        }
        assert_eq!(e.escape.len(), 0, "and the decoder is not stuck mid-sequence");
    }
    fn index_at_maps_a_cell_to_a_draft_index_and_never_splits_a_wide_character() {
        // The mouse drag in the input box turns a screen cell into a draft index (host.rs,
        // handle_mouse). A wide character is two cells and ONE index: a press on either half must land
        // on the character, never inside it.
        let mut e = Editor::default();
        e.row = 20;
        e.width = 80;
        e.height = 4;
        type_bytes(&mut e, "\u{4f60}\u{597d}ab".as_bytes());
        let row = draft_row(&e, 1);
        assert_eq!(e.index_at(row, 3), Some(0), "the first cell of the wide character");
        assert_eq!(e.index_at(row, 4), Some(0), "and its second cell: both are one index");
        assert_eq!(e.index_at(row, 5), Some(1), "the second wide character");
        assert_eq!(e.index_at(row, 6), Some(1));
        assert_eq!(e.index_at(row, 7), Some(2), "an ASCII character is one cell");
        assert_eq!(e.index_at(row, 8), Some(3));
        assert_eq!(e.index_at(row, 9), Some(4), "past the end of the text is the end of the draft");
        assert_eq!(e.index_at(row - 1, 3), None, "above the box there is no index");
        assert_eq!(e.index_at(row + 1, 3), None, "and below it the border is not text");
    }

    #[test]
    fn a_mouse_drag_over_the_box_selects_between_the_two_cells() {
        // The two halves of a drag, as host.rs drives them: a press turns its cell into an index and
        // calls click(); the drag turns the cell under the pointer into one and calls select().
        let mut e = Editor::default();
        e.row = 20;
        e.width = 80;
        e.height = 4;
        type_bytes(&mut e, b"select this word");
        let row = draft_row(&e, 1);
        let anchor = e.index_at(row, 3).expect("the press lands in the text");
        e.click(anchor);
        assert_eq!(e.selection(), None, "a press alone selects nothing");
        e.select(anchor, e.index_at(row, 9).expect("so does the drag"));
        assert_eq!(e.selected_text().as_deref(), Some("select"), "the drag selects what it crossed");
        // Dragging to a cell left of the press selects to the left.
        let back = e.index_at(row, 14).expect("the far cell");
        e.select(back, anchor);
        assert_eq!(e.selected_text().as_deref(), Some("select this"), "dragging backwards selects to the left");
        // A release on the press's own cell selects nothing (host.rs clears it the same way).
        e.click(anchor);
        e.select(anchor, anchor);
        assert_eq!(e.selection(), None);
        // With no selection Ctrl+C is what it was: no copy, and (between runs) a note about the draft.
        assert_eq!(e.feed(3), Action::None, "an empty drag leaves Ctrl+C to interrupt, not to copy");
    }

}
