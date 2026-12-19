//! A SPAWNED INSTALLER ALWAYS ENDS IN A VERDICT, judged from the three files it leaves (23/11, G blocker).
//!
//! MEASURED: `ffd2a0a5`'s installer was spawned at 1795475320, refused the install
//! (`deploy: refused(component_proof_failed)`), wrote none of the protocol files, and the lane retired its directory
//! as unobservable - `installed.txt` still named `4425f670` and the box said `0 waiting` forty minutes later.

use super::*;
use installer_outcome::{verdict_of, Outcome};

const TARGET: &str = "ffd2a0a5dd92cf0133f35f3c02de28355867bf58";
const OLD: &str = "4425f670b48eae9449625702aa2ddfe7f1151ba9";
const REASON: &str = "land-quick deploy-hold-never-fails-our-load (ffd2a0a5)";

const MAIN: &str = "345e51be8f0a4b9c1d2e3f405162738495a6b7c8";
const STALE: &str = "74d48431a1b2c3d4e5f60718293a4b5c6d7e8f90";

/// A test's own sentinel home and install directory, both restored when it ends - the two stores `verdict(id)`
/// reads. Never the machine's own (the real box is `$HOME/.wasm-agent/sentinel`): a verdict judged against the
/// node's own records would be a claim about the machine, not about this code.
struct Fixture {
    dir: PathBuf,
    install: PathBuf,
    restore: Vec<(&'static str, Option<std::ffi::OsString>)>,
}

impl Fixture {
    fn new(label: &str) -> Fixture {
        let dir = std::env::temp_dir().join(format!("wa-installer-outcome-{}-{label}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let install = dir.join("install");
        std::fs::create_dir_all(&install).expect("fixture install directory");
        std::fs::create_dir_all(dir.join(".wasm-agent").join("sentinel").join("done")).expect("fixture box");
        let node = std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".wasm-agent").join("sentinel"));
        assert_ne!(Some(dir.join(".wasm-agent").join("sentinel")), node,
            "the fixture store must never be the node's own sentinel directory");
        let mut fixture = Fixture { dir, install, restore: Vec::new() };
        fixture.set("WASM_AGENT_HOME", fixture.dir.display().to_string());
        fixture.set("WA_INSTALL_DIR", fixture.install.display().to_string());
        fixture
    }

    fn set(&mut self, key: &'static str, value: String) {
        if !self.restore.iter().any(|(saved, _)| *saved == key) {
            self.restore.push((key, std::env::var_os(key)));
        }
        std::env::set_var(key, value);
    }

    fn state(&self) -> PathBuf {
        self.dir.join(".wasm-agent").join("sentinel")
    }

    /// The request in the lane `verdict` reads it from: `done/<id>.json`, as the sentinel writes it.
    fn done(&self, id: &str, request: Value) {
        let record = json!({"at": 1795475320u64, "ok": true, "phase": "spawned", "request": request});
        std::fs::write(self.state().join("done").join(format!("{id}.json")), record.to_string())
            .expect("fixture done record");
    }

    /// The installer's own log, at the path the verdict reads (`deploy.out`, the spawn's capture).
    fn log(&self, text: &str) {
        std::fs::write(self.state().join("deploy.out"), text).expect("fixture installer log");
    }

    /// `installed.txt` as the installer writes it (`commit=`), so the verdict reads the product's own file
    /// through the product's own reader (`deploy_outcome::installed_commit`).
    fn installed(&self, commit: &str) {
        std::fs::write(self.install.join("installed.txt"), format!("commit={commit}\nbranch=main\n"))
            .expect("fixture installed.txt");
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        for (key, value) in self.restore.drain(..) {
            match value {
                Some(value) => std::env::set_var(key, value),
                None => std::env::remove_var(key),
            }
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn log(body: &str) -> String {
    format!(
        "--- deploy unit wa-deploy-1795474000-42 at 1795474000 script /x/deploy.sh reason another landing\ndeploy: installed\n{body}"
    )
}

/// The refusal this mission measured, word for word from `sentinel/deploy.out`.
fn refused() -> String {
    log(&format!(
        "--- deploy unit wa-deploy-1795475320-1196761 at 1795475320 script /x/deploy.sh reason {REASON}\ndeploy: building\ndeploy: refused(component_proof_failed): the candidate binary did not answer a graph call through the staged component; nothing installed\n"
    ))
}

/// 1. Installed: the install record names the commit the request asked for - whatever the log says about earlier runs.
#[test]
fn an_install_that_reached_the_record_is_installed() {
    assert_eq!(verdict_of(TARGET, TARGET, &refused(), REASON), Outcome::Installed);
    assert_eq!(verdict_of(TARGET, "ffd2a0a5dd92", &log(""), REASON), Outcome::Installed,
        "an abbreviated record commit still names it");
}

/// 2. THE MEASURED CASE: the record still names the old commit and the installer's own block ends in a refusal.
#[test]
fn a_refused_installer_is_a_failure_with_its_own_sentence() {
    match verdict_of(TARGET, OLD, &refused(), REASON) {
        Outcome::Uninstalled(why) => {
            assert!(why.contains("refused(component_proof_failed)"), "the installer's own words: {why}");
            assert!(why.contains("nothing installed"), "including that nothing was installed: {why}");
        }
        other => panic!("a refused install is not {other:?}"),
    }
}

/// 3. Still running: a block with no terminal line yet is NOT a verdict - nothing is claimed about it.
#[test]
fn an_installer_with_no_terminal_line_is_still_running() {
    let running = log(&format!(
        "--- deploy unit wa-deploy-1795475320-1196761 at 1795475320 script /x/deploy.sh reason {REASON}\ndeploy: building\ndeploy: compiled 255 + 39 crate(s)\n"
    ));
    assert_eq!(verdict_of(TARGET, OLD, &running, REASON), Outcome::Running);
}

/// 4. The blocks are told apart by the REASON the request carries, not by position: the `installed` of an earlier
/// landing never answers for this one.
#[test]
fn an_earlier_installers_success_is_not_this_requests() {
    let only_other = "--- deploy unit wa-deploy-1-1 at 1 script /x/deploy.sh reason another landing\ndeploy: installed\n";
    match verdict_of(TARGET, OLD, only_other, REASON) {
        Outcome::Uninstalled(why) => assert!(why.contains("no installer block"), "{why}"),
        other => panic!("an absent block is not a success: {other:?}"),
    }
}

/// 5. A request with no target commit has no verdict at all: unknown is not yes.
#[test]
fn a_request_without_a_commit_claims_nothing() {
    assert_eq!(verdict_of("", OLD, &refused(), REASON), Outcome::Running);
}


/// 7. THE VERDICT IS JUDGED BY WHAT WAS DEMANDED (24/11). A protocol request carries two commits:
/// `expected_sha` - what it demanded, which `deploy.sh` revalidates and installs and nothing else - and
/// `target_commit`, what a deploy would have installed when the request was WRITTEN, which is advisory. On
/// `work` the second was a `host` bundle's main SEVEN DAYS BEHIND, while the installer built and installed
/// origin/main: a request that installed exactly what it demanded was judged against a commit it never
/// mentioned, and with a rotated log it failed. There is no log here at all - the record is the only evidence.
#[test]
fn an_expected_sha_outranks_the_recorded_target() {
    let fixture = Fixture::new("expected-first");
    let id = "1795475320000000000-4242-00000000000000000000";
    fixture.done(id, json!({"verb": "deploy", "id": id, "queued_at": 1795475320u64,
        "expected_sha": MAIN, "target_commit": STALE, "reason": REASON}));
    fixture.installed(MAIN);
    assert_eq!(installer_outcome::verdict(id), Some(Outcome::Installed),
        "the install record names what was demanded: this request installed");

    // ... and the same request is NOT satisfied by a record naming the advisory target instead: the record is
    // evidence only for the commit the request demanded.
    fixture.installed(STALE);
    match installer_outcome::verdict(id) {
        Some(Outcome::Uninstalled(why)) => assert!(why.contains("no installer block"), "said plainly: {why}"),
        other => panic!("a record naming another commit is not this request's install: {other:?}"),
    }
}

/// 8. THE SAME COMMIT AT TWO LENGTHS. A request's commit and the install record's are written by different
/// programs and may differ in length - a deploy records the short form, a request can carry either - so the
/// shorter names the comparison, in BOTH directions. Measured shape of the old comparison
/// (`target.starts_with(installed)`): a 12-character request against a 40-character record was "not
/// installed", which would fail a request for the commit it installed.
#[test]
fn a_record_and_a_request_naming_the_same_commit_at_different_lengths_are_installed() {
    let fixture = Fixture::new("lengths");
    let id = "1795475320000000000-4242-00000000000000000003";
    fixture.done(id, json!({"verb": "deploy", "id": id, "queued_at": 1795475320u64,
        "target_commit": &MAIN[..12], "reason": REASON}));
    fixture.installed(MAIN);
    assert_eq!(installer_outcome::verdict(id), Some(Outcome::Installed),
        "a short request and a full record name the same commit");
    fixture.installed(&MAIN[..12]);
    assert_eq!(installer_outcome::verdict(id), Some(Outcome::Installed),
        "and a short record against a full request does too");
}

/// 9. A RECORD THAT NAMES THE ADVISORY TARGET IS NOT A SUCCESS WHEN ANOTHER COMMIT WAS DEMANDED. Read through
/// the store (`verdict(id)`), which is where the two commits are told apart: the record names the target that
/// was recorded at request time, and the request demanded a different commit - so nothing was installed for
/// it. Without this the recorded target could MASK a wrong install: the record would match the advisory
/// commit and the verdict would say "installed" for a commit the request never asked for.
#[test]
fn a_record_naming_the_advisory_is_not_the_demanded_install() {
    let fixture = Fixture::new("advisory-masks");
    let id = "1795475320000000000-4242-00000000000000000002";
    fixture.done(id, json!({"verb": "deploy", "id": id, "queued_at": 1795475320u64,
        "expected_sha": MAIN, "target_commit": STALE, "reason": REASON}));
    fixture.installed(STALE);
    fixture.log(&refused());
    match installer_outcome::verdict(id) {
        Some(Outcome::Uninstalled(why)) => {
            assert!(why.contains("refused(component_proof_failed)"), "the installer's own words: {why}");
            assert!(!why.contains("installed: "), "not a success: {why}");
        }
        other => panic!("a record naming the advisory target is not the demanded install: {other:?}"),
    }
}

/// A \\`git\\` this fixture can drive: the retry hint asks the deploy tree a real question, so the tree is a
/// real repository.
fn git(root: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new("git")
        .arg("-C").arg(root).args(args)
        .env("GIT_AUTHOR_NAME", "wa-installer-outcome-test")
        .env("GIT_AUTHOR_EMAIL", "wa-installer-outcome-test@example.invalid")
        .env("GIT_COMMITTER_NAME", "wa-installer-outcome-test")
        .env("GIT_COMMITTER_EMAIL", "wa-installer-outcome-test@example.invalid")
        .output().expect("git");
    assert!(output.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8_lossy(&output.stdout).trim().to_string()
}

/// 10. THE RETRY HINT IS A COMMAND THAT CAN RUN. MEASURED (24/11): the hint named the request's recorded target
/// as \\`--expected-sha\\`, and \\`deploy.sh\\` refuses an expected SHA that is not exactly HEAD and origin/main
/// ("expected SHA is not exact origin/main") - so the hint on \\`work\\` offered \\`74d48431\\`, a command that could only
/// be refused. Three requests against one fixture repository:
///   * a demanded commit that IS origin/main - the hint carries \\`--expected-sha <that commit>\\`;
///   * a demanded commit main has moved past - no \\`--expected-sha\\`, and the hint says why;
///   * a legacy request that only RECORDED a target - never turned into a pin.
#[test]
fn the_retry_hint_never_offers_a_commit_deploy_sh_would_refuse() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let mut fixture = Fixture::new("retry-hint");
    let repo = fixture.dir.join("repo");
    std::fs::create_dir_all(&repo).expect("fixture repository");
    git(&repo, &["init", "-q"]);
    git(&repo, &["-c", "commit.gpgsign=false", "commit", "--allow-empty", "-q", "-m", "main"]);
    let first = git(&repo, &["rev-parse", "HEAD"]);
    git(&repo, &["update-ref", "refs/remotes/origin/main", &first]);
    fixture.set("WA_DEPLOY_ROOT", repo.display().to_string());
    // MOVED 30/11 (Fable, (iv), the commit that made --expected-sha "this exact proven sha"): deploy.sh now takes a
    // demanded commit that is ON origin/main and PROVEN, so the fixture proves `first` the way the factory does
    // (artifacts.tsv, read by the repository's own scripts/lib/deploy-target.sh). The rule this test pins is
    // unchanged: the hint never offers a pin deploy.sh would refuse.
    std::fs::create_dir_all(repo.join("scripts/lib")).expect("fixture lib dir");
    std::fs::copy(std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/lib/deploy-target.sh"),
        repo.join("scripts/lib/deploy-target.sh")).expect("deploy-target.sh");
    std::fs::create_dir_all(repo.join(".git/wa-factory")).expect("factory dir");
    std::fs::write(repo.join(".git/wa-factory/artifacts.tsv"),
        format!("1\tbuilt\t{first}\tnode-x in 9s; installable by download: yes\n")).expect("artifacts.tsv");

    let failed = |id: &str| -> Value {
        serde_json::from_slice(&std::fs::read(fixture.state().join("failed").join(format!("{id}.json")))
            .expect("failed record")).expect("failed json")
    };
    let refuse = |id: &str, request: Value| -> String {
        fixture.done(id, request);
        assert!(installer_outcome::fail_unobserved(id, "deploy: refused(component_proof_failed): nothing installed").unwrap());
        failed(id)["detail"].as_str().unwrap_or("").to_string()
    };
    let pins = |detail: &str, sha: &str| detail.contains(&format!("--expected-sha {sha}"));

    // 1. The demanded commit is on origin/main and proven: deploy.sh takes it, so the hint offers it.
    let detail = refuse("1795475320000000000-4242-00000000000000000010", json!({"verb": "deploy",
        "id": "1795475320000000000-4242-00000000000000000010", "queued_at": 1795475320u64,
        "expected_sha": first, "reason": REASON}));
    assert!(pins(&detail, &first), "the pin deploy.sh takes is offered: {detail}");
    assert!(detail.contains("on origin/main and proven"), "and it says the installer takes it: {detail}");

    // 2. main has moved on. The proven `first` is still taken (a proven commit behind the tip is the point), and the
    //    new tip, with no artifact, would be refused - so the hint does not name it.
    git(&repo, &["-c", "commit.gpgsign=false", "commit", "--allow-empty", "-q", "-m", "main moved on"]);
    let later = git(&repo, &["rev-parse", "HEAD"]);
    git(&repo, &["update-ref", "refs/remotes/origin/main", &later]);
    let detail = refuse("1795475320000000000-4242-00000000000000000015", json!({"verb": "deploy",
        "id": "1795475320000000000-4242-00000000000000000015", "queued_at": 1795475320u64,
        "expected_sha": first, "reason": REASON}));
    assert!(pins(&detail, &first), "a proven commit behind the tip is still a pin deploy.sh takes: {detail}");
    let detail = refuse("1795475320000000000-4242-00000000000000000011", json!({"verb": "deploy",
        "id": "1795475320000000000-4242-00000000000000000011", "queued_at": 1795475320u64,
        "expected_sha": later, "reason": REASON}));
    assert!(!pins(&detail, &later), "no pin the installer would refuse: {detail}");
    assert!(detail.contains("not a proven commit on origin/main now"), "and it says which absence it is: {detail}");

    // 3. A demanded commit at the wrong LENGTH is refused too ("expected SHA is not exact origin/main"): a pin
    //    is a full commit SHA, so an abbreviated one is never offered - even when it names what is main now.
    let detail = refuse("1795475320000000000-4242-00000000000000000012", json!({"verb": "deploy",
        "id": "1795475320000000000-4242-00000000000000000012", "queued_at": 1795475320u64,
        "expected_sha": &later[..12], "reason": REASON}));
    assert!(!pins(&detail, &later[..12]), "an abbreviated pin is refused by deploy.sh: {detail}");

    // 4. A legacy request recorded a target and demanded nothing: the record is not a pin.
    let detail = refuse("1795475320000000000-4242-00000000000000000013", json!({"verb": "deploy",
        "id": "1795475320000000000-4242-00000000000000000013", "queued_at": 1795475320u64,
        "target_commit": later, "reason": REASON}));
    assert!(!pins(&detail, &later), "a recorded target is not a demand: {detail}");
    assert!(detail.contains("demanded no commit"), "said plainly: {detail}");
    // 5. A REQUEST /update WROTE IS RE-ASKED WITH THE VERB THE PERSON USED (Fable, 24/11): /update prefixes its
    // own reason ("/update: …", lua/core/update.lua:475 and :860), so the hint leads with `wa update again` and
    // names the sentinel's door second. A person must not be handed the internal verb first.
    let detail = refuse("1795475320000000000-4242-00000000000000000014", json!({"verb": "deploy",
        "id": "1795475320000000000-4242-00000000000000000014", "queued_at": 1795475320u64,
        "expected_sha": first, "reason": "/update: deploy /srv/tree through the gate"}));
    assert!(detail.contains("run wa update again (or: wa-sentinel request deploy --reason '/update: deploy /srv/tree through the gate' --expected-sha "),
        "the product verb leads, and the sentinel's door follows it: {detail}");
    assert!(!detail.contains("re-request with:"), "and the internal verb is never the lead: {detail}");
    // Printed so the review reads the composed sentence, not a description of it (cargo test -- --nocapture).
    println!("retry hint for a /update request: {detail}");
}


/// 6. `fail_unobserved` ends the request where the operator and the landing both read it: `failed/` with the
/// reason and one queue record - once, not on every tick - and NOTHING is parked: a spawned installer answered
/// (Fable 03/12, R7 ruling 1), and an answered request is asked again only by the operator.
#[test]
fn a_spawned_installer_that_ended_without_a_verdict_fails_once_and_is_never_requeued() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let home = std::env::temp_dir().join(format!("wa-installer-outcome-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("sentinel/done")).unwrap();
    let previous = std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME", &home);

    let id = "1795474711497868497-2091036-00000000000000000000";
    let request = json!({"verb": "deploy", "id": id, "queued_at": 1795474711u64, "target_commit": TARGET,
        "reason": REASON});
    wa_operation::atomic_json(&sentinel_dir().join("done").join(format!("{id}.json")),
        &json!({"at": 1795475320u64, "ok": true, "phase": "spawned", "detail": "deploy started detached",
            "request": request})).unwrap();

    let why = "deploy: refused(component_proof_failed): the candidate binary did not answer a graph call; nothing installed";
    assert!(installer_outcome::fail_unobserved(id, why).unwrap(), "the first pass fails the request");
    let failed: Value = serde_json::from_slice(&std::fs::read(
        sentinel_dir().join("failed").join(format!("{id}.json"))).unwrap()).unwrap();
    assert_eq!(failed["phase"], json!("unobserved"), "the record says which phase ended it: {failed}");
    let detail = failed["detail"].as_str().unwrap_or("");
    assert!(detail.contains("nothing was installed"), "{detail}");
    assert!(detail.contains("not re-queued"), "the answer is said plainly: {detail}");
    assert!(detail.contains("run wa update again") || detail.contains("re-request with:"), "with the command that asks again: {detail}");
    assert!(!sentinel_dir().join("requeue").join(format!("{id}.json")).exists(),
        "and nothing is parked: an answered request is never re-queued by a sentinel");
    assert!(!installer_outcome::fail_unobserved(id, why).unwrap(),
        "a second pass does nothing: the record is the fact, and it is written once");

    match previous {
        Some(value) => std::env::set_var("WASM_AGENT_HOME", value),
        None => std::env::remove_var("WASM_AGENT_HOME"),
    }
    let _ = std::fs::remove_dir_all(&home);
}


/// 7. NOT PROVEN IS AN ANSWER (Fable 30/11, option D item 4), RECOGNISED BY ITS CODE: the installer refused a sha with no
/// published artifact and named the newest proven one. Asking again cannot change that, so the request fails once and is
/// NOT re-queued. What decides is structure - `"outcome":"not_proven"` in the request's own result.json, or exit 75 in
/// process-exit.json - never the sentence, which is for people: the same sentence with neither is re-queued as before.
#[test]
fn a_not_proven_answer_is_recognised_by_its_code_and_never_requeued() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let home = std::env::temp_dir().join(format!("wa-installer-outcome-np-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("sentinel/done")).unwrap();
    let previous = std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME", &home);
    let why = format!("deploy: refused(target_not_proven): ffd2a0a5dd92 has no release installable by download; the newest proven commit is {OLD} - ask for that one: --commit {OLD}, or --expected-sha {OLD} from a sentinel. Nothing was built.");
    let case = |n: u32, files: &[(&str, Value)]| -> (String, bool) {
        let id = format!("1795474711497868497-2091036-000000000000000000{n:02}");
        let request = json!({"verb": "deploy", "id": id, "queued_at": 1795474711u64, "expected_sha": TARGET, "reason": REASON});
        wa_operation::atomic_json(&sentinel_dir().join("done").join(format!("{id}.json")),
            &json!({"at": 1795475320u64, "ok": true, "phase": "spawned", "detail": "deploy started detached", "request": request})).unwrap();
        let dir = sentinel_dir().join("deploy-protocol").join(&id);
        std::fs::create_dir_all(&dir).unwrap();
        for (name, value) in files { wa_operation::atomic_json(&dir.join(name), value).unwrap(); }
        assert!(installer_outcome::fail_unobserved(&id, &why).unwrap(), "the request ends");
        let failed: Value = serde_json::from_slice(&std::fs::read(sentinel_dir().join("failed").join(format!("{id}.json"))).unwrap()).unwrap();
        (failed["detail"].as_str().unwrap_or("").to_string(), sentinel_dir().join("requeue").join(format!("{id}.json")).exists())
    };
    let (detail, requeued) = case(70, &[("result.json", json!({"verdict": "failed", "ok": false, "outcome": "not_proven", "newest_proven": OLD}))]);
    assert!(!requeued, "outcome=not_proven: nothing is parked to ask again ({detail})");
    assert!(detail.contains("not re-queued") && detail.contains(OLD), "said plainly, with the newest proven sha: {detail}");
    let (detail, requeued) = case(71, &[("process-exit.json", json!({"exit": {"wait_ok": true, "success": false, "code": 75}}))]);
    assert!(!requeued, "exit 75 alone is the same answer ({detail})");
    let (detail, requeued) = case(72, &[("result.json", json!({"verdict": "failed", "ok": false}))]);
    assert!(!requeued, "the sentence alone, with no field and no 75, is an ordinary refusal - answered too, so not re-queued either (R7 ruling 1) ({detail})");
    assert!(!detail.contains("artifact row"), "but it is not called a not-proven answer: {detail}");
    match previous {
        Some(value) => std::env::set_var("WASM_AGENT_HOME", value),
        None => std::env::remove_var("WASM_AGENT_HOME"),
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// 8. --expected-sha IS "THIS EXACT PROVEN SHA" (Fable 30/11, (iv)): a proven commit behind the tip is accepted, the
/// unproven tip is not, and a tree without scripts/lib/deploy-target.sh proves nothing. The library is the
/// repository's own, copied into a fixture whose main is A -> B, with A proven by the factory's artifacts.tsv.
#[test]
fn expected_sha_is_accepted_when_on_main_and_proven_not_when_it_is_the_tip() {
    let dir = std::env::temp_dir().join(format!("wa-expected-proven-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let run = |args: &[&str]| -> String {
        let out = std::process::Command::new("git").arg("-C").arg(&dir).args(args)
            .env_remove("GIT_DIR").env_remove("GIT_WORK_TREE").env_remove("GIT_INDEX_FILE")
            .output().unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    };
    run(&["init", "-q"]);
    run(&["-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "--allow-empty", "-m", "A"]);
    let a = run(&["rev-parse", "HEAD"]);
    run(&["-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "--allow-empty", "-m", "B"]);
    let b = run(&["rev-parse", "HEAD"]);
    run(&["update-ref", "refs/remotes/origin/main", &b]);
    assert!(!deploy_protocol::expected_sha_accepted_at(&dir, &a), "no library: nothing is proven");
    let lib = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/lib/deploy-target.sh");
    std::fs::create_dir_all(dir.join("scripts/lib")).unwrap();
    std::fs::copy(&lib, dir.join("scripts/lib/deploy-target.sh")).unwrap();
    std::fs::create_dir_all(dir.join(".git/wa-factory")).unwrap();
    std::fs::write(dir.join(".git/wa-factory/artifacts.tsv"),
        format!("1\tbuilt\t{a}\tnode-x in 9s; installable by download: yes\n")).unwrap();
    assert!(deploy_protocol::expected_sha_accepted_at(&dir, &a), "a proven commit behind the tip is accepted");
    assert!(!deploy_protocol::expected_sha_accepted_at(&dir, &b), "the unproven tip is not");
    assert!(!deploy_protocol::expected_sha_accepted_at(&dir, "not-a-sha"), "nor a name that is not a full sha");
    let _ = std::fs::remove_dir_all(&dir);
}

/// 9. NO UNPROVEN CODE RUNS WITH INSTALL POWER (Fable 30/11, read of d984e5e8b). A canonical checkout at the tip B, whose
/// deploy.sh would write a TIP marker, and a proven A behind it: the script the sentinel resolves for A is A's own, in a
/// pin outside the checkout, and running it never writes the TIP marker. With it, the two other rules of that read:
/// a remote one commit ahead of the local tracking ref is fetched, not refused; a checkout behind origin/main says
/// which of the two moved; and a proven sha that predates deploy-by-proof is refused naming the newest that supports it.
#[test]
fn the_sentinel_runs_the_proven_shas_script_never_the_tips() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let base = std::env::temp_dir().join(format!("wa-proven-pin-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&base).unwrap();
    let sh = |dir: &Path, args: &[&str]| -> String {
        let out = std::process::Command::new("git").arg("-C").arg(dir).args(["-c", "user.name=t", "-c", "user.email=t@e", "-c", "commit.gpgsign=false"]).args(args)
            .env_remove("GIT_DIR").env_remove("GIT_WORK_TREE").env_remove("GIT_INDEX_FILE").output().unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    };
    let remote = base.join("remote.git");
    let author = base.join("author");
    let canon = base.join("canonical");
    let marker = base.join("marker");
    sh(&base, &["init", "-q", "--bare", "-b", "main", &remote.to_string_lossy()]);
    sh(&base, &["clone", "-q", &remote.to_string_lossy(), &author.to_string_lossy()]);
    sh(&author, &["checkout", "-q", "-B", "main"]);
    let write_script = |label: &str| {
        std::fs::create_dir_all(author.join("scripts/lib")).unwrap();
        std::fs::write(author.join("scripts/deploy.sh"), format!("#!/bin/sh\necho {label} >> '{}'\n", marker.display())).unwrap();
    };
    write_script("OLD");
    sh(&author, &["add", "-A"]); sh(&author, &["commit", "-q", "-m", "P0: before deploy-by-proof"]);
    let p0 = sh(&author, &["rev-parse", "HEAD"]);
    write_script("A");
    std::fs::write(author.join("scripts/lib/deploy-target.sh"), "# deploy-by-proof\n").unwrap();
    sh(&author, &["add", "-A"]); sh(&author, &["commit", "-q", "-m", "A: proven"]);
    let a = sh(&author, &["rev-parse", "HEAD"]);
    write_script("TIP");
    sh(&author, &["add", "-A"]); sh(&author, &["commit", "-q", "-m", "B: the tip, reached rows only"]);
    sh(&author, &["push", "-q", "origin", "main"]);
    sh(&base, &["clone", "-q", "-b", "main", &remote.to_string_lossy(), &canon.to_string_lossy()]);
    std::fs::create_dir_all(canon.join(".git/wa-factory")).unwrap();
    std::fs::write(canon.join(".git/wa-factory/artifacts.tsv"), format!("1\tbuilt\t{p0}\tinstallable by download: yes\n2\tbuilt\t{a}\tinstallable by download: yes\n")).unwrap();
    let install = base.join("install");
    std::fs::create_dir_all(&install).unwrap();
    std::fs::write(install.join("runtime-worktree.txt"), canon.to_string_lossy().as_bytes()).unwrap();
    let previous = std::env::var_os("WA_INSTALL_DIR");
    std::env::set_var("WA_INSTALL_DIR", &install);

    // The remote moves one commit ahead; the canonical repository has not fetched it (normal at 10 landings an hour).
    write_script("C");
    sh(&author, &["add", "-A"]); sh(&author, &["commit", "-q", "-m", "C: published seconds ago"]);
    sh(&author, &["push", "-q", "origin", "main"]);

    let script = deploy_protocol::canonical_script(&a).expect("a proven sha behind a remote that moved is resolved, not refused");
    assert!(!script.starts_with(&canon) || script.components().any(|c| c.as_os_str() == "proven-pins"),
        "the script is in the proven pin, not the checkout: {}", script.display());
    assert!(script.to_string_lossy().contains("proven-pins"), "{}", script.display());
    let ran = std::process::Command::new("sh").arg(&script).status().unwrap();
    assert!(ran.success());
    let written = std::fs::read_to_string(&marker).unwrap_or_default();
    assert_eq!(written.trim(), "A", "the proven sha's own script ran");
    assert!(!written.contains("TIP") && !written.contains('C'), "the tip's copy never ran: {written:?}");

    // The fetch above moved origin/main to C; the checkout is still at B. Which of the two moved is said.
    let behind = deploy_protocol::canonical_script(&a).expect_err("a checkout behind origin/main is not at main");
    assert!(format!("{behind:#}").contains("is behind origin/main"), "{behind:#}");
    sh(&canon, &["merge", "-q", "--ff-only", "origin/main"]);

    let old = deploy_protocol::canonical_script(&p0).expect_err("a proven build without deploy-by-proof is refused");
    let old = format!("{old:#}");
    assert!(old.contains("proven_build_predates_deploy_by_proof"), "{old}");
    assert!(old.contains(&format!("newest proven that supports it: {a}")), "{old}");

    match previous {
        Some(value) => std::env::set_var("WA_INSTALL_DIR", value),
        None => std::env::remove_var("WA_INSTALL_DIR"),
    }
    let _ = std::fs::remove_dir_all(&base);
}

/// 9. THE runC/C1 SEQUENCE, SENTINEL SIDE (avell update rehearsal 3, R7; Fable 03/12 ruling 1). A deploy request is
/// spawned and REFUSED in preflight (no installer verdict line, no protocol files); a new sentinel starts and finds it.
/// Whatever wrote the park - this sentinel's own unobserved path, or an OLDER sentinel that parked it before this rule
/// existed (v0.1.3 does) - nothing goes back into the box: no `requests/<id>.json`, no `requeue/<id>.json`, so no
/// unasked redeploy can follow and overwrite the kept rollback pair. A park whose request was never spawned (it failed
/// at its hold bound: no `done/` record) is not touched by this rule.
#[test]
fn the_c1_sequence_never_requeues_an_answered_request() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let home = std::env::temp_dir().join(format!("wa-installer-outcome-c1-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let previous = std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME", &home);
    for sub in ["done", "requeue", "requests"] { std::fs::create_dir_all(sentinel_dir().join(sub)).unwrap(); }

    // The refused request, as run C1 left it: spawned (done/, phase spawned), and refused before any verdict.
    let id = "1796331353904341996-2769132-00000000000000000000";
    let reason = "/update: deploy /home/victor/wasm-agent-rt/wasm-agent through the gate";
    let request = json!({"verb": "deploy", "id": id, "queued_at": 1796331353u64,
        "target_commit": "3ac96c01ac3b3094b157032d093b7a7fccde99e4", "reason": reason});
    wa_operation::atomic_json(&sentinel_dir().join("done").join(format!("{id}.json")),
        &json!({"at": 1796331423u64, "ok": true, "phase": "spawned", "detail": "deploy started detached", "request": request})).unwrap();

    // (a) the starting sentinel's own path: the installer is unobserved, so the request fails - and is not parked.
    let why = "no installer block for this request in sentinel.log: the install record names 4ae76504a1b8";
    assert!(installer_outcome::fail_unobserved(id, why).unwrap(), "the refused request ends in failed/");
    assert!(!sentinel_dir().join("requeue").join(format!("{id}.json")).exists(), "the starting sentinel parks nothing");
    assert_eq!(super::replay_requeues(), 0, "and nothing goes back into the box");
    assert!(!sentinel_dir().join("requests").join(format!("{id}.json")).exists(), "no request: no unasked redeploy");

    // (b) the park an OLDER sentinel wrote before this rule (the v0.1.3 sentinel on avell still does): dropped by name.
    wa_operation::atomic_json(&sentinel_dir().join("requeue").join(format!("{id}.json")),
        &json!({"request": request, "detail": "parked by an older sentinel", "at": 1796331724u64})).unwrap();
    assert_eq!(super::replay_requeues(), 0, "an answered request parked by an older sentinel is not replayed");
    assert!(!sentinel_dir().join("requeue").join(format!("{id}.json")).exists(), "its parked copy is dropped");
    assert!(!sentinel_dir().join("requests").join(format!("{id}.json")).exists(), "and the box stays empty");
    let log = std::fs::read_to_string(log_path()).unwrap_or_default();
    assert!(log.contains("requeue-dropped-answered"), "the drop is said, never silent: {log}");

    // (c) a request that never reached an installer (failed at its bound: no done/ record) is not this rule's.
    let held = "1796331999000000000-1-00000000000000000000";
    wa_operation::atomic_json(&sentinel_dir().join("requeue").join(format!("{held}.json")),
        &json!({"request": {"verb": "deploy", "id": held, "reason": reason}, "detail": "failed at its bound", "at": 1796331999u64})).unwrap();
    let _ = super::replay_requeues();
    assert!(sentinel_dir().join("requeue").join(format!("{held}.json")).exists()
        || sentinel_dir().join("requests").join(format!("{held}.json")).exists(),
        "a held-bound park is kept or replayed, never dropped as answered");

    match previous {
        Some(value) => std::env::set_var("WASM_AGENT_HOME", value),
        None => std::env::remove_var("WASM_AGENT_HOME"),
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// 10. A PROTOCOL REQUEST THAT COMES BACK IS THE INTENT IT WAS (avell 07/12 14:20Z). The deploy for 2e9e37e08 failed at
/// its bound, was put back with "requeued"/"requeued_at" and a new "queued_at" written into it, and the protocol's own
/// intake refused it on every tick (unknown_intent_field; the immutable intent would have refused it next). The
/// request that goes back is byte for byte the one that was asked; that it came back is a file beside the box, which
/// is what makes the second failure terminal and what the second wait is measured from.
#[test]
fn a_protocol_request_that_comes_back_is_the_intent_it_was() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let home = std::env::temp_dir().join(format!("wa-installer-outcome-requeue-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let previous = std::env::var_os("WASM_AGENT_HOME");
    std::env::set_var("WASM_AGENT_HOME", &home);
    for sub in ["requeue", "requests"] { std::fs::create_dir_all(sentinel_dir().join(sub)).unwrap(); }

    let id = "1796652866287597032-1004593-00000000000000000000";
    let name = format!("{id}.json");
    let request = json!({"verb": "deploy", "id": id, "queued_at": 1796652866u64, "owner": "master",
        "expected_sha": "2e9e37e0808cd592ecf2667876ba320a33978e7d", "session": "2e30f771-b38d-496f-86ae-509295e5626e",
        "reason": "install release node-2e9e37e0808c"});
    deploy_protocol::validate(&request, id).expect("the request as asked is a valid intent");
    deploy_protocol::record(&request, id, "held", "held: the node is busy").expect("its intent is recorded");
    assert!(super::requeued_at(&request, id).is_none(), "a request that never came back says so");
    assert_eq!(super::request_queued_at(&request, id), 1796652866u64, "and its wait starts when it was asked");

    super::requeue_put_back(&name, &request).expect("it goes back into the box");
    let back: Value = serde_json::from_slice(&std::fs::read(sentinel_dir().join("requests").join(&name)).unwrap()).unwrap();
    assert_eq!(back, request, "the request in the box is the request that was asked, unchanged");
    deploy_protocol::validate(&back, id).expect("so the intake that refused it (unknown_intent_field) accepts it");
    deploy_protocol::record(&back, id, "queued", "requeued").expect("and the immutable intent still matches it");
    let at = super::requeued_at(&back, &name).expect("that it came back is recorded beside the box");
    assert!(at >= 1796652866u64, "with the moment it came back: {at}");
    assert_eq!(super::request_queued_at(&back, id), at, "its second wait is measured from then, not from the first ask");

    // The migration matcher: a legacy request an older sentinel stamped still answers "it came back".
    let stamped = json!({"verb": "deploy", "id": "1796331999000000000-1-00000000000000000000", "queued_at": 7u64,
        "requeued": true, "requeued_at": 9u64, "reason": "legacy"});
    assert_eq!(super::requeued_at(&stamped, "1796331999000000000-1-00000000000000000000"), Some(9));

    match previous {
        Some(value) => std::env::set_var("WASM_AGENT_HOME", value),
        None => std::env::remove_var("WASM_AGENT_HOME"),
    }
    let _ = std::fs::remove_dir_all(&home);
}

/// 21 (factory-boring, 13/12). THE FAILED RECORD CARRIES THE DEPLOY'S OWN LAST LINE. Measured: `failed/<id>.json` said
/// "no installer block for this request in sentinel.log … nothing was installed" while deploy.out's block for the
/// request ended `deploy: upgrade.sh failed (exit 2); …` - a line that did not start with `deploy: failed`.
#[test]
fn a_failed_record_copies_the_deploys_final_failed_line() {
    let fixture = Fixture::new("failed-line");
    let id = "1795475320000000000-4242-00000000000000000021";
    fixture.done(id, json!({"verb": "deploy", "id": id, "queued_at": 1795475320u64,
        "target_commit": TARGET, "reason": REASON}));
    fixture.installed(OLD);
    let line = "deploy: upgrade.sh failed (exit 2); its own output is in /x/deploy-upgrade.log";
    fixture.log(&log(&format!(
        "--- deploy unit wa-deploy-1795475320-1 at 1795475320 script /x/deploy.sh reason {REASON}\ndeploy: binary: node_release_unavailable (node_release_gh_failed)\ndeploy: building\n{line}\n"
    )));
    match installer_outcome::verdict(id) {
        Some(Outcome::Uninstalled(why)) => assert_eq!(why, line, "the verdict is the deploy's own failed line"),
        other => panic!("a deploy that ended in a failed line is not {other:?}"),
    }
    assert_eq!(installer_outcome::failure_line(id).as_deref(), Some(line));
    assert!(installer_outcome::fail_unobserved(id, "unobserved").unwrap());
    let record: Value = serde_json::from_slice(&std::fs::read(fixture.state().join("failed").join(format!("{id}.json")))
        .expect("failed record")).expect("failed json");
    assert_eq!(record["deploy_line"].as_str(), Some(line), "the record carries the line: {record}");
    assert!(record["detail"].as_str().unwrap_or("").contains(line), "and its detail says it: {record}");

    // A progress line that names a failure the deploy recovered from is not an ending.
    fixture.log(&log(&format!(
        "--- deploy unit wa-deploy-1795475320-2 at 1795475320 script /x/deploy.sh reason {REASON}\ndeploy: binary: node_release_unavailable (node_release_gh_failed)\ndeploy: building\n"
    )));
    assert_eq!(installer_outcome::verdict(id), Some(Outcome::Running));
}
