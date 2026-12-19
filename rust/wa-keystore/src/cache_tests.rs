use super::*;
use std::{fs, os::unix::fs::DirBuilderExt, path::PathBuf};
use Action::*;

// Test-only file backend for ephemeral, synthetic bytes in a private directory.
struct Fake(PathBuf);
impl Store for Fake {
    fn serial(&self, n: &str) -> Result<Option<i32>, Refusal> {
        Ok(self.0.join(n).exists().then_some(1))
    }
    fn retire(&self, n: &str, _: i32) -> Result<(), Refusal> {
        self.remove(n)
    }
    fn load(&self, name: &str, _: usize) -> Result<Option<Buffer>, Refusal> {
        match fs::read(self.0.join(name)) {
            Ok(v) => Ok(Some(Zeroizing::new(v))),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => panic!("{e}"),
        }
    }
    fn save(&self, b: &[u8]) -> Result<(), Refusal> {
        fs::write(self.0.join(NAME), b).unwrap();
        Ok(())
    }
    fn remove(&self, n: &str) -> Result<(), Refusal> {
        fs::remove_file(self.0.join(n)).unwrap();
        Ok(())
    }
}
fn scratch(label: &str) -> Fake {
    let dir = std::env::temp_dir().join(format!("wa-cache-{}-{label}", std::process::id()));
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    Fake(dir)
}
fn vault(s: &Fake, i: usize) -> PathBuf {
    let d = s.0.join(i.to_string());
    fs::create_dir_all(&d).unwrap();
    d
}
fn create(s: &Fake, d: &Path) -> Key {
    access(s, d, Create).unwrap().unwrap()
}
#[test]
fn independent_lock_and_recovery() {
    let s = scratch("recover");
    let a = vault(&s, 0);
    let b = vault(&s, 1);
    let ka = create(&s, &a);
    let kb = create(&s, &b);
    assert!(ka != kb);
    let root = [7; 32];
    let wrap = |k: &Key| crate::seal::seal_with(k, crate::KDF_DOMAIN, &root).unwrap();
    let blob = wrap(&ka);
    assert!(crate::seal::open_with(&kb, crate::KDF_DOMAIN, &blob).is_err());
    assert!(access(&s, &a, Forget).unwrap().is_some());
    assert!(access(&s, &a, Read).unwrap().is_none());
    assert!(access(&s, &b, Read).unwrap().unwrap() == kb);
    let recovered = create(&s, &a);
    assert!(recovered != ka);
    let new_blob = wrap(&recovered);
    let reopened = access(&s, &a, Read).unwrap().unwrap();
    assert!(crate::seal::open_with(&reopened, crate::KDF_DOMAIN, &new_blob).unwrap()[..] == root);
    access(&s, &b, Forget).unwrap();
    access(&s, &a, Forget).unwrap();
    assert!(!s.0.join(NAME).exists());
    fs::remove_dir_all(s.0).unwrap();
}
#[test]
fn legacy_untouched() {
    let s = scratch("legacy");
    let a = vault(&s, 0);
    let old = s.0.join(description(&a));
    fs::write(&old, [4; 32]).unwrap();
    assert!(access(&s, &a, Read).unwrap().unwrap()[..] == [4; 32]);
    assert!(!s.0.join(NAME).exists());
    create(&s, &vault(&s, 1));
    assert!(create(&s, &a)[..] == [4; 32]);
    assert!(fs::read(old).unwrap() == [4; 32]);
    fs::remove_dir_all(s.0).unwrap();
}
#[test]
fn refuses_full_and_corrupt_without_overwriting() {
    let s = scratch("full");
    for i in 0..MAX {
        create(&s, &vault(&s, i));
    }
    let p = s.0.join(NAME);
    let mut full = Zeroizing::new(fs::read(&p).unwrap());
    let a = vault(&s, MAX);
    assert!(matches!(access(&s, &a, Create), Err(Refusal("cache_full"))));
    assert!(fs::read(&p).unwrap() == *full);
    full[55] ^= 1;
    for bytes in [&full[..], &full[..12], &vec![0; LIMIT + 1]] {
        fs::write(&p, bytes).unwrap();
        for op in [Read, Create, Forget] {
            assert!(access(&s, &a, op).is_err());
        }
        assert!(fs::read(&p).unwrap() == bytes);
    }
    fs::remove_dir_all(s.0).unwrap();
}

#[test]
fn concurrent_processes() {
    const CHILD: &str = "WA_SYNTHETIC_CACHE_CHILD";
    if let Some(arg) = std::env::var_os(CHILD) {
        let dir = PathBuf::from(arg);
        let s = Fake(dir.parent().unwrap().to_owned());
        create(&s, &dir);
        return;
    }
    let s = scratch("parallel");
    let mut children = Vec::new();
    for i in 0..12 {
        children.push(
            std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "keyring::cache::tests::concurrent_processes"])
                .env(CHILD, vault(&s, i))
                .stdout(std::process::Stdio::null())
                .spawn()
                .unwrap(),
        );
    }
    for mut child in children {
        assert!(child.wait().unwrap().success());
    }
    for i in 0..12 {
        assert!(access(&s, &vault(&s, i), Read).unwrap().is_some());
    }
    fs::remove_dir_all(s.0).unwrap();
}

#[test]
fn ambiguous_lock_preserves_both_entries() {
    let s = scratch("mixed");
    let a = vault(&s, 0);
    create(&s, &a);
    let old = s.0.join(description(&a));
    fs::write(&old, [1; 32]).unwrap();
    assert!(matches!(
        access(&s, &a, Forget),
        Err(Refusal("cache_ambiguous"))
    ));
    assert!(old.exists() && s.0.join(NAME).exists());
    fs::remove_dir_all(s.0).unwrap();
}

struct Fault<'a>(&'a Fake, &'static str);
impl Store for Fault<'_> {
    fn load(&self, n: &str, l: usize) -> Result<Option<Buffer>, Refusal> {
        self.0.load(n, l)
    }
    fn serial(&self, n: &str) -> Result<Option<i32>, Refusal> {
        if self.1 == "replaced"
            && self.0 .0.join(NAME).metadata().unwrap().len() > (MAGIC.len() + ROW + 32) as u64
        {
            return Ok(Some(2));
        }
        self.0.serial(n)
    }
    fn save(&self, b: &[u8]) -> Result<(), Refusal> {
        match self.1 {
            "quota" => Err(Refusal::from_errno(libc::EDQUOT)),
            "dropped" => Ok(()),
            _ => self.0.save(b),
        }
    }
    fn remove(&self, _: &str) -> Result<(), Refusal> {
        panic!("unexpected removal")
    }
    fn retire(&self, _: &str, _: i32) -> Result<(), Refusal> {
        assert_eq!(self.1, "interrupted");
        Err(Refusal("interrupted"))
    }
}

#[test]
fn migration_requires_independent_proof_and_resumes_after_publication() {
    use crate::{seal, slots, Options, KDF_DOMAIN};
    let s = scratch("migration");
    let a = vault(&s, 0);
    let b = vault(&s, 1);
    let other = create(&s, &b);
    let old = s.0.join(description(&a));
    let key = [9; 32];
    let root = [3; 32];
    fs::write(&old, key).unwrap();
    fs::write(
        a.join("ring"),
        seal::seal_with(&key, KDF_DOMAIN, &root).unwrap(),
    )
    .unwrap();
    let manifest=format!("wa-keystore-slots v1\nroot_id\t{}\nslot\ta\tkeyring\tring\t0\t0\nslot\tb\tpassphrase\thuman\t0\t0\n",slots::root_id(&root));
    fs::write(a.join(slots::MANIFEST_FILE), manifest).unwrap();
    let proof = Options::new(&a).with_passphrase("synthetic");
    let salt = [1; 16];
    let human = seal::argon2id_key(b"synthetic", &salt).unwrap();
    let enroll = |r: &[u8]| {
        let mut blob = salt.to_vec();
        blob.extend(seal::seal_with(&human, KDF_DOMAIN, r).unwrap());
        fs::write(a.join("human"), blob).unwrap();
    };
    let before = fs::read(s.0.join(NAME)).unwrap();
    assert!(migrate(&s, &proof).is_err());
    enroll(&[4; 32]);
    assert!(migrate(&s, &proof).is_err());
    enroll(&root);
    assert!(migrate(&s, &Options::new(&a).with_passphrase("wrong")).is_err());
    assert_eq!(migrate(&Fault(&s, "quota"), &proof), Err(Refusal("edquot")));
    assert_eq!(
        migrate(&Fault(&s, "dropped"), &proof),
        Err(Refusal::not_read_back())
    );
    assert!(fs::read(s.0.join(NAME)).unwrap() == before);
    assert_eq!(
        migrate(&Fault(&s, "replaced"), &proof),
        Err(Refusal("legacy_changed"))
    );
    assert_eq!(
        migrate(&Fault(&s, "interrupted"), &proof),
        Err(Refusal("interrupted"))
    );
    assert!(fs::read(&old).unwrap() == key);
    assert!(access(&s, &a, Read).unwrap().unwrap()[..] == key);
    assert!(access(&s, &a, Forget).is_err());
    std::thread::scope(|scope| {
        for _ in 0..2 {
            scope.spawn(|| migrate(&s, &proof).unwrap());
        }
    });
    assert!(!old.exists());
    assert!(access(&s, &a, Read).unwrap().unwrap()[..] == key);
    access(&s, &a, Forget).unwrap();
    assert!(access(&s, &b, Read).unwrap().unwrap() == other);
    fs::remove_dir_all(s.0).unwrap();
}
