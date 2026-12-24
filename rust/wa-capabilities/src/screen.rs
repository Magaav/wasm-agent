//! The transcript's handle in the node: THE SAME CALLS, answered by the terminal program
//! (`rust/wa-term/src/bin/wa-term.rs`) over `wa-term-proto`.
//!
//! There is ONE path now. The in-process `Transcript` was deleted in the last slice of
//! `wa-term-own-program`: its answers are recorded in `tests/golden/term_log.txt` (captured from the
//! old path before it went) and the wire is compared against that file on every run, so the move is
//! judged by the bytes it replaced. A display-only change is now built into `wa-term` and installed
//! there; the node is not rebuilt for it.
//!
//! Refusals, never a silent fallback: the first call attaches - the program is looked for at
//! beside this executable, the fixed place the installer puts it (there is no override): the pair
//! three) - and the handshake compares protocol numbers (`term_protocol_mismatch` names both). A
//! failure STICKS: every later call draws nothing, and the name is printed once to stderr.
use std::cell::RefCell;
use std::io::{BufReader, BufWriter};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{mpsc, Arc, Condvar, Mutex};

use serde_json::{json, Value};
use wa_term_proto::{self as proto, Failure};

/// The scrollbar as the node reads it back from the program's last frame: what a press is measured
/// against. It is `wa_term::scroll::bar::Bar`'s four numbers, in the node's own words now that the
/// node no longer links that crate.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Bar {
    pub track: usize,
    pub total: usize,
    pub first: usize,
    pub active: bool,
}

impl Bar {
    /// Whether there is anything to scroll: a chat that fits its region has a bar that no click can
    /// move, and a click on it says nothing.
    pub fn scrolling(&self) -> bool { self.total > self.track }
}

/// One agent THIS session spawned, as the program's `Editor` draws it on its strip: the id the operator
/// knows it by, the state its own session row records (`lua/core/child_state.lua`), and the last thing it
/// SAID - already one line, already cut (`lua/core/memory.lua`'s `children_of`, 300 characters).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ChildRow { pub id: String, pub state: String, pub commentary: String }

/// The input box's state, as the program's own `Editor` answers it (`editor_state` on the wire):
/// every number the node used to read off the struct when it held the editor in process.
#[derive(Clone, Debug, Default)]
pub struct EditorState {
    pub row: usize,
    pub width: usize,
    pub height: usize,
    pub status: bool,
    pub out_bottom: usize,
    pub status_row: usize,
    pub footer_row: usize,
    pub session_row: usize,
    pub wakes_row: usize,
    pub bottom: usize,
    pub box_rows: Option<(usize, usize)>,
    pub menu_rows: usize,
    pub draft: String,
    pub selection: Option<(usize, usize)>,
    pub empty: bool,
    pub bash: bool,
    pub pasting: bool,
    pub footer: String,
    pub footer_right: String,
    /// The lines the node SET and the editor holds: kept so a change is only sent when it differs.
    pub wakes: String,
    pub build: String,
    pub session_notice: String,
    pub queued: Vec<String>,
    pub notice: String,
    pub wakes_content: String,
    pub session_content: String,
    /// THE SPAWNED-AGENTS STRIP: the agents themselves, the read's failure in a key of its own (a failed
    /// read keeps a row; an empty list draws none), the rows the program draws, where the first of them
    /// starts, and the window - which agent is first, how many there are, and whether the strip holds the
    /// keys.
    pub children: Vec<ChildRow>,
    pub children_error: String,
    pub children_content: Vec<String>,
    pub children_row: usize,
    pub children_rows: usize,
    pub children_at: usize,
    pub children_total: usize,
    pub children_focus: bool,
    pub cursor_frame: String,
}

impl EditorState {
    /// The box's bottom border: the row above the footer, one higher while the session-status-content
    /// line has something to say. Read off the numbers the editor answered with, so the node and the
    /// editor cannot disagree.
    pub fn bottom(&self) -> usize { self.bottom }
    /// The footer row: the last row of the screen.
    pub fn footer_row(&self) -> usize { self.footer_row }
    /// The input's top divider and the draft's own rows.
    pub fn box_rows(&self) -> Option<(usize, usize)> { self.box_rows }
    /// The rows the slash menu takes above the status line.
    pub fn menu_rows(&self) -> usize { self.menu_rows }
    /// Inside a paste: an Esc there is the paste's end marker, never the Esc key.
    pub fn pasting(&self) -> bool { self.pasting }
    /// Nothing typed and not in bash mode.
    pub fn draft_empty(&self) -> bool { self.empty }
    pub fn status_row(&self) -> usize { self.status_row }
    pub fn session_row(&self) -> usize { self.session_row }
    pub fn wakes_row(&self) -> usize { self.wakes_row }
    pub fn out_bottom(&self) -> usize { self.out_bottom }
    /// The strip's first (topmost) row and how many rows it takes: the rows the program draws between the
    /// wake row and the session-status-content row.
    pub fn children_row(&self) -> usize { self.children_row }
    pub fn children_rows(&self) -> usize { self.children_rows }
    /// The rows themselves, as the program drew them: one screen row each, painted.
    pub fn children_content(&self) -> &[String] { &self.children_content }
    pub fn selection(&self) -> Option<(usize, usize)> { self.selection }
    /// The state the editor answered with, as one change: the console caches this after every call
    /// that can move the box (a key, a resize, a session line), and lays out from it.
    pub fn setup(&self) -> EditorSetup {
        EditorSetup {
            row: Some(self.row),
            width: Some(self.width),
            height: Some(self.height),
            status: Some(self.status),
            bash: Some(self.bash),
            footer: Some(self.footer.clone()),
            footer_right: Some(self.footer_right.clone()),
            ..Default::default()
        }
    }
}

/// A key's answer in the node's own words, decoded from the program's `editor_key` reply. The console
/// loop matches on this exactly where it used to match `wa_term::terminal_editor::Action`.
#[derive(Clone, Debug, PartialEq)]
pub enum EditorAction {
    None,
    Fleet,
    Submit(String),
    SubmitNow(String),
    Eof,
    Interrupt,
    Nav,
    PageUp,
    PageDown,
    Bottom,
    Copy(String),
    Paste,
    Pasted(usize),
}

/// The open panel, as the program answers it: its size and what it costs the chat. Its lines are the
/// frame's business and never cross the wire as state.
#[derive(Clone, Copy, Debug, Default)]
pub struct PanelState {
    /// Zero-based index, used to keep the same target across a live refresh.
    pub selected: usize,
    pub width: usize,
    pub rows: usize,
    /// The rows it takes at the bottom of the screen (`Panel::height`).
    pub height: usize,
    /// Inside a paste: an Esc there is the paste's end marker.
    pub pasting: bool,
    /// The reader answered: `panel_take` has something to give.
    pub done: bool,
}

#[derive(Default)]
pub struct MenuReply {
    pub handled: bool,
    pub panel: Option<PanelState>,
    pub copy: Option<String>,
}

fn panel_state_of(value: &Value) -> PanelState {
    let number = |key: &str| value.get(key).and_then(Value::as_u64).unwrap_or(0) as usize;
    PanelState {
        selected: number("selected"),
        width: number("width"),
        rows: number("rows"),
        height: number("height"),
        pasting: value.get("pasting").and_then(Value::as_bool).unwrap_or(false),
        done: value.get("done").and_then(Value::as_bool).unwrap_or(false),
    }
}

/// The launch animation as the program describes it: its size, its plan, and its current frame's delay.
#[derive(Clone, Copy, Debug, Default)]
pub struct OpeningView {
    pub width: usize,
    pub height: usize,
    pub planned_ms: u64,
    pub frames: usize,
    pub delay_ms: u64,
}

fn opening_view(value: &Value) -> OpeningView {
    let number = |key: &str| value.get(key).and_then(Value::as_u64).unwrap_or(0) as usize;
    OpeningView {
        width: number("width"),
        height: number("height"),
        planned_ms: value.get("planned_ms").and_then(Value::as_u64).unwrap_or(0),
        frames: number("frames"),
        delay_ms: value.get("delay_ms").and_then(Value::as_u64).unwrap_or(0),
    }
}

/// The chat's own key, as the transcript names it (`wa_term::transcript::NavKey`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NavKey { None, Up, Down, Right, Left, Pin, PageUp, PageDown, Exit, Bottom, Other(Vec<u8>) }

/// A console act, as the program's keymap table names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostAct { Pin, CopySelection, Escape }

fn host_act_of(name: &str) -> Option<HostAct> {
    Some(match name {
        "pin" => HostAct::Pin,
        "copy_selection" => HostAct::CopySelection,
        "escape" => HostAct::Escape,
        _ => return None,
    })
}

/// The pointer event a gesture belongs to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pose { Press, Drag, Release, Wheel, Motion }

/// A pointer gesture, as the program's keymap table names it: what a press or a drag means.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Gesture {
    BarJump, DraftPress, ExpandToggle, LinkCopy, BlockCopy, PinJump, JumpBottom,
    NoticeDismiss, TranscriptSelection, SelectDrag, Wheel, Hover,
}

fn gesture_of(name: &str) -> Option<Gesture> {
    Some(match name {
        "bar_jump" => Gesture::BarJump,
        "draft_press" => Gesture::DraftPress,
        "expand_toggle" => Gesture::ExpandToggle,
        "link_copy" => Gesture::LinkCopy,
        "block_copy" => Gesture::BlockCopy,
        "pin_jump" => Gesture::PinJump,
        "jump_bottom" => Gesture::JumpBottom,
        "notice_dismiss" => Gesture::NoticeDismiss,
        "transcript_selection" => Gesture::TranscriptSelection,
        "select_drag" => Gesture::SelectDrag,
        "wheel" => Gesture::Wheel,
        "hover" => Gesture::Hover,
        _ => return None,
    })
}

/// The state the node SETS on the editor, one call per change: what the console knows and the editor
/// draws. Absent fields keep what the editor has, so a change sends only what changed (`editor_setup`).
#[derive(Clone, Debug, Default)]
pub struct EditorSetup {
    pub row: Option<usize>,
    pub width: Option<usize>,
    pub height: Option<usize>,
    pub status: Option<bool>,
    pub bash: Option<bool>,
    pub queued: Option<Vec<String>>,
    pub history: Option<Vec<String>>,
    pub wakes: Option<String>,
    /// The spawns strip: the agents the session read's `children` block answered with, the failure it
    /// answered with instead when it could not read them, and whether the strip holds the keys.
    pub children: Option<Vec<ChildRow>>,
    pub children_error: Option<String>,
    pub children_focus: Option<bool>,
    pub build: Option<String>,
    pub session_notice: Option<String>,
    pub footer: Option<String>,
    pub footer_right: Option<String>,
    /// The slash menu's commands: `(name, takes args, hint)`.
    pub commands: Option<Vec<(String, bool, String)>>,
}

impl EditorSetup {
    /// The whole object the wire takes, omitting what this change does not touch.
    fn to_json(&self) -> Value {
        let mut spec = serde_json::Map::new();
        if let Some(row) = self.row { spec.insert("row".into(), json!(row)); }
        if let Some(width) = self.width { spec.insert("width".into(), json!(width)); }
        if let Some(height) = self.height { spec.insert("height".into(), json!(height)); }
        if let Some(status) = self.status { spec.insert("status".into(), json!(status)); }
        if let Some(bash) = self.bash { spec.insert("bash".into(), json!(bash)); }
        if let Some(queued) = &self.queued { spec.insert("queued".into(), json!(queued)); }
        if let Some(history) = &self.history { spec.insert("history".into(), json!(history)); }
        if let Some(value) = &self.wakes { spec.insert("wakes".into(), json!(value)); }
        if let Some(children) = &self.children {
            let list: Vec<Value> = children.iter().map(|child| json!({
                "id": child.id, "state": child.state, "commentary": child.commentary,
            })).collect();
            spec.insert("children".into(), json!(list));
        }
        if let Some(value) = &self.children_error { spec.insert("children_error".into(), json!(value)); }
        if let Some(on) = self.children_focus { spec.insert("children_focus".into(), json!(on)); }
        if let Some(value) = &self.build { spec.insert("build".into(), json!(value)); }
        if let Some(value) = &self.session_notice { spec.insert("session_notice".into(), json!(value)); }
        if let Some(value) = &self.footer { spec.insert("footer".into(), json!(value)); }
        if let Some(value) = &self.footer_right { spec.insert("footer_right".into(), json!(value)); }
        if let Some(commands) = &self.commands {
            let list: Vec<Value> = commands.iter()
                .map(|(name, args, hint)| json!({ "name": name, "args": args, "hint": hint }))
                .collect();
            spec.insert("commands".into(), json!(list));
        }
        Value::Object(spec)
    }
}

/// An action decoded from the wire: the tag the program sent, never a guess.
fn editor_action(value: &Value) -> EditorAction {
    let text = || value.get("text").and_then(Value::as_str).unwrap_or_default().to_string();
    match value.get("kind").and_then(Value::as_str).unwrap_or("none") {
        "submit" => EditorAction::Submit(text()),
        "submit_now" => EditorAction::SubmitNow(text()),
        "eof" => EditorAction::Eof,
        "interrupt" => EditorAction::Interrupt,
        "fleet" => EditorAction::Fleet,
        "nav" => EditorAction::Nav,
        "page_up" => EditorAction::PageUp,
        "page_down" => EditorAction::PageDown,
        "bottom" => EditorAction::Bottom,
        "copy" => EditorAction::Copy(text()),
        "paste" => EditorAction::Paste,
        "pasted" => EditorAction::Pasted(value.get("from").and_then(Value::as_u64).unwrap_or(0) as usize),
        _ => EditorAction::None,
    }
}

fn editor_state_of(value: &Value) -> EditorState {
    let number = |key: &str| value.get(key).and_then(Value::as_u64).unwrap_or(0) as usize;
    let boolean = |key: &str| value.get(key).and_then(Value::as_bool).unwrap_or(false);
    let line = |key: &str| value.get(key).and_then(Value::as_str).unwrap_or_default().to_string();
    let pair = |key: &str| value.get(key).and_then(Value::as_array).and_then(|pair| {
        Some((pair.first()?.as_u64()? as usize, pair.get(1)?.as_u64()? as usize))
    });
    EditorState {
        row: number("row"),
        width: number("width"),
        height: number("height"),
        status: boolean("status"),
        out_bottom: number("out_bottom"),
        status_row: number("status_row"),
        footer_row: number("footer_row"),
        session_row: number("session_row"),
        wakes_row: number("wakes_row"),
        bottom: number("bottom"),
        box_rows: pair("box_rows"),
        menu_rows: number("menu_rows"),
        draft: line("draft"),
        selection: pair("selection"),
        empty: boolean("empty"),
        bash: boolean("bash"),
        pasting: boolean("pasting"),
        footer: line("footer"),
        footer_right: line("footer_right"),
        wakes: line("wakes"),
        build: line("build"),
        session_notice: line("session_notice"),
        queued: value.get("queued").and_then(Value::as_array).map(|items| items.iter().filter_map(Value::as_str).map(str::to_string).collect()).unwrap_or_default(),
        notice: line("notice"),
        wakes_content: line("wakes_content"),
        session_content: line("session_content"),
        children: value.get("children").and_then(Value::as_array).map(|items| items.iter().filter_map(|item| {
            let id = item.get("id").and_then(Value::as_str)?;
            Some(ChildRow {
                id: id.to_string(),
                state: item.get("state").and_then(Value::as_str).unwrap_or_default().to_string(),
                commentary: item.get("commentary").and_then(Value::as_str).unwrap_or_default().to_string(),
            })
        }).collect()).unwrap_or_default(),
        children_error: line("children_error"),
        children_content: value.get("children_content").and_then(Value::as_array)
            .map(|items| items.iter().filter_map(Value::as_str).map(str::to_string).collect()).unwrap_or_default(),
        children_row: number("children_row"),
        children_rows: number("children_rows"),
        children_at: number("children_at"),
        children_total: number("children_total"),
        children_focus: boolean("children_focus"),
        cursor_frame: line("cursor_frame"),
    }
}

/// The console's transcript, answered by the terminal program.
pub struct Screen {
    remote: Remote,
}

impl Default for Screen {
    fn default() -> Self { Screen { remote: Remote::new(None, default_wire()) } }
}

impl Screen {
    /// A handle whose program's path is stated instead of looked for: the console looks it up
    /// (beside the executable), and a test names the binary it built.
    /// The stream wire, the console's default; [`Screen::remote_with`] names the other.
    pub fn remote_at(program: impl Into<std::path::PathBuf>) -> Screen { Screen::remote_with(program, proto::Wire::Stream) }

    /// A handle on a stated program over a stated wire (a test runs one log over both).
    pub fn remote_with(program: impl Into<std::path::PathBuf>, wire: proto::Wire) -> Screen {
        Screen { remote: Remote::new(Some(program.into()), wire) }
    }

    /// Whether this console speaks the stream wire (protocol 3): the program says when a frame is due.
    pub fn streams(&self) -> bool { self.remote.streams() }

    /// The refusal that must stop the console from starting, if there is one: the program is not
    /// there, or it speaks another protocol. `None` once the program has answered the handshake.
    pub fn attach_error(&mut self) -> Option<Failure> { self.remote.attach().err() }

    /// Whether the console has a frame to draw: every reply carries the program's `dirty` flag.
    pub fn dirty(&self) -> bool { self.remote.dirty() }

    /// The node says a frame is due (a resize is the node's own reason and never reaches the
    /// program): the flag is kept here and ORed with the program's until the frame is out.
    pub fn mark_dirty(&mut self) { self.remote.mark_dirty() }

    /// The frame is out: the flag is cleared on both sides, so the next tick draws nothing.
    pub fn clean(&mut self) { self.remote.clean() }

    pub fn write(&mut self, text: &str) {
        self.remote.nothing("write", json!([text]))
    }
    pub fn write_marked(&mut self, text: &str, request: bool) {
        self.remote.nothing("write_marked", json!([text, request]))
    }
    pub fn block(&mut self, topic: bool) {
        self.remote.nothing("block", json!([topic]))
    }
    pub fn code_block(&mut self) {
        self.remote.nothing("code_block", json!([]))
    }
    pub fn fold_code(&mut self, summary: &str) -> bool {
        self.remote.want_bool("fold_code", json!([summary]))
    }
    pub fn head(&mut self, text: &str) -> bool {
        self.remote.want_bool("head", json!([text]))
    }
    pub fn live(&mut self, text: Option<&str>) {
        self.remote.nothing("live", json!([text]))
    }
    pub fn request_pending(&mut self, said: &str, width: usize) {
        self.remote.nothing("request_pending", json!([said, width]))
    }
    pub fn request_adopt(&mut self, said: &str, rows: &str) -> bool {
        self.remote.want_bool("request_adopt", json!([said, rows]))
    }
    pub fn rewrite(&mut self, offset: isize, text: &str) -> bool {
        self.remote.want_bool("rewrite", json!([offset, text]))
    }
    pub fn pin_toggle(&mut self) -> Option<bool> {
        self.remote.want("pin_toggle", json!([])).ok().and_then(|value| value.as_bool())
    }
    pub fn copyable(&mut self, markers: &[(usize, String)]) {
        self.remote.nothing("copyable", json!([markers]))
    }
    pub fn expandable(&mut self, markers: &[(usize, String)]) {
        self.remote.nothing("expandable", json!([markers]))
    }
    pub fn cardable(&mut self, ranges: &[(usize, usize)]) {
        self.remote.nothing("cardable", json!([ranges]))
    }
    pub fn copy_first(&mut self, text: &str) -> bool {
        self.remote.want_bool("copy_first", json!([text]))
    }
    pub fn copy_at(&self, row: usize, col: usize) -> Option<String> {
        self.remote.want("copy_at", json!([row, col])).ok().and_then(|value| value.as_str().map(str::to_string))
    }
    pub fn copy_hover(&mut self, row: usize, col: usize) -> bool {
        self.remote.want_bool("copy_hover", json!([row, col]))
    }
    pub fn expand_at(&mut self, row: usize) -> bool {
        self.remote.want_bool("expand_at", json!([row]))
    }
    pub fn expand_hover(&mut self, row: usize) -> bool {
        self.remote.want_bool("expand_hover", json!([row]))
    }
    pub fn topics(&self) -> Vec<usize> {
        self.remote.want("topics", json!([])).ok()
            .and_then(|value| value.as_array().map(|list| list.iter().filter_map(Value::as_u64).map(|n| n as usize).collect()))
            .unwrap_or_default()
    }
    pub fn focus_prev(&mut self) -> bool {
        self.remote.want_bool("focus_prev", json!([]))
    }
    pub fn focus_next(&mut self) -> bool {
        self.remote.want_bool("focus_next", json!([]))
    }
    pub fn set_expanded(&mut self, expanded: bool) {
        self.remote.nothing("set_expanded", json!([expanded]))
    }
    pub fn unfocus(&mut self) {
        self.remote.nothing("unfocus", json!([]))
    }
    pub fn page(&mut self, rows: isize) {
        self.remote.nothing("page", json!([rows]))
    }
    pub fn hold(&mut self) {
        self.remote.nothing("hold", json!([]))
    }
    pub fn sync(&mut self) {
        self.remote.nothing("sync", json!([]))
    }
    pub fn to_bottom(&mut self) {
        self.remote.nothing("to_bottom", json!([]))
    }
    pub fn following(&self) -> bool {
        self.remote.want_bool("following", json!([]))
    }
    /// The notice row. `now` is the caller's clock in process and meaningless over the wire: the
    /// program reads its own (`rust/wa-term/src/session.rs`), so the two-second rule has one owner.
    pub fn notice(&mut self, text: &str, _now: std::time::Instant, sticky: bool) -> bool {
        self.remote.want_bool("notice", json!([text, sticky]))
    }
    pub fn clear_notice(&mut self) -> bool {
        self.remote.want_bool("clear_notice", json!([]))
    }
    pub fn expire_notice(&mut self, _now: std::time::Instant) -> bool {
        // THE PROGRAM SPEAKS FIRST on the stream wire: its own clock took the notice away and said so
        // (`notice_expired`); asking is the reply wire's 8 Hz poll.
        // The program's clock only says the notice is due; the call that takes it away is made here, under the
        // console's lock, so it never lands between two calls of a frame (review finding 4).
        if self.remote.streams() && !self.remote.take_event("notice_expired") { return false }
        self.remote.want_bool("expire_notice", json!([]))
    }
    pub fn on_pin(&self, row: usize) -> bool {
        self.remote.want_bool("on_pin", json!([row]))
    }
    pub fn on_notice(&self, row: usize) -> bool {
        self.remote.want_bool("on_notice", json!([row]))
    }
    pub fn on_pill(&self, row: usize, col: usize, height: usize) -> bool {
        self.remote.want_bool("on_pill", json!([row, col, height]))
    }
    pub fn jump_to_pinned(&mut self, width: usize) -> bool {
        self.remote.want_bool("jump_to_pinned", json!([width]))
    }
    pub fn view(&mut self, width: usize, height: usize) -> Vec<String> {
        self.remote.want("view", json!([width, height])).ok()
            .and_then(|value| value.as_array().map(|list| list.iter().map(|row| row.as_str().unwrap_or_default().to_string()).collect()))
            .unwrap_or_default()
    }
    /// The output region's frame (`Transcript::render`): the bytes, ready for the tty.
    pub fn render(&mut self, width: usize, rows: usize) -> String {
        self.remote.want_frame("render", json!([width, rows]))
    }

    // ---- the input box: the program owns the editor, the node sets its state, sends the key bytes
    // and draws what it answers (part 2 of `wa-term-own-program`). ----

    /// A fresh editor: the console starts a session with an empty box.
    pub fn editor_open(&mut self) { self.remote.nothing("editor_open", json!([])) }

    /// The state the node sets: one call per change, absent fields keeping what the editor has.
    pub fn editor_setup(&mut self, setup: &EditorSetup) {
        self.remote.nothing("editor_setup", json!([setup.to_json()]))
    }

    /// One key byte, answered as an `EditorAction`. A refused call answers `None`, never a guess.
    pub fn editor_key(&mut self, byte: u8) -> EditorAction {
        self.remote.want("editor_key", json!([byte])).ok()
            .map(|value| editor_action(&value))
            .unwrap_or(EditorAction::None)
    }

    /// Everything the console lays out from: the editor's own numbers, not the node's copy of them.
    pub fn editor_state(&mut self) -> EditorState {
        self.remote.want("editor_state", json!([])).ok()
            .map(|value| editor_state_of(&value))
            .unwrap_or_default()
    }

    /// The box's frame, drawn by the editor that owns it.
    pub fn editor_render(&mut self) -> String { self.remote.want_frame("editor_render", json!([])) }

    /// One tick of the spawned-agents strip's carousel: true when a commentary wider than its row slid, so
    /// a caller redraws then and only then (`host::refresh_children`, on the tick the status row uses).
    pub fn editor_tick(&mut self) -> bool {
        // The strip's carousel is the program's clock on the stream wire (`editor_tick` event).
        // Called only when the program said the strip moves: an idle console with a still strip makes no call.
        if self.remote.streams() && !self.remote.take_event("editor_tick") { return false }
        self.remote.want("editor_tick", json!([])).ok().and_then(|value| value.as_bool()).unwrap_or(false)
    }

    /// Hand the strip the keys, or take them back: while it holds them Up/Down move its window, and
    /// nowhere else do those keys leave the draft or the transcript.
    pub fn editor_children_focus(&mut self, on: bool) {
        self.remote.nothing("editor_children_focus", json!([on]))
    }

    pub fn editor_paste(&mut self, text: &str) -> EditorAction {
        self.remote.want("editor_paste", json!([text])).ok()
            .map(|value| editor_action(&value))
            .unwrap_or(EditorAction::None)
    }
    pub fn editor_insert(&mut self, text: &str) { self.remote.nothing("editor_insert", json!([text])) }
    pub fn editor_replace(&mut self, from: usize, to: usize, text: &str) {
        self.remote.nothing("editor_replace", json!([from, to, text]))
    }
    pub fn editor_select(&mut self, anchor: usize, cursor: usize) {
        self.remote.nothing("editor_select", json!([anchor, cursor]))
    }
    pub fn editor_slice(&mut self, from: usize, to: usize) -> String {
        self.remote.want("editor_slice", json!([from, to])).ok()
            .and_then(|value| value.as_str().map(str::to_string))
            .unwrap_or_default()
    }
    pub fn editor_selection(&mut self) -> Option<String> {
        self.remote.want("editor_selection", json!([])).ok()
            .filter(|value| !value.is_null())
            .and_then(|value| value.as_str().map(str::to_string))
    }
    pub fn editor_click(&mut self, index: usize) { self.remote.nothing("editor_click", json!([index])) }
    pub fn editor_wheel(&mut self, up: bool, rows: usize) -> bool {
        self.remote.want_bool("editor_wheel", json!([up, rows]))
    }
    pub fn editor_escape(&mut self) -> bool { self.remote.want_bool("editor_escape", json!([])) }
    /// The draft index a click lands on: the editor's own wrap arithmetic, not the node's guess.
    pub fn editor_index_at(&mut self, row: usize, col: usize) -> Option<usize> {
        self.remote.want("editor_index_at", json!([row, col])).ok().filter(|value| !value.is_null()).and_then(|value| value.as_u64()).map(|n| n as usize)
    }
    /// The console's own key, as the program's table answers it: the node decides nothing about which
    /// byte is "pin" - the table the editor and the transcript share does.
    pub fn keymap_console(&mut self, byte: u8) -> Option<HostAct> {
        let value = self.remote.want("keymap_console", json!([byte])).ok()?;
        value.as_str().and_then(host_act_of)
    }
    /// The byte that is a lone Esc (what the reader waits on to tell the key from a sequence's start).
    pub fn keymap_escape(&mut self) -> Option<u8> {
        self.remote.want("keymap_escape", json!([])).ok().and_then(|value| value.as_u64()).map(|n| n as u8)
    }
    /// Which gestures a pointer event means, in the table's own order.
    pub fn keymap_gestures(&mut self, pose: Pose) -> Vec<Gesture> {
        let name = match pose {
            Pose::Press => "press", Pose::Drag => "drag", Pose::Release => "release",
            Pose::Wheel => "wheel", Pose::Motion => "motion",
        };
        self.remote.want("keymap_gestures", json!([name])).ok()
            .and_then(|value| value.as_array().map(|items| items.iter().filter_map(Value::as_str).filter_map(gesture_of).collect()))
            .unwrap_or_default()
    }
    // ---- the panel: /status, a balloon page, the slash menus' box. ----

    /// Open the panel Lua described: it owns the keys and the bottom of the screen until closed.
    pub fn panel_open(&mut self, spec: &serde_json::Value, width: usize, rows: usize) -> PanelState {
        self.remote.want("panel_open", json!([spec, width, rows])).ok()
            .map(|value| panel_state_of(&value))
            .unwrap_or_default()
    }
    /// The panel's size after a resize.
    pub fn panel_size(&mut self, width: usize, rows: usize) -> PanelState {
        self.remote.want("panel_size", json!([width, rows])).ok()
            .map(|value| panel_state_of(&value))
            .unwrap_or_default()
    }
    /// One key byte: a move, a choice, a typed character.
    pub fn panel_key(&mut self, byte: u8) -> (PanelState, Option<String>) {
        self.remote.want("panel_key", json!([byte])).ok()
            .map(|value| (panel_state_of(&value), value["copy"].as_str().map(str::to_owned)))
            .unwrap_or_default()
    }

    /// Menu hit testing and clipboard text both belong to the program that painted the rows.
    pub fn menu_mouse(&mut self, event: crate::selection::Mouse) -> MenuReply {
        use crate::selection::Mouse::*;
        let (kind, row, col) = match event {
            Press(r, c) => ("press", r, c), Drag(r, c) => ("drag", r, c),
            Release(r, c) => ("release", r, c), Motion(r, c) => ("motion", r, c),
            WheelUp(r, c) => ("up", r, c), WheelDown(r, c) => ("down", r, c),
            Other => return MenuReply::default(),
        };
        self.remote.want("menu_mouse", json!([kind, row, col])).ok().map(|value| MenuReply {
            handled: value["handled"] == true,
            panel: value.get("panel").map(panel_state_of),
            copy: value["copy"].as_str().map(str::to_owned),
        }).unwrap_or_default()
    }

    pub fn panel_escape(&mut self) -> PanelState {
        self.remote.want("panel_escape", json!([])).ok()
            .map(|value| panel_state_of(&value))
            .unwrap_or_default()
    }
    pub fn panel_state(&mut self) -> PanelState {
        self.remote.want("panel_state", json!([])).ok()
            .map(|value| panel_state_of(&value))
            .unwrap_or_default()
    }
    /// The panel's frame: the rows it draws over the chat.
    pub fn panel_render(&mut self) -> String { self.remote.want_frame("panel_render", json!([])) }
    /// What the reader chose, taken: read, then cleared, exactly as the in-process result was.
    pub fn panel_take(&mut self) -> Option<serde_json::Value> {
        self.remote.want("panel_take", json!([])).ok().filter(|value| !value.is_null())
    }
    pub fn panel_close(&mut self) { self.remote.nothing("panel_close", json!([])) }

    // ---- the chat's own keys: the decoder and the arithmetic that moves it ----

    /// Focus the chat: the decoder starts a fresh sequence (Up on an empty draft).
    pub fn nav_open(&mut self) { self.remote.nothing("nav_open", json!([])) }
    /// One key byte while the chat has focus, as the transcript names it.
    pub fn nav_key(&mut self, byte: u8) -> NavKey {
        let value = self.remote.want("nav_key", json!([byte])).ok();
        let name = value.as_ref().and_then(|v| v.get("key")).and_then(Value::as_str).unwrap_or("none");
        match name {
            "up" => NavKey::Up,
            "down" => NavKey::Down,
            "right" => NavKey::Right,
            "left" => NavKey::Left,
            "pin" => NavKey::Pin,
            "page_up" => NavKey::PageUp,
            "page_down" => NavKey::PageDown,
            "exit" => NavKey::Exit,
            "bottom" => NavKey::Bottom,
            "other" => NavKey::Other(value.as_ref().and_then(|v| v.get("bytes")).and_then(Value::as_array)
                .map(|bytes| bytes.iter().filter_map(Value::as_u64).map(|b| b as u8).collect()).unwrap_or_default()),
            _ => NavKey::None,
        }
    }
    /// How far one PageUp/PageDown moves the chat: a third of the rows it occupies at the key press.
    pub fn page_step(&mut self, area: usize) -> isize {
        self.remote.want("page_step", json!([area])).ok()
            .and_then(|value| value.as_i64())
            .map(|n| n as isize)
            .unwrap_or(1)
    }
    /// Whether the Esc that just arrived is the chat's own (nothing after it in the sequence).
    pub fn nav_lone_escape(&mut self) -> bool { self.remote.want_bool("nav_lone_escape", json!([])) }
    /// The rows one collapsed card stands for (the transcript's own count).
    pub fn card_rows(&mut self) -> usize {
        self.remote.want("card_rows", json!([])).ok()
            .and_then(|value| value.as_u64())
            .map(|n| n as usize)
            .unwrap_or(1)
    }

    // ---- the launch animation: the program draws the frames, the node writes them on its tty ----

    /// Start the animation at a size; answers its shape (planned milliseconds, how many frames, and
    /// the current frame's delay).
    pub fn opening_start(&mut self, width: usize, height: usize, seed: u64) -> OpeningView {
        self.remote.want("opening_start", json!([width, height, seed])).ok()
            .map(|value| opening_view(&value))
            .unwrap_or_default()
    }
    pub fn opening_size(&mut self) -> Option<OpeningView> {
        self.remote.want("opening_size", json!([])).ok()
            .filter(|value| !value.is_null())
            .map(|value| opening_view(&value))
    }
    pub fn opening_resize(&mut self, width: usize, height: usize) -> Option<OpeningView> {
        self.remote.want("opening_resize", json!([width, height])).ok()
            .filter(|value| !value.is_null())
            .map(|value| opening_view(&value))
    }
    pub fn opening_region_bottom(&mut self, row: usize) { self.remote.nothing("opening_region_bottom", json!([row])) }
    /// The welcome block the view painted, for the animation's last beat: it draws exactly those
    /// bytes, so the last frame of the alternate screen and the first of the chat are one picture.
    pub fn opening_header(&mut self, lines: &[String]) { self.remote.nothing("opening_header", json!([lines])) }
    /// The next frame, or `None` when the animation is over.
    pub fn opening_step(&mut self) -> Option<String> {
        let value = self.remote.want("opening_step", json!([])).ok()?;
        if value.get("finished").and_then(Value::as_bool).unwrap_or(true) { return None }
        let frame = value.get("frame").and_then(Value::as_str)?;
        Some(String::from_utf8(proto::unbytes(frame).unwrap_or_default()).unwrap_or_default())
    }
    pub fn opening_close(&mut self) { self.remote.nothing("opening_close", json!([])) }

    /// The keybindings table as JSON, for `/keybindings`: printed from the one that decoded the keys.
    pub fn keymap_json(&mut self) -> String {
        self.remote.want("keymap_json", json!([])).ok()
            .and_then(|value| value.as_str().map(str::to_string))
            .unwrap_or_default()
    }
    /// The editor's one-keystroke note (`Interrupting…`), taken: read, then cleared, as the console's
    /// notice row used to.
    pub fn editor_take_notice(&mut self) -> String {
        self.remote.want("editor_take_notice", json!([])).ok()
            .and_then(|value| value.as_str().map(str::to_string))
            .unwrap_or_default()
    }

    pub fn bar_frame(&self, width: usize) -> String {
        self.remote.want_frame("bar_frame", json!([width]))
    }
    pub fn text_width(&self, width: usize) -> usize {
        self.remote.want("text_width", json!([width])).ok().and_then(|value| value.as_u64()).map(|n| n as usize).unwrap_or(width)
    }
    pub fn on_bar(&self, row: usize, col: usize, width: usize) -> bool {
        self.remote.want_bool("on_bar", json!([row, col, width]))
    }
    pub fn bar_press(&mut self, row: usize, col: usize, width: usize) -> bool {
        self.remote.want_bool("bar_press", json!([row, col, width]))
    }
    pub fn bar_drag(&mut self, row: usize) -> bool {
        self.remote.want_bool("bar_drag", json!([row]))
    }
    pub fn bar_release(&mut self) -> bool {
        self.remote.want_bool("bar_release", json!([]))
    }
    pub fn bar_hover(&mut self, row: usize, col: usize, width: usize) -> bool {
        self.remote.want_bool("bar_hover", json!([row, col, width]))
    }
    pub fn bar_active(&self) -> bool {
        self.remote.want_bool("bar_active", json!([]))
    }
    pub fn bar(&self) -> Option<Bar> {
        let value = self.remote.want("bar", json!([])).ok()?;
        Some(Bar {
            track: value.get("track")?.as_u64()? as usize,
            total: value.get("total")?.as_u64()? as usize,
            first: value.get("first")?.as_u64()? as usize,
            active: value.get("active")?.as_bool()?,
        })
    }
    /// The inline scrollbar, handed to the program by name instead of written into it:
    /// its environment a second time: one reader, one meaning.
    pub fn set_scrollbar(&mut self, name: &str) {
        self.remote.nothing("scrollbar", json!([name]))
    }
    /// Whether the newest block is a code block - what the host asked `transcript.blocks.last().code`.
    pub fn last_is_code(&self) -> bool {
        // Carried on every answer, ack and event of the stream wire: no call.
        if self.remote.streams() { return self.remote.code_last() }
        self.remote.want_bool("last_is_code", json!([]))
    }
}
/// One terminal program's session: the child, its pipe, its last answer's `dirty`, and the failure
/// that stops it.
pub struct Remote {
    /// `None` until the first call attaches.
    inner: RefCell<Inner>,
    /// A refusal that needs no child: the switch said something that is not a switch.
    refused: Option<Failure>,
    /// The program's path, when the caller stated it ([`Screen::remote_at`]); `None` looks it up.
    explicit: Option<std::path::PathBuf>,
}

struct Inner {
    explicit: Option<std::path::PathBuf>,
    child: Option<Child>,
    /// The pipe while the handshake runs, and for the whole session on the reply wire. On the stream wire the
    /// two halves move into the writer and reader threads ([`Stream`]) once the handshake is answered.
    pipe: Option<(BufWriter<ChildStdin>, BufReader<ChildStdout>)>,
    failure: Option<Failure>,
    dirty: bool,
    /// A frame the NODE decided is due (a resize) and the program has not been told about yet.
    pending: bool,
    /// The wire this session asked for at the handshake ([`default_wire`], or the test's own).
    wire: proto::Wire,
    /// The threads and what they heard, on the stream wire.
    stream: Option<Stream>,
}


impl Remote {
    fn new(explicit: Option<std::path::PathBuf>, wire: proto::Wire) -> Self {
        Remote {
            inner: RefCell::new(Inner { explicit, child: None, pipe: None, failure: None, dirty: false, pending: false, wire, stream: None }),
            refused: None,
            explicit: None,
        }
    }

    fn dirty(&self) -> bool {
        if self.refused.is_some() { return false }
        let mut inner = self.inner.borrow_mut();
        // On the stream wire the flag is the program's as of the last call it APPLIED: wait for the calls already
        // sent, so a write that is still in the pipe is never read as "nothing to draw".
        inner.settle();
        inner.pending || inner.dirty
    }

    fn streams(&self) -> bool { self.inner.borrow().wire == proto::Wire::Stream }

    fn take_event(&self, why: &str) -> bool { self.inner.borrow_mut().take_event(why) }

    fn code_last(&self) -> bool { self.inner.borrow_mut().code_last() }

    fn mark_dirty(&mut self) { self.inner.borrow_mut().pending = true }

    fn clean(&mut self) {
        if self.refused.is_some() { return }
        self.inner.borrow_mut().pending = false;
        self.nothing("dirty", json!([false]));
    }

    /// Spawn the program and compare protocols, once.
    fn attach(&mut self) -> Result<(), Failure> {
        if let Some(failure) = &self.refused { return Err(failure.clone()) }
        let mut inner = self.inner.borrow_mut();
        inner.attach()
    }

    fn call(&self, method: &str, args: Value) -> Result<Value, Failure> {
        if let Some(failure) = &self.refused { return Err(failure.clone()) }
        self.inner.borrow_mut().exchange(method, args)
    }

    /// A call whose answer the caller does not read: only its refusal matters. On the stream wire it is SENT and
    /// not waited for - the Lua turn never blocks on the program for a write - and a refusal comes back on its own
    /// and stops the session at the next call.
    fn nothing(&self, method: &str, args: Value) {
        if let Some(failure) = &self.refused { let _ = failure; return }
        self.inner.borrow_mut().send_only(method, args)
    }

    fn want(&self, method: &str, args: Value) -> Result<Value, Failure> { self.call(method, args) }

    fn want_bool(&self, method: &str, args: Value) -> bool {
        self.call(method, args).ok().and_then(|value| value.as_bool()).unwrap_or(false)
    }

    fn want_frame(&self, method: &str, args: Value) -> String {
        let Ok(value) = self.call(method, args) else { return String::new() };
        let Some(encoded) = value.get("frame").and_then(Value::as_str) else { return String::new() };
        String::from_utf8(proto::unbytes(encoded).unwrap_or_default()).unwrap_or_default()
    }
}

/// THE STREAM WIRE'S TWO THREADS AND WHAT THEY HEARD (protocol 3, console-stream-2 phase C).
///
/// One writer thread owns the program's stdin and one reader thread owns its stdout, so neither pipe can fill
/// while the other side waits: the node always drains what the program says (answers, acks, events) whatever the
/// Lua turn is doing, and a call the turn does not wait for is a line in a queue, never a blocking write. The
/// threads never take the console's lock: they hand what they heard to [`Heard`] and wake whoever waits on it.
struct Stream {
    to: Option<mpsc::Sender<Vec<u8>>>,
    heard: Arc<(Mutex<Heard>, Condvar)>,
    seq: u64,
    writer: Option<std::thread::JoinHandle<()>>,
    reader: Option<std::thread::JoinHandle<()>>,
}

#[derive(Default)]
struct Heard {
    /// Answers to the calls someone waits for, by seq.
    answers: std::collections::HashMap<u64, Result<Value, Failure>>,
    /// The seqs someone waits for (an answer to any other seq is a refusal of a call nobody waited for).
    waiting: std::collections::HashSet<u64>,
    /// The method of each call nobody waits for, until it is applied: what a late refusal names.
    unread: std::collections::BTreeMap<u64, String>,
    /// Every call up to here is applied by the program.
    applied: u64,
    dirty: bool,
    code: bool,
    /// What the program said first and nobody took yet (`notice_expired`, `editor_tick`).
    events: std::collections::HashSet<String>,
    failure: Option<Failure>,
}

impl Heard {
    fn applied_up_to(&mut self, seq: u64) {
        if seq > self.applied { self.applied = seq }
        let keep = self.unread.split_off(&(seq + 1));
        self.unread = keep;
    }
}

/// The wire a console asks for: the stream wire, unless the file `<home>/.wasm-agent/term-wire.reply` EXISTS when
/// the console starts - then the request/reply wire of protocol 2, kept for one release so a bad bug in the
/// stream wire is `touch` and a restart, never a hot fix. A file, as the wire trace is: no environment switch in
/// product code. Read once per process.
pub const WIRE_REPLY_FILE: &str = "term-wire.reply";

/// How many calls nobody waits for may be in flight before the next one waits for the program to catch up.
const UNREAD_BOUND: usize = 50_000;

pub fn default_wire() -> proto::Wire {
    static WIRE: std::sync::OnceLock<proto::Wire> = std::sync::OnceLock::new();
    *WIRE.get_or_init(|| {
        let path = std::path::PathBuf::from(wa_host_support::paths::resolve_home()).join(".wasm-agent").join(WIRE_REPLY_FILE);
        if path.is_file() { proto::Wire::Reply } else { proto::Wire::Stream }
    })
}

impl Inner {
    fn attach(&mut self) -> Result<(), Failure> {
        if let Some(failure) = &self.failure { return Err(failure.clone()) }
        if self.pipe.is_some() || self.stream.is_some() { return Ok(()) }
        let path = match resolve(self.explicit.clone()) { Ok(path) => path, Err(failure) => return Err(self.stop(failure)) };
        let mut child = match Command::new(&path).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit()).spawn() {
            Ok(child) => child,
            Err(error) => return Err(self.stop(Failure::new(proto::code::CALL_FAILED, format!("could not start {}: {error}", path.display())))),
        };
        let stdin = child.stdin.take().expect("stdin was piped");
        let stdout = child.stdout.take().expect("stdout was piped");
        self.child = Some(child);
        self.pipe = Some((BufWriter::new(stdin), BufReader::new(stdout)));
        let (to, from) = self.pipe.as_mut().expect("just set");
        // A program may answer the handshake and exit before our hello reaches it (a program built for
        // another protocol does exactly that). Its answer is still in the pipe, and what it said is the
        // fact to report - the broken pipe is only the reason only when nothing was said.
        let said_hello = proto::send(&proto::hello_with(self.wire), to).map_err(|error| error.to_string());
        let heard = proto::recv(from);
        if let Err(error) = &said_hello {
            if !matches!(&heard, Ok(Some(message)) if proto::parse_hello(message).is_ok()) {
                return Err(self.stop(Failure::new(proto::code::CALL_FAILED, format!("could not say hello to {}: {error}", path.display()))));
            }
        }
        let message = match heard {
            Ok(Some(message)) => message,
            Ok(None) => return Err(self.stop(Failure::new(proto::code::CALL_FAILED, format!("{} exited before it answered the handshake", path.display())))),
            Err(failure) => return Err(self.stop(failure)),
        };
        let hello = match proto::parse_hello(&message) {
            Ok(hello) => hello,
            Err(failure) => return Err(self.stop(failure)),
        };
        if hello.protocol != proto::PROTOCOL { return Err(self.stop(Failure::mismatch(hello.protocol))) }
        if self.wire == proto::Wire::Stream {
            let (to, from) = self.pipe.take().expect("the handshake's pipe");
            self.stream = Some(Stream::start(to, from));
        }
        Ok(())
    }

    fn exchange(&mut self, method: &str, args: Value) -> Result<Value, Failure> {
        let started = wire_trace().map(|_| std::time::Instant::now());
        let answer = if self.wire == proto::Wire::Stream { self.exchange_stream(method, args) } else { self.exchange_untimed(method, args) };
        if let (Some(path), Some(started)) = (wire_trace(), started) { trace_call(path, method, started.elapsed(), answer.is_ok()); }
        answer
    }

    /// A call whose answer nobody reads. On the reply wire it is still a round trip (that wire has no other
    /// shape); on the stream wire it is queued for the writer thread and this returns at once.
    fn send_only(&mut self, method: &str, args: Value) {
        if self.wire != proto::Wire::Stream { let _ = self.exchange(method, args); return }
        // BACKPRESSURE (review finding 9): the queue and `unread` grow only by what is in flight; a loop that writes
        // and never reads `dirty` waits here for the program once that is UNREAD_BOUND calls.
        let in_flight = self.stream.as_ref().map(|stream| stream.heard.0.lock().unwrap_or_else(|e| e.into_inner()).unread.len()).unwrap_or(0);
        if in_flight >= UNREAD_BOUND { self.settle(); }
        let started = wire_trace().map(|_| std::time::Instant::now());
        let sent = self.send_stream(method, args, false);
        if let (Some(path), Some(started)) = (wire_trace(), started) { trace_call(path, method, started.elapsed(), sent.is_ok()); }
    }

    /// Queue one call for the writer thread; its seq.
    fn send_stream(&mut self, method: &str, args: Value, reply: bool) -> Result<u64, Failure> {
        self.attach()?;
        let heard_failure = self.stream.as_ref().and_then(|stream| stream.heard.0.lock().unwrap_or_else(|e| e.into_inner()).failure.clone());
        if let Some(failure) = heard_failure { return Err(self.stop(failure)) }
        let Some(stream) = self.stream.as_mut() else { return Err(self.stop(Failure::new(proto::code::CALL_FAILED, "the stream wire has no threads"))) };
        stream.seq += 1;
        let seq = stream.seq;
        {
            let mut heard = stream.heard.0.lock().unwrap_or_else(|e| e.into_inner());
            if reply { heard.waiting.insert(seq); } else { heard.unread.insert(seq, method.to_string()); }
        }
        let mut line = serde_json::to_vec(&proto::call_seq(seq, method, args, reply)).unwrap_or_default();
        line.push(b'\n');
        let queued = stream.to.as_ref().map(|to| to.send(line).is_ok()).unwrap_or(false);
        if !queued {
            return Err(self.stop(Failure::new(proto::code::CALL_FAILED, format!("could not send '{method}' to the terminal program: its writer has stopped"))));
        }
        Ok(seq)
    }

    /// A call someone waits for: queued, then the answer the reader thread hands over.
    fn exchange_stream(&mut self, method: &str, args: Value) -> Result<Value, Failure> {
        let seq = self.send_stream(method, args, true)?;
        let heard = self.stream.as_ref().expect("sent on a stream").heard.clone();
        let (lock, wake) = &*heard;
        let mut state = lock.lock().unwrap_or_else(|e| e.into_inner());
        let answer = loop {
            // A REFUSAL ALREADY HEARD WINS (review finding 2): a call nobody waited for, refused before this one, can
            // be read in the same breath as this call's answer - and drawing that answer would draw past a broken
            // program, which the reply wire never does. While this call waits, nothing later is sent (this borrow
            // holds the session), so a failure here is never a later call's.
            if let Some(failure) = state.failure.clone() {
                drop(state);
                return Err(self.stop(failure));
            }
            if let Some(answer) = state.answers.remove(&seq) { break answer }
            state = wake.wait(state).unwrap_or_else(|e| e.into_inner());
        };
        state.waiting.remove(&seq);
        self.dirty = state.dirty;
        drop(state);
        match answer {
            Ok(value) => Ok(value),
            Err(mut failure) => {
                failure.message = format!("answering '{method}': {}", failure.message);
                Err(self.stop(failure))
            }
        }
    }

    /// Wait until every call already sent is applied (stream wire), so `dirty` and `code` are the program's
    /// as of now. Nothing to wait for on the reply wire: every call there was a round trip.
    fn settle(&mut self) {
        let Some(stream) = self.stream.as_ref() else { return };
        let sent = stream.seq;
        let heard = stream.heard.clone();
        let (lock, wake) = &*heard;
        let mut state = lock.lock().unwrap_or_else(|e| e.into_inner());
        while state.applied < sent && state.failure.is_none() {
            state = wake.wait(state).unwrap_or_else(|e| e.into_inner());
        }
        if let Some(failure) = state.failure.clone() {
            drop(state);
            self.stop(failure);
            return;
        }
        self.dirty = state.dirty;
    }

    fn take_event(&mut self, why: &str) -> bool {
        if self.attach().is_err() { return false }
        let Some(stream) = self.stream.as_ref() else { return false };
        let mut state = stream.heard.0.lock().unwrap_or_else(|e| e.into_inner());
        let taken = state.events.remove(why);
        if taken { self.dirty = state.dirty || self.dirty; }
        taken
    }

    fn code_last(&mut self) -> bool {
        if self.attach().is_err() { return false }
        self.settle();
        self.stream.as_ref().map(|stream| stream.heard.0.lock().unwrap_or_else(|e| e.into_inner()).code).unwrap_or(false)
    }

    fn exchange_untimed(&mut self, method: &str, args: Value) -> Result<Value, Failure> {
        self.attach()?;
        let (to, from) = self.pipe.as_mut().expect("attach left a pipe");
        if let Err(error) = proto::send(&proto::call(method, args), to) {
            return Err(self.stop(Failure::new(proto::code::CALL_FAILED, format!("could not send '{method}' to the terminal program: {error}"))));
        }
        let message = match proto::recv(from) {
            Ok(Some(message)) => message,
            Ok(None) => return Err(self.stop(Failure::new(proto::code::CALL_FAILED, format!("the terminal program exited while answering '{method}'")))),
            Err(mut failure) => {
                failure.message = format!("answering '{method}': {}", failure.message);
                return Err(self.stop(failure));
            }
        };
        match proto::parse_reply(&message) {
            Ok(reply) => { self.dirty = reply.dirty; Ok(reply.value) }
            Err(mut failure) => { failure.message = format!("answering '{method}': {}", failure.message); Err(self.stop(failure)) }
        }
    }

    /// Record the failure (once, in a way a reader can quote), kill the child, and give the caller the
    /// same refusal for as long as this session lasts.
    fn stop(&mut self, failure: Failure) -> Failure {
        if self.failure.is_none() {
            for line in report_lines(&failure) { eprintln!("{line}") }
            self.failure = Some(failure.clone());
        }
        self.pipe = None;
        self.end();
        self.failure.clone().unwrap_or(failure)
    }

    /// Kill the program and let its two threads go: the writer ends when its queue closes or its pipe breaks,
    /// the reader when the program's stdout closes.
    fn end(&mut self) {
        let stream = self.stream.take();
        let (writer, reader) = match stream {
            Some(mut stream) => { stream.to = None; (stream.writer.take(), stream.reader.take()) }
            None => (None, None),
        };
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        if let Some(writer) = writer { let _ = writer.join(); }
        if let Some(reader) = reader { let _ = reader.join(); }
    }
}

impl Stream {
    fn start(mut to: BufWriter<ChildStdin>, mut from: BufReader<ChildStdout>) -> Stream {
        let heard: Arc<(Mutex<Heard>, Condvar)> = Arc::new((Mutex::new(Heard::default()), Condvar::new()));
        let (queue, lines) = mpsc::channel::<Vec<u8>>();
        let fail = |heard: &Arc<(Mutex<Heard>, Condvar)>, failure: Failure| {
            let (lock, wake) = &**heard;
            let mut state = lock.lock().unwrap_or_else(|e| e.into_inner());
            if state.failure.is_none() { state.failure = Some(failure) }
            wake.notify_all();
        };
        let writer = {
            let heard = heard.clone();
            std::thread::Builder::new().name("wa-term-writer".into()).spawn(move || {
                use std::io::Write as _;
                // One flush per burst: everything already queued goes out in one write to the pipe.
                while let Ok(line) = lines.recv() {
                    let mut wrote = to.write_all(&line);
                    while wrote.is_ok() {
                        match lines.try_recv() { Ok(more) => wrote = to.write_all(&more), Err(_) => break }
                    }
                    if let Err(error) = wrote.and_then(|_| to.flush()) {
                        fail(&heard, Failure::new(proto::code::CALL_FAILED, format!("could not send to the terminal program: {error}")));
                        return;
                    }
                }
            }).ok()
        };
        let reader = {
            let heard = heard.clone();
            std::thread::Builder::new().name("wa-term-reader".into()).spawn(move || loop {
                let message = match proto::recv(&mut from) {
                    Ok(Some(message)) => message,
                    Ok(None) => { fail(&heard, Failure::new(proto::code::CALL_FAILED, "the terminal program exited")); return }
                    Err(failure) => { fail(&heard, failure); return }
                };
                let incoming = match proto::parse_incoming(&message) {
                    Ok(incoming) => incoming,
                    Err(failure) => { fail(&heard, failure); return }
                };
                if let Some(path) = wire_trace() {
                    let said = match &incoming { proto::Incoming::Ack { .. } => "<-ack".to_string(), proto::Incoming::Event { why, .. } => format!("<-{why}"), proto::Incoming::Answer { .. } => String::new() };
                    if !said.is_empty() { trace_call(path, &said, std::time::Duration::ZERO, true) }
                }
                let (lock, wake) = &*heard;
                let mut state = lock.lock().unwrap_or_else(|e| e.into_inner());
                match incoming {
                    proto::Incoming::Answer { seq, result, dirty, code } => {
                        state.dirty = dirty; state.code = code;
                        // The name first: `applied_up_to` prunes `unread` through this seq (review finding 1).
                        let unread_method = state.unread.remove(&seq);
                        state.applied_up_to(seq);
                        if state.waiting.contains(&seq) {
                            state.answers.insert(seq, result);
                        } else if let Err(mut failure) = result {
                            // A call nobody waited for was refused: the session stops at the next call, by name.
                            let method = unread_method.unwrap_or_else(|| format!("call {seq}"));
                            failure.message = format!("answering '{method}': {}", failure.message);
                            if state.failure.is_none() { state.failure = Some(failure) }
                        }
                    }
                    proto::Incoming::Ack { seq, dirty, code } => { state.dirty = dirty; state.code = code; state.applied_up_to(seq); }
                    // An event's `code` is not applied: the clock never changes the blocks, and its value could be older
                    // than an answer that overtook it on the way out (review finding 3).
                    proto::Incoming::Event { why, dirty, .. } => { state.dirty = dirty || state.dirty; state.events.insert(why); }
                }
                wake.notify_all();
            }).ok()
        };
        if writer.is_none() || reader.is_none() {
            fail(&heard, Failure::new(proto::code::CALL_FAILED, "the terminal wire's threads could not start"));
        }
        Stream { to: Some(queue), heard, seq: 0, writer, reader }
    }
}

impl Drop for Inner {
    fn drop(&mut self) {
        self.pipe = None;
        self.end();
    }
}

/// MEASUREMENT ONLY (mission console-stream, phase 0): while the file `<home>/.wasm-agent/term-wire.trace`
/// EXISTS when a console starts, every round trip on the wire is appended to it as
/// `<unix micros>\t<thread>\t<method>\t<micros>\t<ok>` - the calls per keystroke, per streamed delta
/// and per Enter, and their wall time, counted on a real console. A file, not an environment switch
/// (no environment override in product code): `touch` it to measure, remove it to stop; it is read once
/// per process, and without it nothing is written.
pub const WIRE_TRACE_FILE: &str = "term-wire.trace";

fn wire_trace() -> Option<&'static std::path::Path> {
    static TRACE: std::sync::OnceLock<Option<std::path::PathBuf>> = std::sync::OnceLock::new();
    TRACE.get_or_init(|| {
        let path = std::path::PathBuf::from(wa_host_support::paths::resolve_home()).join(".wasm-agent").join(WIRE_TRACE_FILE);
        path.is_file().then_some(path)
    }).as_deref()
}

fn trace_call(path: &std::path::Path, method: &str, took: std::time::Duration, ok: bool) {
    use std::io::Write as _;
    let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_micros()).unwrap_or(0);
    let thread = std::thread::current().name().unwrap_or("-").to_string();
    // ONE write per line: the stream wire's reader thread appends beside the console's thread, and `writeln!` on a
    // File is several writes - two threads interleaved them into torn lines (measured 14/12).
    let line = format!("{at}\t{thread}\t{method}\t{}\t{ok}\n", took.as_micros());
    if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = file.write_all(line.as_bytes());
    }
}

/// Where the terminal program is: the path a caller stated (a test names the one it built), else the
/// fixed place the installer puts it - beside this executable. There is no environment override: a
/// program whose location a variable can move is a second way to be installed wrong.
/// executable (the pair is installed together), then `PATH`. The refusal names what was tried, so a
/// refusal names the exact file it looked for.
fn resolve(explicit: Option<std::path::PathBuf>) -> Result<std::path::PathBuf, Failure> {
    if let Some(path) = explicit {
        if path.is_file() { return Ok(path) }
        return Err(Failure::new(proto::code::PROGRAM_MISSING, format!("no {} at {}", proto::PROGRAM, path.display())));
    }
    program_path()
}

fn program_path() -> Result<std::path::PathBuf, Failure> {
    // THE FIXED PATH, AND NOTHING ELSE (no environment override, no PATH search): the installer puts the
    // pair in one directory - `wa` and `wa-term` beside each other - so that is where the program is. A
    // node that cannot find it says so by name and names the exact file it looked for; a path that a
    // variable could move is a second way to be installed wrong, and this whole mission exists because
    // of one of those.
    let exe = std::env::current_exe().map_err(|e| Failure::new(proto::code::PROGRAM_MISSING, format!(
        "no {}: this node's own executable path cannot be read ({e})", proto::PROGRAM)))?;
    let dir = exe.parent().ok_or_else(|| Failure::new(proto::code::PROGRAM_MISSING, format!(
        "no {}: this node's executable has no directory", proto::PROGRAM)))?;
    // `wa-term.exe` on Windows: the installer ships the pair with the platform's own suffix (measured 15/12 on a
    // Windows guest: every command printed term_program_missing for `...\wa-term`, the file being `wa-term.exe`).
    let path = dir.join(format!("{}{}", proto::PROGRAM, std::env::consts::EXE_SUFFIX));
    if path.is_file() { return Ok(path) }
    Err(Failure::new(proto::code::PROGRAM_MISSING, format!(
        "no {} beside this node ({}): the installer places the pair together - install it there, or build it with 'cargo build -p wa-term --bin wa-term'",
        proto::PROGRAM, path.display())))
}

/// The terminal protocol this node speaks (`wa --build-info` says it as `term_protocol=`, so an installer that swaps
/// `wa` alone - `scripts/fleet-install.sh` - can compare it with the `wa-term` already installed beside the target).
pub fn term_protocol() -> u32 { proto::PROTOCOL }

/// What to do about a mismatched pair, said once beside the refusal. `wa` and `wa-term` are built and installed
/// together; a mismatch is always an install that replaced one of the two (console-stream-2, phase A rehearsal:
/// the console named the mismatch and went on with plain lines, but never said how to get its terminal back).
pub const PAIR_ADVICE: &str = "wa and wa-term are one pair: install both from one build ('wa update', scripts/deploy.sh or the release bundle). Until then this console draws plain lines.";

/// The lines a refused terminal program is reported with - printed ONCE per session by `Inner::stop`, the one
/// place a refusal is recorded (the console's `input_start` used to print the same line a second time).
pub fn report_lines(failure: &Failure) -> Vec<String> {
    let mut lines = vec![format!("wa: {}", failure.line())];
    if failure.code == proto::code::PROTOCOL_MISMATCH { lines.push(format!("wa: {PAIR_ADVICE}")) }
    lines
}

#[cfg(test)]
mod pair_tests {
    use super::*;

    #[test]
    fn a_protocol_mismatch_says_both_numbers_and_what_to_do() {
        let lines = report_lines(&Failure::mismatch(proto::PROTOCOL + 1));
        assert_eq!(lines.len(), 2, "{lines:?}");
        assert!(lines[0].starts_with("wa: term_protocol_mismatch: "), "{lines:?}");
        assert!(lines[0].contains(&format!("protocol {}", proto::PROTOCOL + 1)) && lines[0].contains(&format!("speaks {}", proto::PROTOCOL)), "{lines:?}");
        assert!(lines[1].contains("one pair") && lines[1].contains("wa update"), "{lines:?}");
    }

    #[test]
    fn another_refusal_is_one_line_with_no_pair_advice() {
        let lines = report_lines(&Failure::new(proto::code::PROGRAM_MISSING, "no wa-term beside this node"));
        assert_eq!(lines, vec!["wa: term_program_missing: no wa-term beside this node".to_string()]);
    }

    #[test]
    fn the_node_states_the_protocol_it_speaks() {
        assert_eq!(term_protocol(), proto::PROTOCOL);
    }
}
