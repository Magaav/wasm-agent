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
        call(s, "render", vec![json!(40), bottom]),
        call(s, "editor_render", vec![]),
    ] {
        screen.feed(&unbytes(frame["frame"].as_str().unwrap()).unwrap());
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
