//! Test-only syscall namespace. No fixture on this thread => no kernel access.
use super::*;
use std::cell::RefCell;

struct State {
    nonce: u128,
    owned: Option<(i32, String)>,
}
thread_local! { static STATE: RefCell<Option<State>> = const { RefCell::new(None) }; }

pub(crate) struct Fixture {
    _lock: std::fs::File,
    _local: std::marker::PhantomData<std::rc::Rc<()>>,
}

impl Fixture {
    pub(crate) fn new() -> Self {
        let lock = fixture_lock();
        let mut bytes = [0; 16];
        ring::rand::SystemRandom::new().fill(&mut bytes).unwrap();
        STATE.replace(Some(State {
            nonce: u128::from_ne_bytes(bytes),
            owned: None,
        }));
        Self {
            _lock: lock,
            _local: std::marker::PhantomData,
        }
    }

    pub(crate) fn revoked(&self) -> i32 {
        add_in(user_keyring(), "refusal", &[1; 32]).unwrap();
        let serial = owned().unwrap().0;
        // SAFETY: REVOKE only our add_key return value, never @u.
        assert_eq!(unsafe { libc::syscall(SYS_KEYCTL, 3, serial, 0, 0, 0) }, 0);
        serial
    }
}

fn owned() -> Option<(i32, String)> {
    STATE.with_borrow(|s| s.as_ref().expect("missing kernel fixture").owned.clone())
}

pub(crate) fn name(logical: &str) -> String {
    let nonce = STATE.with_borrow(|s| s.as_ref().expect("missing kernel fixture").nonce);
    let hash = ring::digest::digest(&ring::digest::SHA256, logical.as_bytes());
    let id = u128::from_be_bytes(hash.as_ref()[..16].try_into().unwrap());
    format!("wa-fixture-{nonce:032x}-{id:032x}")
}

pub(super) fn check(serial: i32, physical: &str) {
    assert_eq!(owned(), Some((serial, physical.to_string())), "foreign key");
}

pub(super) fn before_add(ring: i32, logical: &str) -> String {
    assert_eq!(ring, user_keyring());
    let existing = search_in(ring, logical).expect("fixture preflight");
    assert_eq!(
        existing,
        owned().map(|o| o.0),
        "only one fixture entry allowed"
    );
    name(logical)
}

pub(super) fn added(serial: i32, physical: String) {
    STATE.with_borrow_mut(|s| s.as_mut().unwrap().owned = Some((serial, physical)));
    // SAFETY: SET_TIMEOUT takes scalar arguments. Re-arm after every update.
    assert_eq!(
        unsafe { libc::syscall(SYS_KEYCTL, 15, serial, 120, 0, 0) },
        0,
        "fixture expiry: {}",
        std::io::Error::last_os_error()
    );
}

// With the slot occupied, prove write/read by round-tripping the exact existing
// scratch payload instead of allocating a second key or destroying the cache.
pub(super) fn reprobe(ring: i32) -> Option<Result<(), Refusal>> {
    let (_, physical) = owned()?;
    if ring != user_keyring() {
        return None;
    }
    assert_eq!(physical, name(cache::NAME));
    Some((|| {
        let read =
            || read_payload(ring, cache::NAME, cache::LIMIT)?.ok_or_else(Refusal::not_read_back);
        let bytes = read()?;
        add_in(ring, cache::NAME, &bytes)?;
        if read()? != bytes {
            return Err(Refusal::not_read_back());
        }
        Ok(())
    })())
}

pub(super) fn check_unlink(ring: i32, serial: i32) {
    assert_eq!(ring, user_keyring());
    assert_eq!(Some(serial), owned().map(|o| o.0));
}

pub(super) fn released(serial: i32) -> Result<(), Refusal> {
    STATE.with_borrow_mut(|s| s.as_mut().unwrap().owned = None);
    let prefix = format!("{serial:08x} ");
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    loop {
        let keys =
            std::fs::read_to_string("/proc/keys").map_err(|_| Refusal("fixture_metadata"))?;
        if !keys.lines().any(|s| s.starts_with(&prefix)) {
            return Ok(());
        }
        if std::time::Instant::now() >= deadline {
            return Err(Refusal("fixture_still_charged"));
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let result = owned().map(|(serial, _)| unlink_serial(user_keyring(), serial));
        STATE.take();
        if let Some(Err(e)) = result {
            if std::thread::panicking() {
                eprintln!("fixture cleanup: {e:?}");
            } else {
                panic!("fixture cleanup: {e:?}");
            }
        }
    }
}

#[test]
fn unwind_reclaims_the_owned_serial() {
    let mut prefix = None;
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _fixture = Fixture::new();
        add_in(user_keyring(), "unwind", &[1; 32]).unwrap();
        prefix = Some(format!("{:08x} ", owned().unwrap().0));
        panic!("exercise fixture drop");
    }));
    assert!(result.is_err());
    let prefix = prefix.expect("installed fixture");
    assert!(!std::fs::read_to_string("/proc/keys")
        .unwrap()
        .lines()
        .any(|line| line.starts_with(&prefix)));
}
