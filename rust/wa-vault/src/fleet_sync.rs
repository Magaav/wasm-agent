//! Master-to-master sync of fleet SSH entries (docs/VAULT.md "Fleet SSH recovery", "Sync between masters").
//!
//! `wa vault fleet share <node> --to <master> --out <file>` seals `ssh/<node>` and its record for ONE
//! verified master; `wa vault fleet import <file>` on that master opens it and re-seals it under its own
//! vault. `--revoke` makes the signed tombstone the receiver applies the same way. The file is the whole
//! transport in this slice: carrying it automatically over the mesh is the next slice.
//!
//! The envelope (`wa-fleet-share-v1`):
//!
//! * **recipient** - the receiver's mesh identity: the ed25519 `public_key` the fleet-key-signed mesh
//!   roster carries for it ([`Roster::read_signed`]; `wa nodes --json` is only cross-checked, never
//!   trusted alone), mapped to X25519. A fresh ephemeral X25519 key per
//!   bundle; `SHA-256(domain | shared | epk | to_key)` is the XChaCha20-Poly1305 key; the header is the
//!   AAD. Only the holder of that node's `node.key` opens it - not a guest, not the relay, not the file.
//! * **sender** - the whole bundle is signed with the sender's `node.key`; the receiver checks the
//!   signature against the signed roster's key for `from` and that `from` is a master there. Fail closed: a missing
//!   roster key, a guest on either end, a bundle for another node, a bad signature or a failed open is a
//!   named refusal, and every refusal after parsing is an audit line.
//! * **order** - `at` (ms). The receiver keeps a per-target tombstone: a share older than the latest
//!   revoke is refused (`bundle_superseded`), a share it already holds is a no-op (`already held`).
//!
//! Honest limit: the envelope is X25519 (the mesh identity is ed25519), not a post-quantum KEM; the SSH
//! keys it carries are PQ, the wrap that moves them is classical. No ML-KEM crate is in the lockfile.
use std::path::PathBuf;

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use curve25519_dalek::edwards::CompressedEdwardsY;
use curve25519_dalek::montgomery::MontgomeryPoint;
use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{Ed25519KeyPair, KeyPair, UnparsedPublicKey, ED25519};
use sha2::{Digest, Sha256, Sha512};
use zeroize::{Zeroize, Zeroizing};

use crate::fleet::{self, Record, Roster};
use crate::{hex, Actor, Kind, Vault};

pub const BUNDLE_KIND: &str = "wa-fleet-share-v1";
pub const OP_SHARE: &str = "share";
pub const OP_REVOKE: &str = "revoke";
const KDF_DOMAIN: &[u8] = b"wa-fleet-share-v1|x25519|xchacha20poly1305";
/// A bundle is a few KB; anything far larger is not one.
pub const MAX_BUNDLE: usize = 256 * 1024;

/// The file `share` writes and `import` reads. Every field but `sig` is signed; the header is the AAD.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Bundle {
    pub kind: String,
    pub op: String,
    pub target: String,
    pub from: String,
    pub from_key: String,
    pub to: String,
    pub to_key: String,
    pub at: i64,
    #[serde(default)]
    pub epk: String,
    #[serde(default)]
    pub nonce: String,
    #[serde(default)]
    pub ct: String,
    #[serde(default)]
    pub sig: String,
}

impl Bundle {
    fn signed_bytes(&self) -> Vec<u8> {
        let mut unsigned = self.clone();
        unsigned.sig.clear();
        serde_json::to_vec(&unsigned).unwrap_or_default()
    }

    fn aad(&self) -> Vec<u8> {
        format!(
            "{}|{}|{}|{}|{}|{}|{}|{}|{}",
            self.kind, self.op, self.target, self.from, self.from_key, self.to, self.to_key, self.at, self.epk
        )
        .into_bytes()
    }
}

/// What the ciphertext carries: the non-secret record and the sealed entry's value.
#[derive(serde::Serialize, serde::Deserialize)]
struct Inner {
    record: Record,
    value: String,
}

impl Drop for Inner {
    fn drop(&mut self) {
        self.value.zeroize();
    }
}

/// This node's mesh identity (`node.key`): signs bundles, opens the ones sealed to it.
pub struct NodeKey {
    seed: Zeroizing<[u8; 32]>,
    pub public: [u8; 32],
}

impl NodeKey {
    /// `WASM_AGENT_NODE_KEY`, else `<home>/.wasm-agent/node.key` (the order wa-mesh's identity uses).
    pub fn path() -> PathBuf {
        match std::env::var("WASM_AGENT_NODE_KEY") {
            Ok(path) if !path.is_empty() => PathBuf::from(path),
            _ => PathBuf::from(wa_host_support::paths::resolve_home()).join(".wasm-agent").join("node.key"),
        }
    }

    pub fn load() -> Result<Self, String> {
        let bytes = Zeroizing::new(std::fs::read(Self::path()).map_err(|error| format!("node_key_unavailable:{}", error.kind()))?);
        let (seed, _) = crate::seed::read(&bytes).map_err(|_| "node_key_invalid".to_string())?;
        Self::from_seed(seed)
    }

    pub fn from_seed(seed: [u8; 32]) -> Result<Self, String> {
        let seed = Zeroizing::new(seed);
        let pair = Ed25519KeyPair::from_seed_unchecked(seed.as_ref()).map_err(|_| "node_key_invalid".to_string())?;
        let mut public = [0u8; 32];
        public.copy_from_slice(pair.public_key().as_ref());
        Ok(Self { seed, public })
    }

    /// An ed25519 signature over `message` with this node's key (a proof record, crate::fleet_proof).
    pub fn sign_bytes(&self, message: &[u8]) -> Result<Vec<u8>, String> {
        self.sign(message)
    }

    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, String> {
        let pair = Ed25519KeyPair::from_seed_unchecked(self.seed.as_ref()).map_err(|_| "node_key_invalid".to_string())?;
        Ok(pair.sign(message).as_ref().to_vec())
    }

    /// The X25519 scalar of this ed25519 key (the clamped half of SHA-512(seed), as ed25519 itself uses).
    fn x25519_scalar(&self) -> Zeroizing<[u8; 32]> {
        let digest = Sha512::digest(self.seed.as_ref());
        let mut scalar = Zeroizing::new([0u8; 32]);
        scalar.copy_from_slice(&digest[..32]);
        scalar
    }
}

fn key32(text: &str, reason: &str) -> Result<[u8; 32], String> {
    let bytes = hex::decode(text).filter(|bytes| bytes.len() == 32).ok_or_else(|| reason.to_string())?;
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Ok(out)
}

/// An ed25519 public key as the X25519 point of the same secret; small-order keys are refused.
fn montgomery(public: &[u8; 32]) -> Result<MontgomeryPoint, String> {
    let point = CompressedEdwardsY(*public).decompress().ok_or_else(|| "peer_key_invalid".to_string())?;
    if point.is_small_order() {
        return Err("peer_key_invalid".to_string());
    }
    Ok(point.to_montgomery())
}

fn wrap_key(shared: &MontgomeryPoint, epk: &[u8; 32], to_key: &[u8; 32]) -> Result<Zeroizing<[u8; 32]>, String> {
    if shared.as_bytes().iter().all(|byte| *byte == 0) {
        return Err("bundle_tampered".to_string());
    }
    let mut hasher = Sha256::new();
    hasher.update(KDF_DOMAIN);
    hasher.update(shared.as_bytes());
    hasher.update(epk);
    hasher.update(to_key);
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&hasher.finalize());
    Ok(key)
}

fn random<const N: usize>() -> Result<[u8; N], String> {
    let mut bytes = [0u8; N];
    SystemRandom::new().fill(&mut bytes).map_err(|_| "random_unavailable".to_string())?;
    Ok(bytes)
}

/// The policy gate both ends share: the roster is the signed one, this node is a master, the peer is a
/// master with a key, and the rendezvous does not contradict the signed roster about it.
fn peer_master<'a>(roster: &'a Roster, peer: &str) -> Result<&'a str, String> {
    if !roster.signed {
        return Err("roster_unsigned:roles and keys must come from the fleet-key-signed mesh roster".to_string());
    }
    if !roster.is_master() {
        return Err(format!("guest_not_vault_member:{}", roster.local_name));
    }
    if let Some(why) = roster.conflict(peer) {
        return Err(format!("roster_disagrees:{peer} {why}"));
    }
    match roster.role(peer) {
        None => return Err(format!("node_unknown:{peer}")),
        Some("master") => {}
        Some(_) => return Err(format!("guest_not_vault_member:{peer}")),
    }
    roster.key(peer).ok_or_else(|| format!("peer_key_unknown:{peer} (the roster carries no public_key for it)"))
}

/// This node's `node.key` is the key the signed roster names for it.
fn me_in_roster(roster: &Roster, me: &NodeKey) -> Result<(), String> {
    match roster.key(&roster.local_name) {
        Some(key) if key == hex::encode(&me.public) => Ok(()),
        _ => Err(format!("roster_disagrees:{} key (this node.key is not the signed roster's key for it)", roster.local_name)),
    }
}

/// `share <node> --to <peer> [--revoke]`: the bundle, and the lines to print (never a value).
///
/// `deliver` puts the bundle where it goes (the CLI writes `--out`). Only once it succeeded does the
/// registry record the holder (or drop it, for `--revoke`) and the audit say `ok`; a failed delivery
/// changes no record and is audited `failed:<reason>`.
#[allow(clippy::too_many_arguments)]
pub fn share(
    vault: &mut Vault,
    roster: &Roster,
    me: Result<NodeKey, String>,
    node: &str,
    peer: &str,
    revoke: bool,
    actor: &Actor,
    now_ms: i64,
    deliver: &mut dyn FnMut(&Bundle) -> Result<(), String>,
) -> Result<(Bundle, Vec<String>), String> {
    fleet::valid_node(node)?;
    fleet::valid_node(peer)?;
    let peer_key_hex = peer_master(roster, peer)?;
    if peer == roster.local_name {
        return Err("share_to_self".to_string());
    }
    // The key is read only once the policy allowed the share: a guest is refused by its role, not by a
    // missing file.
    let me = me?;
    me_in_roster(roster, &me)?;
    let to_key = key32(peer_key_hex, &format!("peer_key_invalid:{peer}"))?;
    let mut registry = fleet::load(vault)?;
    let name = fleet::entry_name(node);
    let mut bundle = Bundle {
        kind: BUNDLE_KIND.into(),
        op: if revoke { OP_REVOKE } else { OP_SHARE }.into(),
        target: node.into(),
        from: roster.local_name.clone(),
        from_key: hex::encode(&me.public),
        to: peer.into(),
        to_key: hex::encode(&to_key),
        at: now_ms,
        ..Bundle::default()
    };
    let mut lines = Vec::new();
    if revoke {
        lines.push(format!("{name}: revocation for {peer} (signed by {}, at {now_ms})", roster.local_name));
    } else {
        let record = registry.nodes.get(node).cloned().ok_or_else(|| format!("fleet_entry_missing:{node}"))?;
        if record.scope != "fleet" {
            return Err(format!("fleet_entry_not_collective:{node} ({})", record.scope));
        }
        if vault.get_meta(&name).is_none() {
            return Err(format!("fleet_entry_missing:{node}"));
        }
        let value = vault.use_by_ref(&name, &Actor::Kernel)?;
        let inner = Inner {
            record: record.clone(),
            value: String::from_utf8(value.to_vec()).map_err(|_| "fleet_entry_unreadable".to_string())?,
        };
        let plain = Zeroizing::new(serde_json::to_vec(&inner).map_err(|_| "bundle_encode".to_string())?);
        drop(inner);
        let ephemeral = Zeroizing::new(random::<32>()?);
        let epk = MontgomeryPoint::mul_base_clamped(*ephemeral);
        let shared = montgomery(&to_key)?.mul_clamped(*ephemeral);
        let key = wrap_key(&shared, epk.as_bytes(), &to_key)?;
        let nonce = random::<24>()?;
        bundle.epk = hex::encode(epk.as_bytes());
        bundle.nonce = hex::encode(&nonce);
        let cipher = XChaCha20Poly1305::new(key.as_ref().into());
        let sealed = cipher
            .encrypt(XNonce::from_slice(&nonce), Payload { msg: plain.as_slice(), aad: &bundle.aad() })
            .map_err(|_| "bundle_seal".to_string())?;
        bundle.ct = hex::encode(&sealed);
        lines.push(format!(
            "{name}: sealed for {peer} (its mesh key {}..; only {peer}'s node.key opens it), signed by {}",
            &bundle.to_key[..16],
            roster.local_name
        ));
    }
    bundle.sig = hex::encode(&me.sign(&bundle.signed_bytes())?);
    let op = if revoke { "fleet-share-revoke" } else { "fleet-share" };
    let subject = format!("{name}>{peer}");
    // Delivered first: a record or an audit line must never say a master holds what it was never sent.
    if let Err(reason) = deliver(&bundle) {
        let word = reason.split(':').next().unwrap_or("failed").to_string();
        vault.note(op, actor, &subject, 0, &format!("failed:{word}"))?;
        return Err(reason);
    }
    if let Some(record) = registry.nodes.get_mut(node) {
        if revoke {
            record.held_by.retain(|holder| holder != peer);
        } else if !record.held_by.iter().any(|holder| holder == peer) {
            record.held_by.push(peer.to_string());
        }
    }
    fleet::save(vault, &registry, actor)?;
    vault.note(op, actor, &subject, 0, "ok")?;
    Ok((bundle, lines))
}

/// `import <file>`: verify, open, re-seal under this vault, record. Returns the line to print.
pub fn import(vault: &mut Vault, roster: &Roster, me: Result<NodeKey, String>, text: &str, actor: &Actor) -> Result<String, String> {
    if !roster.is_master() {
        return Err(format!("guest_not_vault_member:{}", roster.local_name));
    }
    let me = me?;
    if text.len() > MAX_BUNDLE {
        return Err("bundle_unreadable:too_large".to_string());
    }
    let bundle: Bundle = serde_json::from_str(text.trim()).map_err(|_| "bundle_unreadable".to_string())?;
    if bundle.kind != BUNDLE_KIND || (bundle.op != OP_SHARE && bundle.op != OP_REVOKE) {
        return Err("bundle_unreadable:kind".to_string());
    }
    fleet::valid_node(&bundle.target)?;
    fleet::valid_node(&bundle.from)?;
    fleet::valid_node(&bundle.to)?;
    let name = fleet::entry_name(&bundle.target);
    let subject = format!("{name}<{}", bundle.from);
    let receive_op = if bundle.op == OP_REVOKE { "fleet-receive-revoke" } else { "fleet-receive" };
    match verify_and_apply(vault, roster, &me, &bundle, &name, actor) {
        Ok((line, result)) => {
            vault.note(receive_op, actor, &subject, 0, &result)?;
            Ok(line)
        }
        Err(reason) => {
            let word = reason.split(':').next().unwrap_or("refused").to_string();
            vault.note(receive_op, actor, &subject, 0, &format!("refused:{word}"))?;
            Err(reason)
        }
    }
}

fn verify_and_apply(
    vault: &mut Vault,
    roster: &Roster,
    me: &NodeKey,
    bundle: &Bundle,
    name: &str,
    actor: &Actor,
) -> Result<(String, String), String> {
    // Who: this node is a master and the bundle names it, by name and by its own key.
    if !roster.is_master() {
        return Err(format!("guest_not_vault_member:{}", roster.local_name));
    }
    if bundle.to != roster.local_name || bundle.to_key != hex::encode(&me.public) {
        return Err(format!("bundle_not_for_this_node:{} (sealed for {})", roster.local_name, bundle.to));
    }
    if roster.signed {
        me_in_roster(roster, me)?;
    }
    // From whom: a master of the signed roster, with the key the signed roster carries for it (and no
    // rendezvous claim against it).
    let from_key = match peer_master(roster, &bundle.from) {
        Ok(key) => key,
        Err(error) if error.starts_with("guest_not_vault_member") => return Err(format!("bundle_sender_not_master:{}", bundle.from)),
        Err(error) => return Err(error),
    };
    if from_key != bundle.from_key {
        return Err(format!("bundle_sender_unverified:{}", bundle.from));
    }
    let sender = key32(&bundle.from_key, "bundle_tampered")?;
    let signature = hex::decode(&bundle.sig).ok_or_else(|| "bundle_tampered".to_string())?;
    UnparsedPublicKey::new(&ED25519, sender)
        .verify(&bundle.signed_bytes(), &signature)
        .map_err(|_| "bundle_tampered:signature".to_string())?;

    let mut registry = fleet::load(vault)?;
    let target = bundle.target.clone();
    let own = |record: &Record| record.synced_from.is_empty() || record.scope != "fleet";
    if bundle.op == OP_REVOKE {
        let tombstone = registry.revoked.entry(target.clone()).or_insert(0);
        *tombstone = (*tombstone).max(bundle.at);
        let line = match registry.nodes.get(&target) {
            Some(record) if own(record) => format!("{name}: kept (this master's own enrollment; the revocation covers {}'s copy only)", bundle.from),
            Some(record) if record.synced_at > bundle.at => format!("{name}: kept (a newer share, {}, supersedes this revocation)", record.synced_at),
            Some(_) => {
                registry.nodes.remove(&target);
                if vault.get_meta(name).is_some() {
                    vault.delete(name, actor)?;
                }
                format!("{name}: removed (revoked by {} at {})", bundle.from, bundle.at)
            }
            None => format!("{name}: already absent (revocation by {} recorded)", bundle.from),
        };
        fleet::save(vault, &registry, actor)?;
        return Ok((line, "ok".to_string()));
    }

    if registry.revoked.get(&target).is_some_and(|revoked| *revoked >= bundle.at) {
        return Err(format!("bundle_superseded:{target} (revoked at {})", registry.revoked[&target]));
    }
    // Open: only this node's key does.
    let epk = MontgomeryPoint(key32(&bundle.epk, "bundle_tampered")?);
    let to_key = key32(&bundle.to_key, "bundle_tampered")?;
    let shared = epk.mul_clamped(*me.x25519_scalar());
    let key = wrap_key(&shared, epk.as_bytes(), &to_key)?;
    let nonce = hex::decode(&bundle.nonce).filter(|nonce| nonce.len() == 24).ok_or_else(|| "bundle_tampered".to_string())?;
    let sealed = hex::decode(&bundle.ct).ok_or_else(|| "bundle_tampered".to_string())?;
    let plain = Zeroizing::new(
        XChaCha20Poly1305::new(key.as_ref().into())
            .decrypt(XNonce::from_slice(&nonce), Payload { msg: &sealed, aad: &bundle.aad() })
            .map_err(|_| "bundle_tampered:aead".to_string())?,
    );
    let inner: Inner = serde_json::from_slice(&plain).map_err(|_| "bundle_tampered:payload".to_string())?;
    if inner.record.scope != "fleet" {
        return Err(format!("fleet_entry_not_collective:{target}"));
    }
    match registry.nodes.get(&target) {
        Some(record) if own(record) => {
            return Ok((
                format!("{name}: kept (this master's own enrollment; 'wa vault fleet remove {target}' first to take {}'s)", bundle.from),
                "kept".to_string(),
            ))
        }
        Some(record) if record.synced_at >= bundle.at && vault.value_matches(name, inner.value.as_bytes()) => {
            return Ok((format!("{name}: already held (from {} at {})", record.synced_from, record.synced_at), "ok".to_string()))
        }
        Some(record) if record.synced_at > bundle.at => {
            return Err(format!("bundle_superseded:{target} (a newer share, {}, is held)", record.synced_at))
        }
        _ => {}
    }
    // An entry this vault holds with no fleet record is not a synced copy: it is somebody's own value,
    // and an import must not overwrite it.
    if !registry.nodes.contains_key(&target) && vault.get_meta(name).is_some() {
        return Err(format!(
            "fleet_entry_unregistered:{target} ({name} is in this vault with no fleet record; delete it first to take {}'s)",
            bundle.from
        ));
    }
    let meta = vault.set(name, Kind::Secret, inner.value.as_bytes(), actor)?;
    let mut record = inner.record.clone();
    for holder in [bundle.from.clone(), roster.local_name.clone()] {
        if !record.held_by.contains(&holder) {
            record.held_by.push(holder);
        }
    }
    record.synced_from = bundle.from.clone();
    record.synced_at = bundle.at;
    registry.nodes.insert(target.clone(), record);
    fleet::save(vault, &registry, actor)?;
    Ok((
        format!("{name}: received from {} and sealed in this vault (version {}); wa ssh {target} works here", bundle.from, meta.version),
        "ok".to_string(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_wrap_opens_only_with_the_recipients_ed25519_secret() {
        let receiver = NodeKey::from_seed([7u8; 32]).unwrap();
        let other = NodeKey::from_seed([8u8; 32]).unwrap();
        let ephemeral = [9u8; 32];
        let epk = MontgomeryPoint::mul_base_clamped(ephemeral);
        let sent = montgomery(&receiver.public).unwrap().mul_clamped(ephemeral);
        let opened = epk.mul_clamped(*receiver.x25519_scalar());
        let wrong = epk.mul_clamped(*other.x25519_scalar());
        assert_eq!(sent, opened);
        assert_ne!(sent, wrong);
    }

    #[test]
    fn only_a_signed_roster_without_a_conflict_names_a_recipient() {
        let key = hex::encode(&NodeKey::from_seed([7u8; 32]).unwrap().public);
        let mut roster = Roster::parse(&format!(
            r#"{{"nodes":[{{"name":"avell","role":"master","local_node":true}},{{"name":"openclaw","role":"master","public_key":"{key}"}}]}}"#
        ))
        .unwrap();
        assert!(peer_master(&roster, "openclaw").unwrap_err().starts_with("roster_unsigned"), "wa nodes --json alone");
        roster.signed = true;
        assert_eq!(peer_master(&roster, "openclaw"), Ok(key.as_str()));
        roster.conflicts.insert("openclaw".into(), "key (rendezvous aa.., signed roster bb..)".into());
        assert!(peer_master(&roster, "openclaw").unwrap_err().starts_with("roster_disagrees:openclaw key"));
    }

    #[test]
    fn the_signature_covers_every_field_but_itself() {
        let mut bundle = Bundle { kind: BUNDLE_KIND.into(), op: OP_SHARE.into(), target: "t".into(), ..Bundle::default() };
        let before = bundle.signed_bytes();
        bundle.sig = "ab".into();
        assert_eq!(before, bundle.signed_bytes());
        bundle.target = "u".into();
        assert_ne!(before, bundle.signed_bytes());
    }
}
