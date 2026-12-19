//! A SPAWNED INSTALLER ALWAYS ENDS IN A VERDICT: installed, or failed with its own reason.
//!
//! MEASURED (23/11, this laptop): the deploy of `ffd2a0a5` was spawned at `1795475320` (22:28:40Z), the installer
//! refused it (`deploy: refused(component_proof_failed): the candidate binary did not answer a graph call through
//! the staged component; nothing installed`, `sentinel/deploy.out`), and it wrote none of the protocol files the
//! return engine needs - so `sentinel.log` says
//!
//!   1795475660  return-observation-problem    … cannot be observed: missing binding.json, ack.json, intent.json
//!   1795475960  return-observation-retired      … unchanged for 300s, so the directory was retired
//!
//! and then nothing: `installed.txt` still named `4425f670`, the box said `0 waiting`, and the same request had to
//! be made again by hand forty minutes later. A request is admitted to install; once an installer has been spawned
//! for it, "nothing happened" is not one of the outcomes it may have.
//!
//! This module is the file-only answer to "what became of that installer": the request's own queue record (which
//! names the commit it asked for and the reason it was asked), the install record beside the binary, and the
//! installer's own block in `deploy.out`. It performs nothing; the caller (`observation.rs`, the lane that decides
//! whether a protocol directory can still be observed) uses it in place of retiring a directory whose deploy
//! already ended.

use super::*;

/// What became of one spawned installer, from files only.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Outcome {
    /// The install record names the commit this request asked for.
    Installed,
    /// The installer wrote its own terminal line, and it was not a success: the sentence is that line.
    Uninstalled(String),
    /// No terminal line yet: it may be building, waiting for idle, or installing. Nothing may be claimed.
    Running,
}

/// The lines a run of `scripts/deploy.sh` ends with (its own words, not this module's).
///
/// A FAILURE IS ANY `deploy: … failed` LINE (factory-boring item 21, 13/12): `fail()` prints `deploy: <its
/// sentence>`, so a failure reads `deploy: upgrade.sh failed (exit 2); …` or `deploy: native code-mode shipping
/// build/readiness failed; nothing installed` - neither starts with `deploy: failed`, and the failed record said
/// only "nothing was installed" while the cause sat in deploy.out. Two progress lines also carry the word and are
/// not endings: `deploy: binary: …` (a download attempt the deploy recovers from) and `deploy: post-swap problem:`
/// (followed by `deploy: installed, with N problem(s)`).
fn is_terminal(line: &str) -> bool {
    let line = line.trim_start();
    line.starts_with("deploy: refused(")
        || line.starts_with("deploy: failed")
        || line.starts_with("deploy: installed")
        || line.starts_with("deploy: rolled back")
        || line.starts_with("deploy: nothing installed")
        || (line.starts_with("deploy: ")
            && line.contains("failed")
            && !line.starts_with("deploy: binary:")
            && !line.starts_with("deploy: post-swap problem"))
}

/// The installer's own capture (`sentinel/deploy.out`): every spawn writes its `--- deploy unit …` header and the
/// deploy's output there. MEASURED 13-14/12: the verdict read `sentinel.log`, which never holds a deploy block, so
/// every request failed as "no installer block for this request in sentinel.log" - including one whose block in
/// deploy.out ended `deploy: installed`.
fn installer_log() -> PathBuf {
    deploy_capture_path()
}

/// The deploy's last terminal line that is not a success, for request `id` - what `failed/<id>.json` carries as
/// `deploy_line`. None when the request has no block or its block ended in an install.
pub(crate) fn failure_line(id: &str) -> Option<String> {
    let record = std::fs::read(sentinel_dir().join("done").join(format!("{id}.json")))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())?;
    let reason = record["request"]["reason"].as_str().unwrap_or("").to_string();
    if reason.is_empty() { return None; }
    let log = std::fs::read_to_string(installer_log()).unwrap_or_default();
    match block(&log, &reason) {
        Some((_, Some(line))) if !line.starts_with("deploy: installed") => Some(line),
        _ => None,
    }
}

/// The installer's block for one request: from the last `--- deploy unit … reason <reason>` line to the end of the
/// log, and its terminal line if it has one.
///
/// The spelling the spawn writes is `--- deploy unit <unit> at <epoch> script <path> reason <reason>`
/// (`main.rs`, the deploy spawn), and the reason is the request's own - which is what makes this block findable
/// without a request id the installer never received.
fn block<'a>(log: &'a str, reason: &str) -> Option<(Vec<&'a str>, Option<String>)> {
    let needle = format!("reason {reason}");
    let mut start = None;
    for (index, line) in log.lines().enumerate() {
        if line.starts_with("--- deploy unit") && line.contains(&needle) {
            start = Some(index);
        }
    }
    let start = start?;
    let lines: Vec<&str> = log.lines().skip(start).collect();
    let terminal = lines.iter().rev().find(|line| is_terminal(line)).map(|line| line.trim().to_string());
    Some((lines, terminal))
}

/// Does the install record name this commit? The record is a commit, or a sentence saying why it names
/// none ("no install record at …"), and only the first can answer. Either side may be abbreviated (a deploy
/// records 12 characters, a request 40), so the shorter names the comparison.
fn names(installed: &str, commit: &str) -> bool {
    let commit = commit.trim();
    if commit.len() < 7 || !commit.bytes().all(|b| b.is_ascii_hexdigit()) { return false; }
    let installed = installed.trim();
    let hex = installed.bytes().take_while(|b| b.is_ascii_hexdigit()).count();
    if hex < 7 { return false; } // "no install record at /x" names no commit: unknown is not a yes
    let length = hex.min(commit.len()).min(40);
    installed[..length].eq_ignore_ascii_case(&commit[..length])
}

/// The verdict for one request, from three facts - the commit it asked for, the commit the install record names,
/// and the installer's log. Pure, so the decision is judged without a filesystem (installer_outcome_tests.rs).
pub(crate) fn verdict_of(target: &str, installed: &str, log: &str, reason: &str) -> Outcome {
    let target = target.trim();
    if target.is_empty() {
        return Outcome::Running; // no request, no verdict: unknown is not yes
    }
    // Installed first: the record is the fact an install leaves, and it is named by commit. It is POSITIVE
    // evidence only - a record that names another commit proves nothing here, and never fails the request by
    // itself; that is the installer's own block below. Caller: hand this the request's expected SHA when it
    // has one (verdict(id) does), never the advisory target that was recorded at request time.
    if names(installed, target) {
        return Outcome::Installed;
    }
    match block(log, reason) {
        // A TERMINAL LINE IS THE INSTALLER'S OWN VERDICT, and it outranks a build that has not reached the record
        // yet: `deploy: installed` is a success the record will name a moment later, and anything else is a
        // refusal whose sentence belongs in the request's failure.
        Some((_, Some(line))) if line.starts_with("deploy: installed") => Outcome::Installed,
        Some((_, Some(line))) => Outcome::Uninstalled(line),
        // No block: this log is not this request's (an older watcher, a rotated log). The install record still
        // answers "is it installed", and a target that is not the record's is not installed - said plainly, with
        // no claim about why.
        None => Outcome::Uninstalled(format!(
            "no installer block for this request in {}: the install record names {}",
            installer_log().display(),
            if installed.trim().is_empty() { "no commit" } else { installed.trim() }
        )),
        Some((_, None)) => Outcome::Running,
    }
}

/// The verdict for `id`, read from the files a sentinel has: its own queue record for the request, the install
/// record beside the installed binary, and the installer's log.
///
/// WHICH COMMIT THE REQUEST IS JUDGED BY (24/11). A protocol request carries two: `expected_sha`, the commit it
/// demanded (`--expected-sha`; deploy.sh revalidates it and installs nothing else), and `target_commit`, what a
/// deploy would have installed when the request was WRITTEN - advisory, and stale as soon as main moves. On
/// `work` the second was a host bundle's main seven days behind, so a request that installed exactly what it
/// demanded (`345e51be`) was judged against a commit it never mentioned (`74d48431`) and, with a rotated log,
/// failed. The demanded commit is read first; the recorded one answers only when no commit was demanded.
pub(crate) fn verdict(id: &str) -> Option<Outcome> {
    let record = std::fs::read(sentinel_dir().join("done").join(format!("{id}.json")))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())?;
    let request = record.get("request").cloned().unwrap_or(Value::Null);
    let target = request.get("expected_sha").and_then(Value::as_str)
        .or_else(|| request.get("target_commit").and_then(Value::as_str))
        .unwrap_or("")
        .to_string();
    let reason = request.get("reason").and_then(Value::as_str).unwrap_or("");
    let installed = deploy_outcome::installed_commit();
    let log = std::fs::read_to_string(installer_log()).unwrap_or_default();
    Some(verdict_of(&target, &installed, &log, reason))
}

/// THE RETRY THIS REQUEST IS OWED, as a command that can run.
///
/// MEASURED (24/11): the hint named the request's recorded target as `--expected-sha`, and `deploy.sh` refuses
/// an expected SHA that is not exactly HEAD and origin/main of its tree - so on `work` the hint read
/// `--expected-sha 74d48431 ...`, a command that could only be refused (`expected SHA is not exact
/// origin/main`). A hint therefore carries `--expected-sha` only when the request DEMANDED one and a deploy
/// would still take that commit; otherwise it asks for what this queue installs anyway - origin/main - with no
/// pin, and says which of the two absences it is.
fn retry_hint(request: &Value) -> String {
    let asked = request.get("reason").and_then(Value::as_str).unwrap_or("");
    let reason = asked.replace('\'', "");
    let expected = request.get("expected_sha").and_then(Value::as_str).unwrap_or("");
    let accepted = !expected.is_empty() && deploy_protocol::expected_sha_accepted(expected);
    let pin = if accepted { format!(" --expected-sha {expected}") } else { String::new() };
    // A REQUEST /update WROTE IS RE-ASKED WITH THE VERB THE PERSON USED (Fable, 24/11). /update prefixes its own
    // reason ("/update: …", lua/core/update.lua), so the hint can tell the two apart: a person who typed
    // /update must not be handed the sentinel's internal verb first, and must not have to know that
    // `request deploy` is what /update does. The same command, in the operator's own words, then the sentinel's
    // spelling for anyone scripting it.
    let command = if asked.trim_start().starts_with("/update") {
        format!("run wa update again (or: wa-sentinel request deploy --reason '{reason}'{pin})")
    } else {
        format!("re-request with: wa-sentinel request deploy --reason '{reason}'{pin}")
    };
    let why = if accepted {
        " - that commit is on origin/main and proven, so deploy.sh accepts it"
    } else if expected.is_empty() {
        " - no --expected-sha: this request demanded no commit, and a commit it only recorded when it was written is not a pin deploy.sh would accept"
    } else {
        " - no --expected-sha: the commit it demanded is not a proven commit on origin/main now, and deploy.sh refuses an expected SHA that is not"
    };
    format!("{command}{why}")
}

/// Did the installer ANSWER "not proven" (Fable 30/11)? Keyed on structure, never on its sentence: the exit code the
/// sentinel recorded for this request (`process-exit.json`, 75) or the outcome field deploy.sh wrote in this
/// request's own `result.json` (`"outcome":"not_proven"`). Either file missing or unreadable is a "no".
pub(crate) fn answered_not_proven(id: &str) -> bool {
    let dir = sentinel_dir().join("deploy-protocol").join(id);
    let read = |name: &str| std::fs::read(dir.join(name)).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    read("process-exit.json").is_some_and(|record| record["exit"]["code"] == json!(75))
        || read("result.json").is_some_and(|record| record["outcome"] == json!("not_proven"))
}

/// THE REQUEST A SPAWNED INSTALLER NEVER FINISHED ENDS HERE: `failed/` with the installer's own reason and one queue
/// record - never a retirement, never a silence, and NEVER A RE-QUEUE.
///
/// AN ANSWERED REQUEST IS NEVER ASKED AGAIN BY A SENTINEL (Fable 03/12, R7 ruling 1). MEASURED in the avell update
/// rehearsal 3 (run C1): a deploy request was refused in preflight ("canonical runtime binding refused"), the operator
/// then installed by hand, and the NEW sentinel that install started found the refused request's protocol directory,
/// called it `deploy-unobserved-failed`, parked it and replayed it in the same tick - an unasked redeploy of the
/// running commit, which overwrote the kept rollback pair with the install itself. A spawned installer ANSWERED its
/// request (it refused, or it ended): asking again is the operator's decision, said in the hint below, never the
/// sentinel's. Only a request that never reached an installer - one that failed at its hold bound
/// (`fail_held_request`) - is parked for the next quiet moment.
///
/// Idempotent: a request that already has a `failed/` record is not touched again.
pub(crate) fn fail_unobserved(id: &str, why: &str) -> Result<bool> {
    let done_path = sentinel_dir().join("done").join(format!("{id}.json"));
    let failed_path = sentinel_dir().join("failed").join(format!("{id}.json"));
    if failed_path.exists() {
        return Ok(false);
    }
    let record: Value = match std::fs::read(&done_path).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()) {
        Some(record) => record,
        None => return Ok(false),
    };
    let request = record.get("request").cloned().unwrap_or(Value::Null);
    if !request.is_object() {
        return Ok(false);
    }
    // NOT PROVEN IS AN ANSWER, NOT A FAILURE TO RETRY (Fable 30/11, option D item 4): the installer refused a sha with
    // no published artifact and named the newest proven one. Asking again cannot change that answer; the artifact
    // row is what triggers an install of a proven sha. Every other ending is an answer too (R7 ruling 1, above):
    // neither is re-queued, and the ordinary one carries the command that asks again.
    let not_proven = answered_not_proven(id);
    // THE DEPLOY'S OWN LAST WORD, copied (item 21): the reader of failed/ never has to search deploy.out.
    let deploy_line = failure_line(id);
    let why = match &deploy_line {
        Some(line) if !why.contains(line.as_str()) => format!("{why}; the deploy said: {line}"),
        _ => why.to_string(),
    };
    let retry = retry_hint(&request);
    let detail = if not_proven {
        format!("the installer answered and nothing was installed: {why}; not re-queued - a commit with no published artifact is installed when its artifact row triggers the deploy, not by asking again")
    } else {
        format!("the installer ended and nothing was installed: {why}; not re-queued - the installer answered this request, and an answered request is asked again only by the operator: {retry}")
    };
    wa_operation::atomic_json(&failed_path, &json!({
        "request": request, "ok": false, "phase": "unobserved", "detail": detail, "at": now_epoch(),
        "deploy_line": deploy_line
    }))?;
    queue::observe(&request, id, "failed", "unobserved", &detail);
    // ONE NOTICE, when the request named a session: the deploy-outcome record is the exactly-once path to it.
    if request.get("session").and_then(Value::as_str).map(|value| !value.is_empty()).unwrap_or(false) {
        let _ = deploy_outcome::open(id, &request);
        let _ = deploy_outcome::settle(id, "failed", &detail);
    }
    audit("deploy-unobserved-failed", id, &detail);
    say(&format!("deploy {id} failed without a verdict: {detail}"));
    Ok(true)
}
