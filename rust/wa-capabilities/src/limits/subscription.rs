//! Native Codex replies only. One bounded, process-local reading, never the provider disk cache.
use serde_json::{json, Value};
use std::sync::Mutex;
use ureq::http::HeaderMap;

static LAST: Mutex<Option<(String, u64, Value)>> = Mutex::new(None);
fn valid(scope: &str) -> bool {
    scope.len() == 64 && scope.bytes().all(|b| b.is_ascii_hexdigit())
}
pub(super) fn marker(text: &str) -> Option<(&str, &str)> {
    let (scope, fallback) = text.strip_prefix("openai-sub:")?.split_once(':')?;
    valid(scope).then_some((scope, fallback))
}

pub(crate) fn observe(scope: &str, headers: &HeaderMap, now: u64) {
    if !valid(scope) {
        return;
    }
    let mut usage = json!({});
    for name in ["primary", "secondary"] {
        let get = |field: &str| {
            headers
                .get(format!("x-codex-{name}-{field}"))?
                .to_str()
                .ok()
        };
        let key = match get("window-minutes") {
            Some("300") => "rolling",
            Some("10080") => "weekly",
            _ => continue,
        };
        let Some(percent) = get("used-percent")
            .and_then(|s| s.parse::<f64>().ok())
            .filter(|p| (0.0..=100.0).contains(p))
        else {
            continue;
        };
        let Some(at) = get("reset-at")
            .and_then(|s| s.parse::<u64>().ok())
            .filter(|at| *at > now && *at < 1_000_000_000_000)
        else {
            continue;
        };
        usage[key] = json!({"percent":percent,"resetsAt":at});
    }
    if usage.get("rolling").is_some() || usage.get("weekly").is_some() {
        if let Ok(mut slot) = LAST.lock() {
            *slot = Some((scope.into(), now, usage));
        }
    }
}

pub(super) fn rows(scope: &str, fallback: &str, now: u64) -> Vec<String> {
    let cached: Value = serde_json::from_str(fallback).unwrap_or(Value::Null);
    let mut at = cached["at"].as_u64().unwrap_or(0);
    let mut usage = cached["usage"].clone();
    if let Ok(slot) = LAST.lock() {
        if let Some((owner, time, reading)) = slot.as_ref() {
            if owner == scope && *time >= at {
                at = *time;
                usage = reading.clone();
            }
        }
    }
    if at == 0 {
        return vec!["  limits: awaiting native usage headers".into()];
    }
    super::render_rows(&json!({"usage":usage,"age_s":now.saturating_sub(at)}), now)
}

#[test]
fn cold_active_panel_switch_and_expiry() {
    let spec = |scope: &str| json!({"lines":["openai-sub (in use)",format!("\u{1}limits:openai-sub:{scope}:null")]});
    let a = "a".repeat(64);
    let b = "b".repeat(64);
    let draw = |key: &str, time| super::expand_rows(&spec(key), time).to_string();
    assert!(super::marker_of(&spec(&a)).is_some());
    assert!(draw(&a, 100).contains("awaiting"));
    let mut h = HeaderMap::new();
    for (k, v) in [
        ("x-codex-primary-window-minutes", "10080"),
        ("x-codex-primary-used-percent", "76"),
        ("x-codex-primary-reset-at", "300"),
        ("x-codex-secondary-window-minutes", "300"),
        ("x-codex-secondary-used-percent", "12"),
        ("x-codex-secondary-reset-at", "150"),
    ] {
        h.insert(k, v.parse().unwrap());
    }
    // Keep the original cold template open. Only Go needs a background read,
    // even when its marker follows Codex's; the same template must repaint both.
    let mixed = json!({"lines":["anthropic", "7d 90%", "openai-sub (in use)",
        spec(&a)["lines"][1], "opencode-go", "\u{1}limits:opencode-go"]});
    let (provider, _, template) = super::marker_of(&mixed).unwrap();
    assert_eq!(provider, "opencode-go");
    observe(&a, &HeaderMap::new(), 99);
    let cold = super::expand_rows(&template, 99);
    assert!(cold["lines"][3].as_str().unwrap().contains("awaiting"));
    assert_eq!(cold["lines"][4], "opencode-go");
    assert_eq!(cold["lines"][5], super::row_texts("opencode-go", 99)[0]);
    observe(&a, &h, 100);
    let hot = super::expand_rows(&template, 101);
    let lines = hot["lines"].as_array().unwrap();
    assert_eq!(&lines[..3], &cold["lines"].as_array().unwrap()[..3]);
    for (row, label, percent) in [(3, "5h ", "12%"), (4, "7d ", "76%")] {
        let text = lines[row].as_str().unwrap();
        assert!(text.starts_with(label) && text.contains(percent), "{text}");
    }
    assert_eq!(lines[6], "opencode-go");
    assert_eq!(lines[7], super::row_texts("opencode-go", 101)[0]);
    assert!(!hot.to_string().contains("limits:"));
    let panel = draw(&a, 101);
    assert!(panel.contains("in use") && panel.find("12%").unwrap() < panel.find("76%").unwrap());
    let expired = draw(&a, 150);
    assert!(expired.contains("expired") && !expired.contains("12%") && expired.contains("76%"));
    assert!(draw(&b, 101).contains("awaiting"));
    observe(&b, &h, 102);
    assert!(draw(&a, 103).contains("awaiting"));
}
