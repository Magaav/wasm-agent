//! Issuer-side use grants. No vault entry is exported. The caller supplies the
//! authenticated mesh identity and a live approval from local trusted state.
use crate::{
    fleet::{valid_node, Roster},
    fleet_sync::NodeKey,
    hex,
};
use serde::{Deserialize, Serialize};
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum Purpose {
    Inference,
    RepositoryRead,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Grant {
    pub issuer: String,
    pub recipient: String,
    pub recipient_key: String,
    pub purpose: Purpose,
    pub reference: String,
    pub issued_ms: i64,
    pub expires_ms: i64,
    pub id: [u8; 16],
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignedGrant {
    pub grant: Grant,
    pub signature: Vec<u8>,
}
impl Grant {
    fn message(&self) -> Result<Vec<u8>, String> {
        let mut m = b"wa-vault-use-v1\0".to_vec();
        serde_json::to_writer(&mut m, self).map_err(|_| "grant_encoding")?;
        Ok(m)
    }
    fn check(&self, r: &Roster, now: i64) -> Result<(), String> {
        if !r.signed {
            return Err("roster_unsigned".into());
        }
        for n in [&self.issuer, &self.recipient] {
            valid_node(n)?;
            if r.conflict(n).is_some() {
                return Err("roster_disagrees".into());
            }
        }
        if r.local_name != self.issuer || !r.is_master() || r.role(&self.issuer) != Some("master") {
            return Err("grant_not_master".into());
        }
        if self.recipient == self.issuer
            || !matches!(r.role(&self.recipient), Some("master" | "guest"))
            || r.key(&self.recipient) != Some(self.recipient_key.as_str())
            || hex::decode(&self.recipient_key).map(|k| k.len()) != Some(32)
        {
            return Err("grant_recipient".into());
        }
        let prefix = match self.purpose {
            Purpose::Inference => "delegated/inference/",
            Purpose::RepositoryRead => "delegated/repository-read/",
        };
        let alias = self
            .reference
            .strip_prefix(prefix)
            .ok_or("grant_reference")?;
        if alias.is_empty()
            || alias.len() > 64
            || !alias
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        {
            return Err("grant_reference".into());
        }
        if self.issued_ms < 0
            || now < self.issued_ms
            || now >= self.expires_ms
            || self.expires_ms - self.issued_ms > 3600000
        {
            return Err("grant_time".into());
        }
        Ok(())
    }
    pub fn sign(self, r: &Roster, key: &NodeKey, now: i64) -> Result<SignedGrant, String> {
        self.check(r, now)?;
        if r.key(&self.issuer) != Some(hex::encode(&key.public).as_str()) {
            return Err("grant_wrong_signer".into());
        }
        let signature = key.sign_bytes(&self.message()?)?;
        Ok(SignedGrant {
            grant: self,
            signature,
        })
    }
}
impl SignedGrant {
    /// `approved` is the complete local approval, never a field taken from the request.
    pub fn verify(
        &self,
        r: &Roster,
        authenticated_peer: &str,
        reference: &str,
        purpose: Purpose,
        approved: Option<&Grant>,
        now: i64,
    ) -> Result<(), String> {
        let g = &self.grant;
        g.check(r, now)?;
        if reference != g.reference
            || approved != Some(g)
            || authenticated_peer != g.recipient
            || purpose != g.purpose
        {
            return Err("grant_not_authorized".into());
        }
        let pk = hex::decode(r.key(&g.issuer).ok_or("grant_no_key")?).ok_or("grant_bad_key")?;
        ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, pk)
            .verify(&g.message()?, &self.signature)
            .map_err(|_| "grant_bad_signature".into())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn delegation_is_bound_to_live_approval() {
        let key = NodeKey::from_seed([1; 32]).unwrap();
        let guest = NodeKey::from_seed([2; 32]).unwrap();
        let mut r = Roster {
            local_name: "master1".into(),
            local_role: "master".into(),
            signed: true,
            ..Default::default()
        };
        for (n, role, k) in [("master1", "master", &key), ("guest1", "guest", &guest)] {
            r.roles.insert(n.into(), role.into());
            r.keys.insert(n.into(), hex::encode(&k.public));
        }
        let g = Grant {
            issuer: "master1".into(),
            recipient: "guest1".into(),
            recipient_key: hex::encode(&guest.public),
            purpose: Purpose::Inference,
            reference: "delegated/inference/test".into(),
            issued_ms: 1,
            expires_ms: 100,
            id: [7; 16],
        };
        assert!(g.clone().sign(&r, &guest, 1).is_err());
        let mut s = g.clone().sign(&r, &key, 1).unwrap();
        use Purpose::*;
        s.verify(&r, "guest1", &g.reference, Inference, Some(&g), 1)
            .unwrap();
        assert!(s
            .verify(
                &r,
                "guest1",
                "delegated/inference/other",
                Inference,
                Some(&g),
                1
            )
            .is_err());
        for reference in [
            "ssh/host",
            "fleet/registry",
            "delegated/inference/*",
            "delegated/inference/../private",
            "delegated/repository-read/test",
        ] {
            let mut bad = g.clone();
            bad.reference = reference.into();
            assert!(bad.sign(&r, &key, 1).is_err());
        }
        for (p, op, a, t) in [
            ("guest2", Inference, Some(&g), 2),
            ("guest1", RepositoryRead, Some(&g), 2),
            ("guest1", Inference, None, 2),
            ("guest1", Inference, Some(&g), 100),
            ("guest1", Inference, Some(&g), 0),
        ] {
            assert!(s.verify(&r, p, &g.reference, op, a, t).is_err())
        }
        r.signed = false;
        assert!(s
            .verify(&r, "guest1", &g.reference, Inference, Some(&g), 2)
            .is_err());
        r.signed = true;
        r.conflicts.insert("guest1".into(), "revoked".into());
        assert!(s
            .verify(&r, "guest1", &g.reference, Inference, Some(&g), 2)
            .is_err());
        r.conflicts.clear();
        s.grant.expires_ms += 1;
        assert!(s
            .verify(&r, "guest1", &g.reference, Inference, Some(&s.grant), 2)
            .is_err());
    }
}
