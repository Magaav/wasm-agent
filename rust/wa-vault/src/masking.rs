//! Redact in the owner. No reader gets the decrypted entries, even to build an index.
use crate::{store::DOC_FILE, Actor, Kind, Vault, VaultOptions};
use regex::{Regex, RegexBuilder};
use std::{
    path::Path,
    sync::{Arc, LazyLock},
};
use zeroize::Zeroizing;

pub const MARKER: &str = "[...masked]";
const LIMIT: usize = 32;
static SHAPES: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
    r"(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)|\b(?:sk-|sk_live_|sk_test_|rk_live_|gsk_|hf_|ghp_|gho_|ghs_|github_pat_|glpat-|xoxb-|xoxp-|npm_|AKIA|AIza)[a-zA-Z0-9_-]{17,}"
).expect("fixed mask patterns")
});

fn compile(pattern: &str) -> Result<Regex, String> {
    if pattern.len() > 512 || pattern.is_empty() {
        return Err("mask_pattern_size".into());
    }
    let re = RegexBuilder::new(pattern)
        .size_limit(1 << 20)
        .nest_limit(32)
        .build()
        .map_err(|_| "mask_pattern_invalid")?;
    if re.is_match("") || re.is_match(MARKER) {
        return Err("mask_pattern_too_broad".into());
    }
    Ok(re)
}

pub(crate) fn control(
    vault: &mut Vault,
    actor: &Actor,
    request: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    vault.authorize_admin(actor)?;
    let names: Vec<_> = vault
        .names()
        .into_iter()
        .filter_map(|n| n.strip_prefix("mask/").map(str::to_owned))
        .collect();
    let action = request["action"].as_str().ok_or("invalid_action")?;
    if action == "mask_list" {
        return Ok(serde_json::json!({"ok":true,"names":names}));
    }
    let id = request["name"].as_str().ok_or("invalid_key_name")?;
    crate::fleet_sync::string_entry_name(id).map_err(|_| "invalid_key_name")?;
    let name = format!("mask/{id}");
    match action {
        "mask_add" => {
            if names.len() >= LIMIT {
                return Err("mask_limit".into());
            }
            if vault.get_meta(&name).is_some() {
                return Err("mask_exists".into());
            }
            let pattern = request["value"].as_str().ok_or("mask_pattern_required")?;
            compile(pattern)?;
            vault.set(&name, Kind::Secret, pattern.as_bytes(), actor)?;
        }
        "mask_remove" if request["confirm"].as_str() == Some(id) => {
            vault.delete(&name, actor)?;
        }
        _ => return Err("invalid_action".into()),
    }
    Ok(serde_json::json!({"ok":true}))
}

#[derive(Default)]
struct Rules {
    literals: Vec<Zeroizing<Vec<u8>>>,
    patterns: Vec<Regex>,
}
// Provider imports use plain names. Never scan structured namespaces such as
// broker/, ssh/ or the signing seed as if they were string credentials.
fn text_entry(name: &str, kind: Kind) -> bool {
    kind == Kind::Secret && (name.starts_with("string/") || !name.contains('/'))
}

impl Rules {
    fn from(vault: &Vault) -> Result<Self, String> {
        let mut rules = Self::default();
        for (name, entry) in &vault.doc.entries {
            if text_entry(name, entry.meta.kind) {
                let mut bytes = vault.unseal(name, entry)?;
                // Command substitution strips trailing line endings; protect both forms.
                while bytes.len() > 1 && matches!(bytes.last(), Some(b'\r' | b'\n')) {
                    bytes.pop();
                }
                std::str::from_utf8(&bytes).map_err(|_| "string_invalid")?;
                if !bytes.is_empty() {
                    rules.literals.push(bytes);
                }
            } else if name.starts_with("mask/") {
                if rules.patterns.len() >= LIMIT {
                    return Err("mask_limit".into());
                }
                let bytes = vault.unseal(name, entry)?;
                rules.patterns.push(compile(
                    std::str::from_utf8(&bytes).map_err(|_| "mask_pattern_invalid")?,
                )?);
            }
        }
        Ok(rules)
    }
    // Match old files without handing their values to the interpreter. This is
    // not a migration, and never makes a file usable for authentication.
    fn include_legacy(&mut self, dir: &Path) -> Result<(), String> {
        let bad = "legacy_mask_unavailable";
        match dir.symlink_metadata() {
            Ok(meta) if meta.is_dir() => (),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            _ => return Err(bad.into()),
        }
        let mut total = 0;
        for entry in std::fs::read_dir(dir).map_err(|_| bad)? {
            let path = entry.map_err(|_| bad)?.path();
            if path.extension().and_then(|s| s.to_str()) != Some("key") {
                continue;
            }
            let bytes = crate::cli::read_regular_file(&path)?;
            total += bytes.len();
            if total > 8 * 1024 * 1024 {
                return Err(bad.into());
            }
            let value = std::str::from_utf8(&bytes).map_err(|_| bad)?.trim_ascii();
            if !value.is_empty() {
                self.literals.push(Zeroizing::new(value.as_bytes().to_vec()));
            }
        }
        Ok(())
    }

    fn apply(&self, text: &str) -> String {
        let mut spans = Vec::new();
        let mut marker = MARKER;
        for bytes in &self.literals {
            let value = std::str::from_utf8(bytes).expect("checked literal");
            if marker.contains(value) {
                marker = "";
            }
            for (start, _) in text.match_indices(value) {
                if spans.len() >= 8192 {
                    return String::new();
                }
                spans.push((start, start + value.len()));
            }
        }
        for rule in std::iter::once(&*SHAPES).chain(&self.patterns) {
            for hit in rule.find_iter(text).filter(|m| !m.is_empty()) {
                if spans.len() >= 8192 {
                    return String::new();
                }
                spans.push((hit.start(), hit.end()));
            }
        }
        if spans.is_empty() {
            return text.to_owned();
        }
        spans.sort_unstable();
        let mut out = String::new();
        let mut cursor = 0;
        for (start, end) in spans {
            if start >= cursor {
                out.push_str(&text[cursor..start]);
                out.push_str(marker);
            }
            cursor = cursor.max(end);
        }
        out.push_str(&text[cursor..]);
        out
    }
}

// Read only, never initialize a missing vault, never purge or take the writer lease.
fn load(dir: &Path) -> Result<Rules, String> {
    let doc = dir.join(DOC_FILE);
    let raw = match std::fs::read(&doc) {
        Ok(v) => v,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Rules::default()),
        Err(_) => return Err("mask_unavailable".into()),
    };
    let parsed: crate::Doc = serde_json::from_slice(&raw).map_err(|_| "mask_unavailable")?;
    if parsed.schema != crate::DOC_SCHEMA {
        return Err("mask_unavailable".into());
    }
    if !parsed
        .entries
        .iter()
        .any(|(name, entry)| text_entry(name, entry.meta.kind) || name.starts_with("mask/"))
    {
        return Ok(Rules::default());
    }
    let keys = wa_keystore::Keystore::open(&wa_keystore::Options::from_env(dir))
        .map_err(|_| "mask_locked")?;
    let vault = Vault {
        doc: parsed,
        ..Vault::open(
            Box::new(Arc::new(keys).for_namespace("vault")),
            Box::new(crate::store::MemoryStore::new()),
            VaultOptions::default(),
        )?
    };
    Rules::from(&vault)
}

/// The caller resolves the node's legacy directory; no user-supplied path is
/// accepted across the Lua boundary. One combined span pass prevents prefixes
/// from disclosing the rest of a longer sealed or file-backed credential.
pub fn mask_node_batch(dir: &Path, legacy: &Path, values: &mut [String]) {
    let rules = load(dir).and_then(|mut rules| {
        rules.include_legacy(legacy)?;
        Ok(rules)
    });
    apply_batch(rules, values);
}

pub fn mask_batch(dir: &Path, values: &mut [String]) {
    apply_batch(load(dir), values);
}

fn apply_batch(rules: Result<Rules, String>, values: &mut [String]) {
    for value in values {
        *value = match &rules {
            Ok(r) => r.apply(value),
            Err(_) => MARKER.to_owned(),
        };
    }
}

pub fn masked(dir: &Path, text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    match load(dir) {
        Ok(rules) => rules.apply(text),
        Err(_) => MARKER.to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn masking_shapes_rules_and_overlaps() {
        assert!(compile("(").is_err());
        assert!(compile(".*").is_err());
        assert!(compile(&"a".repeat(513)).is_err());
        let rules = Rules {
            literals: vec![
                Zeroizing::new(b"prefix".to_vec()),
                Zeroizing::new(b"prefix-long".to_vec()),
            ],
            patterns: vec![compile(r"DEMO-\d+").unwrap()],
        };
        let input="a prefix-long DEMO-234\n-----BEGIN OPENSSH PRIVATE KEY-----\nexample\n-----END OPENSSH PRIVATE KEY----- end";
        assert_eq!(
            rules.apply(input),
            "a [...masked] [...masked]\n[...masked] end"
        );
        assert_eq!(
            rules.apply("-----BEGIN PRIVATE KEY-----\nincomplete"),
            MARKER
        );
        assert_eq!(rules.apply(MARKER), MARKER);
        assert_eq!(rules.apply("task-runner sk-short"), "task-runner sk-short");
    }
}
