//! Omni reference: compare a resized terminal with a clean paint at the same size.
use serde_json::json;
use wa_term::{
    build_status,
    scroll::{settings::Scrollbar, vt::Vt},
    transcript::{visible, Transcript},
};

const CODE: &str = "artifact=workspace.join(\"target/release/very_long_component_name_for_the_reference_build/wa-term\");";

fn fixture() -> Transcript {
    let mut chat = Transcript::default();
    chat.scrollbar = Scrollbar::Hidden;
    chat.write("Résumé · 東京 ✓\n");
    // Markdown's logical table rows, not a pre-sized box.
    for (kind, name, detail) in [
        ('o', "", ""),
        ('h', "Crate", "Result"),
        ('m', "", ""),
        (
            'b',
            "wa-term",
            "passed all reference frame regression checks",
        ),
        ('c', "", ""),
    ] {
        chat.write(&format!(
            "\x01t{kind}\x01ll\x017,44\x01{name}\x01{detail}\n"
        ));
    }
    chat.write(&format!("\x1b[36m{CODE}\x1b[0m\n"));
    chat
}

fn paint(chat: &mut Transcript, vt: &mut Vt, w: usize, h: usize) -> Vec<String> {
    let status = json!({"state":"building", "phase":"compiling", "crate":"wa-term",
        "done":7, "total":14, "started_at":1000, "at":1010});
    let line = build_status::line(&status, 1011.0, w).unwrap();
    assert!(visible(&line) <= w);
    vt.feed_str(&chat.render(w, h - 1));
    vt.feed_str(&format!("\x1b[{h};1H\x1b[2K{line}"));
    vt.rows()
}

#[test]
fn omni_reference_resize_round_trip() {
    let mut chat = fixture();
    let mut vt = Vt::new(120, 32);
    for (w, h) in [(120, 32), (42, 20), (120, 32)] {
        vt.resize(w, h);
        let rows = paint(&mut chat, &mut vt, w, h);
        assert_eq!(
            rows,
            paint(&mut fixture(), &mut Vt::new(w, h), w, h),
            "{w}x{h}"
        );
        let text = rows.join("\n");
        for token in [
            "Résumé · 東京 ✓",
            "Crate",
            "Result",
            "wa-term",
            "passed",
            "checks",
            "│",
        ] {
            assert!(text.contains(token), "missing {token}: {text}");
        }
        let status = &rows[h - 1];
        assert!(
            status.contains("building wasm-agent 7/14")
                || (w == 120 && status.contains("7/14 compiling wa-term")),
            "{status}"
        );
        assert_eq!(status.contains('█'), w == 120);
        assert_eq!(text.contains(CODE), w == 120);
        assert!(
            rows.iter()
                .map(|r| r.trim_end())
                .collect::<String>()
                .contains(CODE),
            "{text}"
        );
    }
}
