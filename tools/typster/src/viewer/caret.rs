//! The selection and the mouse. Only whole lines are selected: the line of
//! the cursor, or the lines selected with `v` (see `lines.rs`). A click puts
//! the cursor on the line clicked, takes a note, or follows a link.

use std::ops::Range;
use std::sync::Arc;

use gpui::{
    ClipboardItem, Context, MouseButton, MouseDownEvent, MouseMoveEvent, MouseUpEvent, Pixels,
    Point, Window,
};

use super::Viewer;
use crate::text::{self, PageText};

/// How far the mouse goes before a press is no longer a click, in pixels.
const DRAG_THRESHOLD: f32 = 4.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Mode {
    Normal,
    /// Whole lines selected from the row `anchor` to the line cursor, on the
    /// cursor's page.
    Line {
        anchor: usize,
    },
}

/// A mouse press on a page, a click unless it moves.
pub struct Drag {
    page: usize,
    /// Where the press was on the page, in points.
    x: f32,
    y: f32,
    start: Point<Pixels>,
    moved: bool,
}
impl Viewer {
    /// The text of every page, once it has all been read.
    pub(super) fn all_texts(&self) -> Option<Vec<Arc<PageText>>> {
        self.texts.iter().cloned().collect()
    }

    /// The text of a page, read now if the background reading has not got
    /// there yet.
    pub(super) fn page_text(&mut self, page: usize) -> Option<Arc<PageText>> {
        if let Some(Some(text)) = self.texts.get(page) {
            return Some(text.clone());
        }
        let snapshot = self.snapshot.as_ref()?;
        let info = self.pages.get(page)?;
        let text = Arc::new(text::extract(snapshot.document.pages().get(page)?));
        self.text_cache.insert(info.hash, text.clone());
        if let Some(slot) = self.texts.get_mut(page) {
            *slot = Some(text.clone());
        }
        Some(text)
    }

    /// The nearest page with text after (or before) `page`.
    pub(super) fn neighbour_text(
        &mut self,
        page: usize,
        forward: bool,
    ) -> Option<(usize, Arc<PageText>)> {
        let pages: Vec<usize> = if forward {
            (page + 1..self.pages.len()).collect()
        } else {
            (0..page).rev().collect()
        };
        pages.into_iter().find_map(|page| {
            let text = self.page_text(page)?;
            (!text.is_empty()).then_some((page, text))
        })
    }

    /// o: moves the cursor to the other end of the selection.
    pub(super) fn swap_ends(&mut self, cx: &mut Context<Self>) {
        let (Mode::Line { anchor }, Some(cursor)) = (&mut self.mode, &mut self.cursor) else {
            return;
        };
        std::mem::swap(&mut cursor.row, anchor);
        self.reveal_line();
        cx.notify();
    }

    /// The selected text: its page and characters.
    pub(super) fn selection(&self) -> Option<(usize, Range<usize>)> {
        match self.mode {
            Mode::Line { anchor } => self.selected_lines(anchor),
            Mode::Normal => None,
        }
    }

    /// y: copies the selected text.
    pub(super) fn yank(&mut self, cx: &mut Context<Self>) {
        let Some((page, range)) = self.selection() else {
            return;
        };
        let Some(text) = self.page_text(page) else {
            return;
        };
        let copied = text.text(range);
        cx.write_to_clipboard(ClipboardItem::new_string(copied.clone()));
        self.mode = Mode::Normal;
        self.show_info(format!("copié : « {} »", shorten(&copied, 60)), cx);
    }

    pub(super) fn on_mouse_down(
        &mut self,
        event: &MouseDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        window.focus(&self.focus_handle, cx);
        if self.snapshot.is_none() {
            return;
        }
        if self.drawing.is_some() {
            self.pen_down(event, cx);
            return;
        }
        let (page, x, y) = self.page_point(event.position);
        self.drag = Some(Drag {
            page,
            x,
            y,
            start: event.position,
            moved: false,
        });
    }

    pub(super) fn on_mouse_move(
        &mut self,
        event: &MouseMoveEvent,
        _: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.drawing.is_some() {
            self.pen_move(event, cx);
            return;
        }
        let Some(drag) = &mut self.drag else {
            return;
        };
        if event.pressed_button != Some(MouseButton::Left) {
            self.drag = None;
            return;
        }
        let offset = event.position - drag.start;
        if f32::from(offset.x).hypot(f32::from(offset.y)) >= DRAG_THRESHOLD {
            drag.moved = true;
        }
    }

    pub(super) fn on_mouse_up(&mut self, _: &MouseUpEvent, _: &mut Window, cx: &mut Context<Self>) {
        if self.drawing.is_some() {
            self.pen_up(cx);
            return;
        }
        let Some(drag) = self.drag.take() else {
            return;
        };
        if drag.moved {
            return;
        }
        // A click puts the line cursor there and lets go of the selection;
        // on a note, it takes it, the cursor on its first line; on a link,
        // follows it.
        self.mode = Mode::Normal;
        match self.note_at(drag.page, drag.x, drag.y) {
            Some(id) => self.select_note(id, cx),
            None => {
                self.put_cursor_on(drag.page, drag.y);
                self.selected_note = None;
                self.follow_link(drag.page, drag.x, drag.y, cx);
            }
        }
        cx.notify();
    }
}

/// At most `length` characters of `text`, with an ellipsis if cut.
pub(super) fn shorten(text: &str, length: usize) -> String {
    if text.chars().count() <= length {
        text.to_string()
    } else {
        let cut: String = text.chars().take(length.saturating_sub(1)).collect();
        format!("{}…", cut.trim_end())
    }
}
