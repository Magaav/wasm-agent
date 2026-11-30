//! A TABLE FOLLOWS THE WINDOW (mission every-block-follows-the-width, Victor 23/11).
//!
//! Measured on the base: a table in an answer stayed 78 cells wide in a maximised window, and at 60
//! columns its box wrapped mid-row into garbage - because `lua/core/markdown.lua` fitted its columns to
//! the width the text was made at. A table is a LAYOUT, so the width cannot be removed by dropping a
//! pad: the CELLS and their natural column widths travel (one marker line per row, `\u{1}t<type>\u{1}<
//! aligns>\u{1}<widths>\u{1}<cell>...`) and the box is drawn here, at the width the frame has now.
use wa_term::blocks::{self, table};
use wa_term::scroll::settings::Scrollbar;
use wa_term::selection::plain;
use wa_term::transcript::{table_rows, visible, Transcript};

const MARK: &str = "\u{1}";

/// One marker row: `<type>`, the alignments, the natural widths, then the cells.
fn row(kind: char, aligns: &str, widths: &[usize], cells: &[&str]) -> String {
    let widths: Vec<String> = widths.iter().map(|w| w.to_string()).collect();
    let mut text = format!("{MARK}t{kind}{MARK}{aligns}{MARK}{}{MARK}", widths.join(","));
    text.push_str(&cells.join(MARK));
    text
}

/// The table as `lua/core/markdown.lua` `M.table_content` writes it: two columns, one long cell.
fn table_lines() -> Vec<String> {
    vec![
        row('o', "ll", &[7, 42], &["", ""]),
        row('h', "ll", &[7, 42], &["Setting", "What it does"]),
        row('m', "ll", &[7, 42], &["", ""]),
        row('b', "ll", &[7, 42], &["`retries`", "how many times a failed call is tried again"]),
        row('c', "ll", &[7, 42], &["", ""]),
    ]
}

fn transcript(width: usize) -> Transcript {
    let mut t = Transcript::default();
    t.scrollbar = Scrollbar::Hidden;
    t.write("A table follows the window.\n");
    let _ = width;
    t
}

fn written() -> Transcript {
    let mut t = transcript(80);
    t.write(&(table_lines().join("\n") + "\n"));
    t
}

#[test]
fn the_marker_is_read_back_as_cells_and_natural_widths() {
    let line = &table_lines()[1];
    let parsed = table(line).expect("a table row parses");
    assert_eq!(parsed.kind, 'h');
    assert_eq!(parsed.aligns, "ll");
    assert_eq!(parsed.widths, vec![7, 42]);
    assert_eq!(parsed.cells, vec!["Setting", "What it does"]);
    assert_eq!(blocks::marked(line), Some(blocks::Kind::Table), "and it is the registered kind");
}

#[test]
fn the_box_is_a_rectangle_at_every_width_and_fits_the_frame() {
    let rows = table_lines().iter().flat_map(|line| table_rows(&table(&line).unwrap(), 80)).collect::<Vec<_>>();
    let widths: Vec<usize> = rows.iter().map(|row| visible(row)).collect();
    assert!(rows.len() >= 6, "five rows at least (a cell that wraps adds rows): {rows:?}");
    assert!(!rows.is_empty(), "the box is drawn");
    assert!(widths.iter().all(|w| *w <= 80), "nothing past the frame: {widths:?}");
    assert_eq!(widths.iter().max(), widths.iter().min(), "every row is the same width - a box, not a ragged edge: {widths:?}");
    // The top rule, the header, the rule under it, the body and the bottom: the box's own glyphs.
    let text = plain(&rows.join("\n"));
    assert!(text.contains('\u{250c}') && text.contains('\u{252c}'), "a top rule with column joints: {text}");
    assert!(text.contains('\u{251c}') && text.contains('\u{253c}'), "the rule under the header");
    assert!(text.contains('\u{2514}') && text.contains('\u{2534}'), "and a bottom rule");
}

#[test]
fn a_narrow_window_re_fits_the_columns_instead_of_wrapping_the_box() {
    // The same table, laid out at two widths: at 140 the long column keeps its own 80 cells; at 60 it
    // gives cells up so the box FITS, and its long cell wraps inside its column - the box stays a box.
    let wide_table = vec![
        row('o', "ll", &[7, 80], &["", ""]),
        row('h', "ll", &[7, 80], &["Setting", "What it does"]),
        row('m', "ll", &[7, 80], &["", ""]),
        row('b', "ll", &[7, 80], &["`retries`", "how many times a failed call is tried again before the run stops for good"]),
        row('c', "ll", &[7, 80], &["", ""]),
    ];
    let wide: Vec<String> = wide_table.iter().flat_map(|line| table_rows(&table(line).unwrap(), 140)).collect();
    let narrow: Vec<String> = wide_table.iter().flat_map(|line| table_rows(&table(line).unwrap(), 60)).collect();
    let width_of = |rows: &[String]| rows.iter().map(|row| visible(row)).max().unwrap_or(0);
    assert_eq!(width_of(&wide), 94, "at 140 the box is its own width (7 + 80 + 7 of chrome)");
    assert!(width_of(&narrow) <= 60, "at 60 the columns are re-fitted until the box fits: {} cells", width_of(&narrow));
    assert!(narrow.iter().all(|row| visible(row) <= 60), "nothing past a 60-column frame");
    let widths: Vec<usize> = narrow.iter().map(|row| visible(row)).collect();
    assert_eq!(widths.iter().max(), widths.iter().min(), "and it is still a rectangle: {widths:?}");
    // Nothing is lost to the fit: the long column still reads as its sentence, once its own rows are
    // put back together (a cell wraps INSIDE its column, so the rows are the cell's lines).
    let column = |rows: &[String], at: usize| -> String {
        let pieces: Vec<String> = rows.iter().map(|row| plain(row)).filter(|row| row.starts_with('\u{2502}'))
            .map(|row| row.split('\u{2502}').nth(at + 1).unwrap_or_default().trim().to_string()).skip(1).collect();
        pieces.join(" ").split_whitespace().collect::<Vec<_>>().join(" ")
    };
    assert_eq!(column(&narrow, 1), "how many times a failed call is tried again before the run stops for good",
        "the fitted column keeps every word, in order");
    // A 7-cell column wraps even a single word, which is what a narrow column means: every character
    // is there, in order, nothing cut - so the check ignores the spaces the wrap introduced.
    assert_eq!(column(&narrow, 0).replace(" ", ""), "`retries`", "and so does the narrow one");
    assert!(wide.iter().any(|row| visible(row) == 94), "at 140 the box is still its own 94 cells");
    assert!(narrow.iter().any(|row| visible(row) == 60), "and at 60 it is fitted to the frame's own width");
}

#[test]
fn the_drawn_table_is_the_same_at_a_width_it_was_drawn_at_before() {
    // Re-cut, never remembered: the same width draws the same rows, whatever came before it.
    let fresh = |width: usize| written().view(width, 20);
    let mut resized = written();
    for width in [140usize, 60, 140, 60] {
        assert_eq!(resized.view(width, 20), fresh(width), "at {width} columns the table draws as a fresh one does");
    }
}
