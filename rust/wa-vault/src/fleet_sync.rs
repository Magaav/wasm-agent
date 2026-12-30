//! Master-to-master sync of fleet SSH entries (docs/VAULT.md "Fleet SSH recovery", "Sync between masters").
//!
//! `wa vault fleet share <node> --to <master> --out <file>` seals `ssh/<node>` and its record for ONE
//! verified master; `wa vault fleet import <file>` on that master opens it and re-seals it under its own
//! vault. `--revoke` makes the signed tombstone the receiver applies the same way. The file is the whole
//! transport in this slice: carrying it automatically over the mesh is the next slice.
//!
//! The envelope (`wa-fleet-share-v2`, a hybrid KEM):
//!
//! * **recipient, classical half** - the receiver's mesh identity: the ed25519 `public_key` the
//!   fleet-key-signed mesh roster carries for it ([`Roster::read_signed`]; `wa nodes --json` is only
//!   cross-checked, never trusted alone), mapped to X25519; a fresh ephemeral X25519 key per bundle.
//! * **recipient, post-quantum half** - the receiver's ML-KEM-768 encapsulation key. It is NOT in the
//!   signed roster (that would change the wa-mesh roster format, another owner): the receiver derives it
//!   from its own `node.key` seed (domain-separated SHA-512, so no second secret file), exports it once
//!   signed by that node key (`fleet pq-key`), and the sender pins it (`fleet pq-pin`) only if the
//!   signer is the SIGNED roster's key for a master the rendezvous does not contradict. A share
//!   re-checks that the pin's node key is still the signed roster's key for the peer (else
//!   `peer_pq_key_stale`). A rendezvous cannot substitute it: a forged pq-key would need that master's
//!   node.key to sign it.
//! * **key** - `SHA-256(domain | x25519 secret | ML-KEM secret | transcript)`, the transcript being the
//!   ephemeral key, the receiver's mesh key, the ML-KEM key's hash and the ML-KEM ciphertext: secure if
//!   EITHER X25519 or ML-KEM-768 holds. XChaCha20-Poly1305, the header as AAD.
//! * **sender** - the whole bundle is signed with the sender's `node.key` (ed25519: classical; the
//!   inventory in docs/VAULT.md lists it); the receiver checks the signature against the signed roster's
//!   key for `from` and that `from` is a master there. Fail closed: a missing roster key or pin, a guest
//!   on either end, a bundle for another node, a bad signature or a failed open is a named refusal, and
//!   every refusal after parsing is an audit line.
//! * **order** - `at` (ms). The receiver keeps a per-target tombstone: a share older than the latest
//!   revoke is refused (`bundle_superseded`), a share it already holds is a no-op (`already held`).
//!
//! A `wa-fleet-share-v1` bundle (X25519 only) is refused (`bundle_classical_v1`) unless the import says
//! `--allow-classical-v1`, which opens it and returns a WARNING line. Nothing writes v1 any more.
use std::path::PathBuf;

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use curve25519_dalek::edwards::CompressedEdwardsY;
use curve25519_dalek::montgomery::MontgomeryPoint;
use ml_kem::array::Array;
use ml_kem::kem::{Decapsulate, KeyExport};
use ml_kem::ml_kem_768::{Ciphertext as KemCiphertext, DecapsulationKey, EncapsulationKey};
use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{Ed25519KeyPair, KeyPair, UnparsedPublicKey, ED25519};
use sha2::{Digest, Sha256, Sha512};
use zeroize::{Zeroize, Zeroizing};

use crate::fleet::{self, PqPin, Record, Roster};
use crate::{hex, Actor, Kind, Vault};

pub const BUNDLE_KIND: &str = "wa-fleet-share-v2";
pub const BUNDLE_KIND_V1: &str = "wa-fleet-share-v1";
pub const PQ_KEY_KIND: &str = "wa-fleet-pq-key-v1";
pub const OP_SHARE: &str = "share";
pub const OP_REVOKE: &str = "revoke";
pub const OP_PROVIDER: &str = "provider";
const KDF_DOMAIN: &[u8] = b"wa-fleet-share-v2|x25519+mlkem768|xchacha20poly1305";
const KDF_DOMAIN_V1: &[u8] = b"wa-fleet-share-v1|x25519|xchacha20poly1305";
const MLKEM_SEED_DOMAIN: &[u8] = b"wa-fleet-mlkem768-seed-v1";
/// ML-KEM-768 sizes (FIPS 203): encapsulation key, ciphertext.
const MLKEM768_EK: usize = 1184;
const MLKEM768_CT: usize = 1088;
/// A bundle is a few KB; anything far larger is not one.
pub const MAX_BUNDLE: usize = 256 * 1024;

/// The file `share` writes and `import` reads. Every field but `sig` is signed; the header is the AAD.
/// The v2 fields are skipped when empty, so a v1 bundle serializes (and verifies) byte for byte as v1 did.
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
    /// SHA-256 (hex) of the receiver's ML-KEM-768 encapsulation key the bundle was sealed to.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub pq_key: String,
    /// The ML-KEM-768 ciphertext (hex).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub kem_ct: String,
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
        let mut aad = format!(
            "{}|{}|{}|{}|{}|{}|{}|{}|{}",
            self.kind, self.op, self.target, self.from, self.from_key, self.to, self.to_key, self.at, self.epk
        );
        if self.kind != BUNDLE_KIND_V1 {
            aad.push_str(&format!("|{}|{}", self.pq_key, self.kem_ct));
        }
        aad.into_bytes()
    }
}

/// `fleet pq-key`: a master's ML-KEM-768 encapsulation key, signed by its node key. Public.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct PqKeyDoc {
    pub kind: String,
    pub node: String,
    pub node_key: String,
    pub mlkem768: String,
    pub at: i64,
    #[serde(default)]
    pub sig: String,
}

impl PqKeyDoc {
    fn signed_bytes(&self) -> Vec<u8> {
        let mut unsigned = self.clone();
        unsigned.sig.clear();
        serde_json::to_vec(&unsigned).unwrap_or_default()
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

    /// This node's ML-KEM-768 key: its 64-byte FIPS 203 seed is `SHA-512(domain | node.key seed)`. Not
    /// the ed25519 scalar (which a quantum attacker recovers from the public key): the seed is behind a
    /// hash, so the ML-KEM half stays independent of the curve.
    fn mlkem(&self) -> DecapsulationKey {
        let mut hasher = Sha512::new();
        hasher.update(MLKEM_SEED_DOMAIN);
        hasher.update(self.seed.as_ref());
        let mut seed = Zeroizing::new([0u8; 64]);
        seed.copy_from_slice(&hasher.finalize());
        DecapsulationKey::from_seed(Array::from(*seed))
    }

    fn mlkem_public(&self) -> Vec<u8> {
        self.mlkem().encapsulation_key().to_bytes().to_vec()
    }
}

fn key32(text: &str, reason: &str) -> Result<[u8; 32], String> {
    let bytes = hex::decode(text).filter(|bytes| bytes.len() == 32).ok_or_else(|| reason.to_string())?;
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Ok(out)
}

fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(&Sha256::digest(bytes))
}

fn encapsulation_key(bytes: &[u8]) -> Result<EncapsulationKey, String> {
    let array = Array::try_from(bytes).map_err(|_| "pq_key_invalid".to_string())?;
    EncapsulationKey::new(&array).map_err(|_| "pq_key_invalid".to_string())
}

/// An ed25519 public key as the X25519 point of the same secret; small-order keys are refused.
fn montgomery(public: &[u8; 32]) -> Result<MontgomeryPoint, String> {
    let point = CompressedEdwardsY(*public).decompress().ok_or_else(|| "peer_key_invalid".to_string())?;
    if point.is_small_order() {
        return Err("peer_key_invalid".to_string());
    }
    Ok(point.to_montgomery())
}

/// The v2 key: both shared secrets and the whole transcript. `pq_shared` is ML-KEM's 32 bytes.
fn wrap_key(
    shared: &MontgomeryPoint,
    pq_shared: &[u8],
    epk: &[u8; 32],
    to_key: &[u8; 32],
    pq_key: &str,
    kem_ct: &[u8],
) -> Result<Zeroizing<[u8; 32]>, String> {
    if shared.as_bytes().iter().all(|byte| *byte == 0) {
        return Err("bundle_tampered".to_string());
    }
    let mut hasher = Sha256::new();
    hasher.update(KDF_DOMAIN);
    hasher.update(shared.as_bytes());
    hasher.update(pq_shared);
    hasher.update(epk);
    hasher.update(to_key);
    hasher.update(pq_key.as_bytes());
    hasher.update(kem_ct);
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&hasher.finalize());
    Ok(key)
}

/// The v1 key (X25519 only); kept to open a legacy bundle under `--allow-classical-v1`, never to seal.
fn wrap_key_v1(shared: &MontgomeryPoint, epk: &[u8; 32], to_key: &[u8; 32]) -> Result<Zeroizing<[u8; 32]>, String> {
    if shared.as_bytes().iter().all(|byte| *byte == 0) {
        return Err("bundle_tampered".to_string());
    }
    let mut hasher = Sha256::new();
    hasher.update(KDF_DOMAIN_V1);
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

/// A non-revoked node in the signed roster, master or guest, with a mesh key.
fn peer_member<'a>(roster: &'a Roster, peer: &str) -> Result<&'a str, String> {
    if !roster.signed {
        return Err("roster_unsigned:roles and keys must come from the fleet-key-signed mesh roster".to_string());
    }
    if let Some(why) = roster.conflict(peer) {
        return Err(format!("roster_disagrees:{peer} {why}"));
    }
    if roster.role(peer).is_none() {
        return Err(format!("node_unknown:{peer}"));
    }
    roster.key(peer).ok_or_else(|| format!("peer_key_unknown:{peer} (the roster carries no public_key for it)"))
}

/// `pq-key`: this node's ML-KEM-768 encapsulation key, signed by its node key, for a sender to pin.
/// Any live node in the signed roster may have one (provider sharing includes guests).
pub fn pq_key(roster: &Roster, me: Result<NodeKey, String>, now_ms: i64) -> Result<PqKeyDoc, String> {
    if !roster.signed {
        return Err("roster_unsigned:roles and keys must come from the fleet-key-signed mesh roster".to_string());
    }
    peer_member(roster, &roster.local_name)?;
    let me = me?;
    me_in_roster(roster, &me)?;
    let mut doc = PqKeyDoc {
        kind: PQ_KEY_KIND.into(),
        node: roster.local_name.clone(),
        node_key: hex::encode(&me.public),
        mlkem768: hex::encode(&me.mlkem_public()),
        at: now_ms,
        sig: String::new(),
    };
    doc.sig = hex::encode(&me.sign(&doc.signed_bytes())?);
    Ok(doc)
}

/// `pq-pin <file>`: verify a master's signed ML-KEM key against the roster and pin it in the registry.
pub fn pq_pin(vault: &mut Vault, roster: &Roster, text: &str, actor: &Actor) -> Result<String, String> {
    if text.len() > MAX_BUNDLE {
        return Err("pq_key_unreadable:too_large".to_string());
    }
    let doc: PqKeyDoc = serde_json::from_str(text.trim()).map_err(|_| "pq_key_unreadable".to_string())?;
    if doc.kind != PQ_KEY_KIND {
        return Err("pq_key_unreadable:kind".to_string());
    }
    fleet::valid_node(&doc.node)?;
    let result = verify_pin(roster, &doc);
    let subject = format!("pq-key<{}", doc.node);
    match result {
        Ok(fingerprint) => {
            let mut registry = fleet::load(vault)?;
            registry.pq_keys.insert(
                doc.node.clone(),
                PqPin { node_key: doc.node_key.clone(), mlkem768: doc.mlkem768.clone(), fingerprint: fingerprint.clone(), at: doc.at },
            );
            fleet::save(vault, &registry, actor)?;
            vault.note("fleet-pq-pin", actor, &subject, 0, "ok")?;
            Ok(format!(
                "{}: ML-KEM-768 key pinned (sha256 {}..), signed by its roster mesh key {}..; share --to {} is now hybrid",
                doc.node,
                &fingerprint[..16],
                &doc.node_key[..16],
                doc.node
            ))
        }
        Err(reason) => {
            let word = reason.split(':').next().unwrap_or("refused").to_string();
            vault.note("fleet-pq-pin", actor, &subject, 0, &format!("refused:{word}"))?;
            Err(reason)
        }
    }
}

fn verify_pin(roster: &Roster, doc: &PqKeyDoc) -> Result<String, String> {
    if doc.node == roster.local_name {
        return Err("pq_pin_self".to_string());
    }
    let roster_key = peer_member(roster, &doc.node)?;
    if roster_key != doc.node_key {
        return Err(format!("pq_key_unverified:{} (signed by a key the roster does not carry for it)", doc.node));
    }
    let signer = key32(&doc.node_key, "pq_key_tampered")?;
    let signature = hex::decode(&doc.sig).ok_or_else(|| "pq_key_tampered".to_string())?;
    UnparsedPublicKey::new(&ED25519, signer)
        .verify(&doc.signed_bytes(), &signature)
        .map_err(|_| "pq_key_tampered:signature".to_string())?;
    let bytes = hex::decode(&doc.mlkem768).filter(|bytes| bytes.len() == MLKEM768_EK).ok_or_else(|| "pq_key_invalid".to_string())?;
    encapsulation_key(&bytes)?;
    Ok(sha256_hex(&bytes))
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
        let pin = registry.pq_keys.get(peer).cloned().ok_or_else(|| {
            format!("peer_pq_key_unpinned:{peer} (on {peer}: wa vault fleet pq-key --out <file>; here: wa vault fleet pq-pin <file>)")
        })?;
        if pin.node_key != bundle.to_key {
            return Err(format!("peer_pq_key_stale:{peer} (pinned under another mesh key; pin its current pq-key)"));
        }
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
        seal_payload(&mut bundle, &pin, &plain)?;
        lines.push(format!(
            "{name}: sealed for {peer} (hybrid X25519 + ML-KEM-768: its mesh key {}.., its pinned ML-KEM key {}..; only {peer}'s node.key opens it), signed by {}",
            &bundle.to_key[..16],
            &bundle.pq_key[..16],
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

/// What `import` hands back: the line to print and, for an accepted legacy bundle, the WARNING line.
#[derive(Debug)]
pub struct Imported {
    pub line: String,
    pub warning: Option<String>,
}

/// `import <file> [--allow-classical-v1]`: verify, open, re-seal under this vault, record.
pub fn import(
    vault: &mut Vault,
    roster: &Roster,
    me: Result<NodeKey, String>,
    text: &str,
    allow_v1: bool,
    actor: &Actor,
) -> Result<Imported, String> {
    if !roster.is_master() {
        return Err(format!("guest_not_vault_member:{}", roster.local_name));
    }
    let me = me?;
    if text.len() > MAX_BUNDLE {
        return Err("bundle_unreadable:too_large".to_string());
    }
    let bundle: Bundle = serde_json::from_str(text.trim()).map_err(|_| "bundle_unreadable".to_string())?;
    if (bundle.kind != BUNDLE_KIND && bundle.kind != BUNDLE_KIND_V1) || (bundle.op != OP_SHARE && bundle.op != OP_REVOKE) {
        return Err("bundle_unreadable:kind".to_string());
    }
    fleet::valid_node(&bundle.target)?;
    fleet::valid_node(&bundle.from)?;
    fleet::valid_node(&bundle.to)?;
    let name = fleet::entry_name(&bundle.target);
    let subject = format!("{name}<{}", bundle.from);
    let receive_op = if bundle.op == OP_REVOKE { "fleet-receive-revoke" } else { "fleet-receive" };
    let legacy = bundle.kind == BUNDLE_KIND_V1;
    let outcome = if legacy && !allow_v1 {
        Err(format!(
            "bundle_classical_v1:{} (X25519 only, from {}; ask it to re-share as v2, or --allow-classical-v1 to accept it with a warning)",
            bundle.target, bundle.from
        ))
    } else {
        verify_and_apply(vault, roster, &me, &bundle, &name, actor)
    };
    match outcome {
        Ok((line, result)) => {
            let result = if legacy { format!("{result}:classical-v1") } else { result };
            vault.note(receive_op, actor, &subject, 0, &result)?;
            let warning = legacy.then(|| {
                format!(
                    "WARNING {name}: accepted a classical v1 bundle from {} (X25519 only, not post-quantum) because --allow-classical-v1 was given",
                    bundle.from
                )
            });
            Ok(Imported { line, warning })
        }
        Err(reason) => {
            let word = reason.split(':').next().unwrap_or("refused").to_string();
            vault.note(receive_op, actor, &subject, 0, &format!("refused:{word}"))?;
            Err(reason)
        }
    }
}

/// The content key of a bundle addressed to `me`: hybrid for v2, X25519 only for v1.
fn open_key(me: &NodeKey, bundle: &Bundle) -> Result<Zeroizing<[u8; 32]>, String> {
    let epk = MontgomeryPoint(key32(&bundle.epk, "bundle_tampered")?);
    let to_key = key32(&bundle.to_key, "bundle_tampered")?;
    let shared = epk.mul_clamped(*me.x25519_scalar());
    if bundle.kind == BUNDLE_KIND_V1 {
        return wrap_key_v1(&shared, epk.as_bytes(), &to_key);
    }
    let dk = me.mlkem();
    if bundle.pq_key != sha256_hex(&dk.encapsulation_key().to_bytes()) {
        return Err(format!("bundle_not_for_this_node:pq_key (sealed to ML-KEM key {}..)", bundle.pq_key.get(..16).unwrap_or("")));
    }
    let kem_ct = hex::decode(&bundle.kem_ct).filter(|ct| ct.len() == MLKEM768_CT).ok_or_else(|| "bundle_tampered:kem_ct".to_string())?;
    let ct = KemCiphertext::try_from(kem_ct.as_slice()).map_err(|_| "bundle_tampered:kem_ct".to_string())?;
    let pq_shared = Zeroizing::new(dk.decapsulate(&ct).to_vec());
    wrap_key(&shared, &pq_shared, epk.as_bytes(), &to_key, &bundle.pq_key, &kem_ct)
}

fn verify_and_apply(
    vault: &mut Vault,
    roster: &Roster,
    me: &NodeKey,
    bundle: &Bundle,
    name: &str,
    actor: &Actor,
) -> Result<(String, String), String> {
    verify_header(roster, me, bundle)?;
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
    let plain = open_payload(me, bundle)?;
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

/// Seal an operator-selected provider credential for one roster node (provider sharing, guests allowed).
pub(crate) fn provider_seal(
    vault: &mut Vault,
    roster: &Roster,
    me: Result<NodeKey, String>,
    selector: &str,
    peer: &str,
    payload: &[u8],
    _actor: &Actor,
    now_ms: i64,
) -> Result<Bundle, String> {
    fleet::valid_node(peer)?;
    let peer_key = peer_member(roster, peer)?;
    if peer == roster.local_name {
        return Err("share_to_self".to_string());
    }
    let me = me?;
    me_in_roster(roster, &me)?;
    let to_key = key32(peer_key, &format!("peer_key_invalid:{peer}"))?;
    let registry = fleet::load(vault)?;
    let pin = registry.pq_keys.get(peer).cloned().ok_or_else(|| {
        format!("peer_pq_key_unpinned:{peer} (on {peer}: wa vault fleet pq-key --out <file>; here: wa vault fleet pq-pin <file>)")
    })?;
    let mut bundle = Bundle {
        kind: BUNDLE_KIND.into(),
        op: OP_PROVIDER.into(),
        target: selector.into(),
        from: roster.local_name.clone(),
        from_key: hex::encode(&me.public),
        to: peer.into(),
        to_key: hex::encode(&to_key),
        at: now_ms,
        ..Bundle::default()
    };
    if pin.node_key != bundle.to_key {
        return Err(format!("peer_pq_key_stale:{peer} (pinned under another mesh key; pin its current pq-key)"));
    }
    seal_payload(&mut bundle, &pin, payload)?;
    bundle.sig = hex::encode(&me.sign(&bundle.signed_bytes())?);
    Ok(bundle)
}

/// Verify and open a provider share bundle addressed to this node (guests allowed).
pub(crate) fn provider_open(
    roster: &Roster,
    me: Result<NodeKey, String>,
    text: &str,
    expect_from: &str,
) -> Result<(Bundle, Zeroizing<Vec<u8>>), String> {
    if !roster.signed {
        return Err("roster_unsigned:roles and keys must come from the fleet-key-signed mesh roster".to_string());
    }
    if text.len() > MAX_BUNDLE {
        return Err("bundle_unreadable:too_large".to_string());
    }
    let bundle: Bundle = serde_json::from_str(text.trim()).map_err(|_| "bundle_unreadable".to_string())?;
    if bundle.kind != BUNDLE_KIND || bundle.op != OP_PROVIDER {
        return Err("bundle_unreadable:kind".to_string());
    }
    fleet::valid_node(&bundle.from)?;
    fleet::valid_node(&bundle.to)?;
    if bundle.from != expect_from {
        return Err(format!("bundle_sender_mismatch:{} (expected {})", bundle.from, expect_from));
    }
    let me = me?;
    if bundle.to != roster.local_name || bundle.to_key != hex::encode(&me.public) {
        return Err(format!("bundle_not_for_this_node:{} (sealed for {})", roster.local_name, bundle.to));
    }
    me_in_roster(roster, &me)?;
    let from_key = peer_member(roster, &bundle.from)?;
    if from_key != bundle.from_key {
        return Err(format!("bundle_sender_unverified:{}", bundle.from));
    }
    let sender = key32(&bundle.from_key, "bundle_tampered")?;
    let signature = hex::decode(&bundle.sig).ok_or_else(|| "bundle_tampered:signature".to_string())?;
    UnparsedPublicKey::new(&ED25519, sender)
        .verify(&bundle.signed_bytes(), &signature)
        .map_err(|_| "bundle_tampered:signature".to_string())?;
    let plain = open_payload(&me, &bundle)?;
    Ok((bundle, plain))
}

fn seal_payload(bundle: &mut Bundle, pin: &PqPin, plain: &[u8]) -> Result<(), String> {
    let peer = &bundle.to;
    let to_key = key32(&bundle.to_key, "peer_key_invalid")?;
    let ek_bytes = hex::decode(&pin.mlkem768).ok_or_else(|| "pq_key_invalid".to_string())?;
    if sha256_hex(&ek_bytes) != pin.fingerprint {
        return Err(format!("pq_key_invalid:{peer}"));
    }
    let ek = encapsulation_key(&ek_bytes)?;
    let ephemeral = Zeroizing::new(random::<32>()?);
    let epk = MontgomeryPoint::mul_base_clamped(*ephemeral);
    let shared = montgomery(&to_key)?.mul_clamped(*ephemeral);
    let m = Zeroizing::new(random::<32>()?);
    let (kem_ct, pq_shared) = ek.encapsulate_deterministic(&Array::from(*m));
    let pq_shared = Zeroizing::new(pq_shared.to_vec());
    bundle.pq_key = pin.fingerprint.clone();
    bundle.kem_ct = hex::encode(kem_ct.as_slice());
    let key = wrap_key(&shared, &pq_shared, epk.as_bytes(), &to_key, &bundle.pq_key, kem_ct.as_slice())?;
    let nonce = random::<24>()?;
    bundle.epk = hex::encode(epk.as_bytes());
    bundle.nonce = hex::encode(&nonce);
    let cipher = XChaCha20Poly1305::new(key.as_ref().into());
    let sealed = cipher
        .encrypt(XNonce::from_slice(&nonce), Payload { msg: plain, aad: &bundle.aad() })
        .map_err(|_| "bundle_seal".to_string())?;
    bundle.ct = hex::encode(&sealed);
    Ok(())
}

fn verify_header(roster: &Roster, me: &NodeKey, bundle: &Bundle) -> Result<(), String> {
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
    Ok(())
}

fn open_payload(me: &NodeKey, bundle: &Bundle) -> Result<Zeroizing<Vec<u8>>, String> {
    // Open: only this node's key does (both halves of it, for v2).
    let key = open_key(me, bundle)?;
    let nonce = hex::decode(&bundle.nonce).filter(|nonce| nonce.len() == 24).ok_or_else(|| "bundle_tampered".to_string())?;
    let sealed = hex::decode(&bundle.ct).ok_or_else(|| "bundle_tampered".to_string())?;
    let plain = Zeroizing::new(
        XChaCha20Poly1305::new(key.as_ref().into())
            .decrypt(XNonce::from_slice(&nonce), Payload { msg: &sealed, aad: &bundle.aad() })
            .map_err(|_| "bundle_tampered:aead".to_string())?,
    );
    Ok(plain)
}

const OP_STRING: &str = "string-replica";

/// Only the dedicated namespace can be replicated, never SSH, provider or registry entries.
pub fn string_entry_name(id: &str) -> Result<String, String> {
    fleet::valid_node(id).map_err(|_| "string_id_invalid".to_string())?;
    if matches!(id, "." | "..") {
        return Err("string_id_invalid".into());
    }
    Ok(format!("string/{id}"))
}

pub(crate) fn check_string(bytes: &[u8]) -> Result<(), String> {
    if bytes.is_empty() || bytes.contains(&0) || std::str::from_utf8(bytes).is_err() {
        return Err("string_invalid".into());
    }
    Ok(())
}

/// Operator metadata only. Never route a string through a reveal or file API.
pub(crate) fn string_control(vault: &mut Vault, actor: &Actor, request: &serde_json::Value) -> Result<serde_json::Value, String> {
    use serde_json::json;
    vault.authorize_admin(actor)?;
    let action = request["action"].as_str().ok_or("invalid_action")?;
    let mut reply = json!({"ok":true});
    if action != "list" {
        let id = request["name"].as_str().ok_or("invalid_key_name")?;
        let name = string_entry_name(id)?;
        let meta = vault.get_meta(&name);
        if meta.as_ref().is_some_and(|m| m.kind != Kind::Secret) {
            return Err("string_entry_unavailable".into());
        }
        let version = meta.map(|m| m.version);
        if let Some(expected) = request.get("expected") {
            if expected.as_u64() != Some(version.unwrap_or_default() as u64) {
                return Err("key_changed".into());
            }
        }
        reply["name"] = json!(id);
        match action {
            "add" | "create" if version.is_some() => return Err("key_already_exists".into()),
            "get" | "update" | "remove" | "delete" if version.is_none() => return Err("key_not_found".into()),
            "get" => reply["version"] = json!(version),
            "remove" | "delete" => {
                if request["confirm"].as_str() != Some(id) { return Err("confirmation_required".into()); }
                vault.delete(&name, actor)?;
                reply["removed"] = json!(true);
            }
            "add" | "create" | "update" | "set" => {
                let value = request["value"].as_str().ok_or("key_value_required")?;
                check_string(value.as_bytes())?;
                let meta = vault.set(&name, Kind::Secret, value.as_bytes(), actor)?;
                reply["version"] = json!(meta.version);
                reply["replaced"] = json!(version.is_some());
            }
            _ => return Err("invalid_action".into()),
        }
    }
    let names: Vec<_> = vault.list().into_iter().filter_map(|(name, meta)| {
        let id = name.strip_prefix("string/")?;
        (meta.kind == Kind::Secret && string_entry_name(id).is_ok()).then(|| id.to_owned())
    }).collect();
    reply["names"] = json!(names);
    Ok(reply)
}

/// Return one signed, hybrid-only envelope. The caller handles private delivery.
pub fn share_string(
    vault: &mut Vault, roster: &Roster, me: &NodeKey, id: &str, peer: &str, actor: &Actor, now_ms: i64,
) -> Result<Bundle, String> {
    vault.authorize_admin(actor)?;
    let name = string_entry_name(id)?;
    fleet::valid_node(peer)?;
    peer_master(roster, &roster.local_name)?;
    me_in_roster(roster, me)?;
    let to_key = peer_master(roster, peer)?;
    if peer == roster.local_name || to_key == hex::encode(&me.public) {
        return Err("share_to_self".into());
    }
    let registry = fleet::load(vault)?;
    let pin = registry.pq_keys.get(peer).ok_or("peer_pq_key_unpinned")?;
    if pin.node_key != to_key {
        return Err("peer_pq_key_stale".into());
    }
    if vault.get_meta(&name).map(|m| m.kind) != Some(Kind::Secret) {
        return Err("string_entry_unavailable".into());
    }
    let mut bundle = Bundle {
        kind: BUNDLE_KIND.into(), op: OP_STRING.into(), target: id.into(),
        from: roster.local_name.clone(), from_key: hex::encode(&me.public),
        to: peer.into(), to_key: to_key.into(), at: now_ms, ..Bundle::default()
    };
    let value = vault.use_by_ref(&name, &Actor::Kernel)?;
    check_string(&value)?;
    seal_payload(&mut bundle, pin, &value)?;
    bundle.sig = hex::encode(&me.sign(&bundle.signed_bytes())?);
    if serde_json::to_vec(&bundle).map_err(|_| "bundle_encode")?.len() > MAX_BUNDLE {
        return Err("bundle_unreadable:too_large".into());
    }
    vault.note("string-seal", actor, &format!("{name}>{peer}"), 0, "ok")?;
    Ok(bundle)
}

/// Require an explicit expected entry and sender. Caller serializes vault mutations.
pub fn import_string(
    vault: &mut Vault, roster: &Roster, me: &NodeKey, id: &str, peer: &str, text: &str, actor: &Actor,
) -> Result<(), String> {
    vault.authorize_admin(actor)?;
    let name = string_entry_name(id)?;
    fleet::valid_node(peer)?;
    peer_master(roster, &roster.local_name)?;
    if text.len() > MAX_BUNDLE {
        return Err("bundle_unreadable:too_large".into());
    }
    let bundle: Bundle = serde_json::from_str(text).map_err(|_| "bundle_unreadable")?;
    if bundle.kind != BUNDLE_KIND || bundle.op != OP_STRING || bundle.target != id || bundle.from != peer
        || peer == roster.local_name || bundle.from_key == bundle.to_key {
        return Err("string_bundle_mismatch".into());
    }
    verify_header(roster, me, &bundle)?;
    let mut registry = fleet::load(vault)?;
    if registry.string_imports.get(id).is_some_and(|at| *at >= bundle.at) {
        return Err("string_bundle_replay".into());
    }
    if vault.get_meta(&name).is_some() {
        return Err("string_entry_exists".into());
    }
    let value = open_payload(me, &bundle)?;
    check_string(&value)?;
    // Consume first: a failed create requires a fresh share, never a replay after deletion.
    registry.string_imports.insert(id.into(), bundle.at);
    fleet::save(vault, &registry, actor)?;
    let meta = vault.set(&name, Kind::Secret, &value, actor)?;
    vault.note("string-import", actor, &format!("{name}<{peer}"), meta.version, "ok")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::store::FileStore;
    use crate::VaultOptions;

    const PLANTED: &str = "planted-fleet-value-7c1e";

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "wa-fleet-sync-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
        ));
        std::fs::create_dir_all(&dir).expect("temp dir");
        dir
    }

    fn vault(dir: &std::path::Path) -> Vault {
        let mut keystore = wa_keystore::Keystore::open(
            &wa_keystore::Options::new(dir).with_protection(wa_keystore::Protection::PassphraseFile).with_passphrase("fleet-sync-test"),
        )
        .expect("keystore");
        keystore.ensure_root().expect("root");
        let keystore = Arc::new(keystore);
        Vault::open(Box::new(keystore.for_namespace("vault")), Box::new(FileStore::new(dir)), VaultOptions::default()).expect("vault")
    }

    fn roster(local: &str, a: &NodeKey, b: &NodeKey) -> Roster {
        Roster::parse(&format!(
            r#"{{"nodes":[{{"name":"avell","role":"master","local_node":{},"public_key":"{}"}},
            {{"name":"openclaw","role":"master","local_node":{},"public_key":"{}"}}]}}"#,
            local == "avell",
            hex::encode(&a.public),
            local == "openclaw",
            hex::encode(&b.public)
        ))
        .map(|mut roster| {
            // What `Roster::read_signed` returns once the signed roster agreed (fleet.rs tests the overlay).
            roster.signed = true;
            roster
        })
        .expect("roster")
    }

    struct Pair {
        sender: Vault,
        receiver: Vault,
        from: Roster,
        to: Roster,
        a: [u8; 32],
        b: [u8; 32],
    }

    /// avell holds a fleet entry for `testnode` and has pinned openclaw's ML-KEM key.
    fn pair(name: &str) -> Pair {
        let (a, b) = ([3u8; 32], [4u8; 32]);
        let (ka, kb) = (NodeKey::from_seed(a).unwrap(), NodeKey::from_seed(b).unwrap());
        let (from, to) = (roster("avell", &ka, &kb), roster("openclaw", &ka, &kb));
        let mut sender = vault(&temp(&format!("{name}-a")));
        let receiver = vault(&temp(&format!("{name}-b")));
        let mut registry = fleet::Registry::default();
        registry.nodes.insert("testnode".into(), Record { role: "guest".into(), scope: "fleet".into(), ..Record::default() });
        fleet::save(&mut sender, &registry, &Actor::Kernel).unwrap();
        sender.set(&fleet::entry_name("testnode"), Kind::Secret, PLANTED.as_bytes(), &Actor::Kernel).unwrap();
        let doc = pq_key(&to, NodeKey::from_seed(b), 1).unwrap();
        pq_pin(&mut sender, &from, &serde_json::to_string(&doc).unwrap(), &Actor::Kernel).unwrap();
        Pair { sender, receiver, from, to, a, b }
    }

    #[test]
    fn first_provider_share_needs_no_hosted_broker() {
        let mut pair = pair("provider-first");
        let actor = Actor::Kernel;
        let payload = serde_json::json!({"kind":"provider", "provider":"opencode-go",
            "selector":"opencode-go", "value":PLANTED});
        let bundle = provider_seal(&mut pair.sender, &pair.from, NodeKey::from_seed(pair.a),
            "opencode-go", "openclaw", &serde_json::to_vec(&payload).unwrap(), &actor, 42).unwrap();
        let text = serde_json::to_string(&bundle).unwrap();
        let import = |v: &mut Vault| crate::broker::provider_import(v, &pair.to,
            NodeKey::from_seed(pair.b), &text, "avell", &actor, 43);
        assert!(crate::broker::provider_list(&pair.receiver).unwrap().iter().all(|p| p["present"] == false));
        assert!(pair.receiver.get_meta("broker/providers-v1").is_none());
        import(&mut pair.receiver).unwrap();
        let list = crate::broker::provider_list(&pair.receiver).unwrap();
        assert!(list.iter().any(|p| p["name"] == "opencode-go" && p["present"] == true));
        assert!(!serde_json::to_string(&list).unwrap().contains(PLANTED));
        assert!(pair.receiver.get_meta("broker/v1").is_none());
        assert!(import(&mut pair.receiver).unwrap_err().starts_with("provider_share_superseded"));
    }

    fn share_now(pair: &mut Pair, at: i64) -> Bundle {
        share(&mut pair.sender, &pair.from, NodeKey::from_seed(pair.a), "testnode", "openclaw", false, &Actor::Kernel, at, &mut |_| Ok(())).unwrap().0
    }

    fn import_now(pair: &mut Pair, bundle: &Bundle, allow_v1: bool) -> Result<Imported, String> {
        let text = serde_json::to_string(bundle).unwrap();
        import(&mut pair.receiver, &pair.to, NodeKey::from_seed(pair.b), &text, allow_v1, &Actor::Kernel)
    }

    #[test]
    fn string_stale_writer_cannot_replace_another_entry_or_fork_audit() {
        let dir = temp("stale");
        let mut first = vault(&dir);
        let mut stale = vault(&dir);
        let add = |id: &str| serde_json::json!({"action":"add","name":id,"value":PLANTED});
        string_control(&mut first, &Actor::Kernel, &add("one")).unwrap();
        assert_eq!(string_control(&mut stale, &Actor::Kernel, &add("two")).unwrap_err(), "vault_changed_reopen");
        let current = vault(&dir);
        assert!(current.value_matches("string/one", PLANTED.as_bytes()));
        assert!(current.get_meta("string/two").is_none());
        current.verify_audit().unwrap();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn string_replica_is_create_only_and_consumed_after_delete() {
        let mut p = pair("string");
        let (a, b) = (NodeKey::from_seed(p.a).unwrap(), NodeKey::from_seed(p.b).unwrap());
        let actor = Actor::Kernel;
        let name = string_entry_name("sample").unwrap();
        let value = format!("  {PLANTED}\nλ  ");
        use serde_json::json;
        let add = json!({"action":"add","name":"sample","value":value});
        assert!(string_control(&mut p.sender, &Actor::Component("model".into()), &add).is_err());
        let reply = string_control(&mut p.sender, &actor, &add).unwrap();
        assert!(!reply.to_string().contains(PLANTED));
        assert!(string_control(&mut p.sender, &actor, &add).is_err());
        let send = |p: &mut Pair, who: &Actor| share_string(&mut p.sender, &p.from, &a, "sample", "openclaw", who, 10);
        assert!(send(&mut p, &Actor::Component("model".into())).is_err());
        p.from.signed = false;
        assert!(send(&mut p, &actor).is_err());
        p.from.signed = true;
        let mut bundle = send(&mut p, &actor).unwrap();
        let text = serde_json::to_string(&bundle).unwrap();
        assert!(!text.contains(PLANTED));
        assert!(import_now(&mut p, &bundle, true).is_err());
        let receive = |p: &mut Pair, text: &str| import_string(&mut p.receiver, &p.to, &b, "sample", "avell", text, &actor);
        assert!(import_string(&mut p.receiver, &p.to, &b, "sample", "avell", &text, &Actor::Component("model".into())).is_err());
        assert!(import_string(&mut p.receiver, &p.to, &b, "other", "avell", &text, &actor).is_err());
        p.to.signed = false;
        assert!(receive(&mut p, &text).is_err());
        p.to.signed = true;
        bundle.ct.push_str("00");
        assert!(receive(&mut p, &serde_json::to_string(&bundle).unwrap()).is_err());
        resign(&mut bundle, p.a);
        assert_eq!(receive(&mut p, &serde_json::to_string(&bundle).unwrap()).unwrap_err(), "bundle_tampered:aead");
        p.receiver.set(&name, Kind::Secret, b"local", &actor).unwrap();
        assert_eq!(receive(&mut p, &text).unwrap_err(), "string_entry_exists");
        assert!(p.receiver.value_matches(&name, b"local"));
        p.receiver.delete(&name, &actor).unwrap();
        receive(&mut p, &text).unwrap();
        assert!(p.receiver.value_matches(&name, value.as_bytes()));
        let get = json!({"action":"get","name":"sample"});
        let reply = string_control(&mut p.receiver, &actor, &get).unwrap();
        assert_eq!(reply["names"], json!(["sample"]));
        assert!(!reply.to_string().contains(PLANTED));
        let update = json!({"action":"update","name":"sample","expected":1,"value":"x"});
        string_control(&mut p.receiver, &actor, &update).unwrap();
        assert!(string_control(&mut p.receiver, &actor, &update).is_err());
        let delete = json!({"action":"delete","name":"sample","confirm":"sample"});
        string_control(&mut p.receiver, &actor, &delete).unwrap();
        assert_eq!(receive(&mut p, &text).unwrap_err(), "string_bundle_replay");
        assert!(p.receiver.get_meta(&name).is_none());
        for vault in [&p.sender, &p.receiver] {
            assert!(!vault.audit_lines().join("\n").contains(PLANTED));
        }
    }

    fn resign(bundle: &mut Bundle, seed: [u8; 32]) {
        bundle.sig = hex::encode(&NodeKey::from_seed(seed).unwrap().sign(&bundle.signed_bytes()).unwrap());
    }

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
        bundle.kem_ct = "00".into();
        assert_ne!(before, bundle.signed_bytes());
    }

    #[test]
    fn a_v1_bundle_serializes_exactly_as_v1_did() {
        let bundle = Bundle { kind: BUNDLE_KIND_V1.into(), op: OP_SHARE.into(), ..Bundle::default() };
        let text = String::from_utf8(bundle.signed_bytes()).unwrap();
        assert!(!text.contains("kem_ct") && !text.contains("pq_key"), "{text}");
    }

    #[test]
    fn the_mlkem_key_is_stable_per_node_and_distinct_between_nodes() {
        let a = NodeKey::from_seed([1u8; 32]).unwrap();
        assert_eq!(a.mlkem_public(), NodeKey::from_seed([1u8; 32]).unwrap().mlkem_public());
        assert_ne!(a.mlkem_public(), NodeKey::from_seed([2u8; 32]).unwrap().mlkem_public());
        assert_eq!(a.mlkem_public().len(), MLKEM768_EK);
    }

    #[test]
    fn hybrid_round_trip_and_no_value_in_the_bundle() {
        let mut pair = pair("roundtrip");
        let bundle = share_now(&mut pair, 10);
        assert_eq!(bundle.kind, BUNDLE_KIND);
        assert_eq!(hex::decode(&bundle.kem_ct).unwrap().len(), MLKEM768_CT);
        let text = serde_json::to_string(&bundle).unwrap();
        assert!(!text.contains(PLANTED) && !text.contains(&hex::encode(PLANTED.as_bytes())));
        assert!(!text.contains(&hex::encode(&pair.a)) && !text.contains(&hex::encode(&pair.b)));
        let imported = import_now(&mut pair, &bundle, false).unwrap();
        assert!(imported.line.starts_with("ssh/testnode: received from avell"), "{}", imported.line);
        assert!(imported.warning.is_none());
        assert!(pair.receiver.value_matches("ssh/testnode", PLANTED.as_bytes()));
    }

    #[test]
    fn either_ciphertext_changed_is_refused_even_when_re_signed() {
        // The signature refuses any change first; re-signing with the sender's own key isolates the KEM:
        // a changed ML-KEM ciphertext (implicit rejection: another secret) or X25519 ephemeral key gives
        // another content key, and the AEAD refuses.
        let mut pair = pair("tamper");
        let bundle = share_now(&mut pair, 10);
        let mut kem = bundle.clone();
        kem.kem_ct.replace_range(40..41, if &kem.kem_ct[40..41] == "0" { "1" } else { "0" });
        assert!(import_now(&mut pair, &kem, false).unwrap_err().starts_with("bundle_tampered:signature"));
        resign(&mut kem, pair.a);
        assert_eq!(import_now(&mut pair, &kem, false).unwrap_err(), "bundle_tampered:aead");
        let mut x = bundle.clone();
        x.epk = hex::encode(MontgomeryPoint::mul_base_clamped([5u8; 32]).as_bytes());
        resign(&mut x, pair.a);
        assert_eq!(import_now(&mut pair, &x, false).unwrap_err(), "bundle_tampered:aead");
        assert!(pair.receiver.get_meta("ssh/testnode").is_none());
        assert!(import_now(&mut pair, &bundle, false).is_ok());
    }

    #[test]
    fn the_x25519_secret_alone_does_not_open_a_v2_bundle() {
        let mut pair = pair("xonly");
        let bundle = share_now(&mut pair, 10);
        let receiver = NodeKey::from_seed(pair.b).unwrap();
        let epk = MontgomeryPoint(key32(&bundle.epk, "").unwrap());
        let shared = epk.mul_clamped(*receiver.x25519_scalar());
        let guess = wrap_key(&shared, &[0u8; 32], epk.as_bytes(), &receiver.public, &bundle.pq_key, &hex::decode(&bundle.kem_ct).unwrap()).unwrap();
        let nonce = hex::decode(&bundle.nonce).unwrap();
        let sealed = hex::decode(&bundle.ct).unwrap();
        let opened = XChaCha20Poly1305::new(guess.as_ref().into()).decrypt(XNonce::from_slice(&nonce), Payload { msg: &sealed, aad: &bundle.aad() });
        assert!(opened.is_err());
        assert_ne!(*guess, *open_key(&receiver, &bundle).unwrap());
    }

    #[test]
    fn a_classical_v1_bundle_is_refused_unless_allowed_and_then_warned() {
        let mut pair = pair("v1");
        // A genuine v1 bundle, sealed the way slice G sealed it (X25519 only).
        let receiver = NodeKey::from_seed(pair.b).unwrap();
        let mut bundle = Bundle {
            kind: BUNDLE_KIND_V1.into(),
            op: OP_SHARE.into(),
            target: "testnode".into(),
            from: "avell".into(),
            from_key: hex::encode(&NodeKey::from_seed(pair.a).unwrap().public),
            to: "openclaw".into(),
            to_key: hex::encode(&receiver.public),
            at: 20,
            ..Bundle::default()
        };
        let ephemeral = [6u8; 32];
        let epk = MontgomeryPoint::mul_base_clamped(ephemeral);
        let key = wrap_key_v1(&montgomery(&receiver.public).unwrap().mul_clamped(ephemeral), epk.as_bytes(), &receiver.public).unwrap();
        bundle.epk = hex::encode(epk.as_bytes());
        bundle.nonce = hex::encode(&[1u8; 24]);
        let inner = Inner { record: Record { role: "guest".into(), scope: "fleet".into(), ..Record::default() }, value: PLANTED.into() };
        let plain = serde_json::to_vec(&inner).unwrap();
        let sealed = XChaCha20Poly1305::new(key.as_ref().into())
            .encrypt(XNonce::from_slice(&[1u8; 24]), Payload { msg: &plain, aad: &bundle.aad() })
            .unwrap();
        bundle.ct = hex::encode(&sealed);
        resign(&mut bundle, pair.a);
        let refused = import_now(&mut pair, &bundle, false).unwrap_err();
        assert!(refused.starts_with("bundle_classical_v1:testnode"), "{refused}");
        assert!(pair.receiver.get_meta("ssh/testnode").is_none());
        let accepted = import_now(&mut pair, &bundle, true).unwrap();
        assert!(accepted.warning.as_deref().unwrap_or("").starts_with("WARNING ssh/testnode: accepted a classical v1 bundle"));
        assert!(pair.receiver.value_matches("ssh/testnode", PLANTED.as_bytes()));
    }

    #[test]
    fn a_pin_signed_by_a_key_the_roster_does_not_carry_is_refused_and_share_needs_a_pin() {
        let mut pair = pair("pin");
        // openclaw's name, avell's signature: the roster key for openclaw does not match.
        let mut doc = pq_key(&pair.to, NodeKey::from_seed(pair.b), 1).unwrap();
        doc.node_key = hex::encode(&NodeKey::from_seed(pair.a).unwrap().public);
        doc.sig = hex::encode(&NodeKey::from_seed(pair.a).unwrap().sign(&doc.signed_bytes()).unwrap());
        let refused = pq_pin(&mut pair.sender, &pair.from, &serde_json::to_string(&doc).unwrap(), &Actor::Kernel).unwrap_err();
        assert!(refused.starts_with("pq_key_unverified:openclaw"), "{refused}");
        let mut swapped = pq_key(&pair.to, NodeKey::from_seed(pair.b), 1).unwrap();
        swapped.mlkem768 = hex::encode(&NodeKey::from_seed([9u8; 32]).unwrap().mlkem_public());
        let refused = pq_pin(&mut pair.sender, &pair.from, &serde_json::to_string(&swapped).unwrap(), &Actor::Kernel).unwrap_err();
        assert_eq!(refused, "pq_key_tampered:signature");
        let mut registry = fleet::load(&mut pair.sender).unwrap();
        registry.pq_keys.clear();
        fleet::save(&mut pair.sender, &registry, &Actor::Kernel).unwrap();
        let unpinned = share(&mut pair.sender, &pair.from, NodeKey::from_seed(pair.a), "testnode", "openclaw", false, &Actor::Kernel, 5, &mut |_| Ok(()));
        assert!(unpinned.unwrap_err().starts_with("peer_pq_key_unpinned:openclaw"));
    }

    #[test]
    fn the_ml_kem_key_is_pinned_and_exported_only_under_the_signed_roster() {
        let mut pair = pair("signedpin");
        let doc = serde_json::to_string(&pq_key(&pair.to, NodeKey::from_seed(pair.b), 2).unwrap()).unwrap();
        // `wa nodes --json` alone (the rendezvous) names no key a pin may trust.
        let mut unsigned = pair.from.clone();
        unsigned.signed = false;
        assert!(pq_pin(&mut pair.sender, &unsigned, &doc, &Actor::Kernel).unwrap_err().starts_with("roster_unsigned"));
        let mut to_unsigned = pair.to.clone();
        to_unsigned.signed = false;
        assert!(pq_key(&to_unsigned, NodeKey::from_seed(pair.b), 2).unwrap_err().starts_with("roster_unsigned"));
        // The rendezvous contradicts the signed roster about the peer: no pin, and no share.
        let mut disputed = pair.from.clone();
        disputed.conflicts.insert("openclaw".into(), "key (rendezvous aa.., signed roster bb..)".into());
        assert!(pq_pin(&mut pair.sender, &disputed, &doc, &Actor::Kernel).unwrap_err().starts_with("roster_disagrees:openclaw key"));
        let refused = share(&mut pair.sender, &disputed, NodeKey::from_seed(pair.a), "testnode", "openclaw", false, &Actor::Kernel, 3, &mut |_| Ok(()));
        assert!(refused.unwrap_err().starts_with("roster_disagrees:openclaw key"));
        // A node.key that is not the signed roster's key for this node exports nothing.
        assert!(pq_key(&pair.to, NodeKey::from_seed([9u8; 32]), 2).unwrap_err().starts_with("roster_disagrees:openclaw key"));
        // The signed roster now carries another mesh key for openclaw: the old pin is stale.
        let mut rotated = pair.from.clone();
        rotated.keys.insert("openclaw".into(), hex::encode(&NodeKey::from_seed([9u8; 32]).unwrap().public));
        let stale = share(&mut pair.sender, &rotated, NodeKey::from_seed(pair.a), "testnode", "openclaw", false, &Actor::Kernel, 3, &mut |_| Ok(()));
        assert!(stale.unwrap_err().starts_with("peer_pq_key_stale:openclaw"));
    }

    #[test]
    fn a_v2_share_records_the_holder_only_after_delivery() {
        let mut pair = pair("deliver");
        let holders = |vault: &mut Vault| fleet::load(vault).unwrap().nodes.get("testnode").unwrap().held_by.clone();
        let failed = share(&mut pair.sender, &pair.from, NodeKey::from_seed(pair.a), "testnode", "openclaw", false, &Actor::Kernel, 7, &mut |_| {
            Err("bundle_exists:/tmp/x (an existing path is never overwritten)".to_string())
        });
        assert!(failed.unwrap_err().starts_with("bundle_exists"));
        assert!(!holders(&mut pair.sender).iter().any(|holder| holder == "openclaw"), "undelivered is not held");
        let mut delivered = None;
        let (bundle, _) = share(&mut pair.sender, &pair.from, NodeKey::from_seed(pair.a), "testnode", "openclaw", false, &Actor::Kernel, 8, &mut |bundle| {
            delivered = Some(bundle.clone());
            Ok(())
        })
        .unwrap();
        assert_eq!(delivered.as_ref().map(|b| b.kind.as_str()), Some(BUNDLE_KIND), "the v2 bundle is what is delivered");
        assert_eq!(delivered.unwrap().sig, bundle.sig);
        assert!(holders(&mut pair.sender).iter().any(|holder| holder == "openclaw"));
        assert!(import_now(&mut pair, &bundle, false).is_ok());
    }
}
