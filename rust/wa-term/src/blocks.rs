//! THE REGISTRY OF TRANSCRIPT BLOCK KINDS, and the one contract every block follows.
//!
//! A transcript block stores its CONTENT - lines, and the facts those lines carry (a card's line
//! numbers, a table's cells, a band's palette) - and NEVER a row padded or cut to a width. What a
//! reader sees is a function of `(content, width)`, drawn by this file at the width the frame has
//! NOW, every frame, which is what makes a transcript follow a window that is dragged wider or
//! narrower (Victor 23/11: "the create fence does not resize like all other components in the TUI once
//! the TUI gets more width ... fix it in such a way that the next added components naturally fit TUI
//! resize"). A rounded row cannot follow: padded to 80 columns, a maximised window shows it ending at
//! column 80 with empty space to its right, and a narrowed one wraps the padding onto a second row.
//!
//! There is ONE exception and it is named here: [`Kind::Preformatted`]. A line carrying its marker is
//! drawn exactly as written - never wrapped, never cut - because it is a picture rather than content.
//! NOTHING IN THIS TREE EMITS IT. It exists so that handing over finished rows is a decision a caller
//! has to make by name, in this file, with this paragraph as the reason - and
//! `rust/wa-term/tests/block_registry.rs` fails if anything under `lua/` starts using it without this
//! comment moving with it.
//!
//! [`KINDS`] is the registry. Adding a kind is one entry here plus its draw function in
//! `transcript.rs`, and both `rust/wa-term/tests/block_registry.rs` (which reads `lua/` for markers)
//! and `scripts/test-block-resize-pty.mjs` (which drives one of every kind through the real binary and
//! resizes the window) pick it up from here - so a block added later is measured without anyone
//! remembering to add it to a list.

/// One kind of transcript block.
///
/// The variants are what a STORED LINE can be. `Prose` and `Card` are recognised by their shape (a
/// card's frame is its corners), every other kind by the marker its first bytes carry.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    /// The answer, a thought, a commentary line, the reader's own turn: text, wrapped at draw time.
    Prose,
    /// The rule marker `\u{1}r\u{1}` (lua/core/cli_view.lua `M.RULE`): a horizontal rule, as wide as
    /// the frame it is drawn in.
    Rule,
    /// A band row: `\u{1}b<fill>\u{1}<text>` (lua/core/codemode_block.lua `M.band_mark`), stored
    /// UNCUT behind the palette's own rest-of-row fill.
    Band,
    /// A fence or a diff card (lua/core/markdown.lua, lua/core/diff_view.lua): a frame whose body rows
    /// are cut inside the border and whose long lines continue behind `\u{2502}\u{21aa}`.
    Card,
    /// A status row: `\u{1}c\u{1}<text>`. One screen row, always - clipped by cells at draw time, so
    /// the widest window shows the most of it and the row's HEIGHT never changes (the running call's
    /// line is rewritten in place every quarter second; a row that grew a line would move every row
    /// around it).
    Status,
    /// `\u{1}f\u{1}<text>`: drawn exactly as written. **Used by nothing** - see the note at the top.
    Preformatted,
    /// The reader's own turn, pinned on the row above the viewport while it has scrolled away
    /// (`transcript.rs` `pin_line`): its content is the block's first line, clipped to the window.
    PinnedRequest,
    /// A table: `\u{1}t<type>\u{1}<aligns>\u{1}<natural widths>\u{1}<cell>\u{1}<cell>...`
    /// (lua/core/markdown.lua `M.table_content`). The cells and their natural widths are content - a
    /// column is as wide as its widest cell, which is a fact about the words - and the box is laid out
    /// at draw time by `transcript.rs` `table_rows`, which is what makes a table follow the window.
    Table,
    /// The transient TUI message on the row above everything (`transcript.rs` `notice_line`): content
    /// is the message and its lifetime, and the row is fitted to the width every frame.
    Notice,
    /// The jump-to-bottom pill on the region's last row (`transcript.rs` `pill_row`): content is how
    /// many rows are below and the key that goes there, and it is centred on the width it is drawn at.
    Pill,
}

/// One registry entry. `marker` is the bytes a stored line starts with, `""` for a kind recognised by
/// its shape; `reflows` says whether the host draws it as a function of the width (every kind but
/// `Preformatted` does, and `Preformatted` may not).
pub struct Registered {
    pub kind: Kind,
    pub name: &'static str,
    pub marker: &'static str,
    pub reflows: bool,
    /// What the kind is, in one sentence, for the report and for a reader of a failure message.
    pub what: &'static str,
}

/// The marker byte every non-shape kind starts with. Nothing else in the protocol emits a bare `\u{1}`
/// without a letter after it, which is what makes a marker unambiguous in text a tool printed.
pub const MARK: char = '\u{1}';

/// The registry. Every kind a stored line can be, in the order a reader meets them.
pub const KINDS: &[Registered] = &[
    Registered { kind: Kind::Prose, name: "prose", marker: "", reflows: true,
        what: "answer text, a thought, commentary, the reader's own turn: wrapped at draw time" },
    Registered { kind: Kind::Rule, name: "rule", marker: "\u{1}r\u{1}", reflows: true,
        what: "a horizontal rule, as wide as the frame it is drawn in" },
    Registered { kind: Kind::Band, name: "band", marker: "\u{1}b", reflows: true,
        what: "a run block's script row, stored whole behind the palette's rest-of-row fill" },
    Registered { kind: Kind::Card, name: "card", marker: "\u{250c}\u{2500}", reflows: true,
        what: "a fence or a diff card: a frame whose rows are cut inside the border" },
    Registered { kind: Kind::Status, name: "status", marker: "\u{1}c\u{1}", reflows: true,
        what: "one screen row, clipped by cells at draw time so its height never changes" },
    Registered { kind: Kind::Preformatted, name: "preformatted", marker: "\u{1}f\u{1}", reflows: false,
        what: "finished rows, drawn exactly as written - NOT REFLOWED, and used by nothing" },
    Registered { kind: Kind::Table, name: "table", marker: "\u{1}t", reflows: true,
        what: "a table's cells and their natural column widths; the box is laid out at draw time" },
    Registered { kind: Kind::PinnedRequest, name: "pinned_request", marker: "", reflows: true,
        what: "the reader's own turn, pinned above the viewport while it has scrolled away" },
    Registered { kind: Kind::Notice, name: "notice", marker: "", reflows: true,
        what: "the transient TUI message on the row above everything, gone after about two seconds" },
    Registered { kind: Kind::Pill, name: "pill", marker: "", reflows: true,
        what: "the jump-to-bottom pill, centred on the width it is drawn at" },
];

/// The entry for a kind.
pub fn registered(kind: Kind) -> &'static Registered {
    KINDS.iter().find(|entry| entry.kind == kind).expect("every kind is registered")
}

/// A band row read back as `(fill, code)`, where `fill` is the row's own rest-of-row sequence (the
/// band's background, then EL). Split out of `transcript.rs` so the marker has ONE owner.
pub fn band(line: &str) -> Option<(&str, &str)> {
    let rest = line.strip_prefix("\u{1}b")?;
    let end = rest.find(MARK)?;
    Some((&rest[..end], &rest[end + MARK.len_utf8()..]))
}

/// A status row's text, without its marker: one screen row the host clips at draw time.
pub fn status(line: &str) -> Option<&str> { line.strip_prefix("\u{1}c\u{1}") }

/// A preformatted row's text, without its marker: drawn exactly as written.
pub fn preformatted(line: &str) -> Option<&str> { line.strip_prefix("\u{1}f\u{1}") }

/// Which kind a line says it is, by its marker alone (`None` for the two kinds recognised by shape:
/// prose and a card's frame, which `transcript.rs`'s `CardWrap` decides row by row).
/// A table row, read back: its type (`o` top rule, `h` header, `m` the rule under it, `b` body, `c`
/// bottom rule), the alignment of each column, the columns' natural widths and the painted cells.
pub struct TableRow<'a> {
    pub kind: char,
    pub aligns: &'a str,
    pub widths: Vec<usize>,
    pub cells: Vec<&'a str>,
}

pub fn table(line: &str) -> Option<TableRow<'_>> {
    let rest = line.strip_prefix("\u{1}t")?;
    let mut parts = rest.split(MARK);
    let kind = parts.next()?.chars().next()?;
    let aligns = parts.next()?;
    let widths = parts.next()?;
    let widths: Vec<usize> = widths.split(',').filter_map(|w| w.trim().parse().ok()).collect();
    let cells: Vec<&str> = parts.collect();
    if widths.is_empty() || cells.len() != widths.len() { return None }
    Some(TableRow { kind, aligns, widths, cells })
}

pub fn marked(line: &str) -> Option<Kind> {
    if table(line).is_some() { return Some(Kind::Table) }
    if status(line).is_some() { return Some(Kind::Status) }
    if preformatted(line).is_some() { return Some(Kind::Preformatted) }
    if band(line).is_some() { return Some(Kind::Band) }
    if line.contains(registered(Kind::Rule).marker) { return Some(Kind::Rule) }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_kind_is_registered_once_and_says_whether_it_reflows() {
        assert_eq!(KINDS.len(), 10, "the registry lists every kind");
        for (index, entry) in KINDS.iter().enumerate() {
            assert_eq!(entry.kind, registered(entry.kind).kind, "{} is findable", entry.name);
            assert!(KINDS.iter().skip(index + 1).all(|other| other.kind != entry.kind), "{} is listed once", entry.name);
            assert_eq!(entry.reflows, entry.kind != Kind::Preformatted,
                "{}: only a preformatted block may refuse to follow the width", entry.name);
        }
    }

    #[test]
    fn a_marker_is_read_back_without_its_bytes() {
        let fill = "\u{1b}[48;2;23;23;23m\u{1b}[K";
        assert_eq!(band(&format!("\u{1}b{fill}\u{1}const x = 1")), Some((fill, "const x = 1")));
        assert_eq!(status("\u{1}c\u{1}\u{23fa} Bash(ls)"), Some("\u{23fa} Bash(ls)"));
        assert_eq!(preformatted("\u{1}f\u{1}as drawn"), Some("as drawn"));
        assert_eq!(marked("\u{1}c\u{1}row"), Some(Kind::Status));
        assert_eq!(marked("plain prose"), None);
        assert_eq!(band("plain prose"), None);
    }
}
