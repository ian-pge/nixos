//! A compiled document as the viewer shows it: the pages, a fingerprint of
//! each to tell which ones changed, and the sources it was compiled from, to
//! go from what is on a page back to the text that made it.

use std::collections::HashMap;
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime};
use typst::syntax::{FileId, LinkedNode, Side, Source, Span, SyntaxKind};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, World};
use typst_kit::fonts::FontStore;
use typst_layout::PagedDocument;

/// Size of a page in points, and a fingerprint of what is on it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PageInfo {
    pub width: f32,
    pub height: f32,
    pub hash: u128,
}

/// A rectangle on a page, in points from its top-left corner.
#[derive(Clone, Copy, Debug, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

impl Rect {
    pub fn bottom(&self) -> f32 {
        self.y + self.height
    }

    pub fn right(&self) -> f32 {
        self.x + self.width
    }

    pub fn center(&self) -> (f32, f32) {
        (self.x + self.width / 2.0, self.y + self.height / 2.0)
    }

    pub fn contains(&self, x: f32, y: f32) -> bool {
        x >= self.x && x <= self.right() && y >= self.y && y <= self.bottom()
    }

    pub fn area(&self) -> f32 {
        self.width.max(0.0) * self.height.max(0.0)
    }
}

/// The smallest rectangle containing all of `rects`.
pub fn union(rects: impl IntoIterator<Item = Rect>) -> Rect {
    let mut rects = rects.into_iter();
    let Some(first) = rects.next() else {
        return Rect::default();
    };
    let (mut left, mut top) = (first.x, first.y);
    let (mut right, mut bottom) = (first.right(), first.bottom());
    for rect in rects {
        left = left.min(rect.x);
        top = top.min(rect.y);
        right = right.max(rect.right());
        bottom = bottom.max(rect.bottom());
    }
    Rect {
        x: left,
        y: top,
        width: right - left,
        height: bottom - top,
    }
}

/// A place in a source file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    pub path: PathBuf,
    /// Byte offset.
    pub offset: usize,
    /// From 1.
    pub line: usize,
    /// From 1, in characters.
    pub column: usize,
}

/// A problem found while compiling, located in its file when it has one.
#[derive(Clone, Debug)]
pub struct Diagnostic {
    pub error: bool,
    pub message: String,
    pub place: Option<Place>,
    pub hints: Vec<String>,
}

impl Diagnostic {
    /// `main.typ:12:5: message`, for the status bar.
    pub fn summary(&self, root: &Path) -> String {
        match &self.place {
            Some(place) => format!(
                "{}:{}:{} {}",
                place
                    .path
                    .strip_prefix(root)
                    .unwrap_or(&place.path)
                    .display(),
                place.line,
                place.column,
                self.message
            ),
            None => self.message.clone(),
        }
    }
}

/// The sources a document was compiled from, as they were then. This is
/// also a Typst world, enough for the IDE functions that map clicks to
/// sources.
pub struct Files {
    main: FileId,
    sources: HashMap<FileId, Source>,
    paths: HashMap<FileId, PathBuf>,
    library: Arc<LazyHash<Library>>,
    fonts: Arc<FontStore>,
}

impl Files {
    pub fn new(
        main: FileId,
        sources: HashMap<FileId, Source>,
        paths: HashMap<FileId, PathBuf>,
        library: Arc<LazyHash<Library>>,
        fonts: Arc<FontStore>,
    ) -> Self {
        Self {
            main,
            sources,
            paths,
            library,
            fonts,
        }
    }

    pub fn source_of(&self, id: FileId) -> Option<&Source> {
        self.sources.get(&id)
    }

    pub fn path(&self, id: FileId) -> Option<&Path> {
        self.paths.get(&id).map(PathBuf::as_path)
    }

    /// The file at `path`, if the document was compiled from it.
    pub fn id(&self, path: &Path) -> Option<FileId> {
        self.paths
            .iter()
            .find(|(id, other)| other.as_path() == path && self.sources.contains_key(id))
            .map(|(id, _)| *id)
    }

    /// Whether the file is part of the project rather than a package.
    pub fn in_project(&self, id: FileId) -> bool {
        matches!(id.root(), typst::syntax::VirtualRoot::Project)
    }

    /// The bytes a span covers.
    pub fn range(&self, span: Span) -> Option<(FileId, Range<usize>)> {
        let id = span.id()?;
        let node = self.sources.get(&id)?.find(span)?;
        Some((id, node.range()))
    }

    /// Where a glyph comes from: its span and the offset into it, as frames
    /// give them.
    pub fn offset(&self, span: Span, offset: u16) -> Option<(FileId, usize)> {
        let id = span.id()?;
        let node = self.sources.get(&id)?.find(span)?;
        let range = node.range();
        let at = if matches!(node.kind(), SyntaxKind::Text | SyntaxKind::MathText) {
            (range.start + usize::from(offset)).min(range.end)
        } else {
            range.start
        };
        Some((id, at))
    }

    /// The bytes of the source a character of a page stands for: the
    /// character itself in a piece of text, or else the whole node that
    /// made it, like `--` for a dash or `#sym.alpha`.
    pub fn char_range(&self, span: Span, offset: u16) -> Option<(FileId, Range<usize>)> {
        let id = span.id()?;
        let source = self.sources.get(&id)?;
        let node = source.find(span)?;
        let range = node.range();
        if !matches!(node.kind(), SyntaxKind::Text | SyntaxKind::MathText) {
            return Some((id, range));
        }
        let at = (range.start + usize::from(offset)).min(range.end);
        let length = source
            .text()
            .get(at..range.end)
            .and_then(|rest| rest.chars().next())
            .map_or(0, char::len_utf8);
        Some((id, at..at + length))
    }

    /// The syntax nodes that make what `range` of a file shows: the leaves
    /// it touches and the nodes wholly inside it, each with its bytes and
    /// whether it is a piece of text, whose characters each have their own
    /// offset.
    pub fn spans_in(&self, id: FileId, range: Range<usize>) -> Vec<(Span, Range<usize>, bool)> {
        fn walk(
            node: &LinkedNode,
            range: &Range<usize>,
            out: &mut Vec<(Span, Range<usize>, bool)>,
        ) {
            let own = node.range();
            if own.end <= range.start || own.start >= range.end {
                return;
            }
            let leaf = node.children().len() == 0;
            let inside = own.start >= range.start && own.end <= range.end;
            if (leaf || inside) && !node.span().is_detached() {
                let text = matches!(node.kind(), SyntaxKind::Text | SyntaxKind::MathText);
                out.push((node.span(), own, text));
            }
            for child in node.children() {
                walk(&child, range, out);
            }
        }
        let mut out = Vec::new();
        if let Some(source) = self.sources.get(&id) {
            walk(&LinkedNode::new(source.root()), &range, &mut out);
        }
        out
    }

    /// A byte offset of a file as a place with its line and column.
    pub fn place(&self, id: FileId, offset: usize) -> Option<Place> {
        let source = self.sources.get(&id)?;
        let offset = offset.min(source.text().len());
        let (line, column) = source.lines().byte_to_line_column(offset)?;
        Some(Place {
            path: self.paths.get(&id)?.clone(),
            offset,
            line: line + 1,
            column: column + 1,
        })
    }

    /// The byte offset of a line (from 1) and column (from 1, in characters)
    /// of a file; past the end of a line is its end.
    pub fn offset_of(&self, id: FileId, line: usize, column: usize) -> Option<usize> {
        let lines = self.sources.get(&id)?.lines();
        let line = line
            .saturating_sub(1)
            .min(lines.len_lines().saturating_sub(1));
        let range = lines.line_to_range(line)?;
        let text = &lines.text()[range.clone()];
        let end = text.trim_end_matches(['\n', '\r']).len();
        let skipped: usize = text[..end]
            .chars()
            .take(column.saturating_sub(1))
            .map(char::len_utf8)
            .sum();
        Some(range.start + skipped)
    }

    /// The span of the text leaf nearest to `offset`, looking at most a few
    /// leaves away, and the offset into it: what a page shows of that spot.
    pub fn text_at(&self, id: FileId, offset: usize) -> Option<(Span, u16)> {
        let source = self.sources.get(&id)?;
        let root = LinkedNode::new(source.root());
        let is_text = |node: &LinkedNode| {
            matches!(node.kind(), SyntaxKind::Text | SyntaxKind::MathText)
                && !node.span().is_detached()
        };
        let into = |node: &LinkedNode| {
            let range = node.range();
            let inside = offset.clamp(range.start, range.end) - range.start;
            (node.span(), u16::try_from(inside).unwrap_or(u16::MAX))
        };
        for side in [Side::Before, Side::After] {
            if let Some(leaf) = root.leaf_at(offset, side)
                && is_text(&leaf)
            {
                return Some(into(&leaf));
            }
        }
        // Text before the offset first, what was just typed, unless the
        // offset starts a line with something on it, like `== Title` with
        // the cursor at the start: then that line.
        let text = source.text();
        let line_start = text.get(..offset)?.rfind('\n').map_or(0, |at| at + 1);
        let line_end = text[offset..]
            .find('\n')
            .map_or(text.len(), |at| offset + at);
        let forward_first = text[line_start..offset].trim().is_empty()
            && !text[line_start..line_end].trim().is_empty();
        let leaf = root.leaf_at(offset, Side::After)?;
        let mut forward = leaf.clone();
        let mut backward = leaf;
        for _ in 0..16 {
            for step_forward in [forward_first, !forward_first] {
                let (from, next) = if step_forward {
                    let next = forward.next_leaf();
                    (&mut forward, next)
                } else {
                    let next = backward.prev_leaf();
                    (&mut backward, next)
                };
                if let Some(next) = next {
                    if is_text(&next) {
                        return Some(into(&next));
                    }
                    *from = next;
                }
            }
        }
        None
    }
}

impl World for Files {
    fn library(&self) -> &LazyHash<Library> {
        &self.library
    }

    fn book(&self) -> &LazyHash<FontBook> {
        self.fonts.book()
    }

    fn main(&self) -> FileId {
        self.main
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        self.sources
            .get(&id)
            .cloned()
            .ok_or(FileError::AccessDenied)
    }

    fn file(&self, _: FileId) -> FileResult<Bytes> {
        Err(FileError::AccessDenied)
    }

    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.font(index)
    }

    fn today(&self, _: Option<typst::foundations::Duration>) -> Option<Datetime> {
        None
    }
}

impl typst_ide::IdeWorld for Files {
    fn upcast(&self) -> &dyn World {
        self
    }
}

/// Where the edit that led to a compilation is.
#[derive(Clone, Debug)]
pub struct Edit {
    pub path: PathBuf,
    /// Byte offset in the new text where the edit began: before what an
    /// agent wrote, or `offset` itself after a deletion.
    pub start: usize,
    /// Byte offset in the new text, just after what was typed.
    pub offset: usize,
    /// When the editor sent it, to measure how long it took to show.
    pub sent: Option<Instant>,
}

/// A successful compilation.
pub struct Snapshot {
    /// Counts successful compilations.
    pub generation: u64,
    pub document: Arc<PagedDocument>,
    pub pages: Vec<PageInfo>,
    pub files: Arc<Files>,
    pub warnings: Vec<Diagnostic>,
    pub compiled_in: Duration,
    pub edit: Option<Edit>,
}

impl Snapshot {
    /// Where the innermost heading or figure around `offset` of file `id`
    /// was laid out, as a page and a height on it: typing in a heading leads
    /// to the heading rather than to its copy in the outline.
    pub fn element_at(&self, id: FileId, offset: usize) -> Option<(usize, f32)> {
        let introspector = self.document.introspector();
        introspector
            .elements()
            .all()
            .filter(|element| {
                element.span().id() == Some(id) && element.can::<dyn typst::model::Outlinable>()
            })
            .filter_map(|element| {
                let (_, range) = self.files.range(element.span())?;
                if offset < range.start || offset > range.end {
                    return None;
                }
                let position = introspector.position(element.location()?)?;
                Some((range.len(), position))
            })
            .min_by_key(|(length, _)| *length)
            .map(|(_, position)| (position.page.get() - 1, position.point.y.to_pt() as f32))
    }

    /// The pages that differ from those of `previous`.
    pub fn changed_pages(&self, previous: &[PageInfo]) -> Vec<usize> {
        self.pages
            .iter()
            .enumerate()
            .filter(|(index, page)| previous.get(*index).map(|old| old.hash) != Some(page.hash))
            .map(|(index, _)| index)
            .collect()
    }
}
