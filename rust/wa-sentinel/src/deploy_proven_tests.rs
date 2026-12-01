//! THE ARTIFACT ROW'S DOOR (Fable 30/11): `request deploy-proven` takes the sha and nothing else, and every refusal -
//! policy ask, unknown sha, already installed, backward - is named before any effect.

use super::*;

struct Env { restore: Vec<(&'static str, Option<std::ffi::OsString>)>, dir: PathBuf }
impl Env {
    fn new(label: &str) -> Env {
        let dir = std::env::temp_dir().join(format!("wa-deploy-proven-{}-{label}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("install")).unwrap();
        let mut env = Env { restore: Vec::new(), dir };
        env.set("WASM_AGENT_HOME", env.dir.join("home").to_string_lossy().to_string());
        env.set("WA_INSTALL_DIR", env.dir.join("install").to_string_lossy().to_string());
        env
    }
    fn set(&mut self, key: &'static str, value: String) {
        self.restore.push((key, std::env::var_os(key)));
        std::env::set_var(key, value);
    }
}
impl Drop for Env {
    fn drop(&mut self) {
        for (key, value) in self.restore.drain(..).rev() {
            match value { Some(v) => std::env::set_var(key, v), None => std::env::remove_var(key) }
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn git(dir: &Path, args: &[&str]) -> String {
    let out = std::process::Command::new("git").arg("-C").arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@e", "-c", "commit.gpgsign=false"]).args(args)
        .env_remove("GIT_DIR").env_remove("GIT_WORK_TREE").env_remove("GIT_INDEX_FILE").output().unwrap();
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

#[test]
fn deploy_proven_takes_the_sha_and_nothing_else() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let _env = Env::new("parse");
    let sha = "0123456789abcdef0123456789abcdef01234567";
    let args = |extra: &[&str]| -> Vec<String> { ["deploy-proven"].iter().chain(extra.iter()).map(|s| s.to_string()).collect() };
    for extra in [vec!["--sha", sha, "--reason", "x"], vec!["--sha", sha, "--force"], vec!["--sha", sha, "--if-no-pending"],
                  vec!["--sha", sha, "--session", "s"], vec!["--owner", "o"], vec!["--sha", "abc"], vec![]] {
        let error = request(&args(&extra)).expect_err("refused at the door");
        assert!(format!("{error:#}").contains("no request written"), "{extra:?}: {error:#}");
    }
    assert!(request(&["deploy".to_string(), "--sha".to_string(), sha.to_string()]).is_err(), "--sha belongs to deploy-proven only");
    assert!(std::fs::read_dir(sentinel_dir().join("requests")).map(|d| d.count()).unwrap_or(0) == 0, "no file was written");
    request(&args(&["--sha", sha])).expect("the sha alone is a request");
    let file = std::fs::read_dir(sentinel_dir().join("requests")).unwrap().next().unwrap().unwrap().path();
    let written: Value = serde_json::from_slice(&std::fs::read(file).unwrap()).unwrap();
    assert_eq!(written["verb"], json!("deploy-proven"));
    assert_eq!(written["sha"], json!(sha));
    assert_eq!(written["reason"], json!("artifact row 0123456789ab"), "the reason is the sentinel's own");
    let keys: Vec<&str> = written.as_object().unwrap().keys().map(String::as_str).collect();
    for key in &keys { assert!(["verb", "sha", "reason", "queued_at", "id"].contains(key), "unexpected field {key}: {written}"); }
    assert!(waits_for_idle("deploy-proven"), "it replaces the node, so it waits for idle");
}

#[test]
fn deploy_proven_refusals_are_named_before_any_effect() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let mut env = Env::new("admit");
    let sha = "0123456789abcdef0123456789abcdef01234567";
    // 1. No policy file: ask. An unreadable or misspelled one: ask.
    let ask = format!("{:#}", deploy_proven::admit(sha).unwrap_err());
    assert!(ask.contains("deploy_proven_policy_ask"), "{ask}");
    std::fs::create_dir_all(config_dir()).unwrap();
    std::fs::write(config_dir().join("deploy-policy"), "autoo\n").unwrap();
    assert!(format!("{:#}", deploy_proven::admit(sha).unwrap_err()).contains("deploy_proven_policy_ask"));
    std::fs::write(config_dir().join("deploy-policy"), "auto\n").unwrap();
    assert_eq!(deploy_proven::policy(), "auto");
    // 2. Not a sha.
    assert!(format!("{:#}", deploy_proven::admit("main").unwrap_err()).contains("deploy_proven_unknown_sha"));
    // 3. A fixture main A -> B, both proven, with the door's scripts; the node runs B.
    let remote = env.dir.join("remote.git");
    let author = env.dir.join("author");
    let canon = env.dir.join("canonical");
    git(&env.dir, &["init", "-q", "--bare", "-b", "main", &remote.to_string_lossy()]);
    git(&env.dir, &["clone", "-q", &remote.to_string_lossy(), &author.to_string_lossy()]);
    git(&author, &["checkout", "-q", "-B", "main"]);
    std::fs::create_dir_all(author.join("scripts/lib")).unwrap();
    let lib = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/lib/deploy-target.sh");
    std::fs::copy(&lib, author.join("scripts/lib/deploy-target.sh")).unwrap();
    std::fs::write(author.join("scripts/deploy.sh"), "exit 0\n").unwrap();
    std::fs::write(author.join("scripts/deploy-proven-run.sh"), "exit 0\n").unwrap();
    git(&author, &["add", "-A"]); git(&author, &["commit", "-q", "-m", "A"]);
    let a = git(&author, &["rev-parse", "HEAD"]);
    git(&author, &["commit", "-q", "--allow-empty", "-m", "B"]);
    let b = git(&author, &["rev-parse", "HEAD"]);
    git(&author, &["push", "-q", "origin", "main"]);
    git(&env.dir, &["clone", "-q", "-b", "main", &remote.to_string_lossy(), &canon.to_string_lossy()]);
    std::fs::create_dir_all(canon.join(".git/wa-factory")).unwrap();
    std::fs::write(canon.join(".git/wa-factory/artifacts.tsv"),
        format!("1\tbuilt\t{a}\tinstallable by download: yes\n2\tbuilt\t{b}\tinstallable by download: yes\n")).unwrap();
    let install = env.dir.join("install");
    std::fs::write(install.join("runtime-worktree.txt"), canon.to_string_lossy().as_bytes()).unwrap();
    std::fs::write(install.join("installed.txt"), format!("commit={b}\n")).unwrap();
    // Unknown installed commit: refused, named (Fable 30/11).
    std::fs::write(install.join("installed.txt"), "commit=unknown\n").unwrap();
    let unknown = format!("{:#}", deploy_proven::admit(&b).unwrap_err());
    assert!(unknown.contains("deploy_proven_installed_unknown"), "{unknown}");
    std::fs::remove_file(install.join("installed.txt")).unwrap();
    assert!(format!("{:#}", deploy_proven::admit(&b).unwrap_err()).contains("deploy_proven_installed_unknown"), "no record at all is unknown too");
    std::fs::write(install.join("installed.txt"), format!("commit={b}\n")).unwrap();
    let back = format!("{:#}", deploy_proven::admit(&a).unwrap_err());
    assert!(back.contains("deploy_proven_not_forward"), "backward is refused: {back}");
    let same = format!("{:#}", deploy_proven::admit(&b).unwrap_err());
    assert!(same.contains("deploy_proven_already_installed"), "{same}");
    // 4. Forward and proven: admitted, and the script is the PIN's, never the checkout's.
    std::fs::write(install.join("installed.txt"), format!("commit={a}\n")).unwrap();
    let (script, pin) = deploy_proven::admit(&b).expect("a proven sha ahead of the installed one is admitted");
    assert!(script.starts_with(&pin) && pin.to_string_lossy().contains("proven-pins"), "{}", script.display());
    // 5. Unproven: the row says no and the pin's library (no network: no check-release-complete in the fixture) agrees.
    std::fs::write(canon.join(".git/wa-factory/artifacts.tsv"), format!("1\tbuilt\t{a}\tinstallable by download: yes\n")).unwrap();
    let unproven = format!("{:#}", deploy_proven::admit(&b).unwrap_err());
    assert!(unproven.contains("deploy_proven_not_proven"), "{unproven}");
    env.set("WASM_AGENT_HOME", env.dir.join("home").to_string_lossy().to_string());
}

/// NO TEST SEAM IN THE INSTALL PATH'S ENVIRONMENT (Fable 30/11): a seam set in the sentinel's own environment is removed
/// from the run it starts; and the `paths` answer the trigger reads creates nothing.
#[test]
fn a_sentinel_started_run_never_inherits_a_seam_and_paths_writes_nothing() {
    let _lock = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let mut env = Env::new("seams");
    for seam in deploy_proven::SEAMS { env.set(seam, "/bin/true".to_string()); }
    let command = detached_command("bash", &["run.sh".to_string()], &deploy_proven::SEAMS).unwrap();
    let envs: Vec<(String, Option<String>)> = command.get_envs()
        .map(|(k, v)| (k.to_string_lossy().to_string(), v.map(|v| v.to_string_lossy().to_string()))).collect();
    for seam in deploy_proven::SEAMS {
        assert!(envs.contains(&(seam.to_string(), None)), "{seam} is removed from the child's environment: {envs:?}");
    }
    let script = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../scripts/deploy-proven-run.sh")).unwrap();
    assert!(script.contains("--seams-from-env"), "and the script reads seams only under the flag the sentinel never passes");
    let home = env.dir.join("fresh-home");
    env.set("WASM_AGENT_HOME", home.to_string_lossy().to_string());
    let paths = paths_json();
    assert_eq!(paths["box"].as_str().unwrap(), home.join(".wasm-agent/sentinel").to_string_lossy());
    assert!(!home.exists(), "asking where the box is creates nothing");
}
