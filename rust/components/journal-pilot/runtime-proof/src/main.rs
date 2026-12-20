//! Single-writer, local Linux proof host. Not registered in the live runtime.
use std::{
    fs,
    io::{self, Read, Write},
    path::PathBuf,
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
}

impl Host for State {
    fn load(&mut self) -> Result<IncidentState, Failure> {
        let file = match fs::File::open(self.dir.join("incident-v1")) {
            Ok(file) => file,
            Err(e) if e.kind() == io::ErrorKind::NotFound && self.dir.is_dir() => {
                return Ok(IncidentState {
                    revision: 0,
                    occurrences: 0,
                });
            }
            Err(_) => return Err(Failure::Unavailable),
        };
        let mut bytes = Vec::new();
        file.take(17)
            .read_to_end(&mut bytes)
            .map_err(|_| Failure::Unavailable)?;
        if bytes.len() != 16 {
            return Err(Failure::Unavailable);
        }
        let revision = u64::from_le_bytes(bytes[..8].try_into().unwrap());
        let occurrences = u64::from_le_bytes(bytes[8..].try_into().unwrap());
        if revision == 0 || occurrences > revision {
            return Err(Failure::Unavailable);
        }
        Ok(IncidentState {
            revision,
            occurrences,
        })
    }

    fn reporter_authorized(&mut self) -> bool {
        self.approved_reporter
    }

    fn recovery_verified(&mut self, revision: u64) -> bool {
        self.approved_reporter && self.verified_revision == Some(revision)
    }

    fn commit(&mut self, previous: u64, next: IncidentState) -> Result<(), Failure> {
        if !self.reporter_authorized() {
            return Err(Failure::Denied);
        }
        let old = self.load()?;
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
        let stage = self.dir.join("incident-stage");
        let mut file = fs::File::create(&stage).map_err(|_| Failure::Unavailable)?;
        let mut persist = || -> io::Result<()> {
            file.write_all(&next.revision.to_le_bytes())?;
            file.write_all(&next.occurrences.to_le_bytes())?;
            file.sync_all()?;
            fs::rename(&stage, self.dir.join("incident-v1"))?;
            fs::File::open(&self.dir)?.sync_all()
        };
        persist().map_err(|_| Failure::Unavailable)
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
    assert_eq!(fs::read_dir(&dir)?.count(), 0);
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Warning)?,
        Ok(Outcome::Opened)
    ));
    // Fail a real file operation before rename. No ack and no count change.
    fs::create_dir(dir.join("incident-stage"))?;
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Error)?,
        Err(Failure::Unavailable)
    ));
    fs::remove_dir(dir.join("incident-stage"))?;
    assert!(matches!(
        report.call_media_storage_stalled(&mut store, Severity::Error)?,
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
        "Journal WASI contract passed: grants, silence, coalescing, write failure, restart, revision-bound recovery, corrupt-state refusal"
    );
    Ok(())
}
