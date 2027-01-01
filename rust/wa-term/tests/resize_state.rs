//! A RESIZE COSTS THE FRAME, AND NOTHING ELSE (mission every-block-follows-the-width, item 5).
//!
//! Two promises the contract makes, and neither is visible in a screenshot:
//!   * the reader's PLACE and the FOLD/OPEN state survive a resize: a card the reader opened stays
//!     open, a view they paged back to stays where they were, and the pill still says so;
//!   * a resize re-wraps once and a frame that keeps its WIDTH does no wrapping at all - the count of
//!     re-wraps (`Transcript::recounts`) does not move for a frame at the same width.
//!
//! The cost itself is MEASURED here and printed (`--nocapture`), because the number is what goes in the
//! report: a 2,000-row transcript, a new width, and the millisecond it takes to re-wrap it.
use std::time::Instant;

use wa_term::scroll::settings::Scrollbar;
use wa_term::selection::plain;
use wa_term::transcript::Transcript;

const RESET: &str = "\x1b[0m";
const CARD_BORDER: &str = "\x1b[38;2;119;119;119m";
const ADD_BAND: &str = "\x1b[48;2;18;48;28m";
const MARK: &str = "\u{1}";

fn transcript() -> Transcript {
    let mut t = Transcript::default();
    t.scrollbar = Scrollbar::Hidden;
    t
}

/// A chat of `rows` one-line blocks: the shape of a long session, and nothing that wraps at any width
/// this test uses, so the row count is the block count and the numbers are easy to read.
fn long_chat(rows: usize) -> Transcript {
    let mut t = transcript();
    for index in 0..rows {
        t.write(&format!("row {index:04} of the transcript, a line the reader scrolls through\n"));
    }
    t
}

/// A card block: a frame, a heading and `lines` changed rows behind their bands, written as ONE write
/// (which is what `lua/core/cli_view.lua` does) with its body marked `cardable` - that mark is what makes
/// the block a CARD to the host, and a card is what Ctrl+O opens.
fn card(t: &mut Transcript, at: usize, lines: usize) {
    t.block(true);
    let fill = format!("{ADD_BAND}\x1b[K");
    let mut text = format!("{CARD_BORDER}\u{250c}\u{2500}{RESET}\n{CARD_BORDER}\u{2502} {RESET}\u{25cf} Create(card{at}.py)\n");
    for line in 1..=lines {
        text.push_str(&format!("{MARK}b{fill}{MARK}{CARD_BORDER}{ADD_BAND}\u{2502}  {line} + line_{line} = {line}{RESET}\n"));
    }
    text.push_str(&format!("{CARD_BORDER}\u{2514}\u{2500}{RESET}\n"));
    // 0-based lines of that one write: 0 is the corner, 1 the heading, 2..=lines+1 the body.
    t.cardable(&[(2, lines + 1)]);
    t.write(&text);
    t.block(false);
}

#[test]
fn paged_back_selection_stays_on_the_same_line_across_rotation() {
    let mut t = Transcript::default();
    t.write(&format!("{}\n", "x".repeat(75)).repeat(3));
    for i in 0..110 { t.write(&format!("anchor {i:03} alpha\n")); }
    t.view(48, 38);
    t.page(45);
    for (width, height) in [(48, 38), (48, 19), (95, 19), (95, 12), (48, 19), (48, 38)] {
        let rows = t.view(width, height);
        assert!(!t.following());
        let selected = wa_term::selection::text(&rows, (1, 1), (2, width), t.text_width(width));
        assert_eq!(selected, "anchor 027 alpha\nanchor 028 alpha", "at {width}x{height}");
    }
    t.to_bottom();
    assert!(t.following());
    assert!(t.view(48, 38).last().unwrap().contains("anchor 109"));
}

#[test]
fn paged_back_line_survives_code_and_table_reflow_and_new_output() {
    let mut t = transcript();
    t.write(&format!("{MARK}b{ADD_BAND}\x1b[K{MARK}{}\n", "workspace.join(path);".repeat(6)));
    t.block(false);
    t.write(&format!("{MARK}tb{MARK}ll{MARK}7,70{MARK}setting{MARK}{}\n", "value ".repeat(11)));
    for i in 0..80 { t.write(&format!("line {i}\n")); }
    t.page(30);
    assert_eq!(t.view(120, 20)[0], "line 30");
    t.write("new output\n");
    assert_eq!(t.view(32, 12)[0], "line 30");
    t.page(3);
    assert_eq!(t.view(120, 20)[0], "line 27");
    assert_eq!(t.view(32, 12)[0], "line 27");
    t.page(-1000);
    assert_eq!(t.view(120, 20).last().unwrap(), "new output");
    assert!(t.following());
}

#[test]
fn paged_back_continuation_does_not_spill_into_the_next_line() {
    let mut t = transcript();
    t.write(&format!("{}{}\n", "a".repeat(40), "b".repeat(35)));
    for i in 0..50 { t.write(&format!("after {i}\n")); }
    t.page(41);
    // At 40 columns the continuation is first. At 100 the same line fits on one row.
    assert_eq!(t.view(40, 10)[0], "b".repeat(35));
    assert!(t.view(100, 10)[0].starts_with('a'));
    assert!(t.view(100, 15)[0].starts_with('a'));
    assert_eq!(t.view(40, 10)[0], "b".repeat(35));
}

#[test]
fn the_fold_state_and_the_scroll_place_survive_a_resize() {
    let mut t = transcript();
    for index in 0..40 {
        t.write(&format!("turn {index}: a line of the chat that the reader is following\n"));
        card(&mut t, index, 6);
    }
    let before = t.view(80, 20);
    let folded = plain(&before.join("\n"));
    assert!(!folded.contains("lines (ctrl+o to expand)"), "a card that fits is drawn whole, with no counting row");

    // The reader pages back: the view freezes where it is and the pill says there is a way down.
    // PageUp is a POSITIVE delta (transcript.rs `page`: "Rows to move a frozen view by at the next
    // draw (PageUp > 0)").
    t.page(10);
    let frozen = t.view(80, 20);
    let place = plain(&frozen.join("\n"));
    assert!(place.contains("Jump to bottom") || place.contains('\u{2193}'), "the pill says the view is not following: {place}");

    // A resize. The same rows are still under the reader: the block at the top of the frozen view is
    // the same one, and the pill is still there. (The wrapped HEIGHTS change, so the first row's text
    // is the check, not its index.)
    let after = t.view(120, 20);
    let resized = plain(&after.join("\n"));
    assert!(resized.contains("Jump to bottom") || resized.contains('\u{2193}'),
        "the pill survives the resize: {resized}");
    let first_block = |rows: &[String]| {
        rows.iter().map(|row| plain(row)).find(|row| row.trim_start().starts_with("turn ") || row.contains('\u{250c}'))
            .map(|row| row.trim().to_string())
    };
    assert_eq!(first_block(&frozen), first_block(&after),
        "the reader is looking at the same block after the resize");

    // Ctrl+O on the newest card opens it fully, and a resize keeps it open (the fold state is the
    // block's, never the frame's).
    // A card longer than the display bound: drawn open up to the bound with ONE counting row, and
    // opened fully by Ctrl+O. Then a resize - and the open state is the BLOCK's, so the counting row
    // does not come back at the new width.
    t.block(true);
    card(&mut t, 99, 60);
    t.to_bottom();
    let closed = plain(&t.view(120, 20).join("\n"));
    assert!(closed.contains("lines (ctrl+o to expand)"), "a card past the bound counts what it hides: {closed}");
    let open = t.pin_toggle();
    assert_eq!(open, Some(true), "Ctrl+O opened the newest card");
    let wide = plain(&t.view(120, 20).join("\n"));
    let narrow = plain(&t.view(60, 20).join("\n"));
    let counting = |text: &str| text.contains("lines (ctrl+o to expand)");
    assert!(!counting(&wide) && !counting(&narrow),
        "an open card has no counting row at either width: {wide}\n---\n{narrow}");
}

#[test]
fn a_resize_rewraps_once_and_a_frame_at_the_same_width_does_not() {
    let mut t = long_chat(2000);
    t.view(80, 40);
    assert_eq!(t.recounts(), 1, "the first frame counts the chat once");
    // A frame at the SAME width: nothing is re-counted, so a keystroke costs the visible rows only.
    for _ in 0..5 { t.view(80, 40); }
    assert_eq!(t.recounts(), 1, "a frame that keeps its width does not re-count the chat");
    // A resize: the chat is re-wrapped ONCE, and the frame after it is free again.
    t.view(120, 40);
    assert_eq!(t.recounts(), 2, "a resize re-wraps the chat exactly once");
    for _ in 0..5 { t.view(120, 40); }
    assert_eq!(t.recounts(), 2, "and the frames after it cost nothing again");
}

#[test]
fn the_cost_of_a_resize_of_a_two_thousand_row_transcript_is_measured() {
    let mut t = long_chat(2000);
    let start = Instant::now();
    t.view(80, 40);
    let first = start.elapsed();
    let start = Instant::now();
    t.view(80, 40);
    let same_width = start.elapsed();
    let start = Instant::now();
    t.view(120, 40);
    let resize = start.elapsed();
    let start = Instant::now();
    t.view(120, 40);
    let same_after = start.elapsed();
    println!("2,000-row transcript: first frame {first:?}, frame at the same width {same_width:?}, \
              resize (re-wrap all 2,000 rows) {resize:?}, frame after it {same_after:?}");
    // A bound wide enough not to fail on a loaded node, tight enough to catch a quadratic: re-wrapping
    // 2,000 rows is milliseconds, and a frame that keeps its width is a fraction of that.
    assert!(resize.as_millis() < 1000, "a resize of 2,000 rows is a frame's work, measured {resize:?}");
    assert!(first.as_millis() < 1000, "the first frame is a frame's work too, measured {first:?}");
}
