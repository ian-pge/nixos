//! Vim's modal editing for a one-line text field, as in the messenger's
//! composer of the desktop: insert mode types, normal mode moves and edits by
//! commands, visual mode selects. The field keeps the text; this keeps the
//! mode, the command being typed, the register and the history, and answers
//! each key with the text and the cursor that follow.
//!
//! Normal mode knows counts, the motions `h l w b e W B E 0 ^ $ f F t T ; ,`,
//! the operators `d c y` with a motion, doubled (`dd`) or with a text object
//! (`iw aw iW aW i" a" i' a' i( a( ib i[ i{ iB i<` and their `a` forms), and
//! `x X s S D C Y p P r ~ u` `ctrl-r`, `i a I A`, `v`, Enter. Visual mode
//! takes the motions, `o`, the text objects, and `d x c s y p ~ u U`, with
//! `X D C S Y` on the whole line.

use std::ops::Range;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Insert,
    Normal,
    Visual,
}

/// A key as the field gets it: a character typed, or a named key.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Key {
    Char(char),
    Escape,
    Enter,
    Backspace,
    Delete,
    Left,
    Right,
    Home,
    End,
    /// ctrl-r.
    Redo,
}

/// What a key does to the field.
#[derive(Debug, Default, PartialEq)]
pub struct Outcome {
    /// The new text, if it changed.
    pub text: Option<String>,
    /// The cursor, a byte offset in the text after.
    pub cursor: usize,
    /// Text yanked, for the clipboard as well.
    pub copy: Option<String>,
    /// Enter: the field is done.
    pub submit: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Motion {
    Left,
    Right,
    WordForward(bool),
    WordBack(bool),
    WordEnd(bool),
    LineStart,
    FirstNonBlank,
    LineEnd,
    Find {
        target: char,
        forward: bool,
        till: bool,
    },
    RepeatFind {
        reverse: bool,
    },
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Target {
    Motion(Motion, usize),
    Line,
    Object { around: bool, kind: char },
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Action {
    Move(Motion),
    Operate(char, Target),
    Object { around: bool, kind: char },
    Replace(char),
    Simple(char),
    Redo,
    Submit,
}

enum Parse {
    Pending,
    Invalid,
    Done(usize, Action),
}

/// The state of the field's editing.
pub struct Vim {
    mode: Mode,
    /// The keys of the command being typed.
    keys: Vec<Key>,
    /// Where visual mode started, in characters.
    anchor: usize,
    register: String,
    undo: Vec<(String, usize)>,
    redo: Vec<(String, usize)>,
    /// The last f, F, t or T, for ; and ,.
    find: Option<(char, bool, bool)>,
    /// The text when insert mode began, for u to take the insertion back at
    /// once.
    inserting_from: Option<(String, usize)>,
}

impl Default for Vim {
    fn default() -> Self {
        Self::new()
    }
}

impl Vim {
    pub fn new() -> Self {
        Self {
            mode: Mode::Insert,
            keys: Vec::new(),
            anchor: 0,
            register: String::new(),
            undo: Vec::new(),
            redo: Vec::new(),
            find: None,
            inserting_from: None,
        }
    }

    pub fn mode(&self) -> Mode {
        self.mode
    }

    /// A new text in the field: insert mode, with a fresh history.
    pub fn reset(&mut self, text: &str, cursor: usize) {
        self.mode = Mode::Insert;
        self.keys.clear();
        self.undo.clear();
        self.redo.clear();
        self.inserting_from = Some((text.to_string(), cursor));
    }

    /// The mouse put the cursor somewhere: a selection is let go, and a
    /// command being typed is forgotten.
    pub fn clicked(&mut self) {
        self.keys.clear();
        if self.mode == Mode::Visual {
            self.mode = Mode::Normal;
        }
    }

    /// Where the cursor may be in normal mode: on a character, not after the
    /// last.
    pub fn clamp(&self, text: &str, cursor: usize) -> usize {
        if self.mode == Mode::Insert {
            return cursor.min(text.len());
        }
        let chars: Vec<char> = text.chars().collect();
        let position = char_index(text, cursor).min(chars.len().saturating_sub(1));
        byte_offset(&chars, position)
    }

    /// The bytes selected in visual mode, both ends included.
    pub fn selection(&self, text: &str, cursor: usize) -> Option<Range<usize>> {
        if self.mode != Mode::Visual {
            return None;
        }
        let chars: Vec<char> = text.chars().collect();
        let position = char_index(text, cursor);
        let (start, end) = (self.anchor.min(position), self.anchor.max(position));
        let end = (end + 1).min(chars.len());
        Some(byte_offset(&chars, start)..byte_offset(&chars, end))
    }

    /// Takes a key. Returns what it does, or `None` when it is not the
    /// field's to handle this way: a key typed in insert mode, or Escape in
    /// normal mode with nothing pending, which leaves the field.
    pub fn key(&mut self, text: &str, cursor: usize, key: Key) -> Option<Outcome> {
        let chars: Vec<char> = text.chars().collect();
        let position = char_index(text, cursor);
        match self.mode {
            Mode::Insert => (key == Key::Escape).then(|| self.leave_insert(text, &chars, position)),
            Mode::Normal => {
                if key == Key::Escape {
                    if self.keys.is_empty() {
                        return None;
                    }
                    self.keys.clear();
                    return Some(self.stay(&chars, position));
                }
                self.keys.push(key);
                match parse(&self.keys, false) {
                    Parse::Pending => Some(self.stay(&chars, position)),
                    Parse::Invalid => {
                        self.keys.clear();
                        Some(self.stay(&chars, position))
                    }
                    Parse::Done(count, action) => {
                        self.keys.clear();
                        Some(self.normal(text, &chars, position, count, action))
                    }
                }
            }
            Mode::Visual => {
                if key == Key::Escape {
                    self.keys.clear();
                    self.mode = Mode::Normal;
                    return Some(self.stay(&chars, position));
                }
                self.keys.push(key);
                match parse(&self.keys, true) {
                    Parse::Pending => Some(self.stay(&chars, position)),
                    Parse::Invalid => {
                        self.keys.clear();
                        Some(self.stay(&chars, position))
                    }
                    Parse::Done(count, action) => {
                        self.keys.clear();
                        Some(self.visual(text, &chars, position, count, action))
                    }
                }
            }
        }
    }

    fn leave_insert(&mut self, text: &str, chars: &[char], position: usize) -> Outcome {
        if let Some(before) = self.inserting_from.take()
            && before.0 != text
        {
            self.undo.push(before);
            self.redo.clear();
        }
        self.mode = Mode::Normal;
        self.stay(chars, position.saturating_sub(1))
    }

    /// The cursor at `position`, the text as it is.
    fn stay(&self, chars: &[char], position: usize) -> Outcome {
        Outcome {
            cursor: byte_offset(chars, self.limit(chars, position)),
            ..Outcome::default()
        }
    }

    /// The furthest the cursor goes: the last character, but after it in
    /// insert mode.
    fn limit(&self, chars: &[char], position: usize) -> usize {
        match self.mode {
            Mode::Insert => position.min(chars.len()),
            _ => position.min(chars.len().saturating_sub(1)),
        }
    }

    /// Remembers the text before a change, for u.
    fn remember(&mut self, text: &str, chars: &[char], position: usize) {
        self.undo
            .push((text.to_string(), byte_offset(chars, position)));
        self.redo.clear();
    }

    /// The text becomes `chars`, the cursor at `position`, in the mode set.
    fn changed(&self, chars: Vec<char>, position: usize) -> Outcome {
        let position = self.limit(&chars, position);
        Outcome {
            cursor: byte_offset(&chars, position),
            text: Some(chars.into_iter().collect()),
            ..Outcome::default()
        }
    }

    fn start_insert(&mut self, text: &str, chars: &[char], position: usize) -> Outcome {
        self.mode = Mode::Insert;
        self.inserting_from = Some((text.to_string(), byte_offset(chars, position)));
        self.stay(chars, position)
    }

    fn normal(
        &mut self,
        text: &str,
        chars: &[char],
        position: usize,
        count: usize,
        action: Action,
    ) -> Outcome {
        let len = chars.len();
        match action {
            Action::Submit => Outcome {
                submit: true,
                ..self.stay(chars, position)
            },
            Action::Move(motion) => match self.motion(chars, position, motion, count, None) {
                Some((target, _)) => self.stay(chars, target),
                None => self.stay(chars, position),
            },
            Action::Operate(operator, target) => {
                let range = match target {
                    Target::Line => Some(0..len),
                    Target::Object { around, kind } => object(chars, position, around, kind),
                    Target::Motion(motion, inner) => self
                        .motion(chars, position, motion, count * inner, Some(operator))
                        .map(|(target, inclusive)| {
                            let end = (position.max(target) + usize::from(inclusive)).min(len);
                            position.min(target)..end
                        }),
                };
                match range {
                    Some(range) => self.operate(text, chars, position, operator, range),
                    None => self.stay(chars, position),
                }
            }
            Action::Object { .. } => self.stay(chars, position),
            Action::Replace(with) => {
                if len == 0 || position + count > len {
                    return self.stay(chars, position);
                }
                self.remember(text, chars, position);
                let mut new = chars.to_vec();
                for slot in &mut new[position..position + count] {
                    *slot = with;
                }
                self.changed(new, position + count - 1)
            }
            Action::Redo => self.restore(text, chars, position, false),
            Action::Simple(command) => match command {
                'x' => self.operate(
                    text,
                    chars,
                    position,
                    'd',
                    position..(position + count).min(len),
                ),
                'X' => self.operate(
                    text,
                    chars,
                    position,
                    'd',
                    position.saturating_sub(count)..position,
                ),
                's' => self.operate(
                    text,
                    chars,
                    position,
                    'c',
                    position..(position + count).min(len),
                ),
                'S' => self.operate(text, chars, position, 'c', 0..len),
                'D' => self.operate(text, chars, position, 'd', position..len),
                'C' => self.operate(text, chars, position, 'c', position..len),
                'Y' => self.operate(text, chars, position, 'y', position..len),
                'p' | 'P' => self.paste(text, chars, position, command == 'P', count),
                'u' => self.restore(text, chars, position, true),
                '~' => {
                    if len == 0 {
                        return self.stay(chars, position);
                    }
                    self.remember(text, chars, position);
                    let end = (position + count).min(len);
                    let mut new = chars[..position].to_vec();
                    new.extend(chars[position..end].iter().flat_map(|ch| swap_case(*ch)));
                    new.extend_from_slice(&chars[end..]);
                    let after = position + (new.len() - chars.len()) + (end - position);
                    self.changed(new, after)
                }
                'i' => self.start_insert(text, chars, position),
                'a' => self.start_insert(text, chars, (position + 1).min(len)),
                'I' => self.start_insert(text, chars, first_non_blank(chars)),
                'A' => self.start_insert(text, chars, len),
                'v' => {
                    self.mode = Mode::Visual;
                    self.anchor = position.min(len.saturating_sub(1));
                    self.stay(chars, position)
                }
                _ => self.stay(chars, position),
            },
        }
    }

    fn visual(
        &mut self,
        text: &str,
        chars: &[char],
        position: usize,
        count: usize,
        action: Action,
    ) -> Outcome {
        let len = chars.len();
        let selected = {
            let (start, end) = (self.anchor.min(position), self.anchor.max(position));
            start..(end + 1).min(len)
        };
        let leave = |vim: &mut Self| vim.mode = Mode::Normal;
        match action {
            Action::Submit => Outcome {
                submit: true,
                ..self.stay(chars, position)
            },
            Action::Move(motion) => match self.motion(chars, position, motion, count, None) {
                Some((target, _)) => self.stay(chars, target),
                None => self.stay(chars, position),
            },
            Action::Object { around, kind } => match object(chars, position, around, kind) {
                Some(range) if !range.is_empty() => {
                    self.anchor = range.start;
                    self.stay(chars, range.end - 1)
                }
                _ => self.stay(chars, position),
            },
            Action::Simple(command) => match command {
                'o' => {
                    let anchor = self.anchor;
                    self.anchor = position;
                    self.stay(chars, anchor)
                }
                'v' => {
                    leave(self);
                    self.stay(chars, position)
                }
                'd' | 'x' => {
                    leave(self);
                    self.operate(text, chars, position, 'd', selected)
                }
                'X' | 'D' => {
                    leave(self);
                    self.operate(text, chars, position, 'd', 0..len)
                }
                'c' | 's' => {
                    leave(self);
                    self.operate(text, chars, position, 'c', selected)
                }
                'C' | 'S' => {
                    leave(self);
                    self.operate(text, chars, position, 'c', 0..len)
                }
                'y' => {
                    leave(self);
                    self.operate(text, chars, position, 'y', selected)
                }
                'Y' => {
                    leave(self);
                    self.operate(text, chars, position, 'y', 0..len)
                }
                'p' | 'P' => {
                    leave(self);
                    if len == 0 {
                        return self.stay(chars, position);
                    }
                    self.remember(text, chars, position);
                    let replaced: String = chars[selected.clone()].iter().collect();
                    let pasted: Vec<char> = self.register.chars().collect();
                    let mut new = chars[..selected.start].to_vec();
                    new.extend_from_slice(&pasted);
                    new.extend_from_slice(&chars[selected.end..]);
                    if command == 'p' {
                        self.register = replaced;
                    }
                    let after = (selected.start + pasted.len()).saturating_sub(1);
                    self.changed(new, after)
                }
                '~' | 'u' | 'U' => {
                    leave(self);
                    if len == 0 {
                        return self.stay(chars, position);
                    }
                    self.remember(text, chars, position);
                    let mut new = chars[..selected.start].to_vec();
                    new.extend(chars[selected.clone()].iter().flat_map(|ch| match command {
                        'u' => ch.to_lowercase().collect::<Vec<_>>(),
                        'U' => ch.to_uppercase().collect(),
                        _ => swap_case(*ch),
                    }));
                    new.extend_from_slice(&chars[selected.end..]);
                    self.changed(new, selected.start)
                }
                _ => self.stay(chars, position),
            },
            _ => self.stay(chars, position),
        }
    }

    /// d, c or y over the characters `range`.
    fn operate(
        &mut self,
        text: &str,
        chars: &[char],
        position: usize,
        operator: char,
        range: Range<usize>,
    ) -> Outcome {
        let range = range.start.min(chars.len())..range.end.min(chars.len());
        let taken: String = chars[range.clone()].iter().collect();
        if operator == 'y' {
            self.register = taken.clone();
            return Outcome {
                copy: Some(taken),
                ..self.stay(chars, range.start)
            };
        }
        if range.is_empty() && operator == 'd' {
            return self.stay(chars, position);
        }
        self.remember(text, chars, position);
        if !taken.is_empty() {
            self.register = taken;
        }
        let mut new = chars[..range.start].to_vec();
        new.extend_from_slice(&chars[range.end..]);
        if operator == 'c' {
            // The insertion that follows is part of the change.
            self.mode = Mode::Insert;
            self.inserting_from = None;
        }
        self.changed(new, range.start)
    }

    fn paste(
        &mut self,
        text: &str,
        chars: &[char],
        position: usize,
        before: bool,
        count: usize,
    ) -> Outcome {
        if self.register.is_empty() {
            return self.stay(chars, position);
        }
        self.remember(text, chars, position);
        let pasted: Vec<char> = self.register.chars().collect::<Vec<_>>().repeat(count);
        let at = if before || chars.is_empty() {
            position
        } else {
            position + 1
        }
        .min(chars.len());
        let mut new = chars[..at].to_vec();
        new.extend_from_slice(&pasted);
        new.extend_from_slice(&chars[at..]);
        self.changed(new, at + pasted.len() - 1)
    }

    /// u, or ctrl-r with `undo` false.
    fn restore(&mut self, text: &str, chars: &[char], position: usize, undo: bool) -> Outcome {
        let (from, to) = if undo {
            (&mut self.undo, &mut self.redo)
        } else {
            (&mut self.redo, &mut self.undo)
        };
        let Some((old, cursor)) = from.pop() else {
            return self.stay(chars, position);
        };
        to.push((text.to_string(), byte_offset(chars, position)));
        let restored: Vec<char> = old.chars().collect();
        let at = char_index(&old, cursor);
        self.changed(restored, at)
    }

    /// Where a motion leads from `position`, and whether an operator takes
    /// the character there too.
    fn motion(
        &mut self,
        chars: &[char],
        position: usize,
        motion: Motion,
        count: usize,
        operator: Option<char>,
    ) -> Option<(usize, bool)> {
        let len = chars.len();
        let count = count.max(1);
        match motion {
            Motion::Left => Some((position.saturating_sub(count), false)),
            Motion::Right => {
                let end = if operator.is_some() {
                    len
                } else {
                    len.saturating_sub(1)
                };
                Some(((position + count).min(end), false))
            }
            Motion::WordForward(big) => {
                // cw changes to the end of the word, as ce.
                if operator == Some('c') && position < len && !chars[position].is_whitespace() {
                    let mut at = position;
                    for step in 0..count {
                        at = if step == 0 {
                            word_end_here(chars, at, big)
                        } else {
                            word_end(chars, at, big)
                        };
                    }
                    return Some((at, true));
                }
                let mut at = position;
                for _ in 0..count {
                    at = word_forward(chars, at, big);
                }
                Some((
                    if operator.is_some() {
                        at
                    } else {
                        at.min(len.saturating_sub(1))
                    },
                    false,
                ))
            }
            Motion::WordBack(big) => {
                let mut at = position;
                for _ in 0..count {
                    at = word_back(chars, at, big);
                }
                Some((at, false))
            }
            Motion::WordEnd(big) => {
                let mut at = position;
                for _ in 0..count {
                    at = word_end(chars, at, big);
                }
                Some((at.min(len.saturating_sub(1)), true))
            }
            Motion::LineStart => Some((0, false)),
            Motion::FirstNonBlank => Some((first_non_blank(chars), false)),
            Motion::LineEnd => Some((len.saturating_sub(1), true)),
            Motion::Find {
                target,
                forward,
                till,
            } => {
                self.find = Some((target, forward, till));
                find(chars, position, target, forward, till, count, false)
            }
            Motion::RepeatFind { reverse } => {
                let (target, forward, till) = self.find?;
                find(
                    chars,
                    position,
                    target,
                    forward != reverse,
                    till,
                    count,
                    true,
                )
            }
        }
    }
}

/// The command `keys` make, in normal mode or else in visual mode.
fn parse(keys: &[Key], visual: bool) -> Parse {
    let mut index = 0;
    let count = parse_count(keys, &mut index);
    let Some(key) = keys.get(index).copied() else {
        return Parse::Pending;
    };
    index += 1;
    let done = |action| Parse::Done(count.unwrap_or(1), action);
    if let Some(motion) = simple_motion(key) {
        return done(Action::Move(motion));
    }
    let Key::Char(ch) = key else {
        return match key {
            Key::Enter => done(Action::Submit),
            Key::Redo if !visual => done(Action::Redo),
            Key::Delete => done(Action::Simple('x')),
            _ => Parse::Invalid,
        };
    };
    match ch {
        'f' | 'F' | 't' | 'T' => match keys.get(index) {
            None => Parse::Pending,
            Some(Key::Char(target)) => done(Action::Move(Motion::Find {
                target: *target,
                forward: ch.is_lowercase(),
                till: ch.eq_ignore_ascii_case(&'t'),
            })),
            Some(_) => Parse::Invalid,
        },
        'r' if !visual => match keys.get(index) {
            None => Parse::Pending,
            Some(Key::Char(with)) => done(Action::Replace(*with)),
            Some(_) => Parse::Invalid,
        },
        'i' | 'a' if visual => match keys.get(index) {
            None => Parse::Pending,
            Some(Key::Char(kind)) if is_object(*kind) => done(Action::Object {
                around: ch == 'a',
                kind: *kind,
            }),
            Some(_) => Parse::Invalid,
        },
        'd' | 'c' | 'y' if !visual => {
            let mut inner_index = index;
            let inner = parse_count(keys, &mut inner_index);
            let Some(next) = keys.get(inner_index).copied() else {
                return Parse::Pending;
            };
            let target = match next {
                Key::Char(same) if same == ch && inner.is_none() => Target::Line,
                Key::Char(around @ ('i' | 'a')) => match keys.get(inner_index + 1) {
                    None => return Parse::Pending,
                    Some(Key::Char(kind)) if is_object(*kind) => Target::Object {
                        around: around == 'a',
                        kind: *kind,
                    },
                    Some(_) => return Parse::Invalid,
                },
                Key::Char(find @ ('f' | 'F' | 't' | 'T')) => match keys.get(inner_index + 1) {
                    None => return Parse::Pending,
                    Some(Key::Char(target)) => Target::Motion(
                        Motion::Find {
                            target: *target,
                            forward: find.is_lowercase(),
                            till: find.eq_ignore_ascii_case(&'t'),
                        },
                        inner.unwrap_or(1),
                    ),
                    Some(_) => return Parse::Invalid,
                },
                key => match simple_motion(key) {
                    Some(motion) => Target::Motion(motion, inner.unwrap_or(1)),
                    None => return Parse::Invalid,
                },
            };
            done(Action::Operate(ch, target))
        }
        _ => done(Action::Simple(ch)),
    }
}

/// A count typed before a command: digits, not starting with 0, which is a
/// motion.
fn parse_count(keys: &[Key], index: &mut usize) -> Option<usize> {
    let mut count: Option<usize> = None;
    while let Some(Key::Char(digit)) = keys.get(*index) {
        let Some(value) = digit.to_digit(10) else {
            break;
        };
        if value == 0 && count.is_none() {
            break;
        }
        count = Some(
            count
                .unwrap_or(0)
                .saturating_mul(10)
                .saturating_add(value as usize),
        );
        *index += 1;
    }
    count
}

fn simple_motion(key: Key) -> Option<Motion> {
    Some(match key {
        Key::Char('h') | Key::Left | Key::Backspace => Motion::Left,
        Key::Char('l') | Key::Char(' ') | Key::Right => Motion::Right,
        Key::Char('w') => Motion::WordForward(false),
        Key::Char('W') => Motion::WordForward(true),
        Key::Char('b') => Motion::WordBack(false),
        Key::Char('B') => Motion::WordBack(true),
        Key::Char('e') => Motion::WordEnd(false),
        Key::Char('E') => Motion::WordEnd(true),
        Key::Char('0') | Key::Home => Motion::LineStart,
        Key::Char('^') => Motion::FirstNonBlank,
        Key::Char('$') | Key::End => Motion::LineEnd,
        Key::Char(';') => Motion::RepeatFind { reverse: false },
        Key::Char(',') => Motion::RepeatFind { reverse: true },
        _ => return None,
    })
}

fn is_object(kind: char) -> bool {
    matches!(
        kind,
        'w' | 'W' | '"' | '\'' | '`' | '(' | ')' | 'b' | '[' | ']' | '{' | '}' | 'B' | '<' | '>'
    )
}

/// The character class for word motions: 0 blank, 1 word, 2 punctuation; a
/// big word (`W`) is anything but blank.
fn class(ch: char, big: bool) -> u8 {
    if ch.is_whitespace() {
        0
    } else if big || ch.is_alphanumeric() || ch == '_' {
        1
    } else {
        2
    }
}

fn word_forward(chars: &[char], position: usize, big: bool) -> usize {
    let len = chars.len();
    if position >= len {
        return len;
    }
    let mut at = position;
    let start = class(chars[at], big);
    if start != 0 {
        while at < len && class(chars[at], big) == start {
            at += 1;
        }
    }
    while at < len && class(chars[at], big) == 0 {
        at += 1;
    }
    at
}

fn word_back(chars: &[char], position: usize, big: bool) -> usize {
    let mut at = position.min(chars.len());
    while at > 0 && class(chars[at - 1], big) == 0 {
        at -= 1;
    }
    if at == 0 {
        return 0;
    }
    let kind = class(chars[at - 1], big);
    while at > 0 && class(chars[at - 1], big) == kind {
        at -= 1;
    }
    at
}

/// e: the end of the next word, at least one character on.
fn word_end(chars: &[char], position: usize, big: bool) -> usize {
    let len = chars.len();
    let mut at = position + 1;
    while at < len && class(chars[at], big) == 0 {
        at += 1;
    }
    if at >= len {
        return len.saturating_sub(1);
    }
    let kind = class(chars[at], big);
    while at + 1 < len && class(chars[at + 1], big) == kind {
        at += 1;
    }
    at
}

/// The end of the word at `position`, which may be `position` itself.
fn word_end_here(chars: &[char], position: usize, big: bool) -> usize {
    let len = chars.len();
    let kind = class(chars[position], big);
    let mut at = position;
    while at + 1 < len && class(chars[at + 1], big) == kind {
        at += 1;
    }
    at
}

fn first_non_blank(chars: &[char]) -> usize {
    chars
        .iter()
        .position(|ch| !ch.is_whitespace())
        .unwrap_or(chars.len().saturating_sub(1))
}

/// f, F, t and T: the `count`th `target` ahead or behind. Repeated, a t or T
/// already against its target goes to the next one.
fn find(
    chars: &[char],
    position: usize,
    target: char,
    forward: bool,
    till: bool,
    count: usize,
    repeat: bool,
) -> Option<(usize, bool)> {
    let mut at = position;
    for step in 0..count {
        let skip = usize::from(till && repeat && step == 0);
        at = if forward {
            (at + 1 + skip..chars.len()).find(|index| chars[*index] == target)?
        } else {
            (0..at.saturating_sub(skip))
                .rev()
                .find(|index| chars[*index] == target)?
        };
    }
    Some(match (forward, till) {
        (true, false) => (at, true),
        (true, true) => (at - 1, true),
        (false, false) => (at, false),
        (false, true) => (at + 1, false),
    })
}

/// The characters of a text object at `position`.
fn object(chars: &[char], position: usize, around: bool, kind: char) -> Option<Range<usize>> {
    match kind {
        'w' | 'W' => word_object(chars, position, around, kind == 'W'),
        '"' | '\'' | '`' => quote_object(chars, position, around, kind),
        '(' | ')' | 'b' => bracket_object(chars, position, around, '(', ')'),
        '[' | ']' => bracket_object(chars, position, around, '[', ']'),
        '{' | '}' | 'B' => bracket_object(chars, position, around, '{', '}'),
        '<' | '>' => bracket_object(chars, position, around, '<', '>'),
        _ => None,
    }
}

fn word_object(chars: &[char], position: usize, around: bool, big: bool) -> Option<Range<usize>> {
    let len = chars.len();
    if position >= len {
        return None;
    }
    let run = |at: usize| {
        let kind = class(chars[at], big);
        let mut start = at;
        while start > 0 && class(chars[start - 1], big) == kind {
            start -= 1;
        }
        let mut end = at + 1;
        while end < len && class(chars[end], big) == kind {
            end += 1;
        }
        start..end
    };
    let here = run(position);
    if !around {
        return Some(here);
    }
    if class(chars[position], big) == 0 {
        // The blanks and the word after them.
        return Some(if here.end < len {
            here.start..run(here.end).end
        } else {
            here
        });
    }
    // The word and the blanks after it, or else before it.
    if here.end < len && class(chars[here.end], big) == 0 {
        Some(here.start..run(here.end).end)
    } else if here.start > 0 && class(chars[here.start - 1], big) == 0 {
        Some(run(here.start - 1).start..here.end)
    } else {
        Some(here)
    }
}

fn quote_object(
    chars: &[char],
    position: usize,
    around: bool,
    quote: char,
) -> Option<Range<usize>> {
    let quotes: Vec<usize> = (0..chars.len()).filter(|at| chars[*at] == quote).collect();
    let pairs: Vec<(usize, usize)> = quotes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|[open, close]| (*open, *close))
        .collect();
    let (open, close) = pairs
        .iter()
        .find(|(open, close)| *open <= position && position <= *close)
        .or_else(|| pairs.iter().find(|(open, _)| *open > position))
        .copied()?;
    Some(if around {
        open..close + 1
    } else {
        open + 1..close
    })
}

fn bracket_object(
    chars: &[char],
    position: usize,
    around: bool,
    open: char,
    close: char,
) -> Option<Range<usize>> {
    if position >= chars.len() {
        return None;
    }
    // The opening bracket around the cursor, the cursor's own if on one.
    let start = if chars[position] == open {
        position
    } else {
        let mut depth = 0usize;
        let mut found = None;
        let from = if chars[position] == close {
            position
        } else {
            position + 1
        };
        for at in (0..from).rev() {
            if chars[at] == close && at != position {
                depth += 1;
            } else if chars[at] == open {
                if depth == 0 {
                    found = Some(at);
                    break;
                }
                depth -= 1;
            }
        }
        found?
    };
    let mut depth = 0usize;
    let end = (start + 1..chars.len()).find(|at| {
        if chars[*at] == open {
            depth += 1;
        } else if chars[*at] == close {
            if depth == 0 {
                return true;
            }
            depth -= 1;
        }
        false
    })?;
    Some(if around {
        start..end + 1
    } else {
        start + 1..end
    })
}

fn swap_case(ch: char) -> Vec<char> {
    if ch.is_lowercase() {
        ch.to_uppercase().collect()
    } else if ch.is_uppercase() {
        ch.to_lowercase().collect()
    } else {
        vec![ch]
    }
}

/// The character at byte `offset` of `text`.
fn char_index(text: &str, offset: usize) -> usize {
    text.char_indices()
        .take_while(|(at, _)| *at < offset)
        .count()
}

/// The byte offset of character `index`.
fn byte_offset(chars: &[char], index: usize) -> usize {
    chars[..index.min(chars.len())]
        .iter()
        .map(|ch| ch.len_utf8())
        .sum()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A field and its editing, driven by keys written as Vim does: `<Esc>`,
    /// `<CR>`, `<BS>`, `<C-r>`, or characters.
    struct Field {
        vim: Vim,
        text: String,
        cursor: usize,
        copied: Option<String>,
        submitted: bool,
    }

    impl Field {
        fn new(text: &str) -> Self {
            let mut vim = Vim::new();
            vim.reset(text, text.len());
            Field {
                vim,
                text: text.into(),
                cursor: text.len(),
                copied: None,
                submitted: false,
            }
        }

        /// Types `keys`; in insert mode, characters go into the text.
        fn keys(&mut self, keys: &str) -> &mut Self {
            let mut rest = keys;
            while !rest.is_empty() {
                let (key, used) = if let Some(after) = rest.strip_prefix("<Esc>") {
                    (Key::Escape, rest.len() - after.len())
                } else if let Some(after) = rest.strip_prefix("<CR>") {
                    (Key::Enter, rest.len() - after.len())
                } else if let Some(after) = rest.strip_prefix("<BS>") {
                    (Key::Backspace, rest.len() - after.len())
                } else if let Some(after) = rest.strip_prefix("<C-r>") {
                    (Key::Redo, rest.len() - after.len())
                } else {
                    let ch = rest.chars().next().unwrap();
                    (Key::Char(ch), ch.len_utf8())
                };
                rest = &rest[used..];
                match self.vim.key(&self.text, self.cursor, key) {
                    Some(outcome) => {
                        if let Some(text) = outcome.text {
                            self.text = text;
                        }
                        self.cursor = outcome.cursor;
                        self.copied = outcome.copy.or(self.copied.take());
                        self.submitted |= outcome.submit;
                    }
                    None => {
                        if let Key::Char(ch) = key {
                            self.text.insert(self.cursor, ch);
                            self.cursor += ch.len_utf8();
                        }
                    }
                }
            }
            self
        }

        /// The text with the cursor shown as `|`.
        fn shown(&self) -> String {
            format!(
                "{}|{}",
                &self.text[..self.cursor],
                &self.text[self.cursor..]
            )
        }
    }

    #[test]
    fn escape_leaves_insert_mode_on_the_last_character_typed() {
        let mut field = Field::new("");
        field.keys("un mot<Esc>");
        assert_eq!(field.vim.mode(), Mode::Normal);
        assert_eq!(field.shown(), "un mo|t");
        // Escape again is the field's owner's: it leaves the field.
        assert_eq!(field.vim.key(&field.text, field.cursor, Key::Escape), None);
    }

    #[test]
    fn motions_go_by_characters_words_and_ends() {
        let mut field = Field::new("une phrase, avec des mots");
        field.keys("<Esc>0");
        assert_eq!(field.shown(), "|une phrase, avec des mots");
        field.keys("w");
        assert_eq!(field.shown(), "une |phrase, avec des mots");
        field.keys("w");
        assert_eq!(field.shown(), "une phrase|, avec des mots");
        field.keys("W");
        assert_eq!(field.shown(), "une phrase, |avec des mots");
        field.keys("e");
        assert_eq!(field.shown(), "une phrase, ave|c des mots");
        field.keys("2b");
        assert_eq!(field.shown(), "une phrase|, avec des mots");
        field.keys("$");
        assert_eq!(field.shown(), "une phrase, avec des mot|s");
        field.keys("^ll");
        assert_eq!(field.shown(), "un|e phrase, avec des mots");
        field.keys("fa");
        assert_eq!(field.shown(), "une phr|ase, avec des mots");
        field.keys(";");
        assert_eq!(field.shown(), "une phrase, |avec des mots");
        field.keys(",");
        assert_eq!(field.shown(), "une phr|ase, avec des mots");
        field.keys("tm");
        assert_eq!(field.shown(), "une phrase, avec des| mots");
    }

    #[test]
    fn operators_take_motions_lines_and_objects() {
        let mut field = Field::new("une phrase à revoir");
        field.keys("<Esc>0dw");
        assert_eq!(field.shown(), "|phrase à revoir");
        field.keys("u");
        assert_eq!(field.shown(), "|une phrase à revoir");
        field.keys("<C-r>");
        assert_eq!(field.shown(), "|phrase à revoir");
        field.keys("wcwici<Esc>");
        assert_eq!(field.shown(), "phrase ic|i revoir");
        field.keys("diw");
        assert_eq!(field.shown(), "phrase | revoir");
        field.keys("u$daw");
        assert_eq!(field.shown(), "phrase ic|i");
        field.keys("0yeP");
        assert_eq!(field.shown(), "phras|ephrase ici");
        assert_eq!(field.copied.as_deref(), Some("phrase"));
        field.keys("dd");
        assert_eq!(field.shown(), "|");
        field.keys("p");
        assert_eq!(field.shown(), "phrasephrase ic|i");
    }

    #[test]
    fn counts_repeat_and_change_commands_insert() {
        let mut field = Field::new("a b c d e");
        field.keys("<Esc>03x");
        assert_eq!(field.shown(), "| c d e");
        field.keys("u0d2w");
        assert_eq!(field.shown(), "|c d e");
        field.keys("C!<Esc>");
        assert_eq!(field.shown(), "|!");
        field.keys("u");
        assert_eq!(field.shown(), "|c d e");
        field.keys("A f<Esc>");
        assert_eq!(field.shown(), "c d e |f");
        field.keys("u");
        assert_eq!(field.shown(), "c d |e");
        field.keys("0r!~");
        assert_eq!(field.shown(), "!| d e");
    }

    #[test]
    fn objects_find_quotes_and_brackets() {
        let mut field = Field::new(r#"voir (la "fig. 3" (b)) ici"#);
        field.keys("<Esc>0fgdi\"");
        assert_eq!(field.shown(), r#"voir (la "|" (b)) ici"#);
        let mut field = Field::new("voir (la (b) fin) ici");
        field.keys("<Esc>0fldi(");
        assert_eq!(field.shown(), "voir (|) ici");
        let mut field = Field::new("voir (la (b) fin) ici");
        field.keys("<Esc>0fbda(");
        assert_eq!(field.shown(), "voir (la | fin) ici");
    }

    #[test]
    fn visual_mode_selects_and_acts_on_the_selection() {
        let mut field = Field::new("un deux trois");
        field.keys("<Esc>0wve");
        assert_eq!(field.vim.mode(), Mode::Visual);
        assert_eq!(field.vim.selection(&field.text, field.cursor), Some(3..7));
        field.keys("U");
        assert_eq!(field.shown(), "un |DEUX trois");
        assert_eq!(field.vim.mode(), Mode::Normal);
        field.keys("viwc2<Esc>");
        assert_eq!(field.shown(), "un |2 trois");
        // "tro" yanked, then put over the first letter.
        field.keys("wvlly");
        assert_eq!(field.copied.as_deref(), Some("tro"));
        field.keys("0vp");
        assert_eq!(field.shown(), "tr|on 2 trois");
    }

    #[test]
    fn enter_submits_from_any_mode_but_insert() {
        let mut field = Field::new("fini");
        field.keys("<Esc><CR>");
        assert!(field.submitted);
        // In insert mode, Enter is the field's: the owner submits.
        let mut field = Field::new("fini");
        assert_eq!(field.vim.key("fini", 4, Key::Enter), None);
    }

    #[test]
    fn unicode_moves_by_characters() {
        let mut field = Field::new("été à là");
        field.keys("<Esc>0x");
        assert_eq!(field.shown(), "|té à là");
        field.keys("$X");
        assert_eq!(field.shown(), "té à |à");
    }
}
