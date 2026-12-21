//! `host.whatsapp_search`, `whatsapp_read`, `whatsapp_reactions`, `whatsapp_media`,
//! `whatsapp_download` and `whatsapp_backfill`: the agent's way into the message index the
//! `wa-whatsapp` component keeps.
//!
//! The architecture is the explicit send's (`rust/wa-capabilities/src/whatsapp_send.rs`,
//! `docs/SERVICE-COMPONENTS.md`): a question is a **job on the shared durable queue**, not a host call
//! into another component's state.
//!
//! ```text
//! tool whatsapp_search {q, chat?, kind?, from?, since?, until?, limit}
//!   -> validate + bound the request                 wa-whatsapp-index (shared crate)
//!   -> enqueue `whatsapp.query`, dedupe = request + answering build     wa:queue
//! sfx component wa-whatsapp (granted queue worker on `whatsapp.query`)
//!   -> read its own kv index, settle done(answer) | fail(reason)
//! tool answer <- the settled result, inside MAX_RESULT_BYTES
//! ```
//!
//! Why the node waits instead of answering "queued": a search is a local kv read in a component that
//! is already running, and a model that has to poll for the answer to "what did they say" would spend a
//! turn doing it. The wait is the ONE shared one ([`crate::serve::wait_ms`], 60 s by default
//! with the 300 s ceiling `lua/core/codemode_pending.lua` enforces) and it heartbeats the node
//! (`serve::beat`) while it waits, so a slow answer is an answer ("still running, here is the id") and
//! never a frozen node. The dedupe key is the request itself, so a caller that asks again after a slow
//! answer reads the *same* job instead of queueing a second scan.
//!
//! `whatsapp_download` is the one that returns a file: the component decrypts and hands the plaintext
//! back on the job's progress stream (the queue's bounded byte channel), and this module writes it into
//! a bounded directory and answers with the path. Neither side ever returns the media key.
//!
//! Nothing here logs a message: the lines carry the op, the job id, a count and a size. The answer
//! carries text because a search result is text, and an answer is not a log.
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use wa_queue::{EnqueueRequest, JobId};
use crate::whatsapp_route as seam;

/// The component whose queue namespace this is (its manifest grants `queue.consume` on
/// `whatsapp.query`; `rust/components/wa-whatsapp/manifest.json`).
const COMPONENT: &str = "wa-whatsapp";
/// Poll interval while waiting for the answer. A component picks work up on its own tick, so a finer
/// poll only burns host calls.
const POLL: Duration = Duration::from_millis(20);
/// How long `whatsapp_download` waits for the decrypted bytes. Longer than a search (a CDN fetch plus a
/// decrypt), still bounded: a slow one answers "still running" and the same call reads the same job.
/// The directory the decrypted media lands in, under the components directory.
const DOWNLOAD_DIR: &str = "wa-whatsapp.downloads";
/// How many files that directory keeps before the oldest go.
const DOWNLOAD_KEEP_FILES: usize = 64;
/// How many bytes that directory keeps in total before the oldest go.
const DOWNLOAD_KEEP_BYTES: u64 = 64 * 1024 * 1024;

fn queue() -> wa_queue::Queue {
    wa_kernel_runtime::queue_host::node().queue(COMPONENT)
}

// ---- the six capabilities ---------------------------------------------------------------------

/// `host.whatsapp_search({q, chat?, kind?, from?, since?, until?, limit})`.
pub extern "C-unwind" fn search(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer(l, seam::Op::Search)
}

/// `host.whatsapp_read({chat, before?, limit})` - `chat` is an exact JID or a name to resolve.
pub extern "C-unwind" fn read(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer(l, seam::Op::Read)
}

/// `host.whatsapp_contacts({q?, limit?})` - which chats the index knows, by the name it observed.
///
/// The question that turns "Laura" into a chat (or into the several chats it could be), so a caller
/// never has to guess a number from a name.
pub extern "C-unwind" fn contacts(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer(l, seam::Op::Contacts)
}

/// `host.whatsapp_message({chat, id})` - one exact message, full stored text.
pub extern "C-unwind" fn message(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer(l, seam::Op::Message)
}

/// `host.whatsapp_reactions({chat, id})`.
///
/// The first op carried as DATA instead of a variant this module names: the bind says the word on the
/// wire, `Request::validate` parses it, and nothing in this file has to be edited for the op to exist
/// (see [`answer_text`], the first slice of "WhatsApp leaves the host").
pub extern "C-unwind" fn reactions(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer_text(l, "reactions")
}

/// `host.whatsapp_media({chat, id})`.
pub extern "C-unwind" fn media(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer(l, seam::Op::Media)
}

/// `host.whatsapp_download({chat, id})` - decrypt to the bounded directory and answer with the path.
pub extern "C-unwind" fn download(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    // Its own row names the op, so this bind takes the arguments and no `op` field: delegating it to the
    // generic door would have made `whatsapp_download({chat, id})` demand one (measured 25/11 - the row
    // caught it, not a reviewer).
    let raw = wa_host_support::lua::arg_string(l, 1).unwrap_or_default();
    let answer = match serde_json::from_str::<Value>(&raw) {
        Ok(args) => component_absent(seam::Op::Download).unwrap_or_else(|| ask_download(&args)),
        Err(_) => seam::refusal(seam::Op::Download, "invalid_request", "the arguments are not a JSON object"),
    };
    wa_host_support::json::push_json(l, &answer);
    1
}

/// `host.whatsapp_file({op, ...args})` - the ops that write into this node's bounded folder.
///
/// The third and last effect class, carried the same way: the question in the request, the class on the
/// row. `download` is the same conversation as the other doors (validate, enqueue on `whatsapp.query`,
/// wait) with one difference that stays here - its answer is a FILE the node writes from the job's
/// progress stream, so it is the one path that does not end in a stored answer.
pub extern "C-unwind" fn file(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer_file(l, "file")
}

/// The file door's answer: the class gate and the absent answer are the read door's, the wait is the
/// download's own (`DOWNLOAD_WAIT_MS`: a CDN fetch plus a decrypt).
fn answer_file(l: *mut wa_host_support::lua::LuaState, door: &str) -> std::os::raw::c_int {
    let raw = wa_host_support::lua::arg_string(l, 1).unwrap_or_default();
    let answer = match serde_json::from_str::<Value>(&raw) {
        Ok(args) => match index_op(&args) {
            Some(op) => match seam::Op::parse(op) {
                Some(asked) if asked.effect() != seam::Effect::WritesFiles => seam::refusal_text(
                    op,
                    "use_its_own_door",
                    format!("{op} is not what this door declares: ask whatsapp_{op}, the row that declares its effect"),
                ),
                _ => component_absent_text(op).unwrap_or_else(|| ask_download(&args)),
            },
            None => seam::refusal_text(door, "op_required", OP_REQUIRED),
        },
        Err(_) => seam::refusal_text(door, "invalid_request", "the arguments are not a JSON object"),
    };
    wa_host_support::json::push_json(l, &answer);
    1
}

/// `host.whatsapp_backfill({chat?, count?})` - ask the primary phone for messages older than the
/// index holds.
///
/// The one query with an outward effect: the phone is asked, and the records that arrive land in the
/// index like any live message (marked `source: history`). It is still the same shape as the others -
/// validate, enqueue on `whatsapp.query`, wait - so nothing about the transport is special; the answer
/// is the request list the component made (`chats`, `count`) and a `note` when it stopped early, never
/// a message.
pub extern "C-unwind" fn backfill(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer(l, seam::Op::Backfill)
}

// ---- one query ---------------------------------------------------------------------------------

/// Why this node cannot answer a WhatsApp question at all, when it cannot: `Some((state, owner))`
/// means the `wa-whatsapp` component - the only thing that reads the index, sends from the outbox
/// and asks the phone - is not running here, so nothing on this node can settle the work.
///
/// `owner` is the node that was *told* it holds the account (`WASM_AGENT_WHATSAPP_OWNER`), which is
/// the deploy's own statement, never a guess from a name. `None` for the state means a CLI or
/// `WA_SCRIPT` process, which has no registry of its own and is skipped: only the serving node may
/// call its own absent component absent.
///
/// This is shared with `whatsapp_send` on purpose. A send issued on a node that runs no component
/// used to enqueue on that node's queue, where no worker exists: durable, never delivered, and
/// impossible to cancel once the tool had answered (#99). A node that cannot answer must not write
/// a job at all.
pub(crate) fn component_missing() -> Option<(String, Option<String>)> {
    if !crate::serve::serving() {
        return None;
    }
    let status = wa_kernel_runtime::services::status(Some(COMPONENT));
    if status["state"].as_str() == Some("running") {
        return None;
    }
    let owner = std::env::var("WASM_AGENT_WHATSAPP_OWNER").ok().filter(|value| !value.trim().is_empty());
    Some((status["state"].as_str().unwrap_or_default().to_string(), owner))
}

/// The honest answer when this node runs no `wa-whatsapp` component.
///
/// A question whose worker does not exist anywhere on this node is not slow: queueing it can only
/// end in `..._slow` and a retry that reads the same idle job. The account lives on exactly one
/// node, so the answer names it when the node was told (`WASM_AGENT_WHATSAPP_OWNER`) instead of
/// pretending the job is in flight. A CLI or `WA_SCRIPT` process has no registry of its own and is
/// skipped: only the serving node may call its own absent component absent.
///
/// One shaper for both spellings of the op (see [`component_absent_text`]): the answer a tool reads
/// must not depend on whether its capability named a variant or the word on the wire.
fn component_absent(op: seam::Op) -> Option<Value> {
    component_absent_text(op.as_str())
}

/// [`component_absent`] for an op named as data: the same answer, in the tool's own words.
fn component_absent_text(op: &str) -> Option<Value> {
    let (state, owner) = component_missing()?;
    let detail = match &owner {
        Some(owner) => format!("this node runs no {COMPONENT} component; the WhatsApp account is served by {owner}"),
        None => format!("this node runs no {COMPONENT} component"),
    };
    let mut answer = seam::refusal_text(op, "whatsapp_component_absent", detail);
    answer["component"] = json!(COMPONENT);
    answer["state"] = json!(state);
    if let Some(owner) = owner {
        answer["owner"] = json!(owner);
    }
    Some(answer)
}

/// The common shape of the four text answers: validate, enqueue, wait, read the settled result.
fn answer(l: *mut wa_host_support::lua::LuaState, op: seam::Op) -> std::os::raw::c_int {
    let raw = wa_host_support::lua::arg_string(l, 1).unwrap_or_default();
    let answer = match serde_json::from_str::<Value>(&raw) {
        Ok(args) => component_absent(op)
            .unwrap_or_else(|| ask(op, &args, crate::serve::wait_ms(&args))),
        Err(_) => seam::refusal(op, "invalid_request", "the arguments are not a JSON object"),
    };
    wa_host_support::json::push_json(l, &answer);
    1
}

/// An op named as data: the same call as [`answer`], with the word on the wire instead of the enum.
///
/// This is the seam a move out of the hub needs. A bind says `answer_text(l, "reactions")`, so an op
/// adds no variant and no match arm here - the set of ops is written down once, in `seam::Op` (the
/// component's dispatch) and in `seam::Request::validate`, which parses the op out of the payload.
///
/// Nothing about the answer changes: the same `seam::Request`, the same `validate()`, the same dedupe
/// key, the same `settle()`, and the same answer shapers - because `validate()` hands back the parsed
/// `seam::Op` and every shaper downstream still takes it. What is gone is this file's list of ops.
fn answer_text(l: *mut wa_host_support::lua::LuaState, op: &str) -> std::os::raw::c_int {
    let raw = wa_host_support::lua::arg_string(l, 1).unwrap_or_default();
    let answer = match serde_json::from_str::<Value>(&raw) {
        Ok(args) => answer_with(op, &args),
        Err(_) => seam::refusal_text(op, "invalid_request", "the arguments are not a JSON object"),
    };
    wa_host_support::json::push_json(l, &answer);
    1
}

/// The answer for one already-read request: this node cannot answer at all, or validate, queue and wait.
fn answer_with(op: &str, args: &Value) -> Value {
    component_absent_text(op).unwrap_or_else(|| ask_text(op, args, crate::serve::wait_ms(args)))
}

/// `host.whatsapp_index({op, ...args})` - the read answers a component can grow without the host.
///
/// The op travels IN the request instead of in this crate's row list, which is what makes a new
/// read-only op the component's business: `op` is checked by `seam::Request::validate` (the check the
/// component itself runs), an op nothing here can answer is refused `bad_op` before a job exists, and
/// the answer is byte for byte the one `whatsapp_<op>` gives - proved for every op it carries in this
/// module's tests (`the_generic_row_answers_the_same_bytes_as_the_named_row_for_every_read_op`).
///
/// The word comes from the catalogue row that called it (`M.invoke`, `lua/core/whatsapp.lua`), never
/// from the arguments a caller typed, so a model cannot reach an op its tool does not name.
pub extern "C-unwind" fn index(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer_class(l, "index", seam::Effect::ReadOnly)
}

/// `host.whatsapp_request({op, ...args})` - the ops that ask the primary phone, behind the row that
/// declares it.
///
/// The same forwarder as `whatsapp_index` (`backfill` is the same request, the same queue and the same
/// settle), carried by the row whose effect class says what it does: a sandbox that joins `Network`
/// calls serializes them, which is exactly what a read must not pay for and a phone request must.
pub extern "C-unwind" fn request(l: *mut wa_host_support::lua::LuaState) -> std::os::raw::c_int {
    answer_class(l, "request", seam::Effect::Network)
}

/// The generic door: the question in the request, and only the ops whose effect class this row declares.
///
/// The class is the OP's (`seam::Op::effect`), so a door cannot be talked into an effect it does not
/// declare, and the refusal names the row that does - `whatsapp_index` is read-only and `backfill` asks
/// the phone (measured 25/11: a ReadOnly row queued it before this check existed).
fn answer_class(l: *mut wa_host_support::lua::LuaState, door: &str, want: seam::Effect) -> std::os::raw::c_int {
    let raw = wa_host_support::lua::arg_string(l, 1).unwrap_or_default();
    let answer = match serde_json::from_str::<Value>(&raw) {
        Ok(args) => match index_op(&args) {
            Some(op) if op == seam::registry_op() => {
                if want != seam::Effect::ReadOnly {
                    seam::refusal_text(
                        op,
                        "use_its_own_door",
                        format!("{op} is the registry: ask whatsapp_index, the row that declares what it does"),
                    )
                } else {
                    answer_registry(&args)
                }
            }
            Some(op) => match seam::Op::parse(op) {
                Some(asked) if asked.effect() != want => seam::refusal_text(
                    op,
                    "use_its_own_door",
                    format!("{op} is not what this door declares: ask whatsapp_{op}, the row that declares its effect"),
                ),
                _ => answer_with(op, &args),
            },
            None => seam::refusal_text(door, "op_required", OP_REQUIRED),
        },
        Err(_) => seam::refusal_text(door, "invalid_request", "the arguments are not a JSON object"),
    };
    wa_host_support::json::push_json(l, &answer);
    1
}

/// The one sentence a caller sees when the generic door is opened without saying which question it is.
const OP_REQUIRED: &str = "op names the question and the arguments that op takes: {op: \"search\", ...}";

/// The op a generic request carries, or `None` when it carries no usable one.
fn index_op(args: &Value) -> Option<&str> {
    args.get("op").and_then(Value::as_str).map(str::trim).filter(|op| !op.is_empty())
}

/// Build the request from the tool's arguments, in the one shape the component reads back.
///
/// The count is one field on the wire and two names in the catalogue: `limit` for the ops that page an
/// answer, `count` for `whatsapp_backfill` (which asks the phone how many messages per chat, it does
/// not page anything). Either name is accepted for either op, so a caller that says `count` to a
/// search or `limit` to a backfill is understood instead of silently getting the default.
fn request_of(op: seam::Op, args: &Value, build: &str) -> Result<seam::Verified, seam::Refusal> {
    let text = |key: &str| args.get(key).and_then(Value::as_str).map(str::to_string);
    // A time is passed through EXACTLY as the caller wrote it (an epoch or a date string): the forms and the
    // refusal of a time in none of them (`bad_since` / `bad_until`) are the component's (`time_value` in its
    // `Request`), so the node keeps no second copy of the rule (10/12, one owner).
    let time = |key: &str| -> Result<Value, seam::Refusal> { Ok(args.get(key).cloned().unwrap_or(Value::Null)) };
    let limit = match op {
        seam::Op::Backfill => args.get("count").and_then(Value::as_u64).or_else(|| args.get("limit").and_then(Value::as_u64)),
        _ => args.get("limit").and_then(Value::as_u64).or_else(|| args.get("count").and_then(Value::as_u64)),
    };
    // THE EXACT-JID RULE IS THE CONTRACT'S (28/11). An address-shaped chat is accepted or refused by the
    // `outbox` component before the index sees it, so a malformed one keeps the same refusal word it
    // always had while the rule lives in one place. A string with no `@` is a NAME - `read` and
    // `contacts` resolve those, and that path is untouched.
    //
    // AN OP THAT TAKES NO NAME JUDGES EVERY CHAT (29/11). Only `read`, `contacts` and `search` accept a
    // name; for the others (`message`, `reactions`, `media`, `download`, `backfill`) a string with no
    // `@` is a malformed JID, never a name. Judging only the `@` ones sent "not a chat" to the index's
    // looser KEY check, which answered new words ("chat is not an address") where the contract had always
    // said "chat JID contains whitespace or a control character" - the bytes
    // scripts/test-whatsapp-reads-op-data.lua holds against the base binary.
    let takes_a_name = matches!(op, seam::Op::Read | seam::Op::Contacts | seam::Op::Search);
    let judged = |value: Option<String>, always: bool, field: &str| -> Result<Option<String>, seam::Refusal> {
        match value {
            Some(raw) if always || raw.contains('@') => match crate::outbox_component::chat(&raw) {
                Ok(accepted) => Ok(Some(accepted)),
                Err(refusal) => {
                    // `Refusal::new` takes a `&'static str` code, and the contract's codes are the same
                    // two words this path has always answered: `bad_chat` and `unsupported_chat`.
                    let code = match (field, refusal["code"].as_str().unwrap_or("bad_chat")) {
                        ("from", _) => "bad_from",
                        (_, "unsupported_chat") => "unsupported_chat",
                        _ => "bad_chat",
                    };
                    // The refusal names the argument it is about: a bad `from` said "chat" (15/12).
                    let detail = refusal["detail"].as_str().unwrap_or("the chat is not an exact JID");
                    let detail = if field == "from" { format!("from: {detail}") } else { detail.to_string() };
                    Err(seam::Refusal::new(code, detail))
                }
            },
            other => Ok(other),
        }
    };
    // The request is described, not decided: the component validates it when it takes the job, and refuses it
    // as an answer when it is not valid. This node only names its op, its bytes and its dedupe key.
    let request = serde_json::json!({
        "op": op.as_str(),
        "q": text("q"),
        "chat": judged(text("chat"), !takes_a_name, "chat")?,
        "id": text("id"),
        "kind": text("kind"),
        "from": judged(text("from"), false, "from")?,
        "since": time("since")?,
        "until": time("until")?,
        "before": text("before"),
        "cursor": args.get("cursor"),
        "direction": args.get("direction"),
        "has": args.get("has"),
        "kinds": args.get("kinds"),
        "view": args.get("view"),
        "fields": args.get("fields"),
        "group_by": args.get("group_by"),
        "limit": limit.map(|value| value.min(u32::MAX as u64)),
        "max_bytes": args.get("max_bytes").and_then(Value::as_u64),
        "cached_only": op == seam::Op::Download && args.get("cached_only").and_then(Value::as_bool).unwrap_or(false),
        // `search` only; the contract refuses it on any other op rather than ignoring it.
        "order": args.get("order").and_then(Value::as_str),
        "text": text("text"),
    });
    seam::validate(request, build)
}

/// Validate, enqueue and wait for the component's answer.
fn ask(op: seam::Op, args: &Value, wait_ms: u64) -> Value {
    ask_in(&queue(), op, args, wait_ms, &component_build())
}

/// Which build of the component will answer, as the node's own registry names it: the installed
/// artifact's sha256 (`services::status`), or empty when nothing here can say (a CLI process has no
/// registry of its own).
///
/// It is the dedupe scope. `wa:queue` answers a repeated dedupe key with the job that already carries
/// it, whatever state that job is in - including `dead` - so a key that outlives the component build
/// replays an old refusal forever. That is what the account node measured on 13/11: every
/// `whatsapp_contacts {limit:1}` read the job that had died `bad_op` on the build installed BEFORE
/// `contacts` existed, while the component actually running accepted the op. Scoping the key to the
/// build makes "the same call reads the same job" true within one version, which is all it ever
/// promised, and gives an upgraded component a fresh job.
fn component_build() -> String {
    let status = wa_kernel_runtime::services::status(Some(COMPONENT));
    status["sha256"].as_str().unwrap_or_default().to_string()
}

/// The same, against a queue the caller owns: what the tests drive without touching the node's own
/// component directory. `build` is the answering component's identity (see [`component_build`]).
fn ask_in(q: &wa_queue::Queue, op: seam::Op, args: &Value, wait_ms: u64, build: &str) -> Value {
    // A call that names `__job` CONTINUES a job it was already told about: the pending handle's `op`
    // carries the id, and `lua/core/codemode_pending.lua`'s query executor starts with `__wait_ms: 0`,
    // keeps the id, and asks about it with the call's remaining budget. There is no request to validate -
    // the id is the whole question - and the answer is the settled answer the first call would have given.
    // Both internal fields ride in the raw argument text and never in a tool's schema.
    if let Some(job) = args.get("__job").and_then(Value::as_u64) {
        return settle(q, op, job, wait_ms);
    }
    let verified = match request_of(op, args, build) {
        Ok(verified) => verified,
        Err(refusal) => return seam::refusal(op, &refusal.code, &refusal.detail),
    };
    let id = match enqueue(q, &verified, build) {
        Ok(id) => id,
        Err(answer) => return answer,
    };
    settle(q, op, id, wait_ms)
}

/// THE DOOR AS THE ENGINE SEES IT (plan section 20, step (b)). One question, by op name, answered from the settled job -
/// the same call a tool makes, made public so a service *proof* can ask the module something without going through Lua.
/// The grant is the component's own manifest and `wait_ms` is the shared bound (`serve::wait_ms`), so a proof cannot ask
/// for more than a served call may.
pub fn ask_op(op: &str, args: &Value, wait_ms: u64) -> Value {
    ask_text(op, args, wait_ms)
}

/// [`ask`] for an op named as data.
fn ask_text(op: &str, args: &Value, wait_ms: u64) -> Value {
    ask_text_in(&queue(), op, args, wait_ms, &component_build())
}

/// The registry through the queue: enqueue the word, wait, answer the component's document itself.
///
/// It is not an index question (`Request::validate` would refuse it `bad_op`), so it is forwarded as it
/// arrives and settled by its own wait - the same bound, the same poll, the same beat.
fn answer_registry(args: &Value) -> Value {
    component_absent_text(seam::registry_op())
        .unwrap_or_else(|| ask_registry_in(&queue(), args, &component_build()))
}

fn ask_registry_in(q: &wa_queue::Queue, args: &Value, build: &str) -> Value {
    let payload = serde_json::to_vec(args).unwrap_or_else(|_| br#"{"op":"ops"}"#.to_vec());
    let id = match q.enqueue(
        EnqueueRequest::new(seam::queue(), payload)
            .fresh_for(seam::fresh_ms())
            .max_attempts(seam::max_attempts())
            .dedupe(format!("{}|{build}", seam::registry_op()))
            .dedupe_in_flight(),
    ) {
        Ok(enqueued) => enqueued.id.0,
        Err(error) => return seam::refusal_text(seam::registry_op(), "queue_failed", one_line(&error.to_string())),
    };
    let deadline = Instant::now() + Duration::from_millis(crate::serve::wait_ms(args).max(1));
    loop {
        match q.job(JobId(id)) {
            Ok(Some(job)) => match job.state.as_str() {
                "done" => {
                    let Some(result) = job.result.as_deref() else {
                        return seam::refusal_text(seam::registry_op(), "answer_missing", "the registry settled without a document");
                    };
                    return match serde_json::from_slice::<Value>(result) {
                        Ok(document) => document,
                        Err(_) => seam::refusal_text(seam::registry_op(), "answer_unreadable", "the stored registry is not readable"),
                    };
                }
                "dead" | "expired" => {
                    let reason = job.last_error.unwrap_or_else(|| job.state.as_str().to_string());
                    return seam::refusal_text(seam::registry_op(), "failed", reason.chars().take(160).collect::<String>());
                }
                state => {
                    if Instant::now() >= deadline {
                        return seam::slow_text(seam::registry_op(), id, state);
                    }
                }
            },
            Ok(None) => return seam::refusal_text(seam::registry_op(), "job_lost", "the registry job is not in the queue any more"),
            Err(error) => return seam::refusal_text(seam::registry_op(), "queue_failed", one_line(&error.to_string())),
        }
        crate::serve::beat();
        std::thread::sleep(POLL);
    }
}

/// [`ask_text_in`] for a request that carries its own op (the generic row's path, driven by the tests).
fn ask_index_in(q: &wa_queue::Queue, args: &Value, wait_ms: u64, build: &str) -> Value {
    ask_class_in(q, args, "index", seam::Effect::ReadOnly, wait_ms, build)
}

/// [`ask_index_in`] against any generic door: the same three steps, gated by the door's effect class.
fn ask_class_in(q: &wa_queue::Queue, args: &Value, door: &str, want: seam::Effect, wait_ms: u64, build: &str) -> Value {
    match index_op(args) {
        Some(op) if op == seam::registry_op() => {
            if want != seam::Effect::ReadOnly {
                seam::refusal_text(
                    op,
                    "use_its_own_door",
                    format!("{op} is the registry: ask whatsapp_index, the row that declares what it does"),
                )
            } else {
                ask_registry_in(q, args, build)
            }
        }
        Some(op) => match seam::Op::parse(op) {
            Some(asked) if asked.effect() != want => seam::refusal_text(
                op,
                "use_its_own_door",
                format!("{op} is not what this door declares: ask whatsapp_{op}, the row that declares its effect"),
            ),
            _ => ask_text_in(q, op, args, wait_ms, build),
        },
        None => seam::refusal_text(door, "op_required", OP_REQUIRED),
    }
}

/// [`ask_in`] for an op named as data: validate, enqueue, wait - the same three steps, the same queue.
fn ask_text_in(q: &wa_queue::Queue, op: &str, args: &Value, wait_ms: u64, build: &str) -> Value {
    // The word arrives as data and the request builder takes the typed op (main's `request_of`), so the
    // door parses it once here: a word this seam does not carry is refused by name instead of being
    // forwarded as if it were one.
    let typed = match seam::Op::parse(op) {
        Some(typed) => typed,
        None => return seam::refusal_text(op, "bad_op", format!("`{op}` is not a whatsapp op")),
    };
    // A CONTINUATION READS ITS JOB (10/12). `codemode_pending.lua` continues a pending query with `__job = <id>`
    // and the remaining budget; `ask_in` honoured it, this door - which every `mcp_whatsapp_*` tool takes - did
    // not, and re-asked instead. Since a settled job releases its dedupe claim (23/11), a re-ask after the
    // component answered is a NEW job: measured on openclaw, jobs 675..698 were all answered by wa-whatsapp in
    // ~2 s and every caller still read `whatsapp_*_slow`, because each continuation queued the question again.
    if let Some(job) = args.get("__job").and_then(Value::as_u64) {
        return settle(q, typed, job, wait_ms);
    }
    let verified = match request_of(typed, args, build) {
        Ok(verified) => verified,
        Err(refusal) => return seam::refusal_text(op, &refusal.code, &refusal.detail),
    };
    let id = match enqueue(q, &verified, build) {
        Ok(id) => id,
        Err(answer) => return answer,
    };
    settle(q, verified.op, id, wait_ms)
}

fn enqueue(q: &wa_queue::Queue, verified: &seam::Verified, build: &str) -> Result<u64, Value> {
    let op = verified.op;
    let request = verified.request.clone();
    match q.enqueue(
        EnqueueRequest::new(seam::queue(), request)
            .fresh_for(seam::fresh_ms())
            .max_attempts(seam::max_attempts())
            // The build is part of the key (`seam::Verified::dedupe_key_in`), never the request alone.
            .dedupe(verified.dedupe.clone())
            // ...and the key stops answering the moment the job settles (dedupe_in_flight): a query
            // answers the state of the index now, so a settled answer handed to a later caller is a
            // silent cache. That is what three reads of one chat in a row did on 23/11: 15:40, 16:15,
            // 15:44, each a different job that had already run.
            .dedupe_in_flight(),
    ) {
        Ok(enqueued) => Ok(enqueued.id.0),
        Err(error) => Err(seam::refusal(op, "queue_failed", one_line(&error.to_string()))),
    }
}

/// Wait (bounded) for the job to settle, then turn it into the tool's answer.
///
/// A settled REFUSAL is answered at once, by its own word. Measured 13/11 on the account node itself
/// (`openclaw`, component built 01:10): a component that predates `contacts` refused the job `bad_op`,
/// the queue retried it and dead-lettered it, and this function answered
/// `whatsapp_contacts_failed state=dead` twenty seconds later - a permanent refusal dressed as a slow
/// query. Both halves are fixed: the component now SETTLES a payload it can never read with
/// [`seam::terminal_refusal`] (an answer, so no retry), and a dead job whose reason is permanent is
/// answered here with the seam's code (`whatsapp_contacts_bad_op`), so an older component on a node
/// still names its refusal instead of stalling.
fn settle(q: &wa_queue::Queue, op: seam::Op, id: u64, wait_ms: u64) -> Value {
    let deadline = Instant::now() + Duration::from_millis(wait_ms.max(1));
    loop {
        let job = match q.job(JobId(id)) {
            Ok(Some(job)) => job,
            Ok(None) => return seam::refusal(op, "job_lost", "the query job is not in the queue any more"),
            Err(error) => return seam::refusal(op, "queue_failed", one_line(&error.to_string())),
        };
        match job.state.as_str() {
            "done" => return with_job(settled_answer(op, &job), id),
            "dead" | "expired" => {
                let reason = job.last_error.unwrap_or_else(|| job.state.as_str().to_string());
                if let Some(code) = seam::permanent_code(&reason) {
                    let mut answer = refused(op, &code, &reason, None);
                    answer["state"] = Value::String(seam::state_word(job.state.as_str()).to_string());
                    return with_job(answer, id);
                }
                let mut answer = seam::refusal(op, "failed", reason.chars().take(160).collect::<String>());
                answer["state"] = Value::String(seam::state_word(job.state.as_str()).to_string());
                return with_job(answer, id);
            }
            state => {
                if Instant::now() >= deadline {
                    // Not an error: the component is working. The same call reads the same job.
                    return seam::slow(op, id, state);
                }
            }
        }
        crate::serve::beat();
        std::thread::sleep(POLL);
    }
}

/// The job that answered, in the answer itself.
///
/// `job` is the queue id, and it is what makes a FRESH answer distinguishable from a replayed one from
/// outside the process: two identical calls answered by one job id are one answer, and two calls answered
/// by two ids are two reads of the index. Before this field the difference was invisible - which is why the
/// reads that answered 15:40, 16:15 and 15:44 in a row could not be told apart from three honest ones by
/// anything but the numbers inside them, and why the cross-process row for that bug had nothing to assert.
/// The slow path already names the same id (it IS the handle `wait(op)` continues).
fn with_job(mut answer: Value, id: u64) -> Value {
    if let Value::Object(map) = &mut answer {
        map.insert("job".to_string(), Value::from(id));
    }
    answer
}

/// The tool's answer from a job the component settled.
///
/// It is its own function because it is the one place a settled answer becomes a tool answer, and the
/// tests measure it directly: since 23/11 a settled query job releases its dedupe claim, so `ask` never
/// reaches a done job by itself (a later identical question is a NEW job - that is the fix for the
/// reads that answered 15:40, 16:15 and 15:44 in a row). A refusal the component settled is answered by
/// its own word, never dressed as a slow query.
fn settled_answer(op: seam::Op, job: &wa_queue::Job) -> Value {
    let Some(result) = job.result.as_deref() else {
        return seam::refusal(op, "answer_missing", "the query settled without a result");
    };
    let value: Value = match serde_json::from_slice::<Value>(result) {
        Ok(value) => value,
        Err(_) => return seam::refusal(op, "answer_unreadable", "the stored answer is not readable"),
    };
    if value.get("ok") == Some(&Value::Bool(false)) {
        if let Some(code) = value.get("code").and_then(Value::as_str) {
            return refused(op, code, value.get("detail").and_then(Value::as_str).unwrap_or_default(), value.get("op").and_then(Value::as_str));
        }
    }
    value
}

/// The tool's answer for a refusal the component made: its own error word, and - when the code is
/// `bad_op`, the one disagreement a caller cannot fix by asking differently - the sentence that names
/// the skew. A component built before an op existed is the case this was measured on: the tool knows
/// the question, the installed component does not, and only an upgrade on that node can settle it.
fn refused(op: seam::Op, code: &str, detail: &str, asked_op: Option<&str>) -> Value {
    let mut answer = seam::refusal(op, code, detail);
    if let Some(asked) = asked_op.filter(|asked| !asked.is_empty() && *asked != op.as_str()) {
        answer["component_op"] = json!(asked);
    }
    if code == "bad_op" {
        answer["state"] = json!("refused");
        answer["note"] = json!(format!(
            "the installed {COMPONENT} component does not know this op: it was built before it existed. Upgrade the component on the node that holds the account (`wa services upgrade {COMPONENT}`); nothing is retried."
        ));
    }
    answer
}

// ---- download ----------------------------------------------------------------------------------

fn ask_download(args: &Value) -> Value {
    ask_download_in(&queue(), args, crate::serve::wait_ms(&args), &component_build())
}

fn ask_download_in(q: &wa_queue::Queue, args: &Value, wait_ms: u64, build: &str) -> Value {
    let op = seam::Op::Download;
    // A routed poll carries the original arguments; codemode keeps only the job id.
    // In-flight dedupe ends at settlement. Enqueuing here would hide the terminal
    // result and start another CDN fetch. Both paths must still verify the file below.
    let id = if let Some(handle) = args.get("__job") {
        let Some(id) = handle.as_u64().filter(|id| *id > 0) else {
            return seam::refusal(op, "invalid_request", "invalid download handle");
        };
        let job = match q.job(JobId(id)) {
            Ok(Some(job)) => job,
            Ok(None) => return seam::refusal(op, "job_lost", "the download job is no longer available"),
            Err(_) => return seam::refusal(op, "queue_failed", "cannot read the download job"),
        };
        let original = serde_json::from_slice::<Value>(&job.payload).unwrap_or(Value::Null);
        if job.queue != seam::queue() || original["op"] != op.as_str() {
            return seam::refusal(op, "job_mismatch", "not a download job");
        }
        if ["chat", "id", "max_bytes", "cached_only"].iter().any(|key| args.get(*key).is_some()) {
            let same = request_of(op, args, build).is_ok_and(|asked| asked.request == job.payload);
            if !same {
                return seam::refusal(op, "job_mismatch", "different download request");
            }
        }
        id
    } else {
        let verified = match request_of(op, args, build) {
            Ok(verified) => verified,
            Err(refusal) => return seam::refusal(op, &refusal.code, &refusal.detail),
        };
        match enqueue(q, &verified, build) {
            Ok(id) => id,
            Err(answer) => return answer,
        }
    };
    let answer = settle(q, seam::Op::Download, id, wait_ms);
    if answer["ok"] != Value::Bool(true) {
        return answer;
    }
    let manifest = match seam::Download::decode(&serde_json::to_vec(&answer).unwrap_or_default()) {
        Some(manifest) => manifest,
        None => return seam::refusal(seam::Op::Download, "answer_unreadable", "the download manifest is not readable"),
    };
    // THE COMPONENT MAY HAVE WRITTEN THE FILE ITSELF (`manifest.path`, the directory the node granted it).
    // A component's word is checked, not trusted: the path must be inside the directory THIS node owns,
    // and the size and digest are recomputed here. Only a manifest without a path - a node that granted
    // nothing - falls back to the chunks.
    if manifest.path.is_some() {
        return match verify_stored(&manifest) {
            Ok(answer) => answer,
            Err((code, detail)) => seam::refusal(seam::Op::Download, &code, &detail),
        };
    }
    match collect_in(q, id, &manifest) {
        Ok(bytes) => match store(&manifest, &bytes) {
            Ok(path) => json!({
                "ok": true,
                "op": "download",
                "chat": manifest.chat,
                "id": manifest.id,
                "kind": manifest.kind,
                "mime": manifest.mime,
                "filename": manifest.filename,
                "bytes": manifest.bytes,
                "sha256": manifest.sha256,
                "path": path,
                "note": "the bytes are in this node's component directory, in a bounded download folder",
            }),
            Err(refusal) => seam::refusal(seam::Op::Download, "write_failed", refusal),
        },
        Err((code, detail)) => seam::refusal(seam::Op::Download, code, detail),
    }
}

/// The answer for a file the COMPONENT wrote, verified against this node's own directory.
///
/// The component answers with the path it wrote (`/downloads/<name>` in its own world); what the tool
/// answers with is the host's path, after the host has checked three things itself: the file is inside the
/// directory this node owns (`DOWNLOAD_DIR`), its size is the size the manifest claims, and its sha256 is
/// the digest the message carries (`hash_mismatch` when either differs, the same words the chunk path
/// uses). Nothing about the file is taken on the component's word.
fn verify_stored(manifest: &seam::Download) -> Result<Value, (String, String)> {
    let guest = manifest.path.as_deref().unwrap_or_default();
    let dir = wa_host_support::paths::component_dir().join(DOWNLOAD_DIR);
    let leaf = std::path::Path::new(guest).file_name().and_then(|name| name.to_str()).unwrap_or_default();
    if leaf.is_empty() || leaf.starts_with('.') {
        return Err(("path_refused".to_string(), "the component named no usable file".to_string()));
    }
    let path = dir.join(leaf);
    // A symlink or a `..` in the middle would escape the directory the node owns; `canonicalize` answers
    // the real place, and it must still be the file in OUR directory.
    let real = path.canonicalize().map_err(|error| ("path_refused".to_string(), format!("the file is not readable where the component said: {error}")))?;
    let owned = dir.canonicalize().unwrap_or_else(|_| dir.clone());
    if !real.starts_with(&owned) {
        return Err(("path_refused".to_string(), "the file is outside this node's download directory".to_string()));
    }
    let bytes = std::fs::read(&real).map_err(|error| ("path_refused".to_string(), format!("the file is not readable: {error}")))?;
    if bytes.len() as u64 != manifest.bytes {
        return Err(("hash_mismatch".to_string(), format!("the file is {} bytes; the manifest says {}", bytes.len(), manifest.bytes)));
    }
    let digest = sha256_hex(&bytes);
    if !manifest.sha256.is_empty() && !manifest.sha256.eq_ignore_ascii_case(&digest) {
        return Err(("hash_mismatch".to_string(), "the file does not hash to the message's own digest".to_string()));
    }
    Ok(json!({
        "ok": true,
        "op": "download",
        "chat": manifest.chat,
        "id": manifest.id,
        "kind": manifest.kind,
        "mime": manifest.mime,
        "filename": manifest.filename,
        "bytes": bytes.len() as u64,
        "sha256": digest,
        "path": real.to_string_lossy(),
        "note": "the bytes are in this node's component directory, in a bounded download folder, and this tool checked the file against the message's own size and digest",
    }))
}

/// Collect the chunks of the **last** download attempt of this job.
///
/// Progress is append-only, so an attempt that failed after writing half a file leaves its chunks
/// behind; each attempt starts with a header naming the job ([`seam::download_header`]). The reader
/// takes the last header and the `manifest.chunks` entries that follow it - never a concatenation of
/// two half files - then checks the length and the hash before handing anything to disk.
fn collect_in(q: &wa_queue::Queue, id: u64, manifest: &seam::Download) -> Result<Vec<u8>, (&'static str, String)> {
    let entries = match q.progress_since(JobId(id), 0, 1024) {
        Ok(entries) => entries,
        Err(error) => return Err(("progress_unreadable", one_line(&error.to_string()))),
    };
    let start = entries
        .iter()
        .rposition(|entry| seam::download_header_job(&entry.bytes) == Some(id))
        .ok_or(("progress_missing", "the job carries no download header".to_string()))?;
    let wanted = manifest.chunks as usize;
    let chunks: Vec<&[u8]> = entries[start + 1..].iter().take(wanted).map(|entry| entry.bytes.as_slice()).collect();
    if chunks.len() != wanted {
        return Err((
            "progress_incomplete",
            format!("{} of {wanted} chunks are stored", chunks.len()),
        ));
    }
    let mut bytes = Vec::with_capacity(manifest.bytes as usize);
    for chunk in chunks {
        bytes.extend_from_slice(chunk);
    }
    if bytes.len() as u64 != manifest.bytes {
        return Err((
            "size_mismatch",
            format!("{} bytes stored, {} announced", bytes.len(), manifest.bytes),
        ));
    }
    if !manifest.sha256.is_empty() && !manifest.sha256.eq_ignore_ascii_case(&sha256_hex(&bytes)) {
        return Err(("hash_mismatch", "the decrypted bytes do not hash to the message's own digest".to_string()));
    }
    Ok(bytes)
}

/// Where the media lands: `<components>/wa-whatsapp.downloads/`, pruned to a bounded number of files
/// and a bounded number of bytes before the new file is written.
fn store(manifest: &seam::Download, bytes: &[u8]) -> Result<String, String> {
    let dir = wa_host_support::paths::component_dir().join(DOWNLOAD_DIR);
    std::fs::create_dir_all(&dir).map_err(|error| format!("download dir: {error}"))?;
    prune_dir(&dir, bytes.len() as u64);
    let path = dir.join(file_name(manifest));
    std::fs::write(&path, bytes).map_err(|error| format!("write: {error}"))?;
    Ok(path.to_string_lossy().into_owned())
}

/// A filename an operator can recognise and a filesystem cannot be hurt by: the message id, the
/// sender's own name for the file, and the extension its MIME type implies. No path separators, no
/// leading dot, nothing a filesystem refuses.
fn file_name(manifest: &seam::Download) -> String {
    let safe_id: String = manifest.id.chars().filter(char::is_ascii_alphanumeric).take(24).collect();
    let cleaned: String = manifest
        .filename
        .chars()
        .map(|ch| if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.') { ch } else { '_' })
        .take(80)
        .collect();
    // An extension is the short alphanumeric tail after the last dot; anything else is part of the
    // name, where a dot becomes an underscore (`..` is a path, not a name).
    let (stem, extension) = match cleaned.rsplit_once('.') {
        Some((stem, ext)) if !ext.is_empty() && ext.len() <= 5 && ext.chars().all(|ch| ch.is_ascii_alphanumeric()) => {
            (stem.to_string(), ext.to_ascii_lowercase())
        }
        _ => (cleaned.clone(), extension_for_mime(&manifest.mime).to_string()),
    };
    let stem: String = stem.trim_matches(|ch| ch == '.' || ch == '_').chars().map(|ch| if ch == '.' { '_' } else { ch }).take(60).collect();
    let stem = if stem.is_empty() { "media".to_string() } else { stem };
    let safe_id = if safe_id.is_empty() { "media".to_string() } else { safe_id };
    format!("{safe_id}-{stem}.{extension}")
}

fn extension_for_mime(mime: &str) -> &'static str {
    match mime.split(';').next().unwrap_or("").trim() {
        "image/jpeg" => "jpg",
        "image/png" => "png",
        "image/webp" => "webp",
        "image/gif" => "gif",
        "video/mp4" => "mp4",
        "video/3gpp" => "3gp",
        "audio/ogg" => "ogg",
        "audio/mpeg" => "mp3",
        "audio/mp4" => "m4a",
        "application/pdf" => "pdf",
        _ => "bin",
    }
}

/// Keep the download directory bounded: the oldest files go first, by modification time, until the
/// directory (with the file about to be written counted in) is inside both bounds.
fn prune_dir(dir: &Path, incoming: u64) {
    prune_to(dir, incoming, DOWNLOAD_KEEP_FILES, DOWNLOAD_KEEP_BYTES)
}

/// The bounds as arguments, so a test can measure the rule with five small files instead of 64 MiB.
fn prune_to(dir: &Path, incoming: u64, keep_files: usize, keep_bytes: u64) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut files: Vec<(std::time::SystemTime, u64, PathBuf)> = entries
        .flatten()
        .filter_map(|entry| {
            let meta = entry.metadata().ok()?;
            if !meta.is_file() {
                return None;
            }
            Some((meta.modified().unwrap_or(std::time::UNIX_EPOCH), meta.len(), entry.path()))
        })
        .collect();
    files.sort_by_key(|(time, _, _)| *time);
    let mut count = files.len() + 1;
    let mut total: u64 = files.iter().map(|(_, size, _)| *size).sum::<u64>().saturating_add(incoming);
    while (count > keep_files || total > keep_bytes) && !files.is_empty() {
        let (_, size, path) = files.remove(0);
        // A file that refuses to go is counted as if it were gone rather than looping on it: the next
        // call tries again, and the answer says what was written, not what was not cleaned.
        total = total.saturating_sub(size);
        count = count.saturating_sub(1);
        let _ = std::fs::remove_file(path);
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    use ring::digest::{digest, SHA256};
    digest(&SHA256, bytes).as_ref().iter().map(|byte| format!("{byte:02x}")).collect()
}

/// One bounded line: a reason is a log field and an answer, not a place a multi-line error can break
/// the line it lands in.
fn one_line(text: &str) -> String {
    text.chars().map(|ch| if ch.is_control() { ' ' } else { ch }).take(160).collect()
}

#[cfg(test)]
mod tests;
