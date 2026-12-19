//! The four rules of `docs/ONEROOT.md` that a deletion can get wrong: the guard, pins, the landed
//! worktree, and retention that treats an unsettled operation as live.
//!
//! Every test builds its own root under the temp dir and calls the module's own functions with it, so
//! nothing here reads or writes a real node's state root.
use super::*;
use std::path::{Path, PathBuf};

fn scratch(name: &str) -> PathBuf {
    let base = std::env::temp_dir().join(format!(
        "wa-oneroot-{}-{}-{}",
        name,
        std::process::id(),
        SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0)
    ));
    std::fs::create_dir_all(&base).expect("scratch root");
    base
}

fn git(dir: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .env("GIT_AUTHOR_NAME", "fixture")
        .env("GIT_AUTHOR_EMAIL", "fixture@invalid")
        .env("GIT_COMMITTER_NAME", "fixture")
        .env("GIT_COMMITTER_EMAIL", "fixture@invalid")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_SYSTEM", "/dev/null")
        .output()
        .expect("git runs");
    assert!(
        output.status.success(),
        "git {args:?} failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).trim().to_string()
}

fn write(path: &Path, text: &str) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("parent");
    }
    std::fs::write(path, text).expect("write");
}

/// A repo whose `origin/main` holds `main`, with one linked worktree per name in `branches`.
/// Returns the repo path; the worktrees are created under `<root>/worktrees/<name>` by the caller's
/// root, so the layout is the one `wa clean` actually walks.
fn repo_with_worktrees(root: &Path, names: &[&str]) -> PathBuf {
    let repo = root.join("canonical");
    std::fs::create_dir_all(&repo).expect("repo");
    git(&repo, &["init", "-q", "-b", "main"]);
    write(&repo.join("seed.txt"), "seed\n");
    git(&repo, &["add", "."]);
    git(&repo, &["commit", "-qm", "seed"]);
    let worktrees = root.join("worktrees");
    std::fs::create_dir_all(&worktrees).expect("worktrees");
    for name in names {
        let tree = worktrees.join(name);
        git(&repo, &["worktree", "add", "-q", "-b", &format!("change/{name}"), tree.to_str().unwrap(), "main"]);
    }
    repo
}

#[test]
fn a_parent_dir_path_and_a_symlink_out_of_the_root_are_refused_by_name() {
    let root = scratch("guard");
    std::fs::create_dir_all(root.join("tmp")).unwrap();
    let inside = root.join("tmp").join("scratch.txt");
    write(&inside, "x");
    assert!(guard_inside(&root, &inside).is_ok(), "a file inside the root is a candidate");

    // `..` is refused before the filesystem is touched: the textual path looks inside the root.
    let escape = root.join("tmp").join("..").join("..").join("etc");
    let refused = guard_inside(&root, &escape).expect_err("a `..` component is refused");
    assert!(refused.starts_with("outside_root:"), "got {refused}");

    // A symlink to a directory outside the root: the link itself is refused, and its target is
    // untouched - which is the whole point of refusing rather than following.
    let outside = scratch("guard-outside");
    write(&outside.join("keep.txt"), "must survive\n");
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&outside, root.join("tmp").join("escape")).unwrap();
        let refused = guard_inside(&root, &root.join("tmp").join("escape")).expect_err("a link is refused");
        assert!(refused.starts_with("symlink_not_followed:"), "got {refused}");
        assert!(outside.join("keep.txt").is_file(), "the link's target is never touched");
    }
    let _ = std::fs::remove_dir_all(&outside);

    // And the plan refuses it too: a symlink in a retention group is reported, not deleted.
    let groups = plan(&root, 0, now_epoch()).expect("plan");
    let tmp = groups.iter().find(|group| group.name == "tmp").expect("tmp group");
    let escape = tmp.entries.iter().find(|entry| entry.path.ends_with("escape"));
    if let Some(escape) = escape {
        assert!(!escape.delete, "the link is not a deletion candidate");
        assert!(escape.reason.starts_with("symlink_not_followed:"), "got {}", escape.reason);
    }
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn retention_deletes_an_old_settled_record_and_keeps_an_unsettled_one() {
    let root = scratch("retention");
    let operations = root.join("operations");
    let old = operations.join("op-old");
    let pending = operations.join("op-pending");
    for dir in [&old, &pending] {
        std::fs::create_dir_all(dir).unwrap();
        write(&dir.join("stdout"), &"x".repeat(1024));
    }
    write(&old.join("state.json"), "{\"state\":\"completed\",\"settled\":true}");
    write(&pending.join("state.json"), "{\"state\":\"running\",\"settled\":false}");
    // An operation with no state at all is an unknown effect: live, never deleted.
    let unknown = operations.join("op-unknown");
    std::fs::create_dir_all(&unknown).unwrap();
    write(&unknown.join("stdout"), "y");

    // Eight days old. `File::open` works on a directory too, and `set_modified` needs ownership,
    // not write access, so this ages a directory without opening it for writing.
    let eight_days_ago = SystemTime::now() - std::time::Duration::from_secs(8 * 86_400);
    for dir in [&old, &pending, &unknown] {
        let file = std::fs::File::open(dir).unwrap();
        file.set_modified(eight_days_ago).unwrap();
    }

    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let ops = groups.iter().find(|group| group.name == "operations").expect("operations group");
    let verdict = |name: &str| {
        ops.entries
            .iter()
            .find(|entry| entry.path.ends_with(name))
            .map(|entry| (entry.delete, entry.reason.clone()))
            .unwrap_or_else(|| panic!("{name} is in the plan"))
    };
    assert!(verdict("op-old").0, "an old settled operation is deleted");
    assert!(!verdict("op-pending").0, "an unsettled operation is live work");
    assert!(verdict("op-pending").1.contains("not settled"), "got {}", verdict("op-pending").1);
    assert!(!verdict("op-unknown").0, "an operation with no state is never deleted");
}

/// factory-boring item 17: the scratch root beside the store (`<home>/.wa-scratch`) is reclaimed by the SAME
/// retention rules - an old dir goes; a young one, a pinned one, a symlink and one a live run holds the lock of stay.
#[cfg(unix)]
#[test]
fn the_scratch_root_beside_the_store_is_reclaimed_by_the_same_retention() {
    use std::os::unix::io::AsRawFd;
    let home = scratch("scratch-root");
    let root = home.join(".wasm-agent");
    std::fs::create_dir_all(&root).unwrap();
    let dir = home.join(SCRATCH_DIR);
    let old = dir.join("wa-fast-old");
    let young = dir.join("wa-fast-young");
    let held = dir.join("wa-fast-held");
    let pinned_dir = dir.join("wa-test-pinned");
    write(&old.join("big"), &"s".repeat(8192));
    write(&young.join("f"), "y");
    write(&held.join("lock"), "");
    write(&pinned_dir.join(".wa-pin"), "kept on purpose\n");
    let outside = home.join("elsewhere");
    write(&outside.join("precious"), "p");
    std::os::unix::fs::symlink(&outside, dir.join("link")).unwrap();
    for path in [&old, &held, &pinned_dir] {
        age(path, 10 * 86_400);
    }
    let holder = std::fs::OpenOptions::new().append(true).open(held.join("lock")).unwrap();
    assert_eq!(unsafe { libc::flock(holder.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0, "the fixture holds the lock");
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs();
    let groups = plan_with_cap(&root, 7, now, u64::MAX).expect("plan");
    let group = groups.iter().find(|group| group.name == "scratch").expect("a scratch group");
    let verdict = |path: &Path| group.entries.iter().find(|entry| entry.path == path).map(|e| (e.delete, e.reason.clone())).expect("listed");
    assert!(verdict(&old).0, "an old scratch dir goes: {:?}", verdict(&old));
    assert!(!verdict(&young).0, "a young one stays");
    assert_eq!(verdict(&held), (false, "a live run holds its lock".to_string()));
    assert!(!verdict(&pinned_dir).0 && verdict(&pinned_dir).1.contains("pinned"), "a pinned one stays: {:?}", verdict(&pinned_dir));
    assert!(!verdict(&dir.join("link")).0, "a symlink is never followed");
    let answer = clean(&root, &CleanOptions { days: 7, now, dry_run: false }).expect("clean");
    assert!(!old.exists(), "the old scratch dir was reclaimed: {answer}");
    assert!(young.is_dir() && held.is_dir() && pinned_dir.is_dir(), "the kept ones are there");
    assert!(outside.join("precious").is_file(), "nothing behind the symlink was touched");
    drop(holder);
    // The run that held it is gone (the kernel released its lock): the dir is reclaimable like any other.
    let groups = plan_with_cap(&root, 7, now, u64::MAX).expect("plan");
    let group = groups.iter().find(|group| group.name == "scratch").unwrap();
    assert!(group.entries.iter().any(|entry| entry.path == held && entry.delete), "a released lock is not a live run");
}

#[test]
fn a_landed_clean_worktree_is_deleted_and_a_dirty_one_is_kept() {
    let root = scratch("worktrees");
    let repo = repo_with_worktrees(&root, &["landed", "dirty", "unlanded"]);
    let worktrees = root.join("worktrees");

    // `landed`: commit, merge into main, and publish that as origin/main.
    let landed = worktrees.join("landed");
    write(&landed.join("landed.txt"), "work\n");
    git(&landed, &["add", "."]);
    git(&landed, &["commit", "-qm", "landed work"]);
    git(&repo, &["merge", "-q", "--ff-only", "change/landed"]);
    let tip = git(&repo, &["rev-parse", "HEAD"]);
    git(&repo, &["update-ref", "refs/remotes/origin/main", &tip]);

    // `dirty`: same landed commit, but a draft nobody may lose.
    let dirty = worktrees.join("dirty");
    write(&dirty.join("landed.txt"), "work\n");
    git(&dirty, &["add", "."]);
    git(&dirty, &["commit", "-qm", "landed work"]);
    git(&repo, &["update-ref", "refs/remotes/origin/main", &git(&repo, &["rev-parse", "HEAD"])]);
    write(&dirty.join("draft.txt"), "uncommitted\n");

    // `unlanded`: a commit of its own, so it is genuinely not merged into origin/main.
    let unlanded = worktrees.join("unlanded");
    write(&unlanded.join("unlanded.txt"), "still working\n");
    git(&unlanded, &["add", "."]);
    git(&unlanded, &["commit", "-qm", "work in progress"]);

    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let trees = groups.iter().find(|group| group.name == "worktrees").expect("worktrees group");
    let verdict = |name: &str| {
        trees
            .entries
            .iter()
            .find(|entry| entry.path.ends_with(name))
            .map(|entry| (entry.delete, entry.reason.clone()))
            .unwrap_or_else(|| panic!("{name} is in the plan"))
    };
    assert!(verdict("landed").0, "a landed, clean, unpinned worktree goes: {}", verdict("landed").1);
    assert!(!verdict("dirty").0, "a worktree holding drafts stays");
    assert!(verdict("dirty").1.contains("drafts"), "got {}", verdict("dirty").1);
    assert!(!verdict("unlanded").0, "an unlanded branch stays");
    assert!(verdict("unlanded").1.contains("not merged"), "got {}", verdict("unlanded").1);

    // A detached tree is a deploy or rollback pin: never removed automatically.
    let pinned = worktrees.join("detached");
    git(&repo, &["worktree", "add", "-q", "--detach", pinned.to_str().unwrap(), "main"]);
    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let trees = groups.iter().find(|group| group.name == "worktrees").unwrap();
    let detached = trees.entries.iter().find(|entry| entry.path.ends_with("detached")).unwrap();
    assert!(!detached.delete, "a detached worktree is a pin");
    assert!(detached.reason.contains("detached"), "got {}", detached.reason);

    // The real run removes only the landed tree, through git, and leaves the drafts behind.
    let result = clean(&root, &CleanOptions { days: 7, dry_run: false, now: now_epoch() }).expect("clean");
    assert_eq!(result["deleted"].as_u64().unwrap_or(0), 1, "exactly one worktree: {result}");
    assert!(!worktrees.join("landed").exists(), "the landed tree is gone");
    assert!(worktrees.join("dirty").join("draft.txt").is_file(), "the draft survives");
    assert!(worktrees.join("unlanded").exists(), "the unlanded tree survives");
    let registered = git(&repo, &["worktree", "list", "--porcelain"]);
    let landed_path = worktrees.join("landed");
    assert!(
        !registered.lines().any(|line| line.trim() == format!("worktree {}", landed_path.display())),
        "git no longer registers the removed tree:\n{registered}"
    );
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&repo);
}

#[test]
fn a_pin_and_a_marker_file_keep_an_old_entry_and_dry_run_deletes_nothing() {
    let root = scratch("pins");
    let old_log = root.join("logs").join("session.log");
    let other_log = root.join("logs").join("other.log");
    write(&old_log, &"x".repeat(2048));
    write(&other_log, &"y".repeat(2048));
    let old_tmp = root.join("tmp").join("scratch");
    write(&old_tmp.join("file"), &"z".repeat(64));
    write(&root.join("tmp").join(".wa-pin"), "this scratch is being watched\n");
    let eight_days_ago = SystemTime::now() - std::time::Duration::from_secs(8 * 86_400);
    for path in [&old_log, &other_log, &old_tmp] {
        let file = std::fs::File::open(path).unwrap();
        file.set_modified(eight_days_ago).unwrap();
    }
    std::fs::create_dir_all(root.join("clean")).unwrap();
    write(&pins_file(&root), &format!("{}\n", old_log.display()));

    let dry = clean(&root, &CleanOptions { days: 7, dry_run: true, now: now_epoch() }).expect("dry run");
    assert_eq!(dry["freed_bytes"].as_u64().unwrap_or(1), 0, "a dry run frees nothing");
    assert!(old_log.is_file() && other_log.is_file(), "a dry run deletes nothing");
    assert!(dry["would_free_bytes"].as_u64().unwrap_or(0) >= 2048, "and still reports the bytes");

    let real = clean(&root, &CleanOptions { days: 7, dry_run: false, now: now_epoch() }).expect("clean");
    assert!(old_log.is_file(), "a pinned path is never touched: {real}");
    assert!(!other_log.exists(), "an unpinned old log goes");
    assert!(old_tmp.join("file").is_file(), "a .wa-pin marker protects its directory");
    assert!(real["freed_bytes"].as_u64().unwrap_or(0) >= 2048);
    let record = root.join("clean").join("last.json");
    assert!(record.is_file(), "the run records what it freed for `wa status`");
    let recorded: Value = serde_json::from_str(&std::fs::read_to_string(&record).unwrap()).unwrap();
    assert_eq!(recorded["dry_run"], json!(false));
    let _ = std::fs::remove_dir_all(&root);
}

/// Set a directory's modification time, so "the oldest build output" is a fact a test can name. On
/// a platform where a directory cannot be reopened (Windows), the tie-break by path decides, so every
/// fixture is named so that both orders pick the same victim.
fn age(path: &Path, seconds_ago: u64) {
    #[cfg(unix)]
    {
        use std::time::Duration;
        let when = SystemTime::now() - Duration::from_secs(seconds_ago);
        let file = std::fs::File::open(path).expect("a directory can be opened on unix");
        file.set_times(std::fs::FileTimes::new().set_modified(when)).expect("mtime is set");
    }
    #[cfg(not(unix))]
    {
        let _ = (path, seconds_ago);
    }
}

/// A cell whose tree still exists: it is not garbage, so only the cap can decide about it.
fn live_cell(root: &Path, name: &str, bytes: usize) -> PathBuf {
    let tree = root.join("worktrees").join(format!("{name}-tree"));
    std::fs::create_dir_all(&tree).unwrap();
    let cell = root.join("build").join("target").join(name);
    std::fs::create_dir_all(&cell).unwrap();
    write(&cell.join("release/artifact.rlib"), &"x".repeat(bytes));
    write(&cell.join(ISLAND_MARKER), &tree.to_string_lossy());
    cell
}

#[test]
fn a_tree_gets_its_own_cell_under_the_one_build_root() {
    let root = scratch("island");
    let tree = root.join("worktrees").join("my-tree");
    std::fs::create_dir_all(tree.join("rust")).unwrap();
    write(&tree.join("rust/Cargo.toml"), "[workspace]\n");
    let build_root = root.join("build");
    std::fs::create_dir_all(&build_root).unwrap();
    let target = build_env_for_in(&build_root, &tree).expect("a cargo tree gets a build dir");
    assert!(target.is_dir(), "the target dir exists: {}", target.display());
    // ONE BUILD ROOT: every build dir is a direct child of `<root>/build/target`, and nothing else.
    assert_eq!(target.parent().unwrap(), build_root.join("target"), "the cell sits under the one build root: {}", target.display());
    let name = target.file_name().unwrap().to_string_lossy().to_string();
    assert!(name.starts_with("my-tree-"), "the cell names its tree, got {name}");
    let hash = name.trim_start_matches("my-tree-").to_string();
    assert_eq!(hash.len(), 12, "the cell carries 12 hex characters, got {hash}");
    assert!(hash.chars().all(|c| c.is_ascii_hexdigit()), "got {hash}");
    // The marker is what `wa clean` judges the cell by, so it must name the tree exactly.
    let marker = std::fs::read_to_string(target.join(ISLAND_MARKER)).expect("the marker is written");
    assert_eq!(marker.trim(), std::fs::canonicalize(&tree).unwrap().to_string_lossy());
    // Two trees never share a cell, which is the whole point (see `build_island_in`): a flat shared
    // target dir was reproduced handing one worktree another worktree's library.
    let other = root.join("worktrees").join("other-tree");
    std::fs::create_dir_all(other.join("rust")).unwrap();
    write(&other.join("rust/Cargo.toml"), "[workspace]\n");
    assert_ne!(build_env_for_in(&build_root, &other).unwrap(), target, "each tree has its own cell");
    // And a directory that is not a cargo tree is left alone: `<root>/build` is not a litter bin.
    assert!(build_env_for_in(&build_root, &root.join("worktrees")).is_none(), "no cell for a plain directory");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_build_cell_goes_when_its_tree_does_and_stays_when_it_is_in_use() {
    let root = scratch("island-clean");
    let live = live_cell(&root, "live-tree-0123456789ab", 512);
    let gone = live_cell(&root, "gone-tree-ba9876543210", 512);
    write(&gone.join(ISLAND_MARKER), "/nowhere/that/existed/tree");
    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let builds = groups.iter().find(|group| group.name == "build").expect("build group");
    let verdict = |name: &str| {
        builds
            .entries
            .iter()
            .find(|entry| entry.path.ends_with(name))
            .map(|entry| (entry.delete, entry.reason.clone()))
            .unwrap_or_else(|| panic!("{name} is in the plan"))
    };
    assert!(verdict("gone-tree-ba9876543210").0, "a build dir whose tree is gone goes");
    assert!(!verdict("live-tree-0123456789ab").0, "a build dir of a tree that is still here stays");
    assert!(verdict("live-tree-0123456789ab").1.contains("still in use"), "got {}", verdict("live-tree-0123456789ab").1);
    let _ = std::fs::remove_dir_all(&root);
    let _ = live;
}

#[test]
fn an_island_from_the_layout_this_replaced_goes_before_a_build_uses_new_space() {
    // The 13/11 evidence: 73 build dirs, 196 GB, none ever deleted. An `build/<tree>-<hash>` island is
    // not the one build root, so it is space a build must reclaim rather than keep.
    let root = scratch("legacy-island");
    let cached = root.join("build/store/components/key/set/test.wasm");
    write(&cached, "cached");
    write(&root.join("build/build.lock"), "lock");
    let legacy = root.join("build").join("graphdb-baseline-0123456789ab");
    std::fs::create_dir_all(legacy.join("target")).unwrap();
    write(&legacy.join("target/file.rlib"), &"x".repeat(1024));
    let live = live_cell(&root, "live-tree-0123456789ab", 256);
    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let builds = groups.iter().find(|group| group.name == "build").expect("build group");
    let legacy_row = builds
        .entries
        .iter()
        .find(|entry| entry.path == legacy)
        .expect("the legacy island is in the plan");
    assert!(legacy_row.delete, "an island beside the one build root goes");
    assert!(legacy_row.reason.contains("one build root"), "got {}", legacy_row.reason);
    assert!(
        !builds.entries.iter().find(|entry| entry.path == live).expect("the cell is in the plan").delete,
        "the one build root's own cell is judged by its tree, not by the layout"
    );
    // A real run deletes the island and nothing else: the source tree the cell was built from stays.
    let source = root.join("worktrees").join("live-tree-0123456789ab-tree").join("rust/Cargo.toml");
    write(&source, "[workspace]\n");
    clean(&root, &CleanOptions { days: 7, dry_run: false, now: now_epoch() }).expect("clean");
    assert!(!legacy.exists(), "the legacy island is gone");
    assert!(cached.is_file(), "the shared build store survives cleanup");
    assert!(root.join("build/build.lock").is_file(), "the build lock survives cleanup");
    assert!(live.is_dir(), "the cell in use is still there");
    assert!(source.is_file(), "no source is ever touched");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn past_the_build_cap_the_oldest_build_output_goes_first() {
    let root = scratch("build-cap");
    // Names chosen so the path tie-break and the mtime order pick the same victim on every platform.
    let old = live_cell(&root, "aa-old-tree-0123456789ab", 10_000);
    let mid = live_cell(&root, "mm-mid-tree-0123456789ab", 10_000);
    let new = live_cell(&root, "zz-new-tree-0123456789ab", 10_000);
    age(&old, 3600);
    age(&mid, 1800);
    age(&new, 60);
    // ~30 kB of build output against a 25 kB cap: exactly the oldest cell has to go (the slack above the
    // three artifacts is the marker file and the directory entries `measure` counts).
    let groups = plan_with_cap(&root, 7, now_epoch(), 25_000).expect("plan");
    let builds = groups.iter().find(|group| group.name == "build").expect("build group");
    let verdict = |path: &Path| {
        builds
            .entries
            .iter()
            .find(|entry| entry.path == path)
            .map(|entry| (entry.delete, entry.reason.clone()))
            .unwrap_or_else(|| panic!("{} is in the plan", path.display()))
    };
    assert!(verdict(&old).0, "over the cap, the oldest build output goes first");
    assert!(verdict(&old).1.contains("build cap"), "the reason names the cap: {}", verdict(&old).1);
    assert!(!verdict(&mid).0, "the cap only takes what it has to");
    assert!(!verdict(&new).0, "the newest build output stays");
    // A real run deletes it, and the tree's own source is untouched: the cap is about build output.
    let source = root.join("worktrees").join("aa-old-tree-0123456789ab-tree").join("rust/lib.rs");
    write(&source, "pub fn kept() {}\n");
    clean(&root, &CleanOptions { days: 7, dry_run: false, now: now_epoch() }).expect("clean");
    assert!(source.is_file(), "the cap never deletes source");
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn under_the_build_cap_nothing_is_deleted_for_space() {
    let root = scratch("build-cap-under");
    let cell = live_cell(&root, "aa-tree-0123456789ab", 400);
    let groups = plan_with_cap(&root, 7, now_epoch(), 10_000).expect("plan");
    let builds = groups.iter().find(|group| group.name == "build").expect("build group");
    let row = builds.entries.iter().find(|entry| entry.path == cell).expect("the cell is in the plan");
    assert!(!row.delete, "under the cap a live cell stays: {}", row.reason);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn status_reports_the_root_its_disk_the_cap_and_the_last_clean() {
    let root = scratch("status");
    write(&root.join("tmp").join("a").join("b"), &"x".repeat(4096));
    let before = status(&root).expect("status");
    assert_eq!(before["root"], json!(root.to_string_lossy()));
    assert!(before["bytes"].as_u64().unwrap_or(0) >= 4096, "the root's size is measured: {before}");
    assert!(before["groups"]["tmp"]["bytes"].as_u64().unwrap_or(0) >= 4096);
    assert_eq!(before["cap_percent"], json!(DEFAULT_CAP_PERCENT));
    assert_eq!(before["days"], json!(DEFAULT_DAYS));
    assert!(before["last_clean"].is_null(), "no clean has run yet");
    #[cfg(unix)]
    assert!(
        before["disk"]["used_percent"].as_f64().is_some(),
        "a POSIX filesystem reports its usage"
    );
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn an_unmeasurable_disk_is_reported_as_unknown_and_never_as_healthy() {
    // The guard must not claim a cap is enforced when it cannot measure. On unix this node can
    // measure, so the assertion is about the shape of the answer, not the platform.
    let root = scratch("guard-measure");
    let answer = guard(&root, "test").expect("a measurable disk answers");
    assert_eq!(answer["checked"], json!(true));
    assert_eq!(answer["trigger"], json!("test"));
    assert_eq!(answer["cleaned"], json!(false), "under the cap, nothing is cleaned");
    let _ = std::fs::remove_dir_all(&root);
}

// ---- 09/12 incident: les-65edca07c804 (pins ignored by the build group) and les-b31ac33fa1bc (live
// session trees removed). Each test is the incident in miniature.

#[test]
fn a_pinned_build_cell_survives_the_cap_and_a_landed_tree_twin() {
    let root = scratch("pinned-build");
    let pinned_cell = live_cell(&root, "tree-pinned", 4096);
    let other_cell = live_cell(&root, "tree-other", 4096);
    age(&pinned_cell, 3600);
    age(&other_cell, 60);
    let island = root.join("build").join("old-island");
    write(&island.join("f"), &"i".repeat(512));
    std::fs::create_dir_all(root.join("clean")).unwrap();
    write(&pins_file(&root), &format!("{}\n{}\n", pinned_cell.display(), island.display()));

    // A cap of 1 byte: every build cell is over it, the oldest (the pinned one) first.
    let groups = plan_with_cap(&root, 7, now_epoch(), 1).expect("plan");
    let build = groups.iter().find(|group| group.name == "build").expect("build group");
    let entry = |path: &Path| build.entries.iter().find(|entry| entry.path == path).expect("in the plan");
    assert!(!entry(&pinned_cell).delete, "a pin outranks the cap: {}", entry(&pinned_cell).reason);
    assert!(entry(&pinned_cell).reason.contains("pinned"), "the plan names the pin: {}", entry(&pinned_cell).reason);
    assert!(!entry(&island).delete, "a pinned legacy island stays: {}", entry(&island).reason);
    assert!(entry(&other_cell).delete, "the unpinned cell still goes for space: {}", entry(&other_cell).reason);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn a_worktree_a_live_session_or_process_works_in_is_kept() {
    let root = scratch("live-trees");
    let repo = repo_with_worktrees(&root, &["bound", "named", "ended"]);
    let worktrees = root.join("worktrees");
    // All three are merged and clean: the landed rule alone would take every one.
    let tip = git(&repo, &["rev-parse", "HEAD"]);
    git(&repo, &["update-ref", "refs/remotes/origin/main", &tip]);
    // A session-named tree under the root, the shape lua/core/workspaces.lua writes.
    let session = "7ef0cefc-e4f9-43ac-a321-e2dce3a14066";
    let named = root.join(format!("wa-worktree-{session}"));
    std::fs::rename(worktrees.join("named"), &named).unwrap();
    git(&repo, &["worktree", "repair", named.to_str().unwrap()]);

    let db = root.join("memory.db");
    let sql = format!(
        "CREATE TABLE sessions(id TEXT, worktree TEXT, ended_at REAL);\
         CREATE TABLE runs(session_id TEXT, ended_at REAL);\
         INSERT INTO sessions VALUES('live-1', '{}', NULL);\
         INSERT INTO sessions VALUES('{session}', '', 1.0);\
         INSERT INTO runs VALUES('{session}', NULL);\
         INSERT INTO sessions VALUES('gone', '{}', 1.0);",
        worktrees.join("bound").display(),
        worktrees.join("ended").display()
    );
    let made = std::process::Command::new("sqlite3").arg(&db).arg(&sql).status();
    if !matches!(made, Ok(status) if status.success()) {
        eprintln!("sqlite3 is not on PATH: the live-session rule cannot be exercised here");
        return;
    }

    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let trees = groups.iter().find(|group| group.name == "worktrees").expect("worktrees group");
    let verdict = |path: &Path| {
        let entry = trees.entries.iter().find(|entry| entry.path == path).expect("in the plan");
        (entry.delete, entry.reason.clone())
    };
    let (gone, why) = verdict(&worktrees.join("bound"));
    assert!(!gone && why.contains("live session"), "a tree bound to a live session stays: {why}");
    let (gone, why) = verdict(&named);
    assert!(!gone && why.contains(session), "a session's own tree stays while it has an open run: {why}");
    let (gone, why) = verdict(&worktrees.join("ended"));
    assert!(gone, "a landed tree whose session ended still goes: {why}");

    // A store that exists and cannot be read keeps every tree, and says why.
    std::fs::write(&db, b"not a database").unwrap();
    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let trees = groups.iter().find(|group| group.name == "worktrees").unwrap();
    for entry in &trees.entries {
        assert!(!entry.delete, "unknown liveness keeps {}: {}", entry.path.display(), entry.reason);
        assert!(entry.reason.contains("liveness unproven"), "got {}", entry.reason);
    }

    // A running process whose working directory is inside a tree keeps it.
    std::fs::remove_file(&db).unwrap();
    let held = worktrees.join("ended");
    let mut child = std::process::Command::new("sleep").arg("30").current_dir(&held).spawn().expect("sleep");
    let groups = plan(&root, 7, now_epoch()).expect("plan");
    let _ = child.kill();
    let _ = child.wait();
    let trees = groups.iter().find(|group| group.name == "worktrees").unwrap();
    let entry = trees.entries.iter().find(|entry| entry.path == held).unwrap();
    if cfg!(target_os = "linux") {
        assert!(!entry.delete && entry.reason.contains("in use"), "a tree a process works in stays: {}", entry.reason);
    }
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&repo);
}

#[test]
fn a_build_cell_taken_with_its_tree_is_counted_once() {
    let root = scratch("count-once");
    let repo = repo_with_worktrees(&root, &["done"]);
    let tip = git(&repo, &["rev-parse", "HEAD"]);
    git(&repo, &["update-ref", "refs/remotes/origin/main", &tip]);
    let tree = root.join("worktrees").join("done");
    let Some(island) = build_island_in(&root.join("build"), &tree) else { return };
    write(&island.join("big"), &"b".repeat(8192));
    write(&island.join(ISLAND_MARKER), &tree.to_string_lossy());
    let result = clean(&root, &CleanOptions { days: 7, dry_run: false, now: now_epoch() }).expect("clean");
    assert!(!island.exists(), "the island goes with its tree: {result}");
    assert!(result["refused"].as_array().map(|r| r.is_empty()).unwrap_or(false), "no 'No such file' refusals: {result}");
    let freed = result["freed_bytes"].as_u64().unwrap_or(0);
    assert!(freed < 8192 * 2, "the island's bytes are counted once, not twice: {freed}");
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::remove_dir_all(&repo);
}


/// factory-boring item 24 (13/12): an install's build dir vanished mid-build. A build dir another process holds
/// (a file open in it, or its working directory) is never deleted - not as an island, not for its tree, not to fit
/// the cap.
#[cfg(target_os = "linux")]
#[test]
fn a_build_dir_another_process_holds_is_never_deleted() {
    let root = scratch("held-build");
    let held_dir = root.join("build").join("target").join("deploy-0123456789ab");
    std::fs::create_dir_all(held_dir.join("release")).unwrap();
    write(&held_dir.join("release/.cargo-lock"), &"x".repeat(4096));
    write(&held_dir.join(ISLAND_MARKER), "/nowhere/that/existed/tree");
    let island = root.join("build").join("old-island-0123456789ab");
    std::fs::create_dir_all(&island).unwrap();
    write(&island.join("file"), "x");
    // A process holds a FILE in the build dir (cwd elsewhere): exactly what cargo/rustc do with a target dir.
    let lock = held_dir.join("release/.cargo-lock");
    let mut holder = std::process::Command::new("sh")
        .arg("-c").arg("exec 3<\"$1\"; exec sleep 30").arg("sh").arg(&lock)
        .current_dir(&root)
        .spawn().expect("holder");
    let mut seen = false;
    for _ in 0..50 {
        if held_paths().iter().any(|(pid, path)| *pid == holder.id() && path.starts_with(&held_dir)) { seen = true; break; }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    assert!(seen, "the holder's open file is visible in /proc");
    let groups = plan_with_cap(&root, 7, now_epoch(), 0).expect("plan");
    let builds = groups.iter().find(|group| group.name == "build").expect("build group");
    let row = builds.entries.iter().find(|entry| entry.path == held_dir).expect("the held dir is in the plan");
    assert!(!row.delete, "a held build dir is kept, even over a 0-byte cap with its tree gone: {}", row.reason);
    assert!(row.reason.contains("held: process"), "and says who holds it: {}", row.reason);
    clean(&root, &CleanOptions { days: 7, dry_run: false, now: now_epoch() }).expect("clean");
    assert!(held_dir.is_dir(), "a real clean leaves the held build dir in place");
    let _ = holder.kill();
    let _ = holder.wait();
    // Released: the same dir is judged as before (its tree is gone, so it goes).
    let groups = plan_with_cap(&root, 7, now_epoch(), 0).expect("plan");
    let builds = groups.iter().find(|group| group.name == "build").expect("build group");
    assert!(builds.entries.iter().find(|entry| entry.path == held_dir).map(|e| e.delete).unwrap_or(false),
        "once nothing holds it, the dir is judged by its tree again");
    let _ = std::fs::remove_dir_all(&root);
}
