//! The WhatsApp message index's seam: one query somebody asked for, and the answer it came back with.
//!
//! Every message the linked device receives is recorded by the `wa-whatsapp` component in its own kv
//! namespace (record, secondary keys, token index), and a query is a **job** on the shared durable
//! queue (`wa:queue`, queue name [`QUEUE`]) - the same architecture the explicit send already uses
//! (`rust/wa-whatsapp-outbox`): not a side channel, not a host call into somebody else's state.
//!
//! ```text
//! tool whatsapp_search {q, chat?, kind?, from?, since?, until?, limit}
//!   -> validate the request here, enqueue `whatsapp.query` (dedupe = the request + the answering build)
//! component wa-whatsapp (granted queue worker on `whatsapp.query`)
//!   -> read the index in its own kv, settle done(answer) | fail(reason)
//! tool answer <- the job's result (bounded, text-carrying, never logged)
//! ```
//!
//! This crate is the part both ends must agree on, and it is deliberately small:
//!
//! * [`Request`] - the five operations the agent may ask for ([`Op`]), the bounds on each argument,
//!   and the dedupe key: a repeated identical query is *the same job* **within one component build**
//!   ([`Verified::dedupe_key_in`]), so a caller that retried after a timeout reads the answer the
//!   first call already produced, and a job that died on an older build is not replayed forever.
//! * [`refusal`]/[`answer`] - the shape of both answers, so a tool answer and a documented answer
//!   cannot drift.
//! * [`bound`] - the result is carried in a queue job, and a job's result has a hard size (`wa:queue`
//!   refuses more than 64 KiB rather than truncating it). Trailing items are dropped *here*, visibly
//!   (`truncated: true`), so a big answer is a smaller answer and never a failed one.
//! * [`Download`] - the manifest a `whatsapp_download` job settles with. The decrypted bytes travel
//!   as the job's progress chunks (the queue's bounded byte stream), never in the result: a video
//!   must not become a kv record.
//! * [`BackfillChat`]/[`backfill_answer`] - the sixth question: "go back further in this chat". The
//!   component answers with what it asked the phone for (chat, anchor, count), never with the
//!   messages themselves - they arrive later, through the protocol, and are indexed by the same code
//!   that indexes live traffic.
//!
//! Nothing here logs and nothing here reads a message: the answer carries text because a search
//! result is text, and the component's log carries ids, kinds and counts.
//!
//! Two things here are not about the wire at all, and are shared for the same reason: the index's
//! [key layout](keys) and its [fold and tokens](text). The node cuts a month out of the index into
//! an archive and restores it later, and it must produce exactly the keys and tokens the component
//! produced when the messages arrived.
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// The index's key layout (`ix/m/…`, `ix/all/…`, `ix/w/…`) and the facts one record's keys follow from.
///
/// It is here, and not only in the component, because the node cuts a month out of the index and puts
/// it back: a second copy of the layout is a cut that misses a key and a restore that writes a month
/// nobody can search (`docs/WHATSAPP-ARCHIVE.md`).
pub mod keys;
/// The fold, the tokenizer and the fields a message is searched by - one definition for both writers
/// of the token index, so a restored month is found by exactly what a live one is found by.
pub mod text;
/// The calendar the archive and an answer share: `YYYY-MM`, UTC, half-open ranges.
pub mod month;

pub use text::{emoticons_to_emoji, fold, name_key, name_words, tokenize, tokens, words_found, Searchable, EMOTICONS, MAX_TOKENS};

/// The queue every query travels on (`docs/SERVICE-COMPONENTS.md`).
pub const QUEUE: &str = "whatsapp.query";

/// The one word that is not an op: `{"op":"ops"}` asks the component for its registry (the op set and
/// its effect classes, `ready-whatsapp-world.md`, package `wa:whatsapp@0.2.0`). It travels on the same
/// queue as every question and is answered by the same worker, so a caller learns what this build can do
/// without a second channel.
pub const REGISTRY_OP: &str = "ops";

/// A query nobody picked up within this window is answered "too old" instead of answered late: the
/// index is a snapshot, and an answer produced ten minutes after the question is a different answer.
pub const FRESH_MS: i64 = 120_000;

/// Attempts before a retryable query failure is final. A read of a local store either works or is
/// broken; two attempts cover a restarting component.
pub const MAX_ATTEMPTS: u32 = 2;

/// How long the node waits for the component to settle before answering "still running, here is the
/// job id". Bounded because the caller is a Lua tool call on the node's own thread: a search is a
/// local scan, and a node that blocks longer than this to answer "what did they say" is a node that
/// stopped serving everything else.
// No wait constant here: a tool answer obeys crate::serve::tool_wait_ms in wa-capabilities, and the
// shared number lives in lua/core/codemode_pending.lua. See whatsapp-read-slow-is-not-an-error.

/// Largest media one `whatsapp_download` may hand back. The bytes ride the job's progress stream,
/// which `wa:queue` bounds at 1 MiB of chunks; 512 KiB of plaintext stays inside that with room for
/// the manifest, and a photo, a voice note or a one-page document fits. A video does not: the answer
/// says `download_too_large` with the size instead of pretending.
pub const MAX_DOWNLOAD_BYTES: u64 = 512 * 1024;

/// Largest media this node will KEEP, which is a different question from what it can hand back through a
/// queue. The component writes the decrypted file into the directory the node grants it
/// (`/downloads`, `rust/wa-kernel-runtime/src/services.rs`) and answers with the path, so a 4.3 MB video
/// or a 40 MB one is a download and not `download_too_large`. The number matches the host's own
/// retention bound (`DOWNLOAD_KEEP_BYTES`, 64 MB): media bigger than what the directory will keep could
/// not survive the prune that runs before the write.
pub const MAX_STORED_BYTES: u64 = 64 * 1024 * 1024;

/// Largest answer the component will settle with. `wa:queue`'s own cap is 64 KiB; the margin is the
/// job record around the result.
pub const MAX_RESULT_BYTES: usize = 56 * 1024;

/// Longest text a hit or a message carries in an answer. The full text stays in the index; an answer
/// is a pointer to it (`chat` + `id`), not a transcript dump.
pub const MAX_TEXT_CHARS: usize = 280;

/// The cap a caller gets when it asks for the whole text (`text: "full"`, whatsapp-read-slow-is-not-an-error
/// item 3). An audio's transcript and an image's OCR text are the two things a snippet cannot answer: a
/// model that receives 280 characters has to make a second call (`whatsapp_media`) to read the rest, which
/// is a round for a fact the index already holds. The answer always STATES which cap it used
/// (`text_cap`), so a cut is never mistaken for the whole of it.
pub const MAX_FULL_CHARS: usize = 64_000;

/// Most mentions, reactions or poll options one answer lists.
pub const MAX_LISTED: usize = 16;

pub const SEARCH_DEFAULT: u32 = 20;
pub const SEARCH_MAX: u32 = 50;
pub const READ_DEFAULT: u32 = 30;
pub const READ_MAX: u32 = 100;

const MAX_Q_CHARS: usize = 200;
const MAX_ID_CHARS: usize = 128;

/// The kinds the index distinguishes. `voice` is a push-to-talk audio (`audio` is a music file);
/// `edit` and `delete` are the events a source mutation produces, indexed as events.
pub const KINDS: [&str; 14] = [
    "text",
    "image",
    "video",
    "audio",
    "voice",
    "document",
    "sticker",
    "location",
    "contact",
    "poll",
    "reaction",
    "edit",
    "delete",
    "other",
];

/// Longest "name" a caller may type where a chat is expected (`whatsapp_read("Laura")`).
///
/// A name is not an identity: it is what the index *observed* (a push name, a group subject when one
/// was fetched, or the digits of a JID). The resolution below answers candidates and never picks one
/// on its own when more than one chat matches.
pub const MAX_NAME_CHARS: usize = 80;

/// Most candidate chats one `contacts` answer lists. A name that matches more than this is not a
/// question the index can answer better by listing more: the answer says `truncated: true`.
pub const CONTACTS_MAX: u32 = 20;

/// How far back one `whatsapp_backfill` reaches when the caller does not say.
pub const BACKFILL_DEFAULT: u32 = 50;
/// Most messages one `whatsapp_backfill` asks the primary phone for, per chat.
pub const BACKFILL_MAX: u32 = 500;
/// Most chats one `whatsapp_backfill` without a `chat` may cover: a request per chat is a message to
/// the phone, and a caller that names no chat is asking for "the ones I talk in", not for all of them.
pub const BACKFILL_MAX_CHATS: usize = 20;

/// What a question can do to the world outside this process, in the three classes the host's capability
/// inventory promises ([`Op::effect`]). `ReadOnly` asks the index; `Network` asks the primary phone;
/// `WritesFiles` writes a decrypted file into the node's bounded directory.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Effect {
    ReadOnly,
    Network,
    WritesFiles,
}

/// The seven questions the agent may ask about the index.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Op {
    /// `whatsapp_search {q, chat?, kind?, from?, since?, until?, limit}` - full-text over records.
    Search,
    /// `whatsapp_read {chat, before?, limit}` - one thread, newest first, reactions folded on.
    Read,
    /// `whatsapp_message {chat, id}` - one exact message by id, with its full stored text.
    ///
    /// It exists because a `read` answer carries a 280-character snippet: an exact reply source and
    /// the echo of a just-sent message must be compared to the bytes the index stored, not to a
    /// preview (`docs/SERVICE-COMPONENTS.md`, the operator send).
    Message,
    /// `whatsapp_reactions {chat, id}` - who reacted to one message, with which emoji.
    Reactions,
    /// `whatsapp_media {chat, id}` - the metadata of one message's media, never the bytes.
    Media,
    /// `whatsapp_download {chat, id}` - decrypt the media to a bounded host directory.
    Download,
    /// `whatsapp_backfill {chat?, count}` - ask the primary phone for messages *older* than what the
    /// index already holds, so a search covers the account's past and not only the live stream.
    Backfill,
    /// `whatsapp_contacts {q?}` - which chats the index knows, by the name it observed, so a caller
    /// that was told "Laura" can find out which Laura (2026-11-11: a model asked to send a message to
    /// a person by name had no way to turn the name into a chat, and guessed numbers instead).
    Contacts,
}

impl Op {
    /// Every question this seam can carry, in the order the docs list them.
    ///
    /// It exists so a new op cannot be half-added. Three things enumerate it instead of repeating the
    /// list: the `bad_op` sentence below, the host's capability contract test (every op has a
    /// `host.whatsapp_<op>`), and the component's coverage test (every op is dispatched). Measured
    /// 13/11 on the account node itself: `contacts` reached a component built before it existed, was
    /// refused `bad_op`, retried, dead-lettered, and the tool answered `whatsapp_contacts_failed
    /// state=dead` twenty seconds later - a disagreement no test could see.
    pub const ALL: [Op; 8] = [
        Op::Search,
        Op::Read,
        Op::Message,
        Op::Reactions,
        Op::Media,
        Op::Download,
        Op::Backfill,
        Op::Contacts,
    ];

    /// What this question does to the world outside the process - the class the host's capability row
    /// declares. It is a property of the QUESTION, not of the door that carries it: `whatsapp_index` is
    /// one ReadOnly row, and a sandbox that joined it as a read must not be able to reach `backfill` and
    /// ask the primary phone (measured 25/11 on avell: it could, and did).
    pub fn effect(self) -> Effect {
        match self {
            Op::Search | Op::Read | Op::Message | Op::Reactions | Op::Media | Op::Contacts => Effect::ReadOnly,
            Op::Backfill => Effect::Network,
            Op::Download => Effect::WritesFiles,
        }
    }

    pub fn as_str(self) -> &'static str {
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

    pub fn parse(text: &str) -> Option<Op> {
        match text {
            "search" => Some(Op::Search),
            "read" => Some(Op::Read),
            "message" => Some(Op::Message),
            "reactions" => Some(Op::Reactions),
            "media" => Some(Op::Media),
            "download" => Some(Op::Download),
            "backfill" => Some(Op::Backfill),
            "contacts" => Some(Op::Contacts),
            _ => None,
        }
    }

    /// The tool that asks this question: the name in the catalogue, in the refusal and in the log.
    pub fn tool(self) -> &'static str {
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

    pub fn parse_tool(name: &str) -> Option<Op> {
        match name {
            "whatsapp_search" => Some(Op::Search),
            "whatsapp_read" => Some(Op::Read),
            "whatsapp_message" => Some(Op::Message),
            "whatsapp_reactions" => Some(Op::Reactions),
            "whatsapp_media" => Some(Op::Media),
            "whatsapp_download" => Some(Op::Download),
            "whatsapp_backfill" => Some(Op::Backfill),
            "whatsapp_contacts" => Some(Op::Contacts),
            _ => None,
        }
    }
}

/// One refusal: a stable `code` (the tool answer is `whatsapp_<op>_<code>`) and one bounded line of
/// detail that never carries message text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refusal {
    pub code: &'static str,
    pub detail: String,
}

impl Refusal {
    pub fn new(code: &'static str, detail: impl Into<String>) -> Refusal {
        Refusal { code, detail: detail.into().chars().take(160).collect() }
    }

    /// The stable error word for `op`: what the tool answer, the log line and the test all name.
    pub fn error(&self, op: Op) -> String {
        format!("{}_{}", op.tool(), self.code)
    }
}

/// The order a search answers in.
///
/// Two, not three: a search ranks by how well it matched (what a person means by searching) or by when
/// the message was sent (what a person means by "what is new"). The answer always SAYS which one it
/// used, because a list read in the wrong order is a wrong conclusion (23/11).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Order {
    /// Best match first (the default when a query has terms and no chat narrows it).
    Relevance,
    /// Newest message first (the default for a chat-scoped search and for a search with no terms).
    Newest,
}

impl Order {
    pub fn as_str(self) -> &'static str {
        match self {
            Order::Relevance => "relevance",
            Order::Newest => "newest",
        }
    }

    pub fn parse(text: &str) -> Option<Order> {
        match text.trim().to_ascii_lowercase().as_str() {
            "relevance" => Some(Order::Relevance),
            "newest" => Some(Order::Newest),
            _ => None,
        }
    }
}

/// Options shared by the list operations. The host only forwards these; this
/// component validates them before a scan or a projection can take place.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ListOptions {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub direction: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub has: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kinds: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub view: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fields: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group_by: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}

impl ListOptions {
    pub fn count_only(&self) -> bool {
        self.view.as_deref() == Some("count") || self.group_by.is_some()
    }

    fn validate(&self, op: Op, kind: Option<&str>, before: Option<&str>) -> Result<(), Refusal> {
        let messages = matches!(op, Op::Read | Op::Search);
        if !messages && op != Op::Contacts && self != &Self::default() {
            return Err(Refusal::new("bad_view", "list options require read, search or contacts"));
        }
        if !messages && (self.direction.is_some() || self.has.is_some() || self.kinds.is_some() || self.group_by.is_some()) {
            return Err(Refusal::new("bad_filter", "message filters require read or search"));
        }
        if !matches!(self.direction.as_deref(), None | Some("incoming" | "outgoing" | "any")) {
            return Err(Refusal::new("bad_direction", "direction must be incoming, outgoing or any"));
        }
        if self.has.as_ref().is_some_and(|h| h.len() != 1 || h[0] != "media") {
            return Err(Refusal::new("bad_has", "has must be [\"media\"]"));
        }
        if let Some(kinds) = &self.kinds {
            if kind.is_some() || kinds.is_empty() || kinds.len() > KINDS.len() || kinds.iter().any(|k| !KINDS.contains(&k.as_str())) {
                return Err(Refusal::new("bad_kind", "pass kind or a non-empty list of message kinds, not both"));
            }
        }
        if !matches!(self.view.as_deref(), None | Some("count" | "compact" | "full")) {
            return Err(Refusal::new("bad_view", "view must be count, compact or full"));
        }
        if self.group_by.as_ref().is_some_and(|s| s != "kind") {
            return Err(Refusal::new("bad_group_by", "group_by must be kind"));
        }
        if self.count_only() && (self.fields.is_some() || self.cursor.is_some() || before.is_some()) {
            return Err(Refusal::new("bad_view", "a count or grouping has no rows: omit fields, cursor and before"));
        }
        if let Some(fields) = &self.fields {
            let allowed: &[&str] = match op {
                Op::Contacts => &["chat", "name", "type", "confidence", "matched", "matched_source", "messages", "last_at", "at_local", "at_iso"],
                _ => &["id", "chat", "at", "at_local", "at_iso", "kind", "from", "direction", "own", "text", "media", "filename", "size", "mime", "edited", "deleted", "reply_to"],
            };
            if fields.is_empty() || fields.len() > 24 || fields.iter().any(|field| {
                !allowed.contains(&field.as_str()) && !matches!((op, field.as_str()),
                    (Op::Read, "reactions") | (Op::Search, "score" | "chat_name" | "chat_newest_ts"))
            }) {
                return Err(Refusal::new("bad_fields", "fields must be a non-empty list of public result fields for this operation"));
            }
        }
        if let Some(cursor) = &self.cursor {
            if before.is_some() || cursor.is_empty() || cursor.len() > 1024 || cursor.chars().any(char::is_control) {
                return Err(Refusal::new("bad_cursor", "pass only cursor from the previous page"));
            }
        }
        Ok(())
    }
}

/// One query as it travels in the job payload.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Request {
    #[serde(flatten)]
    pub list: ListOptions,
    pub op: String,
    pub q: Option<String>,
    pub chat: Option<String>,
    pub id: Option<String>,
    pub kind: Option<String>,
    pub from: Option<String>,
    /// Unix milliseconds (a seconds epoch is accepted and converted: a model writing `1760000000`
    /// means the same instant as `1760000000000`; a plain date `YYYY-MM-DD` is that day's UTC
    /// midnight - see [`TIME_FORMS`]).
    #[serde(default, deserialize_with = "time_value")]
    pub since: Option<i64>,
    #[serde(default, deserialize_with = "time_value")]
    pub until: Option<i64>,
    /// A message id or an epoch; `read` returns what is *older* than it.
    pub before: Option<String>,
    /// The count this op takes: a page size for `search`/`read` and the messages-per-chat the tool
    /// calls `count` for `backfill`. One field, because a request carries one count and adding a
    /// second one to the wire shape would break every producer that builds a `Request` literally.
    pub limit: Option<u32>,
    /// `download` only: how many plaintext bytes the caller will accept.
    pub max_bytes: Option<u64>,
    /// Download only from the verified intake cache; never fetch from the CDN.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub cached_only: bool,
    /// `search` only: `relevance` (best match first) or `newest` (newest message first). Absent is the
    /// default the op decides: a search of one chat, or one with no query terms, answers newest first
    /// (23/11: a search of old audios answered them by relevance, and a reader took the list for the
    /// tail of the conversation).
    pub order: Option<String>,
    /// `read`/`message` only: `snippet` (the default, [`MAX_TEXT_CHARS`]) or `full` ([`MAX_FULL_CHARS`]).
    /// Anything else is refused by name rather than quietly answered with a snippet.
    pub text: Option<String>,
    /// `names: true` asks for each chat's name history (WhatsApp names item 6). Off by default: the lean answer.
    pub names: Option<bool>,
}

/// A request that passed every check, with the bounds already applied.
#[derive(Clone, Debug, PartialEq)]
pub struct Verified {
    pub list: ListOptions,
    pub op: Op,
    pub q: Option<String>,
    /// The exact JID, once `parse_chat` accepted it. A STRING and not `wa_whatsapp_outbox::Chat` (28/11):
    /// the value is only ever used as its JID spelling, and naming the outbox type here kept that crate
    /// linked into the host for a type alone - it is about to become a component.
    pub chat: Option<String>,
    /// The chat as the caller named it when it was **not** an exact JID: a name to resolve against the
    /// index (`read` only). Exactly one of `chat`/`chat_name` can be set, never both: a caller that
    /// typed a JID gets that chat, and a caller that typed a name gets an answer about which chat it
    /// is - the index never silently prefers one reading of the same string.
    pub chat_name: Option<String>,
    pub id: Option<String>,
    pub kind: Option<String>,
    /// The sender's exact JID, same rule as [`Verified::chat`].
    pub from: Option<String>,
    /// The sender as the caller NAMED them (`search` only): a person's name, matched against the people the
    /// index knows and the name a member writes on their own messages. Exactly one of `from`/`from_name`.
    pub from_name: Option<String>,
    pub since: Option<i64>,
    pub until: Option<i64>,
    pub before: Option<String>,
    /// The effective count: a page size, or (for `backfill`) the messages per chat, clamped.
    pub limit: u32,
    pub max_bytes: u64,
    pub cached_only: bool,
    /// How a `search` orders its hits (`None` = the op's default, see [`Request::order`]).
    pub order: Option<Order>,
    /// The caller asked for the whole text rather than the snippet (`text: "full"`).
    pub full: bool,
    /// The caller asked for each chat's name history (`names: true`).
    pub names: bool,
    /// The count the caller ASKED for, when it was over this op's cap: the answer then says what it kept
    /// (`keeper`'s sentence), because a silently clamped list reads as "that is everything there is".
    /// Decided 26/11: over the cap is clamped AND said, never refused.
    pub limit_asked: Option<u32>,
}

impl Request {
    /// Check every argument. The first refusal wins; a query is all-or-nothing.
    pub fn validate(&self) -> Result<Verified, Refusal> {
        let op = Op::parse(self.op.trim()).ok_or_else(|| {
            // Built from `Op::ALL`: the sentence said "search, read, message, reactions, media, download
            // or backfill" for a day after `contacts` landed, so a refusal quoted the rule and still
            // left out the one op the caller had just used.
            let known: Vec<&str> = Op::ALL.iter().map(|op| op.as_str()).collect();
            Refusal::new("bad_op", format!("op must be one of {}", known.join(", ")))
        })?;
        // A chat typed as a name is a question about *which* chat, not an address: `read` may answer
        // it and `contacts` exists to answer it. Every other op keeps the exact-JID rule and its own
        // refusal word, because a send must never be able to guess where it is going.
        let (chat, chat_name) = match self.chat.as_deref().map(str::trim) {
            None | Some("") => (None, None),
            Some(text) => match parse_chat(text) {
                Ok(chat) => (Some(chat), None),
                // An address-shaped string keeps the exact-JID rule's own word - `bad_chat` for a
                // malformed one, `unsupported_chat` for a server this component cannot address - and
                // is never re-read as a name. Only a string a human wrote ("Laura", a number) is.
                Err(refusal) if !accepts_a_name(op) || text.contains('@') => return Err(refusal),
                Err(_) => (None, Some(parse_name(text)?)),
            },
        };
        // A sender is an exact JID, or - for `search`, which only reads - the name the caller knows them by
        // (15/12: `search {from:"Fernanda"}` was refused with "chat is not an address" while no chat was passed).
        let mut list = self.list.clone();
        let (from, from_name) = match self.from.as_deref().map(str::trim) {
            None | Some("") => (None, None),
            Some("me") if matches!(op, Op::Read | Op::Search) => {
                if !matches!(list.direction.as_deref(), None | Some("any" | "outgoing")) {
                    return Err(Refusal::new("bad_direction", "from:me requires outgoing or any"));
                }
                list.direction = Some("outgoing".into());
                (None, None)
            }
            Some(text) if matches!(op, Op::Read | Op::Search) && !text.contains('@') => {
                (None, Some(parse_name(text).map_err(|refusal| Refusal::new("bad_from", refusal.detail.replace("chat", "from")))?))
            }
            Some(text) => (Some(parse_chat(text).map_err(|refusal| Refusal::new("bad_from", refusal.detail.replace("chat", "from")))?), None),
        };
        let id = match self.id.as_deref().map(str::trim) {
            None | Some("") => None,
            Some(text) => {
                if text.chars().count() > MAX_ID_CHARS {
                    return Err(Refusal::new("bad_id", "id is longer than 128 characters"));
                }
                if text.chars().any(|c| c.is_control() || c.is_whitespace()) {
                    return Err(Refusal::new("bad_id", "id contains whitespace or a control character"));
                }
                Some(text.to_string())
            }
        };
        let before = match self.before.as_deref().map(str::trim) {
            None | Some("") => None,
            Some(text) => {
                if text.chars().count() > MAX_ID_CHARS || text.chars().any(|c| c.is_control() || c.is_whitespace()) {
                    return Err(Refusal::new("bad_before", "before is not a message id or an epoch"));
                }
                Some(text.to_string())
            }
        };
        let kind = match self.kind.as_deref().map(str::trim) {
            None | Some("") => None,
            Some(text) => {
                let kind = text.to_ascii_lowercase();
                if !KINDS.contains(&kind.as_str()) {
                    return Err(Refusal::new("bad_kind", format!("kind must be one of {}", KINDS.join(", "))));
                }
                Some(kind)
            }
        };
        let q = match self.q.as_deref().map(str::trim) {
            None | Some("") => None,
            Some(text) => {
                if text.chars().count() > MAX_Q_CHARS {
                    return Err(Refusal::new("bad_query", "q is longer than 200 characters"));
                }
                if text.chars().any(char::is_control) {
                    return Err(Refusal::new("bad_query", "q contains a control character"));
                }
                Some(text.to_string())
            }
        };
        // `order` is the search's, and only the search's: a read is always newest first (its cursor is
        // a position in that order), so an `order` on another op is refused by name rather than kept
        // and quietly ignored.
        let order = match self.order.as_deref().map(str::trim) {
            None | Some("") => None,
            Some(text) => {
                if op != Op::Search {
                    return Err(Refusal::new("bad_order", "order is a search option: read, media, download and the rest answer in one order"));
                }
                match Order::parse(text) {
                    Some(order) => Some(order),
                    None => return Err(Refusal::new("bad_order", "order must be relevance or newest")),
                }
            }
        };
        list.validate(op, kind.as_deref(), before.as_deref())?;
        let since = self.since.map(epoch_ms);
        let until = self.until.map(epoch_ms);
        if let (Some(since), Some(until)) = (since, until) {
            if since > until {
                return Err(Refusal::new("bad_window", "since is later than until"));
            }
        }
        let (limit, max_bytes) = match op {
            Op::Search => {
                let limit = clamp_limit(self.limit, SEARCH_DEFAULT, SEARCH_MAX);
                // A search needs at least one narrowing: an unfiltered dump of the whole index is not
                // a search, and it would be answered with the newest 20 messages and a lie.
                if q.is_none() && chat.is_none() && from.is_none() && from_name.is_none() && kind.is_none()
                    && list.kinds.is_none() && list.has.is_none() && !matches!(list.direction.as_deref(), Some("incoming" | "outgoing")) {
                    return Err(Refusal::new("empty_query", "a search needs q, chat, kind, kinds, from, has or direction"));
                }
                (limit, 0)
            }
            Op::Read => {
                if chat.is_none() && chat_name.is_none() {
                    return Err(Refusal::new("chat_required", "read needs the exact chat JID, or a name to resolve"));
                }
                (clamp_limit(self.limit, READ_DEFAULT, READ_MAX), 0)
            }
            Op::Message => {
                if chat.is_none() || id.is_none() {
                    return Err(Refusal::new("chat_and_id_required", "one message: pass chat and id"));
                }
                (1, 0)
            }
            Op::Reactions | Op::Media | Op::Download => {
                if chat.is_none() || id.is_none() {
                    return Err(Refusal::new("chat_and_id_required", "one message: pass chat and id"));
                }
                let bytes = self.max_bytes.unwrap_or(MAX_STORED_BYTES).clamp(1, MAX_STORED_BYTES);
                (1, bytes)
            }
            Op::Backfill => {
                // A chat is optional on purpose: naming none asks for the chats the index already
                // knows, newest first, which is the useful reading of "bring me the past".
                (clamp_limit(self.limit, BACKFILL_DEFAULT, BACKFILL_MAX), 0)
            }
            Op::Contacts => (clamp_limit(self.limit, CONTACTS_MAX, CONTACTS_MAX), 0),
        };
        // `text` is `snippet` unless the caller asked for `full`; anything else is refused by name rather
        // than quietly answered with the shorter cap (whatsapp-read-slow-is-not-an-error, item 3).
        let full = match self.text.as_deref().map(str::trim) {
            None | Some("") | Some("snippet") => list.view.as_deref() == Some("full"),
            Some("full") => true,
            Some(other) => {
                return Err(Refusal::new(
                    "bad_text_mode",
                    format!("text must be snippet or full, not {other}"),
                ))
            }
        };
        
        // What the caller asked for, when it was more than this op keeps: the answer says so.
        let cap = match op {
            Op::Search => SEARCH_MAX,
            Op::Read => READ_MAX,
            Op::Contacts => CONTACTS_MAX,
            Op::Backfill => BACKFILL_MAX,
            Op::Message | Op::Reactions | Op::Media | Op::Download => 1,
        };
        let limit_asked = self.limit.filter(|asked| *asked > cap);
        let names = self.names.unwrap_or(false);
        Ok(Verified { list, op, q, chat, chat_name, id, kind, from, from_name, since, until, before, limit, max_bytes, cached_only: self.cached_only, order, full, names, limit_asked })

    }

    /// The payload bytes for the queue.
    pub fn encode(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    /// Read a payload back. A payload this crate did not write is `malformed`, never guessed at.
    pub fn decode(bytes: &[u8]) -> Result<Request, Refusal> {
        let value: serde_json::Value = serde_json::from_slice(bytes)
            .map_err(|_| Refusal::new("malformed_job", "the job payload is not a whatsapp query"))?;
        // A time nobody can read is refused BY NAME, with the forms: the payload is readable, one field
        // is not, and a deserializer's word for it would lose which field.
        for (key, code) in [("since", "bad_since"), ("until", "bad_until")] {
            if let Some(text) = value.get(key).and_then(|v| v.as_str()) {
                if parse_time(text).is_none() {
                    return Err(Refusal::new(code, TIME_FORMS));
                }
            }
        }
        serde_json::from_value(value)
            .map_err(|_| Refusal::new("malformed_job", "the job payload is not a whatsapp query"))
    }

    /// The producer's idempotency key: the validated request itself, hex sha256. Two identical
    /// searches are one job, so a caller that asks again after a slow answer reads that answer
    /// instead of queueing the same scan twice.
    pub fn dedupe_key(&self) -> String {
        match self.validate() {
            Ok(verified) => verified.dedupe_key(),
            // A request that does not validate still gets a stable key, so a repeated bad call does
            // not pile up jobs either.
            Err(_) => hex(&Sha256::digest(self.encode())),
        }
    }
}

impl Verified {
    /// The dedupe material, in a fixed order so the same query always hashes the same.
    ///
    /// **The build that answers is part of the key** ([`Verified::dedupe_key_in`]): `wa:queue` hands
    /// back an existing job for a repeated key whatever state it is in, including `dead`, so a key that
    /// outlives the component build replays a refusal forever - exactly what the account node reported
    /// on 13/11: `whatsapp_contacts {limit:1}` kept answering `whatsapp_contacts_bad_op`, `state: dead`,
    /// from a job that died on the build installed BEFORE `contacts` existed, while every new call was
    /// answered by a component that accepts it (the queue's dedupe hit is
    /// `rust/wa-queue/src/queue.rs`, "Returns the existing id ... when `dedupe_key` already names a live
    /// job", where `live` only means the record still exists).
    ///
    /// So dedupe is scoped to one build: a retried call reads the same job, an upgraded component
    /// starts from a new one. The key of an older build is simply never asked for again (the queue's
    /// own retention ages it out), which is why no migration is needed to drop the stale claims.
    pub fn dedupe_key(&self) -> String {
        self.dedupe_key_in("")
    }

    /// The same key, scoped to the component build that will answer it: the artifact's sha256 as the
    /// node's registry reports it (`services::status`'s `sha256`). Empty means "this caller cannot say
    /// which build answers" - a CLI with no registry - and it is still a stable key for that caller.
    pub fn dedupe_key_in(&self, build: &str) -> String {
        let material = format!(
            "{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}{}",
            self.op.as_str(),
            self.q.as_deref().unwrap_or(""),
            self.chat.as_deref().unwrap_or_default(),
            self.chat_name.as_deref().unwrap_or(""),
            self.id.as_deref().unwrap_or(""),
            self.kind.as_deref().unwrap_or(""),
            self.from.as_deref().or(self.from_name.as_deref()).unwrap_or_default(),
            self.since.map(|ms| ms.to_string()).unwrap_or_default(),
            self.until.map(|ms| ms.to_string()).unwrap_or_default(),
            self.before.as_deref().unwrap_or(""),
            self.limit,
            self.max_bytes,
            self.order.map(Order::as_str).unwrap_or(""),
            build,
            if self.cached_only { "|cached_only" } else { "" },
        );
        let mut digest = Sha256::new();
        digest.update(material.as_bytes());
        if self.list != ListOptions::default() || self.full {
            digest.update(serde_json::to_vec(&(&self.list, self.full)).unwrap_or_default());
        }
        hex(&digest.finalize())
    }

    /// The request as the component reads it back out of the job payload. The verified form is the
    /// only one the worker acts on: `decide` in the component validates the payload it took.
    pub fn to_request(&self) -> Request {
        Request {
            list: self.list.clone(),
            op: self.op.as_str().to_string(),
            q: self.q.clone(),
            // A name goes back on the wire as it was typed: the component re-validates the payload
            // it took, and resolving it there is what keeps one answer for one string.
            chat: self.chat.clone().or_else(|| self.chat_name.clone()),
            id: self.id.clone(),
            kind: self.kind.clone(),
            from: self.from.clone().or_else(|| self.from_name.clone()),
            since: self.since,
            until: self.until,
            before: self.before.clone(),
            names: None,
            limit: Some(self.limit),
            max_bytes: Some(self.max_bytes),
            cached_only: self.cached_only,
            order: self.order.map(|order| order.as_str().to_string()),
            // The validated form carries the decision, not the caller's word, so a job payload always
            // says which cap answered it: `full` goes back on the wire as `text: "full"`.
            text: if self.full { Some("full".to_string()) } else { None },
        }
    }
}

/// One chat a `whatsapp_backfill` asked the primary phone about: the anchor it asked from and how
/// many messages it asked for. Ids and numbers only - a history request never carries text.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct BackfillChat {
    pub chat: String,
    pub count: u32,
    /// The oldest message the index already held for that chat; empty when it held none, which asks
    /// the phone for the newest messages it has.
    pub oldest_id: String,
    pub oldest_ts: i64,
}

/// The body of a `whatsapp_backfill` answer: what was asked for, and why it stopped if it did.
///
/// `chats` is the request list (bounded by [`BACKFILL_MAX_CHATS`]), `count` is how many requests were
/// made, and `note` says what happened when that is not simply "all of them" - a disconnected client,
/// a chat the index has never seen, a phone that cannot be asked. The messages themselves are not in
/// this answer: they arrive through the protocol and land in the index like any other message, marked
/// `source: history`.
pub fn backfill_answer(chats: Vec<BackfillChat>, note: &str) -> serde_json::Value {
    let count = chats.len();
    let mut body = serde_json::json!({"chats": chats, "count": count});
    if !note.is_empty() {
        body["note"] = serde_json::Value::String(note.chars().take(160).collect());
    }
    body
}

/// THE INDEX'S OWN CHECK IS A SHAPE, NOT THE RULE (28/11). The exact-JID rule - which servers exist,
/// which legacy group ids are real - belongs to the send contract (`wa-whatsapp-outbox`), and naming that
/// crate here is what kept it linked into the node. What the index needs is a stable KEY: an address-shaped
/// string with no spaces. The callers ask the contract first (`wa-capabilities/src/outbox_component.rs`)
/// and its refusals (`bad_chat`, `unsupported_chat`) reach the caller unchanged, so the words a person
/// sees are the same as before - they are decided one layer up, where the rule lives.
fn parse_chat(text: &str) -> Result<String, Refusal> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(Refusal::new("bad_chat", "empty chat: pass an exact JID or a name"));
    }
    if !trimmed.contains('@') || trimmed.chars().any(char::is_whitespace) {
        return Err(Refusal::new("bad_chat", "chat is not an address: pass an exact JID"));
    }
    Ok(trimmed.to_string())
}

/// Does this op accept a chat *name* where a chat is expected?
///
/// Only the two questions that cannot move anything: reading a thread and asking which chats a name
/// means. `search`'s `chat` filter, `message`, `reactions`, `media`, `download` and `backfill` all
/// address one exact chat, and `send` (which never reaches this crate) must not be able to name its
/// target loosely either.
fn accepts_a_name(op: Op) -> bool {
    // `read` and `contacts` always did; `search` joins them because a GROUP is named by its subject and
    // nothing else (whatsapp-index-heals-itself P2.2): a caller that knows only "Família" must be able to
    // search inside it without first turning that into a JID.
    matches!(op, Op::Read | Op::Contacts | Op::Search)
}

/// A chat as a human wrote it, for the ops that resolve names: bounded, one line, never empty, and
/// **never address-shaped**.
///
/// The `@` is the line the two rules keep: a string that carries one is an address, so the exact-JID
/// rule in [`parse_chat`] decides it and its refusal stands (`bad_chat`, `unsupported_chat`) - a
/// newsletter id or a malformed group JID must not become a name that happens to match something. A
/// string without one is what a human calls a chat ("Laura", a phone number), and resolving it to a
/// chat this index already holds cannot invent an address, because every chat it can answer with
/// arrived through the protocol and was validated then.
fn parse_name(text: &str) -> Result<String, Refusal> {
    let text = text.trim();
    if text.is_empty() {
        return Err(Refusal::new("bad_chat", "empty chat: pass an exact JID or a name"));
    }
    if text.contains('@') {
        return Err(Refusal::new("bad_chat", "an address is judged by the exact-JID rule, not resolved as a name"));
    }
    if text.chars().count() > MAX_NAME_CHARS {
        return Err(Refusal::new("bad_chat", "chat name is longer than 80 characters"));
    }
    if text.chars().any(char::is_control) {
        return Err(Refusal::new("bad_chat", "chat name contains a control character"));
    }
    Ok(text.to_string())
}

/// One epoch as milliseconds: seconds (any value a human would type for a date) are scaled.
/// The forms a time may take in `since` / `until`, in one sentence a refusal repeats verbatim: a caller
/// that wrote something else (a model writes `last tuesday`, or `01/11/2026`) reads the forms instead of
/// a deserializer's word for them.
pub const TIME_FORMS: &str =
    "a time is an epoch in seconds or milliseconds, or a date as YYYY-MM-DD (UTC midnight), e.g. 1760000000, 1760000000000 or 2026-11-01";

/// Days since 1970-01-01 for a civil date (Howard Hinnant's algorithm), so one subtraction needs no date
/// crate. `None` for a day the calendar does not have.
fn days_from_civil(year: i64, month: i64, day: i64) -> Option<i64> {
    if !(1..=12).contains(&month) || day < 1 {
        return None;
    }
    // The day the calendar actually has: `2026-11-31` is not a date this seam accepts, and rolling it
    // into December would answer for a day nobody asked about.
    let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    let length = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        _ => if leap { 29 } else { 28 },
    };
    if day > length {
        return None;
    }
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    Some(era * 146_097 + doe - 719_468)
}

/// One time as the wire carries it: an epoch (seconds or milliseconds) or a plain date at UTC midnight.
/// `None` when the text is neither, so every caller can refuse with [`TIME_FORMS`] instead of a guess.
pub fn parse_time(text: &str) -> Option<i64> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    if let Ok(number) = text.parse::<i64>() {
        return Some(epoch_ms(number));
    }
    let bytes = text.as_bytes();
    if bytes.len() == 10 && bytes[4] == b'-' && bytes[7] == b'-' {
        let year: i64 = text[0..4].parse().ok()?;
        let month: i64 = text[5..7].parse().ok()?;
        let day: i64 = text[8..10].parse().ok()?;
        // A date is UTC midnight and the answer says so: the node's own zone is a Lua concept, and a
        // seam that guessed it would move a query's window by hours without saying it did.
        return Some(days_from_civil(year, month, day)? * 86_400_000);
    }
    None
}

/// `since` / `until` on the wire: a number, a numeric string, or a date. Anything else is an error serde
/// reports with the accepted forms, which `decode` turns into `bad_since` / `bad_until`.
fn time_value<'de, D>(deserializer: D) -> Result<Option<i64>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    use serde::Deserialize;
    match Option::<serde_json::Value>::deserialize(deserializer)? {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::Number(number)) => Ok(number.as_i64().map(epoch_ms)),
        Some(serde_json::Value::String(text)) => {
            parse_time(&text).map(Some).ok_or_else(|| serde::de::Error::custom(TIME_FORMS))
        }
        Some(_) => Err(serde::de::Error::custom(TIME_FORMS)),
    }
}

fn epoch_ms(value: i64) -> i64 {
    if value.unsigned_abs() < 100_000_000_000 {
        value.saturating_mul(1000)
    } else {
        value
    }
}

fn clamp_limit(limit: Option<u32>, default: u32, max: u32) -> u32 {
    match limit {
        None | Some(0) => default,
        Some(value) => value.min(max),
    }
}

/// The settled answer of one `whatsapp_download`: what the bytes are and how to collect them.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Download {
    pub chat: String,
    pub id: String,
    pub kind: String,
    pub mime: String,
    pub filename: String,
    pub sha256: String,
    pub bytes: u64,
    /// How many progress chunks the job carries, in order, starting at sequence 0. ZERO when the
    /// component wrote the file itself (`path`): no bytes ride the queue, so there are no chunks.
    pub chunks: u32,
    /// Where the decrypted file IS, when the node granted the component a directory to write in (the
    /// `/downloads` preopen, `rust/wa-kernel-runtime/src/services.rs`). Its absence is not an error: a
    /// node that granted nothing gets the chunks, bounded by [`MAX_DOWNLOAD_BYTES`]. A 4.3 MB video is
    /// only possible through this field - the progress stream is capped at 1 MiB by `wa:queue`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
}

/// The refusal a download answers when the media does not fit the road it would have to travel.
///
/// It names the cap, the size, and THE EXACT NEXT CALL, because a refusal that names no way forward is
/// what made a model invent one live on 27/11 (shell on another node, ffmpeg, a store read by hand)
/// after a 4.3 MB video came back `download_too_large`.
pub fn download_too_large_answer(size: u64) -> serde_json::Value {
    let mut answer = refusal(
        Op::Download,
        "download_too_large",
        "the decrypted media is larger than this node will hand back through the job's progress stream, and it granted no directory to write it in",
    );
    answer["size"] = serde_json::Value::from(size);
    answer["max_bytes"] = serde_json::Value::from(MAX_DOWNLOAD_BYTES);
    answer["next"] = serde_json::Value::from(
        "run `wa services enable wa-whatsapp` on the node that holds the account: the definition gives the component a directory (`capabilities.dirs`), and this same call then answers with the file's path instead of its bytes",
    );
    answer
}

impl Download {
    pub fn encode(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_default()
    }

    pub fn decode(bytes: &[u8]) -> Option<Download> {
        serde_json::from_slice(bytes).ok()
    }
}

/// The answer of a query that succeeded: `op` says which question it answers, and the body is the
/// answer itself (`hits`, `messages`, `reactions` or `media`).
pub fn answer(op: Op, body: serde_json::Value) -> serde_json::Value {
    let mut answer = match body {
        serde_json::Value::Object(map) => serde_json::Value::Object(map),
        other => serde_json::json!({"value": other}),
    };
    answer["ok"] = serde_json::Value::Bool(true);
    answer["op"] = serde_json::Value::String(op.as_str().to_string());
    bound(answer)
}

/// Put the clamp into an answer, when there was one: `limit: {asked, kept, said}` - the count the caller
/// named, the count this node keeps, and the sentence a reader can act on. Called by every list answer
/// (search, read, contacts), so the rule is one shape everywhere and never a refusal.
pub fn say_limit(answer: &mut serde_json::Value, request: &Verified) {
    let Some(asked) = request.limit_asked else { return };
    let kept = request.limit;
    // A SEPARATE key, never a change of type: `search` and `read` already carry `limit` as the number they
    // kept, and turning that into an object would move more bytes than the rule asks for.
    answer["limit_asked"] = serde_json::json!({
        "asked": asked,
        "kept": kept,
        "said": format!("limit: {kept} of {asked} asked; ask for less, or page with the cursor this answer carries"),
    });
}

/// The answer of a query that was refused or failed: a word, one line of detail, no text, and never
/// an `ok` a caller could read as success.
pub fn refusal(op: Op, code: &str, detail: impl AsRef<str>) -> serde_json::Value {
    refusal_text(op.as_str(), code, detail)
}

/// One line per op for an operator reading the registry: what the question asks, in the provider's own
/// words. It is NOT the host's capability description (`capabilities.rs` owns those and this crate must
/// not duplicate them): it says what the op IS, on the side that answers it.
pub fn summary(op: Op) -> &'static str {
    match op {
        Op::Search => "search and count by text, chat, sender, direction, media, kinds or time window",
        Op::Read => "read or count filtered messages in one chat newest-first, with projection and a cursor",
        Op::Message => "one exact message by chat and id, with its full stored text",
        Op::Reactions => "who reacted to one message, with which emoji",
        Op::Media => "the media metadata of one message, never the bytes",
        Op::Download => "decrypt one message's media into the caller's bounded folder",
        Op::Backfill => "ask the primary phone for messages older than the index holds",
        Op::Contacts => "which chats the index knows, by the name it observed",
    }
}

/// The `ops.registry` answer: every op this build answers, with its effect class, as the document the
/// world returns (`ready-whatsapp-world.md`, package `wa:whatsapp@0.2.0`).
///
/// It is the one place the op set and its effect classes are said out loud, and it is built from
/// [`Op::ALL`] and [`Op::effect`] - so a new op appears here by being a variant, never by a second list
/// kept in step by hand. The host gates a door on the class it reads here (today it reads the same
/// `effect()` directly, until the registry is served over the wire).
pub fn registry() -> serde_json::Value {
    let ops: Vec<serde_json::Value> = Op::ALL
        .iter()
        .map(|op| {
            let effect = match op.effect() {
                Effect::ReadOnly => "read-only",
                Effect::Network => "network",
                Effect::WritesFiles => "writes-files",
            };
            serde_json::json!({"name": op.as_str(), "effect": effect, "summary": summary(*op)})
        })
        .collect();
    serde_json::json!({"ok": true, "op": "ops", "ops": ops})
}

/// [`refusal`] for a caller that carries the op as the word on the wire instead of the enum.
///
/// The bytes are the enum version's by construction: `refusal` is this function plus `op.as_str()`, and
/// `Op::tool()` is `whatsapp_<word>` for every op. It exists so a host bind can name its op as DATA
/// (`answer_text(l, "reactions")`) and still refuse in the tool's own words before anything is asked.
pub fn refusal_text(op: &str, code: &str, detail: impl AsRef<str>) -> serde_json::Value {
    serde_json::json!({
        "ok": false,
        "op": op,
        "error": format!("whatsapp_{op}_{code}"),
        "detail": detail.as_ref().chars().take(160).collect::<String>(),
        "effect": "none",
    })
}

/// The answer when the component has not settled inside the wait the CALL named (see
/// `wa_capabilities::serve::tool_wait_ms`): the job id, so the caller can
/// ask again (the dedupe key makes that a read of the same job, not a second scan).
pub fn slow(op: Op, id: u64, state: &str) -> serde_json::Value {
    slow_text(op.as_str(), id, state)
}

/// [`slow`] for a caller that carries the op as the word on the wire (and for the registry word, which
/// is not an op at all). The bytes are the enum version's by construction.
pub fn slow_text(op: &str, id: u64, state: &str) -> serde_json::Value {
    serde_json::json!({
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

/// The first progress entry of a `whatsapp_download` attempt: a magic word and the job id.
///
/// `wa:queue` progress is append-only, so a retried download appends a *second* set of chunks after the
/// first attempt's. The header is what makes them distinguishable: the reader finds the last header for
/// the job and takes the chunks that follow it, instead of concatenating two half-files.
pub const DOWNLOAD_MAGIC: &[u8; 8] = b"WA-DL1\0\0";

/// The header a download attempt writes before its first chunk.
pub fn download_header(job: u64) -> Vec<u8> {
    let mut header = Vec::with_capacity(DOWNLOAD_MAGIC.len() + 8);
    header.extend_from_slice(DOWNLOAD_MAGIC);
    header.extend_from_slice(&job.to_le_bytes());
    header
}

/// The job a progress chunk is a header for, or `none` when it is payload.
pub fn download_header_job(chunk: &[u8]) -> Option<u64> {
    if chunk.len() != DOWNLOAD_MAGIC.len() + 8 || !chunk.starts_with(DOWNLOAD_MAGIC) {
        return None;
    }
    let mut id = [0u8; 8];
    id.copy_from_slice(&chunk[DOWNLOAD_MAGIC.len()..]);
    Some(u64::from_le_bytes(id))
}

/// The body a component settles when it refuses a payload it will never be able to read.
///
/// It is an ANSWER, not a failed attempt: the same bytes produce the same refusal, so a retry spends the
/// queue's attempts to reach the same wall and the caller waits for a dead letter that says nothing new.
/// The `code` is the seam's own word and the host turns it into the tool's error (`whatsapp_<op>_<code>`) -
/// only the host knows which tool the caller used. `op` is the raw string from the payload, which is how
/// a component built before an op existed can still say WHICH question it could not read.
pub fn terminal_refusal(op_text: &str, refusal: &Refusal) -> serde_json::Value {
    serde_json::json!({
        "ok": false,
        "code": refusal.code,
        "op": op_text.chars().take(32).collect::<String>(),
        "detail": refusal.detail,
        "effect": "none",
    })
}

/// The code a settled-but-unanswered job names, when the refusal is permanent.
///
/// A component stores a failed attempt's reason with its own prefix (`permanent:<code>` or
/// `retry:<why>`), and an older one stores the bare code. A `dead`/`expired` job whose reason is one of
/// those is not a slow query: it is a refusal the caller can act on, and the tool must answer it by its
/// own word (`whatsapp_contacts_bad_op`) instead of `whatsapp_contacts_failed` after two attempts.
/// `None` means the failure was the store or the wire, where a retry could plausibly have helped.
pub fn permanent_code(reason: &str) -> Option<&str> {
    let bare = reason
        .strip_prefix("permanent:")
        .or_else(|| reason.strip_prefix("retry:"))
        .unwrap_or(reason)
        .trim();
    let code = bare.split([':', ' ']).next().unwrap_or(bare);
    if code.is_empty() || retryable(code) {
        return None;
    }
    Some(code)
}

/// Is this failure worth another attempt? A refusal the caller can act on (no such message, no media,
/// view-once, too large, a malformed payload) is permanent; a disconnected client and a transport
/// error are not. The queue decides *how many* attempts a retryable failure gets; this says whether
/// retrying can possibly help.
pub fn retryable(reason: &str) -> bool {
    const PERMANENT: [&str; 14] = [
        "bad_op",
        "bad_chat",
        "bad_id",
        "bad_before",
        "bad_kind",
        "bad_query",
        "bad_window",
        "empty_query",
        "chat_required",
        "chat_and_id_required",
        "malformed_job",
        "deleted",
        "no_media",
        "not_downloadable",
    ];
    if reason.starts_with("not_indexed") || reason.starts_with("download_too_large") || reason == "stale" {
        return false;
    }
    !PERMANENT.iter().any(|code| reason == *code || reason.starts_with(&format!("{code}:")))
}

/// The queue's own word for a state: `ready` is what a caller asked for and understands ("queued").
pub fn state_word(queue_state: &str) -> &str {
    match queue_state {
        "ready" => "queued",
        other => other,
    }
}

/// Drop trailing items until the answer fits the queue's result bound, and say so.
///
/// `wa:queue` refuses an oversized result (`too-large`) instead of truncating it, and a query that
/// fails because it found too much is a worse answer than a shorter list. The lists keep the answer's
/// own order (best hit first, newest message first), so what is dropped is the tail - and `count`
/// becomes the number of items the answer actually carries, because a count that disagrees with the
/// list is a lie a model will act on.
pub fn bound(answer: serde_json::Value) -> serde_json::Value {
    let fits = |value: &serde_json::Value| serialized_len(value) <= MAX_RESULT_BYTES;
    if fits(&answer) {
        return answer;
    }
    // What the answer costs before it carries a single item: the fixed fields, an empty list, and the
    // truncation marker it is about to earn.
    let mut answer = answer;
    let mut skeleton = answer.clone();
    if let Some(object) = skeleton.as_object_mut() {
        for key in ["hits", "messages", "reactions"] {
            if object.contains_key(key) {
                object.insert(key.to_string(), serde_json::Value::Array(Vec::new()));
                object.insert("count".to_string(), serde_json::Value::from(0));
            }
        }
        object.insert("truncated".to_string(), serde_json::Value::Bool(true));
    }
    let base = serialized_len(&skeleton);
    if base >= MAX_RESULT_BYTES {
        // The fixed fields alone are over the bound. Say it, rather than let the queue refuse the
        // settle and leave the job to be retried into the same wall.
        return serde_json::json!({
            "ok": false,
            "op": answer.get("op").cloned().unwrap_or(serde_json::Value::Null),
            "error": "whatsapp_query_too_large",
            "detail": "the answer does not fit one queue result even after truncation",
            "effect": "none",
        });
    }
    let mut remaining = MAX_RESULT_BYTES - base;
    let mut truncated = false;
    for key in ["hits", "messages", "reactions"] {
        let Some(items) = answer.get(key).and_then(serde_json::Value::as_array).cloned() else { continue };
        let wanted = items.len();
        let mut kept = 0;
        let mut cost = 0;
        for item in &items {
            // One comma (or the brackets) per item is already in the skeleton's margin.
            let size = serialized_len(item) + 1;
            if size > remaining.saturating_sub(cost) {
                break;
            }
            cost += size;
            kept += 1;
        }
        remaining -= cost;
        if kept < wanted {
            truncated = true;
            if let Some(object) = answer.as_object_mut() {
                object.insert(key.to_string(), serde_json::Value::Array(items[..kept].to_vec()));
                object.insert("count".to_string(), serde_json::Value::from(kept));
            }
        }
    }
    if truncated {
        if let Some(object) = answer.as_object_mut() {
            object.insert("truncated".to_string(), serde_json::Value::Bool(true));
        }
    }
    // The estimate keeps a margin of one item per list; if it was still not enough, say so instead of
    // handing the queue a result it will refuse.
    if !fits(&answer) {
        return serde_json::json!({
            "ok": false,
            "op": answer.get("op").cloned().unwrap_or(serde_json::Value::Null),
            "error": "whatsapp_query_too_large",
            "detail": "the answer does not fit one queue result even after truncation",
            "effect": "none",
        });
    }
    answer
}

fn serialized_len(value: &serde_json::Value) -> usize {
    serde_json::to_vec(value).map(|bytes| bytes.len()).unwrap_or(usize::MAX)
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request(op: &str) -> Request {
        Request { op: op.into(), ..Request::default() }
    }

    #[test]
    fn every_operation_validates_its_own_required_arguments() {
        let search = Request { q: Some("boleto".into()), ..request("search") };
        let verified = search.validate().unwrap();
        assert_eq!((verified.op, verified.limit), (Op::Search, SEARCH_DEFAULT));

        let read = Request { chat: Some("5511999999999@lid".into()), ..request("read") };
        assert_eq!(read.validate().unwrap().limit, READ_DEFAULT);

        for op in ["reactions", "media", "download"] {
            let missing = Request { chat: Some("5511999999999@lid".into()), ..request(op) };
            assert_eq!(missing.validate().unwrap_err().code, "chat_and_id_required", "{op}");
            let both = Request {
                chat: Some("5511999999999@lid".into()),
                id: Some("3EB0ABCDEF".into()),
                ..request(op)
            };
            let verified = both.validate().unwrap();
            assert_eq!(verified.max_bytes, MAX_STORED_BYTES, "{op}");
        }
        assert_eq!(request("").validate().unwrap_err().code, "bad_op");
        assert_eq!(request("delete).drop table").validate().unwrap_err().code, "bad_op");
    }

    /// Item G (23/11): the order is the caller's to choose, the answer says which one it used, and a word
    /// this crate does not know is refused by name rather than answered in some other order.
    #[test]
    fn a_search_order_is_relevance_or_newest_and_only_a_search_takes_one() {
        let newest = Request { q: Some("boleto".into()), order: Some("newest".into()), ..request("search") };
        assert_eq!(newest.validate().unwrap().order, Some(Order::Newest));
        let relevance = Request { q: Some("boleto".into()), order: Some(" Relevance ".into()), ..request("search") };
        assert_eq!(relevance.validate().unwrap().order, Some(Order::Relevance));
        // Absent means "the op decides", which the component does: the seam carries `None`.
        let absent = Request { q: Some("boleto".into()), ..request("search") };
        assert_eq!(absent.validate().unwrap().order, None);
        // An unknown word is refused, never guessed at.
        let wrong = Request { q: Some("boleto".into()), order: Some("date".into()), ..request("search") };
        assert_eq!(wrong.validate().unwrap_err().code, "bad_order");
        // A read has one order (its cursor is a position in it), so an order on it is refused.
        let on_a_read = Request { chat: Some("5511999999999@lid".into()), order: Some("newest".into()), ..request("read") };
        assert_eq!(on_a_read.validate().unwrap_err().code, "bad_order");
        // The order is part of what was asked: two orders are two jobs, never one shared answer.
        let a = Request { q: Some("boleto".into()), order: Some("newest".into()), ..request("search") }.validate().unwrap();
        let b = Request { q: Some("boleto".into()), order: Some("relevance".into()), ..request("search") }.validate().unwrap();
        assert_ne!(a.dedupe_key_in("build"), b.dedupe_key_in("build"));
        // And it survives the wire, so the component answers the order that was asked for.
        assert_eq!(a.to_request().order.as_deref(), Some("newest"));
    }

    #[test]
    fn a_search_must_narrow_something() {
        assert_eq!(request("search").validate().unwrap_err().code, "empty_query");
        // Any one of the four narrowings is enough, and whitespace alone is not one.
        for request_with in [
            Request { q: Some("oi".into()), ..request("search") },
            Request { chat: Some("120363000000000001@g.us".into()), ..request("search") },
            Request { kind: Some("document".into()), ..request("search") },
            Request { from: Some("5511888888888@s.whatsapp.net".into()), ..request("search") },
        ] {
            assert!(request_with.validate().is_ok(), "{request_with:?}");
        }
        assert_eq!(
            Request { q: Some("   ".into()), ..request("search") }.validate().unwrap_err().code,
            "empty_query"
        );
    }

    #[test]
    fn chats_ids_kinds_and_windows_are_bounded_with_stable_codes() {
        // THE INDEX OWNS THE SHAPE, the contract owns the rule (28/11). An address-shaped string with
        // no spaces keys the index; the fine rules - which servers, which legacy group ids - are the
        // send contract's, asserted in `wa-whatsapp-outbox`'s own tests (`1-2-3@g.us` is one of them)
        // and applied by every caller through `wa-capabilities/src/outbox_component.rs`.
        for op in ["read", "search", "message", "contacts", "backfill", "media"] {
            // A space inside an address is not a JID the index can key, whatever the op.
            let spaced = Request { chat: Some("a chat with spaces@g.us".into()), ..request(op) };
            assert_eq!(spaced.validate().unwrap_err().code, "bad_chat", "{op}: an address with spaces");
        }
        // A string with no `@` is a NAME for the two ops that resolve one, and refused as an address by
        // every op that addresses a single chat: the split is the index's own and is asserted here.
        let name = Request { chat: Some("5511999999999".into()), ..request("read") };
        assert_eq!(name.validate().expect("a name read resolves").chat_name.as_deref(), Some("5511999999999"));
        let addressed = Request { chat: Some("5511999999999".into()), ..request("message") };
        assert_eq!(addressed.validate().unwrap_err().code, "bad_chat", "message addresses a chat");
        // A bare number has no `@`: it is a *name* `read` resolves, and the same string is refused as
        // an address by every op that addresses one chat (and by the send path's own JID rule).
        let numeric = Request { chat: Some("5511999999999".into()), ..request("read") };
        assert_eq!(numeric.validate().expect("a name to resolve").chat_name.as_deref(), Some("5511999999999"));
        // A search filter may now name a GROUP's subject (whatsapp-index-heals-itself P2.2), so the seam
        // carries the name to the component; the refusal for anything that is not a subject is made
        // THERE, where the subjects are - and index/tests.rs pins it for a bare number.
        let numeric_search = Request { chat: Some("5511999999999".into()), q: Some("x".into()), ..request("search") };
        assert_eq!(numeric_search.validate().expect("a search filter resolves a name now").chat_name.as_deref(), Some("5511999999999"));
        let bad_id = Request {
            chat: Some("5511999999999@lid".into()),
            id: Some("3EB0 ABC".into()),
            ..request("media")
        };
        assert_eq!(bad_id.validate().unwrap_err().code, "bad_id");
        let bad_kind = Request { kind: Some("gif".into()), ..request("search") };
        assert_eq!(bad_kind.validate().unwrap_err().code, "bad_kind");
        // Every kind the index can store is a kind a search may name.
        for kind in KINDS {
            let narrowed = Request { kind: Some(kind.to_string()), ..request("search") };
            assert!(narrowed.validate().is_ok(), "{kind}");
        }
        let backwards = Request {
            q: Some("a".into()),
            since: Some(1_760_000_000_000),
            until: Some(1_700_000_000),
            ..request("search")
        };
        assert_eq!(backwards.validate().unwrap_err().code, "bad_window");
        let long = Request { q: Some("a".repeat(MAX_Q_CHARS + 1)), ..request("search") };
        assert_eq!(long.validate().unwrap_err().code, "bad_query");
    }

    #[test]
    fn a_seconds_epoch_and_a_milliseconds_epoch_are_the_same_instant() {
        let seconds = Request { q: Some("a".into()), since: Some(1_760_000_000), ..request("search") };
        let millis = Request { q: Some("a".into()), since: Some(1_760_000_000_000), ..request("search") };
        assert_eq!(
            seconds.validate().unwrap().since,
            millis.validate().unwrap().since,
            "a model writing seconds means the same instant"
        );
        // A pre-1970 epoch is scaled the same way: seconds are seconds, whichever side of 1970.
        let old = Request { q: Some("a".into()), since: Some(-86_400), ..request("search") };
        assert_eq!(old.validate().unwrap().since, Some(-86_400_000));
        // A millisecond epoch that is already unambiguous is left exactly as it is.
        let old_ms = Request { q: Some("a".into()), since: Some(-200_000_000_000), ..request("search") };
        assert_eq!(old_ms.validate().unwrap().since, Some(-200_000_000_000));
    }

    #[test]
    fn limits_are_clamped_and_the_effective_value_travels() {
        let huge = Request { q: Some("a".into()), limit: Some(5_000), ..request("search") };
        assert_eq!(huge.validate().unwrap().limit, SEARCH_MAX);
        let huge_read = Request { chat: Some("5511999999999@lid".into()), limit: Some(5_000), ..request("read") };
        assert_eq!(huge_read.validate().unwrap().limit, READ_MAX);
        let zero = Request { q: Some("a".into()), limit: Some(0), ..request("search") };
        assert_eq!(zero.validate().unwrap().limit, SEARCH_DEFAULT);
        // The download bound MOVED on 27/11 and this assertion still holds it exactly: a download is no
        // longer one kv record (that was `MAX_DOWNLOAD_BYTES`, 512 KiB, the queue's progress stream), it is
        // a file the component writes into a directory the node granted it, so the bound is what the node
        // KEEPS. The transport bound is still asserted - by the refusal that fires when no directory was
        // granted (`the_too_large_refusal_names_the_next_call`).
        let download = Request {
            chat: Some("5511999999999@lid".into()),
            id: Some("3EB0ABCDEF".into()),
            max_bytes: Some(200 * 1024 * 1024),
            ..request("download")
        };
        assert_eq!(download.validate().unwrap().max_bytes, MAX_STORED_BYTES, "a video is a file, and the node keeps 64 MB of them");
        assert!(MAX_STORED_BYTES > MAX_DOWNLOAD_BYTES, "the file bound is looser than the transport bound, or this change would be pointless");
    }

    #[test]
    fn message_list_options_round_trip_and_are_part_of_the_job() {
        let query = |v: serde_json::Value| Request::decode(&v.to_string().into_bytes()).unwrap().validate();
        let options = serde_json::json!({"op":"search", "from":"me", "has":["media"], "kinds":["image", "video"],
            "since":"2026-12-01", "fields":["id", "size"], "view":"compact"});
        let checked = query(options.clone()).unwrap();
        assert_eq!(checked.list.direction.as_deref(), Some("outgoing"));
        assert!(checked.from_name.is_none());
        assert_eq!(checked.to_request().validate().unwrap(), checked);
        let mut other = options;
        other["fields"] = serde_json::json!(["id"]);
        assert_ne!(query(other).unwrap().dedupe_key(), checked.dedupe_key());
        for invalid in [
            serde_json::json!({"op":"search", "from":"me", "direction":"incoming"}),
            serde_json::json!({"op":"search", "kind":"image", "kinds":["video"]}),
            serde_json::json!({"op":"search", "kinds":[]}),
            serde_json::json!({"op":"search", "kinds":["gif"]}),
            serde_json::json!({"op":"search", "has":["unknown"]}),
            serde_json::json!({"op":"read", "chat":"Laura", "fields":["media_key"]}),
            serde_json::json!({"op":"read", "chat":"Laura", "view":"count", "fields":["text"]}),
            serde_json::json!({"op":"search", "from":"me", "group_by":"unbounded"}),
            serde_json::json!({"op":"read", "chat":"Laura", "cursor":"a", "before":"b"}),
        ] {
            assert!(query(invalid.clone()).is_err(), "{invalid}");
        }
    }

    #[test]
    fn the_dedupe_key_is_the_query_itself() {
        let one = Request { q: Some("boleto".into()), chat: Some("5511999999999@lid".into()), ..request("search") };
        let same = one.clone();
        let other_q = Request { q: Some("boleta".into()), ..one.clone() };
        let other_limit = Request { limit: Some(5), ..one.clone() };
        let other_op = Request { op: "read".into(), q: None, ..one.clone() };
        assert_eq!(one.dedupe_key(), same.dedupe_key(), "the same question is one job");
        assert_ne!(one.dedupe_key(), other_q.dedupe_key());
        assert_ne!(one.dedupe_key(), other_limit.dedupe_key(), "a different limit is a different answer");
        assert_ne!(one.dedupe_key(), other_op.dedupe_key());
        assert_eq!(one.dedupe_key().len(), 64, "sha256, hex");
        // A request that does not validate still has one stable key (a repeated bad call is not two).
        let bad = request("nope");
        assert_eq!(bad.dedupe_key(), bad.clone().dedupe_key());
    }

    #[test]
    fn the_payload_round_trips_and_a_foreign_payload_is_malformed() {
        let verified = Request {
            chat: Some("120363000000000001@g.us".into()),
            id: Some("3EB0ABCDEF".into()),
            ..request("download")
        }
        .validate()
        .unwrap();
        let payload = verified.to_request().encode();
        let back = Request::decode(&payload).unwrap();
        assert_eq!(back.validate().unwrap(), verified);
        assert_eq!(Request::decode(b"not json").unwrap_err().code, "malformed_job");
    }

    #[test]
    fn a_refusal_names_the_tool_and_never_echoes_the_query() {
        let refusal = refusal(Op::Search, "empty_query", "a search needs q, chat, kind or from");
        assert_eq!(refusal["ok"], false);
        assert_eq!(refusal["error"], "whatsapp_search_empty_query");
        assert_eq!(refusal["effect"], "none");
        let detail = Refusal::new("bad_query", "segredo-do-operator");
        assert_eq!(detail.error(Op::Download), "whatsapp_download_bad_query");
        assert_eq!(detail.detail, "segredo-do-operator");
    }

    #[test]
    fn a_big_answer_loses_its_tail_and_says_so() {
        let hits: Vec<serde_json::Value> = (0..500)
            .map(|i| serde_json::json!({"chat": "5511999999999@lid", "id": format!("3EB0{i:04}"), "text": "x".repeat(MAX_TEXT_CHARS)}))
            .collect();
        let answer = answer(Op::Search, serde_json::json!({"hits": hits, "count": 500, "limit": SEARCH_MAX}));
        let bytes = serde_json::to_vec(&answer).unwrap();
        assert!(bytes.len() <= MAX_RESULT_BYTES, "{} bytes", bytes.len());
        assert_eq!(answer["truncated"], true);
        assert_eq!(answer["ok"], true);
        let kept = answer["hits"].as_array().unwrap().len();
        assert!(kept < 500 && kept > 0, "kept {kept}");
        assert_eq!(answer["count"], kept, "the count is what the answer carries");
        assert_eq!(answer["op"], "search");
    }

    #[test]
    fn a_small_answer_is_untouched() {
        let answer = answer(Op::Read, serde_json::json!({"messages": [{"id": "3EB01"}], "count": 1}));
        assert!(answer.get("truncated").is_none());
        assert_eq!(answer["messages"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn a_download_manifest_round_trips() {
        let manifest = Download {
            chat: "5511999999999@lid".into(),
            id: "3EB0ABCDEF".into(),
            kind: "image".into(),
            mime: "image/jpeg".into(),
            filename: "IMG-0001.jpg".into(),
            sha256: "ab".repeat(32),
            bytes: 1024,
            chunks: 1,
            path: None,
        };
        assert_eq!(Download::decode(&manifest.encode()).unwrap(), manifest);
        assert!(Download::decode(b"\x00").is_none());
    }

    /// A refusal that names no way forward sends a model looking for one. This one names the cap, the size,
    /// and the exact next call - the difference between a dead end and a dead end with a door.
    #[test]
    fn the_too_large_refusal_names_the_next_call() {
        let answer = download_too_large_answer(4_300_000);
        assert_eq!(answer["ok"], false, "{answer}");
        assert_eq!(answer["error"], "whatsapp_download_download_too_large", "{answer}");
        assert_eq!(answer["size"], 4_300_000, "{answer}");
        assert_eq!(answer["max_bytes"], MAX_DOWNLOAD_BYTES, "{answer}");
        let next = answer["next"].as_str().unwrap_or_default();
        assert!(next.contains("wa services enable wa-whatsapp"), "the exact command: {next}");
        assert!(next.contains("path"), "and what the same call answers afterwards: {next}");
    }

    #[test]
    fn a_download_header_says_which_attempt_a_chunk_belongs_to() {
        let header = download_header(42);
        assert_eq!(download_header_job(&header), Some(42));
        // A payload chunk is not a header, and neither is a truncated one.
        assert_eq!(download_header_job(&[0u8; 32]), None);
        assert_eq!(download_header_job(&header[..8]), None);
        // Two attempts are distinguishable, which is the whole point (progress is append-only).
        assert_ne!(download_header_job(&download_header(7)), download_header_job(&download_header(8)));
    }

    #[test]
    fn what_is_worth_retrying_is_named() {
        for reason in ["not_connected", "download:timeout", "progress:again", "kv failed"] {
            assert!(retryable(reason), "{reason} is worth another attempt");
        }
        for reason in ["not_indexed", "no_media", "not_downloadable", "deleted", "download_too_large", "bad_chat", "chat_and_id_required"] {
            assert!(!retryable(reason), "{reason} can never succeed on a retry");
        }
    }

    #[test]
    fn an_exact_message_needs_a_chat_and_an_id_and_has_a_tool_name() {
        let exact = Request { op: "message".into(), chat: Some("5511999999999@lid".into()), id: Some("3EB0ABCD".into()), ..Request::default() };
        let verified = exact.validate().expect("an exact message is a valid request");
        assert_eq!((verified.op, verified.limit), (Op::Message, 1));
        let missing_id = Request { op: "message".into(), chat: Some("5511999999999@lid".into()), ..Request::default() };
        assert_eq!(missing_id.validate().unwrap_err().code, "chat_and_id_required");
        let missing_chat = Request { op: "message".into(), id: Some("3EB0ABCD".into()), ..Request::default() };
        assert_eq!(missing_chat.validate().unwrap_err().code, "chat_and_id_required");
        assert_eq!(Op::Message.tool(), "whatsapp_message");
        assert_eq!(Op::parse_tool("whatsapp_message"), Some(Op::Message));
        assert_eq!(Op::parse("message"), Some(Op::Message));
    }

    #[test]
    fn a_backfill_names_a_chat_or_none_and_is_bounded() {
        // No chat: every op's other required arguments stay required, but backfill's chat is optional.
        let all = Request { op: "backfill".into(), ..Request::default() };
        let verified = all.validate().expect("a backfill without a chat is a valid request");
        assert_eq!((verified.op, verified.limit), (Op::Backfill, BACKFILL_DEFAULT));
        assert!(verified.chat.is_none());

        // The count is clamped at the top (a million is a phone that has to answer for an hour) and
        // zero means "the default", the same way it does for a page size.
        let huge = Request { op: "backfill".into(), limit: Some(1_000_000), ..Request::default() };
        assert_eq!(huge.validate().unwrap().limit, BACKFILL_MAX);
        let zero = Request { op: "backfill".into(), limit: Some(0), ..Request::default() };
        assert_eq!(zero.validate().unwrap().limit, BACKFILL_DEFAULT);

        // A named chat is validated by the same exact-JID rule the send path uses.
        let named = Request { op: "backfill".into(), chat: Some("5511999999999@lid".into()), ..Request::default() };
        assert_eq!(named.validate().unwrap().chat.clone(), Some("5511999999999@lid".to_string()));
        let bad = Request { op: "backfill".into(), chat: Some("5511999999999".into()), ..Request::default() };
        assert_eq!(bad.validate().unwrap_err().code, "bad_chat");

        // The tool names are the catalogue's, in both directions.
        assert_eq!(Op::Backfill.tool(), "whatsapp_backfill");
        assert_eq!(Op::parse_tool("whatsapp_backfill"), Some(Op::Backfill));
        assert_eq!(Op::parse("backfill"), Some(Op::Backfill));
    }

    #[test]
    fn a_backfill_payload_round_trips_and_its_dedupe_key_covers_the_count() {
        let verified = Request {
            op: "backfill".into(),
            chat: Some("120363000000000001@g.us".into()),
            limit: Some(120),
            ..Request::default()
        }
        .validate()
        .unwrap();
        let back = Request::decode(&verified.to_request().encode()).unwrap();
        assert_eq!(back.validate().unwrap(), verified);
        // Asking for 120 messages is a different question from asking for 50.
        let smaller = Request { limit: Some(50), ..verified.to_request() }.validate().unwrap();
        assert_ne!(verified.dedupe_key(), smaller.dedupe_key());
        assert_eq!(verified.dedupe_key(), verified.clone().dedupe_key(), "the same question is one job");
    }

    #[test]
    fn a_backfill_answer_lists_what_was_asked_for_and_never_a_message() {
        let chats = vec![
            BackfillChat {
                chat: "120363000000000001@g.us".into(),
                count: 50,
                oldest_id: "3EB0ABCDEF".into(),
                oldest_ts: 1_760_000_000_000,
            },
            BackfillChat { chat: "5511999999999@lid".into(), count: 50, oldest_id: String::new(), oldest_ts: 0 },
        ];
        let body = backfill_answer(chats.clone(), "one chat has no history yet");
        let settled = answer(Op::Backfill, body);
        assert_eq!(settled["ok"], true);
        assert_eq!(settled["op"], "backfill");
        assert_eq!(settled["count"], 2);
        assert_eq!(settled["chats"].as_array().unwrap().len(), 2);
        assert_eq!(settled["chats"][0]["oldest_id"], "3EB0ABCDEF");
        assert_eq!(settled["note"], "one chat has no history yet");
        // An empty note is not a field at all, so a caller cannot mistake it for a reason.
        let quiet = answer(Op::Backfill, backfill_answer(chats, ""));
        assert!(quiet.get("note").is_none());
        assert_eq!(quiet["count"], 2);
    }

    #[test]
    fn the_dedupe_key_is_scoped_to_the_build_that_answers_it() {
        // A retried call reads the same job only while the same build answers it. The key carried the
        // request alone until 13/11, so a job that died on the previous component build was replayed to
        // every later call (`whatsapp_contacts_bad_op`, `state: dead`) long after the component that
        // knows the op was installed - `wa:queue` answers a repeated key with the job that carries it,
        // whatever state that job is in.
        let laura = || Request { op: "contacts".into(), q: Some("Laura".into()), ..Default::default() };
        let one = laura().validate().expect("a contacts question");
        assert_eq!(one.dedupe_key_in("build-a"), one.dedupe_key_in("build-a"), "stable inside one build");
        assert_ne!(one.dedupe_key_in("build-a"), one.dedupe_key_in("build-b"), "a new build is a new job");
        assert_eq!(one.dedupe_key(), one.dedupe_key_in(""), "the unscoped key is the empty build's");
        // And the request still discriminates: two questions are two keys in the same build.
        let bruno = Request { op: "contacts".into(), q: Some("Bruno".into()), ..Default::default() }.validate().unwrap();
        assert_ne!(one.dedupe_key_in("build-a"), bruno.dedupe_key_in("build-a"));
    }

    #[test]
    fn a_slow_answer_offers_the_id_and_the_same_question() {
        let answer = slow(Op::Read, 42, "ready");
        assert_eq!(answer["error"], "whatsapp_read_slow");
        assert_eq!(answer["state"], "queued");
        assert_eq!(answer["id"], 42);
        assert_eq!(answer["retry"], true);
        assert_eq!(state_word("done"), "done");
    }

    /// The registry is the op set and its effect classes said out loud, built from `Op::ALL` and
    /// `Op::effect` - so it cannot disagree with either, and a new variant appears in it by existing.
    /// This is the document the `wa:whatsapp@0.2.0` world's `ops.registry` returns.
    #[test]
    fn the_registry_lists_every_op_with_its_effect_class() {
        let doc = registry();
        assert_eq!(doc["ok"], true);
        assert_eq!(doc["op"], "ops");
        let ops = doc["ops"].as_array().expect("a list of ops");
        assert_eq!(ops.len(), Op::ALL.len(), "one entry per op, no more, no fewer");
        for (entry, op) in ops.iter().zip(Op::ALL.iter()) {
            assert_eq!(entry["name"], op.as_str(), "the order and the words are `Op::ALL`'s");
            let expected = match op.effect() {
                Effect::ReadOnly => "read-only",
                Effect::Network => "network",
                Effect::WritesFiles => "writes-files",
            };
            assert_eq!(entry["effect"], expected, "{} carries its own class", op.as_str());
            assert!(!summary(*op).is_empty(), "{} has a line for an operator", op.as_str());
            assert_eq!(entry["summary"], summary(*op));
        }
        // The classes the doors rely on, counted: a change here is a change to what a sandbox joins.
        let count = |want: &str| ops.iter().filter(|e| e["effect"] == want).count();
        assert_eq!(count("read-only"), 6, "six index reads ride the read-only door");
        assert_eq!(count("network"), 1, "backfill is the one that asks the phone");
        assert_eq!(count("writes-files"), 1, "download is the one whose answer is a file");
    }

    /// A plain date is that day's UTC midnight, and the two epoch forms mean what they always meant. The
    /// refusal for anything else is `TIME_FORMS`, which the next row pins.
    #[test]
    fn a_time_may_be_an_epoch_or_a_date() {
        assert_eq!(parse_time("2026-11-01"), Some(1_793_491_200_000), "a date is midnight UTC");
        assert_eq!(parse_time("1760000000"), Some(1_760_000_000_000), "seconds become milliseconds");
        assert_eq!(parse_time("1760000000000"), Some(1_760_000_000_000), "milliseconds stay milliseconds");
        assert_eq!(parse_time(" 2026-11-01 "), Some(1_793_491_200_000), "surrounding space is not the caller's problem");
        assert_eq!(parse_time("last tuesday"), None);
        assert_eq!(parse_time("01/11/2026"), None, "a form this seam does not take is not guessed at");
        assert_eq!(parse_time("2026-13-01"), None, "a month the calendar does not have");
        assert_eq!(parse_time("2026-11-31"), None, "November has 30 days: an impossible day is not rolled into December");
        assert_eq!(parse_time("2028-02-29"), Some(1_835_395_200_000), "a leap day exists");
        assert_eq!(parse_time("2027-02-29"), None, "and the same day does not exist a year later");
    }

    /// A payload that carries a date arrives as milliseconds, and one that carries something unreadable
    /// is refused BY NAME with the forms - not with a deserializer's sentence, and not as a whole-payload
    /// `malformed_job` when only one field is wrong.
    #[test]
    fn a_bad_time_is_refused_by_name_with_the_forms() {
        let request: Request = serde_json::from_value(serde_json::json!({"op": "search", "q": "x", "since": "2026-11-01"})).expect("a date is a time");
        assert_eq!(request.since, Some(1_793_491_200_000));
        assert_eq!(request.validate().unwrap().since, Some(1_793_491_200_000), "and it survives validate");

        let payload = serde_json::to_vec(&serde_json::json!({"op": "search", "q": "x", "since": "last tuesday"})).unwrap();
        let refusal = Request::decode(&payload).expect_err("a word is not a time");
        assert_eq!(refusal.code, "bad_since");
        assert!(refusal.detail.contains("YYYY-MM-DD"), "the refusal names the forms: {}", refusal.detail);

        let payload = serde_json::to_vec(&serde_json::json!({"op": "search", "q": "x", "until": "01/11/2026"})).unwrap();
        assert_eq!(Request::decode(&payload).expect_err("not a time").code, "bad_until");
    }
}
