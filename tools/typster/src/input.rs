//! A one-line text field for comments and searches, adapted from GPUI's
//! input example. Text arrives through the platform's input method, so dead
//! keys, compose sequences and other input methods work.
//!
//! The comment field edits as Vim does (see [`crate::vim`]), as the
//! messenger's composer of the desktop: it opens in insert mode with a bar
//! for a caret, Escape goes to normal mode with a block on the character
//! under the cursor, and Escape again leaves the field. Both blink.

use std::ops::Range;
use std::time::Duration;

use gpui::{
    App, Bounds, ClipboardItem, ContentMask, Context, CursorStyle, ElementId, ElementInputHandler,
    Entity, EntityInputHandler, EventEmitter, FocusHandle, GlobalElementId, KeyBinding,
    KeyDownEvent, Keystroke, LayoutId, MouseButton, MouseDownEvent, MouseMoveEvent, MouseUpEvent,
    PaintQuad, Pixels, Point, ShapedLine, SharedString, Style, TextRun, UTF16Selection,
    UnderlineStyle, Window, actions, div, fill, point, prelude::*, px, relative, size,
};
use unicode_segmentation::UnicodeSegmentation;

use crate::theme;
use crate::vim::{self, Mode, Vim};

actions!(
    text_input,
    [
        Backspace,
        Delete,
        DeleteWordLeft,
        DeleteToStart,
        Left,
        Right,
        WordLeft,
        WordRight,
        SelectLeft,
        SelectRight,
        SelectAll,
        Home,
        End,
        Paste,
        Cut,
        Copy,
        Submit,
        Cancel,
    ]
);

pub const KEY_CONTEXT: &str = "TextInput";

/// Half a period of the caret's blinking.
const BLINK: Duration = Duration::from_millis(530);

pub fn bind_keys(cx: &mut App) {
    let context = Some(KEY_CONTEXT);
    // Keys that type: in Vim's normal mode, they are commands instead.
    let typing = Some("TextInput && !vim_normal");
    cx.bind_keys([
        KeyBinding::new("backspace", Backspace, typing),
        KeyBinding::new("shift-backspace", Backspace, typing),
        KeyBinding::new("delete", Delete, typing),
        KeyBinding::new("ctrl-backspace", DeleteWordLeft, typing),
        KeyBinding::new("ctrl-w", DeleteWordLeft, typing),
        KeyBinding::new("ctrl-u", DeleteToStart, typing),
        KeyBinding::new("left", Left, typing),
        KeyBinding::new("right", Right, typing),
        KeyBinding::new("ctrl-left", WordLeft, typing),
        KeyBinding::new("ctrl-right", WordRight, typing),
        KeyBinding::new("shift-left", SelectLeft, typing),
        KeyBinding::new("shift-right", SelectRight, typing),
        KeyBinding::new("ctrl-a", SelectAll, typing),
        KeyBinding::new("home", Home, typing),
        KeyBinding::new("end", End, typing),
        KeyBinding::new("ctrl-v", Paste, typing),
        KeyBinding::new("ctrl-c", Copy, context),
        KeyBinding::new("ctrl-x", Cut, typing),
        KeyBinding::new("enter", Submit, context),
        KeyBinding::new("escape", Cancel, context),
    ]);
}

/// A key pressed, as Vim's normal mode takes it.
fn vim_key(keystroke: &Keystroke) -> Option<vim::Key> {
    let modifiers = &keystroke.modifiers;
    if modifiers.control {
        return (keystroke.key == "r").then_some(vim::Key::Redo);
    }
    if modifiers.alt || modifiers.platform {
        return None;
    }
    Some(match keystroke.key.as_str() {
        "escape" => vim::Key::Escape,
        "enter" => vim::Key::Enter,
        "backspace" => vim::Key::Backspace,
        "delete" => vim::Key::Delete,
        "left" => vim::Key::Left,
        "right" => vim::Key::Right,
        "home" => vim::Key::Home,
        "end" => vim::Key::End,
        "space" => vim::Key::Char(' '),
        _ => {
            let mut chars = keystroke.key_char.as_deref()?.chars();
            let ch = chars.next()?;
            if chars.next().is_some() {
                return None;
            }
            vim::Key::Char(ch)
        }
    })
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum InputEvent {
    Changed,
    Submitted,
    Cancelled,
}

pub struct TextInput {
    focus_handle: FocusHandle,
    content: SharedString,
    placeholder: SharedString,
    selected_range: Range<usize>,
    selection_reversed: bool,
    marked_range: Option<Range<usize>>,
    last_layout: Option<ShapedLine>,
    last_bounds: Option<Bounds<Pixels>>,
    /// How far the text is shifted left to keep the cursor in view.
    scroll_x: Pixels,
    is_selecting: bool,
    /// Vim's modes, for the comment field.
    vim: Option<Vim>,
    /// Whether the caret shows, as it blinks, and the blinking going on,
    /// started again at each change.
    blink_on: bool,
    blink_epoch: u64,
    blinking: bool,
}

impl EventEmitter<InputEvent> for TextInput {}

impl TextInput {
    pub fn new(cx: &mut Context<Self>) -> Self {
        Self {
            focus_handle: cx.focus_handle(),
            content: SharedString::default(),
            placeholder: SharedString::default(),
            selected_range: 0..0,
            selection_reversed: false,
            marked_range: None,
            last_layout: None,
            last_bounds: None,
            scroll_x: px(0.0),
            is_selecting: false,
            vim: None,
            blink_on: true,
            blink_epoch: 0,
            blinking: false,
        }
    }

    pub fn focus_handle(&self) -> &FocusHandle {
        &self.focus_handle
    }

    pub fn text(&self) -> &str {
        &self.content
    }

    /// Replaces the text, with the cursor at its end, editing as Vim does
    /// with `vim`, in insert mode.
    pub fn set_text(
        &mut self,
        text: impl Into<SharedString>,
        placeholder: impl Into<SharedString>,
        vim: bool,
        cx: &mut Context<Self>,
    ) {
        self.content = text.into();
        self.placeholder = placeholder.into();
        self.selected_range = self.content.len()..self.content.len();
        self.selection_reversed = false;
        self.marked_range = None;
        self.scroll_x = px(0.0);
        self.vim = vim.then(|| {
            let mut editing = Vim::new();
            editing.reset(&self.content, self.content.len());
            editing
        });
        self.blinking = true;
        self.restart_blink(cx);
        cx.notify();
    }

    /// The field is put away: its caret stops blinking.
    pub fn close(&mut self) {
        self.blinking = false;
    }

    /// The mode of Vim's editing, insert for a field without it.
    fn mode(&self) -> Mode {
        self.vim.as_ref().map_or(Mode::Insert, Vim::mode)
    }

    /// Shows the caret, and blinks it from now on.
    fn restart_blink(&mut self, cx: &mut Context<Self>) {
        self.blink_on = true;
        self.blink_epoch += 1;
        if !self.blinking {
            return;
        }
        let epoch = self.blink_epoch;
        cx.spawn(async move |this, cx| {
            loop {
                cx.background_executor().timer(BLINK).await;
                let going = this.update(cx, |this, cx| {
                    if this.blink_epoch != epoch || !this.blinking {
                        return false;
                    }
                    this.blink_on = !this.blink_on;
                    cx.notify();
                    true
                });
                if !matches!(going, Ok(true)) {
                    break;
                }
            }
        })
        .detach();
    }

    /// A key in Vim's normal or visual mode: a command, never text.
    fn on_key_down(&mut self, event: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        if self.mode() == Mode::Insert {
            return;
        }
        let Some(key) = vim_key(&event.keystroke) else {
            return;
        };
        self.vim_key(key, window, cx);
        cx.stop_propagation();
    }

    /// Gives a key to Vim. Returns whether it took it.
    fn vim_key(&mut self, key: vim::Key, window: &mut Window, cx: &mut Context<Self>) -> bool {
        let cursor = self.cursor_offset();
        let Some(outcome) = self
            .vim
            .as_mut()
            .and_then(|vim| vim.key(&self.content, cursor, key))
        else {
            return false;
        };
        if let Some(text) = outcome.text {
            self.content = text.into();
            window.notify_text_input_changed(&self.focus_handle);
            cx.emit(InputEvent::Changed);
        }
        self.selected_range = outcome.cursor..outcome.cursor;
        self.selection_reversed = false;
        self.marked_range = None;
        if let Some(copied) = outcome.copy {
            cx.write_to_clipboard(ClipboardItem::new_string(copied));
        }
        window.notify_text_selection_changed(&self.focus_handle);
        self.restart_blink(cx);
        cx.notify();
        if outcome.submit {
            cx.emit(InputEvent::Submitted);
        }
        true
    }

    fn left(&mut self, _: &Left, window: &mut Window, cx: &mut Context<Self>) {
        if self.selected_range.is_empty() {
            self.move_to(self.previous_boundary(self.cursor_offset()), window, cx);
        } else {
            self.move_to(self.selected_range.start, window, cx)
        }
    }

    fn right(&mut self, _: &Right, window: &mut Window, cx: &mut Context<Self>) {
        if self.selected_range.is_empty() {
            self.move_to(self.next_boundary(self.selected_range.end), window, cx);
        } else {
            self.move_to(self.selected_range.end, window, cx)
        }
    }

    fn word_left(&mut self, _: &WordLeft, window: &mut Window, cx: &mut Context<Self>) {
        self.move_to(self.previous_word(self.cursor_offset()), window, cx);
    }

    fn word_right(&mut self, _: &WordRight, window: &mut Window, cx: &mut Context<Self>) {
        self.move_to(self.next_word(self.cursor_offset()), window, cx);
    }

    fn select_left(&mut self, _: &SelectLeft, window: &mut Window, cx: &mut Context<Self>) {
        self.select_to(self.previous_boundary(self.cursor_offset()), window, cx);
    }

    fn select_right(&mut self, _: &SelectRight, window: &mut Window, cx: &mut Context<Self>) {
        self.select_to(self.next_boundary(self.cursor_offset()), window, cx);
    }

    fn select_all(&mut self, _: &SelectAll, window: &mut Window, cx: &mut Context<Self>) {
        self.move_to(0, window, cx);
        self.select_to(self.content.len(), window, cx)
    }

    fn home(&mut self, _: &Home, window: &mut Window, cx: &mut Context<Self>) {
        self.move_to(0, window, cx);
    }

    fn end(&mut self, _: &End, window: &mut Window, cx: &mut Context<Self>) {
        self.move_to(self.content.len(), window, cx);
    }

    fn backspace(&mut self, _: &Backspace, window: &mut Window, cx: &mut Context<Self>) {
        if self.selected_range.is_empty() {
            let previous = self.previous_boundary(self.cursor_offset());
            if self.cursor_offset() == previous {
                return;
            }
            self.select_to(previous, window, cx)
        }
        self.replace_text_in_range(None, "", window, cx)
    }

    fn delete(&mut self, _: &Delete, window: &mut Window, cx: &mut Context<Self>) {
        if self.selected_range.is_empty() {
            let next = self.next_boundary(self.cursor_offset());
            if self.cursor_offset() == next {
                return;
            }
            self.select_to(next, window, cx)
        }
        self.replace_text_in_range(None, "", window, cx)
    }

    fn delete_word_left(
        &mut self,
        _: &DeleteWordLeft,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.selected_range.is_empty() {
            let previous = self.previous_word(self.cursor_offset());
            if self.cursor_offset() == previous {
                return;
            }
            self.select_to(previous, window, cx)
        }
        self.replace_text_in_range(None, "", window, cx)
    }

    /// ctrl-u: everything before the cursor goes, as in Vim's insert mode.
    fn delete_to_start(&mut self, _: &DeleteToStart, window: &mut Window, cx: &mut Context<Self>) {
        let cursor = self.cursor_offset();
        if cursor == 0 {
            return;
        }
        self.selected_range = 0..cursor;
        self.selection_reversed = false;
        self.replace_text_in_range(None, "", window, cx)
    }

    fn paste(&mut self, _: &Paste, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(text) = cx.read_from_clipboard().and_then(|item| item.text()) {
            self.replace_text_in_range(None, &text.replace('\n', " "), window, cx);
        }
    }

    fn copy(&mut self, _: &Copy, _: &mut Window, cx: &mut Context<Self>) {
        if !self.selected_range.is_empty() {
            cx.write_to_clipboard(ClipboardItem::new_string(
                self.content[self.selected_range.clone()].to_string(),
            ));
        }
    }

    fn cut(&mut self, _: &Cut, window: &mut Window, cx: &mut Context<Self>) {
        if !self.selected_range.is_empty() {
            cx.write_to_clipboard(ClipboardItem::new_string(
                self.content[self.selected_range.clone()].to_string(),
            ));
            self.replace_text_in_range(None, "", window, cx)
        }
    }

    fn submit(&mut self, _: &Submit, _: &mut Window, cx: &mut Context<Self>) {
        cx.emit(InputEvent::Submitted);
    }

    /// Escape: with Vim, from insert mode to normal mode, and from there out
    /// of the field.
    fn cancel(&mut self, _: &Cancel, window: &mut Window, cx: &mut Context<Self>) {
        if !self.vim_key(vim::Key::Escape, window, cx) {
            cx.emit(InputEvent::Cancelled);
        }
    }

    fn on_mouse_down(
        &mut self,
        event: &MouseDownEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let index = self.index_for_mouse_position(event.position);
        if let Some(vim) = self.vim.as_mut().filter(|vim| vim.mode() != Mode::Insert) {
            // A click moves the block, and selects nothing.
            vim.clicked();
            let index = vim.clamp(&self.content, index);
            self.move_to(index, window, cx);
            return;
        }
        self.is_selecting = true;
        if event.modifiers.shift {
            self.select_to(index, window, cx);
        } else {
            self.move_to(index, window, cx)
        }
    }

    fn on_mouse_up(&mut self, _: &MouseUpEvent, _: &mut Window, _: &mut Context<Self>) {
        self.is_selecting = false;
    }

    fn on_mouse_move(
        &mut self,
        event: &MouseMoveEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.is_selecting {
            self.select_to(self.index_for_mouse_position(event.position), window, cx);
        }
    }

    fn move_to(&mut self, offset: usize, window: &Window, cx: &mut Context<Self>) {
        self.selected_range = offset..offset;
        self.selection_reversed = false;
        window.notify_text_selection_changed(&self.focus_handle);
        self.restart_blink(cx);
        cx.notify()
    }

    fn cursor_offset(&self) -> usize {
        if self.selection_reversed {
            self.selected_range.start
        } else {
            self.selected_range.end
        }
    }

    fn index_for_mouse_position(&self, position: Point<Pixels>) -> usize {
        if self.content.is_empty() {
            return 0;
        }
        let (Some(bounds), Some(line)) = (self.last_bounds.as_ref(), self.last_layout.as_ref())
        else {
            return 0;
        };
        line.closest_index_for_x(position.x - bounds.left() + self.scroll_x)
    }

    fn select_to(&mut self, offset: usize, window: &Window, cx: &mut Context<Self>) {
        if self.selection_reversed {
            self.selected_range.start = offset
        } else {
            self.selected_range.end = offset
        };
        if self.selected_range.end < self.selected_range.start {
            self.selection_reversed = !self.selection_reversed;
            self.selected_range = self.selected_range.end..self.selected_range.start;
        }
        window.notify_text_selection_changed(&self.focus_handle);
        self.restart_blink(cx);
        cx.notify()
    }

    fn offset_from_utf16(&self, offset: usize) -> usize {
        let mut utf8_offset = 0;
        let mut utf16_count = 0;
        for ch in self.content.chars() {
            if utf16_count >= offset {
                break;
            }
            utf16_count += ch.len_utf16();
            utf8_offset += ch.len_utf8();
        }
        utf8_offset
    }

    fn offset_to_utf16(&self, offset: usize) -> usize {
        let mut utf16_offset = 0;
        let mut utf8_count = 0;
        for ch in self.content.chars() {
            if utf8_count >= offset {
                break;
            }
            utf8_count += ch.len_utf8();
            utf16_offset += ch.len_utf16();
        }
        utf16_offset
    }

    fn range_to_utf16(&self, range: &Range<usize>) -> Range<usize> {
        self.offset_to_utf16(range.start)..self.offset_to_utf16(range.end)
    }

    fn range_from_utf16(&self, range_utf16: &Range<usize>) -> Range<usize> {
        self.offset_from_utf16(range_utf16.start)..self.offset_from_utf16(range_utf16.end)
    }

    fn previous_boundary(&self, offset: usize) -> usize {
        self.content
            .grapheme_indices(true)
            .rev()
            .find_map(|(index, _)| (index < offset).then_some(index))
            .unwrap_or(0)
    }

    fn next_boundary(&self, offset: usize) -> usize {
        self.content
            .grapheme_indices(true)
            .find_map(|(index, _)| (index > offset).then_some(index))
            .unwrap_or(self.content.len())
    }

    fn previous_word(&self, offset: usize) -> usize {
        let mut start = 0;
        for (index, word) in self.content.split_word_bound_indices() {
            if index >= offset {
                break;
            }
            if !word.trim().is_empty() {
                start = index;
            }
        }
        start
    }

    fn next_word(&self, offset: usize) -> usize {
        self.content
            .split_word_bound_indices()
            .map(|(index, word)| (index + word.len(), word))
            .find(|(end, word)| *end > offset && !word.trim().is_empty())
            .map_or(self.content.len(), |(end, _)| end)
    }

    fn replace(&mut self, range: Range<usize>, new_text: &str) {
        self.content =
            (self.content[0..range.start].to_owned() + new_text + &self.content[range.end..])
                .into();
    }
}

impl EntityInputHandler for TextInput {
    fn text_for_range(
        &mut self,
        range_utf16: Range<usize>,
        actual_range: &mut Option<Range<usize>>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<String> {
        let range = self.range_from_utf16(&range_utf16);
        actual_range.replace(self.range_to_utf16(&range));
        Some(self.content[range].to_string())
    }

    fn selected_text_range(
        &mut self,
        _ignore_disabled_input: bool,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<UTF16Selection> {
        Some(UTF16Selection {
            range: self.range_to_utf16(&self.selected_range),
            reversed: self.selection_reversed,
        })
    }

    fn set_selected_text_range(
        &mut self,
        range_utf16: Range<usize>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.selected_range = self.range_from_utf16(&range_utf16);
        self.selection_reversed = false;
        window.notify_text_selection_changed(&self.focus_handle);
        cx.notify();
    }

    fn text_length_utf16(&mut self, _: &mut Window, _: &mut Context<Self>) -> Option<usize> {
        Some(self.content.encode_utf16().count())
    }

    fn marked_text_range(&self, _: &mut Window, _: &mut Context<Self>) -> Option<Range<usize>> {
        self.marked_range
            .as_ref()
            .map(|range| self.range_to_utf16(range))
    }

    fn unmark_text(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.marked_range = None;
        window.notify_text_input_changed(&self.focus_handle);
        cx.notify();
    }

    fn replace_text_in_range(
        &mut self,
        range_utf16: Option<Range<usize>>,
        new_text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.mode() != Mode::Insert {
            // Outside insert mode, what the input method makes, as `^` from
            // a dead key, is a command.
            self.marked_range = None;
            for ch in new_text.chars() {
                self.vim_key(vim::Key::Char(ch), window, cx);
            }
            return;
        }
        let range = range_utf16
            .as_ref()
            .map(|range_utf16| self.range_from_utf16(range_utf16))
            .or(self.marked_range.clone())
            .unwrap_or(self.selected_range.clone());
        // A new line would submit in a one-line field.
        let new_text = new_text.replace(['\n', '\r'], " ");
        self.replace(range.clone(), &new_text);
        self.selected_range = range.start + new_text.len()..range.start + new_text.len();
        self.selection_reversed = false;
        self.marked_range.take();
        window.notify_text_input_changed(&self.focus_handle);
        cx.emit(InputEvent::Changed);
        self.restart_blink(cx);
        cx.notify();
    }

    fn replace_and_mark_text_in_range(
        &mut self,
        range_utf16: Option<Range<usize>>,
        new_text: &str,
        new_selected_range_utf16: Option<Range<usize>>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.mode() != Mode::Insert {
            return;
        }
        let range = range_utf16
            .as_ref()
            .map(|range_utf16| self.range_from_utf16(range_utf16))
            .or(self.marked_range.clone())
            .unwrap_or(self.selected_range.clone());
        self.replace(range.clone(), new_text);
        self.marked_range =
            (!new_text.is_empty()).then(|| range.start..range.start + new_text.len());
        let insertion_start_utf16 = self.offset_to_utf16(range.start);
        let inserted_length_utf16 = new_text.encode_utf16().count();
        self.selected_range = new_selected_range_utf16
            .map(|selected| {
                self.range_from_utf16(
                    &(insertion_start_utf16 + selected.start.min(inserted_length_utf16)
                        ..insertion_start_utf16 + selected.end.min(inserted_length_utf16)),
                )
            })
            .unwrap_or_else(|| range.start + new_text.len()..range.start + new_text.len());
        self.selection_reversed = false;
        window.notify_text_input_changed(&self.focus_handle);
        cx.notify();
    }

    fn bounds_for_range(
        &mut self,
        range_utf16: Range<usize>,
        bounds: Bounds<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Bounds<Pixels>> {
        let last_layout = self.last_layout.as_ref()?;
        if last_layout.text != self.content {
            return None;
        }
        let range = self.range_from_utf16(&range_utf16);
        let left = bounds.left() - self.scroll_x;
        Some(Bounds::from_corners(
            point(left + last_layout.x_for_index(range.start), bounds.top()),
            point(left + last_layout.x_for_index(range.end), bounds.bottom()),
        ))
    }

    fn selection_bounds_for_range(
        &mut self,
        range_utf16: Range<usize>,
        bounds: Bounds<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<Bounds<Pixels>> {
        self.bounds_for_range(range_utf16, bounds, window, cx)
            .into_iter()
            .collect()
    }

    fn character_index_for_point(
        &mut self,
        point: Point<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<usize> {
        let line_point = self.last_bounds?.localize(&point)?;
        let last_layout = self.last_layout.as_ref()?;
        if last_layout.text != self.content {
            return None;
        }
        let utf8_index = last_layout.closest_index_for_x(line_point.x + self.scroll_x);
        Some(self.offset_to_utf16(utf8_index))
    }
}

struct TextElement {
    input: Entity<TextInput>,
}

struct PrepaintState {
    line: Option<ShapedLine>,
    scroll_x: Pixels,
    /// The bar of insert mode, over the text.
    cursor: Option<PaintQuad>,
    /// Vim's block, under the text.
    block: Option<PaintQuad>,
    selection: Option<PaintQuad>,
}

impl Element for TextElement {
    type RequestLayoutState = ();
    type PrepaintState = PrepaintState;

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&gpui::InspectorElementId>,
        window: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, Self::RequestLayoutState) {
        let mut style = Style::default();
        style.size.width = relative(1.).into();
        style.size.height = window.line_height().into();
        (window.request_layout(style, [], cx), ())
    }

    fn prepaint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&gpui::InspectorElementId>,
        bounds: Bounds<Pixels>,
        _: &mut Self::RequestLayoutState,
        window: &mut Window,
        cx: &mut App,
    ) -> Self::PrepaintState {
        let input = self.input.read(cx);
        let content = input.content.clone();
        let empty = content.is_empty();
        let selected_range = input.selected_range.clone();
        let cursor = input.cursor_offset();
        let mode = input.mode();
        let blink_on = input.blink_on;
        let visual = input
            .vim
            .as_ref()
            .and_then(|vim| vim.selection(&content, cursor));
        // Vim's block, on the character under the cursor, which shows in
        // the field's colour over it.
        let block = (mode != Mode::Insert).then(|| cursor..input.next_boundary(cursor));
        let under_block = block
            .clone()
            .filter(|range| blink_on && !range.is_empty() && !content.is_empty());
        let style = window.text_style();

        let (display_text, text_color) = if content.is_empty() {
            (input.placeholder.clone(), theme::overlay0().into())
        } else {
            (content, style.color)
        };
        let run = TextRun {
            len: display_text.len(),
            font: style.font(),
            color: text_color,
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        let runs = match input.marked_range.as_ref() {
            None if under_block.is_some() => {
                let under = under_block.clone().unwrap_or_default();
                [
                    TextRun {
                        len: under.start,
                        ..run.clone()
                    },
                    TextRun {
                        len: under.end - under.start,
                        color: theme::base().into(),
                        ..run.clone()
                    },
                    TextRun {
                        len: display_text.len() - under.end,
                        ..run
                    },
                ]
                .into_iter()
                .filter(|run| run.len > 0)
                .collect()
            }
            Some(marked_range) => [
                TextRun {
                    len: marked_range.start,
                    ..run.clone()
                },
                TextRun {
                    len: marked_range.end - marked_range.start,
                    underline: Some(UnderlineStyle {
                        color: Some(run.color),
                        thickness: px(1.0),
                        wavy: false,
                    }),
                    ..run.clone()
                },
                TextRun {
                    len: display_text.len() - marked_range.end,
                    ..run
                },
            ]
            .into_iter()
            .filter(|run| run.len > 0)
            .collect(),
            None => vec![run],
        };
        let font_size = style.font_size.to_pixels(window.rem_size());
        let line = window
            .text_system()
            .shape_line(display_text, font_size, &runs, None);

        // Shift the text so that the cursor stays in view.
        let cursor_x = if input.content.is_empty() {
            px(0.0)
        } else {
            line.x_for_index(cursor)
        };
        let width = bounds.size.width - px(2.0);
        let mut scroll_x = input.scroll_x;
        if cursor_x - scroll_x > width {
            scroll_x = cursor_x - width;
        }
        if cursor_x < scroll_x {
            scroll_x = cursor_x;
        }
        scroll_x = scroll_x.min((line.width - width).max(px(0.0))).max(px(0.0));
        let left = bounds.left() - scroll_x;

        let height = bounds.bottom() - bounds.top();
        let shown = visual.clone().unwrap_or(selected_range.clone());
        let selection = (!shown.is_empty()).then(|| {
            fill(
                Bounds::from_corners(
                    point(left + line.x_for_index(shown.start), bounds.top()),
                    point(left + line.x_for_index(shown.end), bounds.bottom()),
                ),
                theme::sapphire().opacity(0.2),
            )
        });
        let (cursor, block) = match block {
            // Insert mode: a bar, where nothing is selected.
            None => {
                let bar = (blink_on && selected_range.is_empty()).then(|| {
                    fill(
                        Bounds::new(point(left + cursor_x, bounds.top()), size(px(2.), height)),
                        theme::sapphire(),
                    )
                });
                (bar, None)
            }
            // Normal and visual modes: a block as wide as the character, or
            // as one character after the text.
            Some(range) => {
                let width = if range.is_empty() || empty {
                    let text_system = window.text_system();
                    text_system
                        .em_advance(text_system.resolve_font(&style.font()), font_size)
                        .unwrap_or(font_size * 0.55)
                } else {
                    line.x_for_index(range.end) - line.x_for_index(range.start)
                };
                let block = blink_on.then(|| {
                    fill(
                        Bounds::new(point(left + cursor_x, bounds.top()), size(width, height)),
                        theme::sapphire(),
                    )
                });
                (None, block)
            }
        };
        PrepaintState {
            line: Some(line),
            scroll_x,
            cursor,
            block,
            selection,
        }
    }

    fn paint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&gpui::InspectorElementId>,
        bounds: Bounds<Pixels>,
        _: &mut Self::RequestLayoutState,
        prepaint: &mut Self::PrepaintState,
        window: &mut Window,
        cx: &mut App,
    ) {
        let focus_handle = self.input.read(cx).focus_handle.clone();
        window.handle_input(
            &focus_handle,
            ElementInputHandler::new(bounds, self.input.clone()),
            cx,
        );
        let Some(line) = prepaint.line.take() else {
            return;
        };
        let focused = focus_handle.is_focused(window);
        window.with_content_mask(Some(ContentMask { bounds }), |window| {
            if let Some(selection) = prepaint.selection.take() {
                window.paint_quad(selection)
            }
            if focused && let Some(block) = prepaint.block.take() {
                window.paint_quad(block)
            }
            line.paint(
                point(bounds.left() - prepaint.scroll_x, bounds.top()),
                window.line_height(),
                gpui::TextAlign::Left,
                None,
                window,
                cx,
            )
            .ok();
            if focused && let Some(cursor) = prepaint.cursor.take() {
                window.paint_quad(cursor);
            }
        });
        let scroll_x = prepaint.scroll_x;
        self.input.update(cx, |input, _| {
            input.last_layout = Some(line);
            input.last_bounds = Some(bounds);
            input.scroll_x = scroll_x;
        });
    }
}

impl Render for TextInput {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // Outside insert mode, the keys that type are Vim's commands.
        let context = if self.mode() == Mode::Insert {
            KEY_CONTEXT
        } else {
            "TextInput vim_normal"
        };
        div()
            .flex()
            .flex_1()
            // Written as in Vim: every character as wide, as in a terminal.
            .when(self.vim.is_some(), |field| {
                field.font_family(theme::MONO_FONT)
            })
            .key_context(context)
            .track_focus(&self.focus_handle)
            .cursor(CursorStyle::IBeam)
            .on_key_down(cx.listener(Self::on_key_down))
            .on_action(cx.listener(Self::delete_to_start))
            .on_action(cx.listener(Self::backspace))
            .on_action(cx.listener(Self::delete))
            .on_action(cx.listener(Self::delete_word_left))
            .on_action(cx.listener(Self::left))
            .on_action(cx.listener(Self::right))
            .on_action(cx.listener(Self::word_left))
            .on_action(cx.listener(Self::word_right))
            .on_action(cx.listener(Self::select_left))
            .on_action(cx.listener(Self::select_right))
            .on_action(cx.listener(Self::select_all))
            .on_action(cx.listener(Self::home))
            .on_action(cx.listener(Self::end))
            .on_action(cx.listener(Self::paste))
            .on_action(cx.listener(Self::cut))
            .on_action(cx.listener(Self::copy))
            .on_action(cx.listener(Self::submit))
            .on_action(cx.listener(Self::cancel))
            .on_mouse_down(MouseButton::Left, cx.listener(Self::on_mouse_down))
            .on_mouse_up(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .on_mouse_up_out(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .on_mouse_move(cx.listener(Self::on_mouse_move))
            .child(TextElement { input: cx.entity() })
    }
}
