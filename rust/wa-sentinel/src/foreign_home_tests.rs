//! A sentinel acts only on the home whose sentinel it is (Fable 01/12). The incident: a scratch install's copy, run
//! with the operator's HOME, stopped the live sentinel. The home's box records its owner; these pin the decision.
//! scripts/test-sentinel-foreign-home.sh runs the real binary against fixture homes.
use super::{place_decision, Place};
use std::path::PathBuf;

fn tree() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("foreign-home-{}-{}", std::process::id(), std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
    for sub in ["home/.local/bin", "scratch/install", "usr-local-bin", "opt-wa"] { std::fs::create_dir_all(dir.join(sub)).unwrap(); }
    for path in ["home/.local/bin/wa-sentinel", "scratch/install/wa-sentinel", "usr-local-bin/wa-sentinel", "opt-wa/wa-sentinel"] {
        std::fs::write(dir.join(path), b"same bytes").unwrap();
    }
    dir
}

#[test]
fn a_recorded_owner_refuses_every_other_binary_even_with_the_same_bytes() {
    let dir = tree();
    let owner = dir.join("home/.local/bin/wa-sentinel");
    match place_decision(&dir.join("scratch/install/wa-sentinel"), Some(&owner), None, &[]) {
        Place::Refuse(text) => assert!(text.starts_with("refused(foreign_home)") && text.contains("home/.local/bin/wa-sentinel"), "{text}"),
        other => panic!("a scratch copy against a home with a recorded owner must be refused: {other:?}"),
    }
    assert_eq!(place_decision(&owner, Some(&owner), None, &[]), Place::Allow);
}

#[test]
fn the_record_wins_over_the_homes_local_bin() {
    // A node installed in /opt/wa: its deploy recorded that owner. The ~/.local/bin copy is not the home's sentinel.
    let dir = tree();
    let owner = dir.join("opt-wa/wa-sentinel");
    assert!(matches!(place_decision(&dir.join("home/.local/bin/wa-sentinel"), Some(&owner), Some(&dir.join("home/.local/bin/wa-sentinel")), &[]), Place::Refuse(_)));
    assert_eq!(place_decision(&owner, Some(&owner), Some(&dir.join("home/.local/bin/wa-sentinel")), &[]), Place::Allow);
}

#[test]
fn the_binary_the_unit_starts_is_the_homes_sentinel_too() {
    let dir = tree();
    let owner = dir.join("home/.local/bin/wa-sentinel");
    let unit = dir.join("usr-local-bin/wa-sentinel");
    assert!(matches!(place_decision(&unit, Some(&owner), None, &[]), Place::Refuse(_)));
    assert_eq!(place_decision(&unit, Some(&owner), None, &[unit.clone()]), Place::Allow);
}

#[test]
fn an_unrecorded_home_is_claimed_by_its_installed_sentinel_never_by_a_copy() {
    let dir = tree();
    let installed = dir.join("home/.local/bin/wa-sentinel");
    assert!(matches!(place_decision(&dir.join("scratch/install/wa-sentinel"), None, Some(&installed), &[]), Place::Refuse(_)));
    assert!(matches!(place_decision(&installed, None, Some(&installed), &[]), Place::Claim(_)));
    // ...and by the unit's binary before the home's local bin.
    let unit = dir.join("usr-local-bin/wa-sentinel");
    assert!(matches!(place_decision(&unit, None, Some(&installed), &[unit.clone()]), Place::Claim(_)));
}

#[test]
fn a_fresh_home_is_claimed_by_its_first_caller() {
    let dir = tree();
    let copy = dir.join("scratch/install/wa-sentinel");
    assert!(matches!(place_decision(&copy, None, Some(&dir.join("nothing/wa-sentinel")), &[]), Place::Claim(path) if path == std::fs::canonicalize(&copy).unwrap()));
}

#[cfg(unix)]
#[test]
fn a_watcher_knows_when_its_box_is_gone() {
    // Law 3: the lock the watcher holds must still be the file at its path; removed or replaced means the box is gone.
    let dir = tree();
    let path = dir.join("watcher.lock");
    let lock = std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(&path).unwrap();
    assert!(super::box_still_mine(&lock, &path), "the box it opened is its box");
    std::fs::remove_file(&path).unwrap();
    assert!(!super::box_still_mine(&lock, &path), "a removed lock is a gone box");
    std::fs::write(&path, b"").unwrap();
    assert!(!super::box_still_mine(&lock, &path), "a new box at the same path is not this watcher's");
}
