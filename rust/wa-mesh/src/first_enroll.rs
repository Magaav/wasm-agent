//! Local first install only. No remote dispatch, state replacement or reset operation.
use crate::{fleetkey, identity::Identity};
use serde_json::{json, Value};
use std::{
    fs,
    io::{self, IsTerminal, Write},
    path::Path,
};

pub(crate) const USAGE:&str="wa fleet first-enroll init | wa fleet first-enroll install <signed> --expected-key <public-hex> --chain-hash <hash>";

fn create(path: &Path, data: &[u8]) -> io::Result<()> {
    let mut file = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(path)?;
    file.write_all(data)?;
    file.sync_all()
}

fn init(home: &Path) -> io::Result<Value> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(home)?;
    let id = Identity::load(&home.join("node.key")).map_err(io::Error::other)?;
    create(&home.join("first-enroll.pending"), id.node_id.as_bytes())?;
    Ok(json!({"node_id":id.node_id,"public_key":id.public_key,"installed":false}))
}

fn pending(home: &Path) -> io::Result<Identity> {
    if !fs::symlink_metadata(home)?.is_dir() {
        return Err(io::Error::other("not a fresh directory"));
    }
    for entry in fs::read_dir(home)? {
        let entry = entry?;
        if !entry.file_type()?.is_file()
            || !matches!(
                entry.file_name().to_str(),
                Some("node.key" | "first-enroll.pending")
            )
        {
            return Err(io::Error::other(
                "existing installation or unexpected files",
            ));
        }
    }
    let id = Identity::open(&home.join("node.key")).map_err(io::Error::other)?;
    if fs::read_to_string(home.join("first-enroll.pending"))? != id.node_id {
        return Err(io::Error::other("identity mismatch"));
    }
    Ok(id)
}

fn install(
    home: &Path,
    path: &str,
    key: &str,
    hash: &str,
    now: u64,
    confirm: impl FnOnce(&str) -> bool,
) -> Result<Value, String> {
    let id = pending(home).map_err(|e| e.to_string())?;
    let roster = fleetkey::recovery_roster(path, key, now)?;
    if roster.revision != 1
        || !roster.prev_hash.is_empty()
        || roster.expires_at == 0
        || roster.chain_hash() != hash
    {
        return Err("expected a finite first revision with matching signed chain hash".into());
    }
    let member = roster
        .nodes
        .iter()
        .find(|n| n.node_id == id.node_id && n.public_key == id.public_key && n.revoked_at == 0)
        .ok_or("active local identity missing")?;
    let key = key.to_ascii_lowercase();
    let summary = json!({"node_id":id.node_id,"name":member.name,"level":member.level,"fleet":roster.fleet,"signer":key,"chain_hash":hash});
    if !confirm(&summary.to_string()) {
        return Err("local approval required".into());
    }
    let (policy, _) = crate::fleet::merge_policy(json!({}), &key, None, None)?;
    let bytes = serde_json::to_vec_pretty(&roster).map_err(|e| e.to_string())?;
    let config = serde_json::to_vec_pretty(&policy).map_err(|e| e.to_string())?;
    // Recheck after user interaction. Both files are exclusive; write the enabling policy last.
    if pending(home).map_err(|e| e.to_string())?.node_id != id.node_id {
        return Err("identity changed".into());
    }
    create(&home.join("mesh-roster.json"), &bytes).map_err(|e| e.to_string())?;
    create(&home.join("policy.json"), &config).map_err(|e| e.to_string())?;
    fs::remove_file(home.join("first-enroll.pending")).map_err(|e| e.to_string())?;
    Ok(json!({"installed":true,"remote_checked":false,"local":summary}))
}

pub(crate) fn run(args: &[String], now: u64) -> Result<Value, String> {
    if !io::stdin().is_terminal() || !io::stderr().is_terminal() {
        return Err("interactive local terminal required".into());
    }
    let home = fleetkey::node_home();
    let words: Vec<_> = args.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["init"] => init(&home).map_err(|e| e.to_string()),
        ["install", path, "--expected-key", key, "--chain-hash", hash] => {
            install(&home, path, key, hash, now, |summary| {
                eprintln!(
                    "{summary}\nCheck this signed membership independently. Type ENROLL to accept:"
                );
                let mut line = String::new();
                io::stdin().read_line(&mut line).is_ok() && line.trim() == "ENROLL"
            })
        }
        _ => Err(USAGE.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{identity, roster::Roster, testkit};

    #[test]
    fn pair_and_refusals() {
        let dir = testkit::temp_dir("first-pair");
        let signer = testkit::fleet_key();
        let mut members = vec![];
        for (name, level) in [("primary", 0), ("guest", 2)] {
            let home = dir.join(name);
            let id = init(&home).unwrap();
            assert!(init(&home).is_err());
            let mut member = testkit::node(name, level, &[]);
            member.node_id = id["node_id"].as_str().unwrap().into();
            member.public_key = id["public_key"].as_str().unwrap().into();
            members.push(member);
        }
        let now = crate::wire::now_seconds();
        let mut r = testkit::roster_of(&signer, members);
        r.expires_at = now + 600;
        r.revision = 1;
        r.sign(&signer);
        let path = dir.join("signed.json");
        let path = path.to_str().unwrap();
        let write = |x: &Roster| fs::write(path, serde_json::to_vec(x).unwrap()).unwrap();
        let guest = dir.join("guest");
        let key = &signer.public_key;
        let hash = r.chain_hash();
        for mut bad in [r.clone(), r.clone()].into_iter().enumerate() {
            if bad.0 == 0 {
                bad.1.nodes[1].revoked_at = now;
            } else {
                bad.1.nodes.pop();
            }
            bad.1.sign(&signer);
            write(&bad.1);
            assert!(install(&guest, path, key, &bad.1.chain_hash(), now, |_| true).is_err());
        }
        write(&r);
        assert!(install(
            &guest,
            path,
            &identity::generate().unwrap().1.public_key,
            &hash,
            now,
            |_| true
        )
        .is_err());
        assert!(install(&guest, path, key, "incorrect", now, |_| true).is_err());
        assert!(install(&guest, path, key, &hash, now + 700, |_| true).is_err());
        assert!(install(&guest, path, key, &hash, now, |_| false).is_err());
        assert!(pending(&guest).is_ok());
        for name in ["primary", "guest"] {
            let home = dir.join(name);
            let result = install(&home, path, key, &hash, now, |_| true).unwrap();
            assert_eq!(result["local"]["name"], name);
            let policy: Value =
                serde_json::from_slice(&fs::read(home.join("policy.json")).unwrap()).unwrap();
            assert_eq!(policy["mesh"]["roster_key"], key.as_str());
            let installed = fleetkey::recovery_roster(
                home.join("mesh-roster.json").to_str().unwrap(),
                key,
                now,
            )
            .unwrap();
            assert_eq!(installed.chain_hash(), hash);
            assert!(install(&home, path, key, &hash, now, |_| true).is_err());
        }
    }
    #[test]
    fn existing_state_refused() {
        let home = testkit::temp_dir("first-existing").join("node");
        init(&home).unwrap();
        let path = home.join("policy.json");
        fs::write(&path, "old pin").unwrap();
        assert!(pending(&home).is_err());
        assert!(init(&home).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), "old pin");
    }
}
