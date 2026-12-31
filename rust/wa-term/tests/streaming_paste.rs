use serde_json::{json, Value};
use wa_term::{scroll::vt::Vt, session::Session};
use wa_term_proto::{unbytes, Call};

fn call(s: &mut Session, method: &str, args: Vec<Value>) -> Value {
    s.handle(&Call {
        method: method.into(),
        args,
        seq: None,
        reply: true,
    })
    .unwrap()
}

fn redraw(s: &mut Session, screen: &mut Vt) {
    let bottom = call(s, "editor_state", vec![])["out_bottom"].clone();
    for frame in [
        call(s, "render", vec![json!(screen.width), bottom]),
        call(s, "editor_render", vec![]),
    ] {
        let bytes = unbytes(frame["frame"].as_str().unwrap()).unwrap();
        // Vt clamps out-of-range addresses. Check raw CUPs as well as the resulting cells.
        for seq in std::str::from_utf8(&bytes).unwrap().split("\x1b[").skip(1) {
            if let Some(addr) = seq.strip_suffix('H') {
                let (row, col) = addr.split_once(';').unwrap();
                assert!(
                    (1..=screen.height).contains(&row.parse().unwrap()),
                    "{addr}"
                );
                assert!((1..=screen.width).contains(&col.parse().unwrap()), "{addr}");
            }
        }
        screen.feed(&bytes);
    }
}

#[test]
fn streaming_redraw_preserves_bracketed_paste_and_undo() {
    let mut s = Session::new();
    // Keep one screen across frames so stale rows survive a missed clear.
    let mut screen = Vt::new(40, 12);
    call(
        &mut s,
        "editor_setup",
        vec![json!({"row":11,"width":40,"height":12,"status":false})],
    );
    call(&mut s, "editor_insert", vec![json!("ask ")]);
    for byte in b"\x1b[200~first\nsecond" {
        assert_eq!(
            call(&mut s, "editor_key", vec![json!(byte)])["kind"],
            "none"
        );
    }
    let mut cursor = None;
    for chunk in [
        "stream ",
        "long enough to wrap across the viewport ",
        "tail",
    ] {
        call(&mut s, "write", vec![json!(chunk)]);
        redraw(&mut s, &mut screen);
        let state = call(&mut s, "editor_state", vec![]);
        assert_eq!(state["pasting"], true);
        assert_eq!(state["draft"], "ask first\nsecond");
        assert_eq!(*cursor.get_or_insert(screen.cursor), screen.cursor);
        for token in ["stream", "ask first", "second"] {
            assert_eq!(screen.text().matches(token).count(), 1, "{}", screen.text());
        }
    }
    assert!(screen.text().contains("tail"));
    let mut end = Value::Null;
    for byte in b"\x1b[201~" {
        end = call(&mut s, "editor_key", vec![json!(byte)]);
    }
    assert_eq!(end, json!({"kind":"pasted","from":4}));
    call(&mut s, "editor_key", vec![json!(26)]); // Ctrl+Z
    redraw(&mut s, &mut screen);
    let state = call(&mut s, "editor_state", vec![]);
    assert_eq!(state["pasting"], false);
    assert_eq!(state["draft"], "ask ");
    assert!(!screen.text().contains("first") && !screen.text().contains("second"));
    assert!(screen.text().contains("tail"));
}

fn draft_keys(s: &mut Session, bytes: &[u8]) {
    for byte in bytes {
        assert_eq!(call(s, "editor_key", vec![json!(byte)])["kind"], "none");
    }
}

fn paint_editor(s: &mut Session, screen: &mut Vt) {
    redraw(s, screen);
    assert!(
        screen.cursor_visible,
        "{}x{}: {:?}",
        screen.width,
        screen.height,
        screen.rows()
    );
    let (row, col) = screen.cursor;
    assert!(row < screen.height - 1 && col < screen.width);
    assert_eq!(screen.row(screen.height - 1), "OMNI offline");
    let state = call(s, "editor_state", vec![]);
    assert_eq!(
        state["cursor_frame"],
        format!("\x1b[{};{}H", row + 1, col + 1)
    );
    let output = state["out_bottom"].as_u64().unwrap() as usize;
    let top = state["box_rows"][0].as_u64().unwrap() as usize;
    let bottom = state["box_rows"][1].as_u64().unwrap() as usize;
    assert!(output > 0 && output < top && bottom < screen.height);
    assert!((top..=bottom).contains(&(row + 1)));
}

#[test]
fn termux_keyboard_resize_keeps_the_selected_draft_and_cursor() {
    let mut s = Session::new();
    let mut screen = Vt::new(48, 43);
    call(
        &mut s,
        "editor_setup",
        vec![json!({"row":42,"width":48,"height":3,"footer":"OMNI offline"})],
    );
    draft_keys(&mut s, b"\x1b[200~first\nsecond\x1b[201");
    assert_eq!(
        call(&mut s, "editor_key", vec![json!(b'~')]),
        json!({"kind":"pasted","from":0})
    );
    call(&mut s, "editor_select", vec![json!(6), json!(12)]);
    for (w, h) in [
        (48, 43),
        (48, 24),
        (95, 17),
        (95, 4),
        (95, 5),
        (95, 6),
        (48, 24),
    ] {
        screen.resize(w, h);
        call(
            &mut s,
            "editor_setup",
            vec![json!({"row":h-1,"width":w,"height":h})],
        );
        let state = call(&mut s, "editor_state", vec![]);
        assert_eq!(state["draft"], "first\nsecond");
        assert_eq!(call(&mut s, "editor_selection", vec![]), "second");
        paint_editor(&mut s, &mut screen);
        let (row, col) = screen.cursor;
        assert_eq!(screen.row(row), "  second");
        assert_eq!(col, 8);
        let cell = vec![json!(row + 1), json!(col + 1)];
        assert_eq!(call(&mut s, "editor_index_at", cell), 12);
        assert_eq!(screen.row(row - 1), "❯ first");
        assert!(screen.sgr(row)[2..8]
            .iter()
            .all(|style| style.contains("\x1b[7m")));
        if h >= 6 {
            assert_eq!(screen.row(row - 2), "─".repeat(w));
            assert_eq!(screen.row(row + 1), "─".repeat(w));
        }
    }
    draft_keys(&mut s, b"x");
    assert_eq!(call(&mut s, "editor_state", vec![])["draft"], "first\nx");
    paint_editor(&mut s, &mut screen);
    assert_eq!(screen.row(screen.cursor.0), "  x");
    draft_keys(&mut s, &[1, 21]); // Ctrl+A, Ctrl+U
    assert_eq!(call(&mut s, "editor_state", vec![])["empty"], true);
    paint_editor(&mut s, &mut screen);
    assert!(screen.row(screen.cursor.0).starts_with("❯ "));
    assert!(!screen.text().contains("first") && !screen.text().contains("second"));
}

#[test]
fn short_editor_follows_input_under_the_normal_three_row_limit() {
    let mut s = Session::new();
    let mut screen = Vt::new(95, 4);
    call(
        &mut s,
        "editor_setup",
        vec![json!({
            "row":3, "width":95, "height":3, "footer":"OMNI offline",
            "status":true, "queued":["pending"], "session_notice":"update", "wakes":"wake"
        })],
    );
    call(&mut s, "editor_insert", vec![json!("first\nsecond\nthird")]);
    paint_editor(&mut s, &mut screen);
    assert!(screen.row(screen.cursor.0).starts_with("  third"));
    call(&mut s, "editor_select", vec![json!(0), json!(5)]);
    paint_editor(&mut s, &mut screen);
    assert!(screen.row(screen.cursor.0).starts_with("❯ first"));
    draft_keys(&mut s, b"x");
    paint_editor(&mut s, &mut screen);
    assert!(screen.row(screen.cursor.0).starts_with("❯ x"));
    assert_eq!(
        call(&mut s, "editor_state", vec![])["draft"],
        "x\nsecond\nthird"
    );
    draft_keys(&mut s, &[1, 21]); // Ctrl+A, Ctrl+U
    paint_editor(&mut s, &mut screen);
    assert_eq!(call(&mut s, "editor_state", vec![])["empty"], true);
    assert_eq!(screen.cursor.1, 2);
    call(&mut s, "editor_insert", vec![json!("z".repeat(93))]);
    paint_editor(&mut s, &mut screen);
    assert_eq!(screen.cursor, (2, 3));
}
