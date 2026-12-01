//! A sentinel acts only on the home it is installed in (Fable 01/12). The incident: a scratch install's copy, run with
//! the operator's HOME, stopped the live sentinel. These pin the decision; scripts/test-sentinel-foreign-home.sh runs
//! the real binary against a fixture home and proves no stop file, no request and no manager call.
use super::foreign_home;
use std::path::{Path, PathBuf};

fn tree() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("foreign-home-{}-{}", std::process::id(), std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()));
    std::fs::create_dir_all(dir.join("home/.local/bin")).unwrap();
    std::fs::create_dir_all(dir.join("scratch/install")).unwrap();
    std::fs::create_dir_all(dir.join("usr-local-bin")).unwrap();
    for path in ["home/.local/bin/wa-sentinel", "scratch/install/wa-sentinel", "usr-local-bin/wa-sentinel"] {
        std::fs::write(dir.join(path), b"same bytes").unwrap();
    }
    dir
}

#[test]
fn a_copy_outside_the_homes_install_is_refused_even_with_the_same_bytes() {
    let dir = tree();
    let refusal = foreign_home(&dir.join("scratch/install/wa-sentinel"), &dir.join("home/.local/bin"), &[]);
    let text = refusal.expect("a scratch copy acting on another home's install must be refused");
    assert!(text.starts_with("refused(foreign_home)"), "{text}");
    assert!(text.contains("scratch/install/wa-sentinel") && text.contains("home/.local/bin/wa-sentinel"), "{text}");
}

#[test]
fn the_homes_own_sentinel_is_not_refused() {
    let dir = tree();
    assert_eq!(foreign_home(&dir.join("home/.local/bin/wa-sentinel"), &dir.join("home/.local/bin"), &[]), None);
}

#[test]
fn the_binary_the_unit_starts_is_the_homes_sentinel_too() {
    // On the node the unit runs /usr/local/bin/wa-sentinel while ~/.local/bin holds the same build (see is_watching).
    let dir = tree();
    let exe = dir.join("usr-local-bin/wa-sentinel");
    assert!(foreign_home(&exe, &dir.join("home/.local/bin"), &[]).is_some());
    assert_eq!(foreign_home(&exe, &dir.join("home/.local/bin"), &[exe.clone()]), None);
}

#[test]
fn a_home_with_no_installed_sentinel_is_not_refused() {
    let dir = tree();
    assert_eq!(foreign_home(&dir.join("scratch/install/wa-sentinel"), Path::new(&dir.join("nothing-installed-here")), &[]), None);
}
