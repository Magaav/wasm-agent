//! One screen-cell map for panels and slash completions. Only painted rows enter a selection:
//! never the option's click payload, the field's raw value, or a scrollbar glyph.
use super::{Hit, RESET};
use crate::scroll::bar::{fit, Bar};
use crate::selection::{self, Mouse};

type Cell = (usize, usize);
pub(super) type Row = (String, Option<Hit>);

pub(super) struct Plan {
    pub top: usize, // 1-based first text row, excluding dividers
    pub width: usize,
    pub rows: Vec<Row>,
    pub cursor: Option<Cell>,
    pub offset: usize, // pinned rows above the scrollable body
    pub bar: Bar,
}

impl Plan {
    pub fn contains(&self, row: usize) -> bool {
        (self.top..self.top + self.rows.len()).contains(&row)
    }

    fn on_bar(&self, row: usize, col: usize) -> bool {
        let top = self.top + self.offset;
        self.bar.scrolling() && col == self.width && (top..top + self.bar.track).contains(&row)
    }

    pub fn paint(&self, frame: &mut String, state: &Menu) {
        let bar = Bar { active: state.grab.is_some() || state.hover, ..self.bar };
        let mut cells = if bar.scrolling() { bar.cells() } else { Vec::new() }.into_iter();
        for (i, (line, _)) in self.rows.iter().enumerate() {
            let row = self.top + i;
            frame.push_str(&format!("\x1b[{row};1H\x1b[2K"));
            let highlight = state.selection.as_ref().and_then(|s| s.highlight(row));
            let line = highlight.as_deref().unwrap_or(line);
            if self.on_bar(row, self.width) {
                let (glyph, colour) = cells.next().unwrap();
                frame.push_str(&format!("{}{RESET}{colour}{glyph}{RESET}", fit(line, self.width - 1)));
            } else {
                frame.push_str(line);
            }
        }
    }
}

struct Selection {
    top: usize,
    width: usize,
    rows: Vec<String>,
    anchor: Cell,
    head: Cell,
    dragging: bool,
    moved: bool,
}

impl Selection {
    fn text(&self) -> Option<String> {
        if self.anchor == self.head { return None; }
        let text = selection::text(&self.rows, self.anchor, self.head, self.width);
        (!text.is_empty()).then_some(text)
    }

    fn highlight(&self, row: usize) -> Option<String> {
        if self.anchor == self.head { return None; }
        let local = row.checked_sub(self.top)?;
        selection::highlight(self.rows.get(local)?, local + 1, self.anchor, self.head, self.width)
    }
}

#[derive(Default)]
pub(super) struct Menu {
    pub first: Option<usize>,
    selection: Option<Selection>,
    grab: Option<usize>,
    hover: bool,
}

pub(crate) enum Response { Ignored, Handled, Click(usize), Scroll(usize), Copy(String) }

impl Menu {
    pub fn clear_pointer(&mut self) {
        self.selection = None;
        self.grab = None;
        self.hover = false;
    }

    pub fn take_copy(&mut self, byte: u8) -> Option<String> {
        let selected = self.selection.take()?;
        if crate::keymap::console_byte(byte) == Some(crate::keymap::HostAct::CopySelection) {
            return selected.text();
        }
        None
    }

    pub fn mouse(&mut self, event: Mouse, plan: &Plan) -> Response {
        use Response::*;
        let bar = plan.bar;
        let track_row = |row: usize| row.saturating_sub(plan.top + plan.offset).min(bar.track.saturating_sub(1));
        match event {
            Mouse::WheelUp(row, _) | Mouse::WheelDown(row, _) if plan.contains(row) => {
                self.clear_pointer();
                let down = matches!(event, Mouse::WheelDown(..));
                Scroll(if down { (bar.first + 1).min(bar.total.saturating_sub(bar.track)) }
                       else { bar.first.saturating_sub(1) })
            }
            Mouse::Motion(row, col) => {
                self.hover = plan.on_bar(row, col);
                if plan.contains(row) { Handled } else { Ignored }
            }
            Mouse::Press(row, col) => {
                self.clear_pointer();
                if !plan.contains(row) { return Ignored; }
                if plan.on_bar(row, col) {
                    let at = track_row(row);
                    let grab = bar.grab(at);
                    self.grab = Some(grab);
                    return Scroll(bar.first_at(at, grab));
                }
                let at = (row - plan.top + 1, col);
                let rows = plan.rows.iter().enumerate().map(|(i, (line, _))| {
                    let cols = plan.width - usize::from(plan.on_bar(plan.top + i, plan.width));
                    // Use the same hard cell boundary as paint (no synthetic ellipsis).
                    selection::plain(&fit(line, cols))
                }).collect();
                self.selection = Some(Selection { top: plan.top, width: plan.width, rows, anchor: at, head: at, dragging: true, moved: false });
                Handled
            }
            Mouse::Drag(row, col) | Mouse::Release(row, col) => {
                let release = matches!(event, Mouse::Release(..));
                if let Some(grab) = self.grab {
                    if release { self.grab = None; }
                    return Scroll(bar.first_at(track_row(row), grab));
                }
                let Some(s) = self.selection.as_mut().filter(|s| s.dragging) else { return Ignored; };
                s.head = ((row.saturating_sub(s.top) + 1).min(s.rows.len()), col.min(s.width));
                s.moved |= s.head != s.anchor;
                if !release { return Handled; }
                s.dragging = false;
                if !s.moved {
                    self.selection = None;
                    return Click(row);
                }
                s.text().map_or(Handled, Copy)
            }
            _ => Ignored,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::super::{Action, Command, Editor, Panel};
    use crate::scroll::bar::{THUMB, TRACK};
    use serde_json::json;

    #[test]
    fn status_scrolls_to_both_ends_and_preserves_position_on_refresh() {
        let lines: Vec<_> = (0..30).map(|n| format!("line-{n:02}")).collect();
        let spec = json!({"title":"Status", "lines":lines, "refresh":true});
        let mut p = Panel::from_spec(&spec, 52, 14);
        let frame = p.frame();
        assert!(frame.contains("line-00") && !frame.contains("line-06"));
        assert_eq!(frame.matches([TRACK, THUMB]).count(), 6);
        let top = p.plan().top + p.plan().offset;
        p.mouse(Mouse::WheelDown(top, 7));
        assert!(p.frame().contains("line-06") && !p.frame().contains("line-00"));
        let mut refreshed = Panel::from_spec(&spec, 52, 14);
        refreshed.refresh(Some(p), &spec);
        let mut p = refreshed;
        assert_eq!(p.plan().bar.first, 1);
        for &b in b"\x1b[6~" { p.feed(b); }
        assert_eq!(p.plan().bar.first, 3);
        p.mouse(Mouse::Press(top, 52));
        p.mouse(Mouse::Drag(top + 5, 20));
        p.mouse(Mouse::Release(top + 5, 20));
        let frame = p.frame();
        assert!(frame.contains("line-29") && frame.contains("Status") && frame.contains("go back"));
        assert!(p.result.is_none() && !frame.contains("\x1b[7m"));
        p.mouse(Mouse::WheelUp(top, 7));
        assert!(!p.frame().contains("line-29"));
        for &b in b"\x1b[A\x1b[5~" { p.feed(b); }
        assert_eq!(p.plan().bar.first, 20);
        p.resize(52, 50);
        assert!(!p.frame().contains(THUMB) && p.frame().contains("line-00") && p.frame().contains("line-29"));
    }

    #[test]
    fn reverse_drag_uses_painted_cells_and_never_copies_the_track_or_a_secret() {
        let spec = json!({"lines":["\u{1b}[1m甲 red\u{1b}[0m", "next", "a", "b", "c", "d"],
                          "input":"secret", "value":"do-not-copy"});
        let mut p = Panel::from_spec(&spec, 36, 14);
        let top = p.plan().top + p.plan().offset;
        p.mouse(Mouse::Press(top + 1, 4));
        p.mouse(Mouse::Drag(top, 4));
        assert!(p.frame().contains("\x1b[7mred"));
        assert!(matches!(p.mouse(Mouse::Release(top, 4)), Response::Copy(s) if s == "red\nnext"));
        p.mouse(Mouse::WheelDown(top, 1));
        let (field, _) = p.plan().cursor.unwrap();
        p.mouse(Mouse::Press(field, 1));
        let Response::Copy(text) = p.mouse(Mouse::Release(field, 36)) else { panic!("no field selection"); };
        assert!(text.contains('•') && !text.contains("do-not-copy"));
        assert!(!p.frame().contains("do-not-copy"));
    }

    #[test]
    fn grouped_options_scroll_as_rows_and_click_maps_to_the_visible_option() {
        let options: Vec<_> = (1..=20).map(|i| json!({"heading":"group", "label":format!("opt{i}"), "copy":"id"})).collect();
        let mut p = Panel::from_spec(&json!({"options":options}), 40, 16);
        let plan = p.plan();
        let last = plan.top + plan.offset + plan.bar.track - 1;
        p.mouse(Mouse::Press(last, 40));
        p.mouse(Mouse::Release(last, 40));
        assert_eq!(p.option_at(last), Some(19));
        assert!(p.frame().contains("opt20"));
        p.mouse(Mouse::Press(last, 7));
        assert!(p.result.is_none());
        assert!(matches!(p.mouse(Mouse::Release(last, 11)), Response::Copy(s) if s == "opt20"));
        assert!(p.result.is_none());
        p.mouse(Mouse::Press(last, 7));
        p.mouse(Mouse::Drag(last, 9));
        p.mouse(Mouse::Release(last, 7));
        assert!(p.result.is_none(), "dragging back to the start is not a click");
        p.mouse(Mouse::Press(last, 7));
        p.mouse(Mouse::Release(last, 7));
        assert_eq!(p.result.unwrap(), json!({"action":"key","key":"copy","index":20,"via":"click"}));
    }

    #[test]
    fn enter_reveals_the_choice_before_accepting_it_after_scrolling_into_the_preamble() {
        let lines: Vec<_> = (0..24).map(|n| format!("instruction {n}")).collect();
        let mut p = Panel::from_spec(&json!({"lines":lines,"options":[{"label":"Apply"}]}), 40, 14);
        assert!(p.frame().contains("Apply"));
        for &b in b"\x1b[5~" { p.feed(b); }
        assert!(!p.frame().contains("Apply"));
        p.feed(b'\r');
        assert!(p.result.is_none() && p.frame().contains("Apply"));
        p.feed(b'\r');
        assert_eq!(p.result.unwrap()["index"], 1);
    }

    #[test]
    fn slash_list_scroll_and_copy_stay_out_of_the_draft_and_chat() {
        let mut e = Editor { row: 29, width: 48, height: 3, ..Default::default() };
        e.commands = (0..20).map(|i| Command { name: format!("/cmd{i:02}"), ..Default::default() }).collect();
        e.feed(b'/');
        let top = e.status_row() + 1;
        assert!(e.render().contains(THUMB));
        assert!(matches!(e.menu_mouse(Mouse::WheelDown(1, 1)), Response::Ignored));
        e.menu_mouse(Mouse::WheelDown(top, 1));
        assert!(e.render().contains("/cmd08") && !e.render().contains("/cmd00"));
        e.menu_mouse(Mouse::Press(top, 1));
        assert!(matches!(e.menu_mouse(Mouse::Release(top, 6)), Response::Copy(s) if s == "/cmd01"));
        assert_eq!(e.text(), "/");
        assert_eq!(e.feed(3), Action::Copy("/cmd01".into()));
        assert_eq!(e.feed(b'\r'), Action::Submit("/cmd01".into()));
    }
}
