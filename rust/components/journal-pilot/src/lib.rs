//! Unshipped Journal component. State and evidence are host capabilities.

#[cfg(target_arch = "wasm32")]
mod component {
    wit_bindgen::generate!({world: "journal"});
    use exports::wa::journal::{read, report};
    use wa::journal::state::{self, Failure, IncidentState};
    struct Journal;

    fn advance(old: IncidentState, occurrences: u64) -> Result<(), Failure> {
        let revision = old.revision.checked_add(1).ok_or(Failure::Unavailable)?;
        state::commit(
            old.revision,
            IncidentState {
                revision,
                occurrences,
            },
        )
    }

    impl report::Guest for Journal {
        fn media_storage_stalled(level: report::Severity) -> Result<report::Outcome, Failure> {
            if !matches!(level, report::Severity::Warning) || !state::reporter_authorized() {
                return Err(Failure::Denied);
            }
            let old = state::load()?;
            let count = old.occurrences;
            advance(old, count.saturating_add(1))?;
            Ok(if count == 0 {
                report::Outcome::Opened
            } else {
                report::Outcome::Coalesced
            })
        }

        fn resolve_media_storage_stalled() -> Result<bool, Failure> {
            if !state::reporter_authorized() {
                return Err(Failure::Denied);
            }
            let old = state::load()?;
            if old.occurrences == 0 {
                return Ok(false);
            }
            if !state::recovery_verified(old.revision) {
                return Err(Failure::Denied);
            }
            advance(old, 0)?;
            Ok(true)
        }
    }

    impl read::Guest for Journal {
        fn open_media_storage_stalled() -> Result<Option<read::MediaStorageStalled>, Failure> {
            let occurrences = state::load()?.occurrences;
            Ok((occurrences != 0).then_some(read::MediaStorageStalled { occurrences }))
        }
    }

    export!(Journal);
}
