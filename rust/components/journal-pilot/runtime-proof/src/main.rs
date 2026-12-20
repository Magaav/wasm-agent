//! Single-writer, local Linux proof host. Not registered in the live runtime.
mod attachments;

use std::{
    collections::BTreeMap,
    fs,
    io::{self, Read},
    path::PathBuf,
    rc::Rc,
};
use wasmtime::{
    Engine, Store,
    component::{Component, Linker},
};

wasmtime::component::bindgen!({path: "../wit", world: "journal"});
use exports::wa::journal::report::{Outcome, Severity};
use wa::journal::state::{Failure, Host, IncidentState};

struct State {
    dir: PathBuf,
    approved_reporter: bool,
    verified_revision: Option<u64>,
    attachment: Option<AttachmentHost>,
}

struct AttachmentHost {
    queue: attachments::Queue,
    index: Rc<BTreeMap<String, Vec<u8>>>,
    reporting: Option<u64>,
}

type Binding = (u64, [u8; 32]);
const UNBOUND: Binding = (0, [0; 32]);

impl State {
    fn persisted(&self) -> Result<(IncidentState, Binding), Failure> {
        fs::File::open(&self.dir)
            .and_then(|d| d.sync_all())
            .map_err(|_| Failure::Unavailable)?;
        let file = match fs::File::open(self.dir.join("incident-v1")) {
            Ok(file) => file,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                return Ok((
                    IncidentState {
                        revision: 0,
                        occurrences: 0,
                    },
                    UNBOUND,
                ));
            }
            Err(_) => return Err(Failure::Unavailable),
        };
        let mut bytes = Vec::new();
        file.take(57)
            .read_to_end(&mut bytes)
            .map_err(|_| Failure::Unavailable)?;
        if bytes.len() != 56 {
            return Err(Failure::Unavailable);
        }
        let revision = u64::from_le_bytes(bytes[..8].try_into().unwrap());
        let occurrences = u64::from_le_bytes(bytes[8..16].try_into().unwrap());
        let binding = (
            u64::from_le_bytes(bytes[16..24].try_into().unwrap()),
            bytes[24..].try_into().unwrap(),
        );
        if revision == 0
            || occurrences > revision
            || (binding.0 == 0 && binding != UNBOUND)
            || (binding.0 != 0) != (self.attachment.is_some() && occurrences != 0)
        {
            return Err(Failure::Unavailable);
        }
        Ok((
            IncidentState {
                revision,
                occurrences,
            },
            binding,
        ))
    }
}

impl Host for State {
    fn load(&mut self) -> Result<IncidentState, Failure> {
        self.persisted().map(|(state, _)| state)
    }

    fn reporter_authorized(&mut self) -> bool {
        self.approved_reporter
    }

    fn recovery_verified(&mut self, revision: u64) -> bool {
        if !self.approved_reporter {
            return false;
        }
        let Ok((current, binding)) = self.persisted() else {
            return false;
        };
        if current.revision != revision || current.occurrences == 0 {
            return false;
        }
        match &self.attachment {
            Some(host) => {
                host.queue
                    .fingerprint(binding.0)
                    .is_ok_and(|hash| hash == binding.1)
                    && host
                        .queue
                        .retrieve(&|k| Ok(host.index.get(k).cloned()), binding.0)
                        .is_ok_and(|bytes| bytes.is_some())
            }
            None => self.verified_revision == Some(revision),
        }
    }

    fn commit(&mut self, previous: u64, next: IncidentState) -> Result<(), Failure> {
        if !self.reporter_authorized() {
            return Err(Failure::Denied);
        }
        let (old, binding) = self.persisted()?;
        if old.revision != previous || previous.checked_add(1) != Some(next.revision) {
            return Err(Failure::Unavailable);
        }
        if next.occurrences == 0 {
            if old.occurrences == 0 || !self.recovery_verified(previous) {
                return Err(Failure::Denied);
            }
        } else if next.occurrences != old.occurrences.saturating_add(1) {
            return Err(Failure::Denied);
        }
        let binding = match (&self.attachment, next.occurrences) {
            (_, 0) | (None, _) => UNBOUND,
            (Some(host), _) => {
                let receipt = host.reporting.filter(|n| *n != 0).ok_or(Failure::Denied)?;
                let candidate = (
                    receipt,
                    host.queue
                        .fingerprint(receipt)
                        .map_err(|_| Failure::Unavailable)?,
                );
                if old.occurrences != 0 && binding != candidate {
                    return Err(Failure::Denied);
                }
                candidate
            }
        };
        let mut bytes = Vec::new();
        for n in [next.revision, next.occurrences, binding.0] {
            bytes.extend(n.to_le_bytes());
        }
        bytes.extend(binding.1);
        attachments::publish(&self.dir, "incident-stage", "incident-v1", &bytes)
            .map_err(|_| Failure::Unavailable)
    }
}

fn main() -> wasmtime::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let wasm = args.next().expect("Journal Wasm path");
    let dir = PathBuf::from(args.next().expect("fresh state directory path"));
    fs::create_dir(&dir)?;
    let engine = Engine::default();
    let component = Component::from_file(&engine, wasm)?;
    let mut linker = Linker::new(&engine);
    Journal::add_to_linker::<_, wasmtime::component::HasSelf<_>>(&mut linker, |state| state)?;
    let start = |approved_reporter| -> wasmtime::Result<_> {
        let mut store = Store::new(
            &engine,
            State {
                dir: dir.clone(),
                approved_reporter,
                verified_revision: None,
                attachment: None,
            },
        );
        let journal = Journal::instantiate(&mut store, &component, &linker)?;
        Ok((store, journal))
    };
    let (mut store, journal) = start(false)?;
    let report = journal.wa_journal_report();
    let read = journal.wa_journal_read();
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Warning)?,
        Err(Failure::Denied)
    ));
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Err(Failure::Denied)
    ));
    assert!(matches!(
        read.call_open_media_storage_stalled(&mut store)?,
        Ok(None)
    ));
    drop(store);
    let (mut store, journal) = start(true)?;
    let report = journal.wa_journal_report();
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Ok(false)
    ));
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Error)?,
        Err(Failure::Denied)
    ));
    assert_eq!(fs::read_dir(&dir)?.count(), 0);
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Warning)?,
        Ok(Outcome::Opened)
    ));
    // Fail a real file operation before rename. No ack and no count change.
    fs::create_dir(dir.join("incident-stage"))?;
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Warning)?,
        Err(Failure::Unavailable)
    ));
    fs::remove_dir(dir.join("incident-stage"))?;
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Warning)?,
        Ok(Outcome::Coalesced)
    ));
    drop(store);
    let (mut store, journal) = start(true)?;
    let report = journal.wa_journal_report();
    let read = journal.wa_journal_read();
    assert!(
        matches!(read.call_open_media_storage_stalled(&mut store)?, Ok(Some(row)) if row.occurrences == 2)
    );
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Err(Failure::Denied)
    ));
    store.data_mut().verified_revision = Some(1);
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Err(Failure::Denied)
    ));
    assert!(
        matches!(read.call_open_media_storage_stalled(&mut store)?, Ok(Some(row)) if row.occurrences == 2)
    );
    store.data_mut().verified_revision = Some(2);
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Ok(true)
    ));
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Ok(false)
    ));
    drop(store);
    let (mut store, journal) = start(true)?;
    let report = journal.wa_journal_report();
    let read = journal.wa_journal_read();
    assert!(matches!(
        read.call_open_media_storage_stalled(&mut store)?,
        Ok(None)
    ));
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Warning)?,
        Ok(Outcome::Opened)
    ));
    store.data_mut().verified_revision = Some(2);
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Err(Failure::Denied)
    ));
    fs::write(dir.join("incident-v1"), b"broken")?;
    assert!(matches!(
        read.call_open_media_storage_stalled(&mut store)?,
        Err(Failure::Unavailable)
    ));
    println!(
        "Journal WASI contract passed: grants, warning-only, silence, coalescing, write failure, restart, revision-bound recovery, corrupt-state refusal"
    );
    attachment_proof(&engine, &component, &linker, &dir)?;
    Ok(())
}

fn attachment_proof(
    engine: &Engine,
    component: &Component,
    linker: &Linker<State>,
    root: &std::path::Path,
) -> wasmtime::Result<()> {
    use attachments::{Attempt::*, Queue};
    use sha2::{Digest, Sha256};
    use wa_whatsapp_wire::keys;
    let spool = root.join("spool");
    let incident = root.join("attachment-journal");
    fs::create_dir(&spool)?;
    fs::create_dir(&incident)?;
    fs::File::open(root)?.sync_all()?;
    let payload = b"synthetic attachment";
    let chat = "synthetic@g.us";
    let mut rows = BTreeMap::new();
    for (id, view_once) in [("A", false), ("B", false), ("C", false), ("PRIVATE", true)] {
        let row = serde_json::json!({"id": id, "chat": chat, "ts": 1, "kind": "image", "deleted": false,
            "restored": false, "unsupported": "", "media": {"kind": "image", "size": payload.len(),
            "sha256": format!("{:x}", Sha256::digest(payload)), "downloadable": true, "view_once": view_once}});
        rows.insert(keys::id(chat, id), keys::inv(1).into_bytes());
        rows.insert(keys::message(chat, 1, id), serde_json::to_vec(&row)?);
    }
    let rows = Rc::new(rows);
    let index = |key: &str| Ok(rows.get(key).cloned());
    let start = || -> wasmtime::Result<_> {
        let mut store = Store::new(
            engine,
            State {
                dir: incident.clone(),
                approved_reporter: true,
                verified_revision: None,
                attachment: Some(AttachmentHost {
                    queue: Queue::new(spool.clone()),
                    index: rows.clone(),
                    reporting: None,
                }),
            },
        );
        let journal = Journal::instantiate(&mut store, component, linker)?;
        Ok((store, journal))
    };
    let q = Queue::new(spool.clone());
    assert_eq!(q.enqueue(&index, chat, "PRIVATE")?, None);
    assert_eq!(q.enqueue(&index, chat, "ABSENT")?, None);
    assert_eq!(q.enqueue(&index, chat, "A")?, Some(1));
    assert_eq!(q.enqueue(&index, chat, "B")?, Some(2));
    assert_eq!(q.enqueue(&index, chat, "C")?, Some(3));
    assert_eq!(q.enqueue(&index, chat, "A")?, Some(1));
    let (mut store, journal) = start()?;
    assert!(matches!(
        journal
            .wa_journal_read()
            .call_open_media_storage_stalled(&mut store)?,
        Ok(None)
    ));
    // A real rename refusal for only A. B has identical bytes and is not evidence for A.
    fs::create_dir(spool.join("receipt-1.blob"))?;
    let fetch = |_: &attachments::Ticket| Ok(payload.to_vec());
    let attempts = q.tick(&index, fetch)?;
    assert_eq!(attempts, [StorageStalled(1), Ready(2)]);
    let StorageStalled(stalled) = attempts[0] else {
        unreachable!()
    };
    assert_eq!(q.retrieve(&index, 3)?, None);
    store.data_mut().attachment.as_mut().unwrap().reporting = Some(stalled);
    assert!(matches!(
        journal
            .wa_journal_report()
            .call_media_storage_stalled(&mut store, Severity::Warning)?,
        Ok(Outcome::Opened)
    ));
    drop(store);
    drop(q);
    let q = Queue::new(spool.clone());
    let (mut store, journal) = start()?;
    let read = journal.wa_journal_read();
    let report = journal.wa_journal_report();
    assert!(
        matches!(read.call_open_media_storage_stalled(&mut store)?, Ok(Some(row)) if row.occurrences == 1)
    );
    assert_eq!(q.retrieve(&index, 2)?.as_deref(), Some(payload.as_slice()));
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Err(Failure::Denied)
    ));
    store.data_mut().attachment.as_mut().unwrap().reporting = Some(2);
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Warning)?,
        Err(Failure::Denied)
    ));
    assert!(
        matches!(read.call_open_media_storage_stalled(&mut store)?, Ok(Some(row)) if row.occurrences == 1)
    );
    store.data_mut().attachment.as_mut().unwrap().reporting = None;
    fs::remove_dir(spool.join("receipt-1.blob"))?;
    assert_eq!(q.tick(&index, fetch)?, [Ready(3), Ready(1)]);
    assert_eq!(q.retrieve(&index, 1)?.as_deref(), Some(payload.as_slice()));
    let blob = spool.join("receipt-1.blob");
    fs::write(&blob, vec![0; payload.len()])?;
    assert!(q.retrieve(&index, 1).is_err());
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Err(Failure::Denied)
    ));
    attachments::publish(&spool, "blob-stage", "receipt-1.blob", payload)?;
    assert!(matches!(
        report.call_resolve_media_storage_stalled(&mut store)?,
        Ok(true)
    ));
    drop(store);
    let (mut store, journal) = start()?;
    assert!(matches!(
        journal
            .wa_journal_read()
            .call_open_media_storage_stalled(&mut store)?,
        Ok(None)
    ));
    println!(
        "Attachment → Journal WASI passed: indexed eligibility, stable receipts, two attempts/tick, real rename refusal, restart replay, wrong/corrupt receipt denied, verified same-receipt resolution"
    );
    Ok(())
}
