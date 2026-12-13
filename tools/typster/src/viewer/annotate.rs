//! Notes: highlighted passages with comments, and drawings, kept in the
//! project's notes file where the agent reads them.
//!
//! A note is anchored in the source: the passage it was taken on, as a byte
//! range of its file. While the file is edited, in Zed or on disk, the range
//! follows the edits, and the note shows wherever that source shows on the
//! pages. A drawing moves as much as what it hangs on.
//!
//! Enter comments the line of the cursor or the lines selected. A comment
//! shows as a mark in the right margin, a dot beside one line or a bar beside
//! several, blue as the cursor for the user's and violet for the agent's,
//! unless it gave a colour; marks that
//! would overlap go side by side. A click on a mark takes the note: its
//! passage is tinted and its comment shows. `]` and `[` go from note to note;
//! on a note, Enter or `a` edits its comment, `r` resolves it, `x` deletes it.
//! Tab shows the list.

use std::collections::HashMap;
use std::ops::Range;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use futures::StreamExt;
use gpui::{
    AnyElement, Bounds, ClipboardItem, Context, MouseButton, Rgba, Window, div, point, prelude::*,
    px, size,
};
use typst::syntax::{FileId, Span};

use super::caret::Mode;
use super::{INPUT_LINES, Overlay, Prompt, Viewer};
use crate::anchor::{self, Moved};
use crate::document::{Files, Rect, union};
use crate::layout::Layout;
use crate::notes::{self, Author, Kind, Note};
use crate::text::PageText;
use crate::{sketch, theme, watch};

/// Room between a drawing and the frame around it once taken, in points.
const DRAWING_PADDING: f32 = 4.0;
/// How wide the edge of the notes panel the mouse takes is, in pixels.
const SIDEBAR_EDGE: f32 = 6.0;
/// How long new places of notes wait before they are written, while the
/// edits go on.
const SAVE_DELAY: Duration = Duration::from_secs(1);
/// A drawing moves when what it hangs on moves more than this, in points.
const MIN_SHIFT: f32 = 0.05;
/// The marks of the comments in the right margin: room from the text, in
/// points and at least and at most on screen; then, on screen, the room each
/// mark side by side takes, more than the largest dot. Dots and bars are
/// those of the line cursor, see [`super::lines::dot_diameter`].
const MARK_GAP: f32 = 15.0;
const MARK_GAP_MIN: f32 = 12.0;
const MARK_GAP_MAX: f32 = 26.0;
const MARK_LANE: f32 = 23.0;
/// How strongly the marks show their colour, all alike.
const MARK_OPACITY: f32 = 0.85;

/// Where a note shows: on one page, or on several when its passage goes on
/// over a page break. One rectangle per line.
#[derive(Clone, Debug, Default)]
pub(super) struct NotePlace {
    pub parts: Vec<(usize, Vec<Rect>)>,
}

impl NotePlace {
    fn page(&self) -> usize {
        self.parts.first().map_or(0, |(page, _)| *page)
    }

    fn top(&self) -> f32 {
        self.parts
            .first()
            .and_then(|(_, rects)| rects.first())
            .map_or(0.0, |rect| rect.y)
    }

    fn contains(&self, page: usize, x: f32, y: f32) -> bool {
        self.parts
            .iter()
            .filter(|(other, _)| *other == page)
            .flat_map(|(_, rects)| rects)
            .any(|rect| {
                x >= rect.x - 1.0
                    && x <= rect.right() + 1.0
                    && y >= rect.y - 1.0
                    && y <= rect.bottom() + 1.0
            })
    }

    fn area(&self) -> f32 {
        self.parts
            .iter()
            .flat_map(|(_, rects)| rects)
            .map(Rect::area)
            .sum()
    }
}

/// The comments beside the line of the cursor, opened with shift-enter: one
/// of them is chosen with j and k.
pub(super) struct Chooser {
    notes: Vec<u32>,
    index: usize,
}

/// A comment's mark in the right margin, in points of its page.
pub(super) struct NoteMark {
    pub id: u32,
    pub rect: Rect,
    pub color: Rgba,
}

/// The colour of a note's mark: the one its author chose, or else that of
/// the line cursor for the user's and violet for the agent's.
fn note_color(note: &Note) -> Rgba {
    let chosen = u32::from_str_radix(note.color.trim_start_matches('#'), 16).ok();
    match (chosen, note.author) {
        (Some(color), _) if note.color.len() == 7 => gpui::rgb(color),
        (_, Author::User) => theme::sapphire(),
        (_, Author::Agent) => theme::mauve(),
    }
}

/// Where a note's source shows now.
struct Found {
    place: NotePlace,
    /// For a drawing, where what it hangs on is.
    anchor: Option<Rect>,
}

/// What a new note is anchored to in the source.
pub(super) struct Anchoring {
    pub path: PathBuf,
    pub range: Range<usize>,
    /// What a drawing hangs on: `text`, `figure`, `image`…
    pub element: String,
    /// Where it is on the page, for a drawing.
    pub anchor: Option<Rect>,
    /// How it reads on the page.
    pub quote: String,
}

impl Viewer {
    pub(super) fn load_notes(&mut self, cx: &mut Context<Self>) {
        // Places found since the last write are kept.
        if self.moved_notes {
            self.save_positions(cx);
        }
        match self.store.notes() {
            Ok(notes) => {
                // The notes followed keep up with a new numbering.
                self.selected_note = self
                    .selected_note
                    .and_then(|id| renumbered(&self.notes, &notes, id));
                if let Some(Prompt::Comment { note, .. }) = &mut self.prompt
                    && let Some(id) = renumbered(&self.notes, &notes, *note)
                {
                    *note = id;
                }
                if let Some(chooser) = &mut self.chooser {
                    let chosen = chooser.notes.get(chooser.index).copied();
                    chooser.notes = chooser
                        .notes
                        .iter()
                        .filter_map(|id| renumbered(&self.notes, &notes, *id))
                        .collect();
                    chooser.index = chosen
                        .and_then(|id| renumbered(&self.notes, &notes, id))
                        .and_then(|id| chooser.notes.iter().position(|other| *other == id))
                        .unwrap_or(0)
                        .min(chooser.notes.len().saturating_sub(1));
                    if chooser.notes.is_empty() {
                        self.chooser = None;
                    }
                }
                self.notes = notes;
                self.verify_notes(cx);
                self.place_notes(cx);
            }
            Err(error) => self.show_notice(format!("{error:#}"), cx),
        }
        cx.notify();
    }

    /// Reads the notes again whenever someone else, like the agent through
    /// `typster mcp`, changes them.
    pub(super) fn watch_notes(&mut self, cx: &mut Context<Self>) {
        let directory = self.store.directory();
        if self.notes_watcher.is_some() {
            return;
        }
        if !directory.is_dir() {
            self.watch_for_notes_directory(&directory, cx);
            return;
        }
        let (watcher, mut changes) = match watch::watch(&directory, vec!["notes.json".into()]) {
            Ok(watching) => watching,
            Err(error) => {
                log::warn!("not watching {}: {error:#}", directory.display());
                return;
            }
        };
        cx.spawn(async move |this, cx| {
            while changes.next().await.is_some() {
                cx.background_executor()
                    .timer(Duration::from_millis(50))
                    .await;
                while changes.try_recv().is_ok() {}
                if this.update(cx, |this, cx| this.load_notes(cx)).is_err() {
                    return;
                }
            }
        })
        .detach();
        self.notes_watcher = Some(watcher);
    }

    /// A project without notes yet: their directory is made with the first
    /// one, maybe by the agent. Once it is there, the notes are watched.
    fn watch_for_notes_directory(&mut self, directory: &std::path::Path, cx: &mut Context<Self>) {
        let (Some(parent), Some(name)) = (directory.parent(), directory.file_name()) else {
            return;
        };
        let (watcher, mut created) = match watch::watch(parent, vec![name.to_os_string()]) {
            Ok(watching) => watching,
            Err(error) => {
                log::warn!("not watching {}: {error:#}", parent.display());
                return;
            }
        };
        cx.spawn(async move |this, cx| {
            let _watcher = watcher;
            while created.next().await.is_some() {
                let watching = this.update(cx, |this, cx| {
                    this.watch_notes(cx);
                    this.load_notes(cx);
                    this.notes_watcher.is_some()
                });
                if !matches!(watching, Ok(false)) {
                    return;
                }
            }
        })
        .detach();
    }

    /// Changes the notes file under its lock, along with the places found
    /// since the last write, then shows the notes as they are now.
    pub(super) fn change_notes<T>(
        &mut self,
        change: impl FnOnce(&mut Vec<Note>) -> T,
        cx: &mut Context<Self>,
    ) -> Option<T> {
        let placed = self.moved_notes.then(|| self.notes.clone());
        self.moved_notes = false;
        let result = self.store.update(|notes| {
            if let Some(placed) = &placed {
                copy_positions(placed, notes);
            }
            change(notes)
        });
        match result {
            Ok((result, notes)) => {
                self.notes = notes;
                self.watch_notes(cx);
                self.place_notes(cx);
                cx.notify();
                Some(result)
            }
            Err(error) => {
                self.show_notice(format!("{error:#}"), cx);
                None
            }
        }
    }

    /// Writes the places of the notes that moved.
    pub(super) fn save_positions(&mut self, cx: &mut Context<Self>) {
        if self.moved_notes {
            self.change_notes(|_| (), cx);
        }
    }

    /// Writes the places of the notes once the edits pause.
    fn schedule_save(&mut self, cx: &mut Context<Self>) {
        self.moved_notes = true;
        if self.save_scheduled {
            return;
        }
        self.save_scheduled = true;
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(SAVE_DELAY).await;
            this.update(cx, |this, cx| {
                this.save_scheduled = false;
                this.save_positions(cx);
            })
            .ok();
        })
        .detach();
    }

    /// Adds a note, numbered after the others of the project.
    pub(super) fn add_note(&mut self, note: Note, cx: &mut Context<Self>) -> Option<u32> {
        self.change_notes(
            move |notes| {
                let id = notes::next_id(notes);
                notes.push(Note { id, ..note });
                id
            },
            cx,
        )
    }

    pub(super) fn selected_note(&self) -> Option<&Note> {
        let id = self.selected_note?;
        self.notes.iter().find(|note| note.id == id)
    }

    /// The bytes of the source characters of a page come from: those of
    /// the file of the first one that has a source in the project.
    pub(super) fn source_of_chars(
        &self,
        page: usize,
        chars: Range<usize>,
    ) -> Option<(FileId, Range<usize>)> {
        let snapshot = self.snapshot.as_ref()?;
        let text = self.texts.get(page)?.as_ref()?;
        chars_source(&snapshot.files, text, chars)
    }

    /// A new note of `kind` on `page`, anchored in the source.
    pub(super) fn new_note(&self, kind: Kind, page: usize, anchoring: Anchoring) -> Option<Note> {
        let snapshot = self.snapshot.as_ref()?;
        let id = snapshot.files.id(&anchoring.path)?;
        let text = snapshot.files.source_of(id)?.text();
        let mut note = Note {
            id: 0,
            document: self.store.document.clone(),
            kind,
            author: Author::User,
            color: String::new(),
            created: notes::now(),
            comment: String::new(),
            file: self.store.relative(&anchoring.path),
            start: 0,
            end: 0,
            line: 1,
            column: 1,
            source: String::new(),
            before: String::new(),
            after: String::new(),
            quote: anchoring.quote,
            element: anchoring.element,
            detached: false,
            page: page + 1,
            rects: Vec::new(),
            strokes: Vec::new(),
            anchor: anchoring.anchor,
            image: None,
        };
        note.set_range(text, anchoring.range);
        Some(note)
    }

    /// Enter: comments the selected lines, or else the line of the cursor,
    /// whatever comments are there already.
    pub(super) fn comment_cursor(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some((page, range)) = self.selection().or_else(|| self.cursor_chars()) {
            self.comment_chars(page, range, window, cx);
        }
    }

    /// Makes a note of characters of a page and asks for its comment.
    fn comment_chars(
        &mut self,
        page: usize,
        range: std::ops::Range<usize>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(text) = self.page_text(page) else {
            return;
        };
        let Some((id, bytes)) = self.source_of_chars(page, range.clone()) else {
            self.show_notice("ce texte ne vient pas des fichiers du projet", cx);
            return;
        };
        let Some(path) = self
            .snapshot
            .as_ref()
            .and_then(|snapshot| snapshot.files.path(id))
            .map(PathBuf::from)
        else {
            return;
        };
        let anchoring = Anchoring {
            path,
            range: bytes,
            element: String::new(),
            anchor: None,
            quote: text.text(range.clone()),
        };
        let Some(mut note) = self.new_note(Kind::Highlight, page, anchoring) else {
            return;
        };
        note.rects = text.rects(range);
        let Some(id) = self.add_note(note, cx) else {
            return;
        };
        self.mode = Mode::Normal;
        self.selected_note = Some(id);
        self.open_comment(id, true, window, cx);
    }

    pub(super) fn open_comment(
        &mut self,
        id: u32,
        fresh: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let comment = self
            .notes
            .iter()
            .find(|note| note.id == id)
            .map(|note| note.comment.clone())
            .unwrap_or_default();
        self.open_prompt(
            Prompt::Comment { note: id, fresh },
            comment,
            "Commentaire pour l'agent",
            window,
            cx,
        );
    }

    /// shift-enter: the comments beside the line of the cursor, or the
    /// lines selected, to change one. A single one opens at once; of
    /// several, one is chosen with j and k, then Enter.
    pub(super) fn choose_comment(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let here = self.notes_at_cursor();
        let notes: Vec<u32> = self
            .notes_in_order()
            .into_iter()
            .map(|note| note.id)
            .filter(|id| here.contains(id))
            .collect();
        match notes.as_slice() {
            [] => {}
            [id] => {
                let id = *id;
                self.selected_note = Some(id);
                self.open_comment(id, false, window, cx);
            }
            _ => {
                let index = self
                    .selected_note
                    .and_then(|id| notes.iter().position(|other| *other == id))
                    .unwrap_or(0);
                self.selected_note = Some(notes[index]);
                self.chooser = Some(Chooser { notes, index });
                cx.notify();
            }
        }
    }

    /// j and k among the comments opened.
    pub(super) fn step_chosen(&mut self, down: bool, cx: &mut Context<Self>) {
        let Some(chooser) = &mut self.chooser else {
            return;
        };
        chooser.index = if down {
            (chooser.index + 1).min(chooser.notes.len() - 1)
        } else {
            chooser.index.saturating_sub(1)
        };
        self.selected_note = Some(chooser.notes[chooser.index]);
        cx.notify();
    }

    /// Enter among the comments opened: the one chosen opens in the field
    /// at the bottom, to change it.
    pub(super) fn edit_chosen(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(chooser) = self.chooser.take() else {
            return;
        };
        if let Some(&id) = chooser.notes.get(chooser.index) {
            self.selected_note = Some(id);
            self.open_comment(id, false, window, cx);
        }
    }

    /// x among the comments opened: deletes the one chosen.
    pub(super) fn delete_chosen(&mut self, cx: &mut Context<Self>) {
        let Some(chooser) = &mut self.chooser else {
            return;
        };
        let id = chooser.notes.remove(chooser.index);
        chooser.index = chooser.index.min(chooser.notes.len().saturating_sub(1));
        let next = chooser.notes.get(chooser.index).copied();
        if next.is_none() {
            self.chooser = None;
        }
        self.remove_note(id, cx);
        self.selected_note = next;
        self.show_info(format!("note {id} supprimée"), cx);
    }

    /// The comments opened with shift-enter, at the bottom of the window as
    /// the field they open in, their text `text` pixels high: each its dot,
    /// its number and its comment on one line, the one chosen lit.
    pub(super) fn render_chooser(&self, text: f32) -> Option<AnyElement> {
        let chooser = self.chooser.as_ref()?;
        let rows = chooser.notes.iter().enumerate().filter_map(|(index, id)| {
            let note = self.notes.iter().find(|note| note.id == *id)?;
            let color = note_color(note);
            let comment = match note.kind {
                Kind::Drawing if note.comment.is_empty() => "✎".to_string(),
                _ => note.comment.clone(),
            };
            Some(
                div()
                    .h(px(text * INPUT_LINES))
                    .px(px(text * 0.85))
                    .flex()
                    .items_center()
                    .gap(px(text * 0.5))
                    .when(index == chooser.index, |row| row.bg(color.opacity(0.15)))
                    .child(
                        div()
                            .flex_none()
                            .size(px(text * 0.6))
                            .rounded_full()
                            .bg(color),
                    )
                    .child(
                        div()
                            .flex_none()
                            .text_color(theme::subtext0())
                            .child(id.to_string()),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .overflow_hidden()
                            .whitespace_nowrap()
                            .text_ellipsis()
                            .child(comment),
                    ),
            )
        });
        Some(
            div()
                .flex_none()
                .w_full()
                .flex()
                .flex_col()
                .text_size(px(text))
                .line_height(px(text * 1.4))
                .bg(theme::base())
                .border_t_1()
                .border_color(theme::surface0())
                .text_color(theme::text())
                .children(rows)
                .into_any_element(),
        )
    }

    /// How tall the comments opened are, in pixels, their text `text`
    /// pixels high.
    pub(super) fn chooser_height(&self, text: f32) -> f32 {
        self.chooser.as_ref().map_or(0.0, |chooser| {
            chooser.notes.len() as f32 * text * INPUT_LINES + 1.0
        })
    }

    pub(super) fn save_comment(&mut self, id: u32, text: &str, cx: &mut Context<Self>) {
        let comment = text.trim().to_string();
        self.change_notes(
            |notes| {
                if let Some(note) = notes.iter_mut().find(|note| note.id == id) {
                    note.comment = comment;
                }
            },
            cx,
        );
    }

    pub(super) fn delete_note(&mut self, cx: &mut Context<Self>) {
        if let Some(id) = self.selected_note {
            self.remove_note(id, cx);
            self.show_info(format!("note {id} supprimée"), cx);
        }
    }

    /// Removes a note, and the picture of its drawing.
    pub(super) fn remove_note(&mut self, id: u32, cx: &mut Context<Self>) {
        if self.selected_note == Some(id) {
            self.selected_note = None;
        }
        let removed = self.change_notes(
            |notes| {
                let index = notes.iter().position(|note| note.id == id)?;
                Some(notes.remove(index))
            },
            cx,
        );
        if let Some(Some(note)) = removed
            && let Some(image) = &note.image
        {
            std::fs::remove_file(self.store.resolve(image)).ok();
        }
    }

    pub(super) fn yank_note(&mut self, cx: &mut Context<Self>) {
        let Some(note) = self.selected_note() else {
            return;
        };
        let quote = match note.kind {
            Kind::Highlight => note.quote.as_str(),
            Kind::Drawing => "",
        };
        let text = match (quote.is_empty(), note.comment.is_empty()) {
            (false, false) => format!("« {quote} » — {}", note.comment),
            (false, true) => quote.to_string(),
            _ => note.comment.clone(),
        };
        cx.write_to_clipboard(ClipboardItem::new_string(text));
        self.show_info("copié", cx);
    }

    /// The notes in reading order: those shown by page and from top to
    /// bottom, then the others.
    fn notes_in_order(&self) -> Vec<&Note> {
        let key = |note: &Note| {
            let place = self.places.get(&note.id);
            (
                place.is_none(),
                place.map_or(note.page_index(), NotePlace::page),
                place.map_or(0.0, NotePlace::top),
                note.id,
            )
        };
        let mut notes: Vec<&Note> = self.notes.iter().collect();
        notes.sort_by(|a, b| {
            let (a, b) = (key(a), key(b));
            a.0.cmp(&b.0)
                .then(a.1.cmp(&b.1))
                .then(a.2.total_cmp(&b.2))
                .then(a.3.cmp(&b.3))
        });
        notes
    }

    /// Takes a note: the cursor goes to its first line, or else, for a
    /// drawing on no text, the note is brought into view.
    pub(super) fn select_note(&mut self, id: u32, cx: &mut Context<Self>) {
        if self.go_to_note(id, cx) {
            return;
        }
        self.selected_note = Some(id);
        self.mode = Mode::Normal;
        if let Some(place) = self.places.get(&id) {
            let (page, rects) = place.parts[0].clone();
            let layout = self.layout();
            if page < layout.page_count() {
                self.bring_into_view(page, &rects, &layout);
            }
        }
        cx.notify();
    }

    /// The note at a point of a page: the comment whose mark is there, or
    /// else the drawing there, the smallest if several are.
    pub(super) fn note_at(&self, page: usize, x: f32, y: f32) -> Option<u32> {
        let layout = self.layout();
        let reach = 3.0 / layout.zoom.max(0.01);
        let marked = self.note_marks(&layout, page).into_iter().find(|mark| {
            x >= mark.rect.x - reach
                && x <= mark.rect.right() + reach
                && y >= mark.rect.y - reach
                && y <= mark.rect.bottom() + reach
        });
        if let Some(mark) = marked {
            return Some(mark.id);
        }
        let drawing = |id: &u32| {
            self.notes
                .iter()
                .any(|note| note.id == *id && note.kind == Kind::Drawing)
        };
        self.places
            .iter()
            .filter(|(id, place)| drawing(id) && place.contains(page, x, y))
            .min_by(|a, b| a.1.area().total_cmp(&b.1.area()))
            .map(|(id, _)| *id)
    }

    /// Checks the notes against the sources of the document, and looks for
    /// the passages that moved without them, as when the agent rewrote a
    /// file while no viewer was open.
    pub(super) fn verify_notes(&mut self, cx: &mut Context<Self>) {
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let mut moved = false;
        for note in &mut self.notes {
            if note.file.is_empty() {
                continue;
            }
            let path = self.store.resolve(&note.file);
            let Some(source) = snapshot
                .files
                .id(&path)
                .and_then(|id| snapshot.files.source_of(id))
            else {
                continue;
            };
            moved |= note.verify(source.text());
        }
        if moved {
            self.schedule_save(cx);
        }
    }

    /// Carries the passages of the notes over the edits between two
    /// compilations.
    pub(super) fn carry_notes(&mut self, old: &Files, new: &Files, cx: &mut Context<Self>) {
        let mut moved = false;
        for note in &mut self.notes {
            if note.file.is_empty() || note.detached {
                continue;
            }
            let path = self.store.resolve(&note.file);
            let texts = old
                .id(&path)
                .and_then(|id| old.source_of(id))
                .zip(new.id(&path).and_then(|id| new.source_of(id)));
            let Some((before, after)) = texts else {
                continue;
            };
            let (before, after) = (before.text(), after.text());
            if before == after {
                continue;
            }
            moved |= match anchor::carry(before, after, note.range()) {
                Moved::Kept(range) | Moved::Edited(range) => reanchor(note, after, range),
                Moved::Gone => {
                    note.detached = true;
                    true
                }
            };
        }
        if moved {
            self.schedule_save(cx);
        }
    }

    /// Finds where every note shows on the pages, once their text is known.
    pub(super) fn place_notes(&mut self, cx: &mut Context<Self>) {
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let Some(texts) = self.all_texts() else {
            return;
        };
        let mut places = HashMap::new();
        let mut moved = false;
        for index in 0..self.notes.len() {
            let note = &self.notes[index];
            if note.detached {
                continue;
            }
            let Some(found) = self.find_note(note, &snapshot.files, &texts) else {
                continue;
            };
            let note = &mut self.notes[index];
            let page = found.place.page();
            match (note.kind, found.anchor) {
                // A drawing moves as much as what it hangs on.
                (Kind::Drawing, Some(anchor)) => {
                    let old = note.anchor.unwrap_or(anchor);
                    let (dx, dy) = (anchor.x - old.x, anchor.y - old.y);
                    if dx.abs() > MIN_SHIFT
                        || dy.abs() > MIN_SHIFT
                        || note.anchor.is_none()
                        || note.page_index() != page
                    {
                        note.strokes = sketch::shift_strokes(&note.strokes, dx, dy);
                        note.rects = note
                            .rects
                            .iter()
                            .map(|rect| sketch::shift_rect(rect, dx, dy))
                            .collect();
                        note.anchor = Some(anchor);
                        note.page = page + 1;
                        moved = true;
                    }
                    let place = NotePlace {
                        parts: vec![(page, note.rects.clone())],
                    };
                    places.insert(note.id, place);
                }
                (Kind::Drawing, None) => {
                    places.insert(note.id, found.place);
                }
                (Kind::Highlight, _) => {
                    let (page, rects) = found.place.parts[0].clone();
                    if note.page_index() != page || note.rects != rects {
                        note.page = page + 1;
                        note.rects = rects;
                        moved = true;
                    }
                    places.insert(note.id, found.place);
                }
            }
        }
        self.places = places;
        if moved {
            self.schedule_save(cx);
        }
        cx.notify();
    }

    /// Where a note shows now.
    fn find_note(&self, note: &Note, files: &Files, texts: &[Arc<PageText>]) -> Option<Found> {
        if note.file.is_empty() {
            // A drawing on nothing from the source stays where it was made.
            let page = note.page_index();
            return (page < texts.len()).then(|| Found {
                place: NotePlace {
                    parts: vec![(page, note.rects.clone())],
                },
                anchor: None,
            });
        }
        let id = files.id(&self.store.resolve(&note.file))?;
        let on_element =
            note.kind == Kind::Drawing && !note.element.is_empty() && note.element != "text";
        if on_element && let Some((page, rect)) = find_element(note, id, files, texts) {
            return Some(Found {
                place: NotePlace {
                    parts: vec![(page, vec![rect])],
                },
                anchor: Some(rect),
            });
        }
        let parts = find_source(id, note.range(), note.page_index(), files, texts)?;
        let anchor = parts.first().and_then(|(_, rects)| rects.first().copied());
        Some(Found {
            place: NotePlace { parts },
            anchor,
        })
    }

    /// The frame of the drawing taken. Comments on text show by their marks
    /// in the margin only.
    pub(super) fn note_overlays(
        &self,
        layout: &Layout,
        visible: &Range<usize>,
        out: &mut Vec<Overlay>,
    ) {
        let Some(note) = self.selected_note() else {
            return;
        };
        let Some(place) = self.places.get(&note.id) else {
            return;
        };
        let color = note_color(note);
        for (page, rects) in &place.parts {
            if !visible.contains(page) {
                continue;
            }
            // A comment on text is shown by its mark in the margin only. A
            // drawing gets a frame; its strokes are painted on their own.
            if note.kind != Kind::Drawing {
                continue;
            }
            for rect in rects {
                let frame = self.screen_rect(layout, *page, rect, DRAWING_PADDING);
                out.push((frame, color.opacity(0.08)));
                out.extend(outline(frame, 1.5).map(|side| (side, color)));
            }
        }
    }

    /// The marks of the comments on the pages in view, on screen.
    pub(super) fn note_mark_shapes(
        &self,
        layout: &Layout,
        visible: &Range<usize>,
        out: &mut Vec<super::lines::Mark>,
    ) {
        for page in visible.clone() {
            for mark in self.note_marks(layout, page) {
                let bounds = self.screen_rect(layout, page, &mark.rect, 0.0);
                let radius = bounds.size.width.min(bounds.size.height) / 2.0;
                // The same whether the note is the one gone to or not.
                out.push((bounds, mark.color.opacity(MARK_OPACITY), radius));
            }
        }
    }

    /// The marks of the comments in the right margin of `page`, in points: a
    /// dot beside a line, a bar beside several, in the colour of who wrote
    /// it. Marks that would overlap go side by side, the earliest nearest to
    /// the text.
    pub(super) fn note_marks(&self, layout: &Layout, page: usize) -> Vec<NoteMark> {
        let zoom = layout.zoom.max(0.01);
        let rows = self
            .texts
            .get(page)
            .and_then(|text| text.as_ref())
            .map(|text| text.rows())
            .unwrap_or_default();
        // The middle of the row at height `y`, and its height.
        let row_at = |y: f32| {
            rows.iter()
                .find(|row| row.rect.y <= y && y <= row.rect.bottom())
                .map(|row| (row.rect.y + row.rect.height / 2.0, row.rect.height))
        };
        // What each mark stands beside: from the middle of its first line
        // to the middle of its last, the right edge of their column, and the
        // size of its dot, the cursor's on the same line.
        let mut beside: Vec<(u32, f32, f32, f32, f32, Rgba)> = Vec::new();
        for note in &self.notes {
            if note.kind != Kind::Highlight {
                continue;
            }
            let Some(place) = self.places.get(&note.id) else {
                continue;
            };
            for (_, rects) in place.parts.iter().filter(|(other, _)| *other == page) {
                let (Some(first), Some(last)) = (rects.first(), rects.last()) else {
                    continue;
                };
                let lines = union(rects.iter().copied());
                let right = rows
                    .iter()
                    .map(|row| row.rect)
                    .filter(|row| row.x < lines.right() && row.right() > lines.x)
                    .map(|row| row.right())
                    .fold(lines.right(), f32::max);
                let middle = |rect: &Rect| rect.y + rect.height / 2.0;
                let (start, height) =
                    row_at(middle(first)).unwrap_or((middle(first), first.height));
                let (end, _) = row_at(middle(last)).unwrap_or((middle(last), last.height));
                let diameter = super::lines::dot_diameter(height, zoom) / zoom;
                beside.push((
                    note.id,
                    start.min(end),
                    start.max(end),
                    right,
                    diameter,
                    note_color(note),
                ));
            }
        }
        beside.sort_by(|a, b| a.1.total_cmp(&b.1).then(a.0.cmp(&b.0)));

        let gap = (MARK_GAP * zoom).clamp(MARK_GAP_MIN, MARK_GAP_MAX) / zoom;
        let lane = MARK_LANE / zoom;
        // The bottom of the last mark of each lane, by column.
        let mut lanes: HashMap<i32, Vec<f32>> = HashMap::new();
        let mut marks = Vec::new();
        // A dot beside one line; beside several, the dot drawn out from the
        // first to the last, as the cursor's when selecting.
        for (id, start, end, right, size, color) in beside {
            let (top, bottom) = (start - size / 2.0, end + size / 2.0);
            let column = lanes.entry(right.round() as i32).or_default();
            let index = match column.iter().position(|end| *end + 0.5 / zoom < top) {
                Some(index) => index,
                None => {
                    column.push(f32::NEG_INFINITY);
                    column.len() - 1
                }
            };
            column[index] = bottom;
            let middle = right + gap + index as f32 * lane;
            marks.push(NoteMark {
                id,
                rect: Rect {
                    x: middle - size / 2.0,
                    y: top,
                    width: size,
                    height: bottom - top,
                },
                color,
            });
        }
        marks
    }

    /// Tab: the notes on the screen, in their order on the pages, each its
    /// dot, its number and its comment; those on the line of the cursor, or
    /// on the lines selected, lit in their colour. Its text is `text` pixels
    /// high, the size of the pages' text.
    pub(super) fn render_sidebar(
        &self,
        text: f32,
        layout: &Layout,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let at_cursor = self.notes_at_cursor();
        // On screen: some of its passage, or of its drawing, is in the
        // window as it is scrolled now.
        let (top, bottom) = (self.scroll.y, self.scroll.y + self.viewport.1);
        let on_screen = |page: usize, rect: &Rect| {
            let y = layout.top(page) + rect.y * layout.zoom;
            page < layout.page_count() && y < bottom && y + rect.height * layout.zoom > top
        };
        let notes: Vec<&Note> = self
            .notes_in_order()
            .into_iter()
            .filter(|note| {
                self.places.get(&note.id).is_some_and(|place| {
                    place
                        .parts
                        .iter()
                        .any(|(page, rects)| rects.iter().any(|rect| on_screen(*page, rect)))
                })
            })
            .collect();
        div()
            .relative()
            .w(px(text * self.sidebar_ems))
            .h_full()
            .flex_none()
            .flex()
            .flex_col()
            .bg(theme::mantle())
            .border_l_1()
            .border_color(theme::surface0())
            .text_size(px(text))
            .line_height(px(text * 1.4))
            .child(
                div()
                    .id("notes")
                    .flex_1()
                    .overflow_y_scroll()
                    .children(notes.into_iter().map(|note| {
                        let lit = at_cursor.contains(&note.id);
                        self.render_note(note, lit, text, cx)
                    })),
            )
            // The edge, which the mouse drags.
            .child(
                div()
                    .id("notes-edge")
                    .absolute()
                    .top_0()
                    .left_0()
                    .h_full()
                    .w(px(SIDEBAR_EDGE))
                    .cursor_col_resize()
                    .hover(|edge| edge.bg(theme::surface0()))
                    .when(self.resizing_sidebar, |edge| edge.bg(theme::surface0()))
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|this, _, _, cx| {
                            this.resizing_sidebar = true;
                            cx.stop_propagation();
                        }),
                    ),
            )
            .into_any_element()
    }

    fn render_note(
        &self,
        note: &Note,
        lit: bool,
        text: f32,
        cx: &mut Context<Self>,
    ) -> impl IntoElement + use<> {
        let id = note.id;
        let color = note_color(note);
        let lit = lit || self.selected_note == Some(id);
        let comment = match note.kind {
            Kind::Drawing if note.comment.is_empty() => "✎".to_string(),
            _ => note.comment.clone(),
        };
        let dot = text * 0.6;
        div()
            .id(("note", u64::from(id)))
            .px(px(text * 0.8))
            .py(px(text * 0.5))
            .flex()
            .items_start()
            .gap(px(text * 0.5))
            .border_b_1()
            .border_color(theme::surface0())
            .cursor_pointer()
            .when(lit, |item| item.bg(color.opacity(0.15)))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, _, _, cx| this.select_note(id, cx)),
            )
            .child(
                // The dot, in the middle of the first line.
                div()
                    .flex_none()
                    .h(px(text * 1.4))
                    .flex()
                    .items_center()
                    .child(div().size(px(dot)).rounded_full().bg(color)),
            )
            .child(
                div()
                    .flex_none()
                    .text_color(theme::subtext0())
                    .child(id.to_string()),
            )
            // It may get narrower than its words, which then go to the line.
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .whitespace_normal()
                    .text_color(theme::text())
                    .child(comment),
            )
    }
}

/// The bytes of the source characters of a page come from: those of the
/// file of the first one that has a source in the project.
fn chars_source(
    files: &Files,
    text: &PageText,
    chars: Range<usize>,
) -> Option<(FileId, Range<usize>)> {
    let mut found: Option<(FileId, Range<usize>)> = None;
    for ch in text.chars.get(chars)? {
        if ch.span.is_detached() {
            continue;
        }
        let Some((id, range)) = files.char_range(ch.span, ch.offset) else {
            continue;
        };
        if !files.in_project(id) {
            continue;
        }
        match &mut found {
            None => found = Some((id, range)),
            Some((file, bytes)) if *file == id => {
                bytes.start = bytes.start.min(range.start);
                bytes.end = bytes.end.max(range.end);
            }
            Some(_) => {}
        }
    }
    found.filter(|(_, range)| !range.is_empty())
}

/// Anchors a note to `range` of `text`. Returns whether that changed it.
fn reanchor(note: &mut Note, text: &str, range: Range<usize>) -> bool {
    let key = |note: &Note| {
        (
            note.start,
            note.end,
            note.line,
            note.column,
            note.source.clone(),
            note.before.clone(),
            note.after.clone(),
            note.detached,
        )
    };
    let before = key(note);
    note.set_range(text, range);
    key(note) != before
}

/// Whether two notes, read at different times, are the same one, whatever
/// their numbers: the agent can number the notes again.
fn same_note(a: &Note, b: &Note) -> bool {
    a.document == b.document && a.created == b.created && a.kind == b.kind && a.author == b.author
}

/// The number that note `id` of `before` has in `after`, when it is still
/// there. Notes made in the same second are told apart by their comment.
fn renumbered(before: &[Note], after: &[Note], id: u32) -> Option<u32> {
    let Some(old) = before.iter().find(|note| note.id == id) else {
        return after.iter().any(|note| note.id == id).then_some(id);
    };
    let alike: Vec<&Note> = after.iter().filter(|note| same_note(note, old)).collect();
    alike
        .iter()
        .find(|note| note.id == id)
        .or_else(|| alike.iter().find(|note| note.comment == old.comment))
        .or_else(|| alike.first())
        .map(|note| note.id)
}

/// Copies where the notes of `placed` are to the same notes of `notes`,
/// leaving what others may have changed (comments, colours, status).
fn copy_positions(placed: &[Note], notes: &mut [Note]) {
    for note in notes {
        let Some(mine) = placed
            .iter()
            .find(|other| other.id == note.id && same_note(other, note))
        else {
            continue;
        };
        note.file.clone_from(&mine.file);
        note.start = mine.start;
        note.end = mine.end;
        note.line = mine.line;
        note.column = mine.column;
        note.source.clone_from(&mine.source);
        note.before.clone_from(&mine.before);
        note.after.clone_from(&mine.after);
        note.detached = mine.detached;
        note.page = mine.page;
        note.rects.clone_from(&mine.rects);
        note.strokes.clone_from(&mine.strokes);
        note.anchor = mine.anchor;
    }
}

/// One showing of a passage on a page: its characters, in page order, and
/// the first and last bytes of the source they show.
struct Showing {
    indices: Vec<usize>,
    first: usize,
    last: usize,
}

/// The showings of the source `range` on a page. The same source can show
/// several times, as a heading does in the outline and in running headers:
/// a new showing starts where the source goes backwards.
fn showings(
    text: &PageText,
    spans: &[(Span, Range<usize>, bool)],
    range: &Range<usize>,
) -> Vec<Showing> {
    let mut matched: Vec<(usize, usize)> = Vec::new();
    for (span, node, is_text) in spans {
        for &index in text.chars_of(*span) {
            let at = if *is_text {
                node.start + usize::from(text.chars[index].offset)
            } else {
                node.start.max(range.start)
            };
            if *is_text && !range.contains(&at) {
                continue;
            }
            matched.push((index, at));
        }
    }
    matched.sort_unstable();
    matched.dedup_by_key(|(index, _)| *index);
    let mut showings: Vec<Showing> = Vec::new();
    let mut previous = None;
    for (index, at) in matched {
        match showings.last_mut() {
            Some(showing) if previous.is_some_and(|previous| at >= previous) => {
                showing.indices.push(index);
                showing.first = showing.first.min(at);
                showing.last = showing.last.max(at);
            }
            _ => showings.push(Showing {
                indices: vec![index],
                first: at,
                last: at,
            }),
        }
        previous = Some(at);
    }
    showings
}

/// Where the source `range` of a file shows on the pages: where most of it
/// shows (among equals, on the page nearest to `near`, and the last showing
/// on a page rather than its copy in the outline above), and on the pages
/// around where the passage goes on over a page break.
pub(super) fn find_source(
    id: FileId,
    range: Range<usize>,
    near: usize,
    files: &Files,
    texts: &[Arc<PageText>],
) -> Option<Vec<(usize, Vec<Rect>)>> {
    let spans = files.spans_in(id, range.clone());
    if spans.is_empty() {
        return None;
    }
    let pages: Vec<Vec<Showing>> = texts
        .iter()
        .map(|text| showings(text, &spans, &range))
        .collect();
    let (page, index) = pages
        .iter()
        .enumerate()
        .flat_map(|(page, showings)| {
            showings
                .iter()
                .enumerate()
                .map(move |(index, showing)| (page, index, showing.indices.len()))
        })
        .max_by(|a, b| {
            a.2.cmp(&b.2)
                .then(b.0.abs_diff(near).cmp(&a.0.abs_diff(near)))
                .then(a.1.cmp(&b.1))
        })
        .map(|(page, index, _)| (page, index))?;
    let mut parts = vec![(page, index)];
    // Forwards: from the last showing of a page to the first of the next.
    let (mut current, mut at) = (page, index);
    while at + 1 == pages[current].len()
        && let Some(next) = pages.get(current + 1).and_then(|showings| showings.first())
        && next.first > pages[current][at].last
    {
        current += 1;
        at = 0;
        parts.push((current, at));
    }
    // Backwards: from the first showing of a page to the last of the one
    // before.
    let (mut current, mut at) = (page, index);
    while at == 0
        && current > 0
        && let Some(previous) = pages[current - 1].last()
        && previous.last < pages[current][at].first
    {
        current -= 1;
        at = pages[current].len() - 1;
        parts.insert(0, (current, at));
    }
    Some(
        parts
            .into_iter()
            .map(|(page, index)| (page, texts[page].rects_of(&pages[page][index].indices)))
            .collect(),
    )
}

/// The element a drawing hangs on, found again: the one made by the same
/// source, or else one of the same kind made by part of it.
fn find_element(
    note: &Note,
    id: FileId,
    files: &Files,
    texts: &[Arc<PageText>],
) -> Option<(usize, Rect)> {
    let wanted = note.range();
    let mut best: Option<((bool, std::cmp::Reverse<usize>), usize, Rect)> = None;
    for (page, text) in texts.iter().enumerate() {
        for element in &text.elements {
            let Some((file, range)) = files.range(element.span) else {
                continue;
            };
            if file != id {
                continue;
            }
            let exact = range == wanted;
            let related = element.kind == note.element
                && range.start < wanted.end
                && wanted.start < range.end;
            if !exact && !related {
                continue;
            }
            let score = (exact, std::cmp::Reverse(page.abs_diff(note.page_index())));
            if best.as_ref().is_none_or(|(other, ..)| score > *other) {
                best = Some((score, page, element.rect));
            }
        }
    }
    best.map(|(_, page, rect)| (page, rect))
}

/// The four sides of a frame drawn inside `band`.
fn outline(band: Bounds<f32>, thickness: f32) -> [Bounds<f32>; 4] {
    let Bounds {
        origin,
        size: whole,
    } = band;
    [
        Bounds::new(origin, size(whole.width, thickness)),
        Bounds::new(
            point(origin.x, origin.y + whole.height - thickness),
            size(whole.width, thickness),
        ),
        Bounds::new(origin, size(thickness, whole.height)),
        Bounds::new(
            point(origin.x + whole.width - thickness, origin.y),
            size(thickness, whole.height),
        ),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::compiler::{Event, Session};
    use crate::document::Snapshot;
    use crate::project::Project;
    use crate::text;

    /// Compiles a project made of `files`, the first being `main.typ`.
    fn compile(name: &str, files: &[(&str, &str)]) -> (PathBuf, Arc<Snapshot>) {
        let root =
            std::env::temp_dir().join(format!("typster-notes-{name}-{}", std::process::id()));
        std::fs::remove_dir_all(&root).ok();
        std::fs::create_dir_all(&root).unwrap();
        for (path, text) in files {
            std::fs::write(root.join(path), text).unwrap();
        }
        let root = std::fs::canonicalize(&root).unwrap();
        let project = Project::locate(&root.join("main.typ"), None, Some(&root)).unwrap();
        match Session::new(project).unwrap().compile() {
            Event::Compiled(snapshot) => (root, snapshot),
            Event::Failed { errors, .. } => panic!("{errors:?}"),
            Event::Exported(_) => unreachable!(),
        }
    }

    fn texts(snapshot: &Snapshot) -> Vec<Arc<PageText>> {
        snapshot
            .document
            .pages()
            .iter()
            .map(|page| Arc::new(text::extract(page)))
            .collect()
    }

    fn range_of(text: &str, part: &str) -> Range<usize> {
        let at = text.find(part).unwrap();
        at..at + part.len()
    }

    const PAGE: &str = "#set page(width: 220pt, height: 160pt, margin: 20pt)\n\
                        #set text(font: \"Libertinus Serif\", size: 10pt)\n";

    #[test]
    fn selected_text_leads_back_to_its_source_and_shows_there_again() {
        let main =
            format!("{PAGE}Un premier paragraphe.\n\nLe passage *noté* est ici, et la suite.\n");
        let (root, snapshot) = compile("roundtrip", &[("main.typ", &main)]);
        let texts = texts(&snapshot);
        let page = &texts[0];
        let found = page.find(&text::fold_str("passage noté"), true)[0].clone();
        let (id, bytes) = chars_source(&snapshot.files, page, found.clone()).unwrap();
        assert_eq!(&main[bytes.clone()], "passage *noté");
        assert_eq!(
            snapshot.files.path(id),
            Some(root.join("main.typ").as_path())
        );

        let parts = find_source(id, bytes, 0, &snapshot.files, &texts).unwrap();
        assert_eq!(parts.len(), 1);
        assert_eq!(parts[0].0, 0);
        assert_eq!(parts[0].1, page.rects(found));
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_passage_over_a_page_break_shows_on_both_pages() {
        let paragraph = "Une phrase qui se répète pour remplir la page. ".repeat(12);
        let main = format!("{PAGE}{paragraph}\n");
        let (root, snapshot) = compile("break", &[("main.typ", &main)]);
        let texts = texts(&snapshot);
        assert!(texts.len() >= 2, "the paragraph goes on to a second page");
        let id = snapshot.files.id(&root.join("main.typ")).unwrap();
        let parts = find_source(
            id,
            range_of(&main, paragraph.trim()),
            0,
            &snapshot.files,
            &texts,
        )
        .unwrap();
        let pages: Vec<usize> = parts.iter().map(|(page, _)| *page).collect();
        assert_eq!(pages[..2], [0, 1]);
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_heading_shows_on_its_page_rather_than_in_the_outline() {
        let main = format!("{PAGE}#outline()\n#pagebreak()\n= Résultats\n\nDu texte.\n");
        let (root, snapshot) = compile("outline", &[("main.typ", &main)]);
        let texts = texts(&snapshot);
        let id = snapshot.files.id(&root.join("main.typ")).unwrap();
        let heading = range_of(&main, "Résultats");
        // Shown twice: the note was taken on the second page.
        let parts = find_source(id, heading, 1, &snapshot.files, &texts).unwrap();
        assert_eq!(parts.len(), 1);
        assert_eq!(parts[0].0, 1);
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_passage_of_an_included_file_is_found_in_that_file() {
        let main = format!("{PAGE}Avant.\n\n#include \"chapitre.typ\"\n");
        let chapter = "Le chapitre parle de renards.\n";
        let (root, snapshot) =
            compile("include", &[("main.typ", &main), ("chapitre.typ", chapter)]);
        let texts = texts(&snapshot);
        let found = texts[0].find(&text::fold_str("renards"), true)[0].clone();
        let (id, bytes) = chars_source(&snapshot.files, &texts[0], found).unwrap();
        assert_eq!(
            snapshot.files.path(id),
            Some(root.join("chapitre.typ").as_path())
        );
        assert_eq!(&chapter[bytes], "renards");
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_drawing_on_a_figure_finds_the_figure_again() {
        let main = format!(
            "{PAGE}Du texte.\n\n#figure(rect(width: 60pt, height: 30pt), caption: [Une boîte])\n"
        );
        let (root, snapshot) = compile("figure", &[("main.typ", &main)]);
        let texts = texts(&snapshot);
        let figure = texts[0]
            .elements
            .iter()
            .find(|element| element.kind == "figure")
            .expect("the figure is an element of the page");
        let (id, range) = snapshot.files.range(figure.span).unwrap();
        assert!(main[range.clone()].starts_with("figure("));
        let mut note = crate::notes::tests::highlight(&main, "Du texte");
        note.kind = Kind::Drawing;
        note.element = "figure".into();
        note.set_range(&main, range);
        let (page, rect) = find_element(&note, id, &snapshot.files, &texts).unwrap();
        assert_eq!((page, rect), (0, figure.rect));
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_heading_under_the_outline_of_its_page_shows_as_the_heading() {
        let main = format!("{PAGE}#outline()\n= Résultats\n\nDu texte.\n");
        let (root, snapshot) = compile("same-page", &[("main.typ", &main)]);
        let texts = texts(&snapshot);
        assert_eq!(texts.len(), 1);
        let id = snapshot.files.id(&root.join("main.typ")).unwrap();
        let parts =
            find_source(id, range_of(&main, "Résultats"), 0, &snapshot.files, &texts).unwrap();
        assert_eq!(parts.len(), 1);
        let shown = &parts[0].1;
        assert_eq!(shown.len(), 1, "one line: the heading, not the outline");
        let heading = texts[0].find(&text::fold_str("Résultats"), true);
        assert_eq!(heading.len(), 2, "in the outline and as the heading");
        assert_eq!(shown[0], texts[0].rects(heading[1].clone())[0]);
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn typing_in_a_heading_leads_to_the_heading_rather_than_the_outline() {
        let main = format!("{PAGE}Avant.\n#outline()\n= Résultats\n\nDu texte.\n");
        let (root, snapshot) = compile("typing-heading", &[("main.typ", &main)]);
        let texts = texts(&snapshot);
        let id = snapshot.files.id(&root.join("main.typ")).unwrap();
        let offset = main.find("sultats").unwrap();
        let (page, y) = snapshot.element_at(id, offset).unwrap();
        assert_eq!(page, 0);
        let showings = texts[0].find(&text::fold_str("Résultats"), true);
        let [outline, heading] = [&showings[0], &showings[1]].map(|found| {
            let rect = texts[0].rects(found.clone())[0];
            (rect.y - y).abs()
        });
        assert!(
            heading < outline,
            "{heading} from the heading, {outline} from the outline"
        );
        // Plain text has no such element.
        assert_eq!(snapshot.element_at(id, main.find("Avant").unwrap()), None);
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_place_between_texts_leads_to_the_text_meant() {
        let main =
            format!("{PAGE}Premier paragraphe.\n\n== Un titre\n\nSecond paragraphe. \n\n= Suite\n");
        let (root, snapshot) = compile("text-at", &[("main.typ", &main)]);
        let files = &snapshot.files;
        let id = files.id(&root.join("main.typ")).unwrap();
        let text_of = |offset: usize| {
            let (span, _) = files.text_at(id, offset).unwrap();
            let (_, range) = files.range(span).unwrap();
            main[range].to_string()
        };
        // The cursor at the start of the heading's line: the heading.
        assert_eq!(text_of(main.find("== Un").unwrap()), "Un titre");
        // Just after a paragraph typed and a line break: that paragraph.
        assert_eq!(
            text_of(main.find("phe.\n\n==").unwrap() + 5),
            "Premier paragraphe."
        );
        // Just after a paragraph an agent wrote, which ends with a space.
        assert_eq!(
            text_of(main.find("phe. \n").unwrap() + 5),
            "Second paragraphe."
        );
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_note_followed_keeps_up_with_a_new_numbering() {
        let note = |id: u32, created: &str, comment: &str| Note {
            id,
            created: created.into(),
            comment: comment.into(),
            ..crate::notes::tests::highlight("a b c", "b")
        };
        let before = [
            note(3, "2026-12-13T10:00:00Z", "un"),
            note(8, "2026-12-13T10:00:05Z", "deux"),
            note(9, "2026-12-13T10:00:05Z", "trois"),
        ];
        let after = [
            note(1, "2026-12-13T10:00:00Z", "un"),
            note(2, "2026-12-13T10:00:05Z", "deux"),
            note(3, "2026-12-13T10:00:05Z", "trois"),
        ];
        assert_eq!(renumbered(&before, &after, 3), Some(1));
        // Made in the same second: told apart by their comment.
        assert_eq!(renumbered(&before, &after, 8), Some(2));
        assert_eq!(renumbered(&before, &after, 9), Some(3));
        assert_eq!(renumbered(&before, &after[..1], 8), None, "deleted");
        // Placed by the window under its old number, 3 is now another
        // note: its places are not copied there.
        let mut stored = after.clone();
        let mut moved = before.clone();
        moved[0].page = 7;
        copy_positions(&moved, &mut stored);
        assert!(stored.iter().all(|note| note.page == 1));
    }
}
