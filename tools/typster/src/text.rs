//! The text of a page, read from its frames: every character with the box
//! it covers and the place in the source it comes from, grouped in lines,
//! for selecting, searching and anchoring notes. Along the way, the boxes of
//! the elements on the page (figures, equations, images…) are noted, for the
//! drawings to hang on to.
//!
//! Characters keep the span of their glyph rather than a byte offset: spans
//! survive edits elsewhere in the file, so the text of a page an edit left
//! alone stays valid, and offsets are only worked out when needed.

use std::collections::HashMap;
use std::ops::Range;

use typst::introspection::Tag;
use typst::layout::{Frame, FrameItem, Point, Transform};
use typst::syntax::Span;
use typst::visualize::Geometry;
use typst_layout::Page;

use crate::document::{Rect, union};

/// A glyph whose baseline is further than this from the line's, in ems of
/// the larger font, starts a new line. Superscripts stay in their line.
const LINE_SHIFT: f32 = 0.6;
/// A glyph starting further left than this before the end of the line, in
/// ems, starts a new line.
const LINE_BACK: f32 = 1.0;
/// A gap wider than this, in ems, between two pieces of text on a line
/// stands for a space, as between the parts of an equation.
const SPACE_GAP: f32 = 0.15;

/// One character of a page, the box it covers, and where it comes from.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Char {
    pub ch: char,
    pub rect: Rect,
    /// The syntax node of the glyph, detached for the spaces put back
    /// between pieces of text.
    pub span: Span,
    /// Bytes into that node.
    pub offset: u16,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Line {
    /// Its characters, as a range of [`PageText::chars`].
    pub range: Range<usize>,
    pub rect: Rect,
}

/// Lines side by side, as the pieces of a formula: what the line cursor
/// stops on.
#[derive(Clone, Debug, PartialEq)]
pub struct Row {
    /// Its lines, as a range of [`PageText::lines`].
    pub lines: Range<usize>,
    pub rect: Rect,
    /// Whether a paragraph, a heading or a column starts with it: more space
    /// above it than between lines, print of another size, or a jump.
    pub starts_paragraph: bool,
    /// Whether it is a formula, a table, a figure or an image, taken whole.
    pub block: bool,
}

/// Elements laid out as blocks, which the line cursor takes whole.
const BLOCKS: [&str; 4] = ["equation", "table", "figure", "image"];

/// The area two rectangles share.
fn overlap(a: &Rect, b: &Rect) -> f32 {
    let width = a.right().min(b.right()) - a.x.max(b.x);
    let height = a.bottom().min(b.bottom()) - a.y.max(b.y);
    width.max(0.0) * height.max(0.0)
}

/// Whether two lines are on one row: they overlap over most of the height
/// of the smaller.
fn same_row(a: &Rect, b: &Rect) -> bool {
    let overlap = a.bottom().min(b.bottom()) - a.y.max(b.y);
    overlap > 0.5 * a.height.min(b.height)
}

/// Something laid out on a page that a drawing can hang on to.
#[derive(Clone, Debug, PartialEq)]
pub struct Element {
    /// What made it: `figure`, `equation`, `image`, `table`…
    pub kind: &'static str,
    pub span: Span,
    pub rect: Rect,
}

/// The text of a page. Lines never start or end with a space.
#[derive(Debug, Default)]
pub struct PageText {
    pub chars: Vec<Char>,
    pub lines: Vec<Line>,
    pub elements: Vec<Element>,
    /// The characters searches compare, see [`fold`], each with the index of
    /// the character it comes from.
    folded: Vec<(char, usize)>,
    /// The characters made by each syntax node, in page order.
    by_span: HashMap<Span, Vec<usize>>,
}

/// A glyph as drawn, in points from the page's top-left corner.
#[derive(Clone, Debug, PartialEq)]
pub struct PlacedGlyph {
    pub text: String,
    pub left: f32,
    pub right: f32,
    pub top: f32,
    pub bottom: f32,
    pub baseline: f32,
    /// The font size, in points.
    pub size: f32,
    pub span: Span,
    pub offset: u16,
}

/// A 2D affine map, in points.
#[derive(Clone, Copy, Debug)]
struct Affine {
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    e: f32,
    f: f32,
}

impl Affine {
    const IDENTITY: Self = Self {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: 1.0,
        e: 0.0,
        f: 0.0,
    };

    fn apply(&self, x: f32, y: f32) -> (f32, f32) {
        (
            self.a * x + self.c * y + self.e,
            self.b * x + self.d * y + self.f,
        )
    }

    /// `self` after moving by `point` in its own coordinates.
    fn translated(&self, point: Point) -> Self {
        let (x, y) = (point.x.to_pt() as f32, point.y.to_pt() as f32);
        let (e, f) = self.apply(x, y);
        Self { e, f, ..*self }
    }

    /// `self` after `transform`, applied first.
    fn then(&self, transform: Transform) -> Self {
        let (a, b, c, d) = (
            transform.sx.get() as f32,
            transform.ky.get() as f32,
            transform.kx.get() as f32,
            transform.sy.get() as f32,
        );
        let (tx, ty) = (transform.tx.to_pt() as f32, transform.ty.to_pt() as f32);
        Self {
            a: self.a * a + self.c * b,
            b: self.b * a + self.d * b,
            c: self.a * c + self.c * d,
            d: self.b * c + self.d * d,
            e: self.a * tx + self.c * ty + self.e,
            f: self.b * tx + self.d * ty + self.f,
        }
    }

    /// The box covering a rectangle of the local coordinates.
    fn rect(&self, left: f32, top: f32, right: f32, bottom: f32) -> Rect {
        let corners = [
            self.apply(left, top),
            self.apply(right, top),
            self.apply(left, bottom),
            self.apply(right, bottom),
        ];
        let (mut x0, mut y0, mut x1, mut y1) = (f32::MAX, f32::MAX, f32::MIN, f32::MIN);
        for (x, y) in corners {
            x0 = x0.min(x);
            y0 = y0.min(y);
            x1 = x1.max(x);
            y1 = y1.max(y);
        }
        Rect {
            x: x0,
            y: y0,
            width: x1 - x0,
            height: y1 - y0,
        }
    }

    /// How much lengths grow, roughly, for font sizes.
    fn scale(&self) -> f32 {
        (self.a * self.d - self.b * self.c).abs().sqrt()
    }
}

/// An element whose end has not been met yet.
struct Open {
    location: typst::introspection::Location,
    kind: &'static str,
    span: Span,
    rect: Option<Rect>,
    /// What the elements laid out inside it cover.
    parts: Option<Rect>,
}

/// Walks the frames of a page.
#[derive(Default)]
struct Walker {
    glyphs: Vec<PlacedGlyph>,
    elements: Vec<Element>,
    open: Vec<Open>,
}

impl Walker {
    /// Something visible covers `rect`: it is part of every open element.
    fn cover(&mut self, rect: Rect) {
        for open in &mut self.open {
            open.rect = Some(match open.rect {
                Some(old) => union([old, rect]),
                None => rect,
            });
        }
    }

    fn frame(&mut self, frame: &Frame, ts: Affine) {
        for (pos, item) in frame.items() {
            let local = ts.translated(*pos);
            match item {
                FrameItem::Group(group) => {
                    self.frame(&group.frame, local.then(group.transform));
                }
                FrameItem::Text(text) => self.text(text, local),
                FrameItem::Shape(shape, span) => {
                    let pt = |value: typst::layout::Abs| value.to_pt() as f32;
                    let (x0, y0, x1, y1) = match &shape.geometry {
                        Geometry::Line(to) => (
                            pt(to.x).min(0.0),
                            pt(to.y).min(0.0),
                            pt(to.x).max(0.0),
                            pt(to.y).max(0.0),
                        ),
                        Geometry::Rect(size) => (0.0, 0.0, pt(size.x), pt(size.y)),
                        Geometry::Curve(curve) => {
                            let bbox = curve.bbox(None);
                            (
                                pt(bbox.min.x),
                                pt(bbox.min.y),
                                pt(bbox.max.x),
                                pt(bbox.max.y),
                            )
                        }
                    };
                    let rect = local.rect(x0, y0, x1, y1);
                    self.cover(rect);
                    if !span.is_detached() && rect.area() > 1.0 {
                        self.element(Element {
                            kind: "shape",
                            span: *span,
                            rect,
                        });
                    }
                }
                FrameItem::Image(_, size, span) => {
                    let rect = local.rect(0.0, 0.0, size.x.to_pt() as f32, size.y.to_pt() as f32);
                    self.cover(rect);
                    if !span.is_detached() {
                        self.element(Element {
                            kind: "image",
                            span: *span,
                            rect,
                        });
                    }
                }
                FrameItem::Tag(Tag::Start(content, _)) => {
                    if let Some(location) = content.location() {
                        self.open.push(Open {
                            location,
                            kind: content.func().name(),
                            span: content.span(),
                            rect: None,
                            parts: None,
                        });
                    }
                }
                FrameItem::Tag(Tag::End(location, ..)) => {
                    if let Some(index) = self
                        .open
                        .iter()
                        .rposition(|open| open.location == *location)
                    {
                        let open = self.open.remove(index);
                        self.close(open);
                    }
                }
                FrameItem::Link(..) => {}
            }
        }
    }

    fn close(&mut self, open: Open) {
        // A figure is what it holds: Typst may end the last one of a page
        // after the footnotes and the footer, which it would take in.
        let rect = match open.kind {
            "figure" => open.parts.or(open.rect),
            _ => open.rect,
        };
        if let Some(rect) = rect
            && !open.span.is_detached()
        {
            self.element(Element {
                kind: open.kind,
                span: open.span,
                rect,
            });
        }
    }

    /// Notes an element, as a part of those it is laid out in, unless in a
    /// footnote or an outline entry.
    fn element(&mut self, element: Element) {
        let aside = |kind: &str| kind == "entry" || kind == "footnote";
        if !aside(element.kind) && !self.open.iter().any(|open| aside(open.kind)) {
            for open in &mut self.open {
                open.parts = Some(match open.parts {
                    Some(parts) => union([parts, element.rect]),
                    None => element.rect,
                });
            }
        }
        self.elements.push(element);
    }

    fn text(&mut self, text: &typst::text::TextItem, ts: Affine) {
        let size = text.size.to_pt() as f32;
        let metrics = text.font.metrics();
        let ascent = metrics.ascender.get() as f32 * size;
        let descent = -metrics.descender.get() as f32 * size;
        let scale = ts.scale();
        let mut x = 0.0f32;
        let mut previous: Option<Range<usize>> = None;
        let start = self.glyphs.len();
        for glyph in &text.glyphs {
            let advance = glyph.x_advance.get() as f32 * size;
            let range = glyph.range();
            // Glyphs drawn for the same characters, like the parts of an
            // accented letter, widen the first one.
            if previous.as_ref() == Some(&range) {
                if let Some(last) = self.glyphs.last_mut() {
                    let rect = ts.rect(x, -ascent, x + advance, descent);
                    last.right = last.right.max(rect.right());
                }
                x += advance;
                continue;
            }
            previous = Some(range.clone());
            let chars = text.text.get(range).unwrap_or_default();
            if !chars.is_empty() {
                let rect = ts.rect(x, -ascent, x + advance, descent);
                let (_, baseline) = ts.apply(x, 0.0);
                self.glyphs.push(PlacedGlyph {
                    text: chars.to_string(),
                    left: rect.x,
                    right: rect.right(),
                    top: rect.y,
                    bottom: rect.bottom(),
                    baseline,
                    size: size * scale,
                    span: glyph.span.0,
                    offset: glyph.span.1,
                });
            }
            x += advance;
        }
        if self.glyphs.len() > start {
            let rects = self.glyphs[start..].iter().map(|glyph| Rect {
                x: glyph.left,
                y: glyph.top,
                width: glyph.right - glyph.left,
                height: glyph.bottom - glyph.top,
            });
            self.cover(union(rects));
        }
    }
}

/// Reads the text and the elements of a page.
pub fn extract(page: &Page) -> PageText {
    let mut walker = Walker::default();
    walker.frame(&page.frame, Affine::IDENTITY);
    // Elements that go on to the next page end here.
    while let Some(open) = walker.open.pop() {
        walker.close(open);
    }
    let mut text = PageText::from_glyphs(&walker.glyphs);
    text.elements = walker.elements;
    text
}

/// The characters a glyph stands for: ligatures are taken apart, so that
/// "ﬁ" is found by typing "fi", and any blank becomes a plain space. Each
/// character comes with its byte offset in the glyph's text.
fn expand(text: &str) -> Vec<(char, u16)> {
    let mut chars = Vec::new();
    for (index, ch) in text.char_indices() {
        let at = u16::try_from(index).unwrap_or(u16::MAX);
        match ch {
            '\u{FB00}' => chars.extend([('f', at), ('f', at)]),
            '\u{FB01}' => chars.extend([('f', at), ('i', at)]),
            '\u{FB02}' => chars.extend([('f', at), ('l', at)]),
            '\u{FB03}' => chars.extend([('f', at), ('f', at), ('i', at)]),
            '\u{FB04}' => chars.extend([('f', at), ('f', at), ('l', at)]),
            '\u{FB05}' | '\u{FB06}' => chars.extend([('s', at), ('t', at)]),
            ch if ch.is_whitespace() => chars.push((' ', at)),
            ch if ch.is_control() => {}
            ch => chars.push((ch, at)),
        }
    }
    chars
}

/// How searches see a character: spaces, line breaks and hyphens do not
/// count, so that a phrase is found across lines and hyphenation, and curly
/// quotes match straight ones. `None` for the characters left out.
pub fn fold(ch: char) -> Option<char> {
    match ch {
        ch if ch.is_whitespace() => None,
        '-' | '\u{2010}' | '\u{2011}' | '\u{00AD}' => None,
        '\u{2018}' | '\u{2019}' | '\u{2032}' => Some('\''),
        '\u{201C}' | '\u{201D}' => Some('"'),
        ch => Some(ch),
    }
}

/// A text as searches see it, see [`fold`].
pub fn fold_str(text: &str) -> Vec<char> {
    text.chars().filter_map(fold).collect()
}

fn lowercase(ch: char) -> char {
    ch.to_lowercase().next().unwrap_or(ch)
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Class {
    Blank,
    Word,
    Punctuation,
}

fn class(ch: char) -> Class {
    if ch.is_whitespace() {
        Class::Blank
    } else if ch.is_alphanumeric() || ch == '_' {
        Class::Word
    } else {
        Class::Punctuation
    }
}

/// Lines being put together from glyphs.
#[derive(Default)]
struct Builder {
    chars: Vec<Char>,
    lines: Vec<Line>,
    open: Option<OpenLine>,
}

struct OpenLine {
    /// Index of its first character.
    start: usize,
    baseline: f32,
    size: f32,
    /// Vertical extent of its first glyph, given to the spaces put back.
    top: f32,
    bottom: f32,
    /// How far right it reaches.
    right: f32,
}

impl Builder {
    fn push(&mut self, glyph: &PlacedGlyph) {
        let chars = expand(&glyph.text);
        if chars.is_empty() {
            return;
        }
        let continues = self.open.as_ref().is_some_and(|line| {
            let size = glyph.size.max(line.size);
            (glyph.baseline - line.baseline).abs() <= LINE_SHIFT * size
                && glyph.left >= line.right - LINE_BACK * size
        });
        if !continues {
            self.close();
            self.open = Some(OpenLine {
                start: self.chars.len(),
                baseline: glyph.baseline,
                size: glyph.size,
                top: glyph.top,
                bottom: glyph.bottom,
                right: glyph.left,
            });
        }
        let Some(line) = self.open.as_mut() else {
            return;
        };
        let after_blank =
            self.chars.len() == line.start || self.chars.last().is_some_and(|last| last.ch == ' ');
        let gap = glyph.left - line.right;
        let space = Rect {
            x: line.right,
            y: line.top,
            width: gap.max(0.0),
            height: line.bottom - line.top,
        };
        if chars.iter().all(|(ch, _)| *ch == ' ') {
            // A space that is drawn: one, between words only.
            if !after_blank {
                self.chars.push(Char {
                    ch: ' ',
                    rect: Rect {
                        width: (glyph.right - line.right).max(0.0),
                        ..space
                    },
                    span: glyph.span,
                    offset: glyph.offset,
                });
            }
            line.right = line.right.max(glyph.right);
            return;
        }
        if !after_blank && gap > SPACE_GAP * glyph.size.max(line.size) {
            self.chars.push(Char {
                ch: ' ',
                rect: space,
                span: Span::detached(),
                offset: 0,
            });
        }
        // Characters drawn as one glyph share its width.
        let width = (glyph.right - glyph.left) / chars.len() as f32;
        for (index, (ch, at)) in chars.into_iter().enumerate() {
            self.chars.push(Char {
                ch,
                rect: Rect {
                    x: glyph.left + width * index as f32,
                    y: glyph.top,
                    width,
                    height: glyph.bottom - glyph.top,
                },
                span: glyph.span,
                offset: glyph.offset.saturating_add(at),
            });
        }
        line.right = line.right.max(glyph.right);
    }

    fn close(&mut self) {
        let Some(line) = self.open.take() else {
            return;
        };
        while self.chars.len() > line.start && self.chars.last().is_some_and(|last| last.ch == ' ')
        {
            self.chars.pop();
        }
        if self.chars.len() > line.start {
            let range = line.start..self.chars.len();
            let rect = union(self.chars[range.clone()].iter().map(|ch| ch.rect));
            self.lines.push(Line { range, rect });
        }
    }

    fn finish(mut self) -> PageText {
        self.close();
        let folded = self
            .chars
            .iter()
            .enumerate()
            .filter_map(|(index, ch)| fold(ch.ch).map(|folded| (folded, index)))
            .collect();
        let mut by_span: HashMap<Span, Vec<usize>> = HashMap::new();
        for (index, ch) in self.chars.iter().enumerate() {
            if !ch.span.is_detached() {
                by_span.entry(ch.span).or_default().push(index);
            }
        }
        PageText {
            chars: self.chars,
            lines: self.lines,
            elements: Vec::new(),
            folded,
            by_span,
        }
    }
}

impl AsRef<PageText> for PageText {
    fn as_ref(&self) -> &PageText {
        self
    }
}

impl PageText {
    /// Groups glyphs, in the order the page draws them, into lines.
    pub fn from_glyphs(glyphs: &[PlacedGlyph]) -> Self {
        let mut builder = Builder::default();
        for glyph in glyphs {
            builder.push(glyph);
        }
        builder.finish()
    }

    pub fn is_empty(&self) -> bool {
        self.chars.is_empty()
    }

    /// The line a character belongs to.
    pub fn line_of(&self, index: usize) -> usize {
        self.lines
            .partition_point(|line| line.range.end <= index)
            .min(self.lines.len().saturating_sub(1))
    }

    fn class(&self, index: usize) -> Class {
        class(self.chars[index].ch)
    }

    /// The text of a range of characters. Lines are joined with a space,
    /// and words hyphenated at the end of a line are put back together.
    pub fn text(&self, range: Range<usize>) -> String {
        let mut text = String::new();
        let mut previous_end = None;
        for line in &self.lines {
            let start = line.range.start.max(range.start);
            let end = line.range.end.min(range.end);
            if start >= end {
                continue;
            }
            if let Some(previous_end) = previous_end {
                let hyphenated = text.ends_with(['-', '\u{2010}'])
                    && text
                        .chars()
                        .rev()
                        .nth(1)
                        .is_some_and(|ch| ch.is_alphabetic())
                    && self.chars[start].ch.is_lowercase();
                let previous_line = &self.lines[self.line_of(previous_end - 1)];
                if hyphenated && previous_end == previous_line.range.end {
                    text.pop();
                } else {
                    text.push(' ');
                }
            }
            text.extend(self.chars[start..end].iter().map(|ch| ch.ch));
            previous_end = Some(end);
        }
        text
    }

    /// One rectangle per line covering the characters of `range`.
    pub fn rects(&self, range: Range<usize>) -> Vec<Rect> {
        self.lines
            .iter()
            .filter_map(|line| {
                let start = line.range.start.max(range.start);
                let end = line.range.end.min(range.end);
                (start < end).then(|| union(self.chars[start..end].iter().map(|ch| ch.rect)))
            })
            .collect()
    }

    /// The characters a syntax node made on this page.
    pub fn chars_of(&self, span: Span) -> &[usize] {
        self.by_span.get(&span).map_or(&[], Vec::as_slice)
    }

    /// One rectangle per line covering the characters at `indices`, which
    /// are in increasing order.
    pub fn rects_of(&self, indices: &[usize]) -> Vec<Rect> {
        let mut rects = Vec::new();
        let mut current: Option<(usize, Rect)> = None;
        for &index in indices {
            let Some(ch) = self.chars.get(index) else {
                continue;
            };
            let line = self.line_of(index);
            match &mut current {
                Some((at, rect)) if *at == line => *rect = union([*rect, ch.rect]),
                _ => {
                    rects.extend(current.take().map(|(_, rect)| rect));
                    current = Some((line, ch.rect));
                }
            }
        }
        rects.extend(current.map(|(_, rect)| rect));
        rects
    }

    /// The character nearest to a point: in the line under it, or else in
    /// the nearest line.
    pub fn char_at(&self, x: f32, y: f32) -> Option<usize> {
        let distance = |rect: &Rect| {
            let dy = (rect.y - y).max(y - rect.bottom()).max(0.0);
            let dx = (rect.x - x).max(x - rect.right()).max(0.0);
            (dy, dx)
        };
        let line = (0..self.lines.len()).min_by(|a, b| {
            let (a, b) = (
                distance(&self.lines[*a].rect),
                distance(&self.lines[*b].rect),
            );
            a.0.total_cmp(&b.0).then(a.1.total_cmp(&b.1))
        })?;
        Some(self.char_in_line(line, x))
    }

    /// The character of a line at `x`, or the nearest end of the line.
    pub fn char_in_line(&self, line: usize, x: f32) -> usize {
        let range = self.lines[line].range.clone();
        self.chars[range.clone()]
            .iter()
            .position(|ch| x < ch.rect.right())
            .map(|offset| range.start + offset)
            .unwrap_or(range.end - 1)
    }

    /// The rows of the page, in reading order, each marked when a paragraph
    /// starts with it.
    pub fn rows(&self) -> Vec<Row> {
        let mut rows: Vec<Row> = Vec::new();
        for (index, line) in self.lines.iter().enumerate() {
            match rows.last_mut() {
                Some(row) if same_row(&row.rect, &line.rect) => {
                    row.lines.end = index + 1;
                    row.rect = union([row.rect, line.rect]);
                }
                _ => rows.push(Row {
                    lines: index..index + 1,
                    rect: line.rect,
                    starts_paragraph: true,
                    block: false,
                }),
            }
        }
        let mut rows = self.join_blocks(rows);
        // The space between the lines of a paragraph: the small gaps, as
        // there are more lines than paragraphs.
        let mut gaps: Vec<f32> = rows
            .windows(2)
            .filter(|pair| !pair[0].block && !pair[1].block)
            .map(|pair| pair[1].rect.y - pair[0].rect.bottom())
            .filter(|gap| *gap >= 0.0)
            .collect();
        gaps.sort_by(f32::total_cmp);
        let leading = gaps.get(gaps.len() / 4).copied().unwrap_or(0.0);
        let sizes: Vec<f32> = rows.iter().map(|row| self.size_of(row)).collect();
        for index in 1..rows.len() {
            let (above, below) = (&rows[index - 1], &rows[index]);
            let gap = below.rect.y - above.rect.bottom();
            let new_column = gap < -0.5 * above.rect.height || below.rect.x >= above.rect.right();
            let (small, large) = (
                sizes[index].min(sizes[index - 1]),
                sizes[index].max(sizes[index - 1]),
            );
            let new_size = large > 1.15 * small;
            let around_block = above.block || below.block;
            rows[index].starts_paragraph =
                around_block || new_column || new_size || gap > 1.5 * leading + 1.0;
        }
        rows
    }

    /// Joins the rows laid out in one formula, table, figure or image into a
    /// single row as big as the element: the pieces of a formula or the cells
    /// of a table are no lines to step through. A row belongs to the largest
    /// such element that holds most of it, so that the text around an
    /// equation in a paragraph stays a row of its own.
    fn join_blocks(&self, rows: Vec<Row>) -> Vec<Row> {
        let blocks: Vec<Rect> = self
            .elements
            .iter()
            .filter(|element| BLOCKS.contains(&element.kind))
            .map(|element| element.rect)
            .collect();
        let block_of = |rect: &Rect| {
            blocks
                .iter()
                .enumerate()
                .filter(|(_, block)| overlap(rect, block) >= 0.6 * rect.area())
                .max_by(|(_, a), (_, b)| a.area().total_cmp(&b.area()))
                .map(|(index, _)| index)
        };
        let mut joined: Vec<(Row, Option<usize>)> = Vec::new();
        for row in rows {
            let block = block_of(&row.rect);
            match joined.last_mut() {
                Some((last, Some(previous))) if block == Some(*previous) => {
                    last.lines.end = row.lines.end;
                    last.rect = union([last.rect, row.rect]);
                }
                _ => joined.push((row, block)),
            }
        }
        joined
            .into_iter()
            .map(|(row, block)| match block {
                Some(block) => Row {
                    rect: union([row.rect, blocks[block]]),
                    block: true,
                    ..row
                },
                None => row,
            })
            .collect()
    }

    /// The characters of a row.
    pub fn row_chars(&self, row: &Row) -> Range<usize> {
        self.lines[row.lines.start].range.start..self.lines[row.lines.end - 1].range.end
    }

    /// The usual height of the characters of a row, which tells headings and
    /// notes in smaller print from the text around them.
    fn size_of(&self, row: &Row) -> f32 {
        let mut heights: Vec<f32> = self.chars[self.row_chars(row)]
            .iter()
            .filter(|ch| !ch.ch.is_whitespace())
            .map(|ch| ch.rect.height)
            .collect();
        heights.sort_by(f32::total_cmp);
        heights
            .get(heights.len() / 2)
            .copied()
            .unwrap_or(row.rect.height)
    }

    /// The word a character belongs to, within its line.
    pub fn word_at(&self, index: usize) -> Range<usize> {
        if index >= self.chars.len() {
            return index..index;
        }
        let class = self.class(index);
        let line = &self.lines[self.line_of(index)].range;
        let mut start = index;
        while start > line.start && self.class(start - 1) == class {
            start -= 1;
        }
        let mut end = index + 1;
        while end < line.end && self.class(end) == class {
            end += 1;
        }
        start..end
    }

    /// Where `query`, folded with [`fold_str`], appears: ranges of
    /// characters, never overlapping. Letter case counts only if
    /// `match_case`.
    pub fn find(&self, query: &[char], match_case: bool) -> Vec<Range<usize>> {
        let length = query.len();
        if length == 0 {
            return Vec::new();
        }
        let same = |a: char, b: char| {
            if match_case {
                a == b
            } else {
                a == b || lowercase(a) == lowercase(b)
            }
        };
        let mut found = Vec::new();
        let mut index = 0;
        while index + length <= self.folded.len() {
            let matches = self.folded[index..index + length]
                .iter()
                .zip(query)
                .all(|((ch, _), wanted)| same(*ch, *wanted));
            if matches {
                found.push(self.folded[index].1..self.folded[index + length - 1].1 + 1);
                index += length;
            } else {
                index += 1;
            }
        }
        found
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// Glyphs of a 10pt font with 5pt wide letters, `gap` points apart.
    pub fn word(text: &str, x: f32, baseline: f32, gap: f32) -> Vec<PlacedGlyph> {
        text.chars()
            .enumerate()
            .map(|(index, ch)| {
                let left = x + index as f32 * (5.0 + gap);
                PlacedGlyph {
                    text: ch.to_string(),
                    left,
                    right: left + 5.0,
                    top: baseline - 7.5,
                    bottom: baseline + 2.5,
                    baseline,
                    size: 10.0,
                    span: Span::detached(),
                    offset: index as u16,
                }
            })
            .collect()
    }

    /// A page with these lines, 12pt apart, spaces drawn as Typst does.
    pub fn page(lines: &[&str]) -> PageText {
        let mut glyphs = Vec::new();
        for (row, line) in lines.iter().enumerate() {
            let baseline = 100.0 + row as f32 * 12.0;
            let mut x = 0.0;
            for ch in line.chars() {
                let width = if ch == ' ' { 4.0 } else { 5.0 };
                glyphs.push(PlacedGlyph {
                    text: ch.to_string(),
                    left: x,
                    right: x + width,
                    top: baseline - 7.5,
                    bottom: baseline + 2.5,
                    baseline,
                    size: 10.0,
                    span: Span::detached(),
                    offset: 0,
                });
                x += width;
            }
        }
        PageText::from_glyphs(&glyphs)
    }

    fn text_of(page: &PageText) -> Vec<String> {
        page.lines
            .iter()
            .map(|line| page.text(line.range.clone()))
            .collect()
    }

    #[test]
    fn spaces_are_put_back_between_pieces_of_text_only() {
        let mut glyphs = word("ab", 0.0, 100.0, 0.5);
        // A kern-sized gap, then a word-sized one.
        glyphs.extend(word("c", 11.0, 100.0, 0.0));
        glyphs.extend(word("de", 20.0, 100.0, 0.0));
        let page = PageText::from_glyphs(&glyphs);
        assert_eq!(text_of(&page), ["abc de"]);
        let space = page.chars[3];
        assert_eq!(space.ch, ' ');
        assert!(space.span.is_detached());
        assert_eq!((space.rect.x, space.rect.width), (16.0, 4.0));
    }

    #[test]
    fn drawn_spaces_are_not_doubled_or_kept_at_line_ends() {
        let page = page(&["a  b "]);
        assert_eq!(text_of(&page), ["a b"]);
    }

    #[test]
    fn lines_split_on_baseline_and_backward_jumps() {
        let mut glyphs = word("one", 0.0, 100.0, 0.0);
        // A superscript stays in the line.
        glyphs.push(PlacedGlyph {
            size: 7.0,
            ..word("2", 15.0, 96.5, 0.0).remove(0)
        });
        glyphs.extend(word("two", 0.0, 112.0, 0.0));
        // Another column, at the height of the first line.
        glyphs.extend(word("three", 300.0, 100.0, 0.0));
        let page = PageText::from_glyphs(&glyphs);
        assert_eq!(text_of(&page), ["one2", "two", "three"]);
        assert_eq!(page.line_of(4), 1);
    }

    #[test]
    fn ligatures_are_taken_apart() {
        let glyphs = [PlacedGlyph {
            text: "\u{FB01}".into(),
            ..word("x", 0.0, 100.0, 0.0).remove(0)
        }];
        let page = PageText::from_glyphs(&glyphs);
        assert_eq!(text_of(&page), ["fi"]);
        assert_eq!(page.chars[1].rect.x, 2.5);
    }

    #[test]
    fn characters_keep_their_offset_in_the_glyph() {
        let glyphs = [PlacedGlyph {
            text: "ab".into(),
            offset: 10,
            ..word("x", 0.0, 100.0, 0.0).remove(0)
        }];
        let page = PageText::from_glyphs(&glyphs);
        assert_eq!(page.chars[0].offset, 10);
        assert_eq!(page.chars[1].offset, 11);
    }

    #[test]
    fn text_joins_lines_and_hyphenated_words() {
        let page = page(&["a co-", "operation", "Next"]);
        let all = 0..page.chars.len();
        assert_eq!(page.text(all.clone()), "a cooperation Next");
        assert_eq!(page.rects(all).len(), 3);
        // Cut before the end of the line, the hyphen is kept as selected.
        assert_eq!(page.text(2..4), "co");
    }

    #[test]
    fn find_ignores_line_breaks_hyphens_and_case() {
        let page = page(&["le théo-", "rème l\u{2019}a"]);
        let found = page.find(&fold_str("Le Théorème"), false);
        assert_eq!(found.len(), 1);
        assert_eq!(page.text(found[0].clone()), "le théorème");
        assert!(page.find(&fold_str("Le"), true).is_empty());
        assert_eq!(page.find(&fold_str("l'a"), false).len(), 1);
    }

    #[test]
    fn rows_join_pieces_side_by_side_and_paragraphs_start_after_space() {
        let heading = |text: &str, baseline: f32| -> Vec<PlacedGlyph> {
            word(text, 0.0, baseline, 0.0)
                .into_iter()
                .map(|glyph| PlacedGlyph {
                    top: baseline - 11.0,
                    bottom: baseline + 3.5,
                    size: 14.0,
                    ..glyph
                })
                .collect()
        };
        let glyphs = [
            heading("Titre", 80.0),
            word("un", 0.0, 100.0, 1.0),
            word("deux", 0.0, 112.0, 1.0),
            word("trois", 0.0, 124.0, 1.0),
            // A blank line's worth of space, then an exponent beside the text.
            word("quatre", 0.0, 146.0, 1.0),
            word("2", 40.0, 142.0, 1.0),
            word("cinq", 0.0, 158.0, 1.0),
        ]
        .concat();
        let page = PageText::from_glyphs(&glyphs);
        let rows = page.rows();
        let texts: Vec<String> = rows
            .iter()
            .map(|row| page.text(page.row_chars(row)))
            .collect();
        assert_eq!(texts, ["Titre", "un", "deux", "trois", "quatre 2", "cinq"]);
        let starts: Vec<bool> = rows.iter().map(|row| row.starts_paragraph).collect();
        assert_eq!(starts, [true, true, false, false, true, false]);
    }

    #[test]
    fn a_formula_is_one_row_and_the_text_around_it_stays_in_rows() {
        let glyphs = [
            word("avant", 0.0, 100.0, 1.0),
            // A display formula: a numerator, a bar of text, a denominator.
            word("a", 50.0, 120.0, 0.0),
            word("xyz", 45.0, 130.0, 0.0),
            word("b", 50.0, 140.0, 0.0),
            // A line with an inline formula in it.
            word("avec", 0.0, 160.0, 1.0),
            word("y", 30.0, 160.0, 0.0),
            word("dedans", 40.0, 160.0, 1.0),
        ]
        .concat();
        let mut page = PageText::from_glyphs(&glyphs);
        let rect = |x: f32, y: f32, width: f32, height: f32| Rect {
            x,
            y,
            width,
            height,
        };
        page.elements = vec![
            Element {
                kind: "equation",
                span: Span::detached(),
                rect: rect(40.0, 110.0, 30.0, 35.0),
            },
            Element {
                kind: "equation",
                span: Span::detached(),
                rect: rect(29.0, 152.0, 7.0, 11.0),
            },
        ];
        let rows = page.rows();
        let texts: Vec<String> = rows
            .iter()
            .map(|row| page.text(page.row_chars(row)))
            .collect();
        assert_eq!(texts, ["avant", "a xyz b", "avec y dedans"]);
        let blocks: Vec<bool> = rows.iter().map(|row| row.block).collect();
        assert_eq!(blocks, [false, true, false]);
        assert_eq!(rows[1].rect, rect(40.0, 110.0, 30.0, 35.0));
        assert!(rows.iter().all(|row| row.starts_paragraph));
    }

    #[test]
    fn a_word_is_taken_within_its_line() {
        let page = page(&["ab, cd", "ef"]);
        assert_eq!(page.text(0..page.chars.len()), "ab, cd ef");
        assert_eq!(page.word_at(5), 4..6);
    }

    #[test]
    fn char_at_takes_the_nearest_line_then_the_nearest_char() {
        let page = page(&["abc", "def"]);
        assert_eq!(page.char_at(6.0, 99.0), Some(1));
        assert_eq!(page.char_at(100.0, 111.0), Some(5));
        assert_eq!(page.char_at(-5.0, 300.0), Some(3));
    }
}
