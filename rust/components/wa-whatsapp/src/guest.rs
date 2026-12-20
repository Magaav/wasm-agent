//! WhatsApp linked-device client as a service component on `wa:kernel@0.2`.
//!
//! whatsapp-rust's protocol core, with everything that touches the outside world supplied by the
//! host: the websocket (`wa:kernel/websocket`, TLS in the host), HTTP (`wa:kernel/http`), the
//! recognizer (`wa:kernel/speech`), the OCR reader (`wa:kernel/vision`), the store
//! (`wa:kernel/kv`), the clock (WASI 0.3
//! `monotonic-clock.wait-for`) and stop (`wa:kernel/lifecycle`).
//!
//! Native async: there is no reactor and no polling loop over host I/O. The inbound frames are a
//! `stream<list<u8>>` the socket task awaits, an exchange is one `http.send`, the recognizer yields
//! a segment stream plus one transcript future, and a timer is an awaited `wait-for`. The one
//! executor left is the set the protocol crate insists on (`Runtime::spawn` returns an
//! `AbortHandle`), and it is a plain `FuturesUnordered` joined with the main loop.
//!
//! Milestone 1: pair (by code when `pair_phone` is configured, else QR), connect, receive. The log
//! carries the pairing code, connection state, counts and a state word - never content, and never an
//! identity: a chat and a message id are `sha256:` marks (`privacy.rs`), never the JID or the id.
//! Store: store.rs - in-memory reads with write-through of durable state to the host (wa_kernel/kv);
//! a restart reconnects without pairing again.
//!
//! The crate is split so the decisions can be tested on the host: `queue` (freshness, retry, the
//! express lane), `posting` (allowlist gate, holds, chunks, edit pacing), `alerts` (own-chat log,
//! group titles) and `holds` (chats held until a revoke is proven) are pure logic with no host call
//! and no wasm target requirement; everything else (`guest`, `store`) needs the wasm32-wasip2
//! bindings and is compiled only for that target, so `cargo test` runs the decisions natively while
//! `cargo build --target wasm32-wasip2` builds the component.
use crate::notices::{Ledger, Notice, Tombstone};
use crate::wa::kernel::types::Error as KError;
use crate::wa::kernel::{drain, http as khttp, kv as kkv, lifecycle, speech, vision, websocket};
use crate::wasi::clocks::monotonic_clock;
use crate::index::{self, Store as IndexStore};
use crate::record::{self, Record};
use crate::{alerts, export, exports, health, history, ocr, outbox, posting, privacy, queue, recognize, store, telemetry};
use wa_whatsapp_index as seam;
use async_trait::async_trait;
use bytes::Bytes;
use futures::stream::{FuturesUnordered, Stream, StreamExt};
use std::cell::RefCell;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::{Duration, Instant};
use wacore::net::{DisconnectReason, HttpClient, HttpRequest, HttpResponse, Transport, TransportEvent, TransportFactory, WHATSAPP_WEB_ORIGIN, WHATSAPP_WEB_WS_URL};
use wacore::runtime::{AbortHandle, Runtime};

thread_local! {
    static STARTED: Instant = Instant::now();
}
/// Every log line carries seconds since start, so connection events can be ordered and timed.
macro_rules! say {
    ($($arg:tt)*) => {{
        let t = STARTED.with(|s| s.elapsed().as_secs_f32());
        println!("[{t:8.2}s] {}", format!($($arg)*));
    }};
}

// ---- the tasks: what the protocol crate spawns, polled by the runtime ------------------------

type Task = Pin<Box<dyn Future<Output = ()>>>;

thread_local! {
    /// Where a spawned task goes. Set once `serve` starts the driver; a spawn before that (there is
    /// none) is dropped rather than run on another thread.
    static TASKS: RefCell<Option<futures::channel::mpsc::UnboundedSender<Task>>> = const { RefCell::new(None) };
}

fn spawn_task(task: Task) {
    TASKS.with(|cell| {
        if let Some(inbox) = cell.borrow().as_ref() {
            if inbox.unbounded_send(task).is_err() {
                say!("task dropped: the driver is gone");
            }
        }
    });
}

/// The driver: every task the protocol crate spawned, plus everything the pipeline spawns. This is
/// the whole of the guest's scheduling - there is no timer list and no I/O wake list any more,
/// because a task that waits is parked by the runtime.
struct Tasks {
    inbox: futures::channel::mpsc::UnboundedReceiver<Task>,
    running: FuturesUnordered<Task>,
}

impl Tasks {
    fn start() -> Tasks {
        let (inbox_tx, inbox) = futures::channel::mpsc::unbounded();
        TASKS.with(|cell| *cell.borrow_mut() = Some(inbox_tx));
        Tasks { inbox, running: FuturesUnordered::new() }
    }
}

impl Future for Tasks {
    type Output = ();

    fn poll(self: Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<()> {
        let me = self.get_mut();
        loop {
            let mut took = false;
            while let std::task::Poll::Ready(Some(task)) = Pin::new(&mut me.inbox).poll_next(cx) {
                me.running.push(task);
                took = true;
            }
            match me.running.poll_next_unpin(cx) {
                std::task::Poll::Ready(Some(())) => continue,
                std::task::Poll::Ready(None) => {
                    // Nothing running: the inbox registered its waker above, so a new task wakes us.
                    let _ = took;
                    return std::task::Poll::Pending;
                }
                std::task::Poll::Pending => return std::task::Poll::Pending,
            }
        }
    }
}

/// `wasi:clocks/monotonic-clock@0.3.0.wait-for`: the timer the runtime suspends the task on. This
/// replaces the 0.1 guest's timer list, its waker bookkeeping and its 5 ms nap.
async fn wait(for_: Duration) {
    monotonic_clock::wait_for(for_.as_nanos() as u64).await;
}

// ---- transcription pipeline ------------------------------------------------------------------
// A voice note: queue (queue.rs: freshness, retry, one at a time) -> media download (host HTTP) ->
// kernel recognizer (wa:kernel/speech: a segment stream and one transcript future) -> posting
// policy (posting.rs: allowlist, holds, chunks, post-then-edit) -> own-chat alerts for anything
// given up (alerts.rs). Logged with metadata only - never the text. Posting is off unless the
// configuration says `post_transcripts: true` AND the chat is in `post_allow`.

use whatsapp_rust::waproto::buffa::Message as _;
use whatsapp_rust::waproto::whatsapp as wap;
use wacore::appstate::hash::HashState;
use wacore::proto_helpers::{MessageBuilderExt, MessageExt};
use whatsapp_rust::wacore_binary::jid::JidExt;

struct AudioJob {
    chat: whatsapp_rust::Jid,
    sender: whatsapp_rust::Jid,
    /// The sender's other address (PN<->LID), when the envelope carried it; author proof uses it.
    sender_alt: String,
    id: String,
    title: String,
    /// The message is our own (echo of our own voice note): its revoke needs no author proof.
    own: bool,
    sent_ms: i64,
    received_ms: i64,
    /// The whole received message, quoted by the transcript (the audio bubble above the reply).
    message: Arc<wap::Message>,
    audio: wap::message::AudioMessage,
}

/// One name the phone told this node about, handed from the app-state event handler to the pipeline.
///
/// Two kinds, because WhatsApp sends them two ways: an address-book contact action (`ContactUpdate`, the
/// full sync a newly linked device gets and every change later) and a push-name change
/// (`PushNameUpdate`, the contact renaming themselves).
enum ContactJob {
    /// The address book's own entry for one contact: their saved name and the addresses and number it
    /// maps to (`index::set_contact`).
    Address {
        contact: index::AddressBookContact,
        /// The action came from a full-sync snapshot of the collection rather than from a live change:
        /// it is the proof `ix/ab/full` records, that the whole book has actually been received.
        full: bool,
    },
    /// A push name a contact changed to, for a chat the index already knows (`index::set_push_name`).
    PushName { chat: String, name: String, at: i64 },
}

/// Bring the phone's address book into the index: one supervised attempt, run from the main loop.
///
/// A linked device is sent the phone's contact catalogue as app-state mutations (the `contact` actions
/// in the `regular` collection) when it PAIRS, and never again unless it asks. So a node that was paired
/// before this build kept any contact names has to ask, and the 13/11 fix was that one request.
///
/// 14/11 showed the request alone is not enough, twice over:
///
/// * The store persists the collection's VERSION (`ver/regular`, through `store.rs`'s `AppSyncStore`)
///   and never its records, so after a restart the version says v9 while nothing of v9 is in memory.
///   `wacore`'s `snapshot_is_stale` then drops the answer - `"incoming v9 <= persisted v9"` - and no
///   contact action is ever dispatched. `index::advance_address_book` resets that ONE collection's
///   persisted version to zero in that case, which is a full app-state resync of it and of nothing else
///   (no device record, no sync key, no pairing is reachable from [`AppState`]), so the snapshot that
///   follows is applied as a fresh baseline.
/// * `process_sync_task` returns `()` and may return WITHOUT contacting the server: a collection another
///   sync already holds answers `EquivalentSyncInFlight` and returns at `debug!`, and a connection that
///   cannot reach the server yet answers `Deferred`. The 14/11 night deploy logged
///   `whole address book requested from the phone (once per store)` and then nothing at all for 25
///   minutes, with `address_book: 0`. So a request is not an answer, and this loop VERIFIES instead of
///   trusting: it asks again on a timer while `ix/ab/full` (the index received the book) is unset, and
///   it names the two states that must not be silent - no app-state key, and the budget spent.
async fn address_book_tick(state: &mut AddressBookRun, connected: bool) {
    if !connected {
        // A dropped connection clears the holder that skipped the request, so the next one starts with
        // a fresh budget. What is durable is `ix/ab/full`: a store that has the book asks nothing.
        state.settled = false;
        state.reset_performed = false;
        state.next_at = Instant::now();
        state.budget_cleared = false;
        return;
    }
    if state.settled || Instant::now() < state.next_at {
        return;
    }
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else { return };
    if !state.budget_cleared {
        // Best effort: a refused write only means this connection retries after the previous budget.
        let _ = index::clear_address_attempts(&IndexKv).await;
        state.budget_cleared = true;
    }
    let app = AppState(client);
    let step = match index::advance_address_book(&IndexKv, &app, &mut state.reset_performed).await {
        Ok(step) => step,
        Err(reason) => {
            // Not fatal and not silent: the next tick tries again with the same facts.
            say!("index: address book state unreadable reason={reason}");
            state.next_at = Instant::now() + ADDRESS_RETRY;
            return;
        }
    };
    match step {
        index::AddressBookStep::Requested { attempts, reset } => {
            // The count the operator sees in a `contacts` answer is `index.address_book`: carrying it here
            // is what makes a recovery visible as a number that moves.
            let (held, _) = index::address_count(&IndexKv, index::COUNT_CAP).await.unwrap_or((0, false));
            if reset {
                say!("index: app-state version reset for {} and the full snapshot requested (attempt {attempts}, address-book rows held: {held})", index::CONTACT_COLLECTION);
            } else {
                say!("index: full {} snapshot requested from the phone (attempt {attempts}, address-book rows held: {held})", index::CONTACT_COLLECTION);
            }
            // Nothing has been counted for an answer that has not arrived.
            let _ = take_actions();
            // The sent request is not the received book. Ask again on a timer until `ix/ab/full` says it
            // arrived, which is the whole reason this is a loop and not one call at connect time.
            state.next_at = Instant::now() + ADDRESS_RETRY;
        }
        index::AddressBookStep::Received => {
            state.settled = true;
            let (held, _) = index::address_count(&IndexKv, index::COUNT_CAP).await.unwrap_or((0, false));
            say!("index: {} synced and the index holds {held} address-book row(s)", index::CONTACT_COLLECTION);
        }
        index::AddressBookStep::Synced { version } => {
            state.settled = true;
            // ONLY what was observed, and explicitly not what it might mean. The 14/11 deploy turned this
            // exact state into "this account has none on the phone" and was wrong about an operator whose
            // phone had his wife saved: a version moving is not evidence about an address book.
            let (kinds, total) = take_actions();
            say!(
                "index: {} synced to v{version} on this connection; app-state action events observed since the request: {total} ({kinds}), and `contact` was not among them; `lid_contact` is not dispatched by whatsapp-rust so it is not counted here, and this says nothing about the phone's own address book",
                index::CONTACT_COLLECTION
            );
        }
        index::AddressBookStep::KeysMissing => {
            // Said once, by name, instead of the silence the 14/11 deploy produced. Nothing this node can
            // do about it either: the key is shared by the phone, and asking again would not produce it.
            state.settled = true;
            say!("index: app-state sync key missing for {}; no saved contact can be read until the phone shares it", index::CONTACT_COLLECTION);
        }
        index::AddressBookStep::Exhausted { attempts } => {
            state.settled = true;
            say!("index: {} not received after {attempts} request(s) on this connection; asking again on the next connection", index::CONTACT_COLLECTION);
        }
    }
}

/// One app-state action event observed, counted under the protocol's own action name.
fn count_action(name: &'static str) {
    ABOOK_ACTIONS.with(|counts| *counts.borrow_mut().entry(name).or_default() += 1);
}

/// The action name of one dispatched app-state event - what the mutation's index starts with, and what a
/// sync report calls it. `whatsapp-rust` dispatches per action type; anything it does not dispatch
/// (`lid_contact` today) cannot be named here, which is why the report says so rather than showing a zero.
fn action_name(event: &whatsapp_rust::types::events::Event) -> &'static str {
    use whatsapp_rust::types::events::Event;
    match event {
        Event::PinUpdate(_) => "pin",
        Event::MuteUpdate(_) => "mute",
        Event::ArchiveUpdate(_) => "archive",
        Event::StarUpdate(_) => "star",
        Event::MarkChatAsReadUpdate(_) => "mark_chat_as_read",
        Event::DeleteChatUpdate(_) => "delete_chat",
        Event::ClearChatUpdate(_) => "clear_chat",
        Event::UserStatusMuteUpdate(_) => "user_status_mute",
        Event::DeleteMessageForMeUpdate(_) => "delete_message_for_me",
        Event::LabelEditUpdate(_) => "label_edit",
        Event::LabelAssociationUpdate(_) => "label_association",
        _ => "other",
    }
}

/// What has been observed since the last request: `name=count` pairs, and the total.
///
/// Exactly what was counted and nothing else. The caller's line states which collection was asked, which
/// version it synced to and that no `contact` action was among the events - never what the phone's
/// address book contains, which this cannot see.
fn take_actions() -> (String, u32) {
    ABOOK_ACTIONS.with(|counts| {
        let mut counts = counts.borrow_mut();
        let total: u32 = counts.values().sum();
        let text = if counts.is_empty() {
            "none".to_string()
        } else {
            counts.iter().map(|(name, count)| format!("{name}={count}")).collect::<Vec<_>>().join(", ")
        };
        counts.clear();
        (text, total)
    })
}

/// How long to wait between attempts at the contact collection: long enough for the answer to a
/// full-sync request to arrive and be applied, short enough that a skipped request is retried while the
/// operator is still watching the same minute.
const ADDRESS_RETRY: Duration = Duration::from_secs(20);

/// This connection's progress at bringing the address book in.
struct AddressBookRun {
    /// Nothing more is owed for this connection: the book arrived, the account has none, the key is
    /// missing, or the budget is spent. Cleared when the connection drops.
    settled: bool,
    /// Whether THIS connection reset the collection's version, which is what makes a version above zero
    /// mean "it synced back" instead of "it is still hidden".
    reset_performed: bool,
    /// When to look again.
    next_at: Instant,
    /// Whether the per-connection attempt budget was cleared.
    budget_cleared: bool,
}

impl AddressBookRun {
    fn new() -> AddressBookRun {
        AddressBookRun { settled: false, reset_performed: false, next_at: Instant::now(), budget_cleared: false }
    }
}

/// The app-state store as the address book sees it.
///
/// A newtype over the client rather than a handle to `whatsapp_rust`'s backend, so the calls
/// `index::advance_address_book` is allowed to make are the only ones it CAN make: the device record,
/// the pairing and every other collection stay out of reach, which is what makes "this recovers the
/// address book and cannot touch the identity or the pairing" a property of the code.
struct AppState(Arc<whatsapp_rust::Client>);

impl index::AddressBookAppState for AppState {
    fn persisted_version(&self, collection: &str) -> impl std::future::Future<Output = Result<u64, String>> {
        let backend = self.0.persistence_manager().backend();
        // Owned before the future: the returned future may not borrow its argument.
        let collection = collection.to_string();
        async move {
            backend
                .get_version(&collection)
                .await
                .map(|state| state.version)
                .map_err(|error| format!("app state version: {error}"))
        }
    }

    fn reset_collection(&self, collection: &str) -> impl std::future::Future<Output = Result<(), String>> {
        let backend = self.0.persistence_manager().backend();
        let collection = collection.to_string();
        async move {
            // Version zero is what `snapshot_is_stale` reads as "nothing persisted, so any snapshot
            // applies". The mutation MACs of the collection go with it, because the baseline they were
            // anchored to is being replaced: `wacore` clears them for the same reason on its own
            // snapshot path, and a leftover index->value entry would corrupt the next patch's ltHash.
            backend
                .set_version(&collection, HashState::default())
                .await
                .map_err(|error| format!("app state version reset: {error}"))?;
            backend
                .clear_mutation_macs(&collection)
                .await
                .map_err(|error| format!("app state mutation macs: {error}"))
        }
    }

    fn has_sync_keys(&self) -> impl std::future::Future<Output = Result<bool, String>> {
        let backend = self.0.persistence_manager().backend();
        async move {
            // The id of the most recent sync key: its absence means NO key at all, which is the state
            // that turns every snapshot into an undecodable blob. A key that exists but is not the one a
            // snapshot names is handled by `whatsapp_rust` itself (it requests the missing key from the
            // phone); what it cannot recover from, and what this answers, is having none.
            backend
                .get_latest_sync_key_id()
                .await
                .map(|id| id.is_some())
                .map_err(|error| format!("app state keys: {error}"))
        }
    }

    fn request_full_sync(&self, collection: &str) -> impl std::future::Future<Output = Result<(), String>> {
        let client = self.0.clone();
        let collection = collection.to_string();
        async move {
            // The collection this request names comes from one place (`index::contact_patch_name`), so it
            // cannot disagree with the collection this node keeps the book for. The 05:50 deploy is the
            // reason: this match used to answer `Regular` for `CONTACT_COLLECTION`, so every request went
            // out for the collection that carries pins and archives, and the answer was dropped as stale.
            if collection != index::CONTACT_COLLECTION {
                return Err(format!("unknown app state collection: {collection}"));
            }
            let name = index::contact_patch_name();
            // The one public way to send the app-state sync IQ. It applies whatever the server answers
            // through the library's own path - keys, MACs, ltHash, and the `ContactUpdate` events this
            // index reads - so there is no second decoder to disagree with it. It can also return
            // without sending anything, which is why the caller verifies by effect and asks again.
            let task = whatsapp_rust::sync_task::MajorSyncTask::AppStateSync { name, full_sync: true };
            client.process_sync_task(task).await;
            Ok(())
        }
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(text: &str) -> Option<Vec<u8>> {
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(text.get(i..i + 2)?, 16).ok()).collect()
}

/// The queue payload as it survives a restart: the message as protobuf bytes (it is what the
/// download and the quote need), and the metadata the pipeline logs. A record that does not read
/// back is dropped by the queue, never guessed.
impl queue::Persist for AudioJob {
    fn save(&self) -> serde_json::Value {
        serde_json::json!({
            "chat": self.chat.to_string(),
            "sender": self.sender.to_string(),
            "sender_alt": self.sender_alt,
            "id": self.id,
            "title": self.title,
            "own": self.own,
            "sent_ms": self.sent_ms,
            "received_ms": self.received_ms,
            "message": hex(&self.message.encode_to_vec()),
        })
    }

    fn load(v: &serde_json::Value) -> Option<Self> {
        // Not `chat::jid` on purpose: this chat came off the wire (an already-received message), it is
        // never a caller's request, and it is only used to fetch that message's own media and to quote
        // it. The exact-JID rule is the *query/send* contract; applying it here would drop a queued
        // transcription of a chat the client can address but a caller may not name (a hosted LID), and a
        // restart must not lose work this component already accepted.
        let chat: whatsapp_rust::Jid = v["chat"].as_str()?.parse().ok()?;
        let sender: whatsapp_rust::Jid = v["sender"].as_str().and_then(|s| s.parse().ok()).unwrap_or_else(|| chat.clone());
        let message = wap::Message::decode_from_slice(&unhex(v["message"].as_str()?)?).ok()?;
        let audio = message.audio_message.as_option()?.clone();
        Some(AudioJob {
            chat,
            sender,
            sender_alt: v["sender_alt"].as_str().unwrap_or("").to_string(),
            id: v["id"].as_str()?.to_string(),
            title: v["title"].as_str().unwrap_or("").to_string(),
            own: v["own"].as_bool().unwrap_or(false),
            sent_ms: v["sent_ms"].as_i64().unwrap_or(0),
            received_ms: v["received_ms"].as_i64().unwrap_or(0),
            message: Arc::new(message),
            audio,
        })
    }
}

enum Outcome {
    Done,
    Retry(String),
    Permanent(String),
}

thread_local! {
    /// App-state action events observed since the last request for the contact collection, by the action
    /// name the protocol uses (`contact`, `pin`, `archive`, ...).
    ///
    /// It exists because a version moving says nothing about what a snapshot carried, and the 14/11 night
    /// deploy proved what guessing costs: `critical_unblock_low` was asked, no contact event arrived, and
    /// the log concluded "this account has none on the phone" about an operator whose phone had his wife
    /// saved. Only the actions `whatsapp-rust` dispatches as events can be counted; `lid_contact` is not
    /// one of them, and the line that reports these numbers says so instead of showing a zero it does not
    /// have.
    static ABOOK_ACTIONS: RefCell<std::collections::BTreeMap<&'static str, u32>> = const { RefCell::new(std::collections::BTreeMap::new()) };
    static QUEUE: RefCell<queue::AudioQueue<AudioJob>> = RefCell::new(queue::AudioQueue::new(queue::Policy::default()));
    static COMPLETIONS: RefCell<Vec<(queue::Item<AudioJob>, Outcome)>> = const { RefCell::new(Vec::new()) };
    static ALERTS: RefCell<alerts::AlertBook> = RefCell::new(alerts::AlertBook::default());
    static ALERT_SENDING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// Chat holds and message fences derived from revokes/edits (holds.rs); persisted in kv.
    /// The deletion-notice counters (and only the counters: a tombstone lives in the index, under
    /// `ix/tomb/<id>`, which is the store that sees the message arrive).
    static LEDGER: RefCell<Ledger> = RefCell::new(Ledger::new());
    /// The queue or the holds changed: write them to kv on the next tick.
    static STATE_DIRTY: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// Revoke/edit envelopes, handed over by the message handler.
    static INBOX_MUTATIONS: RefCell<Vec<Notice>> = const { RefCell::new(Vec::new()) };
    /// The connected client, for media downloads from the audio pipeline.
    static CLIENT: RefCell<Option<Arc<whatsapp_rust::Client>>> = const { RefCell::new(None) };
    /// What this instance's own bot is doing (`outbox::Bot`). Set on connect, and set to `Stopped` when
    /// the protocol task ends - the moment this instance can no longer send anything. The outbox reads
    /// it *before* claiming, and the main loop ends on it: a job is never taken by an instance that
    /// cannot send it (the 09-11 jobs 73/74 failure).
    static BOT: std::cell::Cell<outbox::Bot> = const { std::cell::Cell::new(outbox::Bot::Starting) };
    /// Audio messages handed over by the (Send) message handler, admitted by the main loop.
    static AUDIO_INBOX: RefCell<Vec<AudioJob>> = const { RefCell::new(Vec::new()) };
    /// Every message and event the handler turned into a record, indexed by the pipeline's own loop
    /// (`index.rs`): the handler must not wait on a store write, so it hands the record over. The
    /// count beside it is how many times a refused write has handed this record back.
    static INDEX_INBOX: RefCell<std::collections::VecDeque<(Record, u8)>> =
        RefCell::new(std::collections::VecDeque::new());
    /// Images the index lane wrote and the OCR lane has not read yet (`ocr.rs`). An [`OcrJob`] is the
    /// record's identity plus its attempt count, never its bytes: the image is fetched when the lane
    /// gets to it, under the same media limits the query lane's download uses, so a burst of photos
    /// costs a deque of ids and not a deque of blobs.
    static OCR_INBOX: RefCell<std::collections::VecDeque<OcrJob>> = RefCell::new(std::collections::VecDeque::new());
    /// The history syncs the event handler received and the pipeline has not indexed yet.
    ///
    /// The blob stays compressed until the drain reads it (`LazyHistorySync::stream` inflates one
    /// conversation at a time), so a queued notification costs what the wire sent and not what it
    /// decodes to. Bounded: a burst of chunks drops the oldest instead of holding an unbounded number
    /// of multi-megabyte blobs.
    static HISTORY_INBOX: RefCell<std::collections::VecDeque<whatsapp_rust::types::events::LazyHistorySync>> =
        RefCell::new(std::collections::VecDeque::new());
    /// What the phone's address book said, handed over by the app-state event handler and written by
    /// the pipeline's own loop (`index::set_contact`).
    ///
    /// It travels through an inbox for the same reason a record does: the event handler runs on the
    /// dispatch path, and one store write there would stall every message behind it. The full sync
    /// WhatsApp sends a newly linked device is one event per contact, so this is also how a hundred of
    /// them at once stay a deque of small rows instead of a hundred writes inside one dispatch.
    static CONTACTS_INBOX: RefCell<std::collections::VecDeque<ContactJob>> = RefCell::new(std::collections::VecDeque::new());
}

fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// The same clock for the recognizer's timings (`recognize::Tracker` takes milliseconds as `u64`).
fn now_u64() -> u64 {
    now_ms().max(0) as u64
}

fn tx_key(chat: &str, id: &str) -> String {
    format!("tx/{chat}/{id}")
}

async fn record(chat: &str, id: &str, value: serde_json::Value) {
    let _ = kkv::set(tx_key(chat, id).into_bytes(), value.to_string().into_bytes()).await;
}

/// Is this one message flagged deleted in the index? One read. The flag is a fact about ONE message, and
/// it is the only thing on this path that can skip work (the owner's rule of 23/11).
async fn source_deleted(chat: &str, id: &str) -> bool {
    index::load(&IndexKv, &crate::chat::storable(chat), id).await.ok().flatten().is_some_and(|record| record.deleted)
}

async fn already_handled(chat: &str, id: &str) -> bool {
    matches!(kkv::get(tx_key(chat, id).into_bytes()).await, Ok(Some(_)))
}

/// One deletion notice, applied where the messages are.
///
/// THE RULE (the owner, 23/11): a deletion is a fact about ONE MESSAGE. The index flags the message it
/// names and keeps its content, a tombstone waits for a message that has not arrived yet, and the only
/// thing this function does besides that is skip the automatic replies that were about to be posted to
/// the deleted message - one reply, never a chat, never an explicit send.
async fn apply_notice(notice: Notice) {
    let at = if notice.at_ms > 0 { notice.at_ms } else { now_ms() };
    let chat = notice.chat.clone();
    let target = notice.target.clone();
    let unmatched = match index::notice(&IndexKv, &notice).await {
        Ok(index::NoticeOutcome::Matched) => {
            LEDGER.with(|l| l.borrow_mut().matched(at));
            health::notice_matched(at);
            false
        }
        Ok(index::NoticeOutcome::Unmatched) => {
            // A deletion notice this node cannot attach to a message is a DEFECT it must not hide: it is
            // counted, named in the log by mark, and the tombstone flags the message if it ever arrives.
            let crossed = LEDGER.with(|l| {
                let mut ledger = l.borrow_mut();
                ledger.unmatched(at);
                ledger.crossed_unmatched_bound()
            });
            health::notice_unmatched(at);
            if crossed {
                // ONCE per day, not a stream: a deletion notice this node could not attach to a message is a
                // defect (`features never break silently`), and the counter that stays visible is on the
                // health line. Never a block, and never a chat hold (23/11).
                say!(
                    "notices: unmatched above bound count={} bound={}",
                    LEDGER.with(|l| l.borrow().unmatched_today),
                    crate::notices::UNMATCHED_PER_DAY
                );
            }
            say!("notice unmatched {} kind={} target={}", privacy::chat(&chat), notice.kind, privacy::id(&target));
            true
        }
        Ok(index::NoticeOutcome::Untargeted) => {
            // An owner clear names no message: there is nothing narrower than the chat to act on, and the
            // owner's rule is that a chat is never blocked. Counted, so it stays visible.
            LEDGER.with(|l| l.borrow_mut().unmatched(at));
            health::notice_unmatched(at);
            say!("notice untargeted {} kind={} owner={}", privacy::chat(&chat), notice.kind, notice.owner);
            false
        }
        Err(reason) => {
            // The store refused the write. Nothing was flagged, so nothing is counted: an unknown is not
            // a match and not a miss (the tombstone is retried when the notice is re-delivered).
            say!("notice failed {} reason={}", privacy::chat(&chat), one_line(&reason));
            return;
        }
    };
    STATE_DIRTY.with(|d| d.set(true));
    if notice.kind != "revoke" {
        return;
    }
    // The reply that was about to go out for the deleted message is skipped (one reply, by id), and the
    // transcript row says why instead of being posted under a message the sender took back.
    let forms = index::chat_forms(&IndexKv, &chat).await;
    let mut dropped = 0usize;
    for form in &forms {
        let key = format!("{form}\u{0}{target}");
        if QUEUE.with(|q| q.borrow_mut().drop_key(&key)) {
            dropped += 1;
            record(form, &target, serde_json::json!({"state": "skipped", "reason": "source_deleted"})).await;
        }
    }
    if dropped > 0 {
        say!("reply skipped {} reason=source_deleted replies={dropped}", privacy::at(&chat, &target));
        note(telemetry::Note::new("skipped").about(&chat, &target).field("stage", "admit").field("reason", "source_deleted"));
        return;
    }
    // Nothing of that id was queued: when the notice names a message this store does not hold, no waiting
    // reply can be proved to be about another message, so the pending ones from that sender are skipped
    // too. The window is the queue's own freshness window (`policy().fresh_ms`, 5 min): an older job can
    // never post anyway, and a wider window would skip replies that have nothing to do with the notice.
    if unmatched {
        let window = QUEUE.with(|q| q.borrow().policy().fresh_ms);
        let sender = notice.sender.clone();
        let skipped: Vec<String> = QUEUE.with(|q| {
            q.borrow_mut().drop_where(|key, job| {
                forms.iter().any(|form| key.starts_with(&format!("{form}\u{0}")))
                    && job.sender.to_string() == sender
                    && job.sent_ms <= at
                    && at - job.sent_ms <= window
            })
        });
        for key in &skipped {
            if let Some((form, id)) = key.split_once('\u{0}') {
                record(form, id, serde_json::json!({"state": "skipped", "reason": "source_deleted_unproven"})).await;
            }
        }
        if !skipped.is_empty() {
            say!("reply skipped {} reason=source_deleted_unproven replies={}", privacy::chat(&chat), skipped.len());
        }
        STATE_DIRTY.with(|d| d.set(true));
    }
}

/// Lift every chat hold the previous build left, and turn its message fences into deletions.
///
/// ONE LINE, ONE TIME (the owner's decision of 23/11): holds are gone, so a hold on disk is a chat that
/// stays blocked forever if nothing lifts it. The held chats are counted and dropped; a fenced message
/// id becomes the `deleted` flag of the message it names (a tombstone when the message is not here), and
/// the `fence/<id>` keys of the older builds are migrated the same way. Nothing is replayed.
async fn lift_holds() {
    let mut lifted = 0usize;
    let mut fenced: Vec<String> = Vec::new();
    if let Ok(Some(bytes)) = kkv::get(b"holds".to_vec()).await {
        let text = String::from_utf8_lossy(&bytes).into_owned();
        if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
            if let Some(held) = value["held"].as_object() {
                lifted = held.len();
            }
            if let Some(ids) = value["fence_everywhere"].as_array() {
                fenced.extend(ids.iter().filter_map(|id| id.as_str().map(str::to_string)));
            }
            if let Some(here) = value["fence_here"].as_object() {
                for ids in here.values() {
                    if let Some(ids) = ids.as_array() {
                        fenced.extend(ids.iter().filter_map(|id| id.as_str().map(str::to_string)));
                    }
                }
            }
        }
        let _ = kkv::delete(b"holds".to_vec()).await;
    }
    // The `fence/<id>` keys an older build wrote are message fences too: they become deletions.
    let mut cursor: Option<Vec<u8>> = None;
    loop {
        let Ok(page) = kkv::scan(b"fence/".to_vec(), cursor.clone(), 200).await else { break };
        if page.is_empty() {
            break;
        }
        cursor = page.last().map(|entry| entry.key.clone());
        for entry in page {
            let key = String::from_utf8_lossy(&entry.key).into_owned();
            if let Some(id) = key.strip_prefix("fence/") {
                fenced.push(id.to_string());
            }
            let _ = kkv::delete(entry.key.clone()).await;
        }
    }
    fenced.sort();
    fenced.dedup();
    for id in &fenced {
        let tombstone = Tombstone { chat: String::new(), kind: "revoke".into(), at_ms: now_ms(), by: String::new() };
        if let Ok(value) = serde_json::to_vec(&tombstone) {
            let _ = kkv::set(format!("ix/tomb/{id}").into_bytes(), value).await;
        }
    }
    if lifted > 0 || !fenced.is_empty() {
        say!("{lifted} chat holds lifted: holds were removed by the owner's decision of 23/11 (message fences became deletions: {})", fenced.len());
    }
}

/// Write the queue and the deletion-notice counters to kv (one key each). Called when they changed,
/// never per tick with nothing to say.
async fn persist_state() {
    if !STATE_DIRTY.with(|d| d.replace(false)) {
        return;
    }
    let now = now_ms();
    let queue = QUEUE.with(|q| q.borrow().snapshot(now));
    if let Ok(text) = serde_json::to_vec(&queue) {
        let _ = kkv::set(b"queue".to_vec(), text).await;
    }
    let ledger = LEDGER.with(|l| l.borrow().to_json());
    let _ = kkv::set(b"notices".to_vec(), ledger.into_bytes()).await;
}

/// Read what the last run left in kv: the deletion-notice counters and the queue. Items that were in
/// flight when the component stopped are reported, never re-posted (an unknown send is not retried).
///
/// The chat holds an earlier build kept are LIFTED here, before anything reads state: they are not a
/// thing this build can hold, and a hold left on disk would be a chat blocked for good.
async fn restore_state() {
    lift_holds().await;
    if let Ok(Some(bytes)) = kkv::get(b"notices".to_vec()).await {
        let text = String::from_utf8_lossy(&bytes).into_owned();
        let restored = Ledger::from_json(&text);
        LEDGER.with(|l| *l.borrow_mut() = restored);
        health::notices_restored(restored);
    }
    let Ok(Some(bytes)) = kkv::get(b"queue".to_vec()).await else { return };
    let Ok(snapshot) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return };
    let (report, notices) = QUEUE.with(|q| q.borrow_mut().restore(&snapshot));
    for notice in &notices {
        let (chat, id) = notice.key.split_once('\u{0}').unwrap_or((notice.key.as_str(), ""));
        say!("transcript interrupted {} reason={}", privacy::at(chat, id), notice.reason);
        note(telemetry::Note::new(note_kind(notice.kind)).about(chat, id).field("stage", "restart").field("reason", &notice.reason));
        record(chat, id, serde_json::json!({"state": notice.kind, "reason": notice.reason})).await;
        alert(chat, "", notice.kind, &notice.reason, notice.sent_ms);
    }
    say!("queue: {} restored, {} interrupted, {} dropped", report.queued, report.interrupted, report.dropped);
}

/// Queue an own-chat alert for a live voice note that ends without a posted transcript.
fn alert(chat: &str, title: &str, kind: &str, reason: &str, sent_ms: i64) {
    ALERTS.with(|a| {
        a.borrow_mut().push(alerts::Alert { chat: chat.into(), title: title.into(), kind: kind.into(), reason: reason.into(), sent_ms, at_ms: now_ms() })
    });
}

fn own_users() -> Vec<String> {
    CLIENT.with(|c| c.borrow().clone()).map(|client| [client.pn(), client.lid()].into_iter().flatten().map(|j| j.user.to_string()).collect()).unwrap_or_default()
}

fn permanent(reason: &str) -> bool {
    ["no_speech_detected", "audio_too_large", "transcript_too_long", "cross_language_translation_unsupported", "language_must_be_en_pt_auto"].iter().any(|p| reason.contains(p))
}

fn reason_of(error: &KError) -> String {
    match error {
        KError::Failed(r) | KError::Refused(r) => r.clone(),
        other => format!("{other:?}"),
    }
}

/// One machine-parseable metadata line (`telemetry.rs`): the shadow comparison reads these, and
/// they carry IDs, states, reasons and durations - never the audio's or the transcript's text.
fn note(note: telemetry::Note) {
    say!("{}", note.line());
}

/// Hand a received voice note to the queue (or settle it at once when it cannot be transcribed).
async fn admit(job: AudioJob) {
    let chat = job.chat.to_string();
    if already_handled(&chat, &job.id).await {
        return; // never transcribe or post the same voice note twice (re-delivery, restart)
    }
    let now = now_ms();
    let unsupported = if job.sent_ms <= 0 {
        Some("timestamp_unknown")
    } else if job.sent_ms > now + 300_000 {
        Some("future_timestamp_untrusted")
    } else if job.message.is_view_once() {
        Some("view_once")
    } else if job.audio.file_length.unwrap_or(0) > 20 << 20 {
        Some("audio_too_large")
    } else {
        None
    };
    let live = job.sent_ms >= now - QUEUE.with(|q| q.borrow().policy().fresh_ms);
    if let Some(reason) = unsupported {
        say!("transcript unsupported {} reason={reason}", privacy::at(&chat, &job.id));
        record(&chat, &job.id, serde_json::json!({"state": "unsupported", "reason": reason})).await;
        note(telemetry::Note::new("unsupported").about(&chat, &job.id).field("stage", "admit").field("reason", reason));
        if live && job.sent_ms > 0 {
            alert(&chat, &job.title, "unsupported", reason, job.sent_ms);
        }
        return;
    }
    // A voice note the sender already deleted is skipped, ONE message, by id: WhatsApp no longer serves
    // its media, so a decode cannot produce the content, and the reply that would have quoted it is the
    // one reply the owner's rule of 23/11 skips. Another message of that chat is untouched, and no chat
    // can block transcription any more.
    let deleted = source_deleted(&chat, &job.id).await;
    if deleted {
        let reason = "source_deleted";
        say!("transcript skipped {} reason={reason}", privacy::at(&chat, &job.id));
        record(&chat, &job.id, serde_json::json!({"state": "skipped", "reason": reason})).await;
        note(telemetry::Note::new("skipped").about(&chat, &job.id).field("stage", "admit").field("reason", reason));
        return;
    }
    let key = format!("{chat}\u{0}{}", job.id);
    let sent = job.sent_ms;
    let seconds = job.audio.seconds.unwrap_or(0);
    // The pipeline state row for this message (and, until 23/11, the author record a revoke was proved
    // against; a deletion is matched by MESSAGE ID now, so no proof is needed).
    record(&chat, &job.id, serde_json::json!({"state": "queued", "sender": job.sender.to_string(), "sender_alt": job.sender_alt, "own": job.own})).await;
    if QUEUE.with(|q| q.borrow_mut().enqueue(key, sent, seconds, job)) {
        STATE_DIRTY.with(|d| d.set(true));
    }
}

struct Posted {
    first_id: Option<String>,
    first_ms: Option<i64>,
    edits: u32,
    edit_errors: u32,
}

async fn send(client: &whatsapp_rust::Client, chat: &whatsapp_rust::Jid, body: String, context: &wap::ContextInfo) -> Result<String, String> {
    client.send_message(chat.clone(), wap::Message::text_with_context(body, context.clone())).await.map(|r| r.message_id).map_err(|e| e.to_string())
}

/// The chat title an alert names: a group's `subject` (fetched only when an alert is actually due,
/// and never the push name, which in a group is the sender's), a direct chat's push name.
async fn alert_title(client: &whatsapp_rust::Client, job: &AudioJob) -> String {
    if job.title.is_empty() && job.chat.is_group() {
        let subject = client.groups().get_metadata(&job.chat).await.map(|meta| meta.subject).unwrap_or_default();
        // The one name a group honestly has, written beside the index so `whatsapp_contacts` can answer
        // with it later without another protocol call (index.rs, `set_subject`).
        if !subject.is_empty() {
            let _ = index::set_subject(&IndexKv, &job.chat.to_string(), &subject).await;
        }
        return subject;
    }
    job.title.clone()
}

async fn edit(client: &whatsapp_rust::Client, chat: &whatsapp_rust::Jid, id: &str, body: String, context: &wap::ContextInfo) -> Result<(), String> {
    client.edit_message(chat.clone(), id.to_string(), wap::Message::text_with_context(body, context.clone())).await.map(|_| ()).map_err(|e| e.to_string())
}

/// One voice note, start to finish. Returns how it ended; the main loop tells the queue.
async fn process(job: &AudioJob, language: &str, cfg: &posting::PostConfig) -> Outcome {
    let chat = job.chat.to_string();
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else {
        return Outcome::Retry("not_connected".into());
    };
    let picked = now_ms();
    let bytes = match client.download(&job.audio).await {
        Ok(bytes) => bytes,
        Err(error) => {
            say!("transcript download failed {} reason={error}", privacy::at(&chat, &job.id));
            note(telemetry::Note::new("failed").about(&chat, &job.id).field("stage", "download").field("reason", &error.to_string()));
            health::transcript_failed("download", now_ms());
            return Outcome::Retry("download".into());
        }
    };
    let downloaded = now_ms();
    let mime = job.audio.mimetype.clone().unwrap_or_else(|| "audio/ogg".into());
    // Two clocks, because the comparison needs both: `recognized_at` starts the recognizer's own
    // latencies (first segment, whole recognition), `picked` the pipeline's (download, total).
    let recognized_at = now_ms();
    let recognition = match speech::recognize(bytes, mime, language.to_string()).await {
        Ok(started) => started,
        Err(error) => {
            let reason = reason_of(&error);
            note(telemetry::Note::new("failed").about(&chat, &job.id).field("stage", "recognize").field("reason", &reason));
            health::transcript_failed(&format!("recognize:{reason}"), now_ms());
            return if permanent(&reason) { Outcome::Permanent(reason) } else { Outcome::Retry(format!("stt_start:{reason}")) };
        }
    };
    let seconds = job.audio.seconds.unwrap_or(0);
    let own = own_users();
    let gate = cfg.gate(&chat, &own);
    let may_post = gate == posting::Gate::Post;
    let streaming = may_post && cfg.streams(seconds);
    let context = wacore::proto_helpers::build_quote_context_with_info(&job.id, &job.sender, &job.chat, &job.chat, &job.message);
    let mut posted = Posted { first_id: None, first_ms: None, edits: 0, edit_errors: 0 };
    let mut pacer = posting::EditPacer::new(cfg.edit_interval_ms);
    let header = cfg.header();
    // The two halves the 0.1 guest polled every 250 ms are two async values now: the segments arrive
    // on a stream while the transcript resolves once (`recognize::steps` selects over both, and the
    // `Tracker` is where the first-segment latency the shadow comparison reports comes from).
    let mut tracker = recognize::Tracker::start(recognized_at.max(0) as u64);
    let segments = recognition.segments();
    let transcript = recognition.transcript();
    let mut steps = Box::pin(recognize::steps(
        futures::stream::unfold(segments, |mut segments| async move {
            segments.next().await.map(|segment| {
                let clip = recognize::Segment { start_ms: segment.start_ms, end_ms: segment.end_ms, text: segment.text };
                (clip, segments)
            })
        }),
        async move { transcript.await.map(|t| recognize::Transcript { text: t.text, language: t.language, elapsed_ms: t.elapsed_ms }) },
    ));
    let result = loop {
        let Some(step) = steps.next().await else {
            break Err(KError::Failed("recognizer_stream_ended".into()));
        };
        let segment = match step {
            recognize::Step::End(result) => break result,
            recognize::Step::Segment(segment) => segment,
        };
        // The tracker keeps its own text (it is what a partial post shows) and counts the segments
        // even when posting is off, so the shadow run still reports what streaming produced.
        if !tracker.push(&segment, now_u64()) {
            continue;
        }
        if !streaming {
            continue;
        }
        let now = now_ms();
        if pacer.ready(now) && !source_deleted(&chat, &job.id).await {
            let body = posting::partial(tracker.so_far(), &header);
            match &posted.first_id {
                None => match send(&client, &job.chat, body, &context).await {
                    Ok(id) => {
                        posted.first_id = Some(id);
                        posted.first_ms = Some(now_ms());
                        pacer.mark(now, false);
                    }
                    Err(error) => say!("transcript partial post failed {} reason={error}", privacy::at(&chat, &job.id)),
                },
                Some(first) => {
                    match edit(&client, &job.chat, first, body, &context).await {
                        Ok(()) => posted.edits += 1,
                        Err(error) => {
                            posted.edit_errors += 1;
                            say!("transcript edit failed {} edit={} reason={error}", privacy::at(&chat, &job.id), posted.edits + 1);
                        }
                    }
                    pacer.mark(now, false);
                }
            }
        }
    };
    let transcript = match result {
        Ok(t) => t,
        Err(error) => {
            let reason = reason_of(&error);
            say!("transcript failed {} reason={reason}", privacy::at(&chat, &job.id));
            note(telemetry::Note::new("failed").about(&chat, &job.id).field("stage", "recognize").field("reason", &reason));
            health::transcript_failed(&reason, now_ms());
            return if permanent(&reason) { Outcome::Permanent(reason) } else { Outcome::Retry(reason) };
        }
    };
    // The transcript is what makes a voice note findable: it is attached to its message record in the
    // index, so `whatsapp_search` finds the note by what was said in it. The text is never logged.
    match index::attach_text(&IndexKv, &chat, &job.id, &transcript.text, index::Source::Transcript).await {
        Ok(true) => {}
        Ok(false) => say!("index: no record for voice note {} (not indexed)", privacy::id(&job.id)),
        Err(reason) => say!("index: attach failed {} reason={reason}", privacy::id(&job.id)),
    }
    let ready = now_ms();
    tracker.finish(ready.max(0) as u64);
    let chars = transcript.text.chars().count();
    health::transcript_ok(chars, ready);
    say!(
        "transcript ready {} ms={} chars={chars} latency_ms={} download_ms={} wait_ms={} seconds={seconds} segments={}",
        privacy::at(&chat, &job.id),
        transcript.elapsed_ms,
        ready - job.sent_ms,
        downloaded - picked,
        picked - job.received_ms,
        tracker.segments()
    );
    note(
        telemetry::Note::new("ready")
            .about(&chat, &job.id)
            .field("state", "transcribed")
            .millis("download_ms", Some((downloaded - picked).max(0) as u64))
            .millis("first_segment_ms", tracker.first_segment_ms())
            .millis("recognize_ms", tracker.total_ms())
            .millis("total_ms", Some((ready - picked).max(0) as u64))
            .millis("since_sent_ms", Some((ready - job.sent_ms).max(0) as u64))
            .count("chars", chars as u64)
            .count("segments", u64::from(tracker.segments()))
            .flag("streamed", streaming),
    );
    let base = serde_json::json!({"state": "transcribed", "text": transcript.text, "elapsed_ms": transcript.elapsed_ms, "latency_ms": ready - job.sent_ms});
    if gate == posting::Gate::Shadow {
        let mut v = base;
        v["posted"] = false.into();
        v["reason"] = "shadow".into();
        record(&chat, &job.id, v).await;
        note(telemetry::Note::new("shadow").about(&chat, &job.id).field("reason", "shadow"));
        return Outcome::Done;
    }
    if gate == posting::Gate::Blocked {
        // The OPERATOR's own list (`held_chats`) blocks this chat. It is configuration, never a revoke:
        // since 23/11 nothing on the wire can block a chat, and this arm has no other way in.
        let mut v = base;
        v["posted"] = false.into();
        v["reason"] = "posting_blocked_by_config".into();
        record(&chat, &job.id, v).await;
        note(telemetry::Note::new("blocked").about(&chat, &job.id).field("reason", "posting_blocked_by_config"));
        return Outcome::Done;
    }
    if source_deleted(&chat, &job.id).await {
        // The message this transcript belongs to was deleted while it was being decoded: the ONE reply is
        // skipped and recorded as such (23/11: "it should just skip the reply as it was deleted"). The
        // transcript itself is kept on the record - content this node already derived is never thrown
        // away - and nothing else in the chat is affected.
        let mut v = base;
        v["posted"] = false.into();
        v["reason"] = "skipped_source_deleted".into();
        record(&chat, &job.id, v).await;
        say!("transcript not posted {} reason=skipped_source_deleted", privacy::at(&chat, &job.id));
        note(telemetry::Note::new("skipped").about(&chat, &job.id).field("reason", "source_deleted"));
        return Outcome::Done;
    }
    // Never post an old transcript: a ready result that could not go out within the window expires.
    if now_ms() - ready > QUEUE.with(|q| q.borrow().policy().fresh_ms) {
        record(&chat, &job.id, serde_json::json!({"state": "expired", "reason": "post_expired"})).await;
        note(telemetry::Note::new("expired").about(&chat, &job.id).field("reason", "post_expired"));
        let title = alert_title(&client, job).await;
        alert(&chat, &title, "post_expired", "post_stale_over_5m", job.sent_ms);
        return Outcome::Done;
    }
    let parts = posting::chunks(&transcript.text, &header);
    let mut ids = Vec::new();
    let mut failure = None;
    for (i, part) in parts.iter().enumerate() {
        let outcome = match (i, &posted.first_id) {
            (0, Some(first)) => edit(&client, &job.chat, first, part.clone(), &context).await.map(|_| {
                posted.edits += 1;
                first.clone()
            }),
            _ => send(&client, &job.chat, part.clone(), &context).await,
        };
        match outcome {
            Ok(id) => {
                if posted.first_ms.is_none() {
                    posted.first_ms = Some(now_ms());
                }
                ids.push(id)
            }
            Err(error) => {
                // Unknown sends never auto-retry (a duplicate in a real chat is worse than a gap).
                failure = Some(error);
                break;
            }
        }
    }
    let done = now_ms();
    let first_ms = posted.first_ms.unwrap_or(done);
    say!(
        "transcript posted {} parts={}/{} edits={} edit_errors={} first_text_ms={} total_ms={} streamed={streaming}",
        privacy::at(&chat, &job.id),
        ids.len(),
        parts.len(),
        posted.edits,
        posted.edit_errors,
        first_ms - job.received_ms,
        done - job.received_ms
    );
    if failure.is_none() {
        health::posted(done);
    }
    let mut v = base;
    v["posted"] = (failure.is_none()).into();
    v["message_ids"] = serde_json::json!(ids);
    v["edits"] = posted.edits.into();
    v["first_text_ms"] = (first_ms - job.received_ms).into();
    v["total_ms"] = (done - job.received_ms).into();
    let mut disposition = telemetry::Note::new(if failure.is_none() { "posted" } else { "failed" }).about(&chat, &job.id);
    if failure.is_some() {
        disposition = disposition.field("stage", "send");
    }
    note(
        disposition
            .count("parts", ids.len() as u64)
            .count("expected", parts.len() as u64)
            .count("edits", u64::from(posted.edits))
            .millis("first_text_ms", Some((first_ms - job.received_ms).max(0) as u64))
            .millis("total_ms", Some((done - job.received_ms).max(0) as u64))
            .millis("first_segment_ms", tracker.first_segment_ms())
            .flag("streamed", streaming),
    );
    if let Some(error) = &failure {
        v["reason"] = format!("send:{}", error.chars().take(120).collect::<String>()).into();
        let title = alert_title(&client, job).await;
        alert(&chat, &title, "failed", "send", job.sent_ms);
    }
    record(&chat, &job.id, v).await;
    Outcome::Done
}

/// Run the next queued voice note(s): the main lane, and the express lane while the main lane is
/// decoding a long note, so a short note is not stuck behind it (Go: `processAudioLane`).
fn dispatch(language: &str, cfg: &posting::PostConfig) {
    let now = now_ms();
    for notice in QUEUE.with(|q| q.borrow_mut().expire_stale(now)) {
        settle_notice(&notice, None);
    }
    for lane in [queue::Lane::Main, queue::Lane::Express] {
        let item = QUEUE.with(|q| {
            let mut q = q.borrow_mut();
            match lane {
                queue::Lane::Main => q.take_main(now),
                queue::Lane::Express => q.take_express(now),
            }
        });
        let Some(item) = item else { continue };
        say!("lane {lane:?} takes {} seconds={}", privacy::id(&item.payload.id), item.seconds);
        let language = language.to_string();
        let cfg = cfg.clone();
        spawn_task(Box::pin(async move {
            let outcome = process(&item.payload, &language, &cfg).await;
            COMPLETIONS.with(|c| c.borrow_mut().push((item, outcome)));
        }));
    }
}

/// `settle_notice` is the async half: the queue bookkeeping is sync, the record and alert are not.
fn settle_notice(notice: &queue::Notice, title: Option<&str>) {
    let (chat, id) = notice.key.split_once('\u{0}').unwrap_or((notice.key.as_str(), ""));
    let kind = if notice.kind == "failed" && permanent(&notice.reason) { "unsupported" } else { notice.kind };
    say!("transcript {} {} reason={}", if kind == "audio_expired" { "expired" } else { kind }, privacy::at(chat, id), notice.reason);
    note(telemetry::Note::new(note_kind(kind)).about(chat, id).field("stage", "queue").field("reason", &notice.reason));
    let (chat, id) = (chat.to_string(), id.to_string());
    let (kind, reason, sent_ms, title) = (kind.to_string(), notice.reason.clone(), notice.sent_ms, title.unwrap_or("").to_string());
    STATE_DIRTY.with(|d| d.set(true));
    spawn_task(Box::pin(async move {
        record(&chat, &id, serde_json::json!({"state": kind, "reason": reason})).await;
        alert(&chat, &title, &kind, &reason, sent_ms);
    }));
}

/// The stable telemetry kind for a queue/alert kind: an expiry is `expired`, anything else keeps
/// its name (`failed`, `unsupported`, `blocked`), so the comparison table groups the two sides.
fn note_kind(kind: &str) -> &'static str {
    match kind {
        "audio_expired" | "post_expired" => "expired",
        "unsupported" => "unsupported",
        "blocked" => "blocked",
        "shadow" => "shadow",
        "held" => "held",
        "posted" => "posted",
        "ready" => "ready",
        _ => "failed",
    }
}

async fn settle_completions() {
    let now = now_ms();
    for (item, outcome) in COMPLETIONS.with(|c| std::mem::take(&mut *c.borrow_mut())) {
        let title = item.payload.title.clone();
        let notice = QUEUE.with(|q| {
            let mut q = q.borrow_mut();
            match outcome {
                Outcome::Done => {
                    q.done(&item.key);
                    None
                }
                Outcome::Retry(reason) => q.fail(item, now, &reason, true),
                Outcome::Permanent(reason) => q.fail(item, now, &reason, false),
            }
        });
        let committed = match (&notice, title.as_str()) {
            (Some(notice), title) => {
                let (chat, id) = notice.key.split_once('\u{0}').unwrap_or((notice.key.as_str(), ""));
                let kind = if notice.kind == "failed" && permanent(&notice.reason) { "unsupported" } else { notice.kind };
                say!("transcript {} {} reason={}", if kind == "audio_expired" { "expired" } else { kind }, privacy::at(chat, id), notice.reason);
                note(telemetry::Note::new(note_kind(kind)).about(chat, id).field("stage", "queue").field("reason", &notice.reason));
                Some((chat.to_string(), id.to_string(), kind.to_string(), notice.reason.clone(), notice.sent_ms, title.to_string()))
            }
            (None, _) => None,
        };
        if let Some((chat, id, kind, reason, sent_ms, title)) = committed {
            record(&chat, &id, serde_json::json!({"state": kind, "reason": reason})).await;
            alert(&chat, &title, &kind, &reason, sent_ms);
        }
        STATE_DIRTY.with(|d| d.set(true));
    }
}

/// Send the batched own-chat log when one is due (never into a source chat).
fn send_alerts(enabled: bool) {
    if !enabled || ALERT_SENDING.with(|s| s.get()) {
        return;
    }
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else { return };
    let Some(own) = client.pn().map(|j| j.to_non_ad()) else { return };
    let now = now_ms();
    let Some(text) = ALERTS.with(|a| a.borrow_mut().due(now)) else { return };
    ALERT_SENDING.with(|s| s.set(true));
    spawn_task(Box::pin(async move {
        match client.send_message(own, wap::Message::text(text)).await {
            Ok(_) => {
                ALERTS.with(|a| a.borrow_mut().sent(now_ms()));
                say!("alerts sent (own chat)");
            }
            Err(error) => say!("alerts send failed reason={error}"),
        }
        ALERT_SENDING.with(|s| s.set(false));
    }));
}

// ---- the explicit-send outbox (`whatsapp.outbox`) -------------------------------------------
//
// An ordinary message somebody asked for is a job on the shared durable queue (`wa:queue`), not a
// side channel: the node validates the request, asks the `whatsapp.send` policy and enqueues
// (`rust/wa-capabilities/src/whatsapp_send.rs`); this component takes the job, sends it and settles it with
// the message id - or fails it with a reason. One job at a time: a second concurrent send would not
// make a chat faster, and one lease per tick is enough for the rate the policy allows.
//
// The payload is the only place the text lives. Nothing below logs it: the lines carry the job id,
// the message id and a stable reason word (`docs/SERVICE-COMPONENTS.md`).

/// This component's one worker identity: a lease belongs to one name.
const OUTBOX_WORKER: &str = "wa-whatsapp";
/// Lease length. Long enough for one text send over a slow link, short enough that a killed instance's
/// job is recovered by the next take rather than waiting for a human.
const OUTBOX_LEASE_MS: u64 = 60_000;
/// How often the outbox asks the queue for work. `take` is a read over the queue's ready index, and the
/// policy allows at most 20 sends a minute, so a poll a second is already four times the busiest rate
/// this component can be asked for - and it keeps a requested message feeling prompt.
const OUTBOX_EVERY: Duration = Duration::from_secs(1);

// The one line a refused outbox logs. `wa:queue` refuses every call when the manifest does not grant
// the queue, and saying that once per tick would bury the log in the only symptom there is.
thread_local! {
    static OUTBOX_NOTE: RefCell<Option<String>> = const { RefCell::new(None) };
    /// The query lane's own single line, for the same reason: a refused interface said once, not five
    /// times a second.
    static QUERY_NOTE: RefCell<Option<String>> = const { RefCell::new(None) };
}

fn query_note(text: String) {
    let first = QUERY_NOTE.with(|note| {
        let mut note = note.borrow_mut();
        if note.as_deref() == Some(text.as_str()) {
            false
        } else {
            *note = Some(text.clone());
            true
        }
    });
    if first {
        say!("query: {text}");
    }
}

/// What this instance's own bot is doing, and the two transitions that matter to every lane.
fn bot() -> outbox::Bot {
    BOT.with(|bot| bot.get())
}

fn set_bot(next: outbox::Bot) {
    BOT.with(|bot| bot.set(next));
}

/// The protocol task ended (`bot stopped`, `build failed`, `store: unavailable`): this instance can
/// never send again. Drop the client and say so once - the outbox and the main loop read `bot()`.
fn bot_is_gone() {
    set_bot(outbox::Bot::Stopped);
    CLIENT.with(|client| *client.borrow_mut() = None);
}

/// Say once why the outbox is not working, then stay quiet until it works again.
fn outbox_note(text: String) {
    let first = OUTBOX_NOTE.with(|note| {
        let mut note = note.borrow_mut();
        if note.as_deref() == Some(text.as_str()) {
            false
        } else {
            *note = Some(text.clone());
            true
        }
    });
    if first {
        say!("outbox: {text}");
    }
}

/// Send one verified request with the linked-device client: the text, the optional quote and the
/// group mentions, to the exact chat it names.
///
/// The chat is sent to as given - including a LID chat, which the library addresses directly - because
/// mapping an address we were not given is how a message reaches a stranger. The quoted body is not
/// fetched (this component keeps no message history), so a reply is a reference-only quote; in a group
/// WhatsApp names the quoted author and we do not know it, so the chat is named instead.
async fn send_outbox(client: &whatsapp_rust::Client, request: &wa_whatsapp_outbox::Verified) -> Result<String, String> {
    // The one conversion (crate::chat::jid): the seam validated the chat already, and this is where it
    // becomes the library's typed JID - the same rule, so `bad_chat` cannot mean two different things.
    let chat = crate::chat::jid(&request.chat.jid())?;
    client
        .send_message(chat, outbox::build_message(request))
        .await
        .map(|result| result.message_id)
        .map_err(|error| error.to_string())
}

/// The index record for a message this client just sent: our own, live, text, with what we quoted and
/// mentioned. The same shape an echoed message of ours would have had.
fn sent_record(client: &whatsapp_rust::Client, request: &wa_whatsapp_outbox::Verified, message_id: &str) -> Record {
    let me = own_jids(client);
    let chat = request.chat.jid();
    let now = now_ms();
    Record {
        group: chat.ends_with("@g.us"),
        chat,
        id: message_id.to_string(),
        sender: if me.lid.is_empty() { me.pn.clone() } else { me.lid.clone() },
        sender_alt: if me.lid.is_empty() { String::new() } else { me.pn.clone() },
        own: true,
        ts: now,
        received: now,
        kind: "text".to_string(),
        text: request.text.clone(),
        source: crate::record::SOURCE_LIVE.to_string(),
        quoted: request.reply_to.clone().unwrap_or_default(),
        mentions: request.mentions.iter().map(|m| m.jid()).collect(),
        ..Record::default()
    }
}

/// One line, bounded, no control characters: a reason is a log field and a status answer, not a place a
/// multi-line error can break the line it lands in.
fn one_line(text: &str) -> String {
    text.chars().map(|c| if c.is_control() { ' ' } else { c }).take(120).collect()
}

/// The outbox's turn: take at most one job, decide, send, settle. Returns true when a job was handled.
async fn outbox_tick() -> bool {
    use crate::wa::queue::worker;
    // BEFORE THE CLAIM, always: a job taken by an instance that cannot send is at best delayed and at
    // worst failed with `client is not connected` - the send is lost, and the queue's own retry was
    // never the thing that failed (jobs 73 and 74, 11/11). An instance whose bot stopped claims
    // nothing at all; the instance that replaces it takes the job.
    if let Some(reason) = outbox::claim_refusal(bot()) {
        outbox_note(format!("not claiming: {reason}"));
        return false;
    }
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else { return false };
    let taken = match worker::take(wa_whatsapp_outbox::QUEUE.to_string(), OUTBOX_WORKER.to_string(), Some(OUTBOX_LEASE_MS)).await {
        Ok(worker::TakeOutcome::Taken(lease)) => lease,
        Ok(worker::TakeOutcome::Empty) => return false,
        Ok(worker::TakeOutcome::Busy(leased)) => {
            outbox_note(format!("queue busy: {leased} already leased by this component"));
            return false;
        }
        Err(error) => {
            outbox_note(format!("take refused: {error:?} (is the queue granted in the manifest?)"));
            return false;
        }
    };
    OUTBOX_NOTE.with(|note| *note.borrow_mut() = None);
    let job = taken.job;
    let id = job.id;
    let decision = wa_whatsapp_outbox::decide(&job.payload, now_ms(), job.fresh_until_ms.map(|ms| ms as i64));
    match decision {
        wa_whatsapp_outbox::Decision::Refuse(refusal) => {
            // Permanent: a shape or freshness refusal must not be retried into a double send, and the
            // reason is the crate's stable word, never the caller's text.
            say!("outbox: refused job={id} code={} ({})", refusal.code, refusal.detail);
            if let Err(error) = worker::fail(wa_whatsapp_outbox::QUEUE.to_string(), id, OUTBOX_WORKER.to_string(), format!("permanent:{}", refusal.code)).await {
                outbox_note(format!("fail refused: {error:?}"));
            }
        }
        wa_whatsapp_outbox::Decision::Send(request) => {
            // The last gate before the wire (`outbox::dispatch_refusal`): a reply source the index cannot
            // prove refuses the send. A refusal is permanent; retrying it would ask the same question of
            // the same stale answer. No deletion refuses a send any more (23/11) - instead the quote of a
            // deleted message is dropped, and the answer says so (`outbox::quote_decision`).
            let (refusal, quote) = outbox_gate(&request).await;
            if let Some(refusal) = refusal {
                // The answer carries the fact, the log carries the code: a message id is never a log
                // field (`privacy`), but the caller that named it gets it back.
                say!("outbox: blocked job={id} code={}", refusal.code);
                if let Err(error) = worker::fail(wa_whatsapp_outbox::QUEUE.to_string(), id, OUTBOX_WORKER.to_string(), format!("permanent:{}", refusal.stored())).await {
                    outbox_note(format!("fail refused: {error:?}"));
                }
            } else {
                // A quote of a message its author deleted is not sent: the reply goes out as a plain
                // message, because a WhatsApp quote re-publishes the quoted text and the node keeps a
                // deleted message for the OPERATOR, not for the chat it was taken out of.
                let mut request = request;
                let mut note = String::new();
                if let outbox::Quote::Drop(sentence) = quote {
                    request.reply_to = None;
                    note = sentence.to_string();
                    say!("outbox: quote dropped job={id} reason=quoted_deleted");
                }
                match send_outbox(&client, &request).await {
                    Ok(message_id) => {
                        say!("outbox: sent job={id} message={} {} mentions={}", privacy::mark(&message_id), privacy::chat(&request.chat.jid()), request.mentions.len());
                        // What this client sends never comes back as an event, so it was never indexed: a
                        // read after a successful send did not show the message, and the model went looking
                        // for it (14/11). The sent message is indexed here, as our own, like any other.
                        //
                        // READ YOUR WRITES (23/11): the write happens NOW, before the send answers, and the
                        // answer carries its receipt (`in_history`). It used to be handed to the pipeline
                        // inbox and written on a later tick, which is the window in which a read issued the
                        // moment the send answered answered with a picture from before the send - the model
                        // then confirmed delivery by searching its own text back. A store that refuses the
                        // write still answers the send (the message IS out) and says `in_history:false`,
                        // while the inbox retries it as before.
                        let record = sent_record(&client, &request, &message_id);
                        let in_history = match index::put(&IndexKv, &record).await {
                            Ok(()) => {
                                if crate::ocr::wanted(&record).is_ok() {
                                    queue_ocr(&record);
                                }
                                health::indexed(1, now_ms());
                                true
                            }
                            Err(reason) => {
                                say!("index: sent message queued, write refused reason={reason}");
                                INDEX_INBOX.with(|q| q.borrow_mut().push_back((record, 0)));
                                false
                            }
                        };
                        let mut outcome = wa_whatsapp_outbox::Outcome::indexed(&message_id, in_history);
                        outcome.note = note;
                        let output = outcome.encode();
                        if let Err(error) = worker::done(wa_whatsapp_outbox::QUEUE.to_string(), id, OUTBOX_WORKER.to_string(), output).await {
                            // The message is out; a settle that failed is a queue problem, and retrying the
                            // send would be a second message. Report it, let the lease lapse.
                            outbox_note(format!("done refused for job={id} message={}: {error:?}", privacy::mark(&message_id)));
                        }
                    }
                    Err(reason) => {
                        // `retryable` is the classification; the queue's attempt count is the only retry budget
                        // there is, so the reason is stored for the operator to read in
                        // `whatsapp_send_status`, one sanitized line and never the message text.
                        let kind = if outbox::retryable(&reason) { "retry" } else { "permanent" };
                        say!("outbox: send failed job={id} kind={kind} reason={}", one_line(&reason));
                        let stored = format!("{kind}:{}", one_line(&reason));
                        if let Err(error) = worker::fail(wa_whatsapp_outbox::QUEUE.to_string(), id, OUTBOX_WORKER.to_string(), stored).await {
                            outbox_note(format!("fail refused: {error:?}"));
                        }
                    }
                }
            }
        }
    }
    true
}

/// The pre-dispatch facts: the chat's hold, the reply source's fence, and the exact source record.
/// The rule itself is pure (`outbox::dispatch_refusal`); this only gathers what the component knows.
async fn outbox_gate(request: &wa_whatsapp_outbox::Verified) -> (Option<outbox::Refusal>, outbox::Quote) {
    let chat = request.chat.jid();
    let reply = request.reply_to.as_deref();
    let source = match reply {
        Some(id) => index::load(&IndexKv, &crate::chat::storable(&chat), id).await.ok().flatten().map(|record| outbox::SourceFacts {
            kind: record.kind,
            text: record.text,
            own: record.own,
            deleted: record.deleted,
            unsupported: record.unsupported,
            ts: record.ts,
        }),
        None => None,
    };
    let refusal = outbox::dispatch_refusal(reply, source.as_ref());
    // A refused send is not asked about its quote: the refusal decides. Otherwise the quote rule decides,
    // and it only ever drops the quote - never the message.
    let quote = if refusal.is_some() { outbox::Quote::Keep } else { outbox::quote_decision(source.as_ref()) };
    (refusal, quote)
}

// ---- the message index (`whatsapp.query`) ------------------------------------------------------
//
// Every received message is recorded in this component's own kv (`index.rs`), and a question about
// them is a job on the shared durable queue: the node enqueues `whatsapp.query`
// (`rust/wa-capabilities/src/whatsapp_query.rs`), this lane takes it, reads the index and settles
// `done(answer)`; a request for media decrypts it and settles a manifest, with the bytes on the job's
// progress stream. Nothing here logs a message: lines carry the job, the op, the kind and a count.

/// This lane's worker identity: one lease, one name (the outbox uses the same name, and a lease belongs
/// to one identity - the queue refuses a second concurrent lease for the same worker).
const QUERY_WORKER: &str = "wa-whatsapp";

/// The `op` word of a payload, read without validating it - the one question that is answered
/// before `Request::decode` (the registry).
fn payload_op(payload: &[u8]) -> Option<String> {
    serde_json::from_slice::<serde_json::Value>(payload).ok()?.get("op")?.as_str().map(str::to_string)
}
/// Lease length for one query: a scan of a local index is fast, and a killed instance's job is
/// recovered by the next take instead of waiting for a human.
const QUERY_LEASE_MS: u64 = 30_000;
/// How often the query lane asks for work. A search is a local read; 200 ms keeps a tool call feeling
/// immediate while an idle node pays five reads a second.
const QUERY_EVERY: Duration = Duration::from_millis(200);
/// Most records indexed per pipeline tick, so a history sync cannot starve the audio queue.
const INDEX_PER_TICK: usize = 200;
/// Most records one tick may fold into chat cards (`index::backfill_cards`), which is what gives an
/// index that arrived without its name side (`ix/ct/`) its chats back. The records are keyed by chat,
/// so a page this size names a handful of chats and costs a handful of writes - far inside the same
/// kv grant the live lane is spending.
const CARDS_PER_TICK: usize = 400;
/// Most images waiting for an OCR pass. A burst of screenshots is read in order; beyond this the
/// oldest id is dropped, and the backlog pass (`index::ocr_backlog`) still finds it later - a dropped
/// id costs a scan, never an image that is silently never read.
const OCR_PENDING: usize = 64;
/// Most address-book entries written per tick. A full sync is one event per contact, so this is the
/// difference between a relink settling in a few seconds and one store write per contact happening on
/// the dispatch path (`contact_inbox`).
const CONTACTS_PER_TICK: usize = 100;
/// Most address-book events held while the pipeline catches up. A full sync of a large address book is
/// the burst this bounds; beyond it the oldest is dropped, and the next full sync re-sends it.
const CONTACTS_PENDING: usize = 4096;
/// One progress chunk. 32 KiB keeps a 512 KiB download inside sixteen entries, well below the queue's
/// 1 MiB progress bound.
const DOWNLOAD_CHUNK: usize = 32 * 1024;

/// The index's kv, as `wa:kernel/kv` sees it: the same four calls and the same page shape the tests
/// drive through `index::Memory`.
struct IndexKvStore(Option<u64>);

#[allow(non_upper_case_globals)]
const IndexKv: IndexKvStore = IndexKvStore(None);

impl IndexStore for IndexKvStore {
    fn media_intake_limit(&self) -> Option<u64> {
        self.0
    }

    fn get<'a>(&'a self, key: &'a [u8]) -> impl std::future::Future<Output = Result<Option<Vec<u8>>, String>> + 'a {
        async move { kkv::get(key.to_vec()).await.map_err(|error| format!("{error:?}")) }
    }
    fn set<'a>(&'a self, key: &'a [u8], value: &'a [u8]) -> impl std::future::Future<Output = Result<(), String>> + 'a {
        async move { kkv::set(key.to_vec(), value.to_vec()).await.map_err(|error| format!("{error:?}")) }
    }
    fn del<'a>(&'a self, key: &'a [u8]) -> impl std::future::Future<Output = Result<(), String>> + 'a {
        async move { kkv::delete(key.to_vec()).await.map_err(|error| format!("{error:?}")) }
    }
    fn scan<'a>(
        &'a self,
        prefix: &'a [u8],
        cursor: Option<Vec<u8>>,
        limit: usize,
    ) -> impl std::future::Future<Output = Result<index::Page, String>> + 'a {
        async move {
            let page = kkv::scan(prefix.to_vec(), cursor, limit.clamp(1, 1000) as u32).await.map_err(|error| format!("{error:?}"))?;
            Ok(page.into_iter().map(|entry| (entry.key, entry.value)).collect())
        }
    }
}

/// What the index is configured to do. Every key is optional in the service definition
/// (`docs/SERVICE-COMPONENTS.md`), and the defaults are the ones documented there.
#[derive(Clone, Copy, Debug)]
struct IndexConfig {
    enabled: bool,
    /// `index_ocr` (default on): image messages are read by the kernel's text reader and their text
    /// attached to the index record. Off is a decision (a node without the OCR worker provisioned),
    /// honoured as one - nothing is downloaded and nothing is queued.
    ocr: bool,
    /// How often an empty OCR inbox is refilled from the index (`index_ocr_every_seconds`), and how
    /// many images one refill may queue (`index_ocr_budget`).
    ocr_every: Duration,
    ocr_budget: usize,
    retention: index::Retention,
    prune_every: Duration,
    prune_budget: usize,
    /// Most plaintext bytes one `whatsapp_download` will decrypt and hand back.
    download_max: u64,
    media_intake: bool,
    media_journal: bool,
    /// The past: how much of a history sync may be indexed, and whether any of it may be.
    history: history::Budget,
}

impl IndexConfig {
    fn intake_store(&self) -> IndexKvStore {
        IndexKvStore((self.enabled && self.media_intake).then_some(self.download_max))
    }

    fn from_json(config: &serde_json::Value) -> IndexConfig {
        IndexConfig {
            // On unless the definition says otherwise: the owner's requirement is that every message is
            // indexed, so an absent key is not a reason to stop.
            enabled: config["index"].as_bool().unwrap_or(true),
            ocr: config["index_ocr"].as_bool().unwrap_or(true),
            ocr_every: Duration::from_secs(config["index_ocr_every_seconds"].as_u64().unwrap_or(60).clamp(10, 86_400)),
            ocr_budget: config["index_ocr_budget"].as_u64().unwrap_or(8).clamp(1, 200) as usize,
            // 180 days (was 90): the operator's decision of 13/11, and the same number the past is
            // bounded by (`history::Budget::from_json` reads this key too), so there is one window.
            retention: index::Retention::new(
                config["index_retention_days"].as_u64().unwrap_or(history::DEFAULT_KEEP_DAYS as u64) as u32,
            ),
            prune_every: Duration::from_secs(config["index_prune_every_seconds"].as_u64().unwrap_or(300).clamp(30, 86_400)),
            prune_budget: config["index_prune_budget"].as_u64().unwrap_or(200).clamp(1, 5_000) as usize,
            media_intake: config["index_media_intake"].as_bool().unwrap_or(false),
            media_journal: config["index_media_journal"].as_bool().unwrap_or(false),
            download_max: config["index_download_max_bytes"]
                .as_u64()
                .unwrap_or(seam::MAX_DOWNLOAD_BYTES)
                .clamp(1, seam::MAX_DOWNLOAD_BYTES),
            // The past is on by default for the same reason the index is: a search that only covers
            // what arrived since start is the bug this lane exists to fix. `index_history: false` is a
            // decision (a small grant), and it is honoured as one.
            history: match config["index_history"].as_bool().unwrap_or(true) {
                true => history::Budget::from_json(config),
                false => history::Budget::off(),
            },
        }
    }
}

/// One image the OCR lane still owes an answer: the record it will attach to. The bytes are not kept,
/// and neither is an attempt count: how many attempts have failed is in the index's mark
/// (`index::OcrMark::Retry`), so it survives a restart of the component and is read by the same code a
/// native test drives (`ocr::settle`).
struct OcrJob {
    chat: String,
    id: String,
}

impl OcrJob {
    fn of(record: &Record) -> OcrJob {
        OcrJob { chat: record.chat.clone(), id: record.id.clone() }
    }
}

/// Queue one image for the OCR lane, dropping the oldest id when the deque is full.
fn queue_ocr(record: &Record) {
    OCR_INBOX.with(|q| {
        let mut q = q.borrow_mut();
        if q.len() >= OCR_PENDING {
            q.pop_front();
        }
        q.push_back(OcrJob::of(record));
    });
}

/// Index what the message handler handed over. Bounded per tick, and a refused write is handed back
/// to the inbox instead of being lost: the store's refusal the index actually meets is the kv grant's
/// token bucket, which refills - so a record it refused a second ago is writable a tick later, while a
/// record dropped here is a message the agent will never find again (13/11: the account node's index
/// answered `count: 0` while messages kept arriving, and nothing had retried them).
async fn index_inbox(cfg: &IndexConfig) -> usize {
    let batch: Vec<(Record, u8)> = INDEX_INBOX.with(|inbox| {
        let mut inbox = inbox.borrow_mut();
        let take = inbox.len().min(INDEX_PER_TICK);
        inbox.drain(..take).collect()
    });
    if batch.is_empty() {
        return 0;
    }
    if !cfg.enabled {
        // `index: false` is a decision, not a queue: what arrives is dropped here and said once, so a
        // node that turned the index off pays nothing and still sees that traffic came in.
        say!("index: off; {} record(s) dropped", batch.len());
        return 0;
    }
    let total = batch.len();
    let mut indexed = 0usize;
    let mut retried = 0usize;
    let mut lost = 0usize;
    let mut again: Vec<(Record, u8)> = Vec::new();
    let store = cfg.intake_store();
    for (record, attempts) in batch {
        match index::put(&store, &record).await {
            Ok(()) => indexed += 1,
            Err(reason) => {
                if index::refused(attempts) == index::Refused::Retry {
                    again.push((record, attempts + 1));
                    retried += 1;
                } else {
                    lost += 1;
                    say!(
                        "index: dropped {} after {} attempt(s) reason={reason}",
                        privacy::at(&record.chat, &record.id),
                        attempts as u32 + 1
                    );
                }
                // The OCR lane is queued only for a record that was written: a text attached to a
                // record that does not exist yet is `attach_text`'s "not_found", and the backlog pass
                // finds the record on its own once it lands.
                continue;
            }
        }
        // After the write, never before: the OCR lane attaches the text to this record, and a text
        // attached to a record that does not exist yet is a message the agent will never find.
        // `wanted` is the cheap policy (kind, media keys, the declared size) - no bytes are fetched
        // here, and the real decision is taken again when the lane gets to it.
        if crate::ocr::wanted(&record).is_ok() {
            queue_ocr(&record);
        }
    }
    // Back to the FRONT, oldest first: the message whose write was refused is older than anything
    // that arrived while it was being retried, and a retry that queues behind fresh traffic is a
    // retry a busy account never runs.
    if !again.is_empty() {
        INDEX_INBOX.with(|inbox| {
            let mut inbox = inbox.borrow_mut();
            for item in again.into_iter().rev() {
                inbox.push_front(item);
            }
        });
    }
    say!("index: {indexed}/{total} records written, retried {retried}, lost {lost}");
    health::indexed(indexed, now_ms());
    indexed
}

/// Write the names the phone's address book synced, and the push names contacts changed to.
///
/// Bounded per tick and refused writes are handed back, exactly like [`index_inbox`]: the store's
/// refusal here is the kv grant's token bucket, which refills, and a dropped contact row is a name the
/// operator will type and not find - the 13/11 finding itself. A full sync is one event per contact, so
/// this takes a batch per tick instead of everything at once, and a name that is still queued is
/// already counted in `contacts`'s `index.address_book` note as soon as its row is written.
async fn contact_inbox(enabled: bool) -> usize {
    let batch: Vec<ContactJob> = CONTACTS_INBOX.with(|inbox| {
        let mut inbox = inbox.borrow_mut();
        let take = inbox.len().min(CONTACTS_PER_TICK);
        inbox.drain(..take).collect()
    });
    if batch.is_empty() {
        return 0;
    }
    if !enabled {
        // `index: false` is a decision, not a queue: a node that turned the index off pays nothing for
        // the address book either, and says once that the names were not kept.
        say!("index: off; {} contact name(s) dropped", batch.len());
        return 0;
    }
    let total = batch.len();
    let mut written = 0usize;
    let mut full_received = false;
    let mut again: Vec<ContactJob> = Vec::new();
    for job in batch {
        let (result, full) = match &job {
            ContactJob::Address { contact, full } => (index::set_contact(&IndexKv, contact).await, *full),
            ContactJob::PushName { chat, name, at } => (index::set_push_name(&IndexKv, chat, name, *at).await, false),
        };
        match result {
            Ok(()) => {
                written += 1;
                full_received |= full;
            }
            Err(reason) => {
                // No attempt counter of its own: a name write is idempotent and cheap, and a row that
                // keeps being refused is visible in `contacts` (`index.address_book` not growing) - the
                // alternative, dropping it after N tries, loses the operator's own name quietly.
                again.push(job);
                say!("index: contact write refused reason={reason}");
            }
        }
    }
    if !again.is_empty() {
        CONTACTS_INBOX.with(|inbox| {
            let mut inbox = inbox.borrow_mut();
            for job in again.into_iter().rev() {
                inbox.push_front(job);
            }
        });
    }
    // A contact action that arrived on a full-sync snapshot is the phone answering the request
    // `request_address_book` made: the book reached the index. `ix/ab/full` is what stops the next boot
    // from spending its one resync on a store that is already in sync, and what separates "asked"
    // (`ix/ab/sync`) from "received" in an answer that used to imply the second from the first.
    if full_received {
        if let Err(reason) = index::mark_address_full(&IndexKv).await {
            say!("index: address book received, full-sync mark not written reason={reason}");
        }
    }
    say!("index: {written}/{total} contact name(s) written");
    written
}

/// The name side of an index that already holds messages (`index::backfill_cards`).
///
/// `whatsapp_contacts` reads one small row per chat (`ix/ct/`), and until this ran those rows existed
/// only as a side effect of indexing a message. So an index whose records arrived without their cards -
/// restored on its own, written by a build that came before them, or written while the kv grant was
/// refusing the tail of every message - answers `count: 0` for every query, including the one that
/// names no chat, and its answer was indistinguishable from an account nobody had ever talked to.
/// One bounded, resumable pass per tick, and a line when the walk finishes.
async fn backfill_names(announced: &mut bool) {
    match index::backfill_cards(&IndexKv, CARDS_PER_TICK).await {
        Ok(pass) if pass.done => {
            if pass.visited > 0 || *announced {
                say!("index: names ready ({} record(s), {} chat(s) folded this pass)", pass.visited, pass.chats);
            }
            *announced = false;
        }
        Ok(pass) => {
            if !*announced {
                *announced = true;
                say!("index: names rebuilding from {} record(s) ({} chat(s) folded this pass)", pass.visited, pass.chats);
            }
        }
        Err(reason) => {
            // One line per attempt is noise on a node whose kv grant is refusing writes; the state it
            // leaves is visible in every `whatsapp_contacts` answer (`index.names`), so the first line
            // is the alarm and the rest would be a tick-by-tick echo of it.
            if !*announced {
                *announced = true;
                say!("index: names rebuild failed reason={reason}");
            }
        }
    }
}

// ---- the group names the index is still missing (whatsapp-names, item 4) ---------------------------
// A group's title reaches the index two ways: a message that carries it, and a metadata fetch when an alert is
// due. A group that never sent a message carrying its subject and never raised an alert had NO name, and no
// round went looking for it - `subjects_missing` was written for this and nothing called it. This is that round:
// once a minute, while connected, a few metadata fetches for the groups the index holds without a title.
// Bounded, so a phone with two hundred groups is asked a handful at a time, not in one burst.
const SUBJECTS_EVERY: Duration = Duration::from_secs(60);
const SUBJECTS_PER_TICK: usize = 5;

struct SubjectRun {
    next_at: Instant,
}

impl SubjectRun {
    fn new() -> SubjectRun {
        SubjectRun { next_at: Instant::now() }
    }
}

async fn subject_tick(state: &mut SubjectRun, connected: bool) {
    if !connected || Instant::now() < state.next_at {
        return;
    }
    state.next_at = Instant::now() + SUBJECTS_EVERY;
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else { return };
    let missing = match index::subjects_missing(&IndexKv).await {
        Ok(list) => list,
        Err(reason) => {
            say!("index: group names unreadable reason={reason}");
            return;
        }
    };
    let mut named = 0usize;
    for chat in missing.iter().take(SUBJECTS_PER_TICK) {
        let Ok(jid) = chat.parse::<whatsapp_rust::Jid>() else { continue };
        // Best effort: a group the phone will not describe stays nameless and is asked again on a later pass.
        let subject = client.groups().get_metadata(&jid).await.map(|meta| meta.subject).unwrap_or_default();
        if !subject.is_empty() && index::set_subject(&IndexKv, chat, &subject).await.is_ok() {
            named += 1;
        }
    }
    if named > 0 {
        // Counts only: never a title or a JID in a log line.
        say!("index: group names: {named} group(s) given their subject, {} still missing", missing.len().saturating_sub(named));
    }
}

// ---- the address book <-> `@lid` join ----------------------------------------------------------
// The phone keys a saved contact by its phone number and WhatsApp journals the chat with that person
// under their `@lid` (15/11: `contacts({q:"Laura <3"})` found nothing although the name was synced).
// The index joins the two through alias rows (`ix/al/`, `index::learn_alias`); this lane feeds it the
// two sources the pipeline has outside a message: the cards an index already holds (one resumable
// walk, `index::join_aliases`) and the LID<->PN mappings `whatsapp-rust` keeps (`lid/<lid>`, learned
// from usync and peer messages). Logged as counts only.

/// How often the lane looks at `whatsapp-rust`'s mappings once it has caught up.
const ALIAS_EVERY: Duration = Duration::from_secs(60);
/// Cards one walk pass reads, and mappings one feed pass checks: each costs a few reads and, only when
/// something is new, a couple of writes against the same `kv.write` grant as everything else.
const ALIAS_WALK_PER_TICK: usize = 200;
const ALIAS_FEED_PER_TICK: usize = 200;

thread_local! {
    /// The `@lid` users whose mapping this instance already handed to the index: a mapping is checked
    /// once per run, and a new one the protocol learns is checked on the next pass.
    static ALIAS_SEEN: RefCell<std::collections::HashSet<String>> = RefCell::new(std::collections::HashSet::new());
}

/// This instance's progress on the join.
struct AliasRun {
    next_at: Instant,
    /// The walk over the existing cards reached its end (`ix/bf/alias/done`).
    walked: bool,
}

impl AliasRun {
    fn new() -> AliasRun {
        AliasRun { next_at: Instant::now(), walked: false }
    }
}

/// One user part as the address it names: the store keeps `lid`/`phone_number` as bare user parts.
fn user_jid(user: &str, server: &str) -> String {
    if user.contains('@') {
        user.to_string()
    } else {
        format!("{user}@{server}")
    }
}

async fn alias_tick(state: &mut AliasRun) {
    if Instant::now() < state.next_at {
        return;
    }
    state.next_at = Instant::now() + ALIAS_EVERY;
    if !state.walked {
        // The walk needs every card, so it waits for the name side to be complete.
        if !matches!(index::backfill_state(&IndexKv).await, Ok("ready")) {
            return;
        }
        match index::join_aliases(&IndexKv, ALIAS_WALK_PER_TICK).await {
            Ok(pass) => {
                if pass.checked > 0 || pass.named > 0 || pass.done {
                    say!("{}", pass.line("alias walk"));
                }
                state.walked = pass.done;
                if !pass.done {
                    // More cards to read: the next pass on the next tick, not in a minute.
                    state.next_at = Instant::now() + TICK;
                    return;
                }
            }
            Err(reason) => {
                say!("index: alias walk paused reason={reason}");
                return;
            }
        }
    }
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else { return };
    let backend = client.persistence_manager().backend();
    let mappings = match backend.get_all_lid_mappings().await {
        Ok(mappings) => mappings,
        Err(_) => {
            say!("index: LID mappings unreadable this pass");
            return;
        }
    };
    let fresh: Vec<(String, String)> = ALIAS_SEEN.with(|seen| {
        let seen = seen.borrow();
        mappings
            .iter()
            .filter(|entry| !seen.contains(&user_jid(&entry.lid, "lid")))
            .take(ALIAS_FEED_PER_TICK)
            .map(|entry| (user_jid(&entry.lid, "lid"), user_jid(&entry.phone_number, "s.whatsapp.net")))
            .collect()
    });
    if fresh.is_empty() {
        return;
    }
    match index::learn_aliases(&IndexKv, &fresh).await {
        Ok(pass) => {
            ALIAS_SEEN.with(|seen| {
                let mut seen = seen.borrow_mut();
                for (lid, _) in &fresh {
                    seen.insert(lid.clone());
                }
            });
            if pass.learned > 0 || pass.named > 0 {
                say!("{}", pass.line("LID mappings"));
            }
            if fresh.len() >= ALIAS_FEED_PER_TICK {
                state.next_at = Instant::now() + TICK;
            }
        }
        Err(reason) => say!("index: LID mappings not joined this pass reason={reason}"),
    }
}

// ---- OCR lane ---------------------------------------------------------------------------------
// An image message becomes searchable by what it shows: index lane -> bounded download (the record's
// own media keys, the same `download_from_params` the query lane uses) -> the kernel's text reader
// (`wa:kernel/vision`, `docs/WHATSAPP-OCR.md`) -> `index::attach_text(Source::Ocr)`. One image at a
// time, on the main loop's own tick, because the reader is one warm worker: a second concurrent read
// would queue inside the kernel for nothing. Logged with the job, the chat, the kind and a count -
// never the text.

/// Read one image and attach what it says to its record. Everything that can be decided from the
/// index (is it still an image worth reading, is it still there, did an earlier attempt already answer
/// it) is `ocr::` - the same code a native test drives; this function is the two host calls around it.
async fn ocr_one(job: &OcrJob) -> ocr::Outcome {
    let now = now_ms();
    let record = match index::load(&IndexKv, &job.chat, &job.id).await {
        Ok(Some(record)) => record,
        Ok(None) => return ocr::Outcome::Skipped(ocr::Skip::NotFound),
        Err(reason) => return ocr::Outcome::Retry(format!("index:{reason}")),
    };
    if let Err(skip) = ocr::wanted(&record) {
        return ocr::Outcome::Skipped(skip);
    }
    // An earlier attempt already answered this image: terminal (nothing legible, too large, or the
    // retries ran out) is skipped for good, and a scheduled retry is skipped until its backoff has
    // passed. Either way the image is not downloaded again to learn the same thing.
    match index::ocr_mark(&IndexKv, &job.chat, &job.id).await {
        Ok(Some(mark)) => {
            if let Some(skip) = ocr::skip_of(&mark, now) {
                return ocr::Outcome::Skipped(skip);
            }
        }
        Ok(None) => {}
        Err(reason) => return ocr::Outcome::Retry(format!("index:{reason}")),
    }
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else {
        // Not connected: retryable, and the backlog pass picks it up after a re-link.
        return ocr::Outcome::Retry("not_connected".into());
    };
    let Some(media) = record.media.as_ref() else { return ocr::Outcome::Skipped(ocr::Skip::NoMedia) };
    let Some(media_key) = unhex(&media.media_key) else {
        return ocr::Outcome::Skipped(ocr::Skip::NotDownloadable);
    };
    let params = whatsapp_rust::download::DownloadParams {
        direct_path: media.direct_path.clone(),
        media_key: Some(media_key),
        file_sha256: unhex(&media.sha256).unwrap_or_default(),
        file_enc_sha256: unhex(&media.enc_sha256),
        file_length: media.size,
        media_type: media_type(&media.kind),
    };
    let started = now_ms();
    let bytes = match client.download_from_params(&params).await {
        Ok(bytes) => bytes,
        Err(error) => return ocr::Outcome::Retry(format!("download:{}", one_line(&error.to_string()))),
    };
    let downloaded = now_ms() - started;
    let outcome = ocr::run(&IndexKv, &record, bytes, |bytes, mime| async move {
        vision::read(bytes, mime).await.map(|reading| reading.text).map_err(|error| match error {
            // A full reader queue is a "come back", not a refusal of this image.
            KError::Again => "busy".to_string(),
            other => reason_of(&other),
        })
    })
    .await;
    match &outcome {
        ocr::Outcome::Attached { chars, bytes } => {
            say!("{}", ocr::line(&outcome, &job.chat, &job.id, downloaded));
            note(telemetry::Note::new("ready").about(&job.chat, &job.id).field("stage", "ocr").count("chars", *chars).count("bytes", *bytes));
        }
        ocr::Outcome::Skipped(_) => say!("{}", ocr::line(&outcome, &job.chat, &job.id, downloaded)),
        other => {
            say!("{}", ocr::line(&outcome, &job.chat, &job.id, downloaded));
            let reason = other.reason().map(ocr::word).unwrap_or_else(|| "unknown".to_string());
            note(telemetry::Note::new(if other.retry() { "retry" } else { "failed" }).about(&job.chat, &job.id).field("stage", "ocr").field("reason", &reason));
        }
    }
    outcome
}

/// One turn of the OCR lane: the image at the front of the inbox, read or refused. Returns true when
/// one image was handled, so the caller knows the lane had work.
async fn ocr_tick(cfg: &IndexConfig) -> bool {
    if !cfg.ocr {
        let dropped = OCR_INBOX.with(|q| {
            let mut q = q.borrow_mut();
            let n = q.len();
            q.clear();
            n
        });
        if dropped > 0 {
            say!("ocr: off; {dropped} image(s) dropped unread");
        }
        return false;
    }
    let Some(job) = OCR_INBOX.with(|q| q.borrow_mut().pop_front()) else { return false };
    let now = now_ms();
    let outcome = ocr_one(&job).await;
    // Every attempt is remembered in the index (`ocr::settle`): a terminal answer (no text, too large,
    // a permanent refusal) is never downloaded again, a transient one is retried with an exponential
    // backoff through the backlog pass, and [`ocr::MAX_ATTEMPTS`] ends the retries. Without this the
    // same eight unreadable screenshots came back on every pass, forever.
    match ocr::settle(&IndexKv, &job.chat, &job.id, &outcome, now).await {
        Ok(Some(next_ms)) => {
            say!("ocr: retry scheduled {} in_ms={}", privacy::at(&job.chat, &job.id), next_ms.saturating_sub(now));
        }
        Ok(None) => {}
        Err(reason) => say!("ocr: could not remember {} reason={}", privacy::at(&job.chat, &job.id), ocr::word(&reason)),
    }
    true
}

/// What the node itself can say about the pipe: when it last wrote a message into the index, and whether
/// the transport is up.
///
/// "This chat is quiet" and "the pipe is stuck" are different facts, and 23/11 an agent spent four
/// sources telling them apart (log uptime, another chat, the alias, the group). `last_received_s` is
/// seconds since ANY message was received and indexed on this node; `connected` is the transport, read
/// from the one place that knows it (the client this instance holds and its own bot state).
fn receive_freshness(now: i64) -> (Option<i64>, bool) {
    let last = health::snapshot().last_index_ms;
    let connected = CLIENT.with(|client| client.borrow().is_some()) && !matches!(bot(), outbox::Bot::Stopped);
    (last.map(|last| ((now - last).max(0)) / 1000), connected)
}

/// Most pending ids one read or search answer lists by name. The count is exact (`pending_total`); the
/// list is the tail, which is what a caller's own just-sent message is in.
const PACE_PENDING: usize = 8;

/// How caught up the writer is, for the answers that say so (`index::Pace`).
///
/// It reads the lanes, never a guess: `INDEX_INBOX` is exactly the records this component has accepted
/// and a later tick will write, so its length and its newest time are the gap between the wire and the
/// index. A history sync still queued is a catch-up the component knows it is behind on.
async fn pace() -> index::Pace {
    let mut pending: Vec<(String, String)> = Vec::new();
    let mut total = 0usize;
    let mut newest_seen = 0i64;
    INDEX_INBOX.with(|inbox| {
        let inbox = inbox.borrow();
        total = inbox.len();
        newest_seen = inbox.iter().map(|(record, _)| record.ts).max().unwrap_or(0);
        // Newest first: the tail of what arrived is the head of the list a read needs to name.
        pending = inbox.iter().rev().take(PACE_PENDING).map(|(record, _)| (record.chat.clone(), record.id.clone())).collect();
    });
    let catching_up = HISTORY_INBOX.with(|inbox| !inbox.borrow().is_empty());
    // WHICH chats are behind and since when: per chat, the OLDEST record still waiting is the instant
    // that chat fell behind. One pass over the inbox the count above already walked.
    let mut oldest: std::collections::HashMap<String, i64> = std::collections::HashMap::new();
    INDEX_INBOX.with(|inbox| {
        for (record, _) in inbox.borrow().iter() {
            let entry = oldest.entry(record.chat.clone()).or_insert(record.ts);
            if record.ts > 0 && (record.ts < *entry || *entry == 0) {
                *entry = record.ts;
            }
        }
    });
    let mut behind: Vec<(String, i64)> = oldest.into_iter().collect();
    behind.sort_by_key(|(_, since)| *since);
    behind.truncate(PACE_PENDING);
    // A HOLE the index recorded (a reconnect's gap, `heal_tick`'s work list) is being behind, even with
    // nothing in the inbox: an answer must not say `current` while one is open.
    let gaps = index::gaps(&IndexKv).await.unwrap_or_default();
    let (catching_up, behind) = index::fold_gaps(catching_up, behind, &gaps);
    index::Pace { pending, pending_total: total, newest_seen, catching_up, behind }
}

/// Refill the OCR inbox from the index when it is empty: images that were indexed without text (the
/// lane was off, the node restarted mid-download, or a history sync wrote them) are still read, one
/// bounded scan per pass and never a re-download the media limits would refuse
/// (`index::ocr_backlog`). The pass also carries the retries: an image whose backoff has passed is in
/// the backlog again, one whose backoff has not is not.
async fn ocr_refill(cfg: &IndexConfig) {
    if !cfg.ocr {
        return;
    }
    let pending = OCR_INBOX.with(|q| q.borrow().len());
    if pending > 0 {
        return;
    }
    let backlog = match index::ocr_backlog(&IndexKv, cfg.ocr_budget, now_ms()).await {
        Ok(backlog) => backlog,
        Err(reason) => {
            say!("ocr: backlog scan failed reason={}", one_line(&reason));
            return;
        }
    };
    let mut queued = 0usize;
    for (chat, id) in backlog {
        OCR_INBOX.with(|q| q.borrow_mut().push_back(OcrJob { chat, id }));
        queued += 1;
    }
    if queued > 0 {
        say!("ocr: {queued} image(s) to read (backlog)");
    }
}

/// One query job: take, decide, answer, settle. Returns true when a job was handled.
async fn query_tick(cfg: &IndexConfig) -> bool {
    use crate::wa::queue::worker;
    if !cfg.enabled {
        return false;
    }
    // The one op list (`index::OPS`) and the seam's must be the same list: the `match` below is
    // exhaustive, and this says the SET agrees as well, so a build that answers a stale list says so
    // here instead of refusing a live caller's op as `bad_op`.
    debug_assert_eq!(crate::index::OPS, seam::Op::ALL, "the worker and the seam disagree about the ops");
    let taken = match worker::take(seam::QUEUE.to_string(), QUERY_WORKER.to_string(), Some(QUERY_LEASE_MS)).await {
        Ok(worker::TakeOutcome::Taken(lease)) => {
            QUERY_NOTE.with(|note| *note.borrow_mut() = None);
            lease
        }
        Ok(worker::TakeOutcome::Empty) => return false,
        Ok(worker::TakeOutcome::Busy(_)) => return false,
        Err(error) => {
            query_note(format!("take refused: {error:?} (is whatsapp.query granted in the manifest?)"));
            return false;
        }
    };
    let job = taken.job;
    let id = job.id;
    // The world's registry (`wa:whatsapp@0.2.0`, `ops.registry`): the op set and its effect classes,
    // answered by the side that knows them. It is not an index question, so it never goes through
    // `Request::decode` - the word is read from the payload and answered here, on the same queue.
    if payload_op(&job.payload).as_deref() == Some(seam::REGISTRY_OP) {
        let body = serde_json::to_vec(&seam::registry()).unwrap_or_default();
        if let Err(error) = worker::done(seam::QUEUE.to_string(), id, QUERY_WORKER.to_string(), body).await {
            query_note(format!("registry not settled for job={id}: {error:?}"));
        }
        return true;
    }
    let (op_text, validated) = match seam::Request::decode(&job.payload) {
        Ok(request) => (request.op.clone(), request.validate()),
        Err(refusal) => (String::new(), Err(refusal)),
    };
    let request = match validated {
        Ok(request) => request,
        Err(refusal) => {
            // A payload this component cannot read is PERMANENT: the same bytes refuse the same way for
            // ever, so it is ANSWERED with its code (an answer settles the job; nothing is retried) and
            // the host turns the code into the tool's own error (`whatsapp_<op>_<code>`). It used to
            // `fail`, which spent the queue's attempts reaching the same wall: measured 13/11 on the
            // account node, a component built before `contacts` existed refused the job `bad_op` twice,
            // dead-lettered it, and the tool answered `whatsapp_contacts_failed state=dead` 20 s later.
            say!("query: refused job={id} op={} code={}", one_line(&op_text), refusal.code);
            let body = serde_json::to_vec(&seam::terminal_refusal(&op_text, &refusal)).unwrap_or_default();
            if let Err(error) = worker::done(seam::QUEUE.to_string(), id, QUERY_WORKER.to_string(), body).await {
                query_note(format!("refusal not settled for job={id}: {error:?}"));
            }
            return true;
        }
    };
    let op = request.op;
    let mut answer = match op {
        // Both answer with how caught up the writer is (`index::Pace`): the records this component has
        // accepted and not written yet, and whether a catch-up is running. A read that cannot show a
        // message it already has says so (`pending`) instead of answering with the picture from before it.
        seam::Op::Search => index::search_paced(&IndexKv, &request, &pace().await).await,
        seam::Op::Read => index::read_paced(&IndexKv, &request, &pace().await).await,
        seam::Op::Message => index::message(&IndexKv, &request).await,
        seam::Op::Reactions => index::reactions(&IndexKv, &request).await,
        seam::Op::Media => index::media(&IndexKv, &request).await,
        seam::Op::Download => download(&request, id, cfg).await,
        seam::Op::Backfill => backfill(&request).await,
        // Which chat a name means (`whatsapp_contacts`), and the same resolution `read` uses.
        seam::Op::Contacts => index::contacts(&IndexKv, &request).await,
    };
    // A read or a search describes the index, so it also says how fresh the index itself is: the node's
    // own receive freshness and the transport, in the same result. A refusal is left alone - it answers
    // a question about the request, not about the index.
    if matches!(op, seam::Op::Read | seam::Op::Search) {
        if let Ok(body) = answer.as_mut() {
            if body.get("ok") == Some(&serde_json::Value::Bool(true)) {
                let (last_received_s, connected) = receive_freshness(now_ms());
                crate::view::note_freshness(body, last_received_s, connected);
            }
        }
    }
    match answer {
        Ok(answer) => {
            // The answer is already bounded (`wa_whatsapp_index::bound`): the queue refuses an oversized
            // result rather than truncating it.
            let bytes = serde_json::to_vec(&answer).unwrap_or_default();
            let counted = answer.get("count").and_then(serde_json::Value::as_u64).unwrap_or(0);
            say!("query: answered job={id} op={} count={counted} bytes={}", op.as_str(), bytes.len());
            if let Err(error) = worker::done(seam::QUEUE.to_string(), id, QUERY_WORKER.to_string(), bytes).await {
                // The answer was computed but not settled: re-answering a query has no effect, so the
                // lease lapses and the next take does the work again.
                query_note(format!("done refused for job={id}: {error:?}"));
            }
        }
        Err(reason) => {
            // A failure here is the store or the network, both worth another attempt; the reason is this
            // component's own word, never message text.
            say!("query: failed job={id} op={} reason={}", op.as_str(), one_line(&reason));
            let stored = format!("{}:{}", if seam::retryable(&reason) { "retry" } else { "permanent" }, one_line(&reason));
            if let Err(error) = worker::fail(seam::QUEUE.to_string(), id, QUERY_WORKER.to_string(), stored).await {
                query_note(format!("fail refused: {error:?}"));
            }
        }
    }
    true
}

/// `whatsapp_download`: decrypt one message's media and hand it back as the job's progress chunks.
///
/// The answer is the manifest ([`seam::Download`]); the bytes never enter the queue's result, which is
/// bounded at 64 KiB. A reason the caller can act on is *answered* (`ok:false`, with the size when it
/// matters) so it is read at once; a transport failure is an `Err`, which the queue retries.
///
/// Everything that can be decided from the index (the chat the one rule accepts, the record, its media,
/// the plaintext bound) is `index::download_plan` - the same code a native test drives. This function
/// is only the client half.
async fn download(request: &seam::Verified, job: u64, cfg: &IndexConfig) -> Result<serde_json::Value, String> {
    use crate::wa::queue::worker;
    // `limit` is the plan itself: `download_plan` already refuses media bigger than what this node will
    // keep (`MAX_STORED_BYTES`), so what is left to decide here is only HOW the bytes travel.
    let (chat, id, media, _limit) = match index::download_plan(&IndexKv, request, cfg.download_max).await? {
        index::DownloadPlan::Refused(answer) => return Ok(answer),
        index::DownloadPlan::Fetch(target) => (target.chat, target.id, target.media, target.limit),
    };
    let started = now_ms();
    let cached = if cfg.enabled && cfg.media_intake {
        index::intake::retrieve(&IndexKv, &chat, &id, request.max_bytes.min(cfg.download_max)).await?
    } else {
        None
    };
    let (bytes, from_cache) = match cached {
        Some((current, bytes)) if current == media => (bytes, true),
        _ if request.cached_only => {
            return Ok(seam::refusal(seam::Op::Download, "not_cached", "no verified intake bytes are available"));
        }
        _ => {
            let Some(client) = CLIENT.with(|c| c.borrow().clone()) else { return Err("not_connected".into()) };
            let params = download_params(&media).ok_or("invalid_media_key")?;
            let bytes = client.download_from_params(&params).await.map_err(|_| "download_failed")?;
            match index::download_plan(&IndexKv, request, cfg.download_max).await? {
                index::DownloadPlan::Fetch(target) if target.media == media => {}
                index::DownloadPlan::Refused(answer) => return Ok(answer),
                _ => return Ok(seam::refusal(seam::Op::Download, "media_changed", "the indexed media changed during download")),
            }
            (bytes, false)
        }
    };
    let took = now_ms() - started;
    // THE FILE, NOT A QUEUE PAYLOAD. The node grants this component a directory to write in (`/downloads`,
    // the manifest's `capabilities.dirs`, mapped to a directory the node owns by
    // `rust/wa-kernel-runtime/src/services.rs`), so a 4.3 MB video - or a 40 MB one - is a download.
    // A node that granted nothing, or a disk that refused, keeps the old path, and there the transport is
    // the bound: the bytes ride the job's progress stream, which `wa:queue` caps at 1 MiB.
    let stored = if from_cache { None } else { store_at_downloads(&bytes, &id, &media.filename, &media.mime) };
    if stored.is_none() && bytes.len() as u64 > seam::MAX_DOWNLOAD_BYTES {
        return Ok(seam::download_too_large_answer(bytes.len() as u64));
    }
    let chunks = match stored {
        Some(_) => 0,
        None => bytes.len().div_ceil(DOWNLOAD_CHUNK).max(1) as u32,
    };
    // The first entry of each attempt is a header naming the job, so a retried download can be told
    // apart from the chunks a failed attempt already wrote: the reader takes the *last* header.
    if stored.is_none() {
        if let Err(error) = worker::progress(seam::QUEUE.to_string(), job, seam::download_header(job)).await {
            return Err(format!("progress:{}", one_line(&format!("{error:?}"))));
        }
        for chunk in bytes.chunks(DOWNLOAD_CHUNK) {
            if from_cache && index::intake::current(&IndexKv, &chat, &id, request.max_bytes.min(cfg.download_max)).await?.as_ref() != Some(&media) {
                return Ok(seam::refusal(seam::Op::Download, "media_changed", "the indexed media is no longer eligible"));
            }
            if let Err(error) = worker::progress(seam::QUEUE.to_string(), job, chunk.to_vec()).await {
                return Err(format!("progress:{}", one_line(&format!("{error:?}"))));
            }
        }
    }
    let manifest = seam::Download {
        chat: chat.clone(),
        id: id.clone(),
        kind: media.kind.clone(),
        mime: media.mime.clone(),
        filename: media.filename.clone(),
        sha256: media.sha256.clone(),
        bytes: bytes.len() as u64,
        chunks,
        path: stored.clone(),
    };
    say!("download: ok job={job} kind={} bytes={} chunks={chunks} took_ms={took}", manifest.kind, manifest.bytes);
    let mut answer = seam::answer(seam::Op::Download, serde_json::to_value(&manifest).unwrap_or_default());
    answer["bytes"] = serde_json::Value::from(manifest.bytes);
    Ok(answer)
}

/// Where the node lets this component put a downloaded file: the `/downloads` preopen the manifest
/// declares (`capabilities.dirs`), which the node maps to a directory it owns. `Some(path)` means the
/// bytes are ON DISK and nothing rides the queue; `None` means this node granted nothing or the write
/// failed, and the caller falls back to the transport-bounded path.
///
/// The name is the message id plus what the sender called the file, sanitised the same way the host's
/// own `file_name` does it: no separators, no leading dot, a short alphanumeric extension.
fn store_at_downloads(bytes: &[u8], id: &str, filename: &str, mime: &str) -> Option<String> {
    let safe_id: String = id.chars().filter(char::is_ascii_alphanumeric).take(24).collect();
    let cleaned: String = filename
        .chars()
        .map(|ch| if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.') { ch } else { '_' })
        .take(80)
        .collect();
    let (stem, extension) = match cleaned.rsplit_once('.') {
        Some((stem, ext)) if !ext.is_empty() && ext.len() <= 5 && ext.chars().all(|ch| ch.is_ascii_alphanumeric()) => {
            (stem.to_string(), ext.to_ascii_lowercase())
        }
        _ => (cleaned.clone(), extension_for(mime).to_string()),
    };
    let stem: String = stem.trim_matches(|ch| ch == '.' || ch == '_').chars().map(|ch| if ch == '.' { '_' } else { ch }).take(60).collect();
    let stem = if stem.is_empty() { "media".to_string() } else { stem };
    let safe_id = if safe_id.is_empty() { "media".to_string() } else { safe_id };
    let name = format!("{safe_id}-{stem}.{extension}");
    let path = format!("/downloads/{name}");
    std::fs::write(&path, bytes).ok().map(|()| path)
}

fn extension_for(mime: &str) -> &'static str {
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

// ---- the past: history sync and the on-demand request ----------------------------------------
//
// A linked device is not given the account's whole history on connect: WhatsApp sends `historySync`
// blobs (on link, on re-link, in chunks) and answers an explicit per-chat request. Both reach the
// index through this lane: the event handler queues the blob (compressed, bounded), the main loop
// drains it one conversation at a time under `history::Budget`, and `whatsapp_backfill` is the tool
// that asks the phone for more. Nothing here logs or answers with message text.

/// How many history syncs may wait for the drain. A phone sends a handful of chunks in a burst; a
/// queue deeper than this is a component that cannot keep up, and dropping the oldest blob is better
/// than holding four multi-megabyte payloads it will never get to.
const HISTORY_PENDING: usize = 4;

/// Who we are, for attributing a backfilled message of our own: the PN and the LID the client knows.
fn own_jids(client: &whatsapp_rust::Client) -> history::SelfJids {
    history::SelfJids {
        pn: client.pn().map(|jid| jid.to_string()).unwrap_or_default(),
        lid: client.lid().map(|jid| jid.to_string()).unwrap_or_default(),
    }
}

/// Index one history sync: the whole of the past this node will hold, bounded, one blob per tick.
async fn history_tick(cfg: &IndexConfig) -> bool {
    let Some(lazy) = HISTORY_INBOX.with(|inbox| inbox.borrow_mut().pop_front()) else { return false };
    if cfg.history.is_off() {
        // `index_history: false` is a decision, not a queue: what arrived is dropped here and said
        // once, so a node that turned the past off pays nothing and still sees that it came in.
        say!("history: off; a sync of {} bytes dropped", lazy.decompressed_size());
        return true;
    }
    let me = CLIENT.with(|c| c.borrow().clone()).map(|client| own_jids(&client)).unwrap_or_default();
    let store = cfg.intake_store();
    let mut plan = history::Plan::new(cfg.history);
    let mut total = history::Progress::default();
    // One conversation at a time: `HistorySyncStream` inflates and decodes the blob incrementally, so
    // the memory this holds is the largest single conversation, not the whole sync.
    let mut stream = lazy.stream();
    loop {
        match stream.next_conversation() {
            Ok(Some(conversation)) => {
                total.merge(history::drain_conversation(&store, &conversation, &me, &mut plan, now_ms()).await);
                if total.stopped.is_some() {
                    break;
                }
            }
            Ok(None) => break,
            Err(_) => {
                // The blob is truncated or corrupt: what decoded is indexed, the rest is reported.
                say!("history: decode stopped after {} conversation(s)", total.conversations);
                break;
            }
        }
    }
    say!(
        "history: sync_type={} chunk={:?} progress={:?} bytes={} skipped_conversations={} keeping_days={} {}",
        lazy.sync_type(),
        lazy.chunk_order(),
        lazy.progress(),
        lazy.decompressed_size(),
        stream.skipped_conversations(),
        cfg.history.keep_ms / 86_400_000,
        total.line()
    );
    true
}

/// How often a heal round runs. A hole is minutes to days old, so a minute is fast enough to matter and
/// far too slow to be a storm of requests to the phone (the query lane ticks every 200 ms; healing must
/// not).
const HEAL_EVERY: Duration = Duration::from_secs(60);

/// One heal round: take the holes the index recorded (`index::gaps`), turn at most
/// `history::HEAL_PER_ROUND` of them into asks (`history::heal_asks`), and make each ask the call the
/// backfill lane already makes. A hole is cleared by the drain when the fetched range arrives, so this
/// does not track answers: it asks, and the index says when it is healed.
async fn heal_tick(state: &mut Instant) -> bool {
    if Instant::now() < *state {
        return false;
    }
    *state = Instant::now() + HEAL_EVERY;
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else { return false };
    let asks = match history::heal_asks(&IndexKv).await {
        Ok(asks) => asks,
        Err(reason) => {
            say!("heal: cannot read the holes: {}", history::one_word(&reason));
            return false;
        }
    };
    let (mut asked, mut refused) = (0usize, 0usize);
    for ask in &asks {
        let Ok(jid) = crate::chat::jid(&ask.chat) else {
            refused += 1;
            continue;
        };
        match client.fetch_message_history(&jid, &ask.id, ask.from_me, ask.ts, ask.count as i32).await {
            Ok(_request_id) => asked += 1,
            Err(_) => refused += 1,
        }
    }
    if asked + refused > 0 {
        // Counts only, as the backfill lane logs it: one request per chat, and how far back it reaches.
        say!("heal: asked the phone for {asked} chat(s) x {}, refused={refused}", history::HEAL_PER_CHAT);
    }
    asked > 0
}

/// `whatsapp_backfill`: ask the primary phone for messages older than the index holds.
///
/// The answer is what was *asked for* - chat, anchor, count - never a message: the phone answers
/// through the protocol, the sync lands in [`HISTORY_INBOX`], and the same drain that indexes a
/// relink indexes it, marked `source: history`. A client that is not connected is an `Err` (the queue
/// retries a disconnected component); a chat the index has never seen still gets a request, from the
/// phone's newest messages.
async fn backfill(request: &seam::Verified) -> Result<serde_json::Value, String> {
    let Some(client) = CLIENT.with(|c| c.borrow().clone()) else {
        // Retryable: a node that is (re)connecting answers the same question once it is up.
        return Err("not_connected".to_string());
    };
    // The index's accepted chat IS a JID string now (`d73978315`), so there is nothing to convert.
    let chat = request.chat.as_deref();
    let anchors = history::anchors(&IndexKv, chat, request.limit).await?;
    if anchors.is_empty() {
        return Ok(seam::answer(
            seam::Op::Backfill,
            seam::backfill_answer(
                Vec::new(),
                "the index holds no chat yet: a live message or a history sync has to arrive first",
            ),
        ));
    }
    let mut asked: Vec<seam::BackfillChat> = Vec::new();
    let mut refused = 0usize;
    for anchor in &anchors {
        // The anchor's chat comes out of the index (or is the chat the caller named). It becomes the
        // library's typed JID through the one rule, so a chat the index holds under a spelling the
        // query lane accepts is a chat the phone is asked about, and one it refuses is counted.
        let Ok(jid) = crate::chat::jid(&anchor.chat) else {
            refused += 1;
            continue;
        };
        // One message to our own phone per chat: the anchor it needs and how far back to go.
        match client
            .fetch_message_history(&jid, &anchor.id, anchor.from_me, anchor.ts, anchor.count as i32)
            .await
        {
            Ok(_request_id) => asked.push(anchor.to_seam()),
            Err(_) => refused += 1,
        }
    }
    say!(
        "history: asked the primary phone for {} chat(s) x {} message(s), refused={refused}",
        asked.len(),
        request.limit
    );
    let note = match refused {
        0 => String::new(),
        n => format!("{n} chat(s) could not be asked: the primary phone did not accept the request"),
    };
    Ok(seam::answer(seam::Op::Backfill, seam::backfill_answer(asked, &note)))
}

/// The CDN's notion of the blob, from the record's own kind.
fn media_type(kind: &str) -> whatsapp_rust::download::MediaType {
    use whatsapp_rust::download::MediaType;
    match kind {
        "image" => MediaType::Image,
        "video" => MediaType::Video,
        "audio" | "voice" => MediaType::Audio,
        "sticker" => MediaType::Sticker,
        _ => MediaType::Document,
    }
}

/// Retention: delete what fell out of the window, in bounded passes (`index::prune`).
async fn prune_index(cfg: &IndexConfig) {
    match index::prune(&IndexKv, now_ms(), cfg.retention, cfg.prune_budget).await {
        // A pass that only walked past a restored month is still a pass an operator wants to see: it is
        // the difference between "retention ran and kept them on purpose" and "retention stopped".
        Ok(pruned) if pruned.records > 0 || pruned.restored_months > 0 => say!(
            "index: pruned {} record(s) more={} retention_days={} restored_months={}",
            pruned.records,
            pruned.more,
            cfg.retention.days,
            pruned.restored_months
        ),
        Ok(_) => {}
        Err(reason) => say!("index: prune failed reason={reason}"),
    }
}

// ---- Runtime --------------------------------------------------------------------------------

struct HostRuntime;
// Single-threaded guest: the runtime never crosses a thread, and neither do the tasks it spawns.
unsafe impl Send for HostRuntime {}
unsafe impl Sync for HostRuntime {}

#[async_trait(?Send)]
impl Runtime for HostRuntime {
    fn spawn(&self, future: Pin<Box<dyn Future<Output = ()> + 'static>>) -> AbortHandle {
        let (task, handle) = futures::future::abortable(future);
        let abort = handle.clone();
        spawn_task(Box::pin(async move {
            let _ = task.await;
        }));
        AbortHandle::new(move || abort.abort())
    }
    /// A timer the runtime suspends this task on: `wasi:clocks@0.3.0.wait-for`, not a thread sleep
    /// and not an entry in a timer list the guest has to wake.
    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Future<Output = ()>>> {
        Box::pin(wait(duration))
    }
    fn spawn_blocking(&self, f: Box<dyn FnOnce() + 'static>) -> Pin<Box<dyn Future<Output = ()>>> {
        f();
        Box::pin(std::future::ready(()))
    }
    fn yield_now(&self) -> Option<Pin<Box<dyn Future<Output = ()>>>> {
        Some(Box::pin(std::future::ready(())))
    }
    fn yield_frequency(&self) -> u32 {
        1
    }
}

// ---- Transport over wa:kernel/websocket -------------------------------------------------------

/// What the protocol asks the socket to do; the socket task owns the socket itself.
enum Outgoing {
    Frame(Bytes),
    Close,
}

struct HostTransport {
    out: async_channel::Sender<Outgoing>,
}

#[async_trait(?Send)]
impl Transport for HostTransport {
    async fn send(&self, data: Bytes) -> Result<(), anyhow::Error> {
        // `async_channel` gives backpressure: a full queue parks this task instead of dropping a
        // frame, which is what 0.1's non-blocking `wa_ws.send` could not do.
        self.out.send(Outgoing::Frame(data)).await.map_err(|_| anyhow::anyhow!("websocket closed"))
    }
    async fn disconnect(&self) {
        let _ = self.out.send(Outgoing::Close).await;
    }
}

struct HostTransportFactory;

#[async_trait(?Send)]
impl TransportFactory for HostTransportFactory {
    async fn create_transport(&self) -> Result<(Arc<dyn Transport>, async_channel::Receiver<TransportEvent>), anyhow::Error> {
        let socket = websocket::Socket::connect(WHATSAPP_WEB_WS_URL.to_string(), Some(WHATSAPP_WEB_ORIGIN.to_string()))
            .await
            .map_err(|e| anyhow::anyhow!("websocket connect: {e:?}"))?;
        let (out, outgoing) = async_channel::unbounded::<Outgoing>();
        let (events, received) = async_channel::unbounded::<TransportEvent>();
        let _ = events.try_send(TransportEvent::Connected);
        spawn_task(Box::pin(pump(socket, outgoing, events)));
        say!("transport: connected");
        Ok((Arc::new(HostTransport { out }), received))
    }
}

/// The socket task: the inbound `stream<list<u8>>` and the outbound queue, joined. This is what the
/// 0.1 guest's `pump_sockets` + `wake_io` + 5 ms nap loop did, as one select over two streams.
async fn pump(socket: websocket::Socket, outgoing: async_channel::Receiver<Outgoing>, events: async_channel::Sender<TransportEvent>) {
    let frames = socket.messages();
    let inbound = futures::stream::unfold(frames, |mut frames| async move {
        frames.next().await.map(|frame| (Step::Inbound(frame), frames))
    });
    // The outbound queue ends when every transport handle is dropped, which is a disconnect.
    let outbound = outgoing.map(Step::Outbound).chain(futures::stream::once(async { Step::OutboundClosed }));
    let mut steps = Box::pin(futures::stream::select(inbound, outbound));
    while let Some(step) = steps.next().await {
        match step {
            Step::Inbound(frame) => {
                if events.try_send(TransportEvent::DataReceived(Bytes::from(frame))).is_err() {
                    return;
                }
            }
            Step::Outbound(Outgoing::Frame(frame)) => {
                if let Err(error) = socket.send(frame.to_vec()).await {
                    say!("transport: send failed ({error:?})");
                    let _ = events.try_send(TransportEvent::Disconnected(DisconnectReason::StreamEnded));
                    socket.close(1000, "send failed".into());
                    return;
                }
            }
            Step::Outbound(Outgoing::Close) | Step::OutboundClosed => {
                socket.close(1000, "bye".into());
                return;
            }
        }
    }
    say!("transport: stream ended");
    let _ = events.try_send(TransportEvent::Disconnected(DisconnectReason::StreamEnded));
}

enum Step {
    Inbound(Vec<u8>),
    Outbound(Outgoing),
    OutboundClosed,
}

// ---- HttpClient over wa:kernel/http -----------------------------------------------------------

struct HostHttp(Option<usize>);

#[async_trait(?Send)]
impl HttpClient for HostHttp {
    async fn execute(&self, request: HttpRequest) -> anyhow::Result<HttpResponse> {
        let req = khttp::Request {
            method: request.method,
            url: request.url,
            headers: request.headers.into_iter().collect(),
            body: request.body.map(|b| b.to_vec()).unwrap_or_default(),
        };
        // One awaitable exchange instead of `start` + a poll loop; the body is a stream, drained
        // here into the bytes the protocol's HttpClient contract promises.
        let response = khttp::send(req).await.map_err(|e| anyhow::anyhow!("http exchange: {e:?}"))?;
        let status_code = response.status();
        let mut body = Vec::new();
        let mut chunks = response.body();
        while let Some(chunk) = chunks.next().await {
            if self.0.is_some_and(|cap| chunk.len() > cap.saturating_sub(body.len())) {
                anyhow::bail!("media response exceeds byte limit");
            }
            body.extend_from_slice(&chunk);
        }
        Ok(HttpResponse { status_code, body })
    }
}

fn download_params(media: &crate::record::Media) -> Option<whatsapp_rust::download::DownloadParams> {
    Some(whatsapp_rust::download::DownloadParams {
        direct_path: media.direct_path.clone(),
        media_key: Some(unhex(&media.media_key)?),
        file_sha256: unhex(&media.sha256).unwrap_or_default(),
        file_enc_sha256: unhex(&media.enc_sha256),
        file_length: media.size,
        media_type: media_type(&media.kind),
    })
}

async fn fetch_intake(media: crate::record::Media) -> Result<Vec<u8>, ()> {
    use whatsapp_rust::download::MediaDownloader;
    let params = download_params(&media).ok_or(())?;
    // CBC padding plus the wire MAC fit in 32 extra bytes. Use the library's
    // default CDN route with a dedicated bounded HTTP adapter, not the bot's shared adapter.
    let downloader = MediaDownloader::with_default_hosts(Arc::new(HostHttp(Some(media.size as usize + 32))), Arc::new(HostRuntime));
    let fetch = std::pin::pin!(downloader.download(&params));
    let timeout = std::pin::pin!(wait(Duration::from_secs(15)));
    match futures::future::select(fetch, timeout).await {
        futures::future::Either::Left((result, _)) => result.map_err(|_| ()),
        futures::future::Either::Right(_) => Err(()),
    }
}

// ---- the wall clock: wacore reads no clock on wasm32 unless given one ---------------------------
// Without this every timestamp is 1970 and the phone rejects the pair-code registration
// ("could not link device"). WASI's clock_time_get is the real wall clock under wasmtime.

struct WasiClock;
impl wacore::time::TimeProvider for WasiClock {
    fn now_millis(&self) -> i64 {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
    }
}

// ---- logging: route whatsapp-rust's `log` records into the service log -------------------------

struct Logger(log::LevelFilter);
impl log::Log for Logger {
    fn enabled(&self, meta: &log::Metadata) -> bool {
        meta.level() <= self.0
    }
    fn log(&self, record: &log::Record) {
        if self.enabled(record.metadata()) {
            say!("{} {}: {}", record.level(), record.target(), record.args());
        }
    }
    fn flush(&self) {}
}

// ---- the service ----------------------------------------------------------------------------

struct Service;
export!(Service);

impl exports::wa::kernel::service::Guest for Service {
    /// One suspendable call: the runtime parks it while it waits, and it returns when the
    /// supervisor asks it to stop (or when the protocol loop gives up).
    async fn run(config: String) -> Result<(), String> {
        serve(serde_json::from_str(&config).unwrap_or_default()).await;
        Ok(())
    }
}

/// The main loop's cadence: how often the pipeline re-reads its own queues. It is not a poll of
/// host I/O - the host has its own task - only of what the tasks in this process left behind.
const TICK: Duration = Duration::from_millis(100);

async fn serve(config: serde_json::Value) {
    let level = match config["log"].as_str().unwrap_or("info") {
        "debug" => log::LevelFilter::Debug,
        "trace" => log::LevelFilter::Trace,
        "warn" => log::LevelFilter::Warn,
        _ => log::LevelFilter::Info,
    };
    let _ = log::set_boxed_logger(Box::new(Logger(level))).map(|_| log::set_max_level(level));
    let _ = wacore::time::set_time_provider(WasiClock);
    say!("clock: {} ms since epoch", wacore::time::now_millis());
    let pair_phone = config["pair_phone"].as_str().map(str::to_string);
    let language = config["language"].as_str().unwrap_or("pt").to_string();
    let post = posting::PostConfig::from_json(&config);
    let index = IndexConfig::from_json(&config);
    if let Some(seconds) = config["fresh_seconds"].as_i64() {
        let policy = queue::Policy { fresh_ms: seconds.clamp(60, 86_400) * 1000, ..queue::Policy::default() };
        QUEUE.with(|q| *q.borrow_mut() = queue::AudioQueue::new(policy));
    }
    // What the last run left behind: the deletion-notice counters, any hold an older build left (lifted
    // there, once, and counted in one line), and queued (or interrupted) voice notes.
    restore_state().await;
    say!(
        "transcription: language {language}, posting {} (allow {:?}), alerts {}, stream_edits {} (min {} s, edit every {} s), blocked chats {} (operator configuration; no mutation can block a chat)",
        if post.post { "on" } else { "off" },
        post.allow,
        if post.alerts { "on" } else { "off" },
        post.stream_edits,
        post.stream_min_seconds,
        post.edit_interval_ms / 1000,
        post.held.len()
    );
    say!(
        "index: {} (retention {} days, prune every {} s by {}, download <= {} KiB, history {} per sync bounded by that same {} days)",
        if index.enabled { "on" } else { "off" },
        index.retention.days,
        index.prune_every.as_secs(),
        index.prune_budget,
        index.download_max / 1024,
        index.history.per_sync,
        index.history.keep_ms / 86_400_000
    );
    // A definition that still sets the removed caps is not refused - it is reported once, because a
    // key that silently stopped meaning anything is a decision nothing honours (13/11: the operator
    // removed the 200-per-chat and 2000-total history caps; the age bounds the past now).
    if config["index_history_per_chat"].as_u64().is_some() || config["index_history_total"].as_u64().is_some() {
        say!(
            "index: index_history_per_chat / index_history_total are gone and are ignored; the past is bounded by index_retention_days ({} days) and index_history_per_sync",
            index.history.keep_ms / 86_400_000
        );
    }
    say!("wa-whatsapp: starting (pairing by {})", if pair_phone.is_some() { "code" } else { "QR" });
    // The health line: once now, so a restart is dated, and then every health_every_seconds. A
    // component that transcribes but never posts looks like a broken one from outside (23/11) - this
    // line says the mode and the last time each of the three actually worked.
    let posting_mode = if post.post { "on" } else { "off" };
    say!("{}", health::line(posting_mode));
    let health_every = std::time::Duration::from_secs(
        config["health_every_seconds"].as_u64().unwrap_or(300).clamp(30, 86_400),
    );
    let tasks = Tasks::start();
    spawn_task(Box::pin(async move {
        loop {
            HostRuntime.sleep(health_every).await;
            say!("{}", health::line(posting_mode));
        }
    }));
    let runtime = HostRuntime;
    say!("wa-whatsapp: starting the protocol task");
    spawn_task(Box::pin(async move {
        use whatsapp_rust::prelude::*;
        use wacore::store::traits::DeviceStore;
        let backend = match store::PersistentBackend::open().await {
            Ok((backend, restored)) => {
                say!("store: {restored} entries restored");
                backend
            }
            Err(error) => {
                say!("store: unavailable ({error}); not starting");
                return;
            }
        };
        // A paired device on disk must never be replaced by a fresh one, even if the replay failed:
        // check the stored record itself, not only what the replay produced.
        let stored_paired = store::stored_device_paired().await;
        let paired = backend.load().await.ok().flatten().is_some_and(|d| d.pn.is_some());
        if stored_paired && !paired {
            say!("store: a paired device is on disk but the replay did not restore it; refusing to pair over it");
            return;
        }
        let pair_phone = if paired { None } else { pair_phone };
        say!("device: {}", if paired { "restored (no pairing needed)" } else { "new (pairing)" });
        let mut builder = Bot::builder()
            .with_backend(backend)
            .with_runtime(runtime)
            .with_transport_factory(HostTransportFactory)
            .with_http_client(HostHttp(None))
            .on_qr_code(|code, _timeout| async move { say!("pairing QR: {code}") })
            .on_pair_code(|code, timeout| async move { say!("PAIRING CODE: {code} (valid {}s) - WhatsApp > Linked devices > Link with phone number", timeout.as_secs()) })
            .on_connected(|client| {
                CLIENT.with(|c| *c.borrow_mut() = Some(client));
                async move {
                    // The one transition that makes this instance allowed to claim a send.
                    set_bot(outbox::Bot::Connected);
                    say!("CONNECTED");
                    lifecycle::report(lifecycle::Health::Ready, None);
                }
            })
            .on_logged_out(|_client| async move { say!("LOGGED OUT") })
            // The past arrives as its own event, not as messages: one `historySync` notification per
            // chunk, carrying a compressed blob. The handler only queues it - decoding megabytes on
            // the dispatch path would stall every message behind it - and logs its metadata.
            .on_event_for(&[EventKind::HistorySync], |event, _client| async move {
                let Event::HistorySync(lazy) = &*event else { return };
                let pending = HISTORY_INBOX.with(|inbox| {
                    let mut inbox = inbox.borrow_mut();
                    if inbox.len() >= HISTORY_PENDING {
                        inbox.pop_front();
                    }
                    inbox.push_back((**lazy).clone());
                    inbox.len()
                });
                say!(
                    "history: received sync_type={} chunk={:?} progress={:?} bytes={} pending={pending}",
                    lazy.sync_type(),
                    lazy.chunk_order(),
                    lazy.progress(),
                    lazy.decompressed_size()
                );
            })
            // The names the phone's address book syncs to a linked device, and the push names contacts
            // change to. This is the half no message carries: the *saved* name is the operator's own word
            // for a person and the one they type into a search, while a push name is only what the person
            // calls themselves (13/11: `q: "Laura"` answered 0 while the phone's address book knew her).
            .on_event_for(&[EventKind::ContactUpdate, EventKind::PushNameUpdate], |event, _client| async move {
                let job = match &*event {
                    Event::ContactUpdate(update) => {
                        let action = &update.action;
                        // `saveOnPrimaryAddressbook` false is WhatsApp saying the operator never saved
                        // this contact: the addresses are still worth knowing (that is how a `@lid`
                        // learns its phone number) and the name is not theirs to answer with.
                        let saved = action.save_on_primary_addressbook.unwrap_or(true);
                        let full = action.full_name.clone().unwrap_or_default();
                        let first = action.first_name.clone().unwrap_or_default();
                        let name = if saved {
                            if full.trim().is_empty() { first.trim().to_string() } else { full.trim().to_string() }
                        } else {
                            String::new()
                        };
                        let mut jids = vec![update.jid.to_string()];
                        jids.extend(action.lid_jid.clone());
                        jids.extend(action.pn_jid.clone());
                        let numbers: Vec<String> = jids.iter().filter(|jid| jid.ends_with("@s.whatsapp.net")).cloned().collect();
                        // Counted, so the line that reports what a synced collection carried has a fact
                        // behind it instead of an inference.
                        count_action("contact");
                        // Metadata only, never the name: the address is hashed by `privacy`.
                        say!(
                            "contact: address book entry {} saved={saved} named={}",
                            privacy::at(&update.jid.to_string(), ""),
                            !name.is_empty()
                        );
                        ContactJob::Address {
                            contact: index::AddressBookContact { jids, name, numbers, at: now_ms() },
                            full: update.from_full_sync,
                        }
                    }
                    Event::PushNameUpdate(update) => {
                        say!("contact: push name changed {}", privacy::at(&update.jid.to_string(), ""));
                        ContactJob::PushName {
                            chat: update.jid.to_string(),
                            name: update.new_push_name.clone(),
                            at: now_ms(),
                        }
                    }
                    _ => return,
                };
                CONTACTS_INBOX.with(|inbox| {
                    let mut inbox = inbox.borrow_mut();
                    if inbox.len() >= CONTACTS_PENDING {
                        // A burst beyond the bound drops the oldest: the next full sync re-sends the
                        // whole address book, and a stale name is worse than a name learned late.
                        inbox.pop_front();
                    }
                    inbox.push_back(job);
                    inbox.len()
                });
            })
            // Every OTHER app-state action `whatsapp-rust` dispatches, counted so a synced collection can be
            // described by what it carried instead of by what its version did. These are chat setters, not
            // address-book entries, and counting them is what lets one line say which action types
            // arrived and that `contact` was not among them.
            .on_event_for(
                &[
                    EventKind::PinUpdate,
                    EventKind::MuteUpdate,
                    EventKind::ArchiveUpdate,
                    EventKind::StarUpdate,
                    EventKind::MarkChatAsReadUpdate,
                    EventKind::DeleteChatUpdate,
                    EventKind::ClearChatUpdate,
                    EventKind::UserStatusMuteUpdate,
                    EventKind::DeleteMessageForMeUpdate,
                    EventKind::LabelEditUpdate,
                    EventKind::LabelAssociationUpdate,
                ],
                |event, _client| async move {
                    count_action(action_name(&event));
                },
            )
            .on_message(|ctx| {
                let line = format!("message {} kind={} media={}", privacy::at(&ctx.info.source.chat.to_string(), &ctx.info.id), ctx.info.r#type, ctx.info.media_type);
                let base = ctx.message.get_base_message();
                let chat = ctx.info.source.chat.to_string();
                // Revokes and edits are the only source mutations we can see: each names the message ID
                // it changes, and the index flags THAT message (`apply_notice`). No mutation can put a
                // chat on hold any more (the owner's decision of 23/11).
                let kind = match base.protocol_message.as_option().map(|pm| pm.r#type) {
                    Some(Some(wap::message::protocol_message::Type::REVOKE)) => Some("revoke"),
                    Some(Some(wap::message::protocol_message::Type::MESSAGE_EDIT)) => Some("edit"),
                    _ => match ctx.info.edit {
                        wacore::types::message::EditAttribute::SenderRevoke | wacore::types::message::EditAttribute::AdminRevoke => Some("revoke"),
                        wacore::types::message::EditAttribute::MessageEdit => Some("edit"),
                        _ => None,
                    },
                };
                if let Some(kind) = kind {
                    if let Some((target, key_chat)) = base.protocol_message.as_option().and_then(|pm| pm.key.as_option()).map(|k| (k.id.clone().unwrap_or_default(), k.remote_jid.clone().unwrap_or_default())) {
                        // Proved when the mutation's key names this chat; a DM may be journaled under
                        // its LID while the key carries the PN, which is exactly the unproven case
                        // (proven later from the recorded author, holds.rs `reprove`).
                        let scope_proven = key_chat.is_empty() || crate::notices::same_chat(&key_chat, &chat);
                        INBOX_MUTATIONS.with(|m| {
                            m.borrow_mut().push(Notice {
                                chat: chat.clone(),
                                kind: kind.to_string(),
                                target,
                                // The notice's author is the envelope's sender, never the key's
                                // participant (that is the author of the message being changed).
                                sender: ctx.info.source.sender.to_string(),
                                sender_alt: ctx.info.source.sender_alt.as_ref().map(|j| j.to_string()).unwrap_or_default(),
                                own: ctx.info.source.is_from_me,
                                owner: false,
                                scope_proven,
                                at_ms: ctx.info.timestamp.timestamp_millis(),
                            })
                        });
                    }
                }
                let skip = chat == "status@broadcast" || chat.ends_with("@newsletter");
                // The index sees every message of every chat this component follows, whatever its kind:
                // text, media, a location, a contact card, a poll, and the reactions/edits/revokes that
                // change another message (index.rs). Status and newsletter traffic is not a chat and is
                // skipped, as the pipeline already did.
                if !skip {
                    let envelope = record::Envelope {
                        chat: chat.clone(),
                        id: ctx.info.id.to_string(),
                        sender: ctx.info.source.sender.to_string(),
                        sender_alt: ctx.info.source.sender_alt.as_ref().map(|j| j.to_string()).unwrap_or_default(),
                        own: ctx.info.source.is_from_me,
                        group: ctx.info.source.is_group,
                        ts: ctx.info.timestamp.timestamp_millis(),
                        received: now_ms(),
                        push_name: ctx.info.push_name.clone(),
                        // A live message carries no business name: WhatsApp puts `verifiedBizName` on the
                        // history-sync entry only (record.rs `Envelope::business`).
                        business: String::new(),
                    };
                    let entry = record::from_message(&envelope, &ctx.message);
                    INDEX_INBOX.with(|q| q.borrow_mut().push_back((entry, 0)));
                }
                if let (Some(audio), false) = (base.audio_message.as_option(), skip) {
                    AUDIO_INBOX.with(|q| {
                        q.borrow_mut().push(AudioJob {
                            chat: ctx.info.source.chat.clone(),
                            sender: ctx.info.source.sender.clone(),
                            sender_alt: ctx.info.source.sender_alt.as_ref().map(|j| j.to_string()).unwrap_or_default(),
                            id: ctx.info.id.to_string(),
                            // A group is named by its subject, which the pipeline fetches (alerts.rs
                            // title_of); the push name in a group is the sender's.
                            title: alerts::title_of(ctx.info.source.is_group, &ctx.info.push_name, None),
                            own: ctx.info.source.is_from_me,
                            sent_ms: ctx.info.timestamp.timestamp_millis(),
                            received_ms: now_ms(),
                            message: ctx.message.clone(),
                            audio: audio.clone(),
                        })
                    });
                }
                async move { say!("{line}") }
            });
        if let Some(phone) = pair_phone {
            builder = builder.with_pair_code(wacore::pair_code::PairCodeOptions { phone_number: phone, ..Default::default() });
        }
        lifecycle::report(lifecycle::Health::Starting, None);
        match builder.build().await {
            Ok(bot) => bot.run().await,
            Err(error) => say!("build failed: {error}"),
        }
        // THE END OF THIS INSTANCE'S BOT. Whatever ended it (a conflict with another device, a logout,
        // a dropped session with auto-reconnect off), this instance can never send again - so it says
        // so before the line that has always been here, and the outbox stops claiming from this tick.
        bot_is_gone();
        say!("bot stopped");
    }));
    futures::pin_mut!(tasks);
    let main = main_loop(&language, &post, &index);
    futures::pin_mut!(main);
    // Whichever finishes ends the service: the driver never does, so in practice the main loop.
    futures::future::select(tasks, main).await;
    say!("wa-whatsapp: stopped");
}

/// The pipeline's own loop: admit what the message handler handed over, settle what the tasks
/// finished, dispatch the next lane, send the alert batch, persist. Every wait in it is an await on
/// a runtime timer, and a stop is noticed within one tick.
async fn main_loop(language: &str, post: &posting::PostConfig, index: &IndexConfig) {
    let mut last_tick = Instant::now();
    let mut last_outbox = Instant::now();
    let mut last_query = Instant::now();
    let mut last_prune = Instant::now();
    let mut last_ocr = Instant::now();
    let mut last_intake = Instant::now();
    let mut intake_cursor = None;
    // Where this connection stands on the phone's address book (`address_book_tick`): the budget and the
    // timer are per connection, and `ix/ab/full` is what makes the whole thing settle for good.
    let mut address_book = AddressBookRun::new();
    // Whether the name-side walk has already said it is rebuilding, so a multi-minute rebuild is two
    // lines (start, done) and not one per tick.
    let mut names_announced = false;
    // Where the address-book <-> `@lid` join stands (`alias_tick`).
    let mut aliases = AliasRun::new();
    // When the next heal round may ask the phone (heal_tick).
    let mut heal_at = Instant::now();
    // When the next subject round may ask the phone (subjects_tick).
    let mut subjects = SubjectRun::new();
    loop {
        for notice in INBOX_MUTATIONS.with(|m| std::mem::take(&mut *m.borrow_mut())) {
            apply_notice(notice).await;
        }
        for job in AUDIO_INBOX.with(|q| std::mem::take(&mut *q.borrow_mut())) {
            admit(job).await;
        }
        // The index first, so a message that just arrived is already findable when the query lane is
        // asked about it: the same tick's order, not a race between two independent loops.
        index_inbox(index).await;
        // Then the names the phone synced: an address-book name written after the record it belongs to
        // is the name a `contacts` query finds one tick later, and one written before it is picked up
        // by `card_touch`. Either order answers; this one costs the fewer cards written twice.
        contact_inbox(index.enabled).await;
        // The whole address book, supervised: a device paired by an older build was never sent the name
        // this index answers from, so the first connected tick asks for the whole collection - and asks
        // AGAIN on a timer, because a request is not an answer (`process_sync_task` can return without
        // contacting the server at all). It settles on the first of: the index received the book, the
        // account has no saved contact, no app-state key, or the per-connection budget. It runs HERE and
        // not in the `on_connected` handler because that handler's future must be `Send` and holding the
        // client across an await makes it not one.
        if index.enabled {
            let connected = bot() == outbox::Bot::Connected;
            address_book_tick(&mut address_book, connected).await;
        }
        // Then the name side of the same index, from the records already stored: an index that
        // arrived without its cards answers `whatsapp_contacts` with no chat at all until this ran.
        if index.enabled {
            backfill_names(&mut names_announced).await;
        }
        // Then the join between the address book (keyed by phone number) and the chats WhatsApp
        // journals under a `@lid`: a saved name reaches the chat it belongs to whichever key it has.
        if index.enabled {
            alias_tick(&mut aliases).await;
        }
        // The group names still missing (item 4): metadata fetches, bounded per pass.
        if index.enabled {
            subject_tick(&mut subjects, bot() == outbox::Bot::Connected).await;
        }
        // Then the past: one history sync per tick, bounded by its budget (`history.rs`), so a relink
        // cannot starve the pipeline it arrived in.
        history_tick(index).await;
        // Then the holes a reconnect left (`heal_tick`, once a minute): the drain above just recorded
        // them, and the ask is the same call the backfill lane makes. Nothing new crosses to the phone.
        if index.enabled {
            heal_tick(&mut heal_at).await;
        }
        settle_completions().await;
        // The drain (`wa:kernel/drain@0.2.0`, `wit/wa.wit`): a hot swap is replacing this instance, so
        // take no new work. Everything is settled here - `outbox_tick` and `query_tick` settle the job
        // they took in the same iteration they took it, and this line is after them - so there is
        // nothing half-applied to retry, which is the whole reason the handshake exists. The call is
        // made once, after the work in hand finished, and the kernel stops the instance as soon as it
        // reads it.
        if drain::draining() {
            say!("drained: no work in flight, ready to stop");
            persist_state().await;
            drain::idle();
            // Returning is safe and is what the last generation of the run does: the runner treats a
            // run that reported idle as *stopping*, never as a crash to restart (services.rs), so this
            // instance cannot come back beside the one that replaced it.
            return;
        }
        // The bot is gone: nothing this instance does can be sent or answered, so the pipeline goes
        // with it. The host's own loop then restarts *one* instance (with backoff), and the queue keeps
        // the job for whoever is up - an instance that stays alive without a bot only claims work it
        // cannot do (the 09-11 failure: a replaced instance's outbox went on failing sends while the
        // replacement was CONNECTED).
        if bot() == outbox::Bot::Stopped {
            say!("bot stopped: this instance takes no more work");
            persist_state().await;
            return;
        }
        if last_tick.elapsed() >= TICK * 2 {
            last_tick = Instant::now();
            dispatch(language, post);
            send_alerts(post.alerts);
            persist_state().await;
        }
        // The explicit-send outbox, on its own cadence and after the transcription pipeline: a
        // requested message is never allowed to delay a voice note that is already decoding, and an
        // idle outbox costs one read a second rather than one per pipeline tick.
        if last_outbox.elapsed() >= OUTBOX_EVERY {
            last_outbox = Instant::now();
            outbox_tick().await;
        }
        // The query lane (`whatsapp.query`), after the pipeline and the outbox for the same reason: a
        // question never delays a voice note, and an idle lane costs five reads a second.
        if last_query.elapsed() >= QUERY_EVERY {
            last_query = Instant::now();
            // One tick drains every queued query, and a backlog can outlive the drain deadline: the
            // lane stops taking questions the moment a swap asks, so the one it is answering is the
            // last (a query is read-only, so an untaken one is answered by the next instance).
            while !drain::draining() && query_tick(index).await {}
        }
        if index.enabled && last_prune.elapsed() >= index.prune_every {
            last_prune = Instant::now();
            prune_index(index).await;
        }
        // The OCR lane, after the index (a just-arrived photo is already a record) and before the
        // next tick: one image per turn, because the kernel's reader is one warm worker. It is
        // skipped while a swap is draining - a read in flight would outlive the deadline, and the
        // next instance finds the image in the backlog.
        if index.enabled && !drain::draining() {
            ocr_tick(index).await;
            if last_ocr.elapsed() >= index.ocr_every {
                last_ocr = Instant::now();
                ocr_refill(index).await;
            }
        }
        if index.enabled && index.media_intake && !drain::draining()
            && last_intake.elapsed() >= Duration::from_secs(2)
        {
            last_intake = Instant::now();
            if index::intake::tick(&IndexKv, &mut intake_cursor, index.download_max, index.media_journal, fetch_intake).await.is_err() {
                say!("index media intake: storage operation failed or Journal refused publication");
            }
        }
        if lifecycle::stopping() {
            say!("wa-whatsapp: stopping");
            persist_state().await;
            return;
        }
        wait(TICK).await;
    }
}
