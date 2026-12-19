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
use wa_kernel_runtime::components::{self, Installed};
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
    pub artifact_sha256: String,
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
    Ok(fixture_inputs(root, map, id, tracked)?.0)
}

/// Hash and parse the same read so a fixture replacement cannot populate the wrong key.
fn fixture_inputs(root: &Path, map: &Map, id: &str, tracked: &[String]) -> Result<(Vec<(String, Fixture)>, String)> {
    let mut tests = sha2::Sha256::new();
    tests.update(b"wa-tests-v1");
    let mut out = Vec::new();
    for path in test_files(map, id, tracked) {
        let full = root.join(&path);
        let content = fs::read(&full).with_context(|| format!("cannot read {}", full.display()))?;
        tests.update(path.as_bytes());
        tests.update(b"\0");
        tests.update(crate::digest_of(&content).as_bytes());
        tests.update(b"\n");
        if !path.ends_with(".json") {
            continue;
        }
        let fixture: Fixture = serde_json::from_slice(&content)
            .with_context(|| format!("{path} is not a fixture (name, tool, expect)"))?;
        if fixture.name.trim().is_empty() || fixture.tool.trim().is_empty() {
            bail!("{path}: a fixture needs a name and a tool");
        }
        out.push((path, fixture));
    }
    Ok((out, format!("{:x}", tests.finalize())))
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

#[derive(Deserialize)]
struct Caps {
    env: Vec<String>,
    dirs: Vec<String>,
}

/// The tree grants capabilities; the installed manifest independently limits them.
/// A missing installed manifest is {} to the general loader, not an attestation here.
fn capabilities(id: &str, manifest: &serde_json::Value) -> Result<Caps> {
    if manifest["name"] != id || manifest["kind"] != "mcp" {
        bail!("{id}: missing or mismatched MCP manifest");
    }
    serde_json::from_value(manifest["capabilities"].clone())
        .with_context(|| format!("{id}: invalid manifest capabilities"))
}

pub(crate) struct Candidate {
    installed: Installed,
    manifest: serde_json::Value,
    caps: Caps,
}

impl Candidate {
    pub(crate) fn load(id: &str, dir: &Path, components: &Path) -> Result<Self> {
        let path = dir.join("manifest.json");
        let manifest = serde_json::from_slice(&fs::read(&path)
            .with_context(|| format!("cannot read {}", path.display()))?)?;
        let caps = capabilities(id, &manifest)?;
        let installed = components::load_in(components, id)
            .with_context(|| format!("cannot load {id} from {}", components.display()))?;
        capabilities(id, &installed.manifest)?;
        Ok(Self { installed, manifest, caps })
    }

    pub(crate) fn run(&self, fixture: &Fixture) -> Outcome {
        match self.prepare(fixture) {
            Ok(outcome) => outcome,
            Err(error) => Outcome {
                fixture: fixture.name.clone(), ok: false, detail: format!("fixture setup: {error:#}"),
                answer: serde_json::Value::Null, expected: fixture.expect.clone(),
            },
        }
    }

    fn prepare(&self, fixture: &Fixture) -> Result<Outcome> {
        let scratch = fixture.sandbox.as_ref().map(sandbox_scratch).transpose()?;
        let mut dirs = Vec::new();
        for guest in &self.caps.dirs {
            if let Some(root) = &scratch {
                let host = root.0.join(guest.trim_start_matches('/').replace('/', "_"));
                fs::create_dir_all(&host)?;
                dirs.push(serde_json::json!({"host": host, "guest": guest, "write": true}));
            } else {
                dirs.push(serde_json::json!({"host": guest, "guest": guest, "write": false}));
            }
        }
        // Grant::from_request expects host variable NAMES, not their values. Never turn
        // an environment value into a second variable lookup or persist it in a record.
        let env: std::collections::BTreeMap<_, _> = self.caps.env.iter().map(|name| (name, name)).collect();
        Ok(run_calls(fixture, |tool, arguments| {
            components::mcp_loaded(&self.installed, &serde_json::json!({
                "action": "call", "tool": tool, "arguments": arguments,
                "env": env, "dirs": dirs, "timeout_seconds": 30,
            }))
        }))
    }
}

struct Scratch(PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
}

/// Failure to seed a sandbox must never fall back to granting the host directory.
fn sandbox_scratch(sandbox: &Sandbox) -> Result<Scratch> {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let seq = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let root = std::env::temp_dir().join(format!("wa-fixture-{}-{seq}", std::process::id()));
    fs::create_dir(&root)?;
    let scratch = Scratch(root);
    let into = sandbox.into.as_deref().unwrap_or_default();
    let base = scratch.0.join(into.trim_start_matches('/').replace('/', "_"));
    for (name, text) in &sandbox.files {
        let target = base.join(name.trim_start_matches('/'));
        if !target.starts_with(&scratch.0) || target.components().any(|part| part == std::path::Component::ParentDir) {
            bail!("sandbox file outside fixture: {name}");
        }
        if let Some(parent) = target.parent() { fs::create_dir_all(parent)?; }
        fs::write(&target, text)?;
    }
    Ok(scratch)
}

pub fn run_one(component: &str, fixture: &Fixture, dir: &Path) -> Outcome {
    run_one_with(component, fixture, dir, None)
}

pub fn run_one_with(component: &str, fixture: &Fixture, dir: &Path, components: Option<&Path>) -> Outcome {
    let default_dir = components::component_dir();
    match Candidate::load(component, dir, components.unwrap_or(&default_dir)) {
        Ok(candidate) => candidate.run(fixture),
        Err(error) => Outcome {
            fixture: fixture.name.clone(), ok: false, detail: format!("{error:#}"),
            answer: serde_json::Value::Null, expected: fixture.expect.clone(),
        },
    }
}

fn run_calls(fixture: &Fixture, call: impl Fn(&str, &serde_json::Value) -> serde_json::Value) -> Outcome {
    for (at, step) in fixture.steps.iter().enumerate() {
        let answer = call(&step.tool, &step.arguments);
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
            return Outcome { fixture: fixture.name.clone(), ok: false, detail, answer: serde_json::Value::Null, expected: fixture.expect.clone() };
        }
    }
    let answer = call(&fixture.tool, &fixture.arguments);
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
    Outcome { fixture: fixture.name.clone(), ok, detail, answer: tool_answer, expected: fixture.expect.clone() }
}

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

/// The tree's wa-engine sources need not match the running engine (including the
/// linked kernel and Wasmtime). Bind both; hash the executable once per process.
fn runtime_digest() -> Result<&'static str> {
    static RUNTIME: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    if let Some(digest) = RUNTIME.get() { return Ok(digest); }
    let mut file = fs::File::open(std::env::current_exe()?)?;
    let mut hasher = sha2::Sha256::new();
    std::io::copy(&mut file, &mut hasher)?;
    Ok(RUNTIME.get_or_init(|| format!("{:x}", hasher.finalize())))
}

fn grant_digest(caps: &Caps) -> Result<String> {
    let env: Vec<_> = caps.env.iter().map(|key| (key, std::env::var(key).ok())).collect();
    Ok(crate::digest_of(&serde_json::to_vec(&(env, &caps.dirs))?))
}

fn cached_failures(raw: &[u8], identity: &serde_json::Value, key: &str, fixtures: usize) -> Option<usize> {
    let record: serde_json::Value = serde_json::from_slice(raw).ok()?;
    if record["proof_key"] != key || identity.as_object()?.iter().any(|(k, v)| record.get(k) != Some(v)) {
        return None;
    }
    let failed = record["failures"].as_array()?.len();
    if failed > fixtures || record["failed"] != failed || record["verdict"] != verdict(failed) {
        return None;
    }
    Some(failed)
}

fn verdict(failed: usize) -> &'static str {
    if failed == 0 { "green" } else { "red" }
}

pub fn prove(root: &Path, map: &Map, id: &str, toolchain: &str, store: &Store, refresh: bool) -> Result<Report> {
    prove_in(root, map, id, toolchain, store, refresh, &components::component_dir())
}

/// Prove from an explicit component directory without changing process-global loader state.
pub fn prove_in(root: &Path, map: &Map, id: &str, toolchain: &str, store: &Store, refresh: bool, components: &Path) -> Result<Report> {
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
    let prover = crate::digests_for_inputs(root, map, "wa-engine", &tracked, toolchain, &interfaces, &ids, false)?.impl_digest;
    let (fixtures, tests_digest) = fixture_inputs(root, map, id, &tracked)?;
    if fixtures.is_empty() {
        bail!("{id} declares no fixtures in its tests claim: a module with nothing to prove is a module nobody checks");
    }
    let dir = root.join(map.get(id).and_then(|module| module.paths.first())
        .context("module declares no directory pattern")?.trim_end_matches("/**"));
    let candidate = Candidate::load(id, &dir, components)?;
    // A path dependency can change the executable without moving any module-owned
    // source. load_in checked the pin against the very buffer mcp_loaded will run.
    let grant = grant_digest(&candidate.caps)?;
    let identity = serde_json::json!({
        "v": 2, "module": id, "source_key": key.proof_key,
        "impl": key.impl_digest, "interface": key.interface, "toolchain": toolchain,
        "tests": tests_digest, "fixtures": fixtures.len(), "prover": prover,
        "artifact_sha256": candidate.installed.sha256,
        "manifest_sha256": crate::digest_of(&serde_json::to_vec(&candidate.installed.manifest)?),
        "grant_manifest_sha256": crate::digest_of(&serde_json::to_vec(&candidate.manifest)?),
        "grant_sha256": grant, "runtime_sha256": runtime_digest()?,
    });
    let proof_key = crate::digest_of(&serde_json::to_vec(&("wa-component-proof-v2", &identity))?);
    // A live host mount is not described by its path. Only fixture-seeded mounts
    // have their contents covered by the tests digest.
    let cacheable = candidate.caps.dirs.is_empty() || fixtures.iter().all(|(_, f)| f.sandbox.is_some());
    let mut report = Report {
        module: id.to_string(), verdict: String::new(), proof_key: proof_key.clone(),
        artifact_sha256: candidate.installed.sha256.clone(), tests: tests_digest,
        fixtures: fixtures.len(), failed: 0, ms: 0, outcomes: Vec::new(), cached: false,
        record: cacheable.then(|| store.path_for_reading("proofs", &proof_key)),
    };
    if cacheable && !refresh {
        if let Some(raw) = store.get("proofs", &proof_key)? {
            if let Some(failed) = cached_failures(&raw, &identity, &proof_key, fixtures.len()) {
                report.failed = failed;
                report.verdict = verdict(failed).into();
                report.cached = true;
                return Ok(report);
            }
        }
    }
    let started = Instant::now();
    let outcomes: Vec<_> = fixtures.iter().map(|(_, fixture)| candidate.run(fixture)).collect();
    let failed = outcomes.iter().filter(|outcome| !outcome.ok).count();
    let ms = started.elapsed().as_millis();
    let verdict = verdict(failed);
    if grant_digest(&candidate.caps)? != grant {
        bail!("{id}: environment grant changed during proof");
    }
    if cacheable {
        let mut record = identity;
        record["proof_key"] = proof_key.clone().into();
        record["verdict"] = verdict.into();
        record["failed"] = failed.into();
        record["ms"] = serde_json::json!(ms);
        record["failures"] = outcomes.iter().filter(|o| !o.ok).map(|o| o.detail.clone()).collect::<Vec<_>>().into();
        store.put_over("proofs", &proof_key, &serde_json::to_vec(&record)?)?;
    }
    report.verdict = verdict.into();
    report.failed = failed;
    report.ms = ms;
    report.outcomes = outcomes;
    Ok(report)
}
