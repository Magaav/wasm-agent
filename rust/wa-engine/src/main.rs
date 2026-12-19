//! `wa-engine` - the one command the doors call for "what changed, and what must be proved".
//!
//!   wa-engine digest [--tree DIR] [--map FILE] [--toolchain ID] [--module ID] [--json]
//!   wa-engine plan --base DIR [--tree DIR] [--map FILE] [--toolchain ID] [--json]
//!   wa-engine store has|get|put --key KEY [--kind artifacts|proofs|interfaces] [--store DIR] [--file FILE]
//!
//! Every answer names what it covers. `--toolchain` is the identity of the compiler that will build the module: pass
//! it (components.lock pins it), or the digest says `unattested` on stderr and in `--json`, because one source under
//! two rustc versions is two artifacts (docs/COMPONENTS.md).
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use wa_engine::{digests, digests_for, interface_digest, plan, tracked_files, Error, Map, Store};

fn arg(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|item| item == name).and_then(|at| args.get(at + 1)).cloned()
}

fn usage() -> ! {
    eprintln!("{}", "wa-engine digest|plan|store [options] (see the header of src/main.rs)");
    std::process::exit(2);
}

fn tree_of(args: &[String]) -> PathBuf {
    PathBuf::from(arg(args, "--tree").unwrap_or_else(|| ".".into()))
}

fn map_of(args: &[String], tree: &Path) -> PathBuf {
    arg(args, "--map").map(PathBuf::from).unwrap_or_else(|| tree.join("factory/module-map.json"))
}

fn toolchain_of(args: &[String]) -> String {
    match arg(args, "--toolchain") {
        Some(id) => id,
        None => {
            // NOT a default that looks like an answer: a digest that silently ignores the compiler would claim the
            // bytes were attested when they were not.
            eprintln!("wa-engine: no --toolchain: these digests do not attest the compiler (they say 'unattested')");
            "unattested".to_string()
        }
    }
}

fn main() {
    if let Err(error) = run() {
        eprintln!("wa-engine: {error}");
        std::process::exit(2);
    }
}

fn run() -> Result<(), Error> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = match args.first() {
        Some(name) => name.as_str(),
        None => usage(),
    };
    let as_json = args.iter().any(|item| item == "--json");
    match command {
        "digest" => {
            let tree = tree_of(&args);
            let map = Map::load(&map_of(&args, &tree))?;
            let tracked = tracked_files(&tree)?;
            let toolchain = toolchain_of(&args);
            let only = arg(&args, "--module");
            let commit = arg(&args, "--commit");
            let allow_dirty = args.iter().any(|item| item == "--allow-dirty");
            // ONE OWNER FOR A MODULE'S IDENTITY: git's object ids (4 ms for this tree, against 1.4 s of content
            // hashing). A commit reads its own tree; the default reads the index. A working tree that differs from
            // git's record has no id for its changes, so it is REFUSED by name unless --allow-dirty asks for the
            // working bytes instead - which lands in a different namespace and can never pass for a commit's proof.
            let inputs = wa_engine::inputs(&tree, commit.as_deref())?;
            if inputs.dirty > 0 && !allow_dirty {
                return Err(Error::Bad(format!(
                    "digest: {} path(s) differ from git's record, so there is no object id for them; commit them, or pass --allow-dirty to digest the working bytes (namespace wa-impl-dirty-v1)",
                    inputs.dirty
                )));
            }
            if let Some(rev) = &commit {
                let head = wa_engine::head_rev(&tree)?;
                if rev != "HEAD" && rev != &head {
                    return Err(Error::Bad(format!(
                        "digest --commit {rev}: only the checked-out commit can be digested so far - the interface digest reads a module's worlds from the tree, not from the commit. That limit is named here rather than guessed at."
                    )));
                }
            }
            let mut interfaces: BTreeMap<String, Option<String>> = BTreeMap::new();
            for module in &map.modules {
                interfaces.insert(module.id.clone(), wa_engine::interface_digest(&tree, &map, &module.id, &tracked)?);
            }
            let mut rows = Vec::new();
            for module in &map.modules {
                if let Some(only) = &only {
                    if &module.id != only {
                        continue;
                    }
                }
                // A DIRTY TREE IS DIGESTED FROM ITS BYTES, NOT ITS IDS: the index holds the id of what was staged,
                // and a file changed since has no id for its current content. The content path is slower and lands
                // in its own namespace (wa-impl-v1), so it can never be mistaken for a commit's digest.
                if inputs.dirty > 0 {
                    rows.push(wa_engine::digests_for(&tree, &map, &module.id, &tracked, &toolchain, &interfaces)?);
                } else {
                    rows.push(wa_engine::digests_for_inputs(
                        &tree, &map, &module.id, &tracked, &toolchain, &interfaces, &inputs, false,
                    )?);
                }
            }
            if only.is_some() && rows.is_empty() {
                return Err(Error::Bad(format!("no module {} in the map", only.unwrap())));
            }
            eprintln!(
                "wa-engine: digest inputs from {} ({} paths{})",
                if commit.is_some() { "the commit" } else { "the index" },
                inputs.ids.len(),
                if inputs.dirty > 0 { format!(", {} dirty: the WORKING BYTES (content path, wa-impl-v1)", inputs.dirty) } else { String::new() }
            );
            if as_json {
                println!("{}", serde_json::to_string_pretty(&rows).unwrap());
            } else {
                for row in &rows {
                    println!("{}\t{}\t{}\t{}\t{} files", row.id, row.impl_digest, row.interface.clone().unwrap_or_else(|| "-".into()), row.proof_key, row.files);
                }
            }
            Ok(())
        }
        "plan" => {
            let base = match arg(&args, "--base") {
                Some(base) => PathBuf::from(base),
                None => return Err(Error::Bad("plan needs --base <tree>: the tree to compare against".into())),
            };
            let tree = tree_of(&args);
            let toolchain = toolchain_of(&args);
            let map = Map::load(&map_of(&args, &tree))?;
            let base_map = Map::load(&map_of(&args, &base))?;
            let base_tracked = tracked_files(&base)?;
            let tree_tracked = tracked_files(&tree)?;
            let base_digests = digests(&base, &base_map, &base_tracked, &toolchain)?;
            let tree_digests = digests(&tree, &map, &tree_tracked, &toolchain)?;
            let plan = plan(&base_digests, &tree_digests);
            if as_json {
                println!("{}", serde_json::to_string_pretty(&plan).unwrap());
            } else if plan.prove.is_empty() {
                println!("plan: nothing to prove ({} modules, same proof keys)", plan.modules);
            } else {
                println!("plan: {} of {} modules", plan.prove.len(), plan.modules);
                for entry in &plan.prove {
                    println!("  {}\t{}", entry.id, entry.why);
                }
            }
            Ok(())
        }
        "prove" => {
            let tree = tree_of(&args);
            let map = Map::load(&map_of(&args, &tree))?;
            let toolchain = toolchain_of(&args);
            let id = match arg(&args, "--module") {
                Some(id) => id,
                None => return Err(Error::Bad("prove needs --module <id>: one module at a time".into())),
            };
            let root = arg(&args, "--store")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(".wasm-agent/factory/store"));
            let store = Store::at(root);
            // prove() keeps anyhow for its context chains; the CLI speaks the crate's own Error, so the
            // conversion happens here, once, with the chain printed in full.
            // --refresh is the one way to spend a proof's time twice: without it a record under the proof key answers.
            let refresh = args.iter().any(|item| item == "--refresh");
            let report = wa_engine::prove::prove(&tree, &map, &id, &toolchain, &store, refresh)
                .map_err(|error| Error::Bad(format!("{error:#}")))?;
            if as_json {
                println!("{}", serde_json::to_string_pretty(&report).unwrap());
            } else {
                println!(
                    "prove {}\t{}\t{} fixtures, {} failed\t{} ms\tproof_key {}",
                    report.module, report.verdict, report.fixtures, report.failed, report.ms, &report.proof_key[..12]
                );
                for outcome in report.outcomes.iter().filter(|outcome| !outcome.ok) {
                    println!("  FAIL {}\t{}", outcome.fixture, outcome.detail);
                }
            }
            if report.verdict != "green" {
                std::process::exit(1);
            }
            Ok(())
        }
        "lock" => {
            let tree = tree_of(&args);
            let toolchain = toolchain_of(&args);
            let store_root = arg(&args, "--store")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(".wasm-agent/factory/store"));
            let store = Store::at(store_root);
            if args.get(1).map(String::as_str) == Some("verify") {
                let file = match arg(&args, "--file") {
                    Some(file) => PathBuf::from(file),
                    None => return Err(Error::Bad("lock verify needs --file <lock.json>".into())),
                };
                let lock = wa_engine::lock::read(&file).map_err(|error| Error::Bad(format!("{error:#}")))?;
                let require: Vec<String> = arg(&args, "--require")
                    .map(|list| list.split(',').map(|item| item.trim().to_string()).filter(|item| !item.is_empty()).collect())
                    .unwrap_or_default();
                wa_engine::lock::verify(&lock, &store, &require).map_err(|error| Error::Bad(format!("{error:#}")))?;
                println!("lock ok\t{}\t{} module(s)\tcommit {}", &lock.digest[..12], lock.modules.len(), &lock.commit[..12]);
                return Ok(());
            }
            let map = Map::load(&map_of(&args, &tree))?;
            let lock = wa_engine::lock::build(&tree, &map, &toolchain).map_err(|error| Error::Bad(format!("{error:#}")))?;
            let body = serde_json::to_string_pretty(&lock).unwrap();
            match arg(&args, "--out") {
                Some(out) => {
                    std::fs::write(&out, body.as_bytes()).map_err(|error| Error::Io(PathBuf::from(&out), error))?;
                    println!("lock written\t{}\t{} module(s)\t{}", &lock.digest[..12], lock.modules.len(), out);
                }
                None => println!("{body}"),
            }
            Ok(())
        }
        "publish" => {
            let tree = tree_of(&args);
            let map = Map::load(&map_of(&args, &tree))?;
            let lock_file = match arg(&args, "--lock") {
                Some(file) => PathBuf::from(file),
                None => return Err(Error::Bad("publish needs --lock <lock.json>".into())),
            };
            let channel = match arg(&args, "--channel") {
                Some(dir) => PathBuf::from(dir),
                None => return Err(Error::Bad("publish needs --channel <dir>: the place the artifacts go".into())),
            };
            let store_root = arg(&args, "--store")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(".wasm-agent/factory/store"));
            let source = arg(&args, "--source")
                .map(PathBuf::from)
                .or_else(|| std::env::var("WA_COMPONENTS_DIR").ok().map(PathBuf::from))
                .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(".wasm-agent/components"));
            let lock = wa_engine::lock::read(&lock_file).map_err(|error| Error::Bad(format!("{error:#}")))?;
            let store = Store::at(store_root);
            let started = std::time::Instant::now();
            let missing = arg(&args, "--missing-out").map(PathBuf::from);
            let report = wa_engine::publish::publish_with_missing(
                &map, &lock, &store, &channel, Some(&source), missing.as_deref(),
            )
                .map_err(|error| Error::Bad(format!("{error:#}")))?;
            if as_json {
                println!("{}", serde_json::to_string_pretty(&report).unwrap());
            } else {
                println!(
                    "publish\tuploaded {}\talready {}\tno artifact {}\t{} ms",
                    report.uploaded.len(), report.already.len(), report.not_artifact.len(), started.elapsed().as_millis()
                );
                for id in &report.uploaded { println!("  + {id}"); }
            }
            Ok(())
        }
        "release" => {
            let tree = tree_of(&args);
            let map = Map::load(&map_of(&args, &tree))?;
            let releases = arg(&args, "--releases")
                .map(PathBuf::from)
                .unwrap_or_else(|| tree.join(".release"));
            let state = arg(&args, "--state").map(PathBuf::from).unwrap_or_else(|| releases.clone());
            // The verb is the first of the three that appears, not "the second argv word": options may come first
            // (measured 08/12: --tree/--map before stage made the command answer "release takes stage|activate|current|install").
            let verb = ["stage", "activate", "current", "install"]
                .into_iter()
                .find(|name| args.iter().any(|arg| arg == name));
            match verb {
                Some("stage") => {
                    let lock_file = match arg(&args, "--lock") {
                        Some(file) => PathBuf::from(file),
                        None => return Err(Error::Bad("release stage needs --lock <lock.json>".into())),
                    };
                    let channel = match arg(&args, "--channel") {
                        Some(dir) => PathBuf::from(dir),
                        None => return Err(Error::Bad("release stage needs --channel <dir>".into())),
                    };
                    let lock = wa_engine::lock::read(&lock_file).map_err(|error| Error::Bad(format!("{error:#}")))?;
                    let (folder, fresh) = wa_engine::release::stage(&map, &lock, &channel, &releases)
                        .map_err(|error| Error::Bad(format!("{error:#}")))?;
                    println!("release staged\t{}\t{}\t{}", folder.display(), lock.digest, if fresh { "written" } else { "already there" });
                }
                Some("activate") => {
                    let folder = match args.get(2) {
                        Some(name) => name.clone(),
                        None => return Err(Error::Bad("release activate needs <folder>: the staged release to make live".into())),
                    };
                    let live = wa_engine::release::activate(&state, &releases, &folder).map_err(|error| Error::Bad(format!("{error:#}")))?;
                    println!("release live\t{}\t(rollback: release activate <the previous folder>)", &live[..12.min(live.len())]);
                }
                Some("install") => {
                    // THE FOLDER MAY BE NAMED, LIKE activate: a verb that takes a folder should take it the same way
                    // twice, and `release install <folder>` read as a missing argument until 08/12.
                    let folder = match arg(&args, "--folder").map(PathBuf::from).or_else(|| args.get(2).map(PathBuf::from)) {
                        Some(dir) => dir,
                        None => return Err(Error::Bad("release install needs <folder> or --folder <releases/digest>".into())),
                    };
                    let into = match arg(&args, "--into") {
                        Some(dir) => PathBuf::from(dir),
                        None => return Err(Error::Bad("release install needs --into <components-dir>".into())),
                    };
                    let lock_file = folder.join("lock.json");
                    let lock = wa_engine::lock::read(&lock_file).map_err(|error| Error::Bad(format!("release install: {folder:?} holds no lock: {error:#}")))?;
                    let written = wa_engine::release::install(&lock, &tree, &folder, &into).map_err(|error| Error::Bad(format!("{error:#}")))?;
                    println!("release installed	{written}	module(s)	{}", into.display());
                }
                Some("current") => match wa_engine::release::current(&state).map_err(|error| Error::Bad(format!("{error:#}")))? {
                    Some(folder) => println!("{folder}"),
                    None => println!("none"),
                },
                _ => return Err(Error::Bad("release takes stage|activate|current".into())),
            }
            Ok(())
        }
        "verify" => {
            let tree = tree_of(&args);
            let map = Map::load(&map_of(&args, &tree))?;
            let folder = match arg(&args, "--folder") {
                Some(dir) => PathBuf::from(dir),
                None => return Err(Error::Bad("verify needs --folder <releases/digest>: the staged release to check".into())),
            };
            let store_root = arg(&args, "--store")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(".wasm-agent/factory/store"));
            let store = Store::at(store_root);
            let report = wa_engine::verify::verify(&folder, &tree, &map, &store)
                .map_err(|error| Error::Bad(format!("{error:#}")))?;
            if as_json {
                println!("{}", serde_json::to_string_pretty(&report).unwrap());
            } else {
                println!("release verify\t{}\t{} module(s) checked\t{} untested", report.verdict, report.modules.len(), report.untested.len());
                for module in &report.modules {
                    println!("  {} {}\t{} fixture(s), {} failed", if module.failed == 0 { "ok " } else { "RED" }, module.module, module.fixtures, module.failed);
                    for failure in &module.failures { println!("      {failure}"); }
                }
                for name in &report.untested { println!("  untested: {name}"); }
            }
            if report.verdict != "green" { std::process::exit(1); }
            Ok(())
        }
        "store" => {
            let action = match args.get(1) {
                Some(action) => action.as_str(),
                None => usage(),
            };
            let key = match arg(&args, "--key") {
                Some(key) => key,
                None => return Err(Error::Bad("store needs --key".into())),
            };
            let kind = arg(&args, "--kind").unwrap_or_else(|| "proofs".into());
            let root = arg(&args, "--store")
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| ".".into())).join(".wasm-agent/factory/store"));
            let store = Store::at(root);
            match action {
                "has" => {
                    println!("{}", if store.has(&kind, &key) { "yes" } else { "no" });
                    Ok(())
                }
                "get" => match store.get(&kind, &key)? {
                    Some(bytes) => {
                        use std::io::Write;
                        std::io::stdout().write_all(&bytes).map_err(|error| Error::Io("<stdout>".into(), error))?;
                        Ok(())
                    }
                    None => Err(Error::Bad(format!("{} {key} is not in the store", kind))),
                },
                "put" => {
                    let bytes = match arg(&args, "--file") {
                        Some(file) => std::fs::read(&file).map_err(|error| Error::Io(PathBuf::from(&file), error))?,
                        None => {
                            use std::io::Read;
                            let mut buffer = Vec::new();
                            std::io::stdin().read_to_end(&mut buffer).map_err(|error| Error::Io("<stdin>".into(), error))?;
                            buffer
                        }
                    };
                    let wrote = store.put(&kind, &key, &bytes)?;
                    println!("{}", if wrote { "written" } else { "already there (same bytes)" });
                    Ok(())
                }
                other => Err(Error::Bad(format!("store {other} is not an action (has|get|put)"))),
            }
        }
        other => Err(Error::Bad(format!("{other} is not a command (digest|plan|store)"))),
    }
}
