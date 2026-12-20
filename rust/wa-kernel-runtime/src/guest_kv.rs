//! The `__wa/` guard in front of a component's own kv (`docs/STATE.md`, "One namespace, one owner,
//! one version").
//!
//! A component's `wa:kernel/kv` and the host's state machine are the *same* SQLite file: the
//! component's own keys and the host-owned meta keys (`__wa/meta/schema`, `.../component`,
//! `.../migration/journal`, ...) live in one namespace, and the meta keys are what decides which
//! migration has already run. A component that could read them could learn another build's business;
//! a component that could write `__wa/meta/schema` could skip a migration, and one that could write
//! the journal could make the next upgrade replay someone else's writes (`rust/wa-state`'s
//! `Error::Reserved`, which says exactly this).
//!
//! `rust/wa-state` already has the reference answer as a library view ([`wa_state::UserView`]): reads
//! of a meta key are not-found, writes are refused, and a scan filters them out. `docs/STATE.md`
//! names the missing half - *"the host broker must enforce the same refusal for `wa:kernel/kv`; today
//! the library enforces it, the WIT host does not yet"*. This module is that half, and it is one
//! module rather than two so the WASI 0.2 (polling) and WASI 0.3 (async) runners cannot drift:
//!
//! | call | a key under `__wa/` | any other key |
//! | --- | --- | --- |
//! | `get` | `Ok(None)` - not found, never a value | the store's answer |
//! | `set` / `delete` | `Err(`[`RESERVED`]`)` - a refusal the guest can log | the store's answer |
//! | `delete_prefix` | `Err(RESERVED)` when the prefix *is* reserved; when a prefix merely *covers* `__wa/` (`""`, `"_"`), only the guest's own keys under it are deleted and the count says how many | the store's answer |
//! | `scan` | skipped; the page is filled from further pages so a guest never sees a short page | the store's answer |
//!
//! Two deliberate asymmetries, both from `UserView`: a *read* of a meta key is not-found rather than a
//! refusal (a component probing a key it does not own learns nothing, not even "that exists"), and a
//! covering `delete_prefix` filters instead of refusing, so "wipe my namespace" stays one call that
//! cannot take the host's meta keys with it. A `delete_prefix` *aimed at* `__wa/` refuses: a no-op
//! success there would be a silent success (`AGENTS.md`).
//!
//! The host keeps full access: `state_host.rs` writes and reads the same keys through
//! `wa_state`/`wa_kv` and never comes through here. Neither does any future host-side caller - the
//! guard is a wrapper, not a change to [`crate::service_io::Kv`].

use crate::service_io::{Entry, Kv as KvStore};

/// The reserved prefix, from its one definition (`wa_state::meta::RESERVED_PREFIX`, `b"__wa/"`).
pub const RESERVED_PREFIX: &[u8] = wa_state::meta::RESERVED_PREFIX;

/// The refusal word a guest sees for a write aimed at `__wa/`. It is a stable word, like the
/// `docs/GRANT-POLICY.md` reason words, so a component log and an audit line can be searched for it.
pub const RESERVED: &str = "reserved_prefix";

/// Is this key (or prefix) inside the host-owned part of the namespace?
pub fn is_reserved(key: &[u8]) -> bool {
    wa_state::meta::is_reserved(key)
}

/// Does the set of keys under `prefix` include a host-owned key? True when one of the two is a
/// prefix of the other: `""` and `"__w"` cover `__wa/`, and `"__wa/meta"` sits inside it.
fn covers_reserved(prefix: &[u8]) -> bool {
    RESERVED_PREFIX.starts_with(prefix) || prefix.starts_with(RESERVED_PREFIX)
}

/// The same page size [`KvStore::scan`] clamps to, so the page-filling loop below asks the store for
/// exactly the page the guest asked for.
const MAX_PAGE: u32 = 10_000;

/// A component's kv as `wa:kernel/kv` is allowed to see it: the store, with the host's `__wa/` keys
/// filtered, hidden or refused. Both runners hold one of these instead of a bare [`KvStore`].
pub struct GuestKv(KvStore, Option<WhatsAppMedia>);

struct WhatsAppMedia {
    journal: Option<crate::media_journal::Adapter>,
}

impl GuestKv {
    pub fn new(inner: KvStore) -> GuestKv {
        GuestKv(inner, None)
    }

    pub(crate) fn with_media_journal(mut self, name: &str, journal: Option<crate::media_journal::Adapter>) -> Self {
        if name == "wa-whatsapp" {
            self.1 = Some(WhatsAppMedia { journal });
        }
        self
    }

    /// The store, for a host-side caller that is not a guest. Nothing in the runners uses this; it
    /// exists so a diagnostic that must count *all* keys does not have to reach around the guard.
    pub fn store_mut(&mut self) -> &mut KvStore {
        &mut self.0
    }

    /// A read of a host-owned key is not-found: the guest's namespace does not have that key.
    pub fn get(&mut self, key: Vec<u8>) -> Result<Option<Vec<u8>>, String> {
        if is_reserved(&key) {
            return Ok(None);
        }
        self.0.get(key)
    }

    pub fn set(&mut self, key: Vec<u8>, value: Vec<u8>) -> Result<(), String> {
        if is_reserved(&key) {
            return Err(RESERVED.to_string());
        }
        if let Some(media) = self.1.as_ref().filter(|_| crate::media_journal::Adapter::is_slot(&key)) {
            let store = &mut self.0;
            let mut write = || {
                store.set_durable(&key, &value)?;
                // Recovery needs a read through the worker's own connection, not just a write receipt.
                if store.get(key.clone())?.as_deref() != Some(value.as_slice()) {
                    return Err("media_cache_readback_failed".into());
                }
                Ok(())
            };
            return match &media.journal {
                Some(journal) => journal.publish(&key, &value, write),
                None => write(),
            };
        }
        self.0.set(key, value)
    }

    pub fn delete(&mut self, key: Vec<u8>) -> Result<(), String> {
        if is_reserved(&key) {
            return Err(RESERVED.to_string());
        }
        self.0.delete(key)
    }

    /// Delete the guest's own keys under `prefix`, and only those.
    ///
    /// A prefix that covers `__wa/` (`""` above all) cannot use the store's range delete - that would
    /// take the host's meta keys with it, and the next upgrade would find a namespace with no schema
    /// version - so it walks the visible keys page by page and deletes them one at a time. A prefix
    /// that names the host's keys refuses.
    pub fn delete_prefix(&mut self, prefix: Vec<u8>) -> Result<u32, String> {
        if is_reserved(&prefix) {
            return Err(RESERVED.to_string());
        }
        if !covers_reserved(&prefix) {
            return self.0.delete_prefix(prefix);
        }
        let mut removed: u32 = 0;
        let mut cursor: Option<Vec<u8>> = None;
        loop {
            let page = self.scan(prefix.clone(), cursor.clone(), 512)?;
            let Some((last, _)) = page.last() else { break };
            cursor = Some(last.clone());
            for (key, _) in page {
                self.0.delete(key)?;
                removed = removed.saturating_add(1);
            }
        }
        Ok(removed)
    }

    /// One page of the guest's own entries, ordered by key, after `cursor` (exclusive).
    ///
    /// The guest's rule is "an empty page means the end" (`wit/kernel/kernel.wit`), so a page that
    /// lost entries to the reserved filter must be topped up from the next page: `__wa/...` sorts
    /// before most of a guest's keys, so a naive filter would end a full scan at its first page.
    pub fn scan(&mut self, prefix: Vec<u8>, cursor: Option<Vec<u8>>, limit: u32) -> Result<Vec<Entry>, String> {
        let limit = limit.clamp(1, MAX_PAGE);
        let mut out: Vec<Entry> = Vec::with_capacity((limit as usize).min(512));
        let mut cursor = cursor;
        loop {
            let want = limit - out.len() as u32;
            let page = self.0.scan(prefix.clone(), cursor.clone(), want)?;
            let exhausted = page.len() < want as usize;
            match page.last() {
                Some((last, _)) => cursor = Some(last.clone()),
                None => return Ok(out),
            }
            out.extend(page.into_iter().filter(|(key, _)| !is_reserved(key)));
            if exhausted || out.len() >= limit as usize {
                return Ok(out);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::service_io::Kv as KvStore;

    #[test]
    #[ignore = "requires built Journal WASI and Lua; see journal-pilot README"]
    fn media_journal_composed_fleetview() {
        use crate::media_journal::{runtime_info, Adapter};
        let (dir, _) = store("media-journal-composed");
        let artifact = std::env::var_os("WA_TEST_JOURNAL_WASM").expect("WA_TEST_JOURNAL_WASM");
        let journal = dir.join("whatsapp-media-journal.sqlite");
        let cache = dir.join("cache.sqlite");
        let config = r#"{"index_media_intake":true,"index_media_journal":true}"#;
        let open = || GuestKv::new(KvStore::new(Some(cache.clone())))
            .with_media_journal("wa-whatsapp", Adapter::for_service_in(&dir, "wa-whatsapp", Some(config), true));
        let fleet = |expected: &str| {
            let mut info = serde_json::json!({});
            runtime_info(&mut info);
            let result = std::process::Command::new("lua")
                .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
                .args(["scripts/test-media-journal-fleetview.lua", &info.to_string(), expected])
                .output().unwrap();
            assert!(result.status.success(), "{}", String::from_utf8_lossy(&result.stderr));
            print!("{}", String::from_utf8_lossy(&result.stdout));
        };
        assert!(Adapter::for_service_in(&dir, "wa-whatsapp", Some("{}"), true).is_none());
        assert!(Adapter::for_service_in(&dir, "other", Some(config), true).is_none());
        assert!(Adapter::for_service_in(&dir, "wa-whatsapp", Some(config), false).is_none());
        let slot = |owner: u8| format!("ix/media-cache/{}{:02x}", "07".repeat(31), owner).into_bytes();
        let key = slot(1);
        let value = |owner, bytes: &[u8]| { let mut v = vec![7; 32]; v[31] = owner; v.extend(bytes); v };
        let exact = value(1, b"same");
        let mut missing = open();
        assert_eq!(missing.set(key.clone(), exact.clone()).unwrap_err(), "media_journal_unavailable");
        assert!(!cache.exists());
        fleet("missing");
        drop(missing);
        let bytes = std::fs::read(artifact).unwrap();
        let sha = ring::digest::digest(&ring::digest::SHA256, &bytes).as_ref().iter().map(|b| format!("{b:02x}")).collect::<String>();
        std::fs::write(dir.join("journal-pilot.wasm"), bytes).unwrap();
        std::fs::write(dir.join("journal-pilot.wasm.sha256"), sha).unwrap();
        std::fs::create_dir(&cache).unwrap();
        let mut first = open();
        assert_eq!(first.set(key.clone(), exact.clone()).unwrap_err(), "media_cache_storage_stalled");
        fleet("warning");
        // Repeat one refusal, then fail another generation. Both must survive restart.
        assert!(first.set(key.clone(), exact.clone()).is_err());
        let second = value(3, b"second");
        assert!(first.set(slot(3), second.clone()).is_err());
        let inspect = rusqlite::Connection::open(&journal).unwrap();
        assert_eq!(inspect.query_row("SELECT count(*),sum(occurrences) FROM journal", [],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))).unwrap(), (2, 3));
        drop(inspect);
        drop(first);
        fleet("missing");
        std::fs::remove_dir(&cache).unwrap();
        let mut restarted = open();
        fleet("warning");
        for wrong in [value(2, b"same"), value(1, b"diff")] {
            let other = slot(wrong[31]);
            restarted.set(other.clone(), wrong.clone()).expect("unrelated verified publication proceeds");
            assert_eq!(restarted.get(other).unwrap(), Some(wrong));
            fleet("warning");
        }
        restarted.set(slot(3), second).unwrap();
        fleet("warning");
        let db = rusqlite::Connection::open(&journal).unwrap();
        assert_eq!(db.query_row("SELECT count(*) FROM journal", [], |r| r.get::<_, i64>(0)).unwrap(), 1);
        db.execute_batch("CREATE TRIGGER refuse_outcome BEFORE UPDATE OF revision ON journal
            BEGIN SELECT RAISE(ABORT,'test'); END;").unwrap();
        assert_eq!(restarted.set(key.clone(), exact.clone()).unwrap_err(), "media_journal_unavailable");
        assert_eq!(restarted.get(key.clone()).unwrap(), Some(exact.clone()));
        fleet("missing");
        drop(restarted);
        db.execute_batch("DROP TRIGGER refuse_outcome").unwrap();
        drop(db);
        let mut restarted = open();
        fleet("missing");
        restarted.set(key.clone(), exact.clone()).unwrap();
        assert_eq!(restarted.get(key.clone()).unwrap(), Some(exact.clone()));
        fleet("no_open_incident");
        // A successful SQL statement is insufficient when the bytes cannot be read back.
        let corrupt = rusqlite::Connection::open(&cache).unwrap();
        corrupt.execute_batch("CREATE TRIGGER lose_write AFTER UPDATE ON kv
            BEGIN DELETE FROM kv WHERE k=NEW.k; END;").unwrap();
        assert_eq!(restarted.set(key.clone(), exact.clone()).unwrap_err(), "media_cache_storage_stalled");
        fleet("warning");
        corrupt.execute_batch("DROP TRIGGER lose_write").unwrap();
        drop(corrupt);
        restarted.set(key.clone(), exact.clone()).unwrap();
        assert_eq!(restarted.get(key.clone()).unwrap(), Some(exact.clone()));
        fleet("no_open_incident");
        // Three owners already present. Fill the remaining slots with small fixture values.
        let db = rusqlite::Connection::open(&cache).unwrap();
        db.execute_batch("WITH RECURSIVE fill(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM fill WHERE i<4093)
            INSERT INTO kv(k,v) SELECT CAST('ix/media-cache/test-' || i AS BLOB),zeroblob(33) FROM fill").unwrap();
        let fourth = value(4, b"fourth");
        assert_eq!(restarted.set(slot(4), fourth.clone()).unwrap_err(), "media_cache_storage_stalled");
        assert_eq!(restarted.get(key).unwrap(), Some(exact));
        assert!(restarted.get(slot(4)).unwrap().is_none());
        fleet("warning");
        restarted.delete(slot(2)).unwrap();
        restarted.set(slot(4), fourth).unwrap();
        fleet("no_open_incident");
        drop(db);
        drop(restarted);
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A store in a directory of its own, with a pre-seeded host-owned part: exactly what a
    /// component's `kv.sqlite` looks like after one host install.
    fn store(tag: &str) -> (std::path::PathBuf, GuestKv) {
        let dir = std::env::temp_dir().join(format!("wa-guest-kv-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("kv.sqlite");
        let mut raw = KvStore::new(Some(path.clone()));
        raw.set(b"__wa/meta/schema".to_vec(), b"v3".to_vec()).unwrap();
        raw.set(b"__wa/meta/component".to_vec(), b"graph".to_vec()).unwrap();
        raw.set(b"ses/one".to_vec(), b"1".to_vec()).unwrap();
        raw.set(b"ses/two".to_vec(), b"2".to_vec()).unwrap();
        (dir, GuestKv::new(KvStore::new(Some(path))))
    }

    /// A guest read of a meta key is not-found, and its own key still answers.
    #[test]
    fn get_hides_the_reserved_prefix() {
        let (dir, mut kv) = store("get");
        assert_eq!(kv.get(b"__wa/meta/schema".to_vec()).unwrap(), None);
        assert_eq!(kv.get(b"__wa/".to_vec()).unwrap(), None);
        assert_eq!(kv.get(b"__wa".to_vec()).unwrap(), None, "the prefix without its slash is the guest's own key");
        assert_eq!(kv.get(b"ses/one".to_vec()).unwrap(), Some(b"1".to_vec()));
        std::fs::remove_dir_all(dir).ok();
    }

    /// A guest write to a meta key is refused with the stable word, and nothing is written: the host's
    /// schema version is still what the host wrote.
    #[test]
    fn set_refuses_the_reserved_prefix() {
        let (dir, mut kv) = store("set");
        match kv.set(b"__wa/meta/schema".to_vec(), b"v1".to_vec()) {
            Err(error) => assert_eq!(error, RESERVED),
            Ok(()) => panic!("a write to a host-owned key must be refused"),
        }
        assert_eq!(kv.store_mut().get(b"__wa/meta/schema".to_vec()).unwrap(), Some(b"v3".to_vec()));
        // A key that merely starts with the same bytes is the guest's own.
        kv.set(b"__wax".to_vec(), b"fine".to_vec()).unwrap();
        assert_eq!(kv.get(b"__wax".to_vec()).unwrap(), Some(b"fine".to_vec()));
        std::fs::remove_dir_all(dir).ok();
    }

    /// A guest delete of a meta key is refused, and the key survives.
    #[test]
    fn delete_refuses_the_reserved_prefix() {
        let (dir, mut kv) = store("delete");
        match kv.delete(b"__wa/meta/component".to_vec()) {
            Err(error) => assert_eq!(error, RESERVED),
            Ok(()) => panic!("a delete of a host-owned key must be refused"),
        }
        assert_eq!(kv.store_mut().get(b"__wa/meta/component".to_vec()).unwrap(), Some(b"graph".to_vec()));
        kv.delete(b"ses/two".to_vec()).unwrap();
        assert_eq!(kv.get(b"ses/two".to_vec()).unwrap(), None);
        std::fs::remove_dir_all(dir).ok();
    }

    /// `delete_prefix` refuses a prefix inside `__wa/`, deletes the guest's keys under a prefix that
    /// covers it, and never removes a host-owned key on the way.
    #[test]
    fn delete_prefix_stops_at_the_reserved_prefix() {
        let (dir, mut kv) = store("delete-prefix");
        match kv.delete_prefix(b"__wa/".to_vec()) {
            Err(error) => assert_eq!(error, RESERVED),
            Ok(n) => panic!("a delete_prefix aimed at the meta keys must be refused, not delete {n}"),
        }
        match kv.delete_prefix(b"__wa/meta".to_vec()) {
            Err(error) => assert_eq!(error, RESERVED),
            Ok(n) => panic!("a delete_prefix inside the meta keys must be refused, not delete {n}"),
        }
        assert_eq!(kv.store_mut().get(b"__wa/meta/schema".to_vec()).unwrap(), Some(b"v3".to_vec()));

        // A covering prefix deletes the guest's keys under it and reports how many.
        assert_eq!(kv.delete_prefix(b"ses/".to_vec()).unwrap(), 2);
        assert_eq!(kv.scan(Vec::new(), None, 100).unwrap().len(), 0);
        // ... and a full wipe keeps the host's keys and says what it removed.
        kv.set(b"pk/a".to_vec(), b"a".to_vec()).unwrap();
        assert_eq!(kv.delete_prefix(Vec::new()).unwrap(), 1);
        assert_eq!(kv.store_mut().get(b"__wa/meta/schema".to_vec()).unwrap(), Some(b"v3".to_vec()));
        assert_eq!(kv.store_mut().get(b"__wa/meta/component".to_vec()).unwrap(), Some(b"graph".to_vec()));
        std::fs::remove_dir_all(dir).ok();
    }

    /// A scan never returns a meta key, and a page that the filter empties is topped up, so
    /// `limit = 1` over a namespace whose first key is `__wa/` still finds the guest's data.
    #[test]
    fn scan_skips_the_reserved_prefix_without_shortening_the_page() {
        let (dir, mut kv) = store("scan");
        let all = kv.scan(Vec::new(), None, 100).unwrap();
        assert_eq!(all, vec![(b"ses/one".to_vec(), b"1".to_vec()), (b"ses/two".to_vec(), b"2".to_vec())]);

        // `__wa/...` sorts first, so the first raw page is entirely reserved: the page must still be
        // one visible entry, not an empty page the guest reads as the end.
        let first = kv.scan(Vec::new(), None, 1).unwrap();
        assert_eq!(first, vec![(b"ses/one".to_vec(), b"1".to_vec())]);
        let second = kv.scan(Vec::new(), Some(b"ses/one".to_vec()), 1).unwrap();
        assert_eq!(second, vec![(b"ses/two".to_vec(), b"2".to_vec())]);
        // A cursor the guest could only have got from a visible key still pages cleanly.
        let third = kv.scan(Vec::new(), Some(b"ses/two".to_vec()), 1).unwrap();
        assert!(third.is_empty(), "the scan ended after the last visible key: {third:?}");
        // A prefix inside the meta keys is simply empty, never a refusal.
        assert!(kv.scan(b"__wa/".to_vec(), None, 10).unwrap().is_empty());
        std::fs::remove_dir_all(dir).ok();
    }
}
