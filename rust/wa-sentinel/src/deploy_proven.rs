//! THE ARTIFACT ROW TRIGGERS THE DEPLOY (Fable 30/11, option D): `request deploy-proven --sha S`, written by the release
//! lane into the box of a node listed in <git dir>/wa-factory/deploy-nodes.tsv once S's row says "installable by
//! download: yes". It carries the sha and nothing else - no owner, no session, no reason, no flags.
//!
//! WHAT THIS DOOR CAN DO IS BOUNDED, which is why it needs no signature (Fable 30/11): it installs only
//!   * a commit on origin/main that resolves to a PROVEN PIN (deploy_protocol::proven_root: the sentinel's own pinned
//!     worktree at S, never the tip's scripts) and that the pin's own library proves (artifacts.tsv / the release);
//!   * a signed artifact verified with the trusted keys - what deploy.sh installs; the lane signs only green shas;
//!   * FORWARD only: S must be strictly ahead of the installed commit;
//!   * on a node whose OWN policy file, <config>/deploy-policy, says `auto`. Missing means ask. No factory script
//!     writes that file (scripts/test-deploy-policy-guard.sh).
//! Each refusal (policy ask, unknown sha, not proven, backward, a pin older than this door) settles ONCE, named, and is
//! never re-queued: asking again cannot change the answer, and the next artifact row asks for the next sha.
//!
//! A node whose installed commit cannot be read is refused (deploy_proven_installed_unknown): unknown is never yes.
//!
//! The install itself is the pin's scripts/deploy-proven-run.sh, detached (it outlives the swap it causes): deploy.sh
//! --commit S, then /health must report S within the bound, or the node puts its previous build back by itself
//! (rollback-node.sh). Its verdict is <sentinel>/deploy-proven/<sha12>.json, which the lane reads into the row.

use super::*;

/// The node's own deploy policy: `auto` or `ask`. Anything else - a missing file, an unreadable one, a typo - is ask.
pub(crate) fn policy() -> &'static str {
    match std::fs::read_to_string(config_dir().join("deploy-policy")).map(|text| text.trim().to_ascii_lowercase()) {
        Ok(text) if text == "auto" => "auto",
        _ => "ask",
    }
}

pub(crate) fn result_path(sha: &str) -> PathBuf {
    sentinel_dir().join("deploy-proven").join(format!("{}.json", &sha[..sha.len().min(12)]))
}

/// Every check that needs no effect, in order; Ok is the script to run and its proven pin.
pub(crate) fn admit(sha: &str) -> Result<(PathBuf, PathBuf)> {
    let policy = policy();
    if policy != "auto" {
        bail!("deploy_proven_policy_ask: this node's deploy policy is {policy} ({}); a proven build is reported, never installed, here", config_dir().join("deploy-policy").display());
    }
    if sha.len() != 40 || !sha.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("deploy_proven_unknown_sha: {sha:?} is not a full commit sha");
    }
    let pin = deploy_protocol::proven_root(sha).map_err(|error| anyhow::anyhow!("deploy_proven_unresolved: {error:#}"))?;
    if !deploy_protocol::proven_at(&pin, sha) {
        bail!("deploy_proven_not_proven: {} has no release installable by download", &sha[..12]);
    }
    let installed = deploy_outcome::installed_commit();
    let installed_sha = installed.trim();
    // UNKNOWN IS NEVER YES (Fable 30/11): forward-only cannot be shown without the installed commit, so it is refused.
    if installed_sha.len() != 40 || !installed_sha.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("deploy_proven_installed_unknown: the installed commit cannot be read ({installed_sha}); forward-only cannot be shown, so nothing is installed");
    }
    {
        if installed_sha.eq_ignore_ascii_case(sha) {
            bail!("deploy_proven_already_installed: {} is what this node runs", &sha[..12]);
        }
        let ahead = quiet_command("git").arg("-C").arg(&pin).args(["merge-base", "--is-ancestor", installed_sha, sha])
            .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status().map(|s| s.success()).unwrap_or(false);
        if !ahead {
            bail!("deploy_proven_not_forward: {} is not ahead of the installed {}; this door moves forward only", &sha[..12], &installed_sha[..12]);
        }
    }
    let script = pin.join("scripts").join("deploy-proven-run.sh");
    if !script.is_file() {
        bail!("deploy_proven_pin_predates_door: {} has no scripts/deploy-proven-run.sh", &sha[..12]);
    }
    Ok((script, pin))
}

pub(crate) fn perform(request: &Value) -> Result<String> {
    let sha = request.get("sha").and_then(Value::as_str).unwrap_or("").to_ascii_lowercase();
    let id = request.get("id").and_then(Value::as_str).unwrap_or("");
    let (script, _pin) = admit(&sha)?;
    std::fs::create_dir_all(sentinel_dir().join("deploy-proven"))?;
    let reason = format!("artifact row {}", &sha[..12]);
    let (interpreter, script_arg) = shell_for(&script);
    let args = vec![script_arg, "--sha".into(), sha.clone(), "--request-id".into(), id.into(),
        "--result".into(), result_path(&sha).to_string_lossy().to_string(), "--port".into(), node_port().to_string(),
        "--install".into(), installed_binary().parent().map(Path::to_path_buf).unwrap_or_default().to_string_lossy().to_string()];
    start_deploy_detached_without(&script, &deploy_capture_path(), &reason, &interpreter, &args, &SEAMS)
}

/// The run script's test seams and bound. NO TEST SEAM IN THE INSTALL PATH'S ENVIRONMENT (Fable 30/11): the sentinel
/// starts the script with these removed, and the script honours them only under --seams-from-env, which the sentinel
/// never passes - so nothing in this process's environment decides what runs with install power.
pub(crate) const SEAMS: [&str; 4] = ["WA_DEPLOY_PROVEN_DEPLOY", "WA_DEPLOY_PROVEN_HEALTH", "WA_DEPLOY_PROVEN_ROLLBACK", "WA_DEPLOY_PROVEN_BOUND"];
