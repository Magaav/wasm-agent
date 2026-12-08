//! PROVING A MODULE: its fixtures, run against its own component IN THIS PROCESS.
//!
//! WHY THIS IS A THIN LAYER AND NOT A WASMTIME PROJECT. The node already loads an MCP component and answers one
//! request in-process - `wa_kernel_runtime::components::mcp` - with the component's own manifest as the grant, and it
//! is the same loader a served call takes (law 17: one owner for "how a component is run"). A proof that reimplemented
//! instantiation would be a second answer to that question, free to drift from the one the node uses. So a proof here
//! is: build the request a caller would send, hand it to that loader, and compare what came back with what the module
//! promises.
//!
//! WHAT A FIXTURE IS. One file beside the module, `<module>/fixtures/<name>.json`:
//!   {"name": "...", "tool": "validate", "arguments": {...}, "expect": {...}, "why": "one line"}
//! `expect` is a SUBSET of the tool's own answer: every key it names must be present with that value, and keys it
//! does not name are not constrained - so a fixture pins the promise, not the shape's whole clothing.
//!
//! WHAT A PROOF LEAVES. A record under the proof key in the content-addressed store: verdict, the fixtures' digests,
//! the component's sha256, the toolchain, and how long it took. A green record is never re-run for the same key
//! (scripts/check-module-map.mjs owns the partition; this file owns the record).
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

use crate::{digests, Map, Store};

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Fixture {
    pub name: String,
    pub tool: String,
    #[serde(default)]
    pub arguments: serde_json::Value,
    /// Every key named here must appear in the tool's own answer, with that value.
    pub expect: serde_json::Value,
    #[serde(default)]
    pub why: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Outcome {
    pub fixture: String,
    pub ok: bool,
    pub detail: String,
    pub answer: serde_json::Value,
    pub expected: serde_json::Value,
}

#[derive(Debug, Clone, Serialize)]
pub struct Report {
    pub module: String,
    pub component: String,
    pub proof_key: String,
    pub verdict: String,
    pub fixtures: usize,
    pub failed: usize,
    pub ms: u128,
    pub component_sha256: Option<String>,
    pub record: Option<PathBuf>,
    pub outcomes: Vec<Outcome>,
}

/// The module's own directory, from the map's first path pattern (`rust/components/outbox/**` -> `rust/components/outbox`).
pub fn module_dir(root: &Path, map: &Map, id: &str) -> Result<PathBuf> {
    let module = map.get(id).with_context(|| format!("no module {id} in the map"))?;
    let pattern = module
        .paths
        .iter()
        .find(|pattern| pattern.ends_with("/**"))
        .with_context(|| format!("module {id} declares no directory pattern (its fixtures need one)"))?;
    Ok(root.join(pattern.trim_end_matches("/**")))
}

/// A fixture is read strictly: a file that is not a fixture is refused by name, never skipped - a fixture silently
/// ignored is a promise nobody checks.
pub fn load_fixtures(dir: &Path) -> Result<Vec<Fixture>> {
    let fixtures_dir = dir.join("fixtures");
    if !fixtures_dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut paths: Vec<PathBuf> = fs::read_dir(&fixtures_dir)
        .with_context(|| format!("cannot read {}", fixtures_dir.display()))?
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().map(|ext| ext == "json").unwrap_or(false))
        .collect();
    paths.sort();
    let mut out = Vec::with_capacity(paths.len());
    for path in paths {
        let text = fs::read_to_string(&path).with_context(|| format!("cannot read {}", path.display()))?;
        let fixture: Fixture = serde_json::from_str(&text)
            .with_context(|| format!("{} is not a fixture (name, tool, expect)", path.display()))?;
        if fixture.name.trim().is_empty() || fixture.tool.trim().is_empty() {
            bail!("{}: a fixture needs a name and a tool", path.display());
        }
        out.push(fixture);
    }
    Ok(out)
}

/// Is `expect` a subset of `actual`? Objects recurse by key; arrays must have the same length and match element by
/// element; anything else must be equal. This is what makes a fixture pin a promise without pinning every field.
pub fn matches(expect: &serde_json::Value, actual: &serde_json::Value) -> bool {
    match (expect, actual) {
        (serde_json::Value::Object(want), serde_json::Value::Object(got)) => want
            .iter()
            .all(|(key, value)| got.get(key).map(|found| matches(value, found)).unwrap_or(false)),
        (serde_json::Value::Array(want), serde_json::Value::Array(got)) => {
            want.len() == got.len() && want.iter().zip(got.iter()).all(|(w, g)| matches(w, g))
        }
        (want, got) => want == got,
    }
}

/// The grant a fixture runs under: the module's own manifest capabilities, and nothing more.
///
/// The manifest lists the env NAMES a component may read ("env": ["TZ"]), and the loader wants a map of name to
/// value, so the value comes from this process's environment - which is what a node does for a granted variable. An
/// empty list is an empty map: outbox asks for no environment at all, and handing it [] is what made every fixture
/// answer invalid_component_grant:env.
fn caps(dir: &Path) -> (serde_json::Value, serde_json::Value) {
    let manifest = fs::read_to_string(dir.join("manifest.json")).unwrap_or_default();
    let parsed: serde_json::Value = serde_json::from_str(&manifest).unwrap_or(serde_json::Value::Null);
    let declared = parsed.get("capabilities").cloned().unwrap_or(serde_json::Value::Null);
    let mut env = serde_json::Map::new();
    if let Some(names) = declared.get("env").and_then(serde_json::Value::as_array) {
        for name in names.iter().filter_map(serde_json::Value::as_str) {
            let value = std::env::var(name).unwrap_or_default();
            env.insert(name.to_string(), serde_json::Value::String(value));
        }
    }
    let dirs = declared.get("dirs").cloned().unwrap_or_else(|| serde_json::json!([]));
    (serde_json::Value::Object(env), dirs)
}

/// Run one fixture against the component and say what happened. The comparison is against the tool's OWN answer
/// (`result_json`), which is the thing the fixture's `expect` describes.
pub fn run_one(component: &str, fixture: &Fixture, dir: &Path) -> Outcome {
    let (env, dirs) = caps(dir);
    let request = serde_json::json!({
        "component": component,
        "action": "call",
        "tool": fixture.tool,
        "arguments": fixture.arguments,
        "env": env,
        "dirs": dirs,
        "timeout_seconds": 30,
    });
    let answer = wa_kernel_runtime::components::mcp(&request);
    let issued = answer.get("tool_call_issued").and_then(serde_json::Value::as_bool).unwrap_or(false);
    let result = answer
        .get("result_json")
        .and_then(serde_json::Value::as_str)
        .map(|raw| serde_json::from_str::<serde_json::Value>(raw).unwrap_or(serde_json::Value::Null))
        .unwrap_or(serde_json::Value::Null);
    // MCP wraps a tool's answer in content blocks; the tool's own object is structuredContent. A fixture describes
    // THAT object, so the wrapper is unwrapped here once, in one place, rather than in every fixture.
    let tool_answer = result
        .get("structuredContent")
        .cloned()
        .unwrap_or_else(|| result.clone());
    let ok = answer.get("ok") == Some(&serde_json::Value::Bool(true)) && issued && matches(&fixture.expect, &tool_answer);
    let detail = if ok {
        format!("{} -> the promise holds", fixture.tool)
    } else if answer.get("ok") != Some(&serde_json::Value::Bool(true)) {
        format!(
            "{} could not run: {} ({})",
            fixture.tool,
            answer.get("error").and_then(serde_json::Value::as_str).unwrap_or("no error named"),
            answer.get("phase").and_then(serde_json::Value::as_str).unwrap_or("?")
        )
    } else {
        format!("{} answered, and the answer does not carry what the fixture expects: expected {} got {}", fixture.tool, fixture.expect, tool_answer)
    };
    Outcome { fixture: fixture.name.clone(), ok, detail, answer: tool_answer, expected: fixture.expect.clone() }
}

/// Prove a module: digests -> fixtures -> the component -> a record under the proof key.
pub fn prove(root: &Path, map: &Map, id: &str, toolchain: &str, store: &Store) -> Result<Report> {
    let tracked = crate::tracked_files(root)?;
    let all = digests(root, map, &tracked, toolchain)?;
    let key = all
        .iter()
        .find(|digests| digests.id == id)
        .with_context(|| format!("no digests for module {id}"))?
        .clone();
    // THE PROVER IS PART OF THE RECORD: a green proof is meaningful only for the engine that made it, and the
    // engine is a module in this map too. Its own impl digest is stamped in, and a record from another engine is
    // replaced rather than mistaken for this one.
    let prover = all
        .iter()
        .find(|digests| digests.id == "wa-engine")
        .map(|digests| digests.impl_digest.clone())
        .unwrap_or_else(|| toolchain.to_string());
    let dir = module_dir(root, map, id)?;
    let fixtures = load_fixtures(&dir)?;
    if fixtures.is_empty() {
        bail!("{} has no fixtures: a module with nothing to prove is a module nobody checks ({}/fixtures)", id, dir.display());
    }
    let started = Instant::now();
    let outcomes: Vec<Outcome> = fixtures.iter().map(|fixture| run_one(id, fixture, &dir)).collect();
    let failed = outcomes.iter().filter(|outcome| !outcome.ok).count();
    let ms = started.elapsed().as_millis();
    let verdict = if failed == 0 { "green" } else { "red" };
    let component_sha256 = outcomes.iter().find_map(|outcome| {
        outcome.answer.get("component_sha256").and_then(serde_json::Value::as_str).map(str::to_string)
    });
    let record_value = serde_json::json!({
        "v": 1,
        "module": id,
        "proof_key": key.proof_key,
        "impl": key.impl_digest,
        "interface": key.interface,
        "toolchain": toolchain,
        "verdict": verdict,
        "prover": prover,
        "fixtures": fixtures.len(),
        "failed": failed,
        "ms": ms,
        "fixture_digests": fixtures.iter().map(|fixture| {
            let text = serde_json::to_string(fixture).unwrap_or_default();
            crate::digest_of(text.as_bytes())
        }).collect::<Vec<String>>(),
        "failures": outcomes.iter().filter(|o| !o.ok).map(|o| o.detail.clone()).collect::<Vec<String>>(),
    });
    let bytes = record_value.to_string();
    let existing = store.get("proofs", &key.proof_key)?.and_then(|raw| String::from_utf8(raw).ok());
    let same_prover = existing
        .as_deref()
        .and_then(|text| serde_json::from_str::<serde_json::Value>(text).ok())
        .and_then(|value| value.get("prover").and_then(|stamped| stamped.as_str()).map(str::to_string))
        .map(|stamped| stamped == prover)
        .unwrap_or(false);
    let record = Some(if same_prover { false } else { store.put_over("proofs", &key.proof_key, bytes.as_bytes())? });
    let path = store.path_for_reading("proofs", &key.proof_key);
    Ok(Report {
        module: id.to_string(),
        component: id.to_string(),
        proof_key: key.proof_key,
        verdict: verdict.to_string(),
        fixtures: fixtures.len(),
        failed,
        ms,
        component_sha256,
        record: if record.unwrap_or(false) { Some(path) } else { Some(path) },
        outcomes,
    })
}
