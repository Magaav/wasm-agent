//! PROVING A MODULE: its declared tests, run against its own component IN THIS PROCESS.
//!
//! WHY THIS IS A THIN LAYER AND NOT A WASMTIME PROJECT. The node already loads an MCP component and answers one
//! request in-process - `wa_kernel_runtime::components::mcp` - with the component's own manifest as the grant, and it
//! is the same loader a served call takes (law 17: one owner for "how a component is run"). A proof that reimplemented
//! instantiation would be a second answer to that question, free to drift from the one the node uses. So a proof here
//! is: build the request a caller would send, hand it to that loader, and compare what came back with what the module
//! promises.
//!
//! WHERE THE TESTS COME FROM. The map's `tests` claim for the module (`"tests": ["fixtures/outbox/**"]`), never a
//! directory this file invents. It is a SEPARATE claim from path ownership on purpose: `fixtures/` belongs to one module
//! in the partition, while `fixtures/outbox/` is what proves `outbox`. A fixture is a test, not a source of the
//! artifact - putting one inside a component's crate moved that component's source promise and its pin (measured 08/12:
//! "outbox source changed and its pin did not").
//!
//! WHAT A FIXTURE IS. One JSON file among those tests: {name, tool, arguments, expect, why}. `expect` is a SUBSET of
//! the tool's own answer (objects recurse, arrays match length), so a fixture pins the promise, not the shape's clothing.
//!
//! THE PROOF KEY INCLUDES THE TESTS (the brief: impl + tests + imported interfaces). A record that ignored the fixtures
//! would stay green after a test changed - the false green this engine exists to prevent.
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::Digest as _;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

use crate::{pattern_matches, Map, Store};

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct Sandbox {
    #[serde(default)]
    pub into: Option<String>,
    #[serde(default)]
    pub files: std::collections::BTreeMap<String, String>,
}

/// One call in a scene: what to ask, never what to expect from it. A step that answers an error refuses the whole
/// fixture by name, because a setup that silently did nothing would make the pinned call look like a passing proof.
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Step {
    pub tool: String,
    #[serde(default)]
    pub arguments: serde_json::Value,
}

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
    /// A SANDBOX: a scratch directory seeded from the fixture and mounted where the component expects its state.
    /// Measured 08/12: graph reads a COMPILE-TIME `/graph/root` and keeps its db beside it, so no fixture could give it
    /// anything to index - and the same shape blocks every stateful module in the map. `into` names the manifest dir
    /// the files are written under (default: the manifest first one); every declared dir is mounted from the sandbox,
    /// writable, because a component that keeps state must be able to keep it.
    #[serde(default)]
    pub sandbox: Option<Sandbox>,
    /// A SCENE: calls run, in order, BEFORE the pinned call. Every remaining module in the map has a promise that
    /// needs state first (a memory row written, a graph indexed, a queue row leased), and a fixture that can only
    /// pin a pure answer cannot reach them: measured 08/12, five modules were pinnable and the other 119 were not.
    /// A step is {tool, arguments}; its ANSWER is discarded, because what a scene asserts is that the setup
    /// SUCCEEDED, and the thing being proved is still the fixture own tool and expect below it.
    #[serde(default)]
    pub steps: Vec<Step>,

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
    pub verdict: String,
    pub proof_key: String,
    pub tests: String,
    pub fixtures: usize,
    pub failed: usize,
    pub ms: u128,
    pub record: Option<PathBuf>,
    pub outcomes: Vec<Outcome>,
    /// True when this answer came from a record under the proof key: the fixtures did not run.
    pub cached: bool,
}

/// The files a module's `tests` claim names, from the tree's own file list. Empty means the module has declared nothing
/// that proves it, which `prove` refuses rather than reporting a vacuous green.
pub fn test_files(map: &Map, id: &str, tracked: &[String]) -> Vec<String> {
    let module = match map.get(id) {
        Some(module) => module,
        None => return Vec::new(),
    };
    let mut files: Vec<String> = tracked
        .iter()
        .filter(|path| module.tests.iter().any(|pattern| pattern_matches(pattern, path)))
        .cloned()
        .collect();
    files.sort();
    files
}

/// The fixtures among those files: every `.json` that parses as a fixture. A file that does not is refused by name - a
/// fixture silently skipped is a promise nobody checks.
pub fn load_fixtures(root: &Path, map: &Map, id: &str, tracked: &[String]) -> Result<Vec<(String, Fixture)>> {
    let mut out = Vec::new();
    for path in test_files(map, id, tracked) {
        if !path.ends_with(".json") {
            continue;
        }
        let full = root.join(&path);
        let text = fs::read_to_string(&full).with_context(|| format!("cannot read {}", full.display()))?;
        let fixture: Fixture = serde_json::from_str(&text)
            .with_context(|| format!("{path} is not a fixture (name, tool, expect)"))?;
        if fixture.name.trim().is_empty() || fixture.tool.trim().is_empty() {
            bail!("{path}: a fixture needs a name and a tool");
        }
        out.push((path, fixture));
    }
    Ok(out)
}

/// Is `expect` a subset of `actual`? Objects recurse by key; arrays must have the same length and match element by
/// element; anything else must be equal. This is what makes a fixture pin a promise without pinning every field.
pub fn matches(expect: &serde_json::Value, actual: &serde_json::Value) -> bool {
    // TWO MARKERS, for the promises a value cannot be pinned to. tz answers with the machine's time zone and the word
    // saying which source answered: the zone is data, not a constant, and the source is one of three. So a fixture may
    // say exactly what it means:
    //   {"$one_of": [a, b, c]}   the answer must be one of these
    //   {"$type": "string"}      the answer must be a string (its value is the machine's, not the fixture's)
    // Both are refused by name when malformed, never guessed at.
    if let serde_json::Value::Object(want) = expect {
        if want.len() == 1 {
            if let Some(options) = want.get("$one_of") {
                if let Some(list) = options.as_array() {
                    return list.iter().any(|option| matches(option, actual));
                }
                return false;
            }
            if let Some(kinds) = want.get("$type") {
                let named: Vec<&str> = match kinds {
                    serde_json::Value::String(kind) => vec![kind.as_str()],
                    serde_json::Value::Array(list) => list.iter().filter_map(serde_json::Value::as_str).collect(),
                    _ => Vec::new(),
                };
                let fits = |kind: &str| match kind {
                    "string" => actual.is_string(),
                    "number" => actual.is_number(),
                    "boolean" => actual.is_boolean(),
                    "object" => actual.is_object(),
                    "array" => actual.is_array(),
                    "null" => actual.is_null(),
                    _ => false,
                };
                return !named.is_empty() && named.iter().any(|kind| fits(kind));
            }
        }
    }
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
/// The manifest lists the env NAMES a component may read ("env": ["TZ"]) and the loader wants a map of name to value,
/// so the value comes from this process's environment - what a node does for a granted variable. An empty list is an
/// empty map; handing the loader [] is what made every fixture answer invalid_component_grant:env.
fn caps(dir: &Path, sandbox: Option<&Path>) -> (serde_json::Value, serde_json::Value) {
    let manifest = fs::read_to_string(dir.join("manifest.json")).unwrap_or_default();
    let parsed: serde_json::Value = serde_json::from_str(&manifest).unwrap_or(serde_json::Value::Null);
    let declared = parsed.get("capabilities").cloned().unwrap_or(serde_json::Value::Null);
    let mut env = serde_json::Map::new();
    if let Some(names) = declared.get("env").and_then(serde_json::Value::as_array) {
        for name in names.iter().filter_map(serde_json::Value::as_str) {
            // ONLY WHAT EXISTS: an unset host variable is not granted as an empty string, because "" is a value
            // the machine does not have and the loader refuses it by name. tz found this: it declares TZ, TZ is
            // unset on this node, and its fixture went red on invalid_component_grant:env until this line
            // stopped inventing one.
            if let Ok(value) = std::env::var(name) {
                env.insert(name.to_string(), serde_json::Value::String(value));
            }
        }
    }
    // A MANIFEST LISTS PATHS; A GRANT LISTS {host, guest, write}. Passing the manifest's strings through made the
    // loader refuse dirs by name - tz, which declares /etc, is the module that found it. Each path becomes a
    // read-only grant of itself, mounted at the same place, which is the least it can be.
    let mut dirs = Vec::new();
    // A SANDBOX MOUNTS HOST PATHS THE FIXTURE OWNS AT THE GUEST PATHS THE MANIFEST DECLARES: one scratch dir per
    // fixture, each declared path mounted into it, writable. Without a sandbox the old behaviour stands exactly -
    // each path mounted as itself, read-only - so every existing fixture behaves as it did.
    if let Some(paths) = declared.get("dirs").and_then(serde_json::Value::as_array) {
        for path in paths.iter().filter_map(serde_json::Value::as_str) {
            match sandbox {
                Some(scratch) => {
                    let host = scratch.join(path.trim_start_matches('/').replace('/', "_"));
                    let _ = fs::create_dir_all(&host);
                    dirs.push(serde_json::json!({"host": host.to_string_lossy(), "guest": path, "write": true}));
                }
                None => dirs.push(serde_json::json!({"host": path, "guest": path, "write": false})),
            }
        }
    }
    let dirs = serde_json::Value::Array(dirs);
    (serde_json::Value::Object(env), dirs)
}

/// Run one fixture against the component and say what happened. The comparison is against the tool's OWN answer: MCP
/// wraps it in content blocks, and the tool's object is `structuredContent`, so the wrapper is unwrapped here once.
/// A scratch directory for one fixture: seeded from the fixture sandbox, mounted where the component expects its
/// state, and removed when the call is done. The name is derived from the fixture name so two fixtures in one run
/// never share a directory, and a leftover directory from a killed run can never be read as this fixture state.
fn sandbox_scratch(fixture: &Fixture) -> Option<PathBuf> {
    let sandbox = fixture.sandbox.as_ref()?;
    let safe: String = fixture.name.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect();
    let root = std::env::temp_dir().join(format!("wa-fixture-{}-{safe}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(&root).ok()?;
    // the files go under the mount the fixture names, else the manifest first declared dir
    let into = sandbox.into.clone().unwrap_or_default();
    let base = if into.is_empty() { root.clone() } else { root.join(into.trim_start_matches('/').replace('/', "_")) };
    for (name, text) in &sandbox.files {
        let target = base.join(name.trim_start_matches('/'));
        if let Some(parent) = target.parent() { let _ = fs::create_dir_all(parent); }
        let _ = fs::write(&target, text);
    }
    Some(root)
}
pub fn run_one(component: &str, fixture: &Fixture, dir: &Path) -> Outcome {
    run_one_with(component, fixture, dir, None)
}

/// [`run_one`] with the component directory named explicitly. A process-wide `WA_COMPONENTS_DIR` is
/// what verify used to set, and a global set by one caller races every other caller in the same
/// process; the directory travels in the request instead.
pub fn run_one_with(component: &str, fixture: &Fixture, dir: &Path, components: Option<&Path>) -> Outcome {
    // A FIXTURE MAY HAVE BOTH: a sandbox (what the component can see) and a scene (what must happen before the
    // pinned call). The sandbox is built first so the scene steps already see the seeded tree - a step that runs
    // before the mount would be proving something about a directory the component does not have.
    let scratch = sandbox_scratch(fixture);
    let (env, dirs) = caps(dir, scratch.as_deref());
    for (at, step) in fixture.steps.iter().enumerate() {
        let request = serde_json::json!({
            "component": component,
            "action": "call",
            "tool": step.tool,
            "arguments": step.arguments,
            "env": env,
            "dirs": dirs,
            "components_dir": components.map(|path| path.display().to_string()),
            "timeout_seconds": 30,
        });
        let answer = wa_kernel_runtime::components::mcp(&request);
        let issued = answer.get("tool_call_issued").and_then(serde_json::Value::as_bool).unwrap_or(false);
        let ok = answer.get("ok") == Some(&serde_json::Value::Bool(true)) && issued;
        if !ok {
            let detail = format!(
                "the scene step {} ({}) did not happen: {} ({}) - a fixture whose setup failed is not a pass",
                at + 1,
                step.tool,
                answer.get("error").and_then(serde_json::Value::as_str).unwrap_or("no error named"),
                answer.get("phase").and_then(serde_json::Value::as_str).unwrap_or("?")
            );
            if let Some(root) = &scratch { let _ = fs::remove_dir_all(root); }
            return Outcome { fixture: fixture.name.clone(), ok: false, detail, answer: serde_json::Value::Null, expected: fixture.expect.clone() };
        }
    }
    let request = serde_json::json!({
        "component": component,
        "action": "call",
        "tool": fixture.tool,
        "arguments": fixture.arguments,
        "env": env,
        "dirs": dirs,
        "components_dir": components.map(|path| path.display().to_string()),
        "timeout_seconds": 30,
    });
    let answer = wa_kernel_runtime::components::mcp(&request);
    let issued = answer.get("tool_call_issued").and_then(serde_json::Value::as_bool).unwrap_or(false);
    let result = answer
        .get("result_json")
        .and_then(serde_json::Value::as_str)
        .map(|raw| serde_json::from_str::<serde_json::Value>(raw).unwrap_or(serde_json::Value::Null))
        .unwrap_or(serde_json::Value::Null);
    let tool_answer = result.get("structuredContent").cloned().unwrap_or_else(|| result.clone());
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
    if let Some(root) = &scratch { let _ = fs::remove_dir_all(root); }
    Outcome { fixture: fixture.name.clone(), ok, detail, answer: tool_answer, expected: fixture.expect.clone() }
}

/// Prove a module: its record if this engine already has one for this key, else digests -> tests -> fixtures ->
/// component -> a record under the proof key.
///
/// THE CACHE IS THE POINT OF THE KEY. The proof key already names the module's impl, its tests, its imported
/// interfaces and (through the prover below) the engine that would run them, so a record found under it is this
/// engine's answer FOR THIS INPUT: answering from it is not a shortcut around the proof, it is the proof. \`refresh\`
/// runs the fixtures again and is the only way to spend that time twice.
/// THE KIND DISPATCH (plan section 20). `components::mcp` runs a component as a WASI Command - an MCP tool - so a
/// module whose manifest says `service` cannot be proved on this path: a service is a kernel-driven loop (queue, bus,
/// http) and this path's linker carries WASI alone. Naming it is the honest answer; letting it fail inside the linker
/// says "unknown import" and leaves the reader to guess which grant to add (measured 11/12: wa-whatsapp ->
/// `wa:queue/worker`, vision -> `wa:vision/assets`).
fn manifest_kind(root: &Path, map: &Map, id: &str) -> Option<String> {
    let module = map.modules.iter().find(|module| module.id == id)?;
    for path in &module.paths {
        let dir = path.strip_suffix("/**").unwrap_or(path);
        let file = root.join(dir).join("manifest.json");
        if let Ok(text) = fs::read_to_string(&file) {
            if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
                if let Some(kind) = value.get("kind").and_then(serde_json::Value::as_str) {
                    return Some(kind.to_string());
                }
            }
        }
    }
    None
}

pub fn prove(root: &Path, map: &Map, id: &str, toolchain: &str, store: &Store, refresh: bool) -> Result<Report> {
    let tracked = crate::tracked_files(root)?;
    // GIT OBJECT IDS, NOT 74.7 MB OF BYTES (08/12): the content path cost 700 ms of wall on every proof, of which the
    // fixtures were 15 ms. The ids path answers the same question in about 100 ms and is what the digest command
    // already uses; the judge below pins the two to ONE proof key, so this cannot change what a proof means.
    let ids = crate::inputs(root, None)?;
    if ids.dirty > 0 {
        bail!("prove: {} path(s) differ from git record, so there is no object id for them; a proof is of a commit or of a clean tree - commit, or use digest --allow-dirty to look at the bytes", ids.dirty);
    }
    // A SERVICE IS NOT A TOOL, and the refusal names itself (plan section 20, step (a)).
    if manifest_kind(root, map, id).as_deref() == Some("service") {
        bail!(
            "service_not_yet_supported: {id} is a service (kind: service); this prover runs tool components only - its \
             linker carries WASI alone, while a service's world needs the wa:kernel hosts (queue, bus, http). The \
             harness for services is plan section 20, step (b): start it from the sandbox, enqueue one job, read the \
             settled answer."
        );
    }
    let mut interfaces: std::collections::BTreeMap<String, Option<String>> = std::collections::BTreeMap::new();
    for module in &map.modules {
        interfaces.insert(module.id.clone(), crate::interface_digest(root, map, &module.id, &tracked)?);
    }
    let key = crate::digests_for_inputs(root, map, id, &tracked, toolchain, &interfaces, &ids, false)?;
    let prover = crate::digests_for_inputs(root, map, "wa-engine", &tracked, toolchain, &interfaces, &ids, false)
        .map(|digests| digests.impl_digest)
        .unwrap_or_else(|_| toolchain.to_string());
    let mut tests = sha2::Sha256::new();
    tests.update(b"wa-tests-v1");
    for path in test_files(map, id, &tracked) {
        let content = fs::read(root.join(&path)).with_context(|| format!("cannot read {path}"))?;
        tests.update(path.as_bytes());
        tests.update(b"\0");
        tests.update(crate::digest_of(&content).as_bytes());
        tests.update(b"\n");
    }
    let tests_digest = format!("{:x}", tests.finalize());
    let proof_key = crate::digest_of(format!("{}{}", key.proof_key, tests_digest).as_bytes());

    if !refresh {
        if let Some(raw) = store.get("proofs", &proof_key)? {
            let record: serde_json::Value = serde_json::from_slice(&raw).unwrap_or(serde_json::Value::Null);
            let recorded_by = record.get("prover").and_then(|value| value.as_str()).unwrap_or("");
            if recorded_by == prover {
                let verdict = record.get("verdict").and_then(|value| value.as_str()).unwrap_or("red").to_string();
                return Ok(Report {
                    module: id.to_string(),
                    verdict,
                    proof_key: proof_key.clone(),
                    tests: tests_digest,
                    fixtures: record.get("fixtures").and_then(|value| value.as_u64()).unwrap_or(0) as usize,
                    failed: record.get("failed").and_then(|value| value.as_u64()).unwrap_or(0) as usize,
                    ms: 0,
                    record: Some(store.path_for_reading("proofs", &proof_key)),
                    outcomes: Vec::new(),
                    cached: true,
                });
            }
        }
    }

    let dir = root.join(map.get(id).and_then(|module| module.paths.first()).map(|pattern| pattern.trim_end_matches("/**")).context("module declares no directory pattern")?);
    let fixtures = load_fixtures(root, map, id, &tracked)?;
    if fixtures.is_empty() {
        bail!("{id} declares no fixtures in its tests claim: a module with nothing to prove is a module nobody checks");
    }
    let started = Instant::now();
    let outcomes: Vec<Outcome> = fixtures.iter().map(|(_, fixture)| run_one(id, fixture, &dir)).collect();
    let failed = outcomes.iter().filter(|outcome| !outcome.ok).count();
    let ms = started.elapsed().as_millis();
    let verdict = if failed == 0 { "green" } else { "red" };
    let record_value = serde_json::json!({
        "v": 1,
        "module": id,
        "proof_key": proof_key.clone(),
        "impl": key.impl_digest,
        "interface": key.interface,
        "tests": tests_digest,
        "toolchain": toolchain,
        "prover": prover,
        "verdict": verdict,
        "fixtures": fixtures.len(),
        "failed": failed,
        "ms": ms,
        "failures": outcomes.iter().filter(|outcome| !outcome.ok).map(|outcome| outcome.detail.clone()).collect::<Vec<String>>(),
    });
    store.put_over("proofs", &proof_key, record_value.to_string().as_bytes())?;
    let record = Some(store.path_for_reading("proofs", &proof_key));
    Ok(Report {
        module: id.to_string(),
        verdict: verdict.to_string(),
        proof_key,
        tests: tests_digest,
        fixtures: fixtures.len(),
        failed,
        ms,
        record,
        outcomes,
        cached: false,
    })
}
