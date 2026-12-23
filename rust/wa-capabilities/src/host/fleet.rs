//! Reader-owned live panel. Under the console lock we only commit one frame or
//! take one choice. Lua owns the roster, authority and projection.
use super::{console_input, layout_frame, sync_queued, ConsoleInput, TypedLine};
use crate::subagents::{self, Provenance, TaskContext};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub(super) struct Reader {
    cancel: Arc<AtomicBool>,
    sockets: subagents::SocketSlot,
    thread: Option<std::thread::Thread>,
    targets: Vec<Value>,
}

impl Drop for Reader {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
        subagents::shutdown_sockets(&self.sockets);
        if let Some(thread) = &self.thread { thread.unpark(); }
    }
}

fn message(title: &str) -> Value {
    json!({"fullscreen":true,"title":title,"hint":"Esc Back"})
}

// Rapid open/close cannot accumulate threads stalled in DNS or interpreter boot.
static READERS: AtomicUsize = AtomicUsize::new(0);
struct Slot;
impl Drop for Slot {
    fn drop(&mut self) { READERS.fetch_sub(1, Ordering::Relaxed); }
}

pub(super) fn open(state: &mut ConsoleInput, target: Value) {
    let Some(editor) = state.editor.as_ref().filter(|e| e.row > 0) else { return };
    state.fleet = None;
    let current = state.displayed_session.clone();
    let mut spec = message(if target.is_null() { "Fleet · loading…" } else { "Watch · read-only · connecting…" });
    spec["watch"] = json!(!target.is_null());
    let mut reader = Reader { cancel: Arc::default(), sockets: Arc::default(), thread: None, targets: vec![] };
    let mut task = TaskContext {
        cancel: reader.cancel.clone(), sockets: reader.sockets.clone(), deadline: None,
        owner: current.clone(), provenance: Provenance::Child, build_lock: false,
    };
    if READERS.fetch_add(1, Ordering::Relaxed) < 3 {
        let slot = Slot;
        let spawn = std::thread::Builder::new().name("fleet-reader".into()).spawn(move || {
            let _slot = slot;
            let cancel = task.cancel.clone();
            let result = run(&mut task, &current, target);
            if result.is_err() { publish(&cancel, message("Fleet · read failed")); }
        });
        match spawn {
            Ok(handle) => reader.thread = Some(handle.thread().clone()),
            Err(_) => spec = message("Fleet · could not start reader"),
        }
    } else {
        READERS.fetch_sub(1, Ordering::Relaxed);
        spec = message("Fleet · previous reads still closing; retry");
    }
    state.fleet = Some(reader);
    state.host_panel = true;
    state.panel = Some(state.transcript.panel_open(&spec, editor.width, editor.row + 1));
}

fn run(task: &mut TaskContext, current: &str, target: Value) -> Result<(), String> {
    let factory = subagents::INTERPRETER.get().ok_or("interpreter unavailable")?;
    let lua = factory();
    lua.push_string(current);
    lua.set_global("fleet_current");
    lua.push_string(&target.to_string());
    lua.set_global("fleet_target");
    lua.do_string("fleet_step = dofile('lua/core/fleet_sessions.lua').reader(fleet_current, fleet_target)", "fleet")?;
    let mut previous = Value::Null;
    while !task.cancel.load(Ordering::Acquire) {
        // A single directory read or signed watch, including its 3 s long wait.
        task.deadline = Some(Instant::now() + Duration::from_secs(8));
        subagents::enter_task(task.clone());
        let step = lua.call_string("fleet_step", &[]);
        subagents::leave_task();
        let page: Value = serde_json::from_str(&step?).map_err(|e| e.to_string())?;
        if (page != previous || page["lines"].as_array().is_some_and(|lines| !lines.is_empty()))
            && !publish(&task.cancel, page.clone()) { break; }
        let delay = page["delay_ms"].as_u64();
        if page["watch"] == true && delay.is_none() { break; }
        if page["options"].is_null() && page["watch"] != true { break; }
        previous = page;
        if let Some(ms) = delay { std::thread::park_timeout(Duration::from_millis(ms.min(5000))); }
    }
    Ok(())
}

fn publish(cancel: &Arc<AtomicBool>, mut page: Value) -> bool {
    let mut state = console_input().0.lock().unwrap_or_else(|e| e.into_inner());
    let Some(panel) = state.panel.filter(|p| !p.done) else { return false };
    let Some(reader) = state.fleet.as_mut().filter(|r| Arc::ptr_eq(cancel, &r.cancel)) else { return false };
    let targets: Vec<Value> = page["options"].as_array().into_iter().flatten()
        .map(|o| o["target"].clone()).collect();
    if let Some(old) = reader.targets.get(panel.selected) {
        if let Some(index) = targets.iter().position(|target| target == old) {
            page["selected"] = json!(index + 1);
        }
    }
    reader.targets = targets;
    page["refresh"] = json!(true);
    state.panel = Some(state.transcript.panel_open(&page, panel.width, panel.rows));
    let _ = crate::tty::write(&layout_frame(&mut state));
    true
}

/// Only the normal local switch enters the interpreter queue. Remote input can
/// never be delivered to the chat underneath, even for identical session ids.
pub(super) fn answer(state: &mut ConsoleInput, answer: &Value) -> bool {
    if answer["action"] == "back" {
        open(state, Value::Null);
        return false;
    }
    if answer["action"] != "select" { return true; }
    let Some(index) = answer["index"].as_u64().and_then(|n| n.checked_sub(1)) else { return false };
    let Some(target) = state.fleet.as_ref().and_then(|r| r.targets.get(index as usize)) else { return false };
    let Some(id) = target["id"].as_str() else {
        // Enter on a loading/offline node consumed the result, not the panel.
        // Mirror panel_take's cleared done bit so subsequent replies can paint.
        state.panel = Some(state.transcript.panel_state());
        return false;
    };
    if target["local_node"] != true {
        open(state, target.clone());
        return false;
    }
    if id != state.displayed_session {
        state.lines.push(TypedLine::queued(format!("/session {id}")));
        sync_queued(state);
    }
    true
}
