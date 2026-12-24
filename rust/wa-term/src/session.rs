//! The transcript capability, on the far side of the wire: ONE `Transcript` and the table of calls the
//! node makes on it (`wa-term-proto`).
//!
//! This is the half that makes a display-only change shippable without a host build: every row the
//! reader sees - the pinned request, the notice row, the scrollbar, the wrapping - is decided here,
//! and the node only says what happened (a block started, a line was written, the wheel moved).
//!
//! The clock is this process's own: `notice`, `expire_notice` and a frame's notice row read
//! `Instant::now()` HERE, so no time crosses the wire and the two-second rule keeps one owner.

use serde_json::{json, Value};
use wa_term_proto as proto;

use crate::scroll::bar::Bar;
use crate::scroll::settings::Scrollbar;
use crate::selection::Mouse;
use crate::terminal_editor::{Action, Command, Editor, Panel, Response};
use crate::transcript::Transcript;

/// One terminal program's transcript, and the calls it answers.
pub struct Session {
    pub transcript: Transcript,
    /// The input box, owned HERE (part 2 of `wa-term-own-program`): the node sets its state over the
    /// wire (`editor_setup`), sends the key bytes (`editor_key`) and draws what `editor_render`
    /// and `editor_state` answer. The node holds no Editor and links none.
    pub editor: Editor,
    /// The open panel, if any: `panel_open` creates it, `panel_key`/`panel_escape` drive it, and the
    /// node draws what `panel_render` answers. It owns the screen's bottom while it is open.
    panel: Option<Panel>,
    /// The transcript's key decoder while the chat has focus (Up on an empty draft): the escape
    /// buffer lives with the transcript, so the node does not carry a copy of it.
    nav: crate::transcript::NavDecoder,
    /// The launch animation while it plays: its frames are the program's, drawn on the node's terminal
    /// by the node (the node owns the tty; the animation owns the picture).
    opening: Option<crate::opening::Opening>,
}

impl Default for Session {
    fn default() -> Self { Self::new() }
}

impl Session {
    pub fn new() -> Self { Session { transcript: Transcript::default(), editor: Editor::default(), panel: None, nav: Default::default(), opening: None } }

    /// The flag the node gates its frames on.
    pub fn dirty(&self) -> bool { self.transcript.dirty }

    /// What only time changes, asked WITHOUT changing anything (the stream wire's clock): a notice whose time is up,
    /// and a spawned-agents strip that would slide. The node answers an event with the one real call
    /// (`expire_notice`, `editor_tick`) under its own console lock, so the clock never lands inside a frame.
    pub fn notice_due(&self) -> bool { self.transcript.notice_expired(std::time::Instant::now()) }
    pub fn strip_moves(&self) -> bool { self.editor.strip_moves() }

    /// One call, answered: its value, or the refusal this program names.
    ///
    /// An unknown method is `term_unknown_method` (a node newer than this program), never a silent
    /// nothing: a node whose call vanished would draw a frame that is missing its rows.
    pub fn handle(&mut self, call: &proto::Call) -> Result<Value, proto::Failure> {
        let t = &mut self.transcript;
        let a = &call.args;
        let unknown = || proto::Failure::new(proto::code::UNKNOWN_METHOD, format!("this program has no method '{}' (protocol {})", call.method, proto::PROTOCOL));
        Ok(match call.method.as_str() {
            // ---- the chat, as the node's Lua view feeds it ----
            "write" => { t.write(text(a, 0)?); Value::Null }
            "write_marked" => { t.write_marked(text(a, 0)?, flag(a, 1)?); Value::Null }
            "block" => { t.block(flag(a, 0)?); Value::Null }
            "code_block" => { t.code_block(); Value::Null }
            "fold_code" => json!(t.fold_code(text(a, 0)?)),
            "head" => json!(t.head(text(a, 0)?)),
            // Protocol 2 (console-stream phase 2): the reader's line drawn at Enter, and the turn adopting it.
            "request_pending" => { t.request_pending(text(a, 0)?, count(a, 1)?); Value::Null }
            "request_adopt" => json!(t.request_adopt(text(a, 0)?, text(a, 1)?)),
            "live" => { t.live(optional_text(a, 0)?); Value::Null }
            "rewrite" => json!(t.rewrite(number(a, 0)?, text(a, 1)?)),
            "pin_toggle" => match t.pin_toggle() { Some(pinned) => json!(pinned), None => Value::Null },
            "copyable" => { t.copyable(&marks(a, 0)?); Value::Null }
            "expandable" => { t.expandable(&marks(a, 0)?); Value::Null }
            "cardable" => { t.cardable(&ranges(a, 0)?); Value::Null }
            "copy_first" => json!(t.copy_first(text(a, 0)?)),
            "copy_at" => match t.copy_at(count(a, 0)?, count(a, 1)?) { Some(text) => json!(text), None => Value::Null },
            "copy_hover" => json!(t.copy_hover(count(a, 0)?, count(a, 1)?)),
            "expand_at" => json!(t.expand_at(count(a, 0)?)),
            "expand_hover" => json!(t.expand_hover(count(a, 0)?)),
            "topics" => json!(t.topics()),
            // ---- navigation ----
            "focus_prev" => json!(t.focus_prev()),
            "focus_next" => json!(t.focus_next()),
            "set_expanded" => { t.set_expanded(flag(a, 0)?); Value::Null }
            "unfocus" => { t.unfocus(); Value::Null }
            "page" => { t.page(number(a, 0)?); Value::Null }
            "hold" => { t.hold(); Value::Null }
            "sync" => { t.sync(); Value::Null }
            "to_bottom" => { t.to_bottom(); Value::Null }
            "following" => json!(t.following()),
            // ---- the notice row (this process's clock) ----
            "notice" => json!(t.notice(text(a, 0)?, std::time::Instant::now(), flag(a, 1)?)),
            "clear_notice" => json!(t.clear_notice()),
            "expire_notice" => json!(t.expire_notice(std::time::Instant::now())),
            "on_pin" => json!(t.on_pin(count(a, 0)?)),
            "on_notice" => json!(t.on_notice(count(a, 0)?)),
            "on_pill" => json!(t.on_pill(count(a, 0)?, count(a, 1)?, count(a, 2)?)),
            "jump_to_pinned" => json!(t.jump_to_pinned(count(a, 0)?)),
            // ---- the frame ----
            "view" => json!(t.view(count(a, 0)?, count(a, 1)?)),
            "render" => json!({ "frame": proto::bytes(t.render(count(a, 0)?, count(a, 1)?).as_bytes()) }),
            "bar_frame" => json!({ "frame": proto::bytes(t.bar_frame(count(a, 0)?).as_bytes()) }),
            "text_width" => json!(t.text_width(count(a, 0)?)),
            "last_is_code" => json!(t.blocks.last().is_some_and(|block| block.code)),
            // ---- the scrollbar ----
            "bar" => match t.bar() {
                Some(bar) => bar_value(bar),
                None => Value::Null,
            },
            "on_bar" => json!(t.on_bar(count(a, 0)?, count(a, 1)?, count(a, 2)?)),
            "bar_press" => json!(t.bar_press(count(a, 0)?, count(a, 1)?, count(a, 2)?)),
            "bar_drag" => json!(t.bar_drag(count(a, 0)?)),
            "bar_release" => json!(t.bar_release()),
            "bar_hover" => json!(t.bar_hover(count(a, 0)?, count(a, 1)?, count(a, 2)?)),
            "bar_active" => json!(t.bar_active()),
            // The node's setting (`WA_TUI_SCROLLBAR`), handed over rather than read from the
            // environment a second time: one reader, one meaning.
            "scrollbar" => {
                let name = text(a, 0)?.to_string();
                match Scrollbar::parse(&name) {
                    Some(bar) => { t.scrollbar = bar; Value::Null }
                    None => return Err(proto::Failure::new(proto::code::BAD_MESSAGE, format!("no scrollbar setting called '{name}'"))),
                }
            }
            // The node's own flag (`transcript.dirty`), set from its side: it decides a frame and
            // nothing in this crate reads it.
            "dirty" => { t.dirty = flag(a, 0)?; Value::Null }
            // ---- the editor: the node's input box. The node holds no Editor; it sets its state,
            // sends the key bytes and draws the rows this process answers. ----
            "editor_open" => { self.editor = Editor::default(); Value::Null }
            "editor_setup" => { editor_setup(&mut self.editor, a)?; Value::Null }
            "editor_key" => {
                let byte = u8::try_from(count(a, 0)?).map_err(|_| proto::Failure::new(proto::code::BAD_MESSAGE, "a key byte must be 0..=255"))?;
                json!(action_value(self.editor.feed(byte)))
            }
            "editor_state" => json!(editor_state(&self.editor)),
            "editor_render" => json!({ "frame": proto::bytes(self.editor.render().as_bytes()) }),
            "editor_paste" => json!(action_value(self.editor.paste(text(a, 0)?))),
            "editor_insert" => { self.editor.insert_text(text(a, 0)?); Value::Null }
            "editor_replace" => { self.editor.replace_range(count(a, 0)?, count(a, 1)?, text(a, 2)?); Value::Null }
            "editor_select" => { self.editor.select(count(a, 0)?, count(a, 1)?); Value::Null }
            "editor_slice" => json!(self.editor.slice(count(a, 0)?, count(a, 1)?)),
            "editor_selection" => match self.editor.selected_text() { Some(text) => json!(text), None => Value::Null },
            "editor_click" => { self.editor.click(count(a, 0)?); Value::Null }
            "editor_wheel" => json!(self.editor.wheel(flag(a, 0)?, count(a, 1)?)),
            "editor_escape" => json!(self.editor.escape()),
            "editor_index_at" => match self.editor.index_at(count(a, 0)?, count(a, 1)?) { Some(index) => json!(index), None => Value::Null },
            "editor_take_notice" => json!(std::mem::take(&mut self.editor.notice)),
            // ONE tick of the spawned-agents strip's carousel. The node calls it on the tick it already draws
            // the status row on, and the answer says whether anything moved: a strip whose commentary fits its
            // rows moves nothing and costs no frame.
            "editor_tick" => json!(self.editor.tick()),
            "editor_children_focus" => { self.editor.focus_children(flag(a, 0)?); Value::Null }
            // ---- the keymap: the table the console, the editor, the menu and the transcript share.
            // The node asks, so there is one table and it lives where the keys are decoded. ----
            "keymap_console" => {
                let byte = u8::try_from(count(a, 0)?).map_err(|_| proto::Failure::new(proto::code::BAD_MESSAGE, "a key byte must be 0..=255"))?;
                match crate::keymap::console_byte(byte) { Some(act) => json!(host_act(act)), None => Value::Null }
            }
            "keymap_escape" => match crate::keymap::console_escape() { Some(byte) => json!(byte), None => Value::Null },
            "keymap_gestures" => {
                let pose = match text(a, 0)? {
                    "press" => crate::keymap::Pose::Press,
                    "drag" => crate::keymap::Pose::Drag,
                    "release" => crate::keymap::Pose::Release,
                    "wheel" => crate::keymap::Pose::Wheel,
                    "motion" => crate::keymap::Pose::Motion,
                    other => return Err(proto::Failure::new(proto::code::BAD_MESSAGE, format!("no pointer event called '{other}'"))),
                };
                json!(crate::keymap::gestures(pose).iter().filter_map(|gesture| gesture_name(*gesture)).collect::<Vec<_>>())
            }
            "keymap_json" => json!(crate::keymap::json()),
            // ---- the panel: /status, a balloon page, the slash menus' box. It owns the keys and the
            // bottom of the screen while it is open, and answers what the reader chose. ----
            "panel_open" => {
                let width = count(a, 1)?;
                let rows = count(a, 2)?;
                let mut panel = Panel::from_spec(&a[0], width, rows);
                panel.refresh(self.panel.take(), &a[0]);
                self.panel = Some(panel);
                json!(panel_state(self.panel.as_ref().expect("just set")))
            }
            "panel_size" => {
                let (width, rows) = (count(a, 0)?, count(a, 1)?);
                match self.panel.as_mut() {
                    Some(panel) => panel.resize(width, rows),
                    None => return Err(proto::Failure::new(proto::code::BAD_MESSAGE, "no panel is open")),
                }
                json!(panel_state(self.panel.as_ref().expect("just sized")))
            }
            "panel_key" => {
                let byte = u8::try_from(count(a, 0)?).map_err(|_| proto::Failure::new(proto::code::BAD_MESSAGE, "a key byte must be 0..=255"))?;
                let Some(panel) = self.panel.as_mut() else {
                    return Err(proto::Failure::new(proto::code::BAD_MESSAGE, "no panel is open"))
                };
                let copy = panel.take_copy(byte);
                if copy.is_none() { panel.feed(byte); }
                let mut reply = panel_state(panel);
                if let Some(text) = copy { reply["copy"] = json!(text); }
                reply
            }
            // A drag copies displayed text directly; only a stationary click can answer the
            // page with its own copy action. The slash list lets unrelated gestures pass through.
            "menu_mouse" => {
                let (row, col) = (count(a, 1)?, count(a, 2)?);
                let event = match text(a, 0)? {
                    "press" => Mouse::Press(row, col), "drag" => Mouse::Drag(row, col),
                    "release" => Mouse::Release(row, col), "motion" => Mouse::Motion(row, col),
                    "up" => Mouse::WheelUp(row, col), "down" => Mouse::WheelDown(row, col),
                    _ => return Err(proto::Failure::new(proto::code::BAD_MESSAGE, "unknown menu gesture")),
                };
                let (response, mut reply) = if let Some(panel) = self.panel.as_mut() {
                    (panel.mouse(event), json!({ "panel": panel_state(panel) }))
                } else { (self.editor.menu_mouse(event), json!({})) };
                reply["handled"] = json!(!matches!(response, Response::Ignored));
                if let Response::Copy(text) = response { reply["copy"] = json!(text); }
                reply
            }
            "panel_escape" => {
                let Some(panel) = self.panel.as_mut() else {
                    return Err(proto::Failure::new(proto::code::BAD_MESSAGE, "no panel is open"))
                };
                panel.escape();
                json!(panel_state(self.panel.as_ref().expect("just escaped")))
            }
            "panel_state" => json!(panel_state(self.panel.as_ref().expect("a panel is open"))),
            "panel_render" => json!({ "frame": proto::bytes(self.panel.as_mut().expect("a panel is open").frame().as_bytes()) }),
            "panel_take" => match self.panel.as_mut().and_then(|panel| panel.result.take()) {
                Some(result) => json!(result),
                None => Value::Null,
            },
            "panel_close" => { self.panel = None; Value::Null }
            // ---- the chat's own keys: the decoder and the arithmetic that moves it ----------------
            "nav_open" => { self.nav = Default::default(); Value::Null }
            "nav_lone_escape" => json!(self.nav.lone_escape()),
            "nav_key" => {
                let byte = u8::try_from(count(a, 0)?).map_err(|_| proto::Failure::new(proto::code::BAD_MESSAGE, "a key byte must be 0..=255"))?;
                let key = self.nav.feed(byte);
                let (name, bytes) = match key {
                    crate::transcript::NavKey::None => ("none", Vec::new()),
                    crate::transcript::NavKey::Up => ("up", Vec::new()),
                    crate::transcript::NavKey::Down => ("down", Vec::new()),
                    crate::transcript::NavKey::Right => ("right", Vec::new()),
                    crate::transcript::NavKey::Left => ("left", Vec::new()),
                    crate::transcript::NavKey::Pin => ("pin", Vec::new()),
                    crate::transcript::NavKey::PageUp => ("page_up", Vec::new()),
                    crate::transcript::NavKey::PageDown => ("page_down", Vec::new()),
                    crate::transcript::NavKey::Exit => ("exit", Vec::new()),
                    crate::transcript::NavKey::Bottom => ("bottom", Vec::new()),
                    crate::transcript::NavKey::Other(bytes) => ("other", bytes),
                };
                json!({ "key": name, "bytes": bytes })
            }
            "page_step" => json!(crate::transcript::page_step(count(a, 0)?)),
            "card_rows" => json!(crate::transcript::CARD_ROWS),
            // ---- the launch animation: the program draws the frames, the node writes them ----
            "opening_start" => {
                let (width, height) = (count(a, 0)?, count(a, 1)?);
                let seed = a.get(2).and_then(Value::as_u64).unwrap_or(1);
                let opening = crate::opening::Opening::new(width, height, seed);
                let mut answer = json!({
                    "planned_ms": opening.planned_ms(),
                    "frames": opening.frames(),
                    "width": width,
                    "height": height,
                    "delay_ms": opening.delay(),
                });
                self.opening = Some(opening);
                answer
            }
            "opening_size" => match self.opening.as_ref() {
                Some(opening) => json!({"width": opening.width(), "height": opening.height(), "delay_ms": opening.delay()}),
                None => Value::Null,
            },
            "opening_resize" => {
                let (width, height) = (count(a, 0)?, count(a, 1)?);
                if let Some(opening) = self.opening.as_mut() { opening.resize(width, height); }
                match self.opening.as_ref() {
                    Some(opening) => json!({"width": opening.width(), "height": opening.height(), "delay_ms": opening.delay()}),
                    None => Value::Null,
                }
            }
            "opening_header" => {
                let lines: Vec<String> = a.first().and_then(Value::as_array).map(|items| items.iter().filter_map(Value::as_str).map(str::to_string).collect()).unwrap_or_default();
                if let Some(opening) = self.opening.as_mut() { opening.header(&lines); }
                Value::Null
            }
            "opening_region_bottom" => {
                let row = count(a, 0)?;
                if let Some(opening) = self.opening.as_mut() { opening.region_bottom(row); }
                Value::Null
            }
            "opening_step" => match self.opening.as_mut() {
                Some(opening) => match opening.step() {
                    Some(frame) => json!({"frame": proto::bytes(frame.as_bytes()), "finished": false}),
                    None => json!({"finished": true}),
                },
                None => json!({"finished": true}),
            },
            "opening_close" => { self.opening = None; Value::Null }
            _ => return Err(unknown()),
        })
    }
}



/// A panel as the node reads it: its size and what it costs the chat, never its lines (those are the
/// frame's business).
fn panel_state(panel: &Panel) -> Value {
    json!({
        "width": panel.width,
        "rows": panel.rows,
        "height": panel.height(),
        "selected": panel.selected,
        "pasting": panel.pasting(),
        "done": panel.result.is_some(),
    })
}

/// A console act's name, as the node decodes it.
fn host_act(act: crate::keymap::HostAct) -> &'static str {
    match act {
        crate::keymap::HostAct::Pin => "pin",
        crate::keymap::HostAct::CopySelection => "copy_selection",
        crate::keymap::HostAct::Escape => "escape",
    }
}

/// A gesture's name, as the node decodes it; `None` for a gesture this protocol does not carry (the
/// node then ignores it - a newer program's gesture is not the node's to invent).
fn gesture_name(gesture: crate::keymap::Gesture) -> Option<&'static str> {
    use crate::keymap::Gesture as G;
    Some(match gesture {
        G::BarJump => "bar_jump",
        G::DraftPress => "draft_press",
        G::ExpandToggle => "expand_toggle",
        G::LinkCopy => "link_copy",
        G::BlockCopy => "block_copy",
        G::PinJump => "pin_jump",
        G::JumpBottom => "jump_bottom",
        G::NoticeDismiss => "notice_dismiss",
        G::TranscriptSelection => "transcript_selection",
        G::SelectDrag => "select_drag",
        G::Wheel => "wheel",
        G::Hover => "hover",
    })
}

/// An Action as the node reads it: a tag and, where the tag carries one, its text or index. The
/// node's console loop matches on `kind` exactly where it used to match the enum.
fn action_value(action: Action) -> Value {
    match action {
        Action::None => json!({ "kind": "none" }),
        Action::Fleet => json!({ "kind": "fleet" }),
        Action::Submit(text) => json!({ "kind": "submit", "text": text }),
        Action::SubmitNow(text) => json!({ "kind": "submit_now", "text": text }),
        Action::Eof => json!({ "kind": "eof" }),
        Action::Interrupt => json!({ "kind": "interrupt" }),
        Action::Nav => json!({ "kind": "nav" }),
        Action::PageUp => json!({ "kind": "page_up" }),
        Action::PageDown => json!({ "kind": "page_down" }),
        Action::Bottom => json!({ "kind": "bottom" }),
        Action::Copy(text) => json!({ "kind": "copy", "text": text }),
        Action::Paste => json!({ "kind": "paste" }),
        Action::Pasted(from) => json!({ "kind": "pasted", "from": from }),
    }
}

/// The input box's whole state, as the node draws and lays out from it. Every number the node used to
/// read off `Editor` in process is here, computed by the editor that owns it.
fn editor_state(editor: &Editor) -> Value {
    json!({
        "draft": editor.draft(),
        "selection": match editor.selection() { Some((a, b)) => json!([a, b]), None => Value::Null },
        "empty": editor.draft_empty(),
        "bash": editor.bash,
        "pasting": editor.pasting(),
        "row": editor.row,
        "width": editor.width,
        "height": editor.height,
        "status": editor.status,
        "out_bottom": editor.out_bottom(),
        "status_row": editor.status_row(),
        "footer_row": editor.footer_row(),
        "session_row": editor.session_row(),
        "wakes_row": editor.wakes_row(),
        "bottom": editor.bottom(),
        "box_rows": match editor.box_rows() { Some((top, bottom)) => json!([top, bottom]), None => Value::Null },
        "menu_rows": editor.menu_rows(),
        "footer": editor.footer,
        "footer_right": editor.footer_right,
        "wakes": editor.wakes,
        "build": editor.build,
        "session_notice": editor.session_notice,
        "queued": editor.queued,
        "notice": editor.notice,
        "wakes_content": editor.wakes_content(),
        "session_content": editor.session_content(),
        "children": editor.children.iter().map(|child| json!({
            "id": child.id, "state": child.state, "commentary": child.commentary,
        })).collect::<Vec<_>>(),
        "children_error": editor.children_error,
        "children_content": editor.children_content(),
        "children_row": editor.children_row(),
        "children_rows": editor.children_rows(),
        "children_at": editor.children_at(),
        "children_total": editor.children_total(),
        "children_focus": editor.children_focused(),
        "cursor_frame": editor.cursor_frame(),
    })
}

/// Set the editor's state from the node, one object per change; a key that is absent keeps what the
/// editor has. The node sends the whole object after a change it knows about, so there is one shape
/// and no "unset" ambiguity.
fn editor_setup(editor: &mut Editor, args: &[Value]) -> Result<(), proto::Failure> {
    let spec = args.first().and_then(Value::as_object)
        .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, "argument 0 must be the editor's setup object"))?;
    let size = |key: &str| spec.get(key).and_then(Value::as_i64).and_then(|n| usize::try_from(n).ok());
    let line = |key: &str| spec.get(key).and_then(Value::as_str).unwrap_or_default().to_string();
    if let Some(n) = size("row") { editor.row = n; }
    if let Some(n) = size("width") { editor.width = n; }
    if let Some(n) = size("height") { editor.height = n; }
    if let Some(flag) = spec.get("status").and_then(Value::as_bool) { editor.status = flag; }
    if let Some(flag) = spec.get("bash").and_then(Value::as_bool) { editor.bash = flag; }
    if spec.contains_key("queued") { editor.queued = strings(spec.get("queued")); }
    if spec.contains_key("history") { editor.set_history(strings(spec.get("history"))); }
    if let Some(list) = spec.get("commands") {
        editor.commands = list.as_array().map(|items| items.iter().filter_map(|item| {
            let name = item.get("name").and_then(Value::as_str)?.to_string();
            Some(Command {
                name,
                args: item.get("args").and_then(Value::as_bool).unwrap_or(false),
                hint: item.get("hint").and_then(Value::as_str).unwrap_or_default().to_string(),
            })
        }).collect()).unwrap_or_default();
    }
    // The spawns strip, as the session read's `children` block hands it over: one object per agent, and the
    // error the read failed with in a key of its own - so "this session spawned nothing" (an empty list) and
    // "the node could not tell" (`children_error`) never reach the window as the same answer. A field this
    // program does not understand is left out of the row rather than made up.
    if spec.contains_key("children") {
        editor.children = spec.get("children").and_then(Value::as_array).map(|items| items.iter().filter_map(|item| {
            let id = item.get("id").and_then(Value::as_str)?.to_string();
            Some(crate::terminal_editor::Child {
                id,
                state: item.get("state").and_then(Value::as_str).unwrap_or_default().to_string(),
                commentary: item.get("commentary").and_then(Value::as_str).unwrap_or_default().to_string(),
            })
        }).collect()).unwrap_or_default();
    }
    if spec.contains_key("children_error") { editor.children_error = line("children_error"); }
    if let Some(flag) = spec.get("children_focus").and_then(Value::as_bool) { editor.focus_children(flag); }
    for key in ["wakes", "build", "session_notice", "footer", "footer_right"] {
        if !spec.contains_key(key) { continue; }
        let value = line(key);
        match key {
            "wakes" => editor.wakes = value,
            "build" => editor.build = value,
            "session_notice" => editor.session_notice = value,
            "footer" => editor.footer = value,
            _ => editor.footer_right = value,
        }
    }
    Ok(())
}

/// A JSON array of strings, missing or null being none.
fn strings(value: Option<&Value>) -> Vec<String> {
    value.and_then(Value::as_array).map(|items| items.iter().filter_map(Value::as_str).map(str::to_string).collect()).unwrap_or_default()
}

/// A bar as JSON: its four numbers, so the node's hit tests keep the same shape they had in process.
fn bar_value(bar: Bar) -> Value {
    json!({ "track": bar.track, "total": bar.total, "first": bar.first, "active": bar.active })
}

fn text<'a>(args: &'a [Value], at: usize) -> Result<&'a str, proto::Failure> {
    args.get(at).and_then(Value::as_str)
        .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("argument {at} must be a string")))
}

fn optional_text(args: &[Value], at: usize) -> Result<Option<&str>, proto::Failure> {
    match args.get(at) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) => Ok(Some(text)),
        Some(other) => Err(proto::Failure::new(proto::code::BAD_MESSAGE, format!("argument {at} must be a string or null, not {other}"))),
    }
}

fn number(args: &[Value], at: usize) -> Result<isize, proto::Failure> {
    args.get(at).and_then(Value::as_i64).map(|value| value as isize)
        .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("argument {at} must be a number")))
}

fn count(args: &[Value], at: usize) -> Result<usize, proto::Failure> {
    // A count past i64 (a node that says "the end of the row" as u64::MAX) is a very large count, not a
    // malformed message: refusing it stops the program (plan item 11.7).
    if let Some(big) = args.get(at).and_then(Value::as_u64) { return Ok(usize::try_from(big).unwrap_or(usize::MAX)); }
    let value = number(args, at)?;
    usize::try_from(value).map_err(|_| proto::Failure::new(proto::code::BAD_MESSAGE, format!("argument {at} must not be negative: {value}")))
}

fn flag(args: &[Value], at: usize) -> Result<bool, proto::Failure> {
    args.get(at).and_then(Value::as_bool)
        .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("argument {at} must be true or false")))
}

/// The copy/expand markers: `[[row, "the marker"], ...]`, as `lua/core/cli_view.lua` builds them.
fn marks(args: &[Value], at: usize) -> Result<Vec<(usize, String)>, proto::Failure> {
    let list = args.get(at).and_then(Value::as_array)
        .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("argument {at} must be a list of [row, marker]")))?;
    list.iter().map(|item| {
        let pair = item.as_array().filter(|pair| pair.len() == 2)
            .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("a marker that is not [row, text]: {item}")))?;
        let row = pair[0].as_u64().ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("a marker's row is not a number: {item}")))?;
        let text = pair[1].as_str().ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("a marker's text is not a string: {item}")))?;
        Ok((row as usize, text.to_string()))
    }).collect()
}

fn ranges(args: &[Value], at: usize) -> Result<Vec<(usize, usize)>, proto::Failure> {
    let list = args.get(at).and_then(Value::as_array)
        .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("argument {at} must be a list of [first, last]")))?;
    list.iter().map(|item| {
        let pair = item.as_array().filter(|pair| pair.len() == 2)
            .ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("a range that is not [first, last]: {item}")))?;
        let first = pair[0].as_u64().ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("a range's first row is not a number: {item}")))?;
        let last = pair[1].as_u64().ok_or_else(|| proto::Failure::new(proto::code::BAD_MESSAGE, format!("a range's last row is not a number: {item}")))?;
        Ok((first as usize, last as usize))
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use wa_term_proto::parse_call;

    fn call(method: &str, args: Value) -> proto::Call {
        parse_call(&json!({ "v": proto::PROTOCOL, "op": "call", "method": method, "args": args })).expect("a call")
    }

    #[test]
    fn menu_mouse_copies_the_status_id_without_answering_and_ctrl_c_clears_it() {
        let mut session = Session::new();
        let id = "29ef47e8-a10b-4fde-90ca-d163d685e28a";
        let spec = json!({"title":"Status", "lines":[format!("\x1b[31mSession  \x1b[0m{id}")]});
        session.handle(&call("panel_open", json!([spec, 60, 24]))).unwrap();
        // 1-based, including the panel's offset in the chat window.
        let mouse = |kind, col| call("menu_mouse", json!([kind, 21, col]));
        session.handle(&mouse("press", 10)).unwrap();
        session.handle(&mouse("drag", 45)).unwrap();
        assert!(session.panel.as_ref().unwrap().render().contains(&format!("\x1b[7m{id}")));
        let answer = session.handle(&mouse("release", 45)).unwrap();
        assert_eq!(answer["copy"], id);
        assert_eq!(answer["panel"]["done"], false);
        let key = call("panel_key", json!([3]));
        assert_eq!(session.handle(&key).unwrap()["copy"], id);
        assert_eq!(session.handle(&key).unwrap()["copy"], Value::Null);
        assert!(session.handle(&call("panel_take", json!([]))).unwrap().is_null());
    }

    #[test]
    fn a_column_past_i64_is_the_end_of_the_row_not_a_refusal() {
        // Plan item 11.7: a drag below the input box asked editor_index_at with usize::MAX; the refusal
        // made the node stop the program.
        let mut session = Session::new();
        let answer = session.handle(&call("editor_index_at", json!([3, u64::MAX])));
        assert!(answer.is_ok(), "{:?}", answer.err().map(|f| f.message));
    }

    #[test]
    fn a_method_this_program_does_not_have_is_named_not_ignored() {
        let mut session = Session::new();
        let failure = session.handle(&call("widgets", json!([]))).expect_err("a refusal");
        assert_eq!(failure.code, "term_unknown_method");
        assert!(failure.message.contains("widgets"), "{}", failure.message);
    }

    #[test]
    fn a_rendered_frame_crosses_the_wire_byte_for_byte() {
        // The same transcript, drawn once here and once through the answer the node decodes: this is
        // the property the pty row and the two-process row then prove at the far end.
        let mut session = Session::new();
        session.transcript.block(false);
        session.transcript.write("a line of the chat");
        session.transcript.notice("Copied 3 characters", std::time::Instant::now(), false);
        let expected = session.transcript.render(40, 10);
        let answer = session.handle(&call("render", json!([40, 10]))).expect("a frame");
        let bytes = proto::unbytes(answer["frame"].as_str().expect("a frame")).expect("base64");
        assert_eq!(String::from_utf8(bytes).expect("utf-8"), expected);
        assert!(session.dirty(), "and the dirty flag rides with the answer");
    }

    #[test]
    fn the_input_box_crosses_the_wire_with_its_geometry_and_its_actions() {
        let mut session = Session::new();
        let setup = json!([{ "row": 23, "width": 80, "height": 24, "status": false,
            "wakes": "wakes", "build": "", "session_notice": "", "footer": "model", "footer_right": "opus",
            "history": ["first line", "!ls"], "commands": [{ "name": "/login", "args": false, "hint": "sign in" }] }]);
        session.handle(&call("editor_setup", setup)).expect("a setup");

        // The same editor built here, field by field, is the ruler: every number the wire answers has
        // to be the number the node used to read off the struct.
        let mut local = Editor::default();
        local.row = 23;
        local.width = 80;
        local.height = 24;
        local.wakes = "wakes".to_string();
        local.footer = "model".to_string();
        local.footer_right = "opus".to_string();
        let state = session.handle(&call("editor_state", json!([]))).expect("a state");
        assert_eq!(state["row"], 23);
        assert_eq!(state["status_row"], local.status_row());
        assert_eq!(state["footer_row"], local.footer_row());
        assert_eq!(state["out_bottom"], local.out_bottom());
        assert_eq!(state["wakes_row"], local.wakes_row());
        assert_eq!(state["session_row"], local.session_row());
        assert_eq!(state["bottom"], local.bottom());
        assert_eq!(state["menu_rows"], 0, "no slash menu on an empty draft");
        assert_eq!(state["draft"], "");

        // Keys, as bytes, and the actions they answer: typing then Enter submits the line.
        for byte in b"hello" {
            let answer = session.handle(&call("editor_key", json!([byte]))).expect("a key");
            assert_eq!(answer["kind"], "none");
        }
        let answer = session.handle(&call("editor_key", json!([13]))).expect("enter");
        assert_eq!(answer["kind"], "submit");
        assert_eq!(answer["text"], "hello");
        assert_eq!(session.handle(&call("editor_state", json!([]))).unwrap()["draft"], "");

        // The slash menu is the editor's, so it counts its own rows: a `/` opens it on the commands the
        // node handed over, and the status line moves up by that many rows.
        session.handle(&call("editor_key", json!([47]))).expect("slash");
        let menu = session.handle(&call("editor_state", json!([]))).expect("a state");
        assert_eq!(menu["menu_rows"], 1, "one command offered");
        let mut local = Editor::default();
        local.row = 23;
        local.width = 80;
        local.height = 24;
        local.wakes = "wakes".to_string();
        local.footer = "model".to_string();
        local.footer_right = "opus".to_string();
        local.commands = vec![Command { name: "/login".into(), args: false, hint: "sign in".into() }];
        local.feed(47);
        assert_eq!(menu["status_row"], local.status_row());

        // The frame: what the editor draws for its box, byte for byte, is what the wire carries.
        let answer = session.handle(&call("editor_render", json!([]))).expect("a frame");
        let bytes = proto::unbytes(answer["frame"].as_str().expect("a frame")).expect("base64");
        assert_eq!(String::from_utf8(bytes).expect("utf-8"), local.render());
    }

    #[test]
    fn a_length_a_key_byte_cannot_have_is_refused() {
        let mut session = Session::new();
        let failure = session.handle(&call("editor_key", json!([300]))).expect_err("a refusal");
        assert_eq!(failure.code, "term_bad_message");
        assert!(failure.message.contains("0..=255"), "{}", failure.message);
    }

    /// A row as a reader sees it: the escape sequences taken out, so a test states the TEXT without
    /// depending on whether NO_COLOR was set in the environment the suite ran in.
    fn plain(row: &str) -> String {
        let mut out = String::new();
        let mut chars = row.chars();
        while let Some(ch) = chars.next() {
            if ch != '\x1b' { out.push(ch); continue; }
            if chars.next() != Some('[') { break; }
            for c in chars.by_ref() { if ('@'..='~').contains(&c) { break; } }
        }
        out
    }

    fn plain_rows(content: &[String]) -> Vec<String> { content.iter().map(|row| plain(row)).collect() }

    /// The rows a state answers with, as text.
    fn rows(state: &Value) -> Vec<String> {
        let list: Vec<String> = state["children_content"].as_array().expect("rows").iter()
            .map(|row| row.as_str().expect("a row").to_string()).collect();
        plain_rows(&list)
    }

    /// An editor laid out for a 24-row console with these agents on its strip: the box is 23 rows down
    /// (0-based, as the editor's `row` is), so the wake row, the strip rows and the box all have room.
    fn editor_with(children: Vec<(&str, &str, &str)>) -> Editor {
        let mut editor = Editor::default();
        editor.row = 23;
        editor.width = 80;
        editor.height = 24;
        editor.wakes = "\u{23f0} 1 wake \u{b7} next 14:05".to_string();
        editor.children = children.into_iter().map(|(id, state, commentary)| crate::terminal_editor::Child {
            id: id.to_string(), state: state.to_string(), commentary: commentary.to_string(),
        }).collect();
        editor
    }

    fn five() -> Editor {
        editor_with(vec![
            ("child-1", "running", "working"), ("child-2", "running", "working"),
            ("child-3", "running", "working"), ("child-4", "running", "working"),
            ("child-5", "running", "working"),
        ])
    }

    /// A SESSION THAT SPAWNED NOTHING DRAWS NO ROW: the chat keeps the rows the strip would have taken, and
    /// nothing on screen says "0 agents" - an empty list is not a fact that needs a row.
    #[test]
    fn no_spawned_agents_draw_no_row() {
        let mut session = Session::new();
        session.handle(&call("editor_setup", json!([{ "row": 23, "width": 80, "height": 24,
            "wakes": "1 wake", "children": [] }]))).expect("a setup");
        let state = session.handle(&call("editor_state", json!([]))).expect("a state");
        assert_eq!(state["children_rows"], 0);
        assert_eq!(state["children_total"], 0);
        assert_eq!(rows(&state), Vec::<String>::new());
        // The geometry is the one it had before the strip existed: one row for the wake fact, the box under it.
        assert_eq!(state["bottom"], 22);
        assert_eq!(state["session_row"], 22, "the session line is directly above the wake row");
        let frame = proto::unbytes(session.handle(&call("editor_render", json!([]))).unwrap()["frame"].as_str().unwrap()).unwrap();
        let frame = String::from_utf8(frame).unwrap();
        assert!(!frame.contains("agents:"), "no strip, and no row saying there is none: {frame:?}");
    }

    /// MORE AGENTS THAN SLOTS: three rows, and the third is the `...` affordance pointing at the agents below
    /// the window - never a fourth row, and never a commentary that grows one.
    #[test]
    fn more_agents_than_slots_draw_three_rows_the_third_the_affordance() {
        let mut session = Session::new();
        let children: Vec<Value> = (1..=5)
            .map(|n| json!({ "id": format!("child-{n}"), "state": "running", "commentary": "reading the row" }))
            .collect();
        session.handle(&call("editor_setup", json!([{ "row": 23, "width": 80, "height": 24,
            "wakes": "1 wake", "children": children }]))).expect("a setup");
        let state = session.handle(&call("editor_state", json!([]))).expect("a state");
        assert_eq!(state["children_rows"], 3, "three slots, never five rows");
        assert_eq!(state["children_total"], 5);
        assert_eq!(rows(&state), vec![
            "child-1 | running | reading the row".to_string(),
            "child-2 | running | reading the row".to_string(),
            "... \u{2193}".to_string(),
        ]);
        // The three rows come out of the chat, directly above the wake row and below the session line.
        let first = state["children_row"].as_u64().unwrap();
        assert_eq!(first, 20, "row 23 is the wake fact, so the strip's last row is 22 and its first 20");
        assert_eq!(state["bottom"], 19, "three rows above the wake fact, taken out of the chat");
        let frame = proto::unbytes(session.handle(&call("editor_render", json!([]))).unwrap()["frame"].as_str().unwrap()).unwrap();
        let frame = String::from_utf8(frame).unwrap();
        let painted: Vec<&str> = state["children_content"].as_array().expect("rows").iter()
            .map(|row| row.as_str().expect("a row")).collect();
        for (offset, row) in painted.iter().enumerate() {
            assert!(frame.contains(&format!("\x1b[{};1H\x1b[2K{}", first as usize + offset, row)),
                "row {offset} is not drawn on the row the state names: {frame:?}");
        }
    }

    /// THE WINDOW CLAMPS AT BOTH ENDS: one agent per move, the last window is the one whose last agent is the
    /// list's last, and a window whose agents settle away is pulled back to the ones that are left.
    #[test]
    fn the_window_moves_one_agent_at_a_time_and_clamps_at_both_ends() {
        let mut editor = five();
        assert_eq!(editor.children_at(), 0);
        assert!(editor.children_move(1));
        assert_eq!(editor.children_at(), 1);
        assert!(editor.children_move(1));
        assert_eq!(editor.children_at(), 2);
        assert!(editor.children_move(1));
        assert_eq!(editor.children_at(), 3, "two agents at a time, so five of them are four windows");
        assert!(!editor.children_move(1), "the window cannot be asked past the list's last agent");
        assert_eq!(editor.children_at(), 3);
        assert_eq!(plain_rows(&editor.children_content())[2], "... \u{2191}", "at the end it points at the agents above");
        assert!(editor.children_move(-1));
        assert!(editor.children_move(-1));
        assert!(editor.children_move(-1));
        assert!(!editor.children_move(-1), "and it cannot be asked above the list's first agent");
        assert_eq!(editor.children_at(), 0);
        assert_eq!(plain_rows(&editor.children_content())[2], "... \u{2193}", "with agents below it points down again");
        // The list shrinks under a window that was past its end: the window comes back with it.
        editor.children_move(3);
        assert_eq!(editor.children_at(), 3);
        editor.children.truncate(3);
        assert_eq!(editor.children_at(), 0, "three agents are one window, so there is nothing to walk");
        assert_eq!(editor.children_rows(), 3);
        assert!(!editor.children_scrollable());
    }

    /// THE COMMENTARY CELL IS ONE SCREEN ROW, and it moves: the row's width never grows, no newline ever
    /// appears, and one tick slides the commentary one cell leftwards - the carousel is a sliding window over
    /// the text, not a wrap and not a second row.
    #[test]
    fn a_commentary_cell_is_one_row_and_advances_with_the_tick() {
        let said = "the child is reading rust/wa-term/src/terminal_editor.rs and will report the row it changed";
        let mut editor = editor_with(vec![("child-1", "running", said)]);
        editor.width = 40;
        let before = plain_rows(&editor.children_content());
        assert_eq!(before.len(), 1);
        assert!(!before[0].contains('\n'), "one screen row: {before:?}");
        assert!(before[0].chars().count() <= 40, "and never wider than the row it is drawn on: {before:?}");
        assert!(before[0].starts_with("child-1 | running | "), "{}", before[0]);
        assert_eq!(editor.children_rows(), 1, "the strip's height is a fact about its agents, not its words");
        assert!(editor.tick(), "a commentary wider than its row moves");
        let after = plain_rows(&editor.children_content());
        assert_ne!(before[0], after[0], "one tick slides the window");
        assert_eq!(editor.children_rows(), 1, "and the row does not grow");
        let head = "child-1 | running | ".chars().count();
        let moved: String = after[0].chars().skip(head).collect();
        assert_eq!(moved, said.chars().skip(1).take(40 - head).collect::<String>(),
            "the cell is the commentary one cell along: {after:?}");
        // A commentary that fits its row sits still: there is nothing to read that the row does not show.
        editor.children[0].commentary = "short".to_string();
        assert!(!editor.tick(), "nothing to slide, so no frame is asked for");
        assert_eq!(plain_rows(&editor.children_content()), vec!["child-1 | running | short".to_string()]);
    }

    /// THE ARROWS ARE THE DRAFT'S UNTIL THE STRIP HOLDS THE FOCUS: without it Up recalls the history and Down
    /// walks it forward, and the strip's window does not move at all.
    #[test]
    fn the_arrows_stay_the_drafts_until_the_strip_holds_the_focus() {
        let mut editor = five();
        editor.set_history(vec!["a line from before".to_string()]);
        for byte in b"\x1b[A" { editor.feed(*byte); }
        assert_eq!(editor.draft(), "a line from before", "with no focus, Up is the history's");
        assert_eq!(editor.children_at(), 0, "and the strip did not move");
        for byte in b"\x1b[B" { editor.feed(*byte); }
        assert_eq!(editor.draft(), "", "Down is the history's too");
        assert_eq!(editor.children_at(), 0);
        // Tab hands the keys over; the arrows are the strip's from then on, and the draft keeps its text.
        editor.feed(b'\t');
        assert!(editor.children_focused());
        for byte in b"\x1b[B" { editor.feed(*byte); }
        assert_eq!(editor.children_at(), 1, "with the focus, Down moves the window");
        assert_eq!(editor.draft(), "");
        for byte in b"\x1b[A" { editor.feed(*byte); }
        assert_eq!(editor.children_at(), 0, "and Up moves it back");
        // Esc gives the keys back without touching the draft's mode.
        assert!(editor.escape());
        assert!(!editor.children_focused());
        for byte in b"\x1b[A" { editor.feed(*byte); }
        assert_eq!(editor.draft(), "a line from before", "the history is the draft's again");
        // A session with no strip has nothing to hand the keys to: Tab does nothing at all.
        let mut empty = editor_with(Vec::new());
        empty.feed(b'\t');
        assert!(!empty.children_focused());
    }

    /// A READ THAT FAILED IS NOT "NO CHILDREN": it keeps a row of its own, and the row says which failure it
    /// was, so the operator can tell an empty session from a node that could not answer.
    #[test]
    fn a_read_that_failed_keeps_a_row_of_its_own() {
        let mut session = Session::new();
        session.handle(&call("editor_setup", json!([{ "row": 23, "width": 80, "height": 24,
            "children": [], "children_error": "children_unavailable" }]))).expect("a setup");
        let state = session.handle(&call("editor_state", json!([]))).expect("a state");
        assert_eq!(state["children_rows"], 1, "unknown is drawn, and it is not the picture of none");
        assert_eq!(rows(&state), vec!["agents: children_unavailable \u{b7} unknown, not none".to_string()]);
        assert_eq!(state["bottom"], 22, "its one row comes out of the chat, as a strip row does");
        // And the error going away takes the row with it.
        session.handle(&call("editor_setup", json!([{ "children_error": "" }]))).expect("a setup");
        let state = session.handle(&call("editor_state", json!([]))).expect("a state");
        assert_eq!(state["children_rows"], 0);
        assert_eq!(state["bottom"], 23);
    }

    #[test]
    fn a_scrollbar_setting_the_node_cannot_name_is_refused() {
        let mut session = Session::new();
        assert!(session.handle(&call("scrollbar", json!(["always"]))).is_ok());
        assert_eq!(session.transcript.scrollbar, Scrollbar::Always);
        let failure = session.handle(&call("scrollbar", json!(["banana"]))).expect_err("a refusal");
        assert_eq!(failure.code, "term_bad_message");
        assert!(failure.message.contains("banana"), "{}", failure.message);
    }
}
