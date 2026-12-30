//! Opt-in iTerm2 Dynamic Profile. Never write the user's preferences plist,
//! run a shell, or silently re-point another installation at a different home.
use ring::digest::{digest, SHA256};
use serde_json::{json, Value};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

const PROFILE: &str = include_str!("../../../assets/terminal/profile.json");
const FONT: &[u8] = include_bytes!("../../../assets/terminal/WA-Mono-Regular.ttf");
const LICENSE: &[u8] = include_bytes!("../../../assets/terminal/LICENSE.txt");
const RECEIPT: &str = "Library/Application Support/wasm-agent/terminal-v1.json";
// Install the entry last, remove it first. No paths read from the receipt.
const FILES: [&str; 3] = [
    "Library/Application Support/wasm-agent/WA-Mono-LICENSE.txt",
    "Library/Fonts/WA-Mono-Regular.ttf",
    "Library/Application Support/iTerm2/DynamicProfiles/wasm-agent.json",
];
const USAGE: &str = "wa setup terminal [--preview|--undo] | wa doctor terminal";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Action {
    Preview,
    Doctor,
    Apply,
    Undo,
}

fn parse(args: &[String]) -> Option<Result<Action, &'static str>> {
    let [verb, target, tail @ ..] = args else {
        return None;
    };
    if target != "terminal" {
        return None;
    }
    Some(match (verb.as_str(), tail) {
        ("doctor", []) => Ok(Action::Doctor),
        ("setup", []) => Ok(Action::Apply),
        ("setup", [flag]) if flag == "--preview" => Ok(Action::Preview),
        ("setup", [flag]) if flag == "--undo" => Ok(Action::Undo),
        ("setup" | "doctor", _) => Err(USAGE),
        _ => return None,
    })
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub fn dispatch(args: &[String]) -> Option<i32> {
    let action = match parse(args)? {
        Ok(action) => action,
        Err(usage) => {
            eprintln!("{usage}");
            return Some(2);
        }
    };
    let result = (|| {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .ok_or_else(|| io::Error::other("HOME missing"))?;
        let isolated = [
            "WASM_AGENT_HOME",
            "WASM_AGENT_VAULT_DIR",
            "WA_HOME_BEFORE_OVERRIDE",
        ]
        .iter()
        .any(|key| std::env::var_os(key).is_some_and(|value| !value.is_empty()));
        run(action, &home, &std::env::current_exe()?, isolated)
    })();
    Some(match result {
        Ok(message) => {
            println!("{message}");
            0
        }
        Err(e) => {
            eprintln!("WA profile: {e}. Bare wa is unchanged.");
            1
        }
    })
}

fn rgb(value: &Value) -> io::Result<Value> {
    let Some(hex) = value
        .as_str()
        .and_then(|s| s.strip_prefix('#'))
        .filter(|s| s.len() == 6 && s.bytes().all(|b| b.is_ascii_hexdigit()))
    else {
        return Err(io::Error::other("invalid profile color"));
    };
    let channel = |i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap() as f64 / 255.0;
    Ok(
        json!({"Red Component":channel(0), "Green Component":channel(2),
        "Blue Component":channel(4), "Color Space":"sRGB", "Alpha Component":1.0}),
    )
}

fn profile(exe: &Path) -> io::Result<Vec<u8>> {
    // iTerm parses a command string, not argv. Quote the absolute executable;
    // refuse interpolation, escape sequences, and paths we cannot round trip.
    let command = exe
        .to_str()
        .filter(|p| {
            exe.is_absolute() && !p.chars().any(|c| c.is_control() || "\"\\`$!%".contains(c))
        })
        .ok_or_else(|| io::Error::other("unsupported executable path"))?;
    let p: Value = serde_json::from_str(PROFILE)?;
    if p["schema"] != "wa-terminal/1"
        || p["family"] != "WA Mono"
        || p["cursorShape"] != "block"
        || p["ansi"].as_array().map(Vec::len) != Some(16)
    {
        return Err(io::Error::other("unsupported terminal profile"));
    }
    let mut entry = json!({
        "Name":"WA", "Guid":"3bbb8999-e31a-4479-aa29-c52b815744f7",
        "Custom Command":"Yes", "Command":format!("\"{command}\""),
        "Normal Font":"WAMono-Regular 12", "Non Ascii Font":"WAMono-Regular 12",
        "Use Non-ASCII Font":false, "Use Bold Font":false, "Use Bright Bold":false,
        "Cursor Type":2, "Blinking Cursor":p["cursorBlink"], "Transparency":0.0,
        "Background Color":rgb(&p["background"])?, "Foreground Color":rgb(&p["foreground"])?,
        "Cursor Color":rgb(&p["cursor"])?, "Cursor Text Color":rgb(&p["background"])?,
        "Selection Color":rgb(&p["selectionBackground"])?, "Selected Text Color":rgb(&p["selectionForeground"])?
    });
    for i in 0..16 {
        entry[format!("Ansi {i} Color")] = rgb(&p["ansi"][i])?;
    }
    Ok(serde_json::to_vec_pretty(&json!({"Profiles":[entry]}))?)
}

fn hash(data: &[u8]) -> String {
    digest(&SHA256, data)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

// Reject links and special files on the entire path below the home, even
// dangling links. Test all destinations before changing the first one.
fn existing(path: &Path) -> io::Result<Option<String>> {
    for p in path.ancestors() {
        match fs::symlink_metadata(p) {
            Ok(m) if (p == path && m.is_file()) || (p != path && m.is_dir()) => (),
            Ok(_) => {
                return Err(io::Error::other(format!(
                    "indirect or invalid path: {}",
                    p.display()
                )))
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e),
        }
    }
    match fs::read(path) {
        Ok(bytes) => Ok(Some(hash(&bytes))),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

fn publish(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let dir = path.parent().unwrap();
    fs::create_dir_all(dir)?;
    let temp = dir.join(format!(".wa-terminal-{}.tmp", std::process::id()));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)?;
    let result = (|| {
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::hard_link(&temp, path) // atomic, refuses an existing destination
    })();
    let _ = fs::remove_file(temp);
    result
}

fn run(action: Action, home: &Path, exe: &Path, isolated: bool) -> io::Result<String> {
    if !home.is_absolute() || !home.is_dir() {
        return Err(io::Error::other("invalid user home"));
    }
    let home = home.canonicalize()?;
    // A non-root spelling (including a symlink) can resolve to system /Library's parent.
    if home.parent().is_none() {
        return Err(io::Error::other("invalid user home"));
    }
    let lock = File::open(&home)?;
    lock.try_lock()
        .map_err(|_| io::Error::other("profile busy or home locking unavailable"))?;
    let paths = FILES.map(|p| home.join(p));
    let receipt = home.join(RECEIPT);
    let actual: Vec<_> = paths
        .iter()
        .map(|p| existing(p))
        .collect::<io::Result<_>>()?;
    let owned = existing(&receipt)?.is_some();
    let mut recorded = [String::new(), String::new(), String::new()];
    if owned {
        recorded = serde_json::from_slice(&fs::read(&receipt)?)?;
        for (got, expected) in actual.iter().zip(&recorded) {
            if expected.len() != 64 || !expected.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(io::Error::other("invalid WA profile receipt"));
            }
            if got.as_ref().is_some_and(|v| v != expected) {
                return Err(io::Error::other("WA files edited; preserving all changes"));
            }
        }
    } else if actual.iter().any(Option::is_some) {
        return Err(io::Error::other(
            "unowned WA file; refusing to replace or remove it",
        ));
    }
    if action == Action::Undo {
        if !owned {
            return Ok("WA profile not installed".into());
        }
        for (path, got) in paths.iter().zip(actual).rev() {
            if got.is_some() {
                fs::remove_file(path)?;
            }
        }
        fs::remove_file(receipt)?;
        return Ok("Removed WA from iTerm2 Dynamic Profiles".into());
    }
    if isolated {
        return Err(io::Error::other(
            "custom WA home or vault; start wa from your existing shell instead",
        ));
    }
    let json = profile(exe)?;
    let bytes = [LICENSE, FONT, &json];
    let wanted = bytes.map(hash);
    let state = if !owned {
        "not installed"
    } else if actual.iter().any(Option::is_none) {
        "incomplete"
    } else if recorded != wanted {
        "out of date"
    } else {
        "installed"
    };
    let summary = format!(
        "iTerm2 / WA Mono: {state}\nCommand: {}\nFont: {}\nProfile: {}",
        exe.display(),
        paths[1].display(),
        paths[2].display()
    );
    if action == Action::Doctor {
        return Ok(format!(
            "{summary}\nFile check only; not a check of the active renderer. Bare wa is unchanged."
        ));
    }
    if action == Action::Preview {
        return Ok(format!("{summary}\n{}", String::from_utf8_lossy(&json)));
    }
    if owned {
        return if state == "installed" {
            Ok(summary)
        } else {
            Err(io::Error::other(format!(
                "{state}; run wa setup terminal --undo first"
            )))
        };
    }
    // A crash leaves a receipt that authorizes recovery, never blind replacement.
    publish(&receipt, &serde_json::to_vec(&wanted)?)?;
    for (i, path) in paths.iter().enumerate() {
        if let Err(error) = publish(path, bytes[i]) {
            for j in (0..i).rev() {
                if existing(&paths[j])?.as_ref() != Some(&wanted[j]) {
                    return Err(io::Error::other("profile changed during rollback"));
                }
                fs::remove_file(&paths[j])?;
            }
            fs::remove_file(&receipt)?;
            return Err(error);
        }
    }
    Ok("WA profile installed. Reopen iTerm2 and choose Profiles > WA.".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, MetadataExt};
    use std::sync::atomic::{AtomicUsize, Ordering};
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    const COMMAND: &str = "/Users/test user/.local/bin/wa";

    struct Scratch(PathBuf);
    impl Scratch {
        fn new() -> Self {
            let dir = std::env::temp_dir().join(format!(
                "wa-iterm-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&dir).unwrap();
            Self(dir)
        }
        fn go(&self, mode: Action) -> io::Result<String> {
            run(mode, &self.0, Path::new(COMMAND), false)
        }
    }
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn only_exact_terminal_actions() {
        let mode = |line: &str| {
            parse(
                &line
                    .split_whitespace()
                    .map(String::from)
                    .collect::<Vec<_>>(),
            )
        };
        assert_eq!(mode("setup terminal"), Some(Ok(Action::Apply)));
        assert_eq!(mode("setup terminal --preview"), Some(Ok(Action::Preview)));
        assert_eq!(mode("setup terminal --undo"), Some(Ok(Action::Undo)));
        assert_eq!(mode("doctor terminal"), Some(Ok(Action::Doctor)));
        for bad in [
            "setup terminal extra",
            "setup terminal --undo extra",
            "doctor terminal --undo",
        ] {
            assert_eq!(mode(bad), Some(Err(USAGE)));
        }
        for other in ["", "doctor", "setup fonts", "chat terminal"] {
            assert_eq!(mode(other), None);
        }
    }

    #[test]
    fn real_palette_and_command() {
        let value: Value = serde_json::from_slice(&profile(Path::new(COMMAND)).unwrap()).unwrap();
        let entries = value["Profiles"].as_array().unwrap();
        assert_eq!(entries.len(), 1);
        let entry = &entries[0];
        assert_eq!(entry["Name"], "WA");
        assert_eq!(entry["Command"], format!("\"{COMMAND}\""));
        assert_eq!(entry["Custom Command"], "Yes");
        assert_eq!(entry["Normal Font"], "WAMono-Regular 12");
        assert_eq!(entry["Cursor Type"], 2);
        assert_eq!(entry["Blinking Cursor"], false);
        let p: Value = serde_json::from_str(PROFILE).unwrap();
        for i in 0..16 {
            let c = &entry[format!("Ansi {i} Color")];
            let bytes = ["Red Component", "Green Component", "Blue Component"]
                .map(|k| (c[k].as_f64().unwrap() * 255.0).round() as u8);
            assert_eq!(
                format!("#{:02x}{:02x}{:02x}", bytes[0], bytes[1], bytes[2]),
                p["ansi"][i]
            );
        }
        for bad in ["wa", "/a/\"b", "/a/$HOME", "/a/\nwhere", "/a/\\escape"] {
            assert!(profile(Path::new(bad)).is_err());
        }
    }

    #[test]
    fn rejects_home_resolving_to_root() {
        let h = Scratch::new();
        let alias = h.0.join("alias");
        symlink("/", &alias).unwrap();
        let err = run(Action::Preview, &alias, Path::new(COMMAND), false).unwrap_err();
        assert_eq!(err.to_string(), "invalid user home");
    }

    #[test]
    fn preview_doctor_and_isolation_make_no_writes() {
        let h = Scratch::new();
        assert!(h.go(Action::Preview).unwrap().contains("WAMono-Regular"));
        assert!(h.go(Action::Doctor).unwrap().contains("not installed"));
        assert!(run(Action::Apply, &h.0, Path::new(COMMAND), true).is_err());
        assert!(h.go(Action::Undo).unwrap().contains("not installed"));
        assert_eq!(fs::read_dir(&h.0).unwrap().count(), 0);
    }

    #[test]
    fn installs_once_and_undo_keeps_siblings() {
        let h = Scratch::new();
        let sibling = h.0.join(FILES[2]).with_file_name("other.json");
        fs::create_dir_all(sibling.parent().unwrap()).unwrap();
        fs::write(&sibling, b"my profile").unwrap();
        h.go(Action::Apply).unwrap();
        let [license, font, entry] = FILES.map(|f| h.0.join(f));
        assert_eq!(fs::read(license).unwrap(), LICENSE);
        assert_eq!(fs::read(&font).unwrap(), FONT);
        assert_eq!(
            fs::read(entry).unwrap(),
            profile(Path::new(COMMAND)).unwrap()
        );
        let inode = fs::metadata(&font).unwrap().ino();
        h.go(Action::Apply).unwrap();
        assert_eq!(fs::metadata(font).unwrap().ino(), inode);
        assert!(h.go(Action::Doctor).unwrap().contains(": installed"));
        assert!(run(Action::Apply, &h.0, Path::new("/moved/wa"), false).is_err());
        h.go(Action::Undo).unwrap();
        h.go(Action::Undo).unwrap();
        assert!(!h.0.join(RECEIPT).exists() && FILES.iter().all(|f| !h.0.join(f).exists()));
        assert_eq!(fs::read(sibling).unwrap(), b"my profile");
    }

    #[test]
    fn refuses_edits_and_recovers_partial_install() {
        let h = Scratch::new();
        h.go(Action::Apply).unwrap();
        let entry = h.0.join(FILES[2]);
        fs::write(&entry, b"my edit").unwrap();
        for action in [Action::Undo, Action::Apply, Action::Doctor] {
            assert!(h.go(action).is_err());
        }
        assert_eq!(fs::read(&entry).unwrap(), b"my edit");
        assert!(h.0.join(FILES[1]).exists());
        fs::remove_file(entry).unwrap();
        assert!(h.go(Action::Doctor).unwrap().contains("incomplete"));
        h.go(Action::Undo).unwrap();
        assert!(!h.0.join(FILES[1]).exists());
    }

    #[test]
    fn foreign_and_linked_paths_refused_before_writes() {
        let h = Scratch::new();
        let fonts = h.0.join("Library/Fonts");
        fs::create_dir_all(&fonts).unwrap();
        let font = h.0.join(FILES[1]);
        fs::write(&font, b"mine").unwrap();
        assert!(h.go(Action::Apply).is_err() && h.go(Action::Undo).is_err());
        assert_eq!(fs::read(&font).unwrap(), b"mine");
        fs::remove_file(font).unwrap();
        fs::remove_dir(&fonts).unwrap();
        symlink(&h.0, &fonts).unwrap();
        assert!(h.go(Action::Apply).is_err());
        assert!(!h.0.join(RECEIPT).exists());
        assert!(!h.0.join("WA-Mono-Regular.ttf").exists());
    }

    #[test]
    fn failed_publication_rolls_back_only_our_files() {
        let h = Scratch::new();
        let dir = h.0.join(FILES[2]).parent().unwrap().to_owned();
        fs::create_dir_all(&dir).unwrap();
        let temp = dir.join(format!(".wa-terminal-{}.tmp", std::process::id()));
        fs::write(&temp, b"other").unwrap();
        assert!(h.go(Action::Apply).is_err());
        assert!(FILES.iter().all(|f| !h.0.join(f).exists()));
        assert!(!h.0.join(RECEIPT).exists());
        assert_eq!(fs::read(temp).unwrap(), b"other");
    }
}
