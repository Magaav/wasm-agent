//! WASI Component Model adapter. No PTY, filesystem, shell or native node.
//! Each surface instantiates its own component. The caller advances the clock.
use std::cell::RefCell;
use wa_term::{opening::Opening, terminal_editor::Editor, transcript::Transcript};

wit_bindgen::generate!({ path: "../../wit/term-view", world: "renderer" });
use exports::wa::term_view::display::{Frame, Guest, Refusal, Viewport};

thread_local! {
    static OPENING: RefCell<Option<Opening>> = const { RefCell::new(None) };
}

struct Renderer;

fn screen(size: Viewport) -> Result<Editor, Refusal> {
    if !(34..=240).contains(&size.columns) || !(14..=100).contains(&size.rows) {
        return Err(Refusal::Size);
    }
    let mut editor = Editor::default();
    editor.width = usize::from(size.columns);
    editor.height = usize::from(size.rows);
    editor.row = editor.height - 1;
    Ok(editor)
}

// The host supplies data, never arbitrary VT operations. In particular an OSC
// clipboard sequence, a cursor move, or even a partial CSI must not get through.
fn check(text: &str, limit: usize, multiline: bool, styled: bool) -> Result<(), Refusal> {
    if text.len() > limit {
        return Err(Refusal::Text);
    }
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        if c == '\x1b' && styled && chars.next() == Some('[') {
            let mut len = 0;
            loop {
                match chars.next() {
                    Some('m') => break,
                    Some('0'..='9' | ';') if len < 48 => len += 1,
                    _ => return Err(Refusal::Text),
                }
            }
        } else if c.is_control() && !(multiline && c == '\n') {
            return Err(Refusal::Text);
        }
    }
    Ok(())
}

impl Guest for Renderer {
    fn begin(size: Viewport, seed: u64, header: Vec<String>) -> Result<u32, Refusal> {
        let editor = screen(size)?;
        if header.len() > 16 {
            return Err(Refusal::Text);
        }
        for line in &header {
            check(line, 512, false, true)?;
        }
        let mut opening = Opening::new(editor.width, editor.height, seed);
        opening.region_bottom(editor.out_bottom().saturating_sub(1));
        opening.header(&header);
        let planned = opening.planned_ms() as u32;
        OPENING.with(|slot| slot.replace(Some(opening)));
        Ok(planned)
    }

    fn step(size: Viewport) -> Result<Option<Frame>, Refusal> {
        let editor = screen(size)?;
        OPENING.with(|slot| {
            let mut active = slot.borrow_mut();
            let opening = active.as_mut().ok_or(Refusal::NoOpening)?;
            if opening.width() != editor.width || opening.height() != editor.height {
                opening.resize(editor.width, editor.height);
                opening.region_bottom(editor.out_bottom().saturating_sub(1));
            }
            match opening.step() {
                Some(vt) => Ok(Some(Frame {
                    vt,
                    hold_ms: opening.delay() as u32,
                })),
                None => {
                    *active = None;
                    Ok(None)
                }
            }
        })
    }

    fn cancel() {
        OPENING.with(|slot| slot.replace(None));
    }

    fn paint(
        size: Viewport,
        transcript: String,
        draft: String,
        footer: String,
    ) -> Result<String, Refusal> {
        let mut editor = screen(size)?;
        check(&transcript, 32768, true, true)?;
        check(&draft, 4096, true, false)?;
        check(&footer, 512, false, false)?;
        editor.footer = footer;
        editor.insert_text(&draft);
        let mut chat = Transcript::default();
        chat.write(&transcript);
        let mut frame = chat.render(editor.width, editor.out_bottom());
        frame.push_str(&editor.render());
        Ok(frame)
    }
}

export!(Renderer);
