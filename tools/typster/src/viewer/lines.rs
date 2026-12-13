//! The line cursor and the margin beside the text.
//!
//! A dot in the margin, with its line lightly highlighted, is always on a
//! line in view: when scrolling takes it off the window, it comes back on the
//! line in the middle. `ctrl-j` `ctrl-k` move it by line and `}` `{` by
//! paragraph, across pages; a click puts it on the line clicked. `J` `K`
//! move it by line selecting the lines from where it was. Enter (or `c`)
//! comments the line or the selection, `C` the whole paragraph.

use std::collections::HashSet;
use std::ops::Range;
use std::time::Instant;

use gpui::{Bounds, Context, Rgba, Window, point, size};

use super::Viewer;
use super::caret::Mode;
use crate::document::{Rect, union};
use crate::layout::Layout;
use crate::text::Row;
use crate::theme;

/// A rounded shape painted over the pages: where, its colour, the radius
/// of its corners, in pixels.
pub(super) type Mark = (Bounds<f32>, Rgba, f32);

/// Seconds the dot takes to glide from one line to the next.
const GLIDE: f32 = 0.12;
/// The margin column from the text, in points of the page, and on screen.
const GUTTER: f32 = 15.0;
const GUTTER_MIN: f32 = 12.0;
const GUTTER_MAX: f32 = 26.0;
/// How strongly the line of the cursor, or the lines selected, are tinted.
const LINE_TINT: f32 = 0.08;

/// The line cursor: a row of a page, see [`Row`].
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Cursor {
    pub page: usize,
    pub row: usize,
}

/// Where the dot was when it started moving: the page, the left edge of its
/// column and the middle of its line, in points.
pub(super) struct Glide {
    page: usize,
    left: f32,
    y: f32,
    started: Instant,
    /// The line the selection started from, when moving with shift-j or
    /// shift-k: back on it, the selection shrinks with the dot.
    anchor: Option<usize>,
}

/// `bounds` with its bottom edge, or else its top edge, moved by `shift`.
fn stretch(bounds: Bounds<f32>, bottom: bool, shift: f32) -> Bounds<f32> {
    let mut top = bounds.origin.y;
    let mut end = top + bounds.size.height;
    if bottom {
        end += shift;
    } else {
        top += shift;
    }
    Bounds::new(
        point(bounds.origin.x, top.min(end)),
        size(bounds.size.width, (end - top).abs()),
    )
}

/// The row nearest to height `y`.
fn row_at(rows: &[Row], y: f32) -> usize {
    let distance = |row: &Row| (row.rect.y - y).max(y - row.rect.bottom()).max(0.0);
    (0..rows.len())
        .min_by(|a, b| distance(&rows[*a]).total_cmp(&distance(&rows[*b])))
        .unwrap_or(0)
}

/// The left edge of the column holding `rect`: the leftmost row beside it.
fn column_left(rows: &[Row], rect: &Rect) -> f32 {
    rows.iter()
        .map(|row| row.rect)
        .filter(|row| row.x < rect.right() && row.right() > rect.x)
        .map(|row| row.x)
        .fold(rect.x, f32::min)
}

/// The first row of the paragraph holding row `index`.
fn paragraph_start(rows: &[Row], index: usize) -> usize {
    (0..=index)
        .rev()
        .find(|row| rows[*row].starts_paragraph)
        .unwrap_or(0)
}

/// The last row of the paragraph holding row `index`.
fn paragraph_end(rows: &[Row], index: usize) -> usize {
    (index + 1..rows.len())
        .find(|row| rows[*row].starts_paragraph)
        .map_or(rows.len() - 1, |next| next - 1)
}

/// The diameter on screen of a dot beside a line `height` points high: the
/// cursor's and the comments' alike.
pub(super) fn dot_diameter(height: f32, zoom: f32) -> f32 {
    ((height + 3.0) * zoom * 0.5).clamp(8.0, 14.0)
}

/// Eases a fraction of an animation in to its end.
fn ease_out(t: f32) -> f32 {
    1.0 - (1.0 - t.clamp(0.0, 1.0)).powi(3)
}

impl Viewer {
    /// The rows of the cursor's page, and the cursor's row among them.
    fn cursor_rows(&self) -> Option<(Cursor, Vec<Row>)> {
        let cursor = self.cursor?;
        let rows = self.texts.get(cursor.page)?.as_ref()?.rows();
        let row = cursor.row.min(rows.len().checked_sub(1)?);
        Some((Cursor { row, ..cursor }, rows))
    }

    /// The line a note starts on: its page, and its row there.
    fn note_line(&self, id: u32) -> Option<(usize, usize)> {
        let (page, rects) = self.places.get(&id)?.parts.first()?;
        let first = rects.first()?;
        let rows = self.texts.get(*page)?.as_ref()?.rows();
        (!rows.is_empty()).then(|| (*page, row_at(&rows, first.y + first.height / 2.0)))
    }

    /// The cursor on the first line of a note, which is taken: Enter then
    /// changes its comment, x deletes it. Whether the note has a line.
    pub(super) fn go_to_note(&mut self, id: u32, cx: &mut Context<Self>) -> bool {
        let Some((page, row)) = self.note_line(id) else {
            return false;
        };
        self.mode = Mode::Normal;
        self.go_to_row(page, row, cx);
        self.selected_note = Some(id);
        true
    }

    /// alt-j and alt-k (or ] and [): the cursor on the next or previous line
    /// with a note, across pages, and the first note of that line taken.
    pub(super) fn step_note(&mut self, down: bool, cx: &mut Context<Self>) {
        let Some((Cursor { page, row }, _)) = self.cursor_rows() else {
            return;
        };
        let mut lines: Vec<((usize, usize), u32)> = self
            .places
            .keys()
            .filter_map(|id| Some((self.note_line(*id)?, *id)))
            .collect();
        lines.sort_unstable();
        let here = (page, row);
        let target = if down {
            lines.iter().find(|(line, _)| *line > here)
        } else {
            lines.iter().rev().find(|(line, _)| *line < here)
        };
        let Some((target, _)) = target.copied() else {
            return;
        };
        if let Some((_, id)) = lines.iter().find(|(line, _)| *line == target) {
            self.go_to_note(*id, cx);
        }
    }

    /// The notes beside the line of the cursor, or the lines selected: those
    /// whose mark in the margin, from their first line to their last, goes
    /// past them. Lines in between that the passage leaves out, such as text
    /// a template adds, count too.
    pub(super) fn notes_at_cursor(&self) -> HashSet<u32> {
        let Some((Cursor { page, row }, rows)) = self.cursor_rows() else {
            return HashSet::new();
        };
        let anchor = self.line_anchor().unwrap_or(row).min(rows.len() - 1);
        let lines = union((row.min(anchor)..=row.max(anchor)).map(|index| rows[index].rect));
        // Lines touch where tall letters stick out: some overlap is needed.
        let on_lines = |rect: &Rect| {
            let overlap = rect.bottom().min(lines.bottom()) - rect.y.max(lines.y);
            overlap > 0.3 * rect.height.min(lines.height)
                && rect.x < lines.right()
                && rect.right() > lines.x
        };
        self.places
            .iter()
            .filter(|(_, place)| {
                place.parts.iter().any(|(other, rects)| {
                    *other == page && !rects.is_empty() && on_lines(&union(rects.iter().copied()))
                })
            })
            .map(|(id, _)| *id)
            .collect()
    }

    /// The anchor of the lines selected, if lines are.
    fn line_anchor(&self) -> Option<usize> {
        match self.mode {
            Mode::Line { anchor } => Some(anchor),
            _ => None,
        }
    }

    /// shift-j and shift-k: the next or previous line, selecting the lines
    /// from the one the cursor started on, within its page. Back on that
    /// line, nothing is selected any more.
    pub(super) fn select_line(&mut self, down: bool, cx: &mut Context<Self>) {
        let Some((Cursor { page, row }, rows)) = self.cursor_rows() else {
            return;
        };
        let anchor = self.line_anchor().unwrap_or(row).min(rows.len() - 1);
        let target = if down {
            (row + 1 < rows.len()).then_some(row + 1)
        } else {
            row.checked_sub(1)
        };
        let Some(target) = target else {
            return;
        };
        self.mode = if target == anchor {
            Mode::Normal
        } else {
            Mode::Line { anchor }
        };
        self.go_to_row(page, target, cx);
        if let Some(glide) = &mut self.glide {
            glide.anchor = Some(anchor);
        }
    }

    /// ctrl-j and ctrl-k: the next or previous line, on the next or previous
    /// page at the edge of one. The lines selected are let go.
    pub(super) fn move_line(&mut self, down: bool, cx: &mut Context<Self>) {
        let Some((Cursor { page, row }, rows)) = self.cursor_rows() else {
            return;
        };
        self.mode = Mode::Normal;
        let target = if down {
            (row + 1 < rows.len()).then_some((page, row + 1))
        } else {
            row.checked_sub(1).map(|row| (page, row))
        };
        let target = match target {
            Some(target) => Some(target),
            None => self
                .neighbour_text(page, down)
                .map(|(next, text)| (next, if down { 0 } else { text.rows().len() - 1 })),
        };
        if let Some((page, row)) = target {
            self.go_to_row(page, row, cx);
        }
    }

    /// } and {: the start of the next paragraph, or of this one and then the
    /// one before. While selecting, the end of the paragraph, or its start.
    pub(super) fn move_paragraph(&mut self, down: bool, cx: &mut Context<Self>) {
        let Some((Cursor { page, row }, rows)) = self.cursor_rows() else {
            return;
        };
        let selecting = self.line_anchor().is_some();
        let last = rows.len() - 1;
        let target = match (down, selecting) {
            (true, true) => {
                let end = paragraph_end(&rows, row);
                Some(if end == row {
                    paragraph_end(&rows, (row + 1).min(last))
                } else {
                    end
                })
            }
            (false, true) => {
                let start = paragraph_start(&rows, row);
                Some(if start == row {
                    paragraph_start(&rows, row.saturating_sub(1))
                } else {
                    start
                })
            }
            (true, false) => (row + 1..rows.len()).find(|row| rows[*row].starts_paragraph),
            (false, false) => {
                let start = paragraph_start(&rows, row);
                if start < row {
                    Some(start)
                } else {
                    row.checked_sub(1).map(|row| paragraph_start(&rows, row))
                }
            }
        };
        let target = match target {
            Some(row) => Some((page, row)),
            None if selecting => None,
            None => self.neighbour_text(page, down).map(|(next, text)| {
                let rows = text.rows();
                let row = if down {
                    0
                } else {
                    paragraph_start(&rows, rows.len() - 1)
                };
                (next, row)
            }),
        };
        if let Some((page, row)) = target {
            self.go_to_row(page, row, cx);
        }
    }

    fn go_to_row(&mut self, page: usize, row: usize, cx: &mut Context<Self>) {
        // The keys act on the cursor's line again, not on a note taken.
        self.selected_note = None;
        self.glide = self.cursor_spot().map(|(page, left, y)| Glide {
            page,
            left,
            y,
            started: Instant::now(),
            anchor: None,
        });
        self.cursor = Some(Cursor { page, row });
        self.reveal_line();
        cx.notify();
    }

    /// A click on a page: the cursor goes to the line under it.
    pub(super) fn put_cursor_on(&mut self, page: usize, y: f32) {
        if let Some(text) = self.page_text(page).filter(|text| !text.is_empty()) {
            self.glide = None;
            self.cursor = Some(Cursor {
                page,
                row: row_at(&text.rows(), y),
            });
        }
    }

    /// The characters of the line under the cursor, or of its paragraph.
    pub(super) fn cursor_chars(&self, paragraph: bool) -> Option<(usize, Range<usize>)> {
        let (Cursor { page, row }, rows) = self.cursor_rows()?;
        let text = self.texts.get(page)?.as_ref()?;
        let (first, last) = if paragraph {
            (paragraph_start(&rows, row), paragraph_end(&rows, row))
        } else {
            (row, row)
        };
        Some((
            page,
            text.row_chars(&rows[first]).start..text.row_chars(&rows[last]).end,
        ))
    }

    /// The characters of the lines selected from the anchor to the cursor.
    pub(super) fn selected_lines(&self, anchor: usize) -> Option<(usize, Range<usize>)> {
        let (Cursor { page, row }, rows) = self.cursor_rows()?;
        let text = self.texts.get(page)?.as_ref()?;
        let anchor = anchor.min(rows.len() - 1);
        let (first, last) = (row.min(anchor), row.max(anchor));
        Some((
            page,
            text.row_chars(&rows[first]).start..text.row_chars(&rows[last]).end,
        ))
    }

    /// The cursor's page, the left edge of its column and the middle of its
    /// line, in points.
    pub(super) fn cursor_spot(&self) -> Option<(usize, f32, f32)> {
        let (Cursor { page, row }, rows) = self.cursor_rows()?;
        let rect = rows[row].rect;
        Some((page, column_left(&rows, &rect), rect.y + rect.height / 2.0))
    }

    /// Puts the cursor back on the line at height `y` of `page`, whose text
    /// changed.
    pub(super) fn put_cursor_at(&mut self, page: usize, y: f32) {
        self.cursor = self
            .page_text(page)
            .filter(|text| !text.is_empty())
            .map(|text| Cursor {
                page,
                row: row_at(&text.rows(), y),
            });
    }

    /// Scrolls just enough to show the cursor.
    pub(super) fn reveal_line(&mut self) {
        let spot = self
            .cursor_rows()
            .map(|(cursor, rows)| (cursor.page, rows[cursor.row].rect));
        if let Some((page, rect)) = spot {
            let layout = self.layout();
            self.reveal(page, &rect, &layout);
        }
    }

    /// Keeps the cursor on a line in view: once scrolling takes it off the
    /// window, it comes back on the line in the middle, the nearest to
    /// anything to reach from there. Selected lines stay where they are.
    pub(super) fn keep_cursor_in_view(&mut self) {
        if matches!(self.mode, Mode::Line { .. }) {
            return;
        }
        let layout = self.layout();
        if layout.page_count() == 0 {
            return;
        }
        let (top, bottom) = (self.target.y, self.target.y + self.viewport.1);
        let height = |page: usize, rect: &Rect| {
            let y = layout.top(page) + rect.y * layout.zoom;
            (y, y + rect.height * layout.zoom)
        };
        if let Some((cursor, rows)) = self.cursor_rows() {
            let (y, end) = height(cursor.page, &rows[cursor.row].rect);
            if y >= top && end <= bottom {
                return;
            }
        }
        let middle = (top + bottom) / 2.0;
        let (first, _) = layout.locate(top);
        let (last, _) = layout.locate(bottom);
        let mut in_view = Vec::new();
        for page in first..=last.min(layout.page_count() - 1) {
            let Some(text) = self.page_text(page) else {
                continue;
            };
            for (row, line) in text.rows().iter().enumerate() {
                let (y, end) = height(page, &line.rect);
                if y >= top && end <= bottom {
                    in_view.push((Cursor { page, row }, ((y + end) / 2.0 - middle).abs()));
                }
            }
        }
        let chosen = in_view
            .into_iter()
            .min_by(|a, b| a.1.total_cmp(&b.1))
            .map(|(cursor, _)| cursor);
        if let Some(chosen) = chosen {
            self.cursor = Some(chosen);
            self.glide = None;
        }
    }

    /// The middle of the margin of a column of `page`, beside `rect`, on
    /// screen.
    fn gutter(&self, layout: &Layout, page: usize, left: f32, rect: &Rect) -> f32 {
        let edge = self.screen_rect(layout, page, &Rect { x: left, ..*rect }, 0.0);
        edge.origin.x - (GUTTER * layout.zoom).clamp(GUTTER_MIN, GUTTER_MAX)
    }

    /// The rounded shapes over the pages: the marks of the notes, the
    /// selected lines and the line cursor.
    pub(super) fn marks(
        &self,
        layout: &Layout,
        visible: &Range<usize>,
        window: &mut Window,
    ) -> Vec<Mark> {
        let mut marks = Vec::new();
        self.note_mark_shapes(layout, visible, &mut marks);
        self.cursor_marks(layout, visible, window, &mut marks);
        marks
    }

    /// The highlight of the cursor's line, or of the selected lines with a
    /// bar beside them, and the dot of the cursor.
    fn cursor_marks(
        &self,
        layout: &Layout,
        visible: &Range<usize>,
        window: &mut Window,
        marks: &mut Vec<Mark>,
    ) {
        let Some((Cursor { page, row }, rows)) = self.cursor_rows() else {
            return;
        };
        if !visible.contains(&page) {
            return;
        }
        let current = &rows[row];
        let left = column_left(&rows, &current.rect);
        let middle = self.gutter(layout, page, left, &current.rect);
        let line = self.screen_rect(layout, page, &current.rect, 1.5);

        // The dot, gliding from where it was.
        let to = (middle, line.origin.y + line.size.height / 2.0);
        let (t, (x, y)) = match &self.glide {
            Some(glide)
                if glide.page < layout.page_count()
                    && glide.started.elapsed().as_secs_f32() < GLIDE =>
            {
                window.request_animation_frame();
                let from_rect = Rect {
                    x: glide.left,
                    y: glide.y,
                    width: 1.0,
                    height: 0.0,
                };
                let from_x = self.gutter(layout, glide.page, glide.left, &from_rect);
                let from_y = self
                    .screen_rect(layout, glide.page, &from_rect, 0.0)
                    .origin
                    .y;
                let t = ease_out(glide.started.elapsed().as_secs_f32() / GLIDE);
                (
                    t,
                    (from_x + (to.0 - from_x) * t, from_y + (to.1 - from_y) * t),
                )
            }
            _ => (1.0, to),
        };
        // How far the dot still is from its line: the highlight goes with
        // it, its end on the cursor's side for selected lines.
        let shift = y - to.1;

        let diameter = dot_diameter(current.rect.height, layout.zoom);

        // The lines selected; or, the cursor just back on the line the
        // selection started from, the selection shrinking to it.
        let selection = match self.line_anchor() {
            Some(anchor) => Some(anchor.min(rows.len() - 1)),
            None => self
                .glide
                .as_ref()
                .filter(|glide| t < 1.0 && glide.page == page && glide.anchor == Some(row))
                .map(|_| row),
        };
        match selection {
            Some(anchor) => {
                let selected = row.min(anchor)..=row.max(anchor);
                let below = row > anchor || (row == anchor && shift > 0.0);
                // One band over the lines, as over the line of the cursor:
                // bands of each line would overlap into darker stripes.
                let lines = union(selected.clone().map(|index| rows[index].rect));
                let band = self.screen_rect(layout, page, &lines, 1.5);
                marks.push((
                    stretch(band, below, shift),
                    theme::sapphire().opacity(LINE_TINT),
                    3.0,
                ));
                // The dot drawn out from the line the selection started
                // from to where the dot is: a bar as wide as it, which
                // grows out of it and shrinks back into it, of its colour,
                // so that the dot does not show in it.
                let from = self.screen_rect(layout, page, &rows[anchor].rect, 1.5);
                let from = from.origin.y + from.size.height / 2.0;
                let (high, low) = (from.min(y), from.max(y));
                marks.push((
                    Bounds::new(
                        point(middle - diameter / 2.0, high - diameter / 2.0),
                        size(diameter, low - high + diameter),
                    ),
                    theme::sapphire(),
                    diameter / 2.0,
                ));
            }
            None => {
                let band = Bounds::new(point(line.origin.x, line.origin.y + shift), line.size);
                marks.push((band, theme::sapphire().opacity(LINE_TINT), 3.0));
            }
        }

        marks.push((
            Bounds::new(
                point(x - diameter / 2.0, y - diameter / 2.0),
                size(diameter, diameter),
            ),
            theme::sapphire(),
            diameter / 2.0,
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_end_of_a_selection_on_the_cursor_side_goes_with_the_dot() {
        let lines = Bounds::new(point(0.0, 100.0), size(50.0, 60.0));
        // Selecting down, the dot still 20 above its line: the bottom
        // edge is too.
        let band = stretch(lines, true, -20.0);
        assert_eq!((band.origin.y, band.size.height), (100.0, 40.0));
        // Selecting up, the dot still 20 below.
        let band = stretch(lines, false, 20.0);
        assert_eq!((band.origin.y, band.size.height), (120.0, 40.0));
        // Back on the first line from below, the band still reaches down.
        let band = stretch(lines, true, 30.0);
        assert_eq!((band.origin.y, band.size.height), (100.0, 90.0));
    }
}
