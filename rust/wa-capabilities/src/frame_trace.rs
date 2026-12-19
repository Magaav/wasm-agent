//! Diagnostic at layout_frame, independent of the wire and its trace.
use std::{fs::File, io::Write, sync::{Mutex, OnceLock}, time::Instant};

const LIMIT: usize = 512;
static LOG: OnceLock<Option<Mutex<(File, usize, Instant)>>> = OnceLock::new();

fn enabled(value: Option<&str>) -> bool { value == Some("1") }

pub(crate) fn start() -> Option<Instant> {
    let log = LOG.get_or_init(|| {
        if !enabled(std::env::var("WA_FRAME_TRACE").ok().as_deref()) { return None; }
        let path = std::path::PathBuf::from(wa_host_support::paths::resolve_home())
            .join(".wasm-agent").join(format!("term-frame-{}.trace", std::process::id()));
        let mut options = File::options();
        #[cfg(unix)] {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let file = options.write(true).create_new(true).open(path).ok()?;
        Some(Mutex::new((file, 0, Instant::now())))
    }).as_ref()?.lock().ok()?;
    (log.1 < LIMIT).then(Instant::now)
}

pub(crate) struct Layout {
    pub width: usize, pub rows: usize, pub editor: usize,
    pub have: usize, pub want: usize, pub invalidated: bool,
}

impl Layout {
    pub fn finish(self, start: Instant, paint: &str) {
        let elapsed = start.elapsed().as_micros();
        let Some(Some(log)) = LOG.get() else { return };
        let Ok(mut log) = log.lock() else { return };
        let (file, count, origin) = &mut *log;
        if *count >= LIMIT { return; }
        *count += 1;
        let line = self.line(start.duration_since(*origin).as_micros(), elapsed, paint);
        if file.write_all(line.as_bytes()).is_err() { *count = LIMIT; }
    }

    fn line(&self, at: u128, elapsed: u128, paint: &str) -> String {
        let Self { width, rows, editor, have, want, invalidated } = self;
        let (changed, blank) = ranges(paint, *want);
        format!("at_us={at} layout_us={elapsed} cols={width} rows={rows} editor={editor} old_bottom={have} bottom={want} invalidate={invalidated} changed={changed} blank={blank}\n")
    }
}

// Transcript::render emits consecutive CUP + EL rows, optionally followed by a separate
// scrollbar CUP. Never copy a field from the stream: even row numbers come from our counter.
fn ranges(paint: &str, rows: usize) -> (String, String) {
    if paint.is_empty() { return ("-".into(), "-".into()); }
    let mut blank = Vec::new();
    let mut first = None;
    let mut rest = paint;
    for row in 1..=rows.min(256) {
        let marker = format!("\x1b[{row};1H\x1b[2K");
        let Some((_, tail)) = rest.split_once(&marker) else { return ("?".into(), "?".into()); };
        rest = tail;
        let next = format!("\x1b[{};1H\x1b[2K", row + 1);
        let body = tail.split_once(&next).map_or(tail, |(body, _)| body);
        let bar = format!("\x1b[{row};");
        let body = body.split_once(&bar).map_or(body, |(body, _)| body);
        if crate::selection::plain(body).trim().is_empty() {
            first.get_or_insert(row);
        } else if let Some(begin) = first.take() {
            blank.push(format!("{begin}-{}", row - 1));
        }
    }
    if let Some(begin) = first { blank.push(format!("{begin}-{}", rows.min(256))); }
    if blank.is_empty() { blank.push("-".into()); }
    (format!("1-{rows}"), blank.join(","))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn frame_trace_default_off() {
        for value in [None, Some(""), Some("0"), Some("true")] { assert!(!enabled(value)); }
        assert!(enabled(Some("1")));
    }
    #[test]
    fn frame_trace_only_geometry_and_ranges() {
        let layout = Layout {width:80, rows:10, editor:2, have:2, want:3, invalidated:true};
        let paint = "\x1b[1;1H\x1b[2K/private/PROMPT\r\nkey=SECRET\x1b[0m\x1b[2;1H\x1b[2K  \x1b[0m\x1b[2;80H┃\x1b[0m\x1b[3;1H\x1b[2K\x1b[0m";
        assert_eq!(layout.line(4,5,paint), "at_us=4 layout_us=5 cols=80 rows=10 editor=2 old_bottom=2 bottom=3 invalidate=true changed=1-3 blank=2-3\n");
        assert_eq!(ranges("", 3), ("-".into(), "-".into()));
        assert_eq!(ranges("SECRET", 3), ("?".into(), "?".into()));
    }
}
