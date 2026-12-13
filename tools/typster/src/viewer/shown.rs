//! What an agent highlights to show it to the user (`show_in_preview`):
//! passages of the source, highlighted in the text as with a highlighter
//! pen, carried over the edits, until Escape.

use std::ops::Range;
use std::path::PathBuf;

use gpui::{Context, Rgba};

use super::{LINE_PADDING, Overlay, Viewer, annotate, padded};
use crate::anchor::{self, Moved};
use crate::document::{Files, Rect};
use crate::layout::Layout;
use crate::theme;

/// How strongly a highlight colours the text under it.
const OPACITY: f32 = 0.3;

/// A passage highlighted for the user.
pub(super) struct Shown {
    path: PathBuf,
    /// Its bytes in the source as compiled.
    range: Range<usize>,
    color: Rgba,
    /// Where it shows, page by page, one rectangle per line, once found.
    parts: Vec<(usize, Vec<Rect>)>,
    /// Brought into view once found.
    revealed: bool,
}

/// A passage to highlight, as the agent gives it: a byte range of the file
/// on disk, with its text and the text around it.
pub(super) struct Asked {
    pub path: PathBuf,
    pub range: Range<usize>,
    pub source: String,
    pub before: String,
    pub after: String,
    pub color: String,
    pub add: bool,
}

/// `#rrggbb`, or else the yellow of a highlighter.
fn parse_color(color: &str) -> Rgba {
    match u32::from_str_radix(color.trim_start_matches('#'), 16) {
        Ok(value) if color.len() == 7 => gpui::rgb(value),
        _ => theme::yellow(),
    }
}

impl Viewer {
    /// Highlights a passage the agent asked to show, and brings it into
    /// view. An error tells why it cannot be.
    pub(super) fn highlight(&mut self, asked: Asked, cx: &mut Context<Self>) -> Result<(), String> {
        let snapshot = self
            .snapshot
            .clone()
            .ok_or("the document has not compiled yet")?;
        let path = std::fs::canonicalize(&asked.path).unwrap_or(asked.path);
        let source = snapshot
            .files
            .id(&path)
            .and_then(|id| snapshot.files.source_of(id))
            .ok_or_else(|| format!("{} is not part of the document", path.display()))?;
        let text = source.text();
        // The text compiled may not be the file on disk yet.
        let range = if text.get(asked.range.clone()) == Some(asked.source.as_str()) {
            asked.range
        } else {
            anchor::find_again(
                text,
                &asked.source,
                &asked.before,
                &asked.after,
                asked.range.start,
            )
            .ok_or("the passage is no longer in the text typster compiled")?
        };
        if !asked.add {
            self.shown.clear();
        }
        self.shown.push(Shown {
            path,
            range,
            color: parse_color(&asked.color),
            parts: Vec::new(),
            revealed: false,
        });
        if self.all_texts().is_some() {
            self.place_shown();
            let last = self
                .shown
                .last()
                .is_some_and(|shown| shown.parts.is_empty());
            if last {
                self.shown.pop();
                return Err("the passage shows nowhere in the document".into());
            }
        }
        cx.notify();
        Ok(())
    }

    /// Carries the passages over the edits between two compilations; those
    /// deleted go.
    pub(super) fn carry_shown(&mut self, old: &Files, new: &Files) {
        self.shown.retain_mut(|shown| {
            let texts = old
                .id(&shown.path)
                .and_then(|id| old.source_of(id))
                .zip(new.id(&shown.path).and_then(|id| new.source_of(id)));
            let Some((before, after)) = texts else {
                return true;
            };
            if before.text() == after.text() {
                return true;
            }
            match anchor::carry(before.text(), after.text(), shown.range.clone()) {
                Moved::Kept(range) | Moved::Edited(range) if !range.is_empty() => {
                    shown.range = range;
                    true
                }
                _ => false,
            }
        });
    }

    /// Finds where the passages show, once the text of the pages is known,
    /// and brings a new one into view.
    pub(super) fn place_shown(&mut self) {
        let (Some(snapshot), Some(texts)) = (self.snapshot.clone(), self.all_texts()) else {
            return;
        };
        let layout = self.layout();
        let (near, _) = layout.locate(self.scroll.y + self.viewport.1 / 2.0);
        let mut reveal = None;
        for shown in &mut self.shown {
            shown.parts = snapshot
                .files
                .id(&shown.path)
                .and_then(|id| {
                    annotate::find_source(id, shown.range.clone(), near, &snapshot.files, &texts)
                })
                .unwrap_or_default();
            if !shown.revealed
                && let Some(first) = shown.parts.first()
            {
                shown.revealed = true;
                reveal = Some(first.clone());
            }
        }
        if let Some((page, rects)) = reveal
            && page < layout.page_count()
        {
            self.bring_into_view(page, &rects, &layout);
        }
    }

    /// The highlights on the pages in view.
    pub(super) fn shown_overlays(
        &self,
        layout: &Layout,
        visible: &Range<usize>,
        out: &mut Vec<Overlay>,
    ) {
        for shown in &self.shown {
            for (page, rects) in &shown.parts {
                if !visible.contains(page) {
                    continue;
                }
                for rect in padded(rects, LINE_PADDING) {
                    out.push((
                        self.screen_rect(layout, *page, &rect, 0.0),
                        shown.color.opacity(OPACITY),
                    ));
                }
            }
        }
    }
}
