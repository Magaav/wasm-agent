//! UX plugins: small, optional changes to how the console behaves, each one switched on or off by the reader
//! from the /plugins page (Victor 29/11: "it is just this particular ux we want to try ... lets prove it works
//! first"). Not the WASM tool plugins (`crate::plugins`): nothing here is a tool, and no model sees it.
//!
//! The switches live in one file, `<state root>/ux-plugins.json` (`{"links": true}`), read by this module and
//! by nothing else: the host's mouse path asks [on] and Lua asks through `host.ux_plugin`, so the page that
//! flips a switch and the code that obeys it cannot disagree. A missing file or name is OFF - an experiment
//! is something the reader turns on.

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Every UX plugin this build knows: its name and what it does, in the order /plugins lists them.
pub const KNOWN: &[(&str, &str)] = &[
    ("links", "Links and paths in the chat glow neon blue; hovering shows where one goes, a click opens it \
(a web link in the default browser, a path as its file or folder)"),
];

fn file() -> PathBuf { wa_host_support::paths::state_root().join("ux-plugins.json") }

/// The answer for this second: a mouse motion asks on every report, and a read a second keeps a switch
/// flipped from the page (or by hand in the file) live without a restart.
static CACHE: Mutex<Option<(Instant, serde_json::Value)>> = Mutex::new(None);

#[cfg(test)]
thread_local! {
    /// A test's switches, so a test never reads or writes the reader's real file.
    pub static TEST_SWITCHES: std::cell::RefCell<Option<serde_json::Value>> = const { std::cell::RefCell::new(None) };
}

fn read() -> serde_json::Value {
    #[cfg(test)]
    if let Some(value) = TEST_SWITCHES.with(|cell| cell.borrow().clone()) { return value; }
    let mut cache = CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Some((at, value)) = cache.as_ref() {
        if at.elapsed() < Duration::from_secs(1) { return value.clone(); }
    }
    let value = std::fs::read_to_string(file()).ok()
        .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
        .filter(|value| value.is_object())
        .unwrap_or_else(|| serde_json::json!({}));
    *cache = Some((Instant::now(), value.clone()));
    value
}

/// Is this plugin on? Off when the file, the name or a boolean is missing.
pub fn on(name: &str) -> bool { read().get(name).and_then(|v| v.as_bool()).unwrap_or(false) }

/// Turn a plugin on or off, keeping every other switch. Refuses a name this build does not know.
pub fn set(name: &str, value: bool) -> Result<(), String> {
    if !KNOWN.iter().any(|(known, _)| *known == name) {
        return Err(format!("ux_plugin_unknown: no UX plugin named {name} (known: {})",
            KNOWN.iter().map(|(n, _)| *n).collect::<Vec<_>>().join(", ")));
    }
    #[cfg(test)]
    if TEST_SWITCHES.with(|cell| cell.borrow().is_some()) {
        TEST_SWITCHES.with(|cell| { if let Some(map) = cell.borrow_mut().as_mut() { map[name] = value.into(); } });
        return Ok(());
    }
    let mut map = read();
    map[name] = serde_json::Value::Bool(value);
    let path = file();
    if let Some(parent) = path.parent() { let _ = std::fs::create_dir_all(parent); }
    let temp = path.with_extension("json.tmp");
    std::fs::write(&temp, format!("{}\n", serde_json::to_string_pretty(&map).unwrap_or_default()))
        .and_then(|_| std::fs::rename(&temp, &path))
        .map_err(|error| format!("ux_plugin_unwritable: {} ({error})", path.display()))?;
    *CACHE.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = Some((Instant::now(), map));
    Ok(())
}

/// What a click on a link or a path does with the links plugin on: the program to hand it to (the
/// desktop's opener), and the argument. A path is resolved first: `~` is the home, a relative path is the
/// node's working directory's, and a `:line[:col]` suffix is dropped (the opener takes a file, not a place).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Open { Url(String), File(PathBuf), Folder(PathBuf), Missing(PathBuf) }

pub fn resolve(target: &wa_text::links::Target, cwd: &std::path::Path) -> Open {
    match target {
        wa_text::links::Target::Url(url) => Open::Url(url.clone()),
        wa_text::links::Target::Path(token) => {
            let (path, _) = wa_text::links::path_place(token);
            let full = if let Some(rest) = path.strip_prefix("~/") {
                PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(rest)
            } else if path.starts_with('/') { PathBuf::from(path) } else { cwd.join(path) };
            // `./x` names x: the opener and the notice get the path a reader would write.
            let full: PathBuf = full.components().filter(|part| !matches!(part, std::path::Component::CurDir)).collect();
            if full.is_dir() { Open::Folder(full) } else if full.exists() { Open::File(full) } else { Open::Missing(full) }
        }
    }
}

/// The desktop's opener for this platform.
fn opener() -> &'static str {
    if cfg!(target_os = "macos") { "open" } else if cfg!(windows) { "explorer" } else { "xdg-open" }
}

#[cfg(test)]
thread_local! {
    /// What a test's clicks would have opened, instead of a browser.
    pub static OPENED: std::cell::RefCell<Vec<String>> = const { std::cell::RefCell::new(Vec::new()) };
}

/// Hand a URL or a file to the desktop, detached (its output never reaches the console). The words for the
/// notice row come back either way.
pub fn open(what: &Open) -> String {
    let (argument, said) = match what {
        Open::Url(url) => (url.clone(), format!("Opening {url}")),
        Open::File(path) => (path.display().to_string(), format!("Opening {}", path.display())),
        Open::Folder(path) => (path.display().to_string(), format!("Opening the folder {}", path.display())),
        Open::Missing(path) => return format!("No file at {}", path.display()),
    };
    #[cfg(test)]
    { OPENED.with(|opened| opened.borrow_mut().push(argument)); return said; }
    #[allow(unreachable_code)]
    match std::process::Command::new(opener()).arg(&argument)
        .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null())
        .spawn()
    {
        Ok(mut child) => { std::thread::spawn(move || { let _ = child.wait(); }); said }
        Err(error) => format!("Could not open {argument}: {} is not available ({error})", opener()),
    }
}

/// The notice a hover shows: where the link goes, as the reader would be taken there.
pub fn hover_notice(what: &Open) -> String {
    match what {
        Open::Url(url) => format!("\u{2197} {url}"),
        Open::File(path) => format!("\u{2197} {}", path.display()),
        Open::Folder(path) => format!("\u{2197} {}/", path.display()),
        Open::Missing(path) => format!("\u{2197} {} (no such file)", path.display()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_switch_is_off_until_turned_on_and_an_unknown_name_is_refused() {
        TEST_SWITCHES.with(|cell| *cell.borrow_mut() = Some(serde_json::json!({})));
        assert!(!on("links"));
        set("links", true).unwrap();
        assert!(on("links"));
        assert!(set("sparkles", true).unwrap_err().starts_with("ux_plugin_unknown"));
        TEST_SWITCHES.with(|cell| *cell.borrow_mut() = None);
    }

    #[test]
    fn a_path_resolves_against_the_working_directory_and_says_what_it_is() {
        let dir = std::env::temp_dir().join(format!("wa-ux-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("src")).unwrap();
        std::fs::write(dir.join("src/a.rs"), "x").unwrap();
        let path = |s: &str| wa_text::links::Target::Path(s.into());
        assert_eq!(resolve(&path("src/a.rs:12"), &dir), Open::File(dir.join("src/a.rs")));
        assert_eq!(resolve(&path("./src"), &dir), Open::Folder(dir.join("src")));
        assert!(matches!(resolve(&path("src/b.rs"), &dir), Open::Missing(_)));
        assert_eq!(resolve(&wa_text::links::Target::Url("https://x.example".into()), &dir), Open::Url("https://x.example".into()));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
