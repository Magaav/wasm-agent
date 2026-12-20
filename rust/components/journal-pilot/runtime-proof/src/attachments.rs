//! Unshipped Linux attachment spool. One trusted owner, private pre-created directory;
//! no production caller, no CDN credentials, and no fallback to query download storage.
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
};
use wa_whatsapp_wire::keys;

const MAX_RECEIPTS: usize = 16;
const MAX_STATE: u64 = 32 * 1024;
const MAX_RECORD: usize = 256 * 1024;
const MAX_BYTES: u64 = 1024 * 1024;
const PER_TICK: usize = 2;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ticket {
    chat: String,
    id: String,
    ts: i64,
    sha256: String,
    size: u64,
}

// Projection of wa-whatsapp Record/Media, never serialize paths or media keys into the spool.
#[derive(Deserialize)]
struct Indexed {
    chat: String,
    id: String,
    ts: i64,
    kind: String,
    deleted: bool,
    restored: bool,
    unsupported: String,
    media: Option<Media>,
}
#[derive(Deserialize)]
struct Media {
    kind: String,
    size: u64,
    sha256: String,
    downloadable: bool,
    view_once: bool,
}

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid attachment evidence")
}
fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn segment(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"@._-".contains(&b))
}
impl Ticket {
    fn valid(&self) -> bool {
        segment(&self.chat)
            && segment(&self.id)
            && self.ts > 0
            && (1..=MAX_BYTES).contains(&self.size)
            && self.sha256.len() == 64
            && self
                .sha256
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }
    fn matches(&self, bytes: &[u8]) -> bool {
        bytes.len() as u64 == self.size && digest(bytes) == self.sha256
    }
}

/// Read the real id pointer and message key, as the guest's indexed lookup does. The
/// caller supplies a bounded read adapter to the index; absence is not storage failure.
fn eligible(index: &Index<'_>, chat: &str, id: &str) -> io::Result<Option<Ticket>> {
    if !segment(chat) || !segment(id) {
        return Ok(None);
    }
    let Some(pointer) = index(&keys::id(chat, id))? else {
        return Ok(None);
    };
    let pointer = std::str::from_utf8(&pointer).map_err(|_| invalid())?;
    if pointer.len() != 16 {
        return Err(invalid());
    }
    let ts = i64::try_from(u64::MAX - u64::from_str_radix(pointer, 16).map_err(|_| invalid())?)
        .map_err(|_| invalid())?;
    let Some(raw) = index(&keys::message(chat, ts, id))? else {
        return Err(invalid());
    };
    if raw.len() > MAX_RECORD {
        return Err(invalid());
    }
    let row: Indexed = serde_json::from_slice(&raw).map_err(|_| invalid())?;
    if (row.chat.as_str(), row.id.as_str(), row.ts) != (chat, id, ts) {
        return Err(invalid());
    }
    let Some(media) = row.media else {
        return Ok(None);
    };
    if row.deleted
        || row.restored
        || !row.unsupported.is_empty()
        || media.view_once
        || !media.downloadable
        || !matches!(
            media.kind.as_str(),
            "image" | "video" | "audio" | "voice" | "document" | "sticker"
        )
        || (media.kind != row.kind && !(row.kind == "audio" && media.kind == "voice"))
    {
        return Ok(None);
    }
    let ticket = Ticket {
        chat: row.chat,
        id: row.id,
        ts,
        size: media.size,
        sha256: media.sha256,
    };
    Ok(ticket.valid().then_some(ticket))
}

pub type Index<'a> = dyn Fn(&str) -> io::Result<Option<Vec<u8>>> + 'a;
#[derive(Serialize, Deserialize)]
struct Entry {
    ticket: Ticket,
    ready: bool,
}
#[derive(Default, Serialize, Deserialize)]
struct Snapshot {
    next: usize,
    entries: Vec<Entry>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Attempt {
    Ready(u64),
    StorageStalled(u64),
    SourceUnavailable(u64),
}

pub struct Queue {
    dir: PathBuf,
}

pub fn publish(dir: &Path, stage: &str, name: &str, bytes: &[u8]) -> io::Result<()> {
    let mut file = fs::File::create(dir.join(stage))?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(dir.join(stage), dir.join(name))?;
    fs::File::open(dir)?.sync_all()
}

impl Queue {
    pub fn new(dir: PathBuf) -> Self {
        Self { dir }
    }
    fn load(&self) -> io::Result<Snapshot> {
        // If an earlier directory sync failed after rename, confirm it now or refuse.
        fs::File::open(&self.dir)?.sync_all()?;
        let f = match fs::File::open(self.dir.join("queue-v1")) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Snapshot::default()),
            Err(e) => return Err(e),
        };
        let mut bytes = Vec::new();
        f.take(MAX_STATE + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > MAX_STATE {
            return Err(invalid());
        }
        let snap: Snapshot = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
        if snap.entries.len() > MAX_RECEIPTS
            || snap.next >= snap.entries.len().max(1)
            || snap.entries.iter().any(|e| !e.ticket.valid())
        {
            return Err(invalid());
        }
        Ok(snap)
    }
    fn save(&self, snap: &Snapshot) -> io::Result<()> {
        publish(
            &self.dir,
            "queue-stage",
            "queue-v1",
            &serde_json::to_vec(snap)?,
        )
    }
    fn blob(id: u64) -> String {
        format!("receipt-{id}.blob")
    }
    pub fn enqueue(&self, index: &Index<'_>, chat: &str, id: &str) -> io::Result<Option<u64>> {
        let Some(ticket) = eligible(index, chat, id)? else {
            return Ok(None);
        };
        let mut snap = self.load()?;
        if let Some(i) = snap.entries.iter().position(|e| e.ticket == ticket) {
            return Ok(Some(i as u64 + 1));
        }
        if snap.entries.len() == MAX_RECEIPTS {
            return Err(io::Error::other("attachment queue full"));
        }
        snap.entries.push(Entry {
            ticket,
            ready: false,
        });
        self.save(&snap)?;
        Ok(Some(snap.entries.len() as u64))
    }
    pub fn tick(
        &self,
        index: &Index<'_>,
        fetch: impl Fn(&Ticket) -> io::Result<Vec<u8>>,
    ) -> io::Result<Vec<Attempt>> {
        let mut snap = self.load()?;
        let mut out = Vec::new();
        for _ in 0..snap.entries.len() {
            let i = snap.next;
            snap.next = (i + 1) % snap.entries.len();
            let entry = &mut snap.entries[i];
            if entry.ready {
                continue;
            }
            let id = i as u64 + 1;
            let t = &entry.ticket;
            if eligible(index, &t.chat, &t.id)?.as_ref() != Some(t) {
                out.push(Attempt::SourceUnavailable(id));
            } else {
                match fetch(t) {
                    Ok(bytes) if t.matches(&bytes) => {
                        if publish(&self.dir, "blob-stage", &Self::blob(id), &bytes).is_ok() {
                            entry.ready = true;
                            out.push(Attempt::Ready(id));
                        } else {
                            out.push(Attempt::StorageStalled(id));
                        }
                    }
                    _ => out.push(Attempt::SourceUnavailable(id)),
                }
            }
            if out.len() == PER_TICK {
                break;
            }
        }
        if !out.is_empty() {
            self.save(&snap)?;
        }
        Ok(out)
    }
    pub fn fingerprint(&self, receipt: u64) -> io::Result<[u8; 32]> {
        let snap = self.load()?;
        let entry = receipt
            .checked_sub(1)
            .and_then(|n| usize::try_from(n).ok())
            .and_then(|i| snap.entries.get(i))
            .ok_or_else(invalid)?;
        Ok(Sha256::digest(serde_json::to_vec(&entry.ticket)?).into())
    }
    /// Internal read only. A receipt number alone is not authorization; recheck the
    /// exact current index row and verify size and digest of the durable blob.
    pub fn retrieve(&self, index: &Index<'_>, receipt: u64) -> io::Result<Option<Vec<u8>>> {
        let snap = self.load()?;
        let Some(entry) = receipt
            .checked_sub(1)
            .and_then(|n| usize::try_from(n).ok())
            .and_then(|i| snap.entries.get(i))
        else {
            return Ok(None);
        };
        let t = &entry.ticket;
        if !entry.ready || eligible(index, &t.chat, &t.id)?.as_ref() != Some(t) {
            return Ok(None);
        }
        let mut bytes = Vec::new();
        fs::File::open(self.dir.join(Self::blob(receipt)))?
            .take(t.size + 1)
            .read_to_end(&mut bytes)?;
        if !t.matches(&bytes) {
            return Err(invalid());
        }
        Ok(Some(bytes))
    }
}
