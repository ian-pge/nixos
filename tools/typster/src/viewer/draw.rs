//! Drawing with the mouse: `p` takes the pen and each drag draws a stroke.
//! The drawing is kept as a note hung on what it was drawn on (the words
//! under it, or else the figure, image or equation, or else the nearest
//! line), with a picture of it for the agent, and moves with that when the
//! document changes.
//!
//! While drawing, `u` takes the last stroke back, `a` keeps the drawing and
//! asks for a comment, and Enter, Escape or `p` keep it.

use std::ops::Range;
use std::path::PathBuf;

use gpui::{
    Bounds, Context, LineCap, LineJoin, MouseButton, MouseDownEvent, MouseMoveEvent, PathBuilder,
    PathStyle, Pixels, Point, Rgba, StrokeOptions, Window, fill, point, px, rgb, size,
};

use super::Viewer;
use super::annotate::Anchoring;
use super::caret::Mode;
use crate::document::Rect;
use crate::layout::Layout;
use crate::notes::{self, Kind, Stroke};
use crate::sketch;
use crate::text::PageText;

/// Width of the pen, in points.
const PEN_WIDTH: f32 = 2.0;
/// A red that stands out on white pages.
const PEN_COLOR: &str = "#d20f39";
/// Smallest move recorded, in pixels.
const MIN_STEP: f32 = 1.5;
/// How far a stroke may stray from what was drawn once it is simplified,
/// in pixels: the steps of the pointer from pixel to pixel go.
const TOLERANCE: f32 = 0.8;

/// A drawing being made, on one page.
#[derive(Default)]
pub(super) struct Drawing {
    /// The page, from 0, once a stroke is drawn.
    page: Option<usize>,
    /// In points from the page's top-left corner.
    strokes: Vec<Vec<[f32; 2]>>,
    /// The button is down: moves add to the last stroke.
    pen_down: bool,
}

/// A line painted over the pages, in canvas coordinates.
pub(super) struct Ink {
    points: Vec<Point<f32>>,
    /// In pixels.
    width: f32,
    color: Rgba,
}

impl Viewer {
    /// `p`: takes the pen, or puts it down and keeps the drawing.
    pub(super) fn toggle_drawing(&mut self, cx: &mut Context<Self>) {
        if self.drawing.is_some() {
            self.finish_drawing(cx);
            return;
        }
        if self.snapshot.is_none() {
            return;
        }
        self.mode = Mode::Normal;
        self.drag = None;
        self.selected_note = None;
        self.drawing = Some(Drawing::default());
        cx.notify();
    }

    /// Puts the pen down and keeps what was drawn as a note, which is then
    /// taken so that `a` comments it and `x` deletes it.
    pub(super) fn finish_drawing(&mut self, cx: &mut Context<Self>) {
        if let Some(id) = self.keep_drawing(cx) {
            self.show_info(format!("note {id} enregistrée"), cx);
        }
        cx.notify();
    }

    /// `a` while drawing: keeps the drawing and asks for a comment on it.
    pub(super) fn comment_drawing(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(id) = self.keep_drawing(cx) {
            self.open_comment(id, false, window, cx);
        }
    }

    fn keep_drawing(&mut self, cx: &mut Context<Self>) -> Option<u32> {
        let drawing = self.drawing.take()?;
        cx.notify();
        let id = self.save_drawing(drawing, cx)?;
        self.selected_note = Some(id);
        Some(id)
    }

    /// `u` while drawing: takes the last stroke back.
    pub(super) fn undo_stroke(&mut self, cx: &mut Context<Self>) {
        let Some(drawing) = &mut self.drawing else {
            return;
        };
        drawing.pen_down = false;
        drawing.strokes.pop();
        if drawing.strokes.is_empty() {
            drawing.page = None;
        }
        cx.notify();
    }

    /// A press while drawing starts a stroke. A drawing stays on its page:
    /// a press on another page keeps it and starts another one there.
    pub(super) fn pen_down(&mut self, event: &MouseDownEvent, cx: &mut Context<Self>) {
        let (page, x, y) = self.page_point(event.position);
        if page >= self.pages.len() {
            return;
        }
        let elsewhere = self
            .drawing
            .as_ref()
            .and_then(|drawing| drawing.page)
            .is_some_and(|other| other != page);
        if elsewhere
            && let Some(drawing) = self.drawing.replace(Drawing::default())
            && let Some(id) = self.save_drawing(drawing, cx)
        {
            self.show_info(format!("note {id} enregistrée"), cx);
        }
        let point = self.clamp_to_page(page, x, y);
        let Some(drawing) = &mut self.drawing else {
            return;
        };
        drawing.page = Some(page);
        drawing.strokes.push(vec![point]);
        drawing.pen_down = true;
        cx.notify();
    }

    pub(super) fn pen_move(&mut self, event: &MouseMoveEvent, cx: &mut Context<Self>) {
        let Some(page) = self
            .drawing
            .as_ref()
            .filter(|drawing| drawing.pen_down)
            .and_then(|drawing| drawing.page)
        else {
            return;
        };
        if event.pressed_button != Some(MouseButton::Left) {
            self.pen_up(cx);
            return;
        }
        let zoom = self.layout().zoom;
        let (x, y) = self.point_on_page(event.position, page);
        let point = self.clamp_to_page(page, x, y);
        let Some(stroke) = self
            .drawing
            .as_mut()
            .and_then(|drawing| drawing.strokes.last_mut())
        else {
            return;
        };
        if let Some(last) = stroke.last()
            && (point[0] - last[0]).hypot(point[1] - last[1]) * zoom < MIN_STEP
        {
            return;
        }
        stroke.push(point);
        cx.notify();
    }

    pub(super) fn pen_up(&mut self, cx: &mut Context<Self>) {
        let tolerance = TOLERANCE / self.layout().zoom;
        let Some(drawing) = &mut self.drawing else {
            return;
        };
        if !drawing.pen_down {
            return;
        }
        drawing.pen_down = false;
        if let Some(stroke) = drawing.strokes.last_mut() {
            *stroke = sketch::simplify(stroke, tolerance);
        }
        cx.notify();
    }

    /// A point of `page` kept on it, to the tenth of a point as in the
    /// notes file.
    fn clamp_to_page(&self, page: usize, x: f32, y: f32) -> [f32; 2] {
        let (width, height) = self
            .pages
            .get(page)
            .map_or((0.0, 0.0), |page| (page.width, page.height));
        let round = |value: f32| (value * 10.0).round() / 10.0;
        [round(x.clamp(0.0, width)), round(y.clamp(0.0, height))]
    }

    /// What a drawing over `area` of `page` hangs on, in the source: the
    /// words under it, or else the element it is drawn on, or else the
    /// nearest line of text.
    fn anchor_drawing(&mut self, page: usize, area: &Rect) -> Option<Anchoring> {
        let text = self.page_text(page)?;
        let info = *self.pages.get(page)?;
        let on_text = |this: &Self, chars: Range<usize>| -> Option<Anchoring> {
            let (id, range) = this.source_of_chars(page, chars.clone())?;
            Some(Anchoring {
                path: this.path_of(id)?,
                range,
                element: "text".into(),
                anchor: text.rects(chars.clone()).first().copied(),
                quote: text.text(chars),
            })
        };
        if let Some(words) = sketch::covered_words(&text, area)
            && let Some(anchoring) = on_text(self, words)
        {
            return Some(anchoring);
        }
        if let Some(element) = sketch::anchor_element(&text, area, (info.width, info.height)) {
            let files = &self.snapshot.as_ref()?.files;
            if let Some((id, range)) = files.range(element.span)
                && files.in_project(id)
                && !range.is_empty()
                && let Some(path) = self.path_of(id)
            {
                return Some(Anchoring {
                    path,
                    range,
                    element: element.kind.to_string(),
                    anchor: Some(element.rect),
                    quote: text_inside(&text, &element.rect),
                });
            }
        }
        let line = sketch::anchor_text(&text, area)?;
        on_text(self, line)
    }

    fn path_of(&self, id: typst::syntax::FileId) -> Option<PathBuf> {
        self.snapshot.as_ref()?.files.path(id).map(PathBuf::from)
    }

    /// Keeps a drawing as a note, hung on what it was drawn on, and makes
    /// its picture in the background.
    fn save_drawing(&mut self, drawing: Drawing, cx: &mut Context<Self>) -> Option<u32> {
        let page = drawing.page?;
        if page >= self.pages.len() {
            self.show_notice("la page du dessin n'existe plus", cx);
            return None;
        }
        let strokes: Vec<Stroke> = drawing
            .strokes
            .into_iter()
            .filter(|points| !points.is_empty())
            .map(|points| Stroke {
                width: PEN_WIDTH,
                color: PEN_COLOR.into(),
                points,
            })
            .collect();
        if strokes.is_empty() {
            return None;
        }
        let bounds = sketch::bounds(&strokes);
        let mut note = match self.anchor_drawing(page, &bounds) {
            Some(anchoring) => self.new_note(Kind::Drawing, page, anchoring)?,
            // Nothing from the source under it: it stays where it is.
            None => notes::Note {
                id: 0,
                document: self.store.document.clone(),
                kind: Kind::Drawing,
                status: notes::Status::Open,
                author: notes::Author::User,
                color: String::new(),
                created: notes::now(),
                comment: String::new(),
                file: String::new(),
                start: 0,
                end: 0,
                line: 0,
                column: 0,
                source: String::new(),
                before: String::new(),
                after: String::new(),
                quote: String::new(),
                element: String::new(),
                detached: false,
                page: page + 1,
                rects: Vec::new(),
                strokes: Vec::new(),
                anchor: None,
                image: None,
            },
        };
        note.rects = vec![bounds];
        note.strokes = strokes.clone();
        let id = self.add_note(note, cx)?;
        self.make_picture(id, page, strokes, cx);
        Some(id)
    }

    /// Draws the picture of drawing `id` over its page in the background,
    /// then records it in the note.
    fn make_picture(&mut self, id: u32, page: usize, strokes: Vec<Stroke>, cx: &mut Context<Self>) {
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let Some(page_content) = snapshot.document.pages().get(page).cloned() else {
            return;
        };
        let info = self.pages[page];
        let region = sketch::region(&sketch::bounds(&strokes), info.width, info.height);
        let relative = notes::picture(id);
        let path = self.store.resolve(&relative);
        let task = cx.background_executor().spawn({
            let path = path.clone();
            async move { sketch::write_picture(&page_content, &region, &strokes, &path) }
        });
        cx.spawn(async move |this, cx| {
            let result = task.await;
            this.update(cx, |this, cx| match result {
                Ok(()) => {
                    let recorded = this.change_notes(
                        |notes| {
                            let note = notes.iter_mut().find(|note| note.id == id)?;
                            note.image = Some(relative);
                            Some(())
                        },
                        cx,
                    );
                    // Deleted meanwhile.
                    if !matches!(recorded, Some(Some(()))) {
                        std::fs::remove_file(&path).ok();
                    }
                }
                Err(error) => this.show_notice(format!("image de la note {id} : {error:#}"), cx),
            })
            .ok();
        })
        .detach();
    }

    /// The strokes over the visible pages: the drawings kept as notes, then
    /// the one being drawn.
    pub(super) fn inks(&self, layout: &Layout, visible: &Range<usize>) -> Vec<Ink> {
        let zoom = layout.zoom;
        let on_screen = |page: usize, points: &[[f32; 2]]| -> Vec<Point<f32>> {
            let left = layout.page_x(page, self.viewport.0, self.scroll.x);
            let top = layout.top(page) - self.scroll.y;
            points
                .iter()
                .map(|[x, y]| point(left + x * zoom, top + y * zoom))
                .collect()
        };
        let mut inks = Vec::new();
        for note in &self.notes {
            if note.kind != Kind::Drawing {
                continue;
            }
            let Some((page, _)) = self
                .places
                .get(&note.id)
                .and_then(|place| place.parts.first())
            else {
                continue;
            };
            if !visible.contains(page) {
                continue;
            }
            for stroke in &note.strokes {
                inks.push(Ink {
                    points: on_screen(*page, &stroke.points),
                    width: stroke.width * zoom,
                    color: rgb(sketch::parse_color(&stroke.color)),
                });
            }
        }
        if let Some(drawing) = &self.drawing
            && let Some(page) = drawing.page
            && visible.contains(&page)
        {
            for points in &drawing.strokes {
                inks.push(Ink {
                    points: on_screen(page, points),
                    width: PEN_WIDTH * zoom,
                    color: rgb(sketch::parse_color(PEN_COLOR)),
                });
            }
        }
        inks
    }
}

/// The text inside a rectangle of a page, as a caption of a figure.
fn text_inside(text: &PageText, rect: &Rect) -> String {
    let inside: Vec<usize> = (0..text.chars.len())
        .filter(|index| {
            let (x, y) = text.chars[*index].rect.center();
            rect.contains(x, y)
        })
        .collect();
    match (inside.first(), inside.last()) {
        (Some(first), Some(last)) => text.text(*first..last + 1),
        _ => String::new(),
    }
}

/// Paints a stroke with round ends and joins; a single point is a dot.
pub(super) fn paint_ink(window: &mut Window, ink: &Ink, origin: Point<Pixels>) {
    let at = |p: Point<f32>| point(origin.x + px(p.x), origin.y + px(p.y));
    match ink.points.as_slice() {
        [] => {}
        [dot] => {
            let radius = ink.width / 2.0;
            let corner = at(point(dot.x - radius, dot.y - radius));
            let bounds = Bounds::new(corner, size(px(ink.width), px(ink.width)));
            window.paint_quad(fill(bounds, ink.color).corner_radii(px(radius)));
        }
        [first, rest @ ..] => {
            let mut builder =
                PathBuilder::stroke(px(ink.width)).with_style(PathStyle::Stroke(StrokeOptions {
                    line_width: ink.width,
                    line_cap: LineCap::Round,
                    line_join: LineJoin::Round,
                    ..StrokeOptions::default()
                }));
            builder.move_to(at(*first));
            for next in rest {
                builder.line_to(at(*next));
            }
            match builder.build() {
                Ok(path) => window.paint_path(path, ink.color),
                Err(error) => log::debug!("cannot draw a stroke: {error:#}"),
            }
        }
    }
}
