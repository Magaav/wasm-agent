//! WHATSAPP QUERY ROUTING - the node's half, and only that (Victor, 10/12: "everything from whatsapp must be one
//! component, not two owners").
//!
//! WHY THIS FILE CHANGED. The query rules - which ops exist, what makes a request valid, how its fields are
//! normalised, what a refusal and an answer say - live in ONE place: the `wa-whatsapp` component and its `index`
//! crate. Its query worker decodes and validates every payload itself (`guest.rs`: `Request::decode` ->
//! `validate`, a refusal settled as an answer with its own code). Until 10/12 this module ALSO asked a second
//! component, `whatsapp-index` - the same crate shipped again as an MCP tool - to check each request before it was
//! queued. That copy was not in components.lock, so no deploy installed it: on openclaw, the node that owns the
//! account, it was absent, and every search, read and contacts call answered `whatsapp_*_component_absent` while
//! `wa-whatsapp` itself was running and would have answered. Two owners of one rule, and the second one broke it.
//!
//! WHAT STAYS HERE: routing facts only. The op names and their effect class (which door may carry an op), the
//! queue a question goes on, how many attempts and how fresh a job may be, the wire header of a download's
//! progress stream, and the node's own words for what only the node can see: an argument list that is not
//! JSON, a worker that is not running, a job still in flight, a job the queue lost. A request is forwarded the
//! way the caller wrote it (minus empty fields); validity, normalisation, time forms and refusal reasons are the
//! component's, and a refusal comes back as its answer (`whatsapp_<op>_<code>`, worded by [`refusal_text`]).
//!
//! The op table and the download header mirror the component's; `whatsapp_route/tests.rs` compares both with the
//! contract crate (a dev-dependency), so a drift fails a test before it fails a call.
use serde_json::{json, Value};

/// The component that answers every WhatsApp question: the one whose running state decides whether a question
/// can be asked on this node at all.
pub(crate) const COMPONENT: &str = "wa-whatsapp";

/// The ops a caller may name, and the effect each has.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Op {
    Search,
    Read,
    Message,
    Reactions,
    Media,
    Download,
    Backfill,
    Contacts,
}

impl Op {
    pub(crate) const ALL: [Op; 8] = [
        Op::Search, Op::Read, Op::Message, Op::Reactions, Op::Media, Op::Download, Op::Backfill, Op::Contacts,
    ];

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Op::Search => "search",
            Op::Read => "read",
            Op::Message => "message",
            Op::Reactions => "reactions",
            Op::Media => "media",
            Op::Download => "download",
            Op::Backfill => "backfill",
            Op::Contacts => "contacts",
        }
    }

    pub(crate) fn parse(text: &str) -> Option<Op> {
        Op::ALL.iter().copied().find(|op| op.as_str() == text.trim())
    }

    /// The op's own name as a tool (`whatsapp_<op>`); a door prefixes it with its own namespace where it needs to.
    pub(crate) fn tool(self) -> &'static str {
        match self {
            Op::Search => "whatsapp_search",
            Op::Read => "whatsapp_read",
            Op::Message => "whatsapp_message",
            Op::Reactions => "whatsapp_reactions",
            Op::Media => "whatsapp_media",
            Op::Download => "whatsapp_download",
            Op::Backfill => "whatsapp_backfill",
            Op::Contacts => "whatsapp_contacts",
        }
    }

    /// What the op does to the world: which door may carry it. 28/11 got this wrong once (`backfill` asks the
    /// phone - a NETWORK op - and was called read-only); `whatsapp_route/tests.rs` holds it to the contract.
    pub(crate) fn effect(self) -> Effect {
        match self {
            Op::Search | Op::Read | Op::Message | Op::Reactions | Op::Media | Op::Contacts => Effect::ReadOnly,
            Op::Backfill => Effect::Network,
            Op::Download => Effect::WritesFiles,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Effect {
    ReadOnly,
    WritesFiles,
    Network,
}

/// A refusal: a code and its words. Only the node's own routing refusals are made here; the component's come
/// back as answers.
#[derive(Clone, Debug)]
pub(crate) struct Refusal {
    pub code: String,
    pub detail: String,
}

impl Refusal {
    pub(crate) fn new(code: &'static str, detail: impl AsRef<str>) -> Refusal {
        Refusal { code: code.to_string(), detail: detail.as_ref().chars().take(160).collect() }
    }
}

/// A request on its way to the component: the op (to pick the door and word the answer), the exact bytes the
/// queue carries, and the dedupe key for this build. Nothing here judges the request; the component does.
#[derive(Clone, Debug)]
pub(crate) struct Verified {
    pub op: Op,
    pub request: Vec<u8>,
    pub dedupe: String,
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// The word a caller reads when this node runs no worker for the question.
pub(crate) fn absent(op: Op) -> Value {
    json!({"ok": false, "error": "whatsapp_component_absent", "effect": "none",
        "detail": format!("this node runs no {} component, so it cannot answer {}", COMPONENT, op.as_str())})
}

/// Route one request: name its op, keep its fields as written (empty ones dropped), and key it.
///
/// The only refusal here is an op this node cannot route (no door would carry it). Everything else - a bad
/// chat, a time in no known form, a bound exceeded, an op's field on the wrong op - is the component's to refuse,
/// and it does, as an answer. The dedupe key is the payload itself plus the answering build, so a caller that asks
/// again after a slow answer reads the same job, and a job an older build enqueued never answers a newer caller.
pub(crate) fn validate(request: Value, build: &str) -> Result<Verified, Refusal> {
    let op_text = request.get("op").and_then(Value::as_str).unwrap_or("").to_string();
    let op = Op::parse(&op_text).ok_or_else(|| Refusal::new("bad_op", format!("{op_text:?} is not a WhatsApp question this node routes")))?;
    let payload = match request {
        Value::Object(map) => Value::Object(map.into_iter().filter(|(_, value)| !value.is_null()).collect()),
        other => other,
    };
    let bytes = serde_json::to_vec(&payload).unwrap_or_default();
    let mut hasher = ring::digest::Context::new(&ring::digest::SHA256);
    hasher.update(&bytes);
    hasher.update(b"|");
    hasher.update(build.as_bytes());
    let dedupe = hex(hasher.finish().as_ref());
    Ok(Verified { op, request: bytes, dedupe })
}

/// The envelope one op's body is delivered in: the component's answer, marked ok and named by its op.
pub(crate) fn answer(op: Op, body: Value) -> Value {
    let mut answer = match body {
        Value::Object(map) => Value::Object(map),
        other => json!({"value": other}),
    };
    answer["ok"] = Value::Bool(true);
    answer["op"] = Value::String(op.as_str().to_string());
    answer
}

/// The envelope a refusal makes, by typed op.
pub(crate) fn refusal(op: Op, code: &str, detail: impl AsRef<str>) -> Value {
    refusal_text(op.as_str(), code, detail)
}

/// The same envelope for a door that names its op as text: the tool's error is `whatsapp_<op>_<code>`.
pub(crate) fn refusal_text(op: &str, code: &str, detail: impl AsRef<str>) -> Value {
    json!({
        "ok": false,
        "op": op,
        "error": format!("whatsapp_{op}_{code}"),
        "detail": detail.as_ref().chars().take(160).collect::<String>(),
        "effect": "none",
    })
}

/// One word for a queue state (the queue says `ready`; a caller reads `queued`).
pub(crate) fn state_word(state: &str) -> String {
    match state {
        "ready" => "queued".to_string(),
        other => other.to_string(),
    }
}

/// The node's routing constants. Kept as one document for the callers that read them by name.
pub(crate) fn constant(name: &str) -> Value {
    match name {
        "queue" => json!(QUEUE),
        "registry_op" => json!(REGISTRY_OP),
        "max_attempts" => json!(MAX_ATTEMPTS),
        "fresh_ms" => json!(FRESH_MS),
        _ => Value::Null,
    }
}

/// The code a settled-but-unanswered job names, when its failure is permanent. The component stores a failed
/// attempt's reason with its own verdict as a prefix (`permanent:<code> ...` or `retry:<reason>`), so the node
/// reads the verdict instead of keeping a second list of which codes are retryable.
pub(crate) fn permanent_code(reason: &str) -> Option<String> {
    let reason = reason.trim();
    if reason.starts_with("retry:") {
        return None;
    }
    let bare = reason.strip_prefix("permanent:").unwrap_or(reason).trim();
    let code = bare.split([':', ' ']).next().unwrap_or(bare);
    (!code.is_empty()).then(|| code.to_string())
}

/// One typed op's answer while its job is still running.
pub(crate) fn slow(op: Op, id: u64, state: &str) -> Value {
    slow_text(op.as_str(), id, state)
}

/// The answer a caller gets while a job is still running: its id, so the same call reads the same job.
pub(crate) fn slow_text(op: &str, id: u64, state: &str) -> Value {
    json!({
        "ok": false,
        "op": op,
        "error": format!("whatsapp_{op}_slow"),
        "id": id,
        "state": state_word(state),
        "retry": true,
        "detail": "the wa-whatsapp component has not answered yet; the same call reads the same job",
        "effect": "none",
    })
}

/// The first chunk of a download's progress stream: this magic, then the job id as 8 little-endian bytes
/// (`DOWNLOAD_MAGIC` in the component's crate; the test beside this file holds the two equal).
pub(crate) const DOWNLOAD_MAGIC: &[u8; 8] = b"WA-DL1\0\0";

/// The job id a download progress chunk names, or nothing when the chunk is not one.
pub(crate) fn download_header_job(chunk: &[u8]) -> Option<u64> {
    if chunk.len() != DOWNLOAD_MAGIC.len() + 8 || !chunk.starts_with(DOWNLOAD_MAGIC) {
        return None;
    }
    let mut id = [0u8; 8];
    id.copy_from_slice(&chunk[DOWNLOAD_MAGIC.len()..]);
    Some(u64::from_le_bytes(id))
}

/// A downloadable file as the component described it. The host reads it to check the file it was handed, and
/// decides nothing about it.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct Download {
    #[serde(default)] pub chat: String,
    #[serde(default)] pub id: String,
    #[serde(default)] pub kind: String,
    #[serde(default)] pub mime: String,
    #[serde(default)] pub filename: String,
    #[serde(default)] pub sha256: String,
    #[serde(default)] pub bytes: u64,
    #[serde(default)] pub chunks: u32,
    #[serde(default)] pub path: Option<String>,
}

impl Download {
    pub(crate) fn decode(bytes: &[u8]) -> Option<Download> {
        serde_json::from_slice(bytes).ok()
    }
}

const QUEUE: &str = "whatsapp.query";
const REGISTRY_OP: &str = "ops";
const MAX_ATTEMPTS: u32 = 2;
const FRESH_MS: i64 = 60_000;

/// The queue a question is enqueued on, and the op that answers "what can I ask".
pub(crate) fn queue() -> &'static str { QUEUE }
pub(crate) fn registry_op() -> &'static str { REGISTRY_OP }

/// The numbers a job is enqueued with.
pub(crate) fn max_attempts() -> u32 { MAX_ATTEMPTS }
pub(crate) fn fresh_ms() -> i64 { FRESH_MS }

/// Kept for the callers that spell a value as hex (the tests and the download path).
pub(crate) fn hex_of(bytes: &[u8]) -> String {
    hex(bytes)
}

#[cfg(test)]
mod tests;
