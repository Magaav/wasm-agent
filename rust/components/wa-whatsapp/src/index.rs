//! The message index: every received message, in the component's own kv, queryable.
//!
//! The store is the component's `wa:kernel/kv` namespace, so the index is bounded by the same storage
//! grant as the rest of the component's state and is never visible to another component. Keys live
//! below one prefix ([`PREFIX`]) because the queue has its own sub-namespace (`q/`), the protocol store
//! its own (`ses/`, `pk/`, …) and the transcription pipeline its own (`tx/`); one owner per prefix is
//! what keeps a scan from walking into somebody else's keys.
//!
//! ```text
//! ix/m/<chat>/<inv(ts)>/<id>            the record, JSON            (a thread read: newest first)
//! ix/id/<chat>/<id>                     inv(ts)                     (id -> thread key, media, download)
//! ix/s/<sender>/<inv(ts)>/<id>/<chat>   empty                       (by sender)
//! ix/k/<kind>/<inv(ts)>/<id>/<chat>     empty                       (by kind)
//! ix/w/<token>/<inv(ts)>/<id>/<chat>    empty                       (normalized-token index)
//! ix/x/<chat>/<id>/<reactor>/<emoji>    reaction, JSON              (folded onto its target)
//! ix/all/<ts>/<chat>/<id>              `history` | empty            (age order: retention walks it)
//! ix/pend/<chat>/<id>                   a mutation for a message not indexed yet
//! ix/media-intake/<chat>/<id>           empty                       (pending media reference)
//! ix/ocr/<chat>/<id>                    the OCR lane's mark, JSON      (a terminal reason or a retry)
//! ```
//!
//! `inv(ts)` is `u64::MAX - ts` as fixed-width hex, so an ascending scan yields the newest message
//! first and `<before>` is a cursor: the graph and the transcript read the same direction as the phone.
//! `ix/all` is the opposite (plain `ts`, oldest first) because retention walks from the oldest.
//!
//! Decisions worth naming:
//!
//! * **A message that has not arrived yet is not a hole.** A revoke or an edit can arrive before the
//!   message it names (a re-delivery, a history sync); the mutation is kept under `ix/pend` and, for a
//!   deletion, as a tombstone by MESSAGE ID under `ix/tomb` (`key_tombstone`), so the message is flagged
//!   deleted on arrival under whichever chat spelling the wire used for it.
//! * **Reactions are folded, not threads.** A reaction is recorded (who, which emoji, to which message)
//!   and attached to its target; `read` shows it on the message, and it is not a separate bubble.
//!   An empty emoji is a removal: the same actor's row is deleted, not overwritten with a blank.
//! * **Deleting a message flags it and KEEPS it** (the owner's decision of 23/11: *"it should only flag it
//!   got deleted, and keep the content in case i want to know"*). The record gains `deleted`,
//!   `deleted_at` and `deleted_by`, keeps its text, transcript, OCR text, media metadata and token keys,
//!   and every read and search hit carries the flag beside the content. An edit keeps the earlier text
//!   in `previous_text` and stores the new one. No deletion touches another message of the chat, and no
//!   deletion holds the chat.
//! * **Retention is by age, in bounded passes.** No count is maintained (a counter that drifts is a
//!   counter that deletes live data); [`prune`] walks `ix/all` from the oldest and stops at the first
//!   record inside the window or at its budget, and the caller runs it again next tick.
use crate::notices::Tombstone;
use crate::record::{self, Record};
use std::collections::{BTreeSet, HashMap, HashSet};
use wa_whatsapp_index as seam;

/// Every key this module owns starts here (the component's `kv.write` policy rules it as `ix/*`).
pub const PREFIX: &str = "ix/";
/// Most token keys one record writes. A long document's caption is not a thesaurus.
pub const MAX_TOKENS: usize = seam::MAX_TOKENS;
/// How many candidates one narrowing may collect before the answer is "narrow it down".
const CANDIDATE_BUDGET: usize = 2_000;
/// How many records a search may load to rank them.
const LOAD_BUDGET: usize = 400;
/// Page size for a scan.
const PAGE: usize = 200;
/// Most reactions folded onto one message in an answer.
const MAX_FOLDED: usize = seam::MAX_LISTED;
/// How many chat cards (chats this node has seen) one name question may read.
const CARD_BUDGET: usize = 2_000;

/// How many times a record whose write was refused is handed back to the ingest lane before it is
/// reported and dropped.
///
/// This is a decision and not a host call, so it is here, beside the keys it protects, and measured by
/// `cargo test` - the lane that uses it (`guest::index_inbox`) is wasm-only. The refusal a record
/// actually meets is the component's kv grant running out of tokens for the minute
/// (`capability_rate_limited`, `policies/default.json`); a bucket refills in 60 s, so a handful of the
/// lane's one-second ticks is enough, and a store that refuses one record for any other reason forever
/// must not become a stuck inbox.
pub const RETRY_LIMIT: u8 = 8;

/// What the ingest lane does with a record whose write was refused, given how many times it already
/// has been.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    /// Hand it back: the refusal is (almost always) the write budget, which refills.
    Retry,
    /// Report it and let it go: a record that has been refused this many times is not going to be
    /// written by trying once more, and a line is better than an inbox that never drains.
    Drop,
}

/// The policy of [`Refused`], in one place.
pub fn refused(attempts: u8) -> Refused {
    if attempts < RETRY_LIMIT {
        Refused::Retry
    } else {
        Refused::Drop
    }
}

// ---- the store seam ------------------------------------------------------------------------------

/// One page of a scan: `(key, value)` pairs, ordered by key.
pub type Page = Vec<(Vec<u8>, Vec<u8>)>;

/// The four kv calls this module needs, in the shape the guest's async kv has.
///
/// `wa:kernel@0.2`'s kv is `async fn`; a native test's is immediate. Keeping the trait async is what
/// lets the same `put`/`search`/`prune` code run in the component and in `cargo test` (the tests drive
/// it with [`Memory`], which is the same contract without a host).
pub trait Store {
    /// Opt-in intake using the node's `whatsapp_download` limit.
    fn media_intake_limit(&self) -> Option<u64> {
        None
    }

    fn get<'a>(&'a self, key: &'a [u8]) -> impl std::future::Future<Output = Result<Option<Vec<u8>>, String>> + 'a;
    fn set<'a>(&'a self, key: &'a [u8], value: &'a [u8]) -> impl std::future::Future<Output = Result<(), String>> + 'a;
    fn del<'a>(&'a self, key: &'a [u8]) -> impl std::future::Future<Output = Result<(), String>> + 'a;
    /// Entries under `prefix`, ordered by key, after `cursor` (exclusive).
    fn scan<'a>(
        &'a self,
        prefix: &'a [u8],
        cursor: Option<Vec<u8>>,
        limit: usize,
    ) -> impl std::future::Future<Output = Result<Page, String>> + 'a;
}

/// An in-memory store: the tests' host, ordered by key exactly as `wa:kernel/kv` is.
#[derive(Default)]
pub struct Memory {
    media_intake_limit: Option<u64>,
    keys: std::cell::RefCell<std::collections::BTreeMap<Vec<u8>, Vec<u8>>>,
}

impl Memory {
    pub fn new() -> Memory {
        Memory::default()
    }

    pub fn len(&self) -> usize {
        self.keys.borrow().len()
    }

    pub fn is_empty(&self) -> bool {
        self.keys.borrow().is_empty()
    }

    /// Every key currently stored, for the tests that assert a deletion took its secondary keys too.
    pub fn keys(&self) -> Vec<String> {
        self.keys.borrow().keys().map(|key| String::from_utf8_lossy(key).into_owned()).collect()
    }
}

impl Store for Memory {
    fn media_intake_limit(&self) -> Option<u64> {
        self.media_intake_limit
    }

    fn get<'a>(&'a self, key: &'a [u8]) -> impl std::future::Future<Output = Result<Option<Vec<u8>>, String>> + 'a {
        let found = self.keys.borrow().get(key).cloned();
        async move { Ok(found) }
    }

    fn set<'a>(&'a self, key: &'a [u8], value: &'a [u8]) -> impl std::future::Future<Output = Result<(), String>> + 'a {
        self.keys.borrow_mut().insert(key.to_vec(), value.to_vec());
        async move { Ok(()) }
    }

    fn del<'a>(&'a self, key: &'a [u8]) -> impl std::future::Future<Output = Result<(), String>> + 'a {
        self.keys.borrow_mut().remove(key);
        async move { Ok(()) }
    }

    fn scan<'a>(
        &'a self,
        prefix: &'a [u8],
        cursor: Option<Vec<u8>>,
        limit: usize,
    ) -> impl std::future::Future<Output = Result<Page, String>> + 'a {
        let found: Page = self
            .keys
            .borrow()
            .iter()
            .filter(|(key, _)| key.starts_with(prefix))
            .filter(|(key, _)| cursor.as_deref().is_none_or(|cursor| key.as_slice() > cursor))
            .take(limit.max(1))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
        async move { Ok(found) }
    }
}

// ---- keys ----------------------------------------------------------------------------------------

/// `u64::MAX - ts`, 16 hex digits: ascending order is newest first.
fn inv(ts: i64) -> String {
    format!("{:016x}", u64::MAX - (ts.max(0) as u64))
}

/// `ts`, 16 hex digits: ascending order is oldest first.
fn age(ts: i64) -> String {
    format!("{:016x}", ts.max(0) as u64)
}

// The layout itself lives in the seam (`wa_whatsapp_index::keys`), because the node now cuts a month
// out of this index into an archive and puts it back: a second copy of these `format!`s here would be a
// cut that misses a key and a restore that writes a month nobody can search
// (`docs/WHATSAPP-ARCHIVE.md`). These keep the names this module's code reads by.
fn from_age(text: &str) -> Option<i64> {
    seam::keys::from_age(text)
}

fn key_message(chat: &str, ts: i64, id: &str) -> String {
    seam::keys::message(chat, ts, id)
}

fn key_id(chat: &str, id: &str) -> String {
    seam::keys::id(chat, id)
}

fn key_age(ts: i64, chat: &str, id: &str) -> String {
    seam::keys::age_key(ts, chat, id)
}

fn key_sender(sender: &str, ts: i64, id: &str, chat: &str) -> String {
    seam::keys::sender(sender, ts, id, chat)
}

fn key_kind(kind: &str, ts: i64, id: &str, chat: &str) -> String {
    seam::keys::kind(kind, ts, id, chat)
}

fn key_token(token: &str, ts: i64, id: &str, chat: &str) -> String {
    seam::keys::token(token, ts, id, chat)
}

fn key_reaction(chat: &str, target: &str, reactor: &str, emoji: &str) -> String {
    seam::keys::reaction(chat, target, reactor, emoji)
}

fn reaction_prefix(chat: &str, target: &str) -> String {
    seam::keys::reaction_prefix(chat, target)
}

/// The months loaded back from their archives, as `[start, end)` ranges in the age order.
///
/// One small scan of `ix/arc/` (`docs/WHATSAPP-ARCHIVE.md`); an unreadable or foreign mark is skipped,
/// because a mark that cannot name a range cannot protect one.
async fn restored_ranges<S: Store>(store: &S) -> Result<Vec<(i64, i64)>, String> {
    let prefix = seam::keys::archive_prefix();
    let mut out: Vec<(i64, i64)> = Vec::new();
    let mut cursor: Option<Vec<u8>> = None;
    loop {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), 64).await?;
        if page.is_empty() {
            break;
        }
        cursor = page.last().map(|(key, _)| key.clone());
        let short = page.len() < 64;
        for (key, _) in page {
            let text = String::from_utf8_lossy(&key).into_owned();
            if let Some(month) = text.strip_prefix(&prefix) {
                if let Ok(range) = seam::month::bounds(month) {
                    out.push(range);
                }
            }
        }
        if short {
            break;
        }
    }
    out.sort();
    out.dedup();
    Ok(out)
}

/// A scan cursor that sits after every age key below `end_ms`.
///
/// `age()` is fixed-width hex, and no chat id starts with a character above `U+10FFFF`'s bytes, so this
/// key sorts after the last entry of the passed range and before the first entry at or after `end_ms`.
fn jump_key(end_ms: i64) -> Vec<u8> {
    format!("{PREFIX}all/{}/\u{10FFFF}", age(end_ms - 1)).into_bytes()
}

fn key_pending(chat: &str, id: &str) -> String {
    format!("{PREFIX}pend/{chat}/{id}")
}

/// ix/tomb/<id> -> a deletion notice that named a message this store does not hold: the message is
/// flagged deleted the moment it arrives, under WHATEVER chat form it arrives (a re-delivery, a history
/// sync, a backfill). It is keyed by the message id alone on purpose: the notice's own chat spelling and
/// the spelling a later arrival uses are exactly the pair that did not meet on 23/11
/// (fence_here=0 fence_anywhere=1 in the component log), and a message id is unique in WhatsApp.
fn key_tombstone(id: &str) -> String {
    format!("{PREFIX}tomb/{id}")
}

/// One image the OCR lane already answered: [`OcrMark`] as JSON. Without it the lane's backlog pass
/// would re-download the same screenshot every pass to learn the same thing
/// (`docs/WHATSAPP-OCR.md`).
fn key_ocr_seen(chat: &str, id: &str) -> String {
    seam::keys::ocr_seen(chat, id)
}

// ---- the chats, by the name this node observed ---------------------------------------------------

/// `ix/ct/<chat>` -> one [`ChatCard`].
///
/// It exists because a name is a question the message index can answer without a second store: every
/// inbound message carries the sender's push name, and a group's subject is fetched for an alert
/// anyway. Keeping the answer beside the index (one small row per chat, rewritten on each message)
/// makes `whatsapp_contacts` one bounded scan, instead of one record load per chat the account has
/// ever talked in.
fn key_card(chat: &str) -> String {
    seam::keys::chat_card(chat)
}

/// `ix/ab/<jid>` -> one [`AddressBookContact`]: what the phone's address book says about that address.
///
/// It is its own row, not a flag on the card, because the two arrive in an order nobody controls: the
/// phone syncs the address book when the operator pairs a device or saves a contact, and the index
/// learns a chat when a message arrives. A name that only existed on a card could not be written for a
/// chat this node has never heard from, and a name written only when a message arrives would be lost
/// for the chats the operator asks about before they say anything (13/11, `q: "Laura"` -> 0 while the
/// phone's own address book knew her).
fn key_address(jid: &str) -> String {
    format!("{PREFIX}ab/{jid}")
}

/// `ix/al/<jid>` -> the same person's other address: `<lid>@lid` -> `<pn>@s.whatsapp.net` and back.
///
/// WhatsApp keys a contact action by the phone number (`<pn>@s.whatsapp.net`) while it journals the
/// chat with that person under their hidden `@lid`, so the address-book row and the chat card name the
/// same person under two keys that never meet (15/11: the operator saved `Laura <3`, the row held the
/// name, and `contacts({q:"Laura <3"})` found nothing because her chat is a `@lid`). This row is the
/// join, written both ways so either side finds the other with one read. It is only ever written from
/// evidence: the envelope's `sender_alt` in a direct chat, the LID<->PN mapping `whatsapp-rust` keeps
/// (`lid/<lid>` in the component store, learned from usync and peer messages), or the phone number a
/// `@lid` card already carries. It survives a restart because it is a kv row like the card.
fn key_alias(jid: &str) -> String {
    format!("{PREFIX}al/{jid}")
}

/// `ix/bf/alias` -> the last card key the alias walk folded; `ix/bf/alias/done` -> it reached the end.
fn key_alias_walk() -> String {
    format!("{PREFIX}bf/alias")
}

fn key_alias_walk_done() -> String {
    format!("{PREFIX}bf/alias/done")
}

/// `ix/ab/sync` -> a word: this store has already asked the phone for its whole address book.
///
/// It exists because WhatsApp sends a linked device the contact catalogue when it pairs and only when
/// it asks afterwards, so a device paired before this index kept names must ask once. The mark is what
/// keeps that to ONE request per store instead of one per reconnect (an app-state sync worker keeps the
/// collection current with versions after that).
fn key_address_sync() -> String {
    format!("{PREFIX}ab/sync")
}

/// Has this store already asked the phone for the whole address book?
pub async fn address_sync_done<S: Store>(store: &S) -> Result<bool, String> {
    Ok(store.get(key_address_sync().as_bytes()).await?.is_some())
}

/// Record that it has (see [`key_address_sync`]).
pub async fn mark_address_sync<S: Store>(store: &S) -> Result<(), String> {
    store.set(key_address_sync().as_bytes(), b"1").await
}

/// `ix/ab/full` -> a word: a full-sync snapshot of the phone's contact collection has actually been
/// applied to this index.
///
/// It exists because asking is not receiving. `ix/ab/sync` says the phone was asked; the snapshot it
/// answers with can still be refused wholesale - `wacore`'s `snapshot_is_stale` drops any snapshot at
/// or below the collection's persisted version (`"incoming v9 <= persisted v9"`), and the store
/// persists that version while it never persists the collection's own records, so the contact actions
/// it stands for are gone. A store in exactly that state is indistinguishable from a correctly synced
/// one by `ix/ab/sync` alone, which is why 14/11 answered 0 for every saved name while the mark said
/// the book had been asked for. This is the mark that separates "asked" from "received".
fn key_address_full() -> String {
    format!("{PREFIX}ab/full")
}

/// Has the book reached this index FROM THE COLLECTION THAT CARRIES IT?
///
/// The mark stores the collection's own name, not a bare flag, because a bare flag cannot say which
/// collection it is about - and the 14/11 night deploy proved what that costs. That build wrote this mark
/// after asking `regular`, a collection that carries no contact at all, so a store on the account node now
/// holds a "received" mark for a book it never received. Reading the value against
/// [`CONTACT_COLLECTION`] is what makes that mark stale rather than binding: `1` is not
/// `critical_unblock_low`, so the recovery runs again instead of settling on a claim that was wrong.
pub async fn address_full_done<S: Store>(store: &S) -> Result<bool, String> {
    let Some(value) = store.get(key_address_full().as_bytes()).await? else { return Ok(false) };
    Ok(value == CONTACT_COLLECTION.as_bytes())
}

/// Record that one has (see [`key_address_full`]): the collection it arrived from.
pub async fn mark_address_full<S: Store>(store: &S) -> Result<(), String> {
    store.set(key_address_full().as_bytes(), CONTACT_COLLECTION.as_bytes()).await
}

/// `ix/ab/attempts` -> a decimal count: how many full-snapshot requests this connection has spent
/// while the index still did not hold the book.
///
/// It exists because ASKING IS NOT RECEIVING, and the 14/11 night deploy is why. `process_sync_task`
/// returns `()` and may return without contacting the server at all: a collection another sync already
/// holds answers `ReservationSkip::EquivalentSyncInFlight` and returns (a `debug!` line, no retry, no
/// warning), and a connection that cannot reach the server yet answers `Deferred`. The live log said
/// `whole address book requested from the phone (once per store)` and then nothing at all for 25
/// minutes, with `address_book: 0` - one request is not evidence of one answer. This counter is the
/// bound: a bounded number of real attempts, and a closing line that says how many happened.
fn key_address_attempts() -> String {
    format!("{PREFIX}ab/attempts")
}

/// How many requests this connection has spent.
pub async fn address_attempts<S: Store>(store: &S) -> Result<u32, String> {
    Ok(store
        .get(key_address_attempts().as_bytes())
        .await?
        .and_then(|value| String::from_utf8_lossy(&value).parse::<u32>().ok())
        .unwrap_or(0))
}

/// Record one more request, and answer the new count. Saturating: this is a bound, not an odometer.
pub async fn bump_address_attempts<S: Store>(store: &S) -> Result<u32, String> {
    let next = address_attempts(store).await?.saturating_add(1);
    store.set(key_address_attempts().as_bytes(), next.to_string().as_bytes()).await?;
    Ok(next)
}

/// Forget the spent requests: a NEW connection gets its own budget.
///
/// The budget is per connection, not per store, because what it bounds is a connection's chances at
/// this: the request that was skipped was skipped against work in flight on that connection, and a
/// reconnect is exactly the event that clears the holder. `ix/ab/full` is what ends the recovery for
/// good; this only decides how hard one connection tries.
pub async fn clear_address_attempts<S: Store>(store: &S) -> Result<(), String> {
    store.del(key_address_attempts().as_bytes()).await
}

/// Most times one connection asks the phone for the whole contact collection before it stops and says
/// so. Six is enough to outlast a connect-time sync that is still holding the collection and a
/// reconnect; few enough that a device whose key will never arrive does not ask forever.
pub const ADDRESS_ATTEMPT_CAP: u32 = 6;

/// The collection that carries the phone's address book.
///
/// It is NOT `regular`, and the 14/11 night deploy is why this is written down: the index asked `regular`
/// for a full snapshot, logged `the contact collection synced to v9 and carried no saved contact: this
/// account has none on the phone`, and the operator's phone had his wife saved.
///
/// The protocol's own schema registry says where contacts live, and it is a different collection:
/// `wacore_appstate::schemas::CONTACT` (action `contact`, field `contactAction`) and
/// `wacore_appstate::schemas::LID_CONTACT` (action `lid_contact`, field `lidContactAction`) are BOTH
/// declared on `Collection::CriticalUnblockLow`, and those two are the only contact actions in the
/// registry. `whatsapp-rust` writes the same thing where it sends one: `WAWebContactSync writes
/// ["contact", jid] to critical_unblock_low` (`features/chat_actions.rs`). So this is the one collection
/// to ask, and asking any other one can only ever answer "not here".
///
/// It also carries `lid_contact`, the `@lid`<->PN pairing; `whatsapp-rust` does not dispatch that action
/// as an event, so the mapping this index keeps comes from the `lidJid`/`pnJid` fields of the `contact`
/// action itself (`guest`'s contact handler).
pub const CONTACT_COLLECTION: &str = "critical_unblock_low";

/// The app-state patch a full-sync request must name, derived from the protocol's schema registry.
///
/// This is the ONE place the collection this index wants becomes the name a request carries, and the
/// 14/11 05:50 deploy is why it is a function here instead of a `match` in `guest`: that build logged
/// `full critical_unblock_low snapshot requested` and every request went out as `regular`, because the
/// guest matched `CONTACT_COLLECTION` to `WAPatchName::Regular` when its argument changed shape. The
/// library writes this value straight into the IQ - `attr("name", name.as_str())`
/// (`whatsapp-rust/src/client/app_state.rs`) - so a wrong mapping here is a wrong request on the wire,
/// and the answer comes back for the wrong collection (a `regular` snapshot that is then dropped as
/// stale: `incoming v9 <= persisted v9`).
///
/// It maps `schemas::CONTACT.collection` - the collection the protocol declares `contact` on - rather
/// than a string typed here, and the match is total over the registry's collections, so a new collection
/// cannot be silently projected to `Regular`.
pub fn contact_patch_name() -> wacore::appstate::patch_decode::WAPatchName {
    use wacore::appstate::patch_decode::WAPatchName;
    use wacore_appstate::schemas::Collection;
    match wacore_appstate::schemas::CONTACT.collection {
        Collection::CriticalBlock => WAPatchName::CriticalBlock,
        Collection::CriticalUnblockLow => WAPatchName::CriticalUnblockLow,
        Collection::Regular => WAPatchName::Regular,
        Collection::RegularLow => WAPatchName::RegularLow,
        Collection::RegularHigh => WAPatchName::RegularHigh,
    }
}

/// What one attempt at bringing the address book in must do.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AddressBookStep {
    /// A full-sync request was issued on this call - after resetting the collection's persisted version
    /// when that was what hid it. Whether the server ANSWERED is not known here: that is what the next
    /// step asks, and why asking again is part of the design and not a retry of last resort.
    Requested { attempts: u32, reset: bool },
    /// The index holds the book. Nothing is ever owed again for this store.
    Received,
    /// The collection synced back to a version above zero after this node reset it - so an answer WAS
    /// applied and the request was not skipped.
    ///
    /// Deliberately only that fact. What the sync CARRIED is the caller's to count (the action events it
    /// observes), because a version moving says nothing about the mutations: the 14/11 deploy turned
    /// exactly this state into "this account has none on the phone", which the data did not support and
    /// which was wrong.
    Synced { version: u64 },
    /// No app-state sync key is stored. The snapshot cannot be decoded at all, and the key can only
    /// come from the phone, so this is the one state that must be SAID rather than retried.
    KeysMissing,
    /// This connection has spent its requests. Said once, then the next connection gets a fresh budget.
    Exhausted { attempts: u32 },
}

/// The decision, with no I/O of its own: what one attempt must do, given five facts.
///
/// The order is the point, and each branch is a state measured on the live account:
///
/// * `full` first: a store that received the book - or proved it has none - is finished forever.
/// * no key: nothing can be decoded, and only the phone can fix it. Said, not retried.
/// * a reset this process performed, followed by a version above zero, is the collection having synced
///   back - the processor is the only writer of a version - so an answer was applied. It says nothing
///   about WHAT was in it.
/// * the budget, so a device that cannot be answered does not ask forever.
/// * otherwise ask, resetting first when a persisted version is what would get the snapshot dropped as
///   stale (`wacore`'s `snapshot_is_stale`: `incoming v9 <= persisted v9`).
pub fn address_book_decision(
    persisted_version: u64,
    full: bool,
    attempts: u32,
    has_keys: bool,
    reset_performed: bool,
) -> AddressBookStep {
    if full {
        return AddressBookStep::Received;
    }
    if !has_keys {
        return AddressBookStep::KeysMissing;
    }
    if reset_performed && persisted_version > 0 {
        return AddressBookStep::Synced { version: persisted_version };
    }
    if attempts >= ADDRESS_ATTEMPT_CAP {
        return AddressBookStep::Exhausted { attempts };
    }
    AddressBookStep::Requested { attempts, reset: persisted_version > 0 }
}

/// What the index needs from the app-state store, and nothing more.
///
/// Four calls, all about ONE collection: its persisted version, the write that takes it back to zero,
/// whether a sync key exists to decode an answer with, and the request itself. The device record, the
/// pairing and every other collection's state are deliberately not reachable from here - a resync of
/// the address book must never be able to touch the identity or the pairing, and the way to guarantee
/// that is to have no call for it.
pub trait AddressBookAppState {
    fn persisted_version(&self, collection: &str) -> impl std::future::Future<Output = Result<u64, String>>;
    /// Reset one collection's local version so the next snapshot is applied as fresh.
    fn reset_collection(&self, collection: &str) -> impl std::future::Future<Output = Result<(), String>>;
    /// Whether any app-state sync key is stored. Without one a snapshot cannot be decoded, and no
    /// amount of asking produces the key: it is shared by the phone.
    fn has_sync_keys(&self) -> impl std::future::Future<Output = Result<bool, String>>;
    /// Ask the server for the collection whole (a full-sync snapshot request, the same IQ a newly
    /// linked device sends). It may return without sending anything - a collection another sync holds
    /// is skipped - which is exactly why the caller verifies by effect instead of trusting the return.
    fn request_full_sync(&self, collection: &str) -> impl std::future::Future<Output = Result<(), String>>;
}

/// One supervised attempt: decide, reset if that is what the decision says, and ask.
///
/// `reset_performed` is the caller's memory of this connection: it is what turns "the version is above
/// zero" from "still hidden" into "it synced back and carried nothing". `Err` is a store that cannot be
/// read or written; the caller keeps its previous state rather than deciding on half the facts.
pub async fn advance_address_book<S: Store, A: AddressBookAppState>(
    store: &S,
    app: &A,
    reset_performed: &mut bool,
) -> Result<AddressBookStep, String> {
    let full = address_full_done(store).await?;
    let attempts = address_attempts(store).await?;
    let has_keys = app.has_sync_keys().await?;
    let version = app.persisted_version(CONTACT_COLLECTION).await?;
    let decision = address_book_decision(version, full, attempts, has_keys, *reset_performed);
    match decision {
        AddressBookStep::Received | AddressBookStep::KeysMissing | AddressBookStep::Exhausted { .. } => {
            Ok(decision)
        }
        AddressBookStep::Synced { .. } => {
            // An answer was applied to this collection. The loop settles on it - asking again would bring
            // the same answer - and the caller reports what it OBSERVED it to carry, which is the only
            // thing this state establishes.
            let _ = mark_address_full(store).await;
            Ok(decision)
        }
        AddressBookStep::Requested { reset, .. } => {
            if reset {
                app.reset_collection(CONTACT_COLLECTION).await?;
                *reset_performed = true;
            }
            let attempts = bump_address_attempts(store).await?;
            // Best-effort: `ix/ab/sync` is the diagnostic that says a request was ever made, and a
            // refused write must not stop the request itself.
            let _ = mark_address_sync(store).await;
            app.request_full_sync(CONTACT_COLLECTION).await?;
            Ok(AddressBookStep::Requested { attempts, reset })
        }
    }
}

/// Most names one card keeps: enough for a person's rename history and a group's active members,
/// few enough that the row stays small.
const CARD_NAMES: usize = 12;
/// Most phone numbers one card keeps: the chat's own, and the ones the address book and the envelopes
/// taught the index for the same person (a PN and the LID it is also journaled under).
const CARD_NUMBERS: usize = 4;
/// Shortest run of digits a query may be read as a phone number, and longest one may be: a Brazilian
/// mobile without its country code is 11 digits, an international number is at most 15, and a stray
/// "2" in a name is not a number to resolve.
const NUMBER_DIGITS: usize = 7;
const MAX_NUMBER_DIGITS: usize = 15;
/// Most addresses one contact action may name: the JID it applies to, its `lidJid`, its `pnJid`.
const CONTACT_JIDS: usize = 4;
/// Most chats one shared contact card may name: a contact array can be long, and every entry it
/// points at costs a read and (when it lands) a write against the component's kv grant.
const CONTACT_CARDS: usize = 8;

/// Where a name came from. These words are model-facing (`name_source`, `matched_source`), so they are
/// part of the answer's contract and never change silently:
///
/// * `address_book` - the name the operator saved for this contact on the phone (the app-state contact
///   action WhatsApp syncs to linked devices). Their own word for the person, and the one they type.
/// * `push_name` - the name the contact writes on their own messages.
/// * `profile` - the name WhatsApp shows for a business account
///   (`WebMessageInfo.verifiedBizName`, which only a history-sync entry carries).
/// * `contact_card` - a card somebody shared that names this chat's number (weaker than the two above).
pub const SOURCE_ADDRESS_BOOK: &str = "address_book";
pub const SOURCE_PUSH_NAME: &str = "push_name";
pub const SOURCE_PROFILE: &str = "profile";
pub const SOURCE_CONTACT_CARD: &str = "contact_card";

/// One name this node has seen, with how often and how recently.
#[derive(Clone, Debug, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct CardName {
    /// As it was written on the wire (the push name, or the group subject).
    pub name: String,
    /// [`record::fold`] of it: what a query is compared against.
    pub folded: String,
    pub rows: u32,
    pub first: i64,
    pub last: i64,
    /// True when this name was seen on the chat's *own* messages (a direct chat's contact), never on
    /// a group member's.
    pub sender: bool,
    /// True when the name came from a contact card somebody shared, naming this chat's phone number.
    /// It is evidence about that number and not a guess - but it is weaker than the name the person
    /// writes on their own messages, so [`ChatCard::best_name`] only falls back to it.
    pub card: bool,
    /// True when the phone's address book knows this chat by this name (`address_book`).
    pub address_book: bool,
    /// True when this is a business account's own name (`profile`).
    pub profile: bool,
}

impl CardName {
    /// The source word a reader is told. One name can be true of several sources (the same string as
    /// push name and as address-book entry): the strongest is the one said, so a reader is never told
    /// "push_name" about a name the operator saved themselves.
    pub fn source(&self) -> &'static str {
        if self.address_book {
            SOURCE_ADDRESS_BOOK
        } else if self.sender {
            SOURCE_PUSH_NAME
        } else if self.profile {
            SOURCE_PROFILE
        } else if self.card {
            SOURCE_CONTACT_CARD
        } else {
            ""
        }
    }
}

/// One chat as the index knows it: its address, what kind it is, and every name seen there.
#[derive(Clone, Debug, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct ChatCard {
    pub chat: String,
    pub group: bool,
    /// A group's subject, when this node fetched it (alerts, or a metadata lookup). Empty until then:
    /// a group is not named after its members, and a guess here would point a reader at a wrong chat.
    pub subject: String,
    pub names: Vec<CardName>,
    /// The phone numbers this chat is known by, digits only: its own address when it is a
    /// `<digits>@s.whatsapp.net` chat, plus the number the address book and the envelopes taught the
    /// index for the same person. A chat WhatsApp journals under its `@lid` is found by the number the
    /// operator has in their phone, which is the only spelling of it they know.
    pub numbers: Vec<String>,
    pub first: i64,
    pub last: i64,
    pub rows: u32,
}

/// The digits of a text: what a phone number is compared by, so `+55 (19) 99482-7533`,
/// `5519994827533` and `5519994827533@s.whatsapp.net` are one number and not three.
pub fn digits_of(text: &str) -> String {
    text.chars().filter(char::is_ascii_digit).collect()
}

/// Whether two digit strings are the same phone number.
///
/// Equal digits are the same number. So are the same digits with the country code on one side and not
/// the other: a Brazilian mobile is typed `(19) 99482-7533` and WhatsApp knows it as `5519994827533`,
/// and the operator asked about a person, not about a spelling. The suffix is only accepted when the
/// shorter side is a full national number (10-11 digits) and the difference is a country code (1-3
/// digits), so a fragment like `4827533` is never read as somebody's whole number.
fn same_number(candidate: &str, wanted: &str) -> bool {
    if candidate == wanted {
        return true;
    }
    let (long, short) = if candidate.len() >= wanted.len() { (candidate, wanted) } else { (wanted, candidate) };
    (10..=11).contains(&short.len()) && long.len() > short.len() && long.len() - short.len() <= 3 && long.ends_with(short)
}

impl ChatCard {
    /// The name a reader should see for this chat, and where it came from.
    ///
    /// For a person the operator's own name for them wins (`address_book`): it is the name they will
    /// type, and a renamed contact is not a reason to show a stranger's spelling back at them. Then a
    /// business account's own name (`profile`) - WhatsApp shows that one as the chat's title, and a
    /// business's push name is often just the owner's - then the name the contact writes, then a shared
    /// card.
    pub fn best_name(&self) -> (&str, &'static str) {
        if self.group {
            if !self.subject.is_empty() {
                return (&self.subject, "group_subject");
            }
        } else {
            for source in [SOURCE_ADDRESS_BOOK, SOURCE_PROFILE, SOURCE_PUSH_NAME] {
                if let Some(name) = self.names.iter().filter(|name| name.source() == source && !name.name.is_empty()).max_by_key(|name| name.last) {
                    return (&name.name, source);
                }
            }
            if let Some(name) = self.names.iter().filter(|name| name.card && !name.name.is_empty()).max_by_key(|name| name.last) {
                // The weakest source a direct chat has: a contact card that names this number. Reached
                // only when the two above have nothing to say.
                return (&name.name, SOURCE_CONTACT_CARD);
            }
        }
        ("", "jid")
    }

    /// How a query of `folded` (already folded) matches this chat: 3 exact, 2 prefix, 1 substring, 0 no
    /// match, with the name that matched and where it came from.
    ///
    /// A name is compared through [`record::name_key`], which ignores case, accents and emoji: the
    /// operator saves `Laura ❤️` and types `laura`, and that is the same name. A name that IS an emoji
    /// keeps it (the same function decides both sides, so a query and a name cannot disagree).
    ///
    /// The chat's own address is matched too - and any number the address book attached to it - so a
    /// caller holding a phone number in any formatting gets the one chat that number belongs to, which
    /// is not a guess when exactly one chat carries those digits.
    pub fn match_score(&self, folded: &str) -> Option<(u8, String, &'static str)> {
        let (best_shown, best_source) = self.best_name();
        if folded.is_empty() {
            return Some((1, best_shown.to_string(), best_source));
        }
        let query = record::name_key(folded);
        let wanted = digits_of(&query);
        let number_query = (NUMBER_DIGITS..=MAX_NUMBER_DIGITS).contains(&wanted.len());
        let mut best: Option<(u8, String, &'static str)> = None;
        let mut consider = |text: &str, shown: &str, source: &'static str| {
            let candidate = record::name_key(text);
            if candidate.is_empty() {
                return;
            }
            // The same WORDS, emoticons read as the emoji they stand for, is the same name too: `Zelda <3`
            // and the heart the phone shows (whatsapp-names item 3). A literal `<3` saved name still matches
            // `Laura 3` through `name_key` above, which is unchanged.
            let same_words = {
                let (mut a, mut b) = (record::name_words(text), record::name_words(folded));
                a.sort();
                b.sort();
                !a.is_empty() && a == b
            };
            let mut score = if candidate == query || same_words {
                3
            } else if candidate.starts_with(&query) {
                2
            } else if candidate.contains(&query) {
                1
            } else {
                0
            };
            // A phone number is one number in many spellings. The fold above keeps the digits but
            // breaks them apart with the spaces where `+`, `(`, `)` and `-` were, so `+55 19 99482-7533`
            // never equals `5519994827533` as text while being exactly the same number.
            if score < 3 && number_query && same_number(&digits_of(text), &wanted) {
                score = 3;
            }
            // On an equal score the name the operator saved is the one reported: it is the name they
            // typed, and `matched_source: push_name` about a name they saved themselves reads as a
            // different person.
            let better = |current: u8, current_source: &'static str| {
                score > current || (score == current && source == SOURCE_ADDRESS_BOOK && current_source != SOURCE_ADDRESS_BOOK)
            };
            if score > 0 && best.as_ref().is_none_or(|(current, _, current_source)| better(*current, current_source)) {
                best = Some((score, shown.to_string(), source));
            }
        };
        for name in &self.names {
            consider(&name.name, &name.name, name.source());
        }
        if !self.subject.is_empty() {
            consider(&self.subject, &self.subject, "group_subject");
        }
        // The address itself: `5519994939204@s.whatsapp.net` matches on its digits, and so does a
        // group's `<creator>-<epoch>@g.us` id on its first half.
        let user = self.chat.split('@').next().unwrap_or("");
        consider(user, user, "number");
        if let Some((creator, _)) = user.split_once('-') {
            consider(creator, user, "number");
        }
        for number in &self.numbers {
            consider(number, number, "number");
        }
        // WORD BY WORD, ACROSS EVERY NAME OF THE CHAT (whatsapp-names item 2). A two-word query whose first word
        // is in the saved name and whose second is in the profile name matched no single name above, so it
        // answered nothing. When every word of the query is found among all the names, that is a match - ranked
        // as `partial` (1), below a whole-name match, so a chat whose ONE name is the whole query still wins.
        //
        // A GROUP's names are its MEMBERS' names, so for a group the words must all be in ONE of them (or in its
        // subject): two members called "Fernanda Lima" and "Carlos Menezes" are not a group named "Fernanda
        // Menezes" (15/12: that answered three groups and hid the person "Fernanda").
        if best.is_none() {
            let words = record::name_words(folded).len();
            if words > 1 && self.words_carried(folded) == words {
                best = Some((1, best_shown.to_string(), "words"));
            }
        }
        best
    }

    /// How many of the query's words this chat carries: across all of a person's names, and within any ONE
    /// name or the subject of a group (whose names belong to different members).
    pub fn words_carried(&self, query: &str) -> usize {
        let mut names: Vec<&str> = self.names.iter().map(|entry| entry.name.as_str()).collect();
        if !self.subject.is_empty() {
            names.push(self.subject.as_str());
        }
        if self.group {
            names.iter().map(|name| record::words_found(query, &[name]).0).max().unwrap_or(0)
        } else {
            record::words_found(query, &names).0
        }
    }
}

/// What the phone's address book says about one contact, as an app-state contact action carries it
/// (`wa::sync_action_value::ContactAction`).
#[derive(Clone, Debug, Default, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct AddressBookContact {
    /// Every person address this contact is known by: the action's own JID, its `lidJid`, its `pnJid`.
    pub jids: Vec<String>,
    /// The name the operator saved: `fullName`, else `firstName`. Empty when the phone does not save
    /// this contact on its address book - a mapping is then written and no name is.
    pub name: String,
    /// The phone numbers the action named, digits only.
    pub numbers: Vec<String>,
    /// When this node learned it, Unix ms.
    pub at: i64,
}

/// The word a record's age entry carries: `history` for a backfilled record, empty for a live one.
///
/// The age index (`ix/all`) was written with an empty value until history sync existed, and nothing
/// ever read it. Carrying the source there is what makes "how much of the index is backfill" one
/// bounded scan instead of one record load per message - the count a budget has to know before it
/// writes. An entry written by an older build (or by [`repair`] on a record that has none) is empty,
/// which counts as live: an absent source must never be mistaken for a backfilled one.
fn source_word(record: &Record) -> &'static str {
    if record.from_history() {
        "history"
    } else {
        ""
    }
}

/// One candidate message a narrowing produced: its thread key can be rebuilt from `(chat, ts, id)`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct Candidate {
    chat: String,
    id: String,
    inv: String,
}

// ---- writing -------------------------------------------------------------------------------------

/// Index one record: a message, or the event a reaction/edit/delete is.
pub async fn put<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    match record.kind.as_str() {
        "reaction" => put_reaction(store, record).await?,
        "edit" => {
            put_event(store, record).await?;
            apply_edit(store, record).await?;
        }
        "delete" => {
            put_event(store, record).await?;
            apply_delete(store, record).await?;
        }
        _ => {
            let stored = put_message(store, record).await?;
            learn_subject(store, &stored).await?;
            if let Some(limit) = store.media_intake_limit() {
                if downloadable_media(&stored, limit).is_ok() {
                    match enqueue_media(store, &stored).await {
                        Ok(true) => {}
                        Ok(false) => log::warn!("index media intake: full; eligible reference not queued"),
                        Err(_) => log::warn!("index media intake: KV operation failed; eligible reference not queued"),
                    }
                }
            }
            return Ok(());
        }
    }
    learn_subject(store, record).await
}

const MEDIA_INTAKE_PREFIX: &str = "ix/media-intake/";
const MEDIA_INTAKE_CAP: usize = 64;

fn media_intake_key(chat: &str, id: &str) -> String {
    format!("{MEDIA_INTAKE_PREFIX}{chat}/{id}")
}

/// The guest serializes index producers on its service loop. Scan + set is not a transaction.
/// Keep the existing work on overflow; store only the reference, not another copy of media metadata.
async fn enqueue_media<S: Store>(store: &S, record: &Record) -> Result<bool, String> {
    let key = media_intake_key(&record.chat, &record.id);
    if store.get(key.as_bytes()).await?.is_some() {
        return Ok(true);
    }
    if store.scan(MEDIA_INTAKE_PREFIX.as_bytes(), None, MEDIA_INTAKE_CAP).await?.len() >= MEDIA_INTAKE_CAP {
        return Ok(false);
    }
    store.set(key.as_bytes(), b"").await?;
    Ok(true)
}

async fn purge_media<S: Store>(store: &S, chat: &str, id: &str) -> Result<(), String> {
    let key = media_intake_key(chat, id);
    if store.get(key.as_bytes()).await?.is_some() {
        store.del(key.as_bytes()).await?;
    }
    Ok(())
}

/// The group subject a message carried, written beside the index when the card has none yet: the one source
/// of a group's name the node does not have to ask for (`record::subject_of`). Never overwrites a subject
/// this node already fetched, and costs nothing for the messages that carry no subject.
async fn learn_subject<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    if !record.group || record.chat_subject.is_empty() {
        return Ok(());
    }
    if let Some(card) = card_of(store, &record.chat).await? {
        if !card.subject.is_empty() {
            return Ok(());
        }
    }
    set_subject(store, &record.chat, &record.chat_subject).await
}

/// Store a message, after applying a mutation that arrived before it did.
async fn put_message<S: Store>(store: &S, record: &Record) -> Result<Record, String> {
    let pending = pending_of(store, &record.chat, &record.id).await?;
    let mut record = record.clone();
    // A replay must not resurrect revoked media (including after intake was switched off).
    if record.media.is_some() && !record.deleted {
        for form in chat_forms(store, &record.chat).await {
            if let Some(prior) = load(store, &form, &record.id).await?.filter(|prior| prior.deleted) {
                mark_deleted(&mut record, prior.deleted_at, &prior.deleted_by);
                break;
            }
        }
    }
    // A notice that could not be matched when it arrived left a tombstone by message id: the message is
    // deleted on arrival, under this chat's spelling or any other (key_tombstone). It is applied once.
    let tombstone = tombstone_of(store, &record.id).await?;
    if let Some(tombstone) = &tombstone {
        mark_deleted(&mut record, tombstone.at_ms, &tombstone.by);
    } else if let Some(pending) = &pending {
        // The order the network chose is not the order the phone shows: a revoke re-delivered ahead of
        // its message must still win. Never the other way round - text the sender took back is not
        // indexed, not even for the tick it takes the tombstone to arrive.
        match pending.op.as_str() {
            "edit" => {
                if !record.deleted {
                    record.text = pending.text.clone();
                    record.quoted = pending.quoted.clone();
                    record.mentions = pending.mentions.clone();
                    record.edited = true;
                    record.edits = record.edits.max(1);
                    record.event_ts = pending.ts;
                }
            }
            "delete" => mark_deleted(&mut record, pending.ts, ""),
            _ => {}
        }
    }
    // The name side first, the record second, and the difference matters: the index's writes are
    // charged to the component's `kv.write` grant (a token bucket, `policies/default.json`), a
    // message costs five keys plus one per token, and a bucket that runs out part-way through a
    // message therefore always runs out at the END of the sequence. The card used to be that end, so
    // the one row `whatsapp_contacts` reads was the first thing a busy account lost - and the record,
    // which nothing can rebuild, must not be the price of the name, which `backfill_cards` can.
    let named = card_touch(store, &record).await;
    let named = contact_cards(store, &record).await.and(named);
    write(store, &record).await?;
    // Do not consume a deletion fence before the deleted row is durable.
    if pending.is_some() || tombstone.is_some() {
        store.del(key_pending(&record.chat, &record.id).as_bytes()).await?;
    }
    if tombstone.is_some() {
        store.del(key_tombstone(&record.id).as_bytes()).await?;
    }
    named?;
    Ok(record)
}

/// Name the chats a shared contact card points at: `record.contacts` carries vCard names and the
/// phone numbers they belong to, and a direct chat's address is a phone number.
///
/// Only a chat the index already holds is named: a card somebody shared is not a conversation, and
/// writing one here would make `whatsapp_contacts` (which lists the chats the index knows) claim a
/// chat no message ever came from. The name is marked [`CardName::card`], so it never outranks the
/// name the person writes on their own messages.
///
/// Bounded by [`CONTACT_CARDS`] per message: a contact array can be long, and each entry costs a
/// read and (when it lands) a write against the same grant as everything else.
async fn contact_cards<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    let mut named = 0usize;
    for contact in &record.contacts {
        if named >= CONTACT_CARDS {
            break;
        }
        let name = contact.name.trim();
        if name.is_empty() {
            continue;
        }
        let folded = record::fold(name);
        if folded.is_empty() {
            continue;
        }
        for phone in &contact.phones {
            let chat = format!("{phone}@s.whatsapp.net");
            let Some(mut card) = card_of(store, &chat).await? else { continue };
            if card.group || card.names.iter().any(|entry| entry.folded == folded) {
                continue;
            }
            card.names.push(CardName {
                name: name.chars().take(seam::MAX_NAME_CHARS).collect(),
                folded: folded.clone(),
                rows: 1,
                first: record.ts,
                last: record.ts,
                sender: false,
                card: true,
                address_book: false,
                profile: false,
            });
            card.names.sort_by(|a, b| b.last.cmp(&a.last).then_with(|| a.folded.cmp(&b.folded)));
            card.names.truncate(CARD_NAMES);
            put_card(store, &card).await?;
            named += 1;
        }
    }
    Ok(())
}

/// Write (or rewrite) a record and every key that points at it.
async fn write<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    if record.deleted {
        for form in chat_forms(store, &record.chat).await {
            purge_media(store, &form, &record.id).await?;
        }
    }
    let json = serde_json::to_vec(record).map_err(|error| format!("record encode: {error}"))?;
    store.set(key_message(&record.chat, record.ts, &record.id).as_bytes(), &json).await?;
    store.set(key_id(&record.chat, &record.id).as_bytes(), inv(record.ts).as_bytes()).await?;
    store.set(key_age(record.ts, &record.chat, &record.id).as_bytes(), source_word(record).as_bytes()).await?;
    store.set(key_sender(&record.sender, record.ts, &record.id, &record.chat).as_bytes(), b"").await?;
    store.set(key_kind(&record.kind, record.ts, &record.id, &record.chat).as_bytes(), b"").await?;
    for token in record.tokens() {
        store.set(key_token(&token, record.ts, &record.id, &record.chat).as_bytes(), b"").await?;
    }
    Ok(())
}

/// Remove a record and every key that points at it (the reaction rows are the target's, not this
/// record's, and are removed by [`apply_delete`]).
async fn remove<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    purge_media(store, &record.chat, &record.id).await?;
    store.del(key_message(&record.chat, record.ts, &record.id).as_bytes()).await?;
    store.del(key_ocr_seen(&record.chat, &record.id).as_bytes()).await?;
    store.del(key_id(&record.chat, &record.id).as_bytes()).await?;
    store.del(key_age(record.ts, &record.chat, &record.id).as_bytes()).await?;
    store.del(key_sender(&record.sender, record.ts, &record.id, &record.chat).as_bytes()).await?;
    store.del(key_kind(&record.kind, record.ts, &record.id, &record.chat).as_bytes()).await?;
    for token in record.tokens() {
        store.del(key_token(&token, record.ts, &record.id, &record.chat).as_bytes()).await?;
    }
    Ok(())
}

// ---- the names this node observed: the card, and the two questions it answers --------------------

/// Read one chat's card. A card this build never wrote is `None`, which is not an error: the index of
/// an older build has messages and no names, and a query over it answers with what it has.
async fn card_of<S: Store>(store: &S, chat: &str) -> Result<Option<ChatCard>, String> {
    let Some(value) = store.get(key_card(chat).as_bytes()).await? else { return Ok(None) };
    Ok(serde_json::from_slice::<ChatCard>(&value).ok().filter(|card| !card.chat.is_empty()))
}

/// Every card the index holds, bounded by [`CARD_BUDGET`].
async fn cards<S: Store>(store: &S) -> Result<Vec<ChatCard>, String> {
    let mut cursor: Option<Vec<u8>> = None;
    let mut out = Vec::new();
    loop {
        let page = store.scan(format!("{PREFIX}ct/").as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            break;
        }
        cursor = page.last().map(|(key, _)| key.clone());
        let short = page.len() < PAGE;
        for (_, value) in page {
            if out.len() >= CARD_BUDGET {
                return Ok(out);
            }
            if let Ok(card) = serde_json::from_slice::<ChatCard>(&value) {
                if !card.chat.is_empty() {
                    out.push(card);
                }
            }
        }
        if short {
            break;
        }
    }
    Ok(out)
}

/// How many entries one count walks before it answers "at least this many".
///
/// A count is context for an answer, not a report: `contacts` says how much of the index the name
/// side covers, and a scan that walks fifty thousand age keys to say it exactly is a scan nobody
/// asked for. The answer carries the bound it stopped at (`messages_capped`).
pub const COUNT_CAP: usize = 5_000;

/// Fold one record into a chat's card, in memory: the whole of the name bookkeeping, without a store.
///
/// Split from [`card_touch`] so a backfill can fold every record of one chat and write the card
/// once: the index's keys are ordered by chat, so a page of records is a handful of chats, and one
/// write per chat instead of one per message is what keeps a rebuild of a restored index inside the
/// kv's write budget.
fn card_fold(card: &mut ChatCard, record: &Record) {
    card.chat = record.chat.clone();
    card.group = record.group || record.chat.ends_with("@g.us");
    if card.first == 0 || (record.ts > 0 && record.ts < card.first) {
        card.first = record.ts;
    }
    if record.ts > card.last {
        card.last = record.ts;
    }
    card.rows = card.rows.saturating_add(1);
    let name = record.push_name.trim();
    if !name.is_empty() {
        // The chat's own contact: their message in a direct chat. An own message carries the account's
        // push name, which is a name this node has seen but is not the chat's.
        let own_contact = !record.own && record.sender == record.chat;
        card_name(card, name, record.ts, true, |entry| entry.sender = entry.sender || own_contact);
    }
    // A business account's own name: WhatsApp's name for it, which neither a push name nor an
    // address-book entry stands in for (`profile`).
    let business = record.business.trim();
    if !business.is_empty() {
        card_name(card, business, record.ts, false, |entry| entry.profile = true);
    }
    card_numbers_of(card, record);
}

/// Fold one name into a card: its freshness, how many messages carried it, and the flag the caller owns.
///
/// `counted` says whether this name came from a message (`rows`), because a name learned from the
/// address book or from a profile is not a message and an answer must not count it as one.
fn card_name(card: &mut ChatCard, name: &str, ts: i64, counted: bool, flag: impl Fn(&mut CardName)) {
    let folded = record::fold(name);
    let index = match card.names.iter().position(|entry| entry.folded == folded) {
        Some(index) => index,
        None => {
            card.names.push(CardName {
                name: name.chars().take(seam::MAX_NAME_CHARS).collect(),
                folded,
                rows: 0,
                first: ts,
                last: ts,
                sender: false,
                card: false,
                address_book: false,
                profile: false,
            });
            card.names.len() - 1
        }
    };
    let entry = &mut card.names[index];
    if counted {
        entry.rows = entry.rows.saturating_add(1);
    }
    if entry.first == 0 || (ts > 0 && ts < entry.first) {
        entry.first = ts;
    }
    if ts > entry.last {
        entry.last = ts;
    }
    flag(entry);
    card_names_bounded(card);
}

/// Keep one card's name list bounded without ever dropping the operator's own names.
///
/// The list is ordered newest-first, which is what a reader wants for a person's renames and a busy
/// group's members - but "newest" would drop a contact name the phone synced months ago and never
/// mentioned again. The address-book names are kept first and the rest fill what is left.
fn card_names_bounded(card: &mut ChatCard) {
    card.names.sort_by(|a, b| b.last.cmp(&a.last).then_with(|| a.folded.cmp(&b.folded)));
    if card.names.len() <= CARD_NAMES {
        return;
    }
    card.names.sort_by_key(|entry| !entry.address_book);
    let mut kept: Vec<CardName> = Vec::with_capacity(CARD_NAMES);
    for entry in card.names.drain(..) {
        if kept.len() >= CARD_NAMES {
            break;
        }
        kept.push(entry);
    }
    kept.sort_by(|a, b| b.last.cmp(&a.last).then_with(|| a.folded.cmp(&b.folded)));
    card.names = kept;
}

/// Record one phone number on a card, digits only, deduplicated and bounded.
fn card_number(card: &mut ChatCard, digits: &str) {
    if !(NUMBER_DIGITS..=MAX_NUMBER_DIGITS).contains(&digits.len()) {
        return;
    }
    if card.numbers.iter().any(|number| number == digits) {
        return;
    }
    card.numbers.push(digits.to_string());
    card.numbers.truncate(CARD_NUMBERS);
}

/// Every number this record teaches the index about its chat's contact.
///
/// Three sources, each one evidence and not a guess:
/// * the chat's own address when it is a `<digits>@s.whatsapp.net` chat - the number itself;
/// * the envelope's `sender_alt`: the sender's other address (PN<->LID). In a direct chat the sender
///   *is* the contact, so a chat journaled under its `@lid` learns the phone number here;
/// * never a group member's, and never the account's own (`own`).
fn card_numbers_of(card: &mut ChatCard, record: &Record) {
    if card.group {
        return;
    }
    if record.chat.ends_with("@s.whatsapp.net") {
        card_number(card, &digits_of(record.chat.split('@').next().unwrap_or("")));
    }
    if !record.own && record.sender == record.chat && record.sender_alt.ends_with("@s.whatsapp.net") {
        card_number(card, &digits_of(record.sender_alt.split('@').next().unwrap_or("")));
    }
}

/// One card as the bytes the index keeps: the encode that can fail, in one place for the writers.
fn card_json(card: &ChatCard) -> Result<Vec<u8>, String> {
    serde_json::to_vec(card).map_err(|error| format!("card encode: {}", error))
}

/// Write one chat's card: one small row, rewritten in place.
async fn put_card<S: Store>(store: &S, card: &ChatCard) -> Result<(), String> {
    if card.chat.is_empty() {
        return Ok(());
    }
    let json = card_json(card)?;
    store.set(key_card(&card.chat).as_bytes(), &json).await
}

/// Keep one chat's card current. Called on every indexed message: one row per chat, rewritten.
///
/// It records the sender's push name - never the account's own - and marks whether the name was seen
/// on the chat's own messages (`sender`), which is what makes a direct chat's name *that contact's*
/// name instead of the name of whoever happened to talk. A group's subject is not on a message: it is
/// written by [`set_subject`] when this node fetches it, and until then a group has no name and says
/// so (`name_source: "jid"`).
async fn card_touch<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    let mut card = card_of(store, &record.chat).await?.unwrap_or_default();
    let known = card.numbers.clone();
    card_fold(&mut card, record);
    // The envelope just taught this chat a phone number it did not carry: in a direct chat that is the
    // person's other address, and it is remembered as the alias the address book joins through. Only
    // when the number is new, so a busy chat costs no read here after its first message.
    if card.numbers != known {
        if let Some((lid, pn)) = direct_alias(record) {
            remember_alias(store, &lid, &pn).await?;
        }
    }
    // The address book first, so a chat this node has never heard from before arrives with the name the
    // operator saved for it rather than with a push name only (13/11: `q: "Laura"` answered 0 for a
    // chat that had been talking for weeks, because the only name the index kept was her push name).
    // Through the alias too: the row is keyed by the phone number and a `@lid` chat is not (15/11).
    if let Some(contact) = address_for(store, &card).await? {
        card_contact(&mut card, &contact);
    }
    put_card(store, &card).await
}

// ---- the address book the phone syncs ------------------------------------------------------------

/// One address-book row: the contact that address belongs to, or nothing.
async fn address_of<S: Store>(store: &S, jid: &str) -> Result<Option<AddressBookContact>, String> {
    let Some(value) = store.get(key_address(jid).as_bytes()).await? else { return Ok(None) };
    Ok(serde_json::from_slice::<AddressBookContact>(&value).ok().filter(|contact| !contact.jids.is_empty()))
}

/// Fold one address-book contact into a card, in memory.
///
/// The phone is the source of truth for this name, so a sync *replaces* what the index knew: the
/// operator renames a contact and the old name stops matching, removes a contact and the name goes.
/// The name is not touched when the action carries none (a contact WhatsApp knows but the operator
/// never saved) - the mapping is still worth keeping, and dropping a push name over it would be loss.
///
/// The card's own address is never rewritten from the contact: one contact action names several
/// addresses (its JID, its LID, its PN), and the card belongs to the chat the messages are in. A fold
/// that took the first address would write this card under another chat's key and leave the real one
/// unchanged.
fn card_contact(card: &mut ChatCard, contact: &AddressBookContact) {
    if card.chat.is_empty() {
        card.chat = contact.jids.first().cloned().unwrap_or_default();
    }
    card.group = card.chat.ends_with("@g.us");
    card.names.retain(|entry| !entry.address_book);
    let name = contact.name.trim();
    if !name.is_empty() {
        card_name(card, name, contact.at, false, |entry| entry.address_book = true);
    }
    for number in &contact.numbers {
        card_number(card, number);
    }
    // The card's own address is a number too, when it is a phone-number chat.
    if card.chat.ends_with("@s.whatsapp.net") {
        card_number(card, &digits_of(card.chat.split('@').next().unwrap_or("")));
    }
}

/// Record what the phone's address book says about one contact, and fold it into every chat the index
/// already knows for it.
///
/// This is the writer behind [`AddressBookContact`]. It is called once per app-state contact action -
/// the full sync WhatsApp sends a newly linked device, and each change afterwards - and it is
/// idempotent: the same action twice writes the same rows.
pub async fn set_contact<S: Store>(store: &S, contact: &AddressBookContact) -> Result<(), String> {
    let mut jids: Vec<String> = Vec::new();
    for jid in &contact.jids {
        let chat = crate::chat::storable(jid);
        if !(chat.ends_with("@s.whatsapp.net") || chat.ends_with("@lid")) || jids.contains(&chat) {
            continue;
        }
        jids.push(chat);
        if jids.len() >= CONTACT_JIDS {
            break;
        }
    }
    if jids.is_empty() {
        return Ok(());
    }
    let mut numbers: Vec<String> = Vec::new();
    for number in &contact.numbers {
        let digits = digits_of(number);
        if (NUMBER_DIGITS..=MAX_NUMBER_DIGITS).contains(&digits.len()) && !numbers.contains(&digits) {
            numbers.push(digits);
        }
    }
    let entry = AddressBookContact {
        jids: jids.clone(),
        name: contact.name.chars().take(seam::MAX_NAME_CHARS).collect(),
        numbers,
        at: contact.at,
    };
    let json = serde_json::to_vec(&entry).map_err(|error| format!("address encode: {error}"))?;
    for jid in &jids {
        store.set(key_address(jid).as_bytes(), &json).await?;
        // A chat the index already knows learns it now. A chat it does not know yet is covered by
        // `card_touch`: the row is already there when the first message arrives.
        if let Some(mut card) = card_of(store, jid).await? {
            card_contact(&mut card, &entry);
            put_card(store, &card).await?;
        }
    }
    // The phone keys the action by the phone number; the chat with that person may be journaled under
    // their `@lid`. The alias row is what joins the two (15/11, `Laura <3`). A `@lid` that has a row of
    // its own keeps it: that row names the chat directly and is the stronger evidence.
    for jid in &jids {
        if !jid.ends_with("@s.whatsapp.net") {
            continue;
        }
        let Some(lid) = alias_of(store, jid).await? else { continue };
        if jids.contains(&lid) || address_of(store, &lid).await?.is_some() {
            continue;
        }
        if let Some(mut card) = card_of(store, &lid).await? {
            if card.group {
                continue;
            }
            card_contact(&mut card, &entry);
            put_card(store, &card).await?;
        }
    }
    Ok(())
}

// ---- the same person under two addresses: LID <-> PN --------------------------------------------

/// One person address, bare: no device part, the legacy `c.us` spelled `s.whatsapp.net`, and only the
/// two user servers. Anything else is not an address an alias can be about.
fn bare_user(jid: &str) -> Option<String> {
    let (user, server) = jid.trim().split_once('@')?;
    let user = user.split(':').next().unwrap_or("");
    let server = if server == "c.us" { "s.whatsapp.net" } else { server };
    let bare = format!("{user}@{server}");
    crate::notices::valid_user(&bare).then_some(bare)
}

/// Two addresses as one `(lid, pn)` pair, in either order, or `None` when they are not exactly one
/// `@lid` and one `@s.whatsapp.net`.
pub fn alias_pair(a: &str, b: &str) -> Option<(String, String)> {
    let (a, b) = (bare_user(a)?, bare_user(b)?);
    match (a.ends_with("@lid"), b.ends_with("@lid")) {
        (true, false) => Some((a, b)),
        (false, true) => Some((b, a)),
        _ => None,
    }
}

/// The alias a direct chat's own message proves: the contact's address and its `sender_alt`. Never an
/// own message (that alt is the account's) and never a group member's.
fn direct_alias(record: &Record) -> Option<(String, String)> {
    if record.own || record.group || record.chat.ends_with("@g.us") || record.sender != record.chat {
        return None;
    }
    alias_pair(&record.chat, &record.sender_alt)
}

/// The other address this one is known by, when the index learned it.
async fn alias_of<S: Store>(store: &S, jid: &str) -> Result<Option<String>, String> {
    let Some(value) = store.get(key_alias(jid).as_bytes()).await? else { return Ok(None) };
    Ok(String::from_utf8(value).ok().and_then(|text| bare_user(&text)))
}

/// Write the alias both ways, each only when it is not already there. True when a row was written.
async fn remember_alias<S: Store>(store: &S, lid: &str, pn: &str) -> Result<bool, String> {
    let mut wrote = false;
    if alias_of(store, lid).await?.as_deref() != Some(pn) {
        store.set(key_alias(lid).as_bytes(), pn.as_bytes()).await?;
        wrote = true;
    }
    if alias_of(store, pn).await?.as_deref() != Some(lid) {
        store.set(key_alias(pn).as_bytes(), lid.as_bytes()).await?;
        wrote = true;
    }
    Ok(wrote)
}

/// The address-book row that names this card's person: the row under the chat's own address first,
/// then - for a `@lid` chat - the row under the phone number its alias names.
async fn address_for<S: Store>(store: &S, card: &ChatCard) -> Result<Option<AddressBookContact>, String> {
    if let Some(contact) = address_of(store, &card.chat).await? {
        return Ok(Some(contact));
    }
    if card.group || !card.chat.ends_with("@lid") {
        return Ok(None);
    }
    match alias_of(store, &card.chat).await? {
        Some(pn) => address_of(store, &pn).await,
        None => Ok(None),
    }
}

/// Fold what an alias joins into the `@lid` chat's card: the phone number, and the name the operator
/// saved under it. One read-modify-write, and no write when nothing changed. True when the card
/// gained an address-book name it did not have.
async fn attach_alias<S: Store>(store: &S, lid: &str, pn: &str) -> Result<bool, String> {
    let Some(mut card) = card_of(store, lid).await? else { return Ok(false) };
    if card.group {
        return Ok(false);
    }
    let before = card.clone();
    card_number(&mut card, &digits_of(pn.split('@').next().unwrap_or("")));
    if let Some(contact) = address_for(store, &card).await? {
        card_contact(&mut card, &contact);
    }
    if card == before {
        return Ok(false);
    }
    put_card(store, &card).await?;
    Ok(card.names.iter().any(|name| name.address_book) && !before.names.iter().any(|name| name.address_book))
}

/// What one alias pass did: counts only, never an address or a name.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AliasPass {
    /// LID<->PN pairs looked at.
    pub checked: usize,
    /// Pairs this pass wrote as new alias rows.
    pub learned: usize,
    /// `@lid` chats that gained the name the operator saved under the phone number.
    pub named: usize,
    /// The walk over the cards reached its end (only [`join_aliases`] sets it).
    pub done: bool,
}

impl AliasPass {
    /// The component's log line for one pass. Counts and a fixed word only: an address or a name
    /// never reaches a log line (`privacy`).
    pub fn line(&self, what: &'static str) -> String {
        format!(
            "index: {what}: {} LID<->PN pair(s) checked, {} alias(es) learned, {} chat(s) given their saved name{}",
            self.checked,
            self.learned,
            self.named,
            if self.done { "; walk done" } else { "" }
        )
    }
}

/// Learn one LID<->PN pair and fold it into the `@lid` chat right away.
pub async fn learn_alias<S: Store>(store: &S, a: &str, b: &str) -> Result<AliasPass, String> {
    let mut pass = AliasPass::default();
    let Some((lid, pn)) = alias_pair(a, b) else { return Ok(pass) };
    pass.checked = 1;
    pass.learned = remember_alias(store, &lid, &pn).await? as usize;
    pass.named = attach_alias(store, &lid, &pn).await? as usize;
    Ok(pass)
}

/// Learn the pairs `whatsapp-rust`'s own LID<->PN store holds (`get_all_lid_mappings`).
///
/// That store learns a mapping from usync and from peer messages, and persists it under `lid/<lid>`;
/// it is the one source that knows a `@lid` chat's number when none of its envelopes carried a
/// `sender_alt`. A pair is only kept when it joins something the index has - a chat under that `@lid`
/// or a contact the operator saved under that number - so the rows written are bounded by what the
/// index holds, not by how many group members the protocol ever mapped. A pair already known costs
/// one read.
pub async fn learn_aliases<S: Store>(store: &S, pairs: &[(String, String)]) -> Result<AliasPass, String> {
    let mut pass = AliasPass::default();
    for (a, b) in pairs {
        let Some((lid, pn)) = alias_pair(a, b) else { continue };
        pass.checked += 1;
        if alias_of(store, &lid).await?.as_deref() == Some(pn.as_str()) {
            continue;
        }
        if card_of(store, &lid).await?.is_none() && address_of(store, &pn).await?.is_none() {
            continue;
        }
        let one = learn_alias(store, &lid, &pn).await?;
        pass.learned += one.learned;
        pass.named += one.named;
    }
    Ok(pass)
}

/// The phone number a `@lid` card is known by, as the address it would be keyed under: the alias when
/// there is one, else the first number the card carries that the address book has a row for, else
/// its first number. A card's numbers are evidence about its person (its envelopes' `sender_alt`, or
/// the address book itself), never a shared card's guess.
async fn number_of_card<S: Store>(store: &S, card: &ChatCard) -> Result<Option<String>, String> {
    if let Some(pn) = alias_of(store, &card.chat).await? {
        return Ok(Some(pn));
    }
    let mut first: Option<String> = None;
    for number in &card.numbers {
        let Some(pn) = bare_user(&format!("{number}@s.whatsapp.net")) else { continue };
        if address_of(store, &pn).await?.is_some() {
            return Ok(Some(pn));
        }
        first.get_or_insert(pn);
    }
    Ok(first)
}

/// Join the cards an index already holds to the address book, once: walk `ix/ct/`, and for every
/// `@lid` chat that carries a phone number remember the alias and fold the saved name in.
///
/// The live paths ([`card_touch`], [`set_contact`], [`learn_aliases`]) keep the join current from
/// here on; this is for the state a deploy finds, where the `@lid` cards already learned their numbers
/// from `sender_alt` and the phone-number rows are already written, and nothing would ever bring the
/// two together until the next message. Bounded and resumable exactly like [`backfill_cards`]: the
/// cursor lives under the index's prefix, one pass reads at most `budget` cards, a refused write
/// leaves the cursor where it was (the walk is idempotent), and the end writes a done mark.
pub async fn join_aliases<S: Store>(store: &S, budget: usize) -> Result<AliasPass, String> {
    let mut pass = AliasPass::default();
    if store.get(key_alias_walk_done().as_bytes()).await?.is_some() {
        pass.done = true;
        return Ok(pass);
    }
    let budget = budget.max(1);
    let page_size = PAGE.min(budget);
    let mut cursor = store.get(key_alias_walk().as_bytes()).await?;
    let mut visited = 0usize;
    loop {
        let page = store.scan(format!("{PREFIX}ct/").as_bytes(), cursor.clone(), page_size).await?;
        let short = page.len() < page_size;
        for (_, value) in &page {
            visited += 1;
            let Ok(card) = serde_json::from_slice::<ChatCard>(value) else { continue };
            if card.group || !card.chat.ends_with("@lid") {
                continue;
            }
            let Some(pn) = number_of_card(store, &card).await? else { continue };
            let one = learn_alias(store, &card.chat, &pn).await?;
            pass.checked += one.checked;
            pass.learned += one.learned;
            pass.named += one.named;
        }
        if page.is_empty() || short {
            store.del(key_alias_walk().as_bytes()).await?;
            store.set(key_alias_walk_done().as_bytes(), b"1").await?;
            pass.done = true;
            return Ok(pass);
        }
        cursor = page.last().map(|(key, _)| key.clone());
        if let Some(key) = &cursor {
            store.set(key_alias_walk().as_bytes(), key).await?;
        }
        if visited >= budget {
            return Ok(pass);
        }
    }
}

/// Record a push name a contact changed to, for a chat the index knows (`Event::PushNameUpdate`).
///
/// It is the same name a message would carry, so it is folded the same way and counted as no message:
/// the change is evidence about the person, not a message they sent.
pub async fn set_push_name<S: Store>(store: &S, chat: &str, name: &str, at: i64) -> Result<(), String> {
    let name = name.trim();
    let chat = crate::chat::storable(chat);
    if name.is_empty() || chat.is_empty() || chat.ends_with("@g.us") {
        return Ok(());
    }
    // A chat the index has never seen has nothing to name yet, and a card invented here would be a chat
    // with no message in it: the first message folds the name anyway, from the envelope that carries it.
    let Some(mut card) = card_of(store, &chat).await? else { return Ok(()) };
    card_name(&mut card, name, at, false, |entry| entry.sender = true);
    put_card(store, &card).await
}

// ---- the name side of an index that already holds messages ---------------------------------------

/// Where the card backfill got to: the last `ix/m` key it folded, under the index's own prefix.
fn key_backfill() -> String {
    format!("{PREFIX}bf/cards")
}

/// The mark that says the backfill finished, so a later tick costs one read.
fn key_backfill_done() -> String {
    format!("{PREFIX}bf/cards/done")
}

/// What one backfill pass did.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CardsBackfilled {
    /// Records folded this pass.
    pub visited: usize,
    /// Cards written this pass: one per chat the pass touched.
    pub chats: usize,
    /// True when there was nothing left to fold, so the name side is complete.
    pub done: bool,
}

/// Derive the chat cards from the records the index already holds.
///
/// The name side of the index (`ix/ct/`) is written as a side effect of indexing a *message*
/// ([`card_touch`]), and until this existed nothing could build it out of records already stored. So
/// an index whose records arrived before `ix/ct` did (384b2b4d, 11/11) - or from a build whose card
/// write failed, or alongside a component store restored on its own (the account node reports
/// `store: 57310 entries restored`) - answers `whatsapp_contacts` with `count: 0` for **every**
/// query, including the one that names no chat and asks what the index knows. The messages are
/// there, the names are not, and from the answer the two states are indistinguishable (13/11, the
/// account node: every contacts query empty while the index was full).
///
/// The records are the source, then: walk `ix/m` (keyed by chat, so one page is a handful of chats),
/// fold each chat's records into its card once and write it. Bounded and resumable - the cursor lives
/// under the index's own prefix, one pass costs at most `budget` records and one write per chat it
/// touched, and the pass that reaches the end writes a done mark so every later tick costs one read.
/// A message that arrives while the walk runs is folded by [`card_touch`] as usual, and a subject
/// this node fetched survives, because both paths read-modify-write the same row.
pub async fn backfill_cards<S: Store>(store: &S, budget: usize) -> Result<CardsBackfilled, String> {
    let mut out = CardsBackfilled::default();
    if store.get(key_backfill_done().as_bytes()).await?.is_some() {
        out.done = true;
        return Ok(out);
    }
    let budget = budget.max(1);
    let page_size = PAGE.min(budget);
    let mut cursor = store.get(key_backfill().as_bytes()).await?;
    loop {
        let page = store.scan(format!("{PREFIX}m/").as_bytes(), cursor.clone(), page_size).await?;
        if page.is_empty() {
            store.del(key_backfill().as_bytes()).await?;
            store.set(key_backfill_done().as_bytes(), b"1").await?;
            out.done = true;
            return Ok(out);
        }
        let short = page.len() < page_size;
        // One card per chat, in the order the page names them. A reaction, an edit or a revoke is an
        // event about another message, not a message: the live path does not fold one into a card
        // either (`put` sends it elsewhere), so the walk does not either.
        let mut order: Vec<String> = Vec::new();
        let mut groups: HashMap<String, Vec<Record>> = HashMap::new();
        for (_, value) in &page {
            let Ok(record) = serde_json::from_slice::<Record>(value) else { continue };
            if record.chat.is_empty() || record.is_event() {
                continue;
            }
            if !groups.contains_key(&record.chat) {
                order.push(record.chat.clone());
            }
            groups.entry(record.chat.clone()).or_default().push(record);
        }
        for chat in order {
            let rows = groups.remove(&chat).unwrap_or_default();
            if rows.is_empty() {
                continue;
            }
            let mut card = card_of(store, &chat).await?.unwrap_or_default();
            for record in &rows {
                card_fold(&mut card, record);
            }
            // The address book is not in the records (`ix/ab/` is its own row), so a rebuild that only
            // walked messages would drop every name the phone had synced - the one name the operator
            // actually types. Folded here exactly as `card_touch` folds it on a live message.
            if let Some(contact) = address_for(store, &card).await? {
                card_contact(&mut card, &contact);
            }
            out.visited += rows.len();
            put_card(store, &card).await?;
            out.chats += 1;
        }
        cursor = page.last().map(|(key, _)| key.clone());
        if let Some(key) = &cursor {
            store.set(key_backfill().as_bytes(), key).await?;
        }
        if short {
            store.del(key_backfill().as_bytes()).await?;
            store.set(key_backfill_done().as_bytes(), b"1").await?;
            out.done = true;
            return Ok(out);
        }
        if out.visited >= budget {
            return Ok(out);
        }
    }
}

/// Where the card backfill stands: `ready` (done), `rebuilding` (a walk is in progress) or
/// `pending` (it has not run yet). The word an answer carries, never a guess.
pub async fn backfill_state<S: Store>(store: &S) -> Result<&'static str, String> {
    if store.get(key_backfill_done().as_bytes()).await?.is_some() {
        return Ok("ready");
    }
    if store.get(key_backfill().as_bytes()).await?.is_some() {
        return Ok("rebuilding");
    }
    Ok("pending")
}

/// How many records the index holds, bounded by `cap`: `(count, capped)`.
pub async fn record_count<S: Store>(store: &S, cap: usize) -> Result<(usize, bool), String> {
    let prefix = format!("{PREFIX}all/");
    let cap = cap.max(1);
    let mut cursor: Option<Vec<u8>> = None;
    let mut count = 0usize;
    loop {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            return Ok((count, false));
        }
        cursor = page.last().map(|(key, _)| key.clone());
        count += page.len();
        if page.len() < PAGE {
            return Ok((count, false));
        }
        if count >= cap {
            return Ok((count, true));
        }
    }
}

/// How many address-book contacts the index holds, bounded by `cap`: `(count, capped)`.
///
/// It counts ROWS, one per address, so a contact WhatsApp knows by a PN and a LID counts twice - which
/// is the honest answer to "how much of the phone's address book reached this node", the question a
/// `count: 0` answer used to leave open (13/11).
pub async fn address_count<S: Store>(store: &S, cap: usize) -> Result<(usize, bool), String> {
    let prefix = format!("{PREFIX}ab/");
    let cap = cap.max(1);
    let mut cursor: Option<Vec<u8>> = None;
    let mut count = 0usize;
    loop {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            return Ok((count, false));
        }
        cursor = page.last().map(|(key, _)| key.clone());
        count += page.iter().filter(|(key, _)| is_contact_row(key)).count();
        if page.len() < PAGE {
            return Ok((count, false));
        }
        if count >= cap {
            return Ok((count, true));
        }
    }
}

/// Whether one `ix/ab/` row is an address-book CONTACT and not one of the marks that live beside
/// them (`ab/sync`, `ab/full`, `ab/reset`).
///
/// The distinction is load-bearing: the marks share the prefix, and counting them made the answer say
/// `address_book: 1` for a store that held no contact at all - the 14/11 observation, where the one
/// counted row was the "asked once" mark itself. Every contact row is keyed by the JID it belongs to
/// (`set_contact` only writes `@s.whatsapp.net` and `@lid` addresses), so a row whose suffix carries no
/// `@` is a mark. Written as a property rather than a list of the three names so a mark added later
/// cannot quietly start counting as a person.
fn is_contact_row(key: &[u8]) -> bool {
    key.iter().any(|byte| *byte == b'@')
}

/// Record a group's subject, when this node fetched it (the alert line, or a metadata lookup).
///
/// A subject is the only honest name a group has: the envelope's push name in a group is the *sender's*,
/// and naming a group after one of its members would point a reader at the wrong chat. It is written
/// beside the card so `whatsapp_contacts` can answer with it later without a protocol call.
pub async fn set_subject<S: Store>(store: &S, chat: &str, subject: &str) -> Result<(), String> {
    let subject = subject.replace(['\n', '\r'], " ").trim().to_string();
    if subject.is_empty() {
        return Ok(());
    }
    let mut card = card_of(store, chat).await?.unwrap_or_default();
    card.chat = chat.to_string();
    card.group = true;
    card.subject = subject.chars().take(120).collect();
    let json = serde_json::to_vec(&card).map_err(|error| format!("card encode: {error}"))?;
    store.set(key_card(chat).as_bytes(), &json).await
}

/// A hole the index knows about: the chat stopped being indexed at `from_ms` and the next message the
/// phone offered was at `to_ms`. It is what a reconnect leaves when the node was offline, and what the
/// healer (`Op::Backfill`, already wired to `fetch_message_history`) is asked to close.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct Gap {
    pub chat: String,
    pub from_ms: i64,
    pub to_ms: i64,
}

/// How long a silence has to be before it is a HOLE rather than a quiet chat. A chat can legitimately be
/// quiet for a long time, so this is deliberately generous: the cost of a false gap is one backfill
/// request for a chat that turns out to need nothing, and the cost of a missed one is a reader who never
/// learns a message arrived.
pub const GAP_MS: i64 = 6 * 60 * 60 * 1000;

/// Note the hole a sync just revealed for `chat`, if there is one: the index's newest message before this
/// batch (`card.last`) and the oldest message the batch carried. Returns the hole it recorded.
///
/// It is a NO-OP when the index knows nothing about the chat yet (a first sync is not a gap), when the
/// batch continues where the index stopped, or when the silence is shorter than [`GAP_MS`].
pub async fn note_gap<S: Store>(store: &S, chat: &str, batch_oldest_ms: i64) -> Result<Option<Gap>, String> {
    if batch_oldest_ms <= 0 || chat.is_empty() {
        return Ok(None);
    }
    let Some(card) = card_of(store, chat).await? else { return Ok(None) };
    if card.last <= 0 || batch_oldest_ms <= card.last + GAP_MS {
        // This batch reaches back to (or past) what the index knew, so whatever hole was recorded for
        // this chat is now filled - a fetched range arriving is exactly this case.
        let _ = clear_gap(store, chat).await;
        return Ok(None);
    }
    let gap = Gap { chat: chat.to_string(), from_ms: card.last, to_ms: batch_oldest_ms };
    let json = serde_json::to_vec(&gap).map_err(|error| format!("gap encode: {error}"))?;
    store.set(key_gap(chat).as_bytes(), &json).await?;
    Ok(Some(gap))
}

/// The oldest message this chat holds at or after `ms`, with what the phone needs to find it: the anchor a
/// heal asks from. `None` when the chat holds nothing that new (nothing was delivered yet, so there is
/// nothing to walk back from).
///
/// The scan is the newest-first key order the index already keeps, bounded by the same budget a read uses:
/// a gap's boundary is recent by construction, so its anchor is near the head.
pub async fn oldest_at_or_after<S: Store>(store: &S, chat: &str, ms: i64) -> Result<Option<(String, bool, i64)>, String> {
    let prefix = format!("{PREFIX}m/{chat}/");
    let mut best: Option<(String, bool, i64)> = None;
    for (key, value) in store.scan(prefix.as_bytes(), None, LOAD_BUDGET).await? {
        let Some(candidate) = parse_candidate(&key) else { continue };
        let Ok(inv) = u64::from_str_radix(&candidate.inv, 16) else { continue };
        let ts = (u64::MAX - inv) as i64;
        if ts < ms {
            continue;
        }
        let Ok(record) = serde_json::from_slice::<Record>(&value) else { continue };
        if record.kind == "reaction" {
            continue;
        }
        // The list is newest-first, so the LAST one at or after `ms` is the oldest such message.
        best = Some((record.id, record.own, ts));
    }
    Ok(best)
}

/// How many chats one answer names as behind: the count is exact elsewhere, this is the tail.
const GAPS_LISTED: usize = 8;

/// Fold the holes the index recorded into what an answer says about being behind: a KNOWN hole means the
/// index is catching up, whether or not a write is waiting right now - the item's own rule, "it never says
/// current while catching up", and a recorded gap is the case where "catching up" is a fact rather than a
/// guess. The chat named is the one that fell silent, and since when is where the index stopped.
pub(crate) fn fold_gaps(
    mut catching_up: bool,
    mut behind: Vec<(String, i64)>,
    gaps: &[Gap],
) -> (bool, Vec<(String, i64)>) {
    if gaps.is_empty() {
        return (catching_up, behind);
    }
    catching_up = true;
    for gap in gaps {
        // One entry per chat: an unwritten record already names the instant, and it is the newer one.
        if !behind.iter().any(|(chat, _)| *chat == gap.chat) {
            behind.push((gap.chat.clone(), gap.from_ms));
        }
    }
    behind.sort_by_key(|(_, since)| *since);
    behind.truncate(GAPS_LISTED);
    (catching_up, behind)
}

/// Every hole the index still has to heal, oldest first, so a healer asks for the longest-waiting first.
pub async fn gaps<S: Store>(store: &S) -> Result<Vec<Gap>, String> {
    let mut out = Vec::new();
    let mut cursor: Option<Vec<u8>> = None;
    loop {
        let page = store.scan(format!("{PREFIX}gp/").as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            break;
        }
        for (_, value) in &page {
            if let Ok(gap) = serde_json::from_slice::<Gap>(value) {
                out.push(gap);
            }
        }
        cursor = page.last().map(|(key, _)| key.clone());
    }
    out.sort_by_key(|gap| gap.from_ms);
    Ok(out)
}

/// Forget one chat's hole, once its messages have been fetched.
pub async fn clear_gap<S: Store>(store: &S, chat: &str) -> Result<(), String> {
    store.del(key_gap(chat).as_bytes()).await
}

fn key_gap(chat: &str) -> String {
    format!("{PREFIX}gp/{chat}")
}

/// Fill in group subjects from what this NODE already holds (the legacy journal's chat titles), and say
/// what the index did: `(applied, kept, unknown)` - applied for a group that had no subject, kept for one
/// whose subject this node already fetched (a fetched subject is newer and is never overwritten by an
/// older journal), unknown for a chat the index has never seen (nothing to attach it to).
///
/// It is the healing half of P2.1: the sync asks `subjects_missing` which groups have no name, and this
/// is what a reader for the journal (or an operator) calls with what it found. Counts only in the answer's
/// caller; no title is ever logged here.
pub async fn seed_subjects<S: Store>(store: &S, pairs: &[(String, String)]) -> Result<(usize, usize, usize), String> {
    let (mut applied, mut kept, mut unknown) = (0, 0, 0);
    for (chat, subject) in pairs {
        let title = subject.replace(['\n', '\r'], " ");
        let title = title.trim();
        if title.is_empty() {
            continue;
        }
        let Some(card) = card_of(store, chat).await? else {
            unknown += 1;
            continue;
        };
        if !card.subject.is_empty() {
            kept += 1;
            continue;
        }
        set_subject(store, chat, title).await?;
        applied += 1;
    }
    Ok((applied, kept, unknown))
}

/// The groups this index knows with NO subject: what a sync has to fetch, in a stable order so two runs
/// schedule the same work. A group is named by its subject and nothing else (a guess would point a reader
/// at the wrong chat), so this list is the honest answer to "which names are still missing".
pub async fn subjects_missing<S: Store>(store: &S) -> Result<Vec<String>, String> {
    let mut missing: Vec<String> = cards(store)
        .await?
        .into_iter()
        .filter(|card| card.group && card.subject.is_empty())
        .map(|card| card.chat)
        .collect();
    missing.sort();
    Ok(missing)
}

/// One candidate chat, as `whatsapp_contacts` lists it.
fn candidate_json(score: u8, card: &ChatCard, matched: &str, matched_source: &'static str, with_names: bool) -> serde_json::Value {
    let (name, source) = card.best_name();
    let mut out = serde_json::json!({
        "chat": card.chat,
        "type": if card.group { "group" } else { "person" },
        "name": name,
        "name_source": source,
        "matched": matched,
        "matched_source": matched_source,
        "confidence": match score { 3 => "exact", 2 => "prefix", _ => "partial" },
        "messages": card.rows,
        "last_at": card.last,
        "at_local": crate::view::local(card.last),
        "at_iso": crate::view::iso(card.last),
    });
    if with_names {
        out["names"] = card.names.iter().take(seam::MAX_LISTED).map(|entry| serde_json::json!({
            "name": entry.name, "source": entry.source(), "messages": entry.rows, "last_at": entry.last,
        })).collect::<Vec<_>>().into();
    }
    if !card.group && !name.is_empty() {
        out["jid"] = serde_json::Value::String(card.chat.clone());
    }
    out
}

/// Every chat whose observed name matches, best first: the one ranking both `whatsapp_contacts` and a
/// `whatsapp_read` by name use, so the two can never disagree about which chat "Laura" is.
async fn ranked<S: Store>(store: &S, query: &str) -> Result<Vec<(u8, ChatCard, String, &'static str)>, String> {
    Ok(rank(&cards(store).await?, query))
}

/// The same ranking over cards already in hand: `contacts` reads them once, so the count it reports
/// and the list it answers come from one scan, not two.
fn rank(list: &[ChatCard], query: &str) -> Vec<(u8, ChatCard, String, &'static str)> {
    // The query is handed over UNFOLDED: `match_score` compares through `name_key`/`name_words`, which fold it
    // themselves - and which read emoticons first. Folding here turned `<3` into two separators before the
    // emoticon table could see it, so `Zelda <3` searched for `zelda` alone (whatsapp-names item 3).
    let folded = query.trim().to_string();
    let mut matches: Vec<(u8, ChatCard, String, &'static str)> = Vec::new();
    for card in list {
        if let Some((score, matched, source)) = card.match_score(&folded) {
            matches.push((score, card.clone(), matched, source));
        }
    }
    // Best score first; between equals the chat heard from most recently; then the address, so one
    // query answered twice lists the same order. A question with no name ("what chats does the index
    // know") scores every chat alike, so the order it gets is the one a reader wants: newest first.
    matches.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.last.cmp(&a.1.last)).then_with(|| a.1.chat.cmp(&b.1.chat)));
    matches
}

/// What a name resolved to: one chat, several, or none. Never a guess.
pub enum Resolved {
    /// (chat, score, the text that matched, WHICH field it matched): the source is what tells a person's
    /// name from a group's subject - a search filter accepts only the latter (P2.2).
    One(String, u8, String, &'static str),
    Many(Vec<serde_json::Value>),
    None,
}

/// Resolve a name to a chat: the top-scoring matches only, and several of them is an answer with the
/// candidates, not a pick.
async fn resolve_chat<S: Store>(store: &S, name: &str) -> Result<Resolved, String> {
    let matches = ranked(store, name).await?;
    let Some(top) = matches.first().map(|(score, _, _, _)| *score) else { return Ok(Resolved::None) };
    let best: Vec<&(u8, ChatCard, String, &'static str)> = matches.iter().filter(|(score, _, _, _)| *score == top).collect();
    if best.len() == 1 {
        let (score, card, matched, source) = best[0];
        return Ok(Resolved::One(card.chat.clone(), *score, matched.clone(), source));
    }
    Ok(Resolved::Many(
        best.iter()
            .take(seam::CONTACTS_MAX as usize)
            .map(|(score, card, matched, source)| candidate_json(*score, card, matched, source, false))
            .collect(),
    ))
}

/// The ops this component's query worker answers, in the seam's own order.
///
/// The dispatch in `guest.rs` is a `match` over [`seam::Op`], so the compiler already refuses a new op
/// that nobody handles. What this list adds is a set a TEST can compare with
/// [`seam::Op::ALL`](wa_whatsapp_index::Op::ALL): a component built from a tree where one op is missing
/// fails its own tests instead of refusing that op at run time, which is what a live node saw on 13/11
/// (`contacts` answered `bad_op` on the account node, was retried, and dead-lettered).
pub const OPS: [seam::Op; 8] = [
    seam::Op::Search,
    seam::Op::Read,
    seam::Op::Message,
    seam::Op::Reactions,
    seam::Op::Media,
    seam::Op::Download,
    seam::Op::Backfill,
    seam::Op::Contacts,
];

/// `whatsapp_contacts`: which chats the index knows, by the name it observed.
///
/// The answer is a list, never a decision. One exact match also fills `chat`, so a caller holding one
/// name can go straight to a read; more than one match leaves `chat` empty and says `ambiguous: true`,
/// because picking the wrong Laura is exactly the mistake this question exists to prevent.
pub async fn contacts<S: Store>(store: &S, request: &seam::Verified) -> Result<serde_json::Value, String> {
    let query = request.q.clone().unwrap_or_default();
    // WHATSAPP NAMES ITEM 7: `contacts` reads only `q`. A caller that passed a `chat` got an answer across every
    // chat and nothing said so. Say it: the answer names the scope it searched, so "no match" cannot read as
    // "no such chat in that chat".
    let scope_note: Option<&str> = match request.chat.as_deref() {
        Some(chat) if !chat.trim().is_empty() => Some("chat is ignored by contacts: it searched every chat; use read with chat for one thread"),
        Some(_) => Some("searched all chats: the chat argument was empty"),
        None => None,
    };
    // One scan of the name side, then rank in memory: the count the answer reports and the list it
    // carries have to come from the same read.
    let all = cards(store).await?;
    let chats = all.len();
    let matches = rank(&all, &query);
    let total = matches.len();
    // The cursor (`before`): the LAST candidate of the previous page, and this page continues after it in
    // the same ranking - the ranking is deterministic for one index, so two pages never overlap. A cursor
    // the index no longer ranks is not an empty answer: the page starts at the beginning and the counts
    // (`matched`, `next`) still say what the index holds.
    let cursor = request.before.as_deref().map(str::trim).filter(|cursor| !cursor.is_empty());
    let after_cursor = match cursor {
        Some(cursor) => {
            // Starts at the beginning when the cursor names nothing this ranking holds: an index that
            // moved under a caller should answer a page, not an empty one.
            let mut skipped = 0usize;
            for (at, (_, card, _, _)) in matches.iter().enumerate() {
                if card.chat == cursor {
                    skipped = at + 1;
                    break;
                }
            }
            skipped
        }
        None => 0,
    };
    let kept: Vec<(u8, ChatCard, String, &'static str)> =
        matches.into_iter().skip(after_cursor).take(request.limit as usize).collect();
    // One more candidate after this page? Then `next` names it, which is the whole point: chat 21 and
    // beyond is a page away instead of unreachable.
    let more = total.saturating_sub(after_cursor + kept.len());
    let next = if more > 0 {
        kept.last().map(|(_, card, _, _)| card.chat.clone()).unwrap_or_default()
    } else {
        String::new()
    };
    // One person, one candidate (operator 17/11: "both pointers should point to same entity"). WhatsApp
    // journals the same person under a phone number AND a hidden `@lid`; the index learned that pair
    // (`ix/al/`), so a chat whose alias is also in the list is folded into the earlier - better ranked,
    // then most recent - candidate as `same_person`, and ambiguity is counted over people, not chats.
    // Before this, `Laura` answered two "Laura ❤️" rows and the model had to guess they were one person.
    let mut aliases: Vec<Option<String>> = Vec::with_capacity(kept.len());
    for (_, card, _, _) in &kept {
        aliases.push(if card.group { None } else { alias_of(store, &card.chat).await? });
    }
    let mut folded = vec![false; kept.len()];
    let mut candidates: Vec<serde_json::Value> = Vec::new();
    let mut scores: Vec<u8> = Vec::new();
    for index in 0..kept.len() {
        if folded[index] { continue; }
        let (score, card, matched, source) = &kept[index];
        let mut json = candidate_json(*score, card, matched, source, request.names);
        if let Some(alias) = &aliases[index] {
            json["alias"] = serde_json::Value::String(alias.clone());
            let mut same = Vec::new();
            for other in (index + 1)..kept.len() {
                if !folded[other] && kept[other].1.chat == *alias {
                    folded[other] = true;
                    let card = &kept[other].1;
                    same.push(serde_json::json!({
                        "chat": card.chat, "messages": card.rows, "last_at": card.last,
                        "at_local": crate::view::local(card.last),
                    }));
                }
            }
            if !same.is_empty() { json["same_person"] = serde_json::Value::Array(same); }
        }
        candidates.push(json);
        scores.push(*score);
    }
    let top = scores.first().copied().unwrap_or(0);
    let top_count = scores.iter().filter(|score| **score == top).count();
    // How many matching chats this answer NAMES: the candidates, plus each one folded into an earlier
    // candidate as `same_person`. A folded chat is named, so it is not hidden; what is left of `matched`
    // is a chat the answer could not show, and the only thing that can leave a chat out without naming
    // it is the caller's limit (a fold never drops a chat it does not name). Measured 25/11: an answer
    // of `matched: 3` with 2 candidates and `truncated: true` said the list did not add up and never
    // said by how much or why - a reader had to count, and could not tell a limit from a lost row. The
    // number and the sentence beside it are the fix: `hidden` is how many, `hidden_why` is what and how
    // to see them.
    let named = candidates.len() + folded.iter().filter(|folded| **folded).count();
    // Cursor-aware: a chat on a page behind `before` is not hidden, it is reachable in one step.
    let hidden = total.saturating_sub(after_cursor + named);
    let mut answer = serde_json::json!({
        "q": query,
        "candidates": candidates,
        "count": candidates.len(),
        "matched": total,
        "truncated": total > after_cursor + kept.len(),
        "ambiguous": top_count > 1,
    });
    // `next` is the cursor for the page after this one (empty when this is the last page). It is the
    // answer's own last candidate, so `before: next` continues exactly where this page stopped.
    answer["next"] = if next.is_empty() { serde_json::Value::Null } else { serde_json::Value::String(next) };
    // WHATSAPP NAMES ITEM 7: say which scope was searched, so a missing answer cannot pass for "not in this chat".
    if let Some(note) = scope_note {
        answer["scope"] = serde_json::Value::String(note.to_string());
    }
    // WHATSAPP NAMES ITEM 5: an empty answer explains itself. For each word of the question: the chat whose names
    // come closest to it, and whether the address book (the names the operator saved) holds that word at all.
    // One call answers "why nothing" instead of six.
    if total == 0 && !query.trim().is_empty() {
        let words = record::name_words(&query);
        let mut explain: Vec<serde_json::Value> = Vec::new();
        for word in &words {
            let mut closest: Option<(usize, String, String, bool)> = None;
            for card in &all {
                let names: Vec<&str> = card.names.iter().map(|entry| entry.name.as_str()).collect();
                let (found, _) = record::words_found(word, &names);
                let saved = card.names.iter().any(|entry| entry.address_book && record::name_words(&entry.name).iter().any(|w| w.starts_with(word.as_str())));
                if found == 0 && !saved { continue; }
                let (name, _) = card.best_name();
                let score = found + usize::from(saved);
                if closest.as_ref().is_none_or(|(best, _, _, _)| score > *best) {
                    closest = Some((score, card.chat.clone(), name.to_string(), saved));
                }
            }
            let entry = match closest {
                Some((_, chat, name, saved)) => serde_json::json!({"word": word, "closest_chat": chat, "closest_name": name, "address_book_has_it": saved}),
                None => serde_json::json!({"word": word, "closest_chat": null, "closest_name": null, "address_book_has_it": false}),
            };
            explain.push(entry);
        }
        answer["explain"] = serde_json::Value::Array(explain);
        // SOME OF THE WORDS IS STILL AN ANSWER (29/11, Victor's session: "Fernanda Menezes" answered 0 candidates
        // while a person named "Fernanda" and a group with a "Menezes" in it were in the index, so the model spent a
        // second round asking for each word alone). When no chat carries EVERY word, the chats that carry SOME of them
        // are listed as `some_words` - most words first, then the most recent - each with how many it carries. They
        // are never the answer: `chat` stays empty and `ambiguous` true, because a surname the index has never seen
        // is not proof the first name is the same person.
        if words.len() > 1 {
            // Most words first; between equals a PERSON before a group (15/12: a person named "Fernanda" is a
            // better reading of "fernanda menezes" than a group one member of which is a Menezes), then the newest.
            let mut partial: Vec<(usize, &ChatCard)> = Vec::new();
            for card in &all {
                let found = card.words_carried(&query);
                if found > 0 { partial.push((found, card)); }
            }
            partial.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.group.cmp(&b.1.group)).then_with(|| b.1.last.cmp(&a.1.last)).then_with(|| a.1.chat.cmp(&b.1.chat)));
            if !partial.is_empty() {
                let shown: Vec<serde_json::Value> = partial.iter().take(request.limit as usize).map(|(found, card)| {
                    let (name, source) = card.best_name();
                    let mut json = candidate_json(1, card, name, source, request.names);
                    json["matched_source"] = serde_json::Value::String("some_words".into());
                    json["words_matched"] = serde_json::Value::String(format!("{found} of {}", words.len()));
                    json
                }).collect();
                answer["some_words"] = serde_json::Value::Array(shown);
                answer["ambiguous"] = serde_json::Value::Bool(true);
                answer["some_words_why"] = serde_json::Value::String(format!(
                    "no chat carries all {} words; these carry some of them - check the name before reading one", words.len()));
            }
        }
    }
    // Over the cap is CLAMPED AND SAID (decided 26/11), never a refusal: the answer carries what was asked
    // and what this node keeps, so a short list never reads as "that is all there is".
    seam::say_limit(&mut answer, request);
    // What the reader cannot reach FROM HERE, counted and explained (25/11: `matched: 3`, `count: 2` and a
    // bare `truncated: true` made a reader count a list that did not add up). Two ways out, so the
    // sentence names the one the answer carries: a bigger `limit`, and, when this is not the last page,
    // `before: next`.
    if hidden > 0 {
        answer["hidden"] = serde_json::Value::from(hidden);
        answer["hidden_why"] = serde_json::Value::String(format!(
            "this answer names {named} of the {total} chats whose name matches; ask again with limit:{total} to see all of them"
        ));
    }
    if top_count == 1 {
        if let Some(first) = answer["candidates"].as_array().and_then(|list| list.first()).cloned() {
            answer["chat"] = first["chat"].clone();
            if total > 1 {
                // One clear best, with weaker names beside it: the chat is still the answer, and
                // `others` says how many chats matched only partly.
                answer["others"] = serde_json::Value::from(total - 1);
            }
        }
    } else if top_count > 1 && top >= 2 && !query.trim().is_empty() {
        // Only WHOLE names are picked from (exact or prefix): candidates that carry the words spread over
        // several names are never answered as the chat (whatsapp-finds-a-chat-by-name).
        // Several chats carry the name equally well: the one talked to most recently is the likely one
        // (operator 14/11: "if 10 Fernandas, I am probably referring to the last talked Fernanda"). The
        // candidates are already ordered by the last message, so the first is that chat; `ambiguous`
        // stays true and `picked` says why, so the choice is visible and the others are one step away.
        if let Some(first) = answer["candidates"].as_array().and_then(|list| list.first()).cloned() {
            answer["chat"] = first["chat"].clone();
            answer["picked"] = serde_json::Value::from("most_recent");
        }
    }
    // What the name side covers, in numbers, so "no chat carries that name" is a fact about the index
    // and not a guess about the account. An index full of messages whose names were never derived and
    // an account nobody has ever talked to used to answer the same sentence (13/11): the counts and
    // the backfill's state are what tell them apart.
    //
    // `address_book` is the count that answers the 13/11 finding itself: the phone knew the name and the
    // index did not, so the same "no chat carries that name" was true of an index that had never seen an
    // address-book sync and of one whose sync had simply not arrived yet. Now the answer says which.
    let (messages, capped) = record_count(store, COUNT_CAP).await.unwrap_or((0, false));
    let names = backfill_state(store).await.unwrap_or("pending");
    let (address_book, address_book_capped) = address_count(store, COUNT_CAP).await.unwrap_or((0, false));
    answer["index"] = serde_json::json!({
        "chats": chats,
        "messages": messages,
        "messages_capped": capped,
        "names": names,
        "address_book": address_book,
        "address_book_capped": address_book_capped,
    });
    if total == 0 {
        // Every sentence below describes a DIFFERENT state of the index, because "no chat carries that
        // name" was true of four of them at once (13/11): an empty index, an index whose names were
        // never derived, an index whose phone never synced its address book, and an index that simply
        // does not know that person. The counts are what tell them apart.
        let note = if address_book > 0 && chats > 0 {
            format!(
                "no chat in this index carries that name: the index knows {chats} chat(s) and {address_book} address-book contact(s), and none of them matches. Ask with no q to list the chats, newest first"
            )
        } else if address_book > 0 {
            format!(
                "no chat in this index carries that name: this node knows {address_book} address-book contact(s) and the index holds no chat for any of them yet"
            )
        } else if chats > 0 {
            format!(
                "no chat in this index carries that name; the index knows {chats} chat(s), and no address book has been synced to this node yet, so the names the phone saved are not known. Ask with no q to list the chats, newest first"
            )
        } else if messages > 0 {
            format!(
                "no chat in this index carries that name yet: {messages} message(s) are indexed, the chat names are still being derived from them (names: {names}), and no address book has been synced to this node yet"
            )
        } else {
            "no chat in this index carries that name; the index holds no message yet, so it knows no name, and no address book has been synced to it yet".to_string()
        };
        answer["note"] = serde_json::Value::String(note);
    }
    Ok(seam::answer(seam::Op::Contacts, answer))
}

/// A reaction: the event row (so `kind=reaction` finds it) and the fold onto its target.
async fn put_reaction<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    write(store, record).await?;
    let target = record.target.as_str();
    if target.is_empty() {
        return Ok(());
    }
    // One reaction per actor per message: a new emoji replaces the old, and an empty one removes it.
    for (key, _) in store.scan(format!("{}{}/", reaction_prefix(&record.chat, target), record.sender).as_bytes(), None, 16).await? {
        store.del(&key).await?;
    }
    if record.emoji.is_empty() {
        return Ok(());
    }
    let row = serde_json::json!({
        "sender": record.sender,
        "name": record.push_name,
        "emoji": record.emoji,
        "ts": record.ts,
        "own": record.own,
    });
    let value = serde_json::to_vec(&row).map_err(|error| format!("reaction encode: {error}"))?;
    store.set(key_reaction(&record.chat, target, &record.sender, &record.emoji).as_bytes(), &value).await
}

/// The event row of an edit/delete: an indexed fact with its own id and timestamp.
async fn put_event<S: Store>(store: &S, record: &Record) -> Result<(), String> {
    write(store, record).await
}

/// Every chat spelling a message id may be stored under, most specific first: the spelling this build
/// stores, and each alias the store learned for it (`ix/al/`, written both ways from the wire's own
/// `sender_alt` and from `whatsapp-rust`'s `lid/` map).
pub async fn chat_forms<S: Store>(store: &S, chat: &str) -> Vec<String> {
    let mut forms = vec![crate::chat::storable(chat)];
    for _ in 0..2 {
        let Some(current) = forms.last().cloned() else { break };
        match alias_of(store, &current).await {
            Ok(Some(other)) if !forms.contains(&other) => forms.push(other),
            _ => break,
        }
    }
    forms
}

/// One message by `(chat, id)`, across every spelling of that chat this store knows.
///
/// Matching a mutation by MESSAGE ID first is the whole fix of 23/11 (the component log said
/// `fence_here=0 fence_anywhere=1`: the id WAS in the store, under another chat key).
async fn load_any_form<S: Store>(store: &S, chat: &str, id: &str) -> Result<Option<Record>, String> {
    for form in chat_forms(store, chat).await {
        if let Some(record) = load(store, &form, id).await? {
            return Ok(Some(record));
        }
    }
    Ok(None)
}

async fn apply_edit<S: Store>(store: &S, event: &Record) -> Result<(), String> {
    if event.target.is_empty() {
        return Ok(());
    }
    match load_any_form(store, &event.chat, &event.target).await? {
        Some(mut target) => {
            if target.deleted {
                // An edit after a revoke changes no content: the message keeps what it said and stays
                // flagged deleted (`mark_deleted`).
                return Ok(());
            }
            // The earlier text is KEPT, not dropped: the owner's rule of 23/11 is that this node keeps
            // what it was told, and an edit is the same question as a deletion.
            let earlier = target.text.clone();
            let was = target.tokens();
            target.text = event.text.clone();
            target.quoted = event.quoted.clone();
            target.mentions = event.mentions.clone();
            target.previous_text = earlier.chars().take(seam::MAX_TEXT_CHARS).collect();
            target.edited = true;
            target.edits = target.edits.max(1);
            target.event_ts = event.ts;
            for token in was {
                store.del(key_token(&token, target.ts, &target.id, &target.chat).as_bytes()).await?;
            }
            write(store, &target).await
        }
        // No tombstone for an edit: its text arrives with the event itself, so a message that turns up
        // later carries its own text and nothing was taken away. The same-chat pending row is enough.
        None => set_pending(store, &event.chat, &event.target, "edit", Some(event)).await,
    }
}

async fn apply_delete<S: Store>(store: &S, event: &Record) -> Result<(), String> {
    if event.target.is_empty() {
        return Ok(());
    }
    match load_any_form(store, &event.chat, &event.target).await? {
        Some(mut target) => {
            // The content STAYS, with the flag beside it: the words, the transcript, the OCR text, the
            // media metadata and the token keys, so a search still finds what was said and says it was
            // deleted (23/11: "keep the content in case i want to know").
            mark_deleted(&mut target, event.ts, &event.sender);
            write(store, &target).await
        }
        None => {
            // The notice is a fact even when its message is not here yet: the tombstone by message id
            // flags it on arrival under any chat spelling, and the same-chat row keeps the older path.
            set_pending(store, &event.chat, &event.target, "delete", None).await?;
            let tombstone = Tombstone {
                chat: event.chat.clone(),
                kind: "revoke".to_string(),
                at_ms: event.ts,
                by: event.sender.clone(),
            };
            set_tombstone(store, &event.target, &tombstone).await
        }
    }
}

/// What one deletion notice did to the store.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoticeOutcome {
    /// The notice named a message this store holds: it is now flagged deleted, content kept.
    Matched,
    /// The notice named no message this store holds: a tombstone waits for it, and it is counted.
    Unmatched,
    /// The notice named nothing narrower than the chat: nothing to flag, nothing to wait for.
    Untargeted,
}

/// Apply one deletion notice from the wire to the index (`crate::notices::Notice`).
///
/// A revoke flags the message it names, wherever the store keeps it, and leaves a tombstone when it is
/// not here yet. An edit only says whether the id is known: its text arrives as its own event record
/// (`apply_edit`). No path here touches another message of the chat.
pub async fn notice<S: Store>(store: &S, notice: &crate::notices::Notice) -> Result<NoticeOutcome, String> {
    if !notice.targeted() {
        return Ok(NoticeOutcome::Untargeted);
    }
    if let Some(mut record) = load_any_form(store, &notice.chat, &notice.target).await? {
        if notice.kind == "revoke" {
            mark_deleted(&mut record, notice.at_ms, &notice.sender);
            write(store, &record).await?;
        }
        return Ok(NoticeOutcome::Matched);
    }
    if notice.kind == "revoke" {
        let tombstone = Tombstone {
            chat: notice.chat.clone(),
            kind: "revoke".to_string(),
            at_ms: notice.at_ms,
            by: notice.sender.clone(),
        };
        set_tombstone(store, &notice.target, &tombstone).await?;
    }
    Ok(NoticeOutcome::Unmatched)
}

/// Flag a message as deleted and KEEP everything it carried: its text, its transcript, its OCR text, its
/// media metadata and its token keys. A read and a search show the flag beside the content; nothing else
/// about the message changes, and no other message of the chat is affected.
pub fn mark_deleted(record: &mut Record, at_ms: i64, by: &str) {
    record.deleted = true;
    record.deleted_at = if at_ms > 0 { at_ms } else { record.event_ts.max(record.ts) };
    record.deleted_by = by.chars().take(64).collect();
    record.event_ts = at_ms.max(record.event_ts);
}

/// The tombstone a notice left for a message this store did not hold, if any.
pub async fn tombstone_of<S: Store>(store: &S, id: &str) -> Result<Option<Tombstone>, String> {
    let Some(bytes) = store.get(key_tombstone(id).as_bytes()).await? else { return Ok(None) };
    Ok(serde_json::from_slice(&bytes).ok())
}

async fn set_tombstone<S: Store>(store: &S, id: &str, tombstone: &Tombstone) -> Result<(), String> {
    let value = serde_json::to_vec(tombstone).map_err(|error| format!("tombstone encode: {error}"))?;
    store.set(key_tombstone(id).as_bytes(), &value).await
}

#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
#[serde(default)]
struct Pending {
    op: String,
    text: String,
    quoted: String,
    mentions: Vec<String>,
    ts: i64,
}

async fn set_pending<S: Store>(store: &S, chat: &str, id: &str, op: &str, event: Option<&Record>) -> Result<(), String> {
    let pending = Pending {
        op: op.to_string(),
        text: event.map(|event| event.text.clone()).unwrap_or_default(),
        quoted: event.map(|event| event.quoted.clone()).unwrap_or_default(),
        mentions: event.map(|event| event.mentions.clone()).unwrap_or_default(),
        ts: event.map(|event| event.ts).unwrap_or(0),
    };
    let value = serde_json::to_vec(&pending).map_err(|error| format!("pending encode: {error}"))?;
    store.set(key_pending(chat, id).as_bytes(), &value).await
}

async fn pending_of<S: Store>(store: &S, chat: &str, id: &str) -> Result<Option<Pending>, String> {
    let Some(bytes) = store.get(key_pending(chat, id).as_bytes()).await? else { return Ok(None) };
    Ok(serde_json::from_slice(&bytes).ok())
}

/// Attach text the pipelines produced (a transcript, an OCR pass) to its message and index it, so a
/// search finds a voice note by what was said in it and a photo by what it shows.
pub async fn attach_text<S: Store>(store: &S, chat: &str, id: &str, text: &str, source: Source) -> Result<bool, String> {
    let Some(mut record) = load(store, chat, id).await? else { return Ok(false) };
    if text.is_empty() {
        return Ok(false);
    }
    // A deleted message keeps what this node derived about it (`mark_deleted`): a transcript that lands
    // after the revoke is still the content of that one message, and the flag is what says it was deleted.
    let was = record.tokens();
    let cut = text.chars().count() > record::MAX_TEXT;
    let bounded: String = text.chars().take(record::MAX_TEXT).collect();
    // The cut is RECORDED, not silently applied: a text that was longer than a record keeps is a part,
    // and the answer has to say so and say where the whole lives (`view`, `*_full.whole_in`).
    match source {
        Source::Transcript => {
            record.transcript = bounded;
            record.transcript_cut = cut;
        }
        Source::Ocr => {
            record.ocr = bounded;
            record.ocr_cut = cut;
        }
    }
    for token in was {
        store.del(key_token(&token, record.ts, &record.id, &record.chat).as_bytes()).await?;
    }
    write(store, &record).await?;
    Ok(true)
}

/// Which pipeline produced an attached text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    Transcript,
    Ocr,
}

/// What a previous OCR attempt left under `ix/ocr/<chat>/<id>`: the reason another read is pointless,
/// or a scheduled retry. The reason is always a word (a bounded token, see `ocr::word`), never text.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum OcrMark {
    /// A property of the image, or of this node: another attempt cannot change the answer
    /// (`no_text_detected`, `image_too_large`, the reader is not provisioned), or the retries ran out.
    Terminal { reason: String },
    /// A failure another attempt could change, not before `next_ms` (ms since the epoch). `attempts`
    /// is how many attempts have failed so far, so the cap survives a restart of the component.
    Retry { reason: String, attempts: u32, next_ms: i64 },
}

impl OcrMark {
    /// The word the marker carries, for a log line or a test.
    pub fn reason(&self) -> &str {
        match self {
            OcrMark::Terminal { reason } | OcrMark::Retry { reason, .. } => reason,
        }
    }

    /// Must a pass at `now_ms` skip this image? A terminal mark is forever; a retry is skipped until
    /// its backoff has passed.
    pub fn blocks(&self, now_ms: i64) -> bool {
        match self {
            OcrMark::Terminal { .. } => true,
            OcrMark::Retry { next_ms, .. } => *next_ms > now_ms,
        }
    }
}

/// Remember what one OCR attempt answered, so a later pass does not download the same image to learn
/// it again. Written as JSON; a marker written by an older build (the bare word) still reads as
/// [`OcrMark::Terminal`].
pub async fn mark_ocr<S: Store>(store: &S, chat: &str, id: &str, mark: &OcrMark) -> Result<(), String> {
    let value = serde_json::to_vec(mark).map_err(|error| format!("ocr mark encode: {error}"))?;
    store.set(key_ocr_seen(chat, id).as_bytes(), &value).await
}

/// The mark on this image, if the lane already answered it. One `get`.
pub async fn ocr_mark<S: Store>(store: &S, chat: &str, id: &str) -> Result<Option<OcrMark>, String> {
    let Some(bytes) = store.get(key_ocr_seen(chat, id).as_bytes()).await? else { return Ok(None) };
    if bytes.first() == Some(&b'{') {
        return Ok(serde_json::from_slice(&bytes).ok());
    }
    // A bare word (an older build's marker): a terminal answer, read the same way.
    let word = String::from_utf8_lossy(&bytes).trim().to_string();
    Ok(if word.is_empty() { None } else { Some(OcrMark::Terminal { reason: word }) })
}

/// Forget the mark: the image was read after all (a retry that succeeded), so nothing about it is
/// remembered any more.
pub async fn clear_ocr_mark<S: Store>(store: &S, chat: &str, id: &str) -> Result<(), String> {
    store.del(key_ocr_seen(chat, id).as_bytes()).await
}

/// Remember that this image will not be read again, and why (`no_text_detected`, `image_too_large`).
/// The word is a reason, never text. A later pass sees it and does not re-download the image.
pub async fn mark_unreadable<S: Store>(store: &S, chat: &str, id: &str, word: &str) -> Result<(), String> {
    mark_ocr(store, chat, id, &OcrMark::Terminal { reason: word.to_string() }).await
}

/// Why this image is not worth reading again, if a previous pass decided it is not. One `get`. A
/// pending retry is not an answer: it returns `None`, so the lane may read it when the backoff passes.
pub async fn unreadable<S: Store>(store: &S, chat: &str, id: &str) -> Result<Option<String>, String> {
    Ok(match ocr_mark(store, chat, id).await? {
        Some(OcrMark::Terminal { reason }) => Some(reason),
        _ => None,
    })
}

/// The images a later OCR pass may still read: `(chat, id)` pairs, newest first, at most `budget`.
///
/// The backlog is scanned rather than queued: an image indexed without text (the pipeline was off,
/// the component restarted mid-download, or the record arrived by a history sync) must still become
/// searchable without the owner having to remember which photo it was. Walking `ix/k/image` and
/// `ix/k/document` is one bounded scan per kind instead of a walk over every record, and the pair is
/// returned, not the record: the caller decides what is worth reading (`ocr::wanted`) and downloads
/// under the same media limits the query lane already enforces, so this function duplicates no
/// policy - it only knows which kinds can carry an image.
///
/// An image the lane already answered is not in the backlog: `now_ms` decides whether a scheduled
/// retry is due ([`OcrMark::blocks`]). That is the whole fix for the pass that used to re-download the
/// same eight unreadable screenshots every minute.
pub async fn ocr_backlog<S: Store>(store: &S, budget: usize, now_ms: i64) -> Result<Vec<(String, String)>, String> {
    let mut out: Vec<(String, String)> = Vec::new();
    // The scan reads more candidates than it answers with: a candidate it skips (already read, no
    // media keys) must not starve the pass, and four pages' worth is still a bounded read.
    let scan = budget.saturating_mul(4).clamp(8, PAGE);
    for kind in ["image", "document"] {
        if out.len() >= budget {
            break;
        }
        for candidate in collect(store, format!("{PREFIX}k/{kind}/"), scan).await? {
            if out.len() >= budget {
                break;
            }
            let Some(record) = load(store, &candidate.chat, &candidate.id).await? else { continue };
            if record.deleted || !record.ocr.is_empty() {
                continue;
            }
            if ocr_mark(store, &record.chat, &candidate.id).await?.is_some_and(|mark| mark.blocks(now_ms)) {
                continue;
            }
            let Some(media) = record.media.as_ref().filter(|media| media.downloadable) else { continue };
            // A document only carries an image when its own media type says so: a PDF is a text
            // extraction problem, and queueing it would download it to learn that.
            if kind == "document" && !media.mime.trim().to_ascii_lowercase().starts_with("image/") {
                continue;
            }
            out.push((candidate.chat, candidate.id));
        }
    }
    Ok(out)
}

// ---- reading -------------------------------------------------------------------------------------

/// One message by `(chat, id)`.
pub async fn load<S: Store>(store: &S, chat: &str, id: &str) -> Result<Option<Record>, String> {
    let Some(inv) = store.get(key_id(chat, id).as_bytes()).await? else { return Ok(None) };
    let inv = String::from_utf8_lossy(&inv).into_owned();
    if inv.is_empty() {
        return Ok(None);
    }
    let key = format!("{PREFIX}m/{chat}/{inv}/{id}");
    let Some(bytes) = store.get(key.as_bytes()).await? else { return Ok(None) };
    Ok(serde_json::from_slice(&bytes).ok())
}

/// Does this `(chat, id)` already have a record? One `get`, not a load: a history sync asks this for
/// every message the phone sends, and the answer is the whole of the dedupe.
pub async fn holds<S: Store>(store: &S, chat: &str, id: &str) -> Result<bool, String> {
    Ok(store.get(key_id(chat, id).as_bytes()).await?.is_some_and(|inv| !inv.is_empty()))
}

/// One chat as the age index (`ix/all`) sees it: when it starts, when it ends, how much of it is
/// backfill.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ChatAge {
    pub chat: String,
    /// The oldest record the index holds for this chat (`oldest_id` at `oldest_ts`).
    pub oldest_ts: i64,
    pub oldest_id: String,
    pub newest_ts: i64,
    /// How many of this chat's records came from a history sync.
    pub history: usize,
}

/// The whole age index in one bounded pass: how many backfilled records the index holds, per chat and
/// in total, plus each chat's oldest and newest record.
///
/// This is what a history budget and an on-demand request both need, and both need it *before* they
/// write anything: the pass reads `ix/all` (oldest first) and the value stored beside each key says
/// whether the record was backfilled, so it costs one scan and no record loads. `capped` says the scan
/// hit its entry budget: the counts are then a floor and the chat list is incomplete.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AgeIndex {
    pub entries: usize,
    pub history: usize,
    pub chats: Vec<ChatAge>,
    pub capped: bool,
}

impl AgeIndex {
    pub fn chat(&self, chat: &str) -> Option<&ChatAge> {
        self.chats.iter().find(|entry| entry.chat == chat)
    }

}

/// Walk the age index once, bounded by `cap` entries.
pub async fn age_index<S: Store>(store: &S, cap: usize) -> Result<AgeIndex, String> {
    let mut index = AgeIndex::default();
    let mut cursor: Option<Vec<u8>> = None;
    let prefix = format!("{PREFIX}all/");
    loop {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            return Ok(finish(index));
        }
        cursor = page.last().map(|(key, _)| key.clone());
        let short = page.len() < PAGE;
        for (key, value) in page {
            let text = String::from_utf8_lossy(&key).into_owned();
            let rest = text.strip_prefix(&prefix).unwrap_or_default();
            let parts: Vec<&str> = rest.split('/').collect();
            let [age_text, chat, id] = parts.as_slice() else { continue };
            let Some(ts) = from_age(age_text) else { continue };
            if chat.is_empty() || id.is_empty() {
                continue;
            }
            index.entries += 1;
            let history = value == b"history";
            if history {
                index.history += 1;
            }
            match index.chats.iter_mut().find(|entry| entry.chat == *chat) {
                Some(entry) => {
                    // The scan is oldest first, so the first sighting is the oldest and the last is
                    // the newest.
                    if ts < entry.oldest_ts {
                        entry.oldest_ts = ts;
                        entry.oldest_id = (*id).to_string();
                    }
                    entry.newest_ts = entry.newest_ts.max(ts);
                    if history {
                        entry.history += 1;
                    }
                }
                None => index.chats.push(ChatAge {
                    chat: (*chat).to_string(),
                    oldest_ts: ts,
                    oldest_id: (*id).to_string(),
                    newest_ts: ts,
                    history: usize::from(history),
                }),
            }
            if index.entries >= cap {
                index.capped = true;
                return Ok(finish(index));
            }
        }
        if short {
            return Ok(finish(index));
        }
    }
}

/// Newest activity first, then by chat so one index always lists the same way.
fn finish(mut index: AgeIndex) -> AgeIndex {
    index.chats.sort_by(|a, b| b.newest_ts.cmp(&a.newest_ts).then_with(|| a.chat.cmp(&b.chat)));
    index
}

/// Collect the candidates one prefix offers, newest first, up to `budget`.
async fn collect<S: Store>(store: &S, prefix: String, budget: usize) -> Result<Vec<Candidate>, String> {
    let mut out: Vec<Candidate> = Vec::new();
    let mut cursor: Option<Vec<u8>> = None;
    while out.len() < budget {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            break;
        }
        cursor = page.last().map(|(key, _)| key.clone());
        let short = page.len() < PAGE;
        for (key, _) in page {
            if let Some(candidate) = parse_candidate(&key) {
                out.push(candidate);
            }
        }
        if short {
            break;
        }
    }
    out.truncate(budget);
    Ok(out)
}

/// Rebuild `(chat, inv, id)` from one of this module's keys.
///
/// The thread key is `m/<chat>/<inv>/<id>`; every secondary key is
/// `<s|k|w>/<owner>/<inv>/<id>/<chat>` and ends in the chat, so two chats can never collide on one
/// message id. Both shapes are parsed here because a read walks the first and a search the second.
fn parse_candidate(key: &[u8]) -> Option<Candidate> {
    let text = String::from_utf8_lossy(key);
    let rest = text.strip_prefix(PREFIX)?;
    let parts: Vec<&str> = rest.split('/').collect();
    let (chat, inv, id) = match parts.as_slice() {
        ["m", chat, inv, id] => (*chat, *inv, *id),
        ["s" | "k" | "w", _, inv, id, chat] => (*chat, *inv, *id),
        _ => return None,
    };
    if id.is_empty() || chat.is_empty() || u64::from_str_radix(inv, 16).is_err() {
        return None;
    }
    Some(Candidate { chat: chat.to_string(), id: id.to_string(), inv: inv.to_string() })
}

/// `whatsapp_search`: full text (accent-folded) over text, captions, filenames and transcripts, with
/// the chat/kind/sender/window filters applied on the loaded records.
pub async fn search<S: Store>(store: &S, request: &seam::Verified) -> Result<serde_json::Value, String> {
    search_paced(store, request, &Pace::default()).await
}

/// The same search, told how caught up the writer is: the answer says it too (`index`), and how new the
/// newest thing it matched is (`as_of`, scoped to the matches - a search is not one chat).
pub async fn search_paced<S: Store>(store: &S, request: &seam::Verified, pace: &Pace) -> Result<serde_json::Value, String> {
    // A `chat` that is a name (a person's, or a group's SUBJECT) is resolved the way `read` resolves one,
    // and the search narrows to every address that chat is known by. Several chats carrying it is an
    // answer with the candidates, never a silent pick - the wrong-recipient risk P2 puts in words.
    let mut narrowed_to: Option<Vec<String>> = None;
    if request.chat.is_none() {
        if let Some(name) = request.chat_name.clone() {
            match resolve_chat(store, &name).await? {
                // ONLY a group's subject opens the filter: a search narrows by an exact chat, and a
                // PERSON's name or a bare number stays refused `bad_chat`, which is the rule that keeps a
                // filter from becoming a guess (an existing row pins it, and this must not loosen it).
                Resolved::One(chat, _, _, "group_subject") => {
                    narrowed_to = Some(addresses_of(store, &chat).await?);
                }
                Resolved::One(_, _, _, _) | Resolved::None => {
                    return Ok(seam::refusal(
                        seam::Op::Search,
                        "bad_chat",
                        "a search filter is an exact chat JID or a GROUP's subject; ask whatsapp_contacts for a person's chat",
                    ));
                }
                Resolved::Many(candidates) => {
                    // Several chats carry it: still not a pick, and still the old word when none of them
                    // matched on a subject.
                    let subjects = candidates.iter().filter(|c| c["matched_source"] == "group_subject").count();
                    if subjects == 0 {
                        return Ok(seam::refusal(
                            seam::Op::Search,
                            "bad_chat",
                            "a search filter is an exact chat JID or a GROUP's subject; ask whatsapp_contacts for a person's chat",
                        ));
                    }
                    let mut answer = seam::refusal(
                        seam::Op::Search,
                        "chat_ambiguous",
                        "more than one group carries that subject; search one of the candidates by its exact JID",
                    );
                    answer["q"] = serde_json::Value::String(name);
                    answer["candidates"] = serde_json::Value::Array(candidates);
                    return Ok(answer);
                }
            }
        }
    }
    // A sender NAMED (`from: "Fernanda"`): every person chat whose name is the best match, with every address
    // that person is known by - a group message carries the member's own JID as its sender - and, inside one
    // chat, the name a member writes on their own messages for one who has no chat of their own.
    let mut senders: Option<(Vec<String>, String)> = None;
    let mut from_resolved: Vec<serde_json::Value> = Vec::new();
    if let Some(name) = request.from_name.clone() {
        let people: Vec<(u8, ChatCard, String, &'static str)> =
            ranked(store, &name).await?.into_iter().filter(|(_, card, _, _)| !card.group).collect();
        let top = people.first().map(|(score, _, _, _)| *score).unwrap_or(0);
        let mut addresses: Vec<String> = Vec::new();
        for (_, card, matched, _) in people.iter().filter(|(score, _, _, _)| *score == top).take(seam::CONTACTS_MAX as usize) {
            for address in addresses_of(store, &card.chat).await? {
                if !addresses.contains(&address) { addresses.push(address); }
            }
            from_resolved.push(serde_json::json!({"chat": card.chat, "name": matched}));
        }
        senders = Some((addresses, name));
    }
    let tokens = request.q.as_deref().map(record::tokenize).unwrap_or_default();
    let mut narrowed_list: Option<Vec<Candidate>> = None;
    if !tokens.is_empty() {
        // Every token must hit: `boleto vencimento` is an AND, which is what a person means by typing
        // both. Filtering the posting lists against each other is the whole of the "search engine"
        // here, and the survivors keep their `inv` so the newest are the ones ranked when a broad
        // query matches more than one answer may consider.
        for token in &tokens {
            let list = collect(store, format!("{PREFIX}w/{token}/"), CANDIDATE_BUDGET).await?;
            let survivors: Vec<Candidate> = match narrowed_list.take() {
                None => list,
                Some(previous) => {
                    let set: HashSet<(String, String)> = list.into_iter().map(|candidate| (candidate.chat, candidate.id)).collect();
                    previous.into_iter().filter(|candidate| set.contains(&(candidate.chat.clone(), candidate.id.clone()))).collect()
                }
            };
            if survivors.is_empty() {
                narrowed_list = Some(Vec::new());
                break;
            }
            narrowed_list = Some(survivors);
        }
    } else if request.q.is_some() {
        // A query with no searchable token ("??", "a"): nothing to look for, and saying so is better
        // than answering with the newest messages as though they matched.
        return Ok(seam::answer(
            seam::Op::Search,
            serde_json::json!({
                "hits": [], "count": 0, "note": "q has no searchable token",
                "as_of": serde_json::Value::Null, "as_of_iso": serde_json::Value::Null,
                "as_of_scope": "matches",
                "order": search_order_block(order_of(request)),
                "index": index_state(pace, 0),
            }),
        ));
    }

    // No free-text: the filters are the narrowing, and the cheapest one that exists is the source.
    let source = match (&narrowed_list, &request.kind, &request.from, &request.chat) {
        (Some(_), _, _, _) => None,
        (None, Some(kind), _, _) => Some(format!("{PREFIX}k/{kind}/")),
        (None, None, Some(from), _) => Some(format!("{PREFIX}s/{}/", from)),
        (None, None, None, Some(chat)) => Some(format!("{PREFIX}m/{}/", chat)),
        (None, None, None, None) => None,
    };
    let mut list = match (narrowed_list, source, &senders) {
        (Some(list), _, _) => list,
        (None, Some(prefix), _) => collect(store, prefix, CANDIDATE_BUDGET).await?,
        // A named sender and nothing else: their messages, through the by-sender keys of each address.
        (None, None, Some((addresses, _))) => {
            let mut out = Vec::new();
            for address in addresses {
                out.extend(collect(store, format!("{PREFIX}s/{address}/"), CANDIDATE_BUDGET).await?);
            }
            out
        }
        (None, None, None) => Vec::new(),
    };
    // Newest first, and never more than the load budget: an answer ranks at most that many records,
    // and `candidates` says how many the narrowing offered before that cap.
    list.sort_by(|a, b| b.inv.cmp(&a.inv));
    let candidates = list.len();
    list.truncate(LOAD_BUDGET);

    let mut hits: Vec<(i64, serde_json::Value)> = Vec::new();
    // One card read per chat, not per hit: a page of twenty messages is usually three chats.
    // The chat's bad name AND how current its index is: `ChatCard.last` is read with the name, once per
    // chat, so a hit can say `chat_newest_ts` without a second store read.
    let mut names: std::collections::HashMap<String, (String, i64)> = std::collections::HashMap::new();
    for candidate in list {
        let Some(record) = load(store, &candidate.chat, &candidate.id).await? else { continue };
        if !matches(&record, request) {
            continue;
        }
        if let Some(addresses) = &narrowed_to {
            if !addresses.contains(&record.chat) {
                continue;
            }
        }
        if let Some((addresses, name)) = &senders {
            let by_address = addresses.iter().any(|address| same_user(&record.sender, address) || same_user(&record.sender_alt, address));
            let words = record::name_words(name).len();
            let by_name = !record.own && words > 0 && record::words_found(name, &[record.push_name.as_str()]).0 == words;
            if !by_address && !by_name {
                continue;
            }
        }
        let score = score(&record, &tokens, request.q.as_deref());
        let (chat_name, chat_newest_ts) = match names.get(&record.chat) {
            Some(cached) => cached.clone(),
            None => {
                let card = card_of(store, &record.chat).await?;
                let name = card.as_ref().map(|card| card.best_name().0.to_string()).unwrap_or_default();
                let last = card.as_ref().map(|card| card.last).unwrap_or(0);
                names.insert(record.chat.clone(), (name.clone(), last));
                (name, last)
            }
        };
        hits.push((score, hit_json(&record, score, &chat_name, chat_newest_ts)));
    }
    // The order this answer is in, decided once: `newest` for a chat-scoped search or one with no query
    // terms (what a person means by "what is new"), `relevance` otherwise (what a person means by
    // searching). An explicit `order` always wins, and the answer says which one it used either way.
    let order = order_of(request);
    match order {
        seam::Order::Newest => hits.sort_by(|a, b| {
            let a_ts = a.1["ts"].as_i64().unwrap_or(0);
            let b_ts = b.1["ts"].as_i64().unwrap_or(0);
            b_ts.cmp(&a_ts).then_with(|| a.1["id"].as_str().cmp(&b.1["id"].as_str()))
        }),
        // Best first; between equals, the newest first; between those, a stable id order so one query
        // answered twice returns the same order.
        seam::Order::Relevance => hits.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| {
            let a_ts = a.1["ts"].as_i64().unwrap_or(0);
            let b_ts = b.1["ts"].as_i64().unwrap_or(0);
            b_ts.cmp(&a_ts).then_with(|| a.1["id"].as_str().cmp(&b.1["id"].as_str()))
        })),
    }
    let total = hits.len();
    // How new the newest thing this search matched is. A search is not one chat, so the scope is said
    // out loud rather than passing a match's time off as the index's own freshness.
    let as_of = hits
        .iter()
        .map(|(_, hit)| hit["ts"].as_i64().unwrap_or(0))
        .max()
        .unwrap_or(0)
        .max(0);
    let kept: Vec<serde_json::Value> = hits.into_iter().take(request.limit as usize).map(|(_, hit)| hit).collect();
    let mut answer = seam::answer(
        seam::Op::Search,
        serde_json::json!({
            "q": request.q.clone(),
            "hits": kept,
            "count": total.min(request.limit as usize),
            "matched": total,
            "candidates": candidates,
            "limit": request.limit,
            "truncated": total > kept.len() || candidates > LOAD_BUDGET,
            "as_of": if as_of > 0 { serde_json::Value::from(as_of) } else { serde_json::Value::Null },
            "as_of_iso": if as_of > 0 { serde_json::Value::String(crate::view::iso(as_of)) } else { serde_json::Value::Null },
            "as_of_scope": "matches",
            "order": search_order_block(order),
            "index": index_state(pace, as_of),
        }),
    );
    if let Some((_, name)) = &senders {
        // Which people `from` was read as, so a hit list is never a silent guess about who "Fernanda" is.
        answer["from_resolved"] = serde_json::Value::Array(from_resolved.clone());
        if from_resolved.is_empty() && request.chat.is_none() && narrowed_to.is_none() {
            answer["note"] = serde_json::Value::String(format!(
                "no person chat carries the name {name:?}; pass chat to match the name a member writes in a group, or from as an exact JID"
            ));
        }
    }
    seam::say_limit(&mut answer, request);
    Ok(answer)
}

/// How current the writer was when an answer was built.
///
/// The component fills it from its own lanes (the pipeline inboxes); `Pace::default()` is "nothing is
/// waiting and nothing is late", which is what a native test with a store of its own has.
#[derive(Clone, Debug, Default)]
pub struct Pace {
    /// `(chat, id)` of records the component has accepted and not yet written to the index.
    pub pending: Vec<(String, String)>,
    /// How many records are waiting in total, so `index.pending` is a count and `pending` a list.
    pub pending_total: usize,
    /// The newest message time the component has SEEN and not yet written; 0 = nothing is waiting.
    pub newest_seen: i64,
    /// True when a catch-up the component knows about is running (offline resume, history sync): the
    /// index is knowingly behind the phone.
    pub catching_up: bool,
    /// WHICH chats are behind, and since when: (chat, the oldest time this chat has a record waiting at).
    /// A state that says "catching up" without naming a chat is a word a reader cannot act on; one that
    /// names the chat and the instant it fell behind can say "ask again in a minute" or "that chat is
    /// ten minutes old" (whatsapp-index-heals-itself item 2).
    pub behind: Vec<(String, i64)>,
}

thread_local! {
    /// The highest `as_of` this process has answered for each chat, so a read that would go backwards
    /// says so instead of quietly answering with an older picture (the owner's rule of 23/11: *a read
    /// never goes backwards*). One process, bounded, best effort: a restart starts the memory again,
    /// and the field it guards (`as_of_regressed`) is then simply absent.
    static SERVED: std::cell::RefCell<HashMap<String, i64>> = std::cell::RefCell::new(HashMap::new());
}

/// Most chats the monotonic guard remembers. Past it the memory is dropped rather than grown: the guard
/// is a warning about an answer, not a ledger.
const SERVED_CHATS: usize = 512;

/// Record `as_of` for `chat`; `Some((was, now))` when this answer is OLDER than one already given for
/// the same chat, which is the case the answer must name.
pub fn observe_as_of(chat: &str, as_of: i64) -> Option<(i64, i64)> {
    if as_of <= 0 {
        return None;
    }
    SERVED.with(|seen| {
        let mut seen = seen.borrow_mut();
        let previous = seen.get(chat).copied().unwrap_or(0);
        if previous > as_of {
            return Some((previous, as_of));
        }
        if previous < as_of {
            if previous == 0 && seen.len() >= SERVED_CHATS {
                seen.clear();
            }
            seen.insert(chat.to_string(), as_of);
        }
        None
    })
}

/// The `index` block every read and search answer carries: is this picture current, and how far behind
/// the newest message the component has SEEN it is.
///
/// `state: "catching_up"` is the component saying it knows it is behind: records it has accepted and not
/// written, or a catch-up running. It is never a guess about messages that never arrived.
fn index_state(pace: &Pace, as_of: i64) -> serde_json::Value {
    let pending = pace.pending_total.max(pace.pending.len());
    let catching_up = pace.catching_up || pending > 0;
    // The chats that are behind, oldest first: the one that has waited longest is the one a reader has
    // been waiting on longest. Empty is honest - a queued history sync has no records yet to name.
    let mut behind: Vec<&(String, i64)> = pace.behind.iter().filter(|(_, since)| *since > 0).collect();
    behind.sort_by_key(|(_, since)| *since);
    let behind_json: Vec<serde_json::Value> = behind
        .into_iter()
        .map(|(chat, since)| {
            serde_json::json!({
                "chat": chat,
                "since_ms": since,
                "since_local": crate::view::local(*since),
            })
        })
        .collect();
    serde_json::json!({
        "state": if catching_up { "catching_up" } else { "current" },
        "pending": pending,
        "lag_ms": (pace.newest_seen - as_of).max(0),
        "newest_seen_ms": if pace.newest_seen > 0 { serde_json::Value::from(pace.newest_seen) } else { serde_json::Value::Null },
        // Named only while catching up: a current answer that listed chats would be a claim about work
        // that is not happening.
        "behind": if catching_up { serde_json::Value::Array(behind_json) } else { serde_json::Value::Array(Vec::new()) },
    })
}

/// The order a read answers in, said out loud so a caller can page it and compare two answers.
fn order_block() -> serde_json::Value {
    serde_json::json!({"key": "ts", "direction": "newest_first", "cursor": "next_before"})
}

/// Which order a search answers in: the caller's, else the default the question itself implies.
///
/// A search narrowed to one chat is a question about a conversation, and a search with no query terms is
/// a question about what arrived: both mean "newest first". A search with terms across the account is a
/// question about relevance, and stays there unless the caller says otherwise.
fn order_of(request: &seam::Verified) -> seam::Order {
    request.order.unwrap_or_else(|| {
        if request.chat.is_some() || request.q.is_none() {
            seam::Order::Newest
        } else {
            seam::Order::Relevance
        }
    })
}

/// The order a search answered in. A search is not one chat and has no cursor: it says which key it
/// sorted by, so "newest" is never inferred from a relevance list (23/11: a search of old audios
/// answered them by relevance and a reader took the list for the tail of the conversation).
fn search_order_block(order: seam::Order) -> serde_json::Value {
    match order {
        seam::Order::Newest => serde_json::json!({
            "by": "newest",
            "key": "ts",
            "direction": "newest_first",
        }),
        seam::Order::Relevance => serde_json::json!({
            "by": "relevance",
            "key": "score",
            "direction": "best_first",
            "note": "best match first: this list is NOT in date order, so an older message may be above a newer one; as_of says how new the newest match is",
        }),
    }
}

/// The addresses one chat is known by: the one asked for, and the other form when the index learned the
/// alias (`ix/al`). One chat is ONE history (23/11: `@lid` and the phone number are the same person, and
/// a read by either returns the same messages - they used to be two histories that answered
/// differently).
async fn addresses_of<S: Store>(store: &S, chat: &str) -> Result<Vec<String>, String> {
    let mut out = vec![chat.to_string()];
    if let Some(other) = alias_of(store, chat).await? {
        if other != chat && !out.contains(&other) {
            out.push(other);
        }
    }
    Ok(out)
}

/// The newest record the index holds for one address: that address's `as_of`.
async fn newest_of<S: Store>(store: &S, chat: &str) -> Result<i64, String> {
    let prefix = format!("{PREFIX}m/{chat}/");
    for (key, value) in store.scan(prefix.as_bytes(), None, 8).await? {
        let Some(candidate) = parse_candidate(&key) else { continue };
        // A reaction is not a message of the thread: it is folded onto its target.
        if serde_json::from_slice::<Record>(&value).map(|record| record.kind == "reaction").unwrap_or(false) {
            continue;
        }
        if let Ok(inv) = u64::from_str_radix(&candidate.inv, 16) {
            return Ok((u64::MAX - inv) as i64);
        }
    }
    Ok(0)
}

/// One address's newest records after the cursor, newest first, for a merged thread read.
struct AddressPage {
    records: Vec<(String, Record)>,
    more: bool,
}

async fn address_page<S: Store>(store: &S, chat: &str, before: Option<&str>, want: usize) -> Result<AddressPage, String> {
    let mut cursor = match before {
        Some(before) => Some(before_cursor(store, chat, before).await?),
        None => None,
    };
    let prefix = format!("{PREFIX}m/{chat}/");
    let mut records: Vec<(String, Record)> = Vec::new();
    let mut more = false;
    loop {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            break;
        }
        cursor = page.last().map(|(key, _)| key.clone());
        let short = page.len() < PAGE;
        for (key, value) in page {
            let Some(candidate) = parse_candidate(&key) else { continue };
            let Ok(record) = serde_json::from_slice::<Record>(&value) else { continue };
            // A reaction is folded onto its target, never a bubble of its own in a thread read.
            if record.kind == "reaction" {
                continue;
            }
            if records.len() >= want {
                more = true;
                break;
            }
            records.push((candidate.inv, record));
        }
        if more || short {
            break;
        }
    }
    Ok(AddressPage { records, more })
}

async fn load_any<S: Store>(store: &S, addresses: &[String], id: &str) -> Result<Option<Record>, String> {
    for address in addresses {
        if let Some(record) = load(store, address, id).await? {
            return Ok(Some(record));
        }
    }
    Ok(None)
}

async fn quoted_snippet_any<S: Store>(store: &S, addresses: &[String], record: &Record) -> Result<Option<String>, String> {
    if record.quoted.is_empty() {
        return Ok(None);
    }
    Ok(load_any(store, addresses, &record.quoted).await?.map(|quoted| quoted.snippet(seam::MAX_TEXT_CHARS)))
}

async fn fold_reactions_any<S: Store>(store: &S, addresses: &[String], record: &Record) -> Result<Vec<serde_json::Value>, String> {
    let rows = fold_reactions(store, &record.chat, &record.id).await?;
    if !rows.is_empty() {
        return Ok(rows);
    }
    for address in addresses {
        if address != &record.chat {
            let rows = fold_reactions(store, address, &record.id).await?;
            if !rows.is_empty() {
                return Ok(rows);
            }
        }
    }
    Ok(Vec::new())
}

/// `whatsapp_read`: one thread, newest first, reactions folded onto the messages they answer.
///
/// The chat is an exact JID **or** a name: a name is resolved through the same ranking
/// `whatsapp_contacts` uses, and an ambiguous one answers with the candidates instead of reading
/// whichever chat sorted first (2026-11-11: a model asked to write to "Laura" had no way to find out
/// which Laura the operator meant, and guessed a number).
///
/// The answer is a header plus a page of messages: `chat` (name, type, participants, unread), the
/// messages in [`crate::view::message`]'s shape, and `next_before` as the cursor for the older page.
///
/// Since 23/11 it also says how fresh it is, in the answer itself: `as_of` (the time of the newest
/// message the index holds for this chat), `index` (`state`, `pending`, `lag_ms`), `order` (the key the
/// page is sorted by, so two answers can be compared), `pending` (ids the component has accepted and not
/// written yet - a message just sent is here, never silently missing), and `as_of_regressed` when this
/// answer is older than one this process already gave for the same chat (a retention pass or a restored
/// month), which is the only honest reason a read may go backwards.
pub async fn read<S: Store>(store: &S, request: &seam::Verified) -> Result<serde_json::Value, String> {
    read_paced(store, request, &Pace::default()).await
}

/// The same read, told how caught up the writer is (`Pace`).
pub async fn read_paced<S: Store>(store: &S, request: &seam::Verified, pace: &Pace) -> Result<serde_json::Value, String> {
    let mut resolved: serde_json::Value = serde_json::Value::Null;
    let chat = match (&request.chat, &request.chat_name) {
        (Some(chat), _) => chat.clone(),
        (None, Some(name)) => match resolve_chat(store, name).await? {
            Resolved::One(chat, score, matched, _source) => {
                resolved = serde_json::json!({
                    "from": name, "to": chat, "matched": matched,
                    "confidence": match score { 3 => "exact", 2 => "prefix", _ => "partial" },
                });
                chat
            }
            Resolved::Many(candidates) => {
                let mut answer = seam::refusal(
                    seam::Op::Read,
                    "chat_ambiguous",
                    "more than one chat carries that name; read one of the candidates by its exact JID",
                );
                answer["q"] = serde_json::Value::String(name.clone());
                answer["candidates"] = serde_json::Value::Array(candidates);
                return Ok(answer);
            }
            Resolved::None => {
                let mut answer = seam::refusal(
                    seam::Op::Read,
                    "chat_not_found",
                    "no chat in this index carries that name; ask whatsapp_contacts for what it knows",
                );
                answer["q"] = serde_json::Value::String(name.clone());
                return Ok(answer);
            }
        },
        (None, None) => {
            return Ok(seam::refusal(seam::Op::Read, "chat_required", "read needs the exact chat JID, or a name to resolve"))
        }
    };
    // One chat is one history under every address it is known by (the alias row), so a read by the
    // `@lid` and a read by the phone number answer with the same messages.
    let addresses = addresses_of(store, &chat).await?;
    let limit = request.limit as usize;
    let mut merged: Vec<(String, Record)> = Vec::new();
    let mut has_more = false;
    for address in &addresses {
        let page = address_page(store, address, request.before.as_deref(), limit).await?;
        has_more = has_more || page.more;
        merged.extend(page.records);
    }
    // Newest first by key (`inv` is inverted time), then by id, so one address's page and the other's
    // interleave exactly as one ordered history.
    merged.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.id.cmp(&b.1.id)));
    let mut seen_ids: HashSet<String> = HashSet::new();
    merged.retain(|(_, record)| seen_ids.insert(record.id.clone()));
    if merged.len() > limit {
        merged.truncate(limit);
        has_more = true;
    }
    let mut messages: Vec<serde_json::Value> = Vec::with_capacity(merged.len());
    for (_, record) in &merged {
        let quote = quoted_snippet_any(store, &addresses, record).await?;
        let mut message = crate::view::message(record, quote.as_deref(), request.full);
        let folded = fold_reactions_any(store, &addresses, record).await?;
        if !folded.is_empty() {
            message["reactions"] = serde_json::Value::Array(folded);
        }
        messages.push(message);
    }
    let next_before = messages.last().and_then(|message| message["id"].as_str()).map(str::to_string);
    // `as_of` is the time of the newest message the index holds for this chat, from every address it is
    // known by: the one number a caller can compare with the previous answer.
    let mut as_of = 0i64;
    for address in &addresses {
        as_of = as_of.max(newest_of(store, address).await?);
    }
    // A message the component accepted and has not written yet: named, never silently missing. The
    // list is the caller's own writes in the common case (a send answers as soon as the wire took it),
    // and an id the index DOES hold is not pending any more.
    let mut pending: Vec<serde_json::Value> = Vec::new();
    for (waiting_chat, id) in &pace.pending {
        // Only this thread's records: a pending id of another chat is that chat's business.
        if !addresses.iter().any(|address| address == waiting_chat) {
            continue;
        }
        if load_any(store, &addresses, id).await?.is_none() {
            pending.push(serde_json::Value::String(id.clone()));
        }
    }
    let written = pace.pending.len().saturating_sub(pending.len());
    let counted = Pace {
        pending: Vec::new(),
        pending_total: pace.pending_total.saturating_sub(written),
        newest_seen: pace.newest_seen,
        catching_up: pace.catching_up,
        // Whoever was behind is still behind: a read that answered a page did not write anybody's record.
        behind: pace.behind.clone(),
    };
    // The header: which chat this is, in words. A card is what the index observed; an index written
    // before the card existed answers with the address and says so.
    let card = card_of(store, &chat).await?;
    let (name, source, group) = match &card {
        Some(card) => (card.best_name().0.to_string(), card.best_name().1, card.group),
        None => (String::new(), "jid", chat.ends_with("@g.us")),
    };
    let participants: Vec<serde_json::Value> = match &card {
        Some(card) if group => card
            .names
            .iter()
            .take(seam::MAX_LISTED)
            .map(|entry| serde_json::json!({ "name": entry.name, "jid": if entry.sender { chat.as_str() } else { "" }, "messages": entry.rows }))
            .collect(),
        _ => Vec::new(),
    };
    let header = crate::view::chat_header(&chat, group, &name, source, participants, messages.len() as u32);
    let regressed = observe_as_of(&chat, as_of).map(|(was, now)| {
        serde_json::json!({
            "was_ms": was,
            "was_iso": crate::view::iso(was),
            "now_ms": now,
            "now_iso": crate::view::iso(now),
            "reason": "the index holds no message as new as the one this chat last answered with: a retention pass or a restored month took records out of it, and nothing newer is being hidden",
        })
    });
    let mut answer = seam::answer(
        seam::Op::Read,
        serde_json::json!({
            "chat": chat,
            "header": header,
            "resolved": resolved,
            "messages": messages,
            "count": messages.len(),
            "has_more": has_more,
            "next_before": next_before,
            "limit": request.limit,
            "as_of": if as_of > 0 { serde_json::Value::from(as_of) } else { serde_json::Value::Null },
            "as_of_iso": if as_of > 0 { serde_json::Value::String(crate::view::iso(as_of)) } else { serde_json::Value::Null },
            "as_of_local": if as_of > 0 { serde_json::Value::String(crate::view::local(as_of)) } else { serde_json::Value::Null },
            "order": order_block(),
            // The ids that turned out to be indexed already are not waiting any more: the count says
            // what is still behind the wire, not what this answer happened to list.
            "index": index_state(&counted, as_of),
        }),
    );
    if addresses.len() > 1 {
        // The other address this chat is known by, said out loud: a caller that passes the phone number
        // and a caller that passes the `@lid` are reading the same messages.
        answer["addresses"] = serde_json::Value::Array(addresses.iter().map(|address| serde_json::Value::String(address.clone())).collect());
        // ...and WHICH form was resolved, in words, so nobody tests the alias by hand (23/11: an agent
        // read the same chat under both forms and the group to find out whether the alias was why
        // nothing was new).
        let form = |jid: &str| if jid.ends_with("@lid") { "lid" } else { "phone" };
        answer["resolved_form"] = serde_json::Value::String(format!("{} -> {}", form(&addresses[0]), form(&addresses[1])));
        answer["resolved_note"] = serde_json::Value::String(format!(
            "asked by {}; the same person is also known by {} here, and this answer holds both",
            form(&addresses[0]),
            form(&addresses[1])
        ));
    }
    if !pending.is_empty() {
        // The field alone (the ids), because the tool's own description says what to do about it
        // (Fable, 24/11: a healthy answer carries the fields alone, and a note only where the field
        // would be misread).
        answer["pending"] = serde_json::Value::Array(pending);
    }
    if let Some(regressed) = regressed {
        answer["as_of_regressed"] = regressed;
    }
    // Over the cap is clamped and said, here as in search and contacts.
    seam::say_limit(&mut answer, request);
    Ok(answer)
}

/// `whatsapp_message`: one exact message by `(chat, id)`, with its full stored text.
///
/// The read path answers snippets (280 characters) because that is what a model reading a thread
/// needs; an exact reply source and the echo of a sent message are compared against the bytes the
/// index stored, so this op returns the record itself, bounded by the record's own text bound. A
/// missing id is a refusal, never an empty message: "not indexed" is not "the message says nothing".
pub async fn message<S: Store>(store: &S, request: &seam::Verified) -> Result<serde_json::Value, String> {
    let (Some(chat), Some(id)) = (&request.chat, &request.id) else {
        return Ok(seam::refusal(seam::Op::Message, "chat_and_id_required", "one message: pass chat and id"));
    };
    let chat = chat.clone();
    let Some(record) = load(store, &chat, id).await? else {
        return Ok(seam::refusal(seam::Op::Message, "not_found", "no message with that id in this chat"));
    };
    Ok(seam::answer(seam::Op::Message, serde_json::json!({"message": message_json(&record)})))
}

/// One record as the exact-message answer carries it: the fields a caller compares, with the full
/// stored text and no snippet.
fn message_json(record: &Record) -> serde_json::Value {
    let mut message = serde_json::json!({
        "chat": record.chat,
        "id": record.id,
        "ts": record.ts,
        "sender": record.sender,
        "sender_name": record.push_name,
        "kind": record.kind,
        "text": record.text,
        "own": record.own,
    });
    // The whole stored transcript and OCR text, never a snippet: this op is the one a truncated hit
    // points at (`transcript_full`/`ocr_full` in `crate::view::message`), so it has to answer with
    // all of it or the pointer is a second dead end.
    if !record.transcript.is_empty() {
        message["transcript"] = serde_json::Value::String(record.transcript.clone());
        message["transcript_chars"] = serde_json::Value::from(record.transcript.chars().count());
    }
    if !record.ocr.is_empty() {
        message["ocr"] = serde_json::Value::String(record.ocr.clone());
        message["ocr_chars"] = serde_json::Value::from(record.ocr.chars().count());
    }
    if record.edited {
        message["edited"] = serde_json::Value::Bool(true);
    }
    if record.deleted {
        message["deleted"] = serde_json::Value::Bool(true);
    }
    if !record.unsupported.is_empty() {
        message["unsupported"] = serde_json::Value::String(record.unsupported.clone());
    }
    if record.from_history() {
        message["source"] = serde_json::Value::String(record::SOURCE_HISTORY.to_string());
    }
    if record.restored {
        // An exact-message answer says where it came from, exactly as a hit and a read do
        // (`crate::view::message`, `docs/WHATSAPP-ARCHIVE.md`).
        message["restored"] = serde_json::Value::Bool(true);
        message["restored_month"] = serde_json::Value::String(seam::month::of(record.ts));
    }
    message
}

/// `whatsapp_reactions`: who reacted to one message, with which emoji.
pub async fn reactions<S: Store>(store: &S, request: &seam::Verified) -> Result<serde_json::Value, String> {
    let (Some(chat), Some(id)) = (&request.chat, &request.id) else {
        return Ok(seam::refusal(seam::Op::Reactions, "chat_and_id_required", "one message: pass chat and id"));
    };
    let chat = chat.clone();
    let rows = fold_reactions(store, &chat, id).await?;
    Ok(seam::answer(
        seam::Op::Reactions,
        serde_json::json!({
            "chat": chat,
            "id": id,
            "reactions": rows,
            "count": rows.len(),
            "by_emoji": emoji_tally(&fold_reactions_rows(store, &chat, id).await?),
        }),
    ))
}

/// `whatsapp_media`: the metadata of one message's media - never the bytes, never the media key.
pub async fn media<S: Store>(store: &S, request: &seam::Verified) -> Result<serde_json::Value, String> {
    let (Some(chat), Some(id)) = (&request.chat, &request.id) else {
        return Ok(seam::refusal(seam::Op::Media, "chat_and_id_required", "one message: pass chat and id"));
    };
    let chat = chat.clone();
    let Some(record) = load(store, &chat, id).await? else {
        return Ok(seam::refusal(seam::Op::Media, "not_indexed", "no message with that id in this chat"));
    };
    let mut answer = serde_json::json!({
        "chat": chat,
        "id": id,
        "kind": record.kind,
        "ts": record.ts,
        "sender": record.sender,
        "text": record.snippet(seam::MAX_TEXT_CHARS),
        "deleted": record.deleted,
        "unsupported": record.unsupported,
        "media": record.media.as_ref().map(media_json),
        "place": record.place.as_ref().map(|place| serde_json::json!({
            "lat": place.lat, "lng": place.lng, "name": place.name, "address": place.address, "live": place.live,
        })),
        "contacts": record.contacts.iter().map(|contact| serde_json::json!({
            "name": contact.name, "phones": contact.phones,
        })).collect::<Vec<_>>(),
        "poll": record.poll.as_ref().map(|poll| serde_json::json!({
            "name": poll.name, "options": poll.options, "selectable": poll.selectable,
        })),
    });
    answer["downloadable"] = serde_json::Value::Bool(
        record.media.as_ref().is_some_and(|media| media.downloadable) && !record.deleted && record.unsupported.is_empty(),
    );
    // What was said about this file, whole: a caller asking for a note's media to OCR or transcribe it
    // a second time can read the text this node already derived instead (2026-11-23, the same defect
    // the search snippet had: `whatsapp_media` carried no transcript at all).
    if !record.transcript.is_empty() {
        answer["transcript"] = serde_json::Value::String(record.transcript.clone());
        answer["transcript_chars"] = serde_json::Value::from(record.transcript.chars().count());
    }
    if !record.ocr.is_empty() {
        answer["ocr"] = serde_json::Value::String(record.ocr.clone());
        answer["ocr_chars"] = serde_json::Value::from(record.ocr.chars().count());
    }
    Ok(seam::answer(seam::Op::Media, answer))
}

/// What one `whatsapp_download` needs from the index before a byte is fetched: which chat and message,
/// their media, and the plaintext bound this node will decrypt.
#[derive(Clone, Debug, PartialEq)]
pub struct DownloadTarget {
    pub chat: String,
    pub id: String,
    pub media: record::Media,
    /// The effective bound: the caller's `max_bytes`, capped by the node's own configuration.
    pub limit: u64,
}

/// The index half of `whatsapp_download`.
pub enum DownloadPlan {
    /// Fetch this: the record, its media and the bound.
    Fetch(Box<DownloadTarget>),
    /// Answered: a reason the caller can act on (never indexed, no media, revoked, too large).
    Refused(serde_json::Value),
}

/// The query half of `whatsapp_download`: everything that can be decided from the index, in the order
/// the caller reads it. The guest owns the other half (client, decryption, progress chunks), so a chat
/// this refuses is a refusal before any network work - and this half is pure, which is what lets a
/// test ask it the same question the node asks without a WhatsApp connection. A refusal is
/// `Ok(Refused(answer))`; only a store failure is `Err(reason)`, and the queue retries those.
pub async fn download_plan<S: Store>(store: &S, request: &seam::Verified, node_max: u64) -> Result<DownloadPlan, String> {
    let (Some(chat), Some(id)) = (&request.chat, &request.id) else {
        return Ok(DownloadPlan::Refused(seam::refusal(seam::Op::Download, "chat_and_id_required", "one message: pass chat and id")));
    };
    // The chat the request names, in the canonical spelling the writer stored it under: `Chat::jid` is
    // the same normalisation `chat::storable` applies on the write side (`c.us` -> `s.whatsapp.net`),
    // so a chat a caller names and a chat the index keys agree by construction.
    let chat = chat.clone();
    let id = id.clone();
    let Some(record) = load(store, &chat, &id).await? else {
        return Ok(DownloadPlan::Refused(seam::refusal(seam::Op::Download, "not_indexed", "no message with that id in this chat")));
    };
    let limit = request.max_bytes.min(node_max);
    match downloadable_media(&record, limit) {
        Ok(media) => Ok(DownloadPlan::Fetch(Box::new(DownloadTarget { chat, id, media: media.clone(), limit }))),
        Err(answer) => Ok(DownloadPlan::Refused(answer)),
    }
}

/// The same persisted-record gate for explicit download and intake. Neither proves the remote
/// bytes still exist or match the metadata.
fn downloadable_media(record: &Record, limit: u64) -> Result<&record::Media, serde_json::Value> {
    if record.deleted {
        return Err(seam::refusal(seam::Op::Download, "deleted", "the message was revoked; its media is gone"));
    }
    let Some(media) = &record.media else {
        return Err(seam::refusal(seam::Op::Download, "no_media", "this message carries no media"));
    };
    if !media.downloadable || media.view_once || !record.unsupported.is_empty() || media.direct_path.is_empty() {
        return Err(seam::refusal(
            seam::Op::Download,
            "not_downloadable",
            "this media cannot be fetched (view-once, or the keys were not kept)",
        ));
    }
    if media.size > limit {
        let mut answer = seam::refusal(seam::Op::Download, "download_too_large", "the media is larger than this node will decrypt");
        answer["size"] = serde_json::Value::from(media.size);
        answer["max_bytes"] = serde_json::Value::from(limit);
        return Err(answer);
    }
    if media.media_key.len() != 64 || !media.media_key.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(seam::refusal(seam::Op::Download, "not_downloadable", "the media key is not readable"));
    }
    Ok(media)
}

/// The reactions folded onto one message, bounded and newest first.
async fn fold_reactions<S: Store>(store: &S, chat: &str, target: &str) -> Result<Vec<serde_json::Value>, String> {
    let rows = fold_reactions_rows(store, chat, target).await?;
    Ok(rows
        .iter()
        .take(MAX_FOLDED)
        .map(|row| serde_json::json!({"sender": row.sender, "name": row.name, "emoji": row.emoji, "ts": row.ts, "own": row.own}))
        .collect())
}

#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
#[serde(default)]
struct ReactionRow {
    sender: String,
    name: String,
    emoji: String,
    ts: i64,
    own: bool,
}

async fn fold_reactions_rows<S: Store>(store: &S, chat: &str, target: &str) -> Result<Vec<ReactionRow>, String> {
    let prefix = reaction_prefix(chat, target);
    let page = store.scan(prefix.as_bytes(), None, 64).await?;
    let mut rows: Vec<ReactionRow> = page
        .into_iter()
        .filter_map(|(_, value)| serde_json::from_slice::<ReactionRow>(&value).ok())
        .collect();
    rows.sort_by(|a, b| b.ts.cmp(&a.ts).then_with(|| a.sender.cmp(&b.sender)));
    Ok(rows)
}

fn emoji_tally(rows: &[ReactionRow]) -> serde_json::Value {
    let mut counts: std::collections::BTreeMap<String, u32> = std::collections::BTreeMap::new();
    for row in rows {
        *counts.entry(row.emoji.clone()).or_insert(0) += 1;
    }
    let mut out = serde_json::Map::new();
    for (emoji, count) in counts {
        out.insert(emoji, serde_json::Value::from(count));
    }
    serde_json::Value::Object(out)
}

/// Where a `read` starts: `<before>` is a message id in that chat, or an epoch.
async fn before_cursor<S: Store>(store: &S, chat: &str, before: &str) -> Result<Vec<u8>, String> {
    let ts = match before.parse::<i64>() {
        Ok(value) => record_of_epoch(value),
        Err(_) => match load(store, chat, before).await? {
            Some(record) => record_of_epoch(record.ts),
            // An id this chat never had: the cursor is the newest message, which is an honest empty
            // answer instead of "everything".
            None => {
                // An id this chat never had: start after everything, which is an honest empty answer
                // instead of "everything".
                let mut cursor = format!("{PREFIX}m/{chat}/").into_bytes();
                cursor.push(0xff);
                return Ok(cursor);
            }
        },
    };
    // A cursor is exclusive on the whole key, so it has to sort *after* `<inv>/<id>` and before
    // `<inv+1>/…`: a raw 0xFF byte is greater than any byte an id can contain.
    let mut cursor = format!("{PREFIX}m/{chat}/{}/", inv(ts)).into_bytes();
    cursor.push(0xff);
    Ok(cursor)
}

fn record_of_epoch(value: i64) -> i64 {
    if value.abs() < 100_000_000_000 {
        value.saturating_mul(1000)
    } else {
        value
    }
}

/// Does this record pass the filters that are not the free text?
fn matches(record: &Record, request: &seam::Verified) -> bool {
    if let Some(chat) = &request.chat {
        if record.chat != *chat {
            return false;
        }
    }
    if let Some(kind) = &request.kind {
        if &record.kind != kind {
            return false;
        }
    }
    if let Some(from) = &request.from {
        if !same_user(&record.sender, from) && !same_user(&record.sender_alt, from) {
            return false;
        }
    }
    if let Some(since) = request.since {
        if record.ts < since {
            return false;
        }
    }
    if let Some(until) = request.until {
        if record.ts > until {
            return false;
        }
    }
    true
}

/// Two JIDs of the same person: same user part and same server, ignoring a device or an alias form.
fn same_user(a: &str, b: &str) -> bool {
    let bare = |jid: &str| {
        let (user, server) = jid.split_once('@')?;
        Some(format!("{}@{server}", user.split(':').next()?))
    };
    match (bare(a), bare(b)) {
        (Some(a), Some(b)) => a == b,
        _ => false,
    }
}

/// How good a hit is. The intersection already says every token matched; this ranks *how*: an exact
/// phrase beats scattered words, a filename or a transcript hit is called out, and a newer message
/// wins a tie (the caller is usually asking about something recent).
fn score(record: &Record, tokens: &[String], q: Option<&str>) -> i64 {
    let mut score = 0i64;
    let hay = record::fold(&record.searchable());
    // "The message said this" beats "a file is named this": the phrase bonus is about the words the
    // sender wrote (or that a transcript/OCR pass recovered), never about a filename.
    let words = record::fold(&format!("{} {} {}", record.text, record.transcript, record.ocr));
    if let Some(q) = q {
        let needle = record::fold(q);
        let needle = needle.trim();
        if !needle.is_empty() && words.contains(needle) {
            score += 60;
        }
    }
    if !tokens.is_empty() {
        let present = tokens.iter().filter(|token| hay.contains(token.as_str())).count();
        score += 40 * present as i64 / tokens.len() as i64;
    }
    if let Some(media) = &record.media {
        let name = record::fold(&media.filename);
        if !name.is_empty() && tokens.iter().any(|token| name.contains(token.as_str())) {
            score += 15;
        }
    }
    if !record.transcript.is_empty() || !record.ocr.is_empty() {
        let text = record::fold(&format!("{} {}", record.transcript, record.ocr));
        if tokens.iter().any(|token| text.contains(token.as_str())) {
            score += 15;
        }
    }
    // A message the sender deleted is still a fact, but it is never the best answer to a text search.
    if record.deleted {
        score -= 50;
    }
    score
}

/// The answer's shape for one record: enough to recognise the message, never the whole of it.
///
/// It is [`crate::view::message`] - the same object a thread read carries, so a hit and a bubble cannot
/// describe one message two ways - plus the two things only a search knows: the score, and the name of
/// the chat it was found in (a hit that says `5519…@s.whatsapp.net` makes a reader ask who that is).
fn hit_json(record: &Record, score: i64, chat_name: &str, chat_newest_ts: i64) -> serde_json::Value {
    let mut hit = crate::view::message(record, None, false);
    hit["own"] = serde_json::Value::Bool(record.own);
    if !chat_name.is_empty() {
        hit["chat_name"] = serde_json::Value::String(chat_name.to_string());
    }
    // The newest time the INDEX holds for this hit's chat (not the hit's own `at`): a page from three
    // chats is only readable when each says how current its chat is, which is what a reader comparing
    // "what did they say recently" vs "when did I last hear from them" needs.
    if chat_newest_ts > 0 {
        hit["chat_newest_ts"] = serde_json::Value::from(chat_newest_ts);
    }
    if score != 0 {
        hit["score"] = serde_json::Value::from(score);
    }
    // The keys the earlier shape carried and a reader may still hold.
    if !record.quoted.is_empty() {
        hit["quoted"] = serde_json::Value::String(record.quoted.clone());
    }
    if let Some(media) = &record.media {
        // A hit keeps the plaintext hash a caller quotes to a download; the view is metadata only.
        let mut meta = media_json(media);
        meta["name"] = serde_json::Value::String(media.filename.clone());
        meta["caption"] = serde_json::Value::String(record.text.clone());
        hit["media"] = meta;
    }
    // The transcript and the OCR text come from `crate::view::message` now, with the flags that say a
    // snippet is a snippet and the call that returns the rest - one shape for a hit and a read.
    hit
}

/// The media metadata an answer carries: no media key, no direct path (they are how the component
/// decrypts, not something a model needs to see).
fn media_json(media: &record::Media) -> serde_json::Value {
    let mut out = serde_json::json!({
        "kind": media.kind,
        "mime": media.mime,
        "filename": media.filename,
        "size": media.size,
        "sha256": media.sha256,
        "downloadable": media.downloadable,
    });
    if media.duration_s > 0 {
        out["duration_s"] = serde_json::Value::from(media.duration_s);
    }
    if media.pages > 0 {
        out["pages"] = serde_json::Value::from(media.pages);
    }
    if media.width > 0 || media.height > 0 {
        out["width"] = serde_json::Value::from(media.width);
        out["height"] = serde_json::Value::from(media.height);
    }
    if media.animated {
        out["animated"] = serde_json::Value::Bool(true);
    }
    if media.view_once {
        out["view_once"] = serde_json::Value::Bool(true);
    }
    out
}

// ---- retention -----------------------------------------------------------------------------------

/// How long the index keeps a message, in days, and the floor it may be shrunk to under storage
/// pressure.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Retention {
    pub days: u32,
}

impl Retention {
    pub fn new(days: u32) -> Retention {
        // Below a day the index answers "what did they just say" and nothing else; above ten years it
        // is a backup nobody asked for. Both ends are clamps, not refusals: a config typo must not stop
        // the index from running.
        Retention { days: days.clamp(1, 3650) }
    }

    pub fn cutoff(&self, now_ms: i64) -> i64 {
        now_ms - i64::from(self.days) * 86_400_000
    }
}

/// What one prune pass did. `more` means "there is more stale work": the caller runs another pass.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Pruned {
    pub records: usize,
    pub more: bool,
    /// How many archived months the pass walked past without deleting anything in them: a month loaded
    /// back from its archive is read-only here, and its records are older than the window by
    /// construction (`docs/WHATSAPP-ARCHIVE.md`).
    pub restored_months: usize,
}

/// Delete records older than the retention window, oldest first, at most `budget` of them.
///
/// Walking `ix/all` (age order) means the pass stops at the first record inside the window, so it costs
/// what it deletes and not what the index holds. It is incremental on purpose: a phone that wakes up
/// after a month away must not spend a minute deleting in one tick.
pub async fn prune<S: Store>(store: &S, now_ms: i64, retention: Retention, budget: usize) -> Result<Pruned, String> {
    let cutoff = retention.cutoff(now_ms);
    let mut pruned = Pruned::default();
    let mut cursor: Option<Vec<u8>> = None;
    let prefix = format!("{PREFIX}all/");
    // The months loaded back from an archive, as ranges. A restored month is older than the window by
    // construction, so it sits exactly where this pass deletes; skipping its range is what keeps a
    // restore from being undone by the next tick, and it costs one scan of `ix/arc/` per pass instead
    // of one read per restored record.
    let restored = restored_ranges(store).await?;
    'walk: loop {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            return Ok(pruned);
        }
        cursor = page.last().map(|(key, _)| key.clone());
        let short = page.len() < PAGE;
        for (key, _) in page {
            let text = String::from_utf8_lossy(&key).into_owned();
            let rest = text.strip_prefix(&prefix).unwrap_or_default();
            let parts: Vec<&str> = rest.split('/').collect();
            if parts.len() != 3 {
                continue;
            }
            let Some(ts) = from_age(parts[0]) else { continue };
            if let Some(end) = restored.iter().find(|(start, end)| ts >= *start && ts < *end).map(|(_, end)| *end) {
                // Everything left in this range belongs to an archived month: nothing here is this
                // pass's to delete. Continue after the range instead of reading it page by page.
                pruned.restored_months += 1;
                cursor = Some(jump_key(end));
                continue 'walk;
            }
            if ts >= cutoff {
                // Everything after this key is newer still: the window is intact from here on.
                return Ok(pruned);
            }
            if pruned.records >= budget {
                pruned.more = true;
                return Ok(pruned);
            }
            let (chat, id) = (parts[1], parts[2]);
            if let Some(record) = load(store, chat, id).await? {
                remove(store, &record).await?;
                for (key, _) in store.scan(reaction_prefix(chat, id).as_bytes(), None, 64).await? {
                    store.del(&key).await?;
                }
            }
            // The age key goes last: a crash between the two leaves a record without its age entry,
            // which is a leak the next `repair` finds, never a record deleted twice.
            store.del(key.as_slice()).await?;
            pruned.records += 1;
        }
        if short {
            return Ok(pruned);
        }
        if pruned.records >= budget {
            pruned.more = true;
            return Ok(pruned);
        }
    }
}

/// Rebuild what a crash can leave out of step: an age key whose record is gone, a record with no age
/// key, and a token/sender/kind key whose record vanished. Bounded by `budget` entries per call.
pub async fn repair<S: Store>(store: &S, budget: usize) -> Result<usize, String> {
    let mut fixed = 0usize;
    // Records with no age key still belong to the thread. `ix/m` is the record store, so walking it
    // finds them; the pass is bounded and resumes next call (it always starts at the newest, which is
    // the cheapest place to be wrong).
    let mut cursor: Option<Vec<u8>> = None;
    let prefix = format!("{PREFIX}m/");
    while fixed < budget {
        let page = store.scan(prefix.as_bytes(), cursor.clone(), PAGE).await?;
        if page.is_empty() {
            break;
        }
        cursor = page.last().map(|(key, _)| key.clone());
        let short = page.len() < PAGE;
        for (_, value) in page {
            let Ok(record) = serde_json::from_slice::<Record>(&value) else { continue };
            let age_key = key_age(record.ts, &record.chat, &record.id);
            if store.get(age_key.as_bytes()).await?.is_none() {
                store.set(age_key.as_bytes(), source_word(&record).as_bytes()).await?;
                fixed += 1;
                if fixed >= budget {
                    break;
                }
            }
        }
        if short {
            break;
        }
    }
    Ok(fixed)
}

/// The tokens of one text, as this module indexes them (the tests use it to assert the token keys).
pub fn tokens_of(text: &str) -> BTreeSet<String> {
    record::tokenize(text).into_iter().take(MAX_TOKENS).collect()
}

#[cfg(test)]
mod op_contract {
    use super::{seam, OPS};

    /// The component answers every question the seam can carry - no more, no fewer.
    ///
    /// This is the contract between the node that enqueues a query and the component that settles it,
    /// asserted from the component's side on purpose: the host has its own half
    /// (`rust/wa-capabilities/src/whatsapp_query.rs`, every `seam::Op` has a `host.whatsapp_<op>`), and
    /// a disagreement between the two is what dead-letters a job the caller expected an answer to
    /// (measured 13/11: `contacts` on the account node answered `bad_op`, retried, and dead-lettered).
    #[test]
    fn the_component_answers_every_op_the_seam_defines() {
        assert_eq!(OPS, seam::Op::ALL, "the worker's op list and the seam's differ");
        for op in seam::Op::ALL {
            assert!(OPS.contains(&op), "this component does not answer {op:?}");
            assert_eq!(seam::Op::parse(op.as_str()), Some(op), "{op:?} does not round-trip from its own name");
            assert_eq!(seam::Op::parse_tool(op.tool()), Some(op), "{op:?} does not round-trip from its tool name");
        }
    }

    /// The `bad_op` sentence names every op, so a refusal quotes the rule it enforces.
    ///
    /// Measured 13/11: it still read "search, read, message, reactions, media, download or backfill" a
    /// day after `contacts` landed, so the refusal that named the caller's mistake left out the op the
    /// caller had just used.
    #[test]
    fn the_bad_op_refusal_lists_every_op() {
        let refusal = seam::Request { op: "contacts_v2".into(), ..seam::Request::default() }
            .validate()
            .expect_err("an unknown op is refused");
        assert_eq!(refusal.code, "bad_op");
        for op in seam::Op::ALL {
            assert!(
                refusal.detail.contains(op.as_str()),
                "the refusal names no {op:?}: {}",
                refusal.detail
            );
        }
    }
}

#[cfg(test)]
mod tests;
