//! `systemd-creds` as the wrapper of the durable, no-human slots: `tpm2` (`--with-key=host+tpm2`) and
//! `host` (`--with-key=host`), both **uid-scoped** (`--user`).
//!
//! Why this and not a TPM crate: no `tss-esapi` builds offline on this toolchain, and systemd already owns the
//! TPM on every host that has one (`/dev/tpmrm0` is `root:tss`; an unprivileged process reaches it through
//! systemd's credential service, which is exactly what `systemd-creds --user` talks to). Measured on avell
//! (14/12, systemd 262): `--user --with-key=tpm2` is refused (`Selected key not available in --uid= scoped
//! mode`), `--user --with-key=host+tpm2` round-trips a 32-byte payload in about 0.25 s each way, a credential
//! encrypted under one `--name` does not decrypt under another (`Name in credential doesn't match
//! expectations`), and one encrypted with `--user` does not decrypt without it (`Scope mismatch`).
//!
//! The payload goes in on stdin and comes back on stdout: the root key is never an argument (a process
//! listing would show it) and never a temporary file. Refusals are short words plus systemd's own first
//! stderr line, which never contains the payload.
use std::io::{Read, Write};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use zeroize::Zeroizing;

use crate::slots::SlotKind;

/// The credential name the root key is sealed under. Part of the authenticated credential: a blob made for
/// another purpose under this uid does not decrypt as a vault root.
pub(crate) const ROOT_NAME: &str = "wa-vault-root";
const PROBE_NAME: &str = "wa-keystore-probe";
/// A TPM that does not answer in this long is a refusal, not a hang of every `wa vault` command.
const TIMEOUT: Duration = Duration::from_secs(30);

fn key_arg(kind: SlotKind) -> &'static str {
    match kind {
        SlotKind::Host => "--with-key=host",
        _ => "--with-key=host+tpm2",
    }
}

/// Seal `payload` for this uid under `kind`'s key.
pub(crate) fn encrypt(bin: &str, kind: SlotKind, name: &str, payload: &[u8]) -> Result<Vec<u8>, String> {
    let name = format!("--name={name}");
    let out = run(bin, &["--user", key_arg(kind), &name, "encrypt", "-", "-"], payload)?;
    if out.is_empty() {
        return Err("empty_credential".to_string());
    }
    Ok(out.to_vec())
}

pub(crate) fn decrypt(bin: &str, name: &str, blob: &[u8]) -> Result<Zeroizing<Vec<u8>>, String> {
    let name = format!("--name={name}");
    run(bin, &["--user", &name, "decrypt", "-", "-"], blob)
}

/// Does a full encrypt-and-decrypt round trip of random bytes work for `kind` here? The question a slot
/// needs answered is not "is there a TPM" but "will this host open what it seals".
pub(crate) fn available(bin: &str, kind: SlotKind) -> Result<(), String> {
    if !cfg!(target_os = "linux") {
        return Err("not_linux".to_string());
    }
    use ring::rand::SecureRandom;
    let mut probe = Zeroizing::new([0u8; 32]);
    ring::rand::SystemRandom::new().fill(probe.as_mut()).map_err(|_| "entropy".to_string())?;
    let blob = encrypt(bin, kind, PROBE_NAME, probe.as_ref())?;
    let back = decrypt(bin, PROBE_NAME, &blob)?;
    if back.as_slice() != probe.as_ref() {
        return Err("round_trip_mismatch".to_string());
    }
    Ok(())
}

fn run(bin: &str, args: &[&str], input: &[u8]) -> Result<Zeroizing<Vec<u8>>, String> {
    let mut child = Command::new(bin)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| match error.kind() {
            std::io::ErrorKind::NotFound => "systemd_creds_absent".to_string(),
            _ => format!("systemd_creds_spawn:{}", error.kind()),
        })?;
    {
        let mut stdin = child.stdin.take().ok_or_else(|| "systemd_creds_stdin".to_string())?;
        stdin.write_all(input).map_err(|_| "systemd_creds_stdin".to_string())?;
    }
    let mut stdout = child.stdout.take().ok_or_else(|| "systemd_creds_stdout".to_string())?;
    let mut stderr = child.stderr.take().ok_or_else(|| "systemd_creds_stderr".to_string())?;
    // Drain both pipes on their own threads so a chatty child can never block on a full pipe while this
    // thread waits for it to exit.
    let out = std::thread::spawn(move || {
        let mut buffer = Zeroizing::new(Vec::new());
        let _ = stdout.read_to_end(&mut buffer);
        buffer
    });
    let err = std::thread::spawn(move || {
        let mut buffer = Vec::new();
        let _ = stderr.read_to_end(&mut buffer);
        buffer
    });
    let deadline = Instant::now() + TIMEOUT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("systemd_creds_timeout".to_string());
            }
            Err(_) => return Err("systemd_creds_wait".to_string()),
        }
    };
    let output = out.join().map_err(|_| "systemd_creds_stdout".to_string())?;
    let errors = err.join().unwrap_or_default();
    if !status.success() {
        let line = String::from_utf8_lossy(&errors);
        let line: String = line.lines().next().unwrap_or("").chars().take(120).collect();
        return Err(format!("exit={} {}", status.code().unwrap_or(-1), line.trim()));
    }
    Ok(output)
}
