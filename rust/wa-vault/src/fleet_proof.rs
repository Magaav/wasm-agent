//! A proof made on another node, signed with that node's mesh identity (land-free-fleet item 3, Victor 15/12).
//!
//! The fleet lane's direction is "one lane writes main, every node proves". A proof that arrives from another node is
//! trusted ONLY by its signature, checked against the key the fleet-key-signed mesh roster carries for that node, and
//! only when that node is a master there ([`crate::fleet::Roster::read_signed`]: the rendezvous' `wa nodes --json` is
//! cross-checked and never trusted alone - the G36/PQ review lesson of 15/12). Nothing here reads a vault entry.
//!
//! The envelope (`wa-proof-v1`): `{kind, node, node_key, record, sig}`. `record` is the proof record as ONE string (the
//! bytes the prover signed, re-serialised by nobody); `sig` is ed25519 over `wa-proof-v1|<node>|<node_key>|<record>` with
//! the prover's `node.key`. The domain string keeps a proof signature from ever verifying as a share bundle, a roster or
//! a mesh call.
//!
//! Fail closed, each refusal by name: `roster_unsigned:*`, `proof_kind_unknown`, `proof_record_not_json`,
//! `proof_node_mismatch` (the record names another node), `proof_node_unknown:<n>`, `proof_node_not_master:<n>`,
//! `roster_disagrees:<n> <why>`, `proof_key_mismatch:<n>` (the envelope's key is not the signed roster's),
//! `proof_bad_signature:<n>`.
use crate::fleet::Roster;
use crate::fleet_sync::NodeKey;
use crate::hex;

pub const PROOF_KIND: &str = "wa-proof-v1";
/// A proof record is a few KB; anything far larger is not one.
pub const MAX_PROOF: usize = 256 * 1024;

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SignedProof {
    pub kind: String,
    pub node: String,
    pub node_key: String,
    pub record: String,
    pub sig: String,
}

fn message(node: &str, node_key: &str, record: &str) -> Vec<u8> {
    format!("{PROOF_KIND}|{node}|{node_key}|{record}").into_bytes()
}

/// The record's own `node`, when it names one, must be the signer: a node never signs a proof it says another made.
fn record_node(record: &str) -> Result<Option<String>, String> {
    let value: serde_json::Value = serde_json::from_str(record).map_err(|_| "proof_record_not_json".to_string())?;
    if !value.is_object() {
        return Err("proof_record_not_json".to_string());
    }
    Ok(value.get("node").and_then(|node| node.as_str()).map(str::to_string))
}

/// Sign `record` as this node. The roster must be the signed one and this `node.key` the key it names for this node,
/// or a proof would be signed that no lane could verify.
pub fn sign(roster: &Roster, me: &NodeKey, record: &str) -> Result<SignedProof, String> {
    if !roster.signed {
        return Err("roster_unsigned:a proof is signed only against the fleet-key-signed mesh roster".to_string());
    }
    if record.len() > MAX_PROOF {
        return Err("proof_too_large".to_string());
    }
    let node = roster.local_name.clone();
    if let Some(named) = record_node(record)? {
        if named != node {
            return Err(format!("proof_node_mismatch:the record names {named}, this node is {node}"));
        }
    }
    let key = hex::encode(&me.public);
    match roster.key(&node) {
        Some(signed_key) if signed_key == key => {}
        _ => return Err(format!("roster_disagrees:{node} key (this node.key is not the signed roster's key for it)")),
    }
    let sig = me.sign_bytes(&message(&node, &key, record))?;
    Ok(SignedProof { kind: PROOF_KIND.into(), node, node_key: key, record: record.to_string(), sig: hex::encode(&sig) })
}

/// Verify a proof against the signed roster: the record it carries, or the refusal by name.
pub fn verify(roster: &Roster, text: &str) -> Result<serde_json::Value, String> {
    if !roster.signed {
        return Err("roster_unsigned:a remote proof is trusted only against the fleet-key-signed mesh roster".to_string());
    }
    if text.len() > MAX_PROOF {
        return Err("proof_too_large".to_string());
    }
    let proof: SignedProof = serde_json::from_str(text.trim()).map_err(|_| "proof_unreadable".to_string())?;
    if proof.kind != PROOF_KIND {
        return Err(format!("proof_kind_unknown:{}", proof.kind));
    }
    crate::fleet::valid_node(&proof.node)?;
    let node = proof.node.as_str();
    if let Some(why) = roster.conflict(node) {
        return Err(format!("roster_disagrees:{node} {why}"));
    }
    match roster.role(node) {
        None => return Err(format!("proof_node_unknown:{node} (not in the signed mesh roster)")),
        Some("master") => {}
        Some(role) => return Err(format!("proof_node_not_master:{node} ({role} in the signed mesh roster)")),
    }
    let signed_key = roster.key(node).ok_or_else(|| format!("proof_node_unknown:{node} (the signed roster carries no key for it)"))?;
    if proof.node_key.to_ascii_lowercase() != signed_key {
        return Err(format!("proof_key_mismatch:{node} (the proof carries {}.., the signed roster {}..)",
            proof.node_key.get(..16).unwrap_or(&proof.node_key), signed_key.get(..16).unwrap_or(signed_key)));
    }
    let public = hex::decode(signed_key).filter(|bytes| bytes.len() == 32).ok_or_else(|| format!("proof_node_unknown:{node} (malformed key)"))?;
    let sig = hex::decode(&proof.sig).ok_or_else(|| format!("proof_bad_signature:{node}"))?;
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, public)
        .verify(&message(node, signed_key, &proof.record), &sig)
        .map_err(|_| format!("proof_bad_signature:{node}"))?;
    if let Some(named) = record_node(&proof.record)? {
        if named != node {
            return Err(format!("proof_node_mismatch:the record names {named}, it is signed by {node}"));
        }
    }
    serde_json::from_str(&proof.record).map_err(|_| "proof_record_not_json".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn public_of(seed: u8) -> String {
        use ring::signature::KeyPair;
        hex::encode(ring::signature::Ed25519KeyPair::from_seed_unchecked(&[seed; 32]).unwrap().public_key().as_ref())
    }

    /// What `Roster::read_signed` answers once the overlay is done: roles and keys from the signed roster.
    fn view(local: &str, nodes: &[(&str, &str, String)], conflicts: &[(&str, &str)]) -> Roster {
        let mut roster = Roster { local_name: local.into(), signed: true, ..Roster::default() };
        for (name, role, key) in nodes {
            roster.roles.insert(name.to_string(), role.to_string());
            roster.keys.insert(name.to_string(), key.clone());
            if *name == local {
                roster.local_role = role.to_string();
            }
        }
        for (name, why) in conflicts {
            roster.conflicts.insert(name.to_string(), why.to_string());
        }
        roster
    }

    fn fleet() -> Vec<(&'static str, &'static str, String)> {
        vec![("avell", "master", public_of(1)), ("openclaw", "master", public_of(2)), ("mail", "guest", public_of(4))]
    }

    const RECORD: &str = r#"{"kind":"wa-remote-proof","node":"openclaw","branch":"change/x","tip":"abc","verdict":"green"}"#;

    #[test]
    fn a_master_signs_a_proof_and_the_lane_verifies_it_against_the_signed_roster() {
        let prover = view("openclaw", &fleet(), &[]);
        let key = NodeKey::from_seed([2; 32]).unwrap();
        let proof = sign(&prover, &key, RECORD).expect("a master signs");
        assert_eq!((proof.kind.as_str(), proof.node.as_str()), (PROOF_KIND, "openclaw"));
        let lane = view("avell", &fleet(), &[]);
        let record = verify(&lane, &serde_json::to_string(&proof).unwrap()).expect("the lane verifies it");
        assert_eq!(record["tip"], "abc");
    }

    #[test]
    fn every_forgery_is_refused_by_name() {
        let lane = view("avell", &fleet(), &[]);
        let key = NodeKey::from_seed([2; 32]).unwrap();
        let good = sign(&view("openclaw", &fleet(), &[]), &key, RECORD).unwrap();
        let text = |p: &SignedProof| serde_json::to_string(p).unwrap();

        let mut tampered = good.clone();
        tampered.record = tampered.record.replace("green", "GREEN");
        assert_eq!(verify(&lane, &text(&tampered)).unwrap_err(), "proof_bad_signature:openclaw");

        // mallory signs with its own key and claims openclaw, carrying its own key in the envelope.
        let mallory = NodeKey::from_seed([3; 32]).unwrap();
        let mut forged = good.clone();
        forged.node_key = hex::encode(&mallory.public);
        forged.sig = hex::encode(&mallory.sign_bytes(&message("openclaw", &forged.node_key, RECORD)).unwrap());
        assert!(verify(&lane, &text(&forged)).unwrap_err().starts_with("proof_key_mismatch:openclaw"));

        // A guest's proof, even correctly signed, does not land main.
        let guest_key = NodeKey::from_seed([4; 32]).unwrap();
        let guest_record = RECORD.replace("openclaw", "mail");
        let by_guest = sign(&view("mail", &fleet(), &[]), &guest_key, &guest_record).unwrap();
        assert!(verify(&lane, &text(&by_guest)).unwrap_err().starts_with("proof_node_not_master:mail"));

        // A node the signed roster does not name, and one the rendezvous contradicts.
        let mut ghost = good.clone();
        ghost.node = "ghost".into();
        assert!(verify(&lane, &text(&ghost)).unwrap_err().starts_with("proof_node_unknown:ghost"));
        let disputed = view("avell", &fleet(), &[("openclaw", "key (rendezvous aa.., signed roster bb..)")]);
        assert!(verify(&disputed, &text(&good)).unwrap_err().starts_with("roster_disagrees:openclaw key"));

        // The unsigned rendezvous answer is never enough.
        let mut unsigned = lane.clone();
        unsigned.signed = false;
        assert!(verify(&unsigned, &text(&good)).unwrap_err().starts_with("roster_unsigned:"));

        // Another kind, and a record that names a different node than the signer.
        let mut other_kind = good.clone();
        other_kind.kind = "wa-fleet-share-v1".into();
        assert!(verify(&lane, &text(&other_kind)).unwrap_err().starts_with("proof_kind_unknown"));
        assert!(sign(&view("openclaw", &fleet(), &[]), &key, &RECORD.replace("openclaw", "avell")).unwrap_err().starts_with("proof_node_mismatch"));
    }

    #[test]
    fn a_node_whose_key_is_not_the_signed_one_cannot_sign() {
        let wrong = NodeKey::from_seed([9; 32]).unwrap();
        assert!(sign(&view("openclaw", &fleet(), &[]), &wrong, RECORD).unwrap_err().starts_with("roster_disagrees:openclaw key"));
        let mut unsigned = view("openclaw", &fleet(), &[]);
        unsigned.signed = false;
        assert!(sign(&unsigned, &NodeKey::from_seed([2; 32]).unwrap(), RECORD).unwrap_err().starts_with("roster_unsigned:"));
    }
}
