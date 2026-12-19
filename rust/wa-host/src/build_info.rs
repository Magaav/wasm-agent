//! The binary's own identity: `wa --build-info` and `wa --contains <commit>`.
//!
//! WHY A COMMAND AND NOT A FILE. `installed.txt` is written by whoever installs, so it records a belief -
//! on 18/11 it said `commit=14963b6f` for bytes built from 8 commits that were on no landed branch, and the
//! node was replaced by a deploy that trusted it. The belief and the bytes came apart; only the bytes can
//! settle it. So the build identity is compiled in (`build.rs`) and reported here, and every install path
//! writes its record FROM this answer instead of from its own intention (`scripts/lib/install-record.sh`).
//!
//! WHY IT RUNS BEFORE EVERYTHING ELSE. The two callers that need it most run on a node that is broken or
//! being replaced: the rollback path (`scripts/rollback-node.sh`, which must work with no tree, no network
//! and no healthy node) and the ancestry guard in a deploy, which asks the RUNNING binary what it is before
//! replacing it. `main` therefore dispatches `--build-info` and `--contains` before the home directory, the
//! environment file, the database, the graph index and the interpreter are touched.
//!
//! `--contains` is the ancestry question answered from inside the binary: "does this build contain commit
//! X?" - yes, no, or unknown (older than the ancestry window this build carries, or a malformed id). A
//! release install has a binary and no checkout, so it is the only party that can answer; a tree install
//! asks git, which is the same question from the primary source (`scripts/lib/install-record.sh` is the one
//! place the verdict is decided).
include!(concat!(env!("OUT_DIR"), "/build_info.rs"));

/// How the commit was learned: `git` in this checkout, or `env` from a stamper that built another tree.
pub const COMMIT_SOURCE: &str = SOURCE;

/// The PRODUCT version: the number a person reads (`0.1.0`), owned by the tree's `VERSION` file and written by
/// `wa factory release` - never cargo's `CARGO_PKG_VERSION`, which is metadata and the same on every node.
///
/// WHY IT IS NOT THE IDENTITY (Victor, 18/11 vs 22/11): a version cannot tell two nodes apart - a hundred
/// commits can share it - so the NAME of a build stays `label()`. The version is the other half of the same
/// line: which release this is, and which bytes. Victor, 22/11: "make v0.1.0 be reflected into the entrance;
/// v1.0 is wrong. each release we add v0.1.0 then v0.1.1 and so on".
///
/// THE TREE THIS PROCESS RUNS NAMES IT FIRST (factory-steps-1-3 item A, measured 08/12). The release lane bumps
/// `M.PRODUCT_VERSION` in its own index commit, and that file is Lua: a Lua-only deploy installs it beside a kept
/// binary, so a value read only at build time went stale (`--version` said 0.1.6 under a 0.1.7 tree). The line is
/// read from the Lua tree in force - WASM_AGENT_LUA_ROOT, or the installed tree the loader verified - and the
/// build-time value answers only when no tree can be read (a rollback on a broken node).
pub fn product_version() -> String {
    if let Some(version) = crate::tree_product_version() {
        return version;
    }
    let text = PRODUCT_VERSION.trim();
    if text.is_empty() { "unknown".to_string() } else { text.to_string() }
}

/// `M.PRODUCT_VERSION = "x"` out of a build_identity.lua text - the same extraction build.rs uses.
pub fn parse_product_version(text: &str) -> Option<String> {
    let marker = "M.PRODUCT_VERSION";
    let at = text.find(marker)?;
    let rest = &text[at + marker.len()..];
    let start = rest.find('"')? + 1;
    let end = rest[start..].find('"')? + start;
    let value = rest[start..end].trim();
    if value.is_empty() { None } else { Some(value.to_string()) }
}

/// IS THIS NODE EVOLVING ITS OWN HARNESS? The `dev=` line of the identity document, and the only surface
/// that can answer it on a node whose interpreter will not start (docs/EVOLUTION-PLAN.md section 2).
///
/// THE SWITCH IS A NODE DEFAULT, so the record is a KEY=VALUE line in `<home>/.wasm-agent/env` written by
/// `/options dev on` (lua/core/dev_mode.lua): the value, the session that set it, and the time. This reader
/// says the same sentence in the same words as the Lua side, because two surfaces answering one question in
/// two vocabularies is how a node ends up in dev mode with nothing saying so. `--build-info` runs BEFORE the
/// home is resolved and before the env file is loaded (`main`, by design, because a rollback asks it on a
/// broken node), so the file is read here and `WASM_AGENT_HOME` is honoured first, exactly as `resolve_home`
/// would: a read that fails is "no default", never an error and never a guess.
pub const DEV_VALUE_KEY: &str = "WASM_AGENT_OPTIONS_DEV";
pub const DEV_AUTHOR_KEY: &str = "WASM_AGENT_OPTIONS_DEV_SET_BY";
pub const DEV_AT_KEY: &str = "WASM_AGENT_OPTIONS_DEV_AT";

fn dev_word(value: &str) -> Option<&'static str> {
    match value.trim().to_ascii_lowercase().as_str() {
        "on" | "1" | "true" | "yes" => Some("on"),
        "off" | "0" | "false" | "no" => Some("off"),
        _ => None,
    }
}

/// The last line for `key`, as the host's own loader reads the file. A quoted value is unquoted; a file that
/// is not there is the empty string and answers "no default".
fn dev_record(text: &str, key: &str) -> Option<String> {
    let mut found = None;
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') { continue; }
        let Some((name, value)) = line.split_once('=') else { continue };
        if name.trim() == key {
            found = Some(value.trim().trim_matches('"').trim_matches('\'').to_string());
        }
    }
    found
}

/// The line, from the env file's text and this process's value for the key (which the loader never lets the
/// file override, so a value that differs from the file's came from the environment).
pub fn dev_line_from(file_text: &str, env: Option<&str>) -> String {
    let file_word = dev_record(file_text, DEV_VALUE_KEY).and_then(|raw| dev_word(&raw).map(|word| (word, raw)));
    if let Some(word) = env.and_then(dev_word) {
        if !file_word.as_ref().is_some_and(|(from_file, _)| *from_file == word) {
            return format!("dev={word} (env)");
        }
    }
    match file_word {
        Some((word, _)) => {
            let author = dev_record(file_text, DEV_AUTHOR_KEY).unwrap_or_default();
            let at = dev_record(file_text, DEV_AT_KEY).unwrap_or_default();
            if author.is_empty() {
                format!("dev={word} (node default)")
            } else if at.is_empty() {
                format!("dev={word} (node default, set by session {author})")
            } else {
                format!("dev={word} (node default, set by session {author} at {at})")
            }
        }
        None => "dev=off (default)".to_string(),
    }
}

/// The same line, read from the node this process was started on.
pub fn dev_line() -> String {
    let home = std::env::var("WASM_AGENT_HOME").ok().filter(|home| !home.trim().is_empty())
        .or_else(|| std::env::var("HOME").ok())
        .unwrap_or_default();
    let home = home.trim().trim_end_matches('/');
    let text = if home.is_empty() { String::new() } else {
        std::fs::read_to_string(format!("{home}/.wasm-agent/env")).unwrap_or_default()
    };
    let env = std::env::var(DEV_VALUE_KEY).ok();
    dev_line_from(&text, env.as_deref())
}

/// The identity document, one `key=value` per line - the same shape `installed.txt` uses, so a record can
/// be written by copying fields and a reader needs no parser beyond `sed -n 's/^key=//p'`.
pub fn render() -> String {
    // WHICH TREE RUNS, and which bytes (Fable 25/11, lua-core-is-a-signed-part item 4): the installed Lua the
    // loader already verified, or "embedded" for the compiled-in copy. One call, no path guessing here.
    let (lua_tree, lua_tree_digest) = crate::lua_tree_report();
    format!(
        "version={}\ncommit={}\ntree={}\ndirty={}\nsource={}\nsource_shared={}\nbuilt_epoch={}\nancestors={}\nancestors_complete={}\nancestors_floor={}\nlua_tree={}\nlua_tree_digest={}\nterm_protocol={}\ndev={}\n",
        product_version(),
        if COMMIT.is_empty() { "unknown" } else { COMMIT },
        if TREE.is_empty() { "unknown" } else { TREE },
        DIRTY,
        COMMIT_SOURCE,
        SOURCE_SHARED,
        BUILT_EPOCH,
        ANCESTORS.len(),
        if ANCESTORS_COMPLETE { "true" } else { "false" },
        if ANCESTORS_FLOOR.is_empty() { "unknown" } else { ANCESTORS_FLOOR },
        lua_tree,
        if lua_tree_digest.is_empty() { "-" } else { lua_tree_digest.as_str() },
        // The terminal protocol of these bytes: `scripts/fleet-install.sh` swaps `wa` alone and compares this
        // with the `wa-term` beside the target before it replaces anything (console-stream-2, phase A).
        wa_capabilities::screen::term_protocol(),
        dev_line(),
    )
}

/// The ONE name for these bytes, and the only place it is composed.
///
/// The welcome box said `v0.1.0` because `lua/core/chat.lua` passed a literal, and `wa --version`
/// said the same because it printed the crate version - so every node claimed the version of the
/// source crate, whatever it had actually been built from (Victor, 18/11). A node's identity is its
/// commit: a release install is the binary of one commit, a dev build is another, and only the bytes
/// can say which.
///
/// A bare commit is unreadable on a terminal, and commit + the tree's state is the measurement the
/// 18/11 rollbacks were about, so:
///
///   `e5ba9089`        a clean build of that commit
///   `e5ba9089+dirty`  built from a tree with uncommitted changes - not the commit, and it says so
///   `unknown build`   the bytes cannot name a commit; NEVER a made-up number
///
/// A release tag (when the node was installed from one) and a pin are facts about the INSTALL rather
/// than about the bytes, so the caller that reads them appends them (`lua/core/build_identity.lua`).
/// This function stays answerable on a node with no tree, no home and no installed record, which is
/// where a rollback runs.
///
/// Everything that names this build reads it: the welcome box, `wa --version`, /health and the update
/// banner's installed side.
pub fn label() -> String {
    if COMMIT.is_empty() { return "unknown build".to_string(); }
    // Match the twelve hex digits required by publish-node-binaries.sh before upload.
    let short = &COMMIT[..COMMIT.len().min(12)];
    if DIRTY == "true" { format!("{short}+dirty") } else { short.to_string() }
}

/// The identity as an INSTALL knows it: the released name when this node was installed from one, the
/// pin it is held at when an operator pinned it, and otherwise the bytes' own label.
///
/// Both of those are records rather than facts about the bytes, which is exactly why they are read
/// here, once, and not inferred by each surface: `installed.txt`'s `binary_release` (written from
/// this same label by `scripts/lib/install-record.sh`) and the last active record in `pins.txt`.
/// A record that cannot be read changes nothing - the bytes' label stands, which is the answer that is
/// always true. The pin is shown as `<short> (pinned)`, so nobody has to know what a pin is to see
/// that this node is being held somewhere on purpose.
/// The short form of an id: the first eight CHARACTERS.
///
/// A pin's commit is text somebody wrote - a hand edit, a script, a non-ASCII paste - and slicing a
/// str by BYTES panics the moment the cut lands inside a character. label() can slice for short
/// because the commit it shortens is hex it read itself; this one cannot. Eight chars of a 40-char
/// hex id is the same string as eight bytes, and anything else is cut where a reader can see it.
pub fn short_id(id: &str) -> String {
    id.chars().take(8).collect()
}

/// A label AS A TERMINAL SHOWS IT: the one rule for the `v` a reader sees in front of it.
///
/// A commit label is prefixed (`v2104a4d8`); a `node-<sha12>` release tag and a label that already
/// carries its own `v` are printed as they are. MEASURED 24/11 on a machine installed from the public
/// channel: `wa --version` answered `wasm-agent v0.1.1 . vv0.1.1`, because `--version` prefixed a
/// label that was already the published release tag (`installed.txt`'s `release=v0.1.1`, written by
/// `scripts/linux/bootstrap.sh`). EVERY node `scripts/install.sh` installs is one of those, so every
/// one of them would have printed `vv0.1.2` after the next update - and nothing failed: a version line
/// is read by people, not by a check.
///
/// `lua/core/cli_view.lua`'s `with_v` is the same rule for the welcome box (a Lua surface cannot call
/// this function), and `scripts/test-version-prints-once.sh` holds both surfaces to one table of cases
/// against the binaries themselves.
pub fn display_label(label: &str) -> String {
    if label.starts_with('v') || label.starts_with("node-") {
        label.to_string()
    } else {
        format!("v{label}")
    }
}

/// Two ids that name the same commit: equal, or one a prefix of the other (both at least seven hex).
/// The records carry whatever the writer had - `git rev-parse --short` (7-8), the twelve `ship.sh`
/// printed, or a full 40 - so equality alone would call one commit two.
fn same_commit(left: &str, right: &str) -> bool {
    let clean = |value: &str| value.trim().to_ascii_lowercase();
    let (a, b) = (clean(left), clean(right));
    let looks_like_commit = |value: &str| value.len() >= 7 && value.chars().all(|c| c.is_ascii_hexdigit());
    if !looks_like_commit(&a) || !looks_like_commit(&b) { return false; }
    a.starts_with(&b) || b.starts_with(&a)
}

pub fn install_label(state: &std::path::Path, install: &std::path::Path, node_name: &str, node_id: &str) -> String {
    let base = label();
    let field = |path: &std::path::Path, key: &str| -> Option<String> {
        let text = std::fs::read_to_string(path).ok()?;
        text.lines()
            .filter_map(|line| line.trim().split_once('='))
            .find(|(name, _)| name.trim() == key)
            .map(|(_, value)| value.trim().to_string())
            .filter(|value| !value.is_empty())
    };
    // installed.txt lives IN the install directory (lua/core/update.lua's M.install_dir): ~/.local/bin
    // on Linux, or whatever WA_INSTALL_DIR names.
    let released = field(&install.join("installed.txt"), "binary_release")
        .or_else(|| field(&install.join("installed.txt"), "release"));
    let pin = std::fs::read_to_string(state.join("pins.txt")).ok()
        .and_then(|text| active_pin_for(&text, node_name, node_id));
    // WHAT THIS INSTALL RUNS, WHEN IT IS NOT WHAT THESE BYTES ARE (Fable, 24/11).
    //
    // MEASURED on this node after a scripts-only landing: installed.txt said `commit=fe108a8c` (the LUA TREE
    // that deploy installed - scripts/deploy.sh, 21/11) while `wa --version` and /health said `v9a0c589a`,
    // the binary's compile-time commit, because the fast path keeps the older binary beside the newer tree.
    // The one command Victor is told to check named a commit that does not hold what he runs. So when the
    // record's commit is not these bytes' own, the label names BOTH: the bytes first (they are what is
    // executing), then the tree this install put beside them.
    //
    // AND THE ONE FIELD THAT SAYS SO IS `lua_tree=`, not `commit=`. MEASURED shapes of the record
    // (`scripts/deploy.sh`): a Lua fast-path deploy writes `commit=` = the TREE and `lua_tree=` = the tree;
    // a prebuilt deploy writes `commit=` = the BINARY and `lua_tree=` = the tree it installed beside it; a
    // release install (the bootstrap) writes no `lua_tree=` at all. So "the tree is not the bytes" is
    // exactly `lua_tree=` present and different - read from `commit=` instead, an ordinary release record
    // (whose `commit=` names the release's source, not these bytes) grew a tree half it does not have, and
    // `scripts/test-version-prints-once.sh` says so by name.
    let tree = field(&install.join("installed.txt"), "lua_tree")
        .filter(|value| value != "unknown" && !COMMIT.is_empty() && !same_commit(value, COMMIT));
    let label = match (released, pin) {
        (_, Some(commit)) => format!("{} (pinned)", &commit[..commit.len().min(8)]),
        (Some(release), None) => release,
        (None, None) => base,
    };
    match tree {
        Some(tree) => format!("{label} \u{00b7} tree {}", &tree[..tree.len().min(12)]),
        None => label,
    }
}

/// The pin in force for THIS node, from the ledger's text - or None.
///
/// The rule is lua/core/pins.lua's, restated in one place because two languages read the same file:
///
///   * a record is a block of key=value lines, separated by blank lines, and a block may start at an
///     "id=" line without a blank line before it;
///   * the LAST record that names this node and states a state decides - an earlier one is superseded,
///     so a cleared pin does not keep a node labelled "(pinned)";
///   * a record names this node when its node= or node_id= equals this node's name or its id (the
///     ledger spells one and a request may carry the other).
///
/// IT PARSE THE BLOCK, NOT THE LINE ORDER. The previous reader walked the file line by line and kept
/// whatever commit= it saw, resetting on state= - so a commit= written ABOVE a state=cleared was
/// still taken as the active pin (the reset came too late), and a pin for ANOTHER node marked this one
/// "(pinned)". Both are one test each below.
fn active_pin_for(text: &str, node_name: &str, node_id: &str) -> Option<String> {
    let mut latest: Option<std::collections::BTreeMap<String, String>> = None;
    let mut current: std::collections::BTreeMap<String, String> = std::collections::BTreeMap::new();
    let mut flush = |record: &mut std::collections::BTreeMap<String, String>| {
        if record.is_empty() { return; }
        let names_this = {
            let want_name = node_name.trim();
            let want_id = node_id.trim();
            let have_node = record.get("node").map(|value| value.trim()).unwrap_or("");
            let have_id = record.get("node_id").map(|value| value.trim()).unwrap_or("");
            let mut named = false;
            if !want_name.is_empty() && (have_node == want_name || have_id == want_name) { named = true; }
            if !want_id.is_empty() && (have_id == want_id || have_node == want_id) { named = true; }
            named
        };
        if names_this && record.get("state").map(|value| !value.trim().is_empty()).unwrap_or(false) {
            let taken = std::mem::take(record);
            latest = Some(taken);
        } else {
            record.clear();
        }
    };
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() {
            flush(&mut current);
            continue;
        }
        // A new record can start without a blank line in front of it (the writer puts one, a hand
        // edit may not): an "id=" line after an id already seen begins the next block.
        if let Some((key, value)) = line.split_once('=') {
            let key = key.trim();
            if key == "id" && current.contains_key("id") { flush(&mut current); }
            current.insert(key.to_string(), value.trim().to_string());
        }
    }
    flush(&mut current);
    let record = latest?;
    // The LAST record naming this node decides, and it must SAY active: a state=cleared record is a
    // supersession, which is why it is the latest one found and still releases nothing.
    if record.get("state").map(|value| value.trim()) != Some("active") { return None; }
    let commit = record.get("commit").map(|value| value.trim()).unwrap_or("");
    if commit.is_empty() || commit == "unknown" { return None; }
    Some(commit.to_string())
}

/// The verdict of "does this build contain that commit".
#[derive(Debug, PartialEq, Eq)]
pub enum Contains {
    /// The commit is this build's commit, or one of its ancestors.
    Yes(String),
    /// The commit is not an ancestor - going to this build would lose it.
    No,
    /// The question cannot be answered from this build: no ancestry was embedded, or the id is not one.
    Unknown(&'static str),
}

/// Answer whether this build contains `spec`, which may be abbreviated (7+ hex characters): the records
/// written before full ids were the rule carry the 12 characters `ship.sh` printed.
pub fn contains(spec: &str) -> Contains {
    contains_in(spec, if COMMIT.is_empty() { "unknown" } else { COMMIT }, ANCESTORS, ANCESTORS_COMPLETE)
}

/// The rule, over data a test can hand it: does the build of `commit`, carrying `ancestors`, contain `spec`?
///
/// WHY THE LIST IS SEARCHED WHATEVER `complete` SAYS. MEASURED 21/11: a release binary of bfad4f8f refused to
/// install 7ddbfa98 - "the target binary cannot answer whether it contains 7ddbfa98" - while that commit was
/// in the binary's own embedded list, 42 commits down. The reader below answered Unknown for EVERY question
/// once the list was incomplete (`ancestors_complete=false`, which any build from a shallow clone reports),
/// without looking at the list it did carry. An incomplete list is incomplete at its BOTTOM: everything in
/// it is a fact, and "is this commit one of the ones I carry" is answered by looking. Only a
/// MISS needs the completeness, because only a miss is a claim about the history below the cut.
///
/// So a hit answers Yes from a partial window - the same certainty as a hit from a full one - and a miss
/// answers No only when the window is complete; otherwise it says the commit is below the window, and
/// --contains names where that window begins (ANCESTORS_FLOOR), which is what an operator can act on.
fn contains_in(spec: &str, commit: &str, ancestors: &[&str], complete: bool) -> Contains {
    let spec = spec.trim().to_ascii_lowercase();
    if spec.is_empty() { return Contains::Unknown("no_commit_named"); }
    if spec.len() < 7 { return Contains::Unknown("commit_too_short"); }
    if !spec.bytes().all(|b| b.is_ascii_hexdigit()) { return Contains::Unknown("commit_not_hex"); }
    // One candidate, two sources: the build own commit and the ancestors it carries.
    if commit != "unknown" && commit.starts_with(&spec) { return Contains::Yes(commit.to_string()); }
    // ANCESTORS is sorted at build time, so a prefix lands on the first entry at or after it.
    let at = ancestors.partition_point(|candidate| &candidate[..spec.len().min(candidate.len())] < spec.as_str());
    if let Some(candidate) = ancestors.get(at) {
        if candidate.starts_with(&spec) { return Contains::Yes(candidate.to_string()); }
    }
    if complete { return Contains::No; }
    if ancestors.is_empty() { return Contains::Unknown("no_ancestry_embedded"); }
    Contains::Unknown("below_ancestry_window")
}

/// `wa --contains <commit>` -> prints the verdict and returns the process exit code.
///
/// The exit code is the contract a script reads: 0 yes, 1 no, 2 unknown. `no` and `unknown` are different
/// answers and a caller that treats them as one would either block every install of an old release or
/// accept a silent downgrade.
pub fn contains_command(spec: &str) -> i32 {
    match contains(spec) {
        Contains::Yes(full) => {
            println!("contains=yes\ncommit={full}\nasked={}\nthis_build={}\n", spec.trim(), if COMMIT.is_empty() { "unknown" } else { COMMIT });
            0
        }
        Contains::No => {
            println!("contains=no\nasked={}\nthis_build={}\n", spec.trim(), if COMMIT.is_empty() { "unknown" } else { COMMIT });
            1
        }
        Contains::Unknown(reason) => {
            // A WINDOW WITH A BOTTOM SAYS WHERE IT BEGINS. "unknown" alone sent an operator to guess why a
            // release binary refused a commit the node was running; the floor is the one fact that makes the
            // answer actionable (install a build whose window reaches it, or deepen the checkout and ask again).
            if reason == "below_ancestry_window" {
                println!("contains=unknown\nreason={reason}\nasked={}\nthis_build={}\nancestors_floor={}\n",
                    spec.trim(), if COMMIT.is_empty() { "unknown" } else { COMMIT },
                    if ANCESTORS_FLOOR.is_empty() { "unknown" } else { ANCESTORS_FLOOR });
            } else {
                println!("contains=unknown\nreason={reason}\nasked={}\nthis_build={}\n", spec.trim(), if COMMIT.is_empty() { "unknown" } else { COMMIT });
            }
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The document is what every install record is written from, so its field names are a contract.
    #[test]
    fn render_names_every_field_the_records_read() {
        let document = render();
        for key in ["version=", "commit=", "tree=", "dirty=", "source=", "source_shared=", "built_epoch=", "ancestors=", "ancestors_complete=", "ancestors_floor=", "term_protocol=", "dev="] {
            assert!(document.lines().any(|line| line.starts_with(key)), "missing {key} in:\n{document}");
        }
        assert!(document.ends_with('\n'), "the document is line-oriented");
    }

    /// A SCRIPTS-ONLY INSTALL NAMES BOTH. MEASURED on this node, 24/11: installed.txt said
    /// `commit=fe108a8c` (the Lua tree the deploy installed) while `wa --version` and /health said
    /// `v9a0c589a`, the binary's compile-time commit - the fast path keeps the older binary beside the
    /// newer tree. The label names the bytes AND the tree when they differ, and nothing extra when they
    /// are one commit in two spellings.
    #[test]
    fn install_label_names_the_tree_when_the_bytes_are_older() {
        let root = std::env::temp_dir().join(format!("wa-build-info-label-{}", std::process::id()));
        let install = root.join("install");
        let state = root.join("state");
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&install).unwrap();
        std::fs::create_dir_all(&state).unwrap();
        let tree = "fe108a8c9d1e0b2a3c4d5e6f708192a3b4c5d6e7";
        std::fs::write(install.join("installed.txt"),
            format!("commit={tree}\nlua_tree={tree}\nlua_fast_path=1\n")).unwrap();
        if COMMIT.is_empty() || COMMIT == "unknown" {
            // A build that cannot name a commit must not invent one, and it has nothing to compare.
            assert_eq!(install_label(&state, &install, "", ""), "unknown build");
            let _ = std::fs::remove_dir_all(&root);
            return;
        }
        let label = install_label(&state, &install, "", "");
        assert!(label.contains(&format!("tree {}", &tree[..12])), "the label names the tree the install runs: {label}");
        assert!(label.contains(&COMMIT[..COMMIT.len().min(8)]), "and it still names the bytes: {label}");
        // The SAME commit, spelled short: one commit is not two.
        std::fs::write(install.join("installed.txt"),
            format!("commit={}\n", &COMMIT[..COMMIT.len().min(7)])).unwrap();
        let same = install_label(&state, &install, "", "");
        assert!(!same.contains("tree "), "a record naming these bytes adds no tree: {same}");
        // A record that names nothing, or says unknown, adds nothing either.
        std::fs::write(install.join("installed.txt"), "commit=unknown\n").unwrap();
        assert!(!install_label(&state, &install, "", "").contains("tree "));
        std::fs::write(install.join("installed.txt"), "").unwrap();
        assert!(!install_label(&state, &install, "", "").contains("tree "));
        let _ = std::fs::remove_dir_all(&root);
    }

    /// IS THIS NODE IN DEV MODE, AND WHO PUT IT THERE (docs/EVOLUTION-PLAN.md section 2): `--build-info`
    /// answers from the node's own env file, in the same words as `wa status`, without an interpreter.
    #[test]
    fn the_dev_line_names_the_value_and_who_set_it() {
        // No file, no environment: the node is not dev, and the line says which of the two it is not.
        assert_eq!(dev_line_from("", None), "dev=off (default)");
        assert_eq!(dev_line_from("WASM_AGENT_LLM_API_KEY=x\n", None), "dev=off (default)");
        // A value with no author is still a value: the words do not invent a session.
        assert_eq!(dev_line_from("WASM_AGENT_OPTIONS_DEV=on\n", None), "dev=on (node default)");
        // The record a flip writes: the value, the session, the time.
        let flipped = "WASM_AGENT_LLM_API_KEY=kept\nWASM_AGENT_OPTIONS_DEV=on\nWASM_AGENT_OPTIONS_DEV_SET_BY=d7026e19-ab12-4f0a-9d1e-2b3c4d5e6f70\nWASM_AGENT_OPTIONS_DEV_AT=2025-12-12T10:52\n";
        assert_eq!(dev_line_from(flipped, None),
            "dev=on (node default, set by session d7026e19-ab12-4f0a-9d1e-2b3c4d5e6f70 at 2025-12-12T10:52)");
        // Off is written the same way, so the node can never be left in dev mode silently.
        let written_back = "WASM_AGENT_OPTIONS_DEV=off\nWASM_AGENT_OPTIONS_DEV_SET_BY=s1\nWASM_AGENT_OPTIONS_DEV_AT=2025-12-12T11:04\n";
        assert_eq!(dev_line_from(written_back, None), "dev=off (node default, set by session s1 at 2025-12-12T11:04)");
        // A value that differs from the file's came from the environment (the loader never lets the file
        // overwrite the real environment), and one that agrees with it did not.
        assert_eq!(dev_line_from(written_back, Some("on")), "dev=on (env)");
        assert_eq!(dev_line_from(written_back, Some("off")),
            "dev=off (node default, set by session s1 at 2025-12-12T11:04)");
        assert_eq!(dev_line_from("", Some("1")), "dev=on (env)");
        // A word nobody understands is not "off": there is no default it can claim.
        assert_eq!(dev_line_from("WASM_AGENT_OPTIONS_DEV=maybe\n", None), "dev=off (default)");
        // The document carries the line, so every record written from it can be read back.
        let document = render();
        assert!(document.lines().any(|line| line.starts_with("dev=")), "no dev= in:\n{document}");
    }

    /// A build with no git and no stamp says unknown rather than inventing an identity.
    #[test]
    fn an_unstamped_build_never_claims_a_commit() {
        let document = render();
        let commit = document.lines().find_map(|line| line.strip_prefix("commit=")).unwrap();
        assert_eq!(commit.is_empty(), false);
        assert!(commit == "unknown" || commit.len() == 40, "commit must be a full id or unknown, got {commit}");
    }

    /// A HIT FROM A PARTIAL WINDOW IS A FACT. MEASURED 21/11: the release binary of bfad4f8f was asked about
    /// 7ddbfa98 - a commit it carried 42 down - and answered Unknown because its list came from a shallow clone.
    /// The list it did carry said yes; the only thing that was incomplete was the history BELOW the cut.
    #[test]
    fn a_commit_inside_a_partial_window_is_contained() {
        let older = "aaaa000000000000000000000000000000000001";
        let ours = "bbbb000000000000000000000000000000000002";
        let window = [older, ours];
        assert_eq!(contains_in(older, ours, &window, false), Contains::Yes(older.to_string()),
            "a commit the binary carries is contained, whether or not the window reaches the root");
        assert_eq!(contains_in(&older[..12], ours, &window, false), Contains::Yes(older.to_string()),
            "an abbreviated id lands on it too");
        assert_eq!(contains_in(ours, ours, &window, false), Contains::Yes(ours.to_string()),
            "and so is the build's own commit");
    }

    /// A MISS FROM A PARTIAL WINDOW IS NOT "NO". Below the cut the binary has no history, and answering "no"
    /// there is the verdict a deploy refuses on - it would refuse every install of an old release.
    #[test]
    fn a_miss_below_a_partial_window_is_unknown_and_a_full_one_is_no() {
        let window = ["aaaa000000000000000000000000000000000001", "bbbb000000000000000000000000000000000002"];
        let absent = "cccc000000000000000000000000000000000003";
        assert_eq!(contains_in(absent, window[1], &window, false), Contains::Unknown("below_ancestry_window"),
            "below a partial window the honest answer is unknown, and it names why");
        assert_eq!(contains_in(absent, window[1], &window, true), Contains::No,
            "a COMPLETE window that does not carry it is a real no");
        assert_eq!(contains_in(absent, "unknown", &[], false), Contains::Unknown("no_ancestry_embedded"),
            "and a build carrying no list at all is the other unknown");
    }

    #[test]
    fn a_malformed_id_is_unknown_rather_than_no() {
        assert_eq!(contains(""), Contains::Unknown("no_commit_named"));
        assert_eq!(contains("abc"), Contains::Unknown("commit_too_short"));
        assert_eq!(contains("zzzzzzzz"), Contains::Unknown("commit_not_hex"));
    }

    /// THE `v` IS DECIDED IN ONE PLACE, and a label that already names a release does not get a second
    /// one. The four shapes a label can have, as `install_label` composes them.
    #[test]
    fn a_label_is_prefixed_once() {
        assert_eq!(display_label("2104a4d8"), "v2104a4d8", "a commit label is prefixed");
        assert_eq!(display_label("2104a4d8+dirty"), "v2104a4d8+dirty", "dirty or not");
        assert_eq!(display_label("v0.1.1"), "v0.1.1",
            "a published channel release already carries its v - this was the doubled one");
        assert_eq!(display_label("node-7fa1b2c3d4e5"), "node-7fa1b2c3d4e5",
            "a node release tag is printed as it is");
        assert_eq!(display_label("abc12345 (pinned)"), "vabc12345 (pinned)",
            "a pin is a commit label with a word after it, and keeps the one v");
    }

    /// A pin for ANOTHER node does not mark this one "(pinned)" - the ledger is fleet-wide, and the
    /// reader used to take whatever commit= it saw last, whoever the record named.
    #[test]
    fn a_pin_for_another_node_is_not_this_node_pin() {
        let ledger = "schema=wasm-agent-pins/1
id=aaaa
node=work
node_id=deadbeef
kind=pin
state=active
commit=1111111111111111
reason=held

";
        assert_eq!(active_pin_for(ledger, "avell", "cafebabe"), None,
            "a pin naming another node must not label this one");
        assert_eq!(active_pin_for(ledger, "work", "").as_deref(), Some("1111111111111111"),
            "and the node it does name is the one marked");
        assert_eq!(active_pin_for(ledger, "", "deadbeef").as_deref(), Some("1111111111111111"),
            "a request that carries only the id still finds it");
    }

    /// State BEFORE commit is the order the Lua writer emits, and commit BEFORE state is what a hand
    /// edit may look like: a cleared record must not pin either way.
    #[test]
    fn a_cleared_record_pins_nothing_whatever_the_line_order() {
        let state_first = "id=aaaa
node=work
state=cleared
commit=1111111111111111

";
        assert_eq!(active_pin_for(state_first, "work", ""), None, "state=cleared before commit= clears");
        let commit_first = "id=aaaa
node=work
commit=1111111111111111
state=cleared

";
        assert_eq!(active_pin_for(commit_first, "work", ""), None, "state=cleared after commit= clears too");
        let active_first = "id=aaaa
node=work
commit=2222222222222222
state=active

";
        assert_eq!(active_pin_for(active_first, "work", "").as_deref(), Some("2222222222222222"),
            "an active record in either order is a pin");
    }

    /// The LAST record naming the node decides: a pin that was cleared and re-applied is active, and
    /// one that was re-applied and then cleared is not.
    #[test]
    fn the_last_record_for_this_node_wins() {
        let ledger = "id=a
node=work
state=active
commit=3333333333333333

id=b
node=work
state=cleared
commit=3333333333333333

";
        assert_eq!(active_pin_for(ledger, "work", ""), None, "the later clear supersedes the earlier pin");
        let again = "id=a
node=work
state=cleared
commit=3333333333333333

id=b
node=work
state=active
commit=4444444444444444

";
        assert_eq!(active_pin_for(again, "work", "").as_deref(), Some("4444444444444444"),
            "and re-applying it is a pin again");
    }

    /// A pin's id is cut by CHARACTERS, not bytes: a hand-edited or non-ASCII id used to panic the
    /// binary that reads it, which is the worst possible place for a panic (the label is composed
    /// before any Lua runs, on the rollback path).
    #[test]
    fn a_non_ascii_pin_id_is_shortened_without_panicking() {
        assert_eq!(short_id("0123456789abcdef"), "01234567");
        // Eight BYTES falls inside a character here: a byte slice would panic on the boundary.
        let wide = "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}";
        assert_eq!(short_id(wide).chars().count(), 8, "eight CHARACTERS, not eight bytes");
        assert_eq!(short_id(""), "");
    }

    /// A record that names no commit, or one that says unknown, is not a pin a reader may show.
    #[test]
    fn an_unknown_commit_is_not_a_pin() {
        let unknown = "id=a
node=work
state=active
commit=unknown

";
        assert_eq!(active_pin_for(unknown, "work", ""), None);
    }

    /// The question this command exists for: whether a candidate build contains the commit a node runs.
    /// The expected verdict is computed from the embedded data, so the test states the rule and not a
    /// hard-coded history.
    #[test]
    fn contains_answers_from_the_embedded_ancestry() {
        if COMMIT.is_empty() {
            assert_eq!(contains("deadbeefdeadbeef"), Contains::Unknown("no_ancestry_embedded"));
            return;
        }
        assert_eq!(contains(COMMIT), Contains::Yes(COMMIT.to_string()));
        assert_eq!(contains(&COMMIT[..12]), Contains::Yes(COMMIT.to_string()));
        // An id this history cannot contain: NO only when the ancestry this build carries is COMPLETE, which is
        // the verdict a deploy refuses on. From a truncated list (a shallow build clone) the same question is
        // UNKNOWN, because the commit may simply be below the cut - and "no" from an incomplete list is how every
        // install of an old release would have been refused.
        let absent = "0123456789abcdef0123456789abcdef01234567";
        if ANCESTORS_COMPLETE {
            assert_eq!(contains(absent), Contains::No);
        } else {
            assert_eq!(contains(absent), Contains::Unknown("below_ancestry_window"));
        }
    }
}
