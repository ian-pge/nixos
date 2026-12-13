//! Notes on a document: highlighted passages with an optional comment, and
//! drawings. A note is anchored in the source: a file and a byte range, with
//! the text of that range and some text around it to find it again.
//!
//! They are kept in `.typster/notes.json` at the root of the project, where
//! the agent working on the project can read them and `typster mcp` serves
//! them. The viewer and the MCP server both change the file, each under a
//! lock and by replacing the whole file, so neither loses the other's
//! changes.

use std::fs::{self, File};
use std::io::Write as _;
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context as _, Result};
use serde::{Deserialize, Serialize};

use crate::anchor;
use crate::document::Rect;

pub const DIRECTORY: &str = ".typster";
const FILE: &str = "notes.json";
const LOCK: &str = "notes.lock";
const VERSION: u32 = 1;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Highlight,
    Drawing,
}

/// Who made a note: the user in the window, or the agent through `typster
/// mcp`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Author {
    #[default]
    User,
    Agent,
}

impl Author {
    fn is_user(&self) -> bool {
        *self == Author::User
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    #[default]
    Open,
    Resolved,
}

/// A line drawn with the mouse.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Stroke {
    /// Width in points.
    pub width: f32,
    /// `#rrggbb`.
    pub color: String,
    /// In points from the page's top-left corner, written as SVG path data:
    /// `M x y L x y x y ...`.
    #[serde(rename = "path", with = "svg_path")]
    pub points: Vec<[f32; 2]>,
}

/// Points as SVG path data, to the tenth of a point, which keeps the notes
/// file short and readable.
mod svg_path {
    use std::fmt::Write as _;

    use serde::de::Error as _;
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(points: &[[f32; 2]], serializer: S) -> Result<S::Ok, S::Error> {
        let mut path = String::new();
        for (index, [x, y]) in points.iter().enumerate() {
            let command = match index {
                0 => "M ",
                1 => " L ",
                _ => " ",
            };
            write!(path, "{command}{} {}", number(*x), number(*y)).ok();
        }
        serializer.serialize_str(&path)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Vec<[f32; 2]>, D::Error> {
        let path = String::deserialize(deserializer)?;
        let numbers = path
            .split(|c: char| c.is_whitespace() || c == ',')
            .filter(|token| !matches!(*token, "" | "M" | "L"))
            .map(|token| token.parse::<f32>().map_err(D::Error::custom))
            .collect::<Result<Vec<f32>, _>>()?;
        if numbers.len() % 2 != 0 {
            return Err(D::Error::custom("a path needs pairs of numbers"));
        }
        Ok(numbers.chunks(2).map(|pair| [pair[0], pair[1]]).collect())
    }

    fn number(value: f32) -> String {
        let text = format!("{value:.1}");
        match text.strip_suffix(".0") {
            Some(whole) if whole != "-0" => whole.to_string(),
            Some(_) => "0".to_string(),
            None => text,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Note {
    pub id: u32,
    /// The main file of the document, relative to the project root.
    pub document: String,
    pub kind: Kind,
    #[serde(default)]
    pub status: Status,
    #[serde(default, skip_serializing_if = "Author::is_user")]
    pub author: Author,
    /// The colour of its mark, `#rrggbb`, when its author chose one.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub color: String,
    /// When it was made, as UTC RFC 3339.
    pub created: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub comment: String,

    /// The source file, relative to the project root.
    pub file: String,
    /// The passage, as a byte range of the file.
    pub start: usize,
    pub end: usize,
    /// Where it starts, from 1, the column in characters: for people.
    pub line: usize,
    pub column: usize,
    /// The source text of the passage.
    #[serde(default)]
    pub source: String,
    /// The source text just before and after it, to find it again.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub before: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub after: String,
    /// The passage as it reads in the document.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub quote: String,
    /// For a drawing, what it was drawn on: `text`, `figure`, `image`…
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub element: String,
    /// The passage was deleted from the source.
    #[serde(default, skip_serializing_if = "is_false")]
    pub detached: bool,

    /// The page it was last seen on, from 1, and where on it.
    pub page: usize,
    #[serde(default)]
    pub rects: Vec<Rect>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub strokes: Vec<Stroke>,
    /// Where what a drawing hangs on was when the strokes were placed: the
    /// strokes move as much as it does.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub anchor: Option<Rect>,
    /// A picture of a drawing over the page, relative to the project root.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
}

fn is_false(value: &bool) -> bool {
    !value
}

impl Note {
    /// The page, counted from 0.
    pub fn page_index(&self) -> usize {
        self.page.saturating_sub(1)
    }

    pub fn is_open(&self) -> bool {
        self.status == Status::Open
    }

    pub fn range(&self) -> Range<usize> {
        self.start..self.end
    }

    /// Anchors the note to `range` of `text`, the current text of its file.
    pub fn set_range(&mut self, text: &str, range: Range<usize>) {
        let end = range.end.min(text.len());
        let start = range.start.min(end);
        let (before, after) = anchor::context(text, &(start..end));
        let (line, column) = line_column(text, start);
        self.start = start;
        self.end = end;
        self.line = line;
        self.column = column;
        self.source = text[start..end].to_string();
        self.before = before;
        self.after = after;
        self.detached = false;
    }

    /// Checks the note against the current text of its file, and looks for
    /// its passage again if the text moved without it. Returns whether the
    /// note changed.
    pub fn verify(&mut self, text: &str) -> bool {
        if self.detached && self.source.is_empty() {
            return false;
        }
        let in_place = text
            .get(self.range())
            .is_some_and(|found| found == self.source);
        if in_place && !self.detached {
            return false;
        }
        match anchor::find_again(text, &self.source, &self.before, &self.after, self.start) {
            Some(range) => {
                self.set_range(text, range);
                true
            }
            None if !self.detached => {
                self.detached = true;
                true
            }
            None => false,
        }
    }
}

/// Line and column, from 1, of a byte offset; the column in characters.
pub fn line_column(text: &str, offset: usize) -> (usize, usize) {
    let offset = offset.min(text.len());
    let head = text.get(..offset).unwrap_or(text);
    let line = head.matches('\n').count() + 1;
    let column = head.rsplit('\n').next().unwrap_or("").chars().count() + 1;
    (line, column)
}

#[derive(Debug, Serialize, Deserialize)]
pub struct NotesFile {
    pub version: u32,
    #[serde(default)]
    pub notes: Vec<Note>,
}

impl Default for NotesFile {
    fn default() -> Self {
        Self {
            version: VERSION,
            notes: Vec::new(),
        }
    }
}

/// The notes of one document.
#[derive(Clone, Debug)]
pub struct Store {
    pub root: PathBuf,
    /// The main file, relative to the root.
    pub document: String,
}

impl Store {
    pub fn new(root: &Path, main: &Path) -> Self {
        Self {
            root: root.to_path_buf(),
            document: relative(root, main),
        }
    }

    pub fn directory(&self) -> PathBuf {
        self.root.join(DIRECTORY)
    }

    pub fn path(&self) -> PathBuf {
        self.directory().join(FILE)
    }

    /// The notes of this document.
    pub fn notes(&self) -> Result<Vec<Note>> {
        let file = read(&self.path())?;
        Ok(file
            .notes
            .into_iter()
            .filter(|note| note.document == self.document)
            .collect())
    }

    /// Changes the notes of the project under the lock, and returns those
    /// of this document afterwards along with what `change` returned. The
    /// file is only written if something changed.
    pub fn update<T>(&self, change: impl FnOnce(&mut Vec<Note>) -> T) -> Result<(T, Vec<Note>)> {
        let (result, notes) = update_all(&self.root, |notes| {
            let result = change(notes);
            (result, notes.clone())
        })?;
        let notes = notes
            .into_iter()
            .filter(|note| note.document == self.document)
            .collect();
        Ok((result, notes))
    }

    /// A path relative to the root when it is inside, for notes.
    pub fn relative(&self, path: &Path) -> String {
        relative(&self.root, path)
    }

    /// The absolute path of a path a note gives.
    pub fn resolve(&self, path: &str) -> PathBuf {
        self.root.join(path)
    }
}

/// The notes of every document of the project under `root`.
pub fn all(root: &Path) -> Result<Vec<Note>> {
    Ok(read(&root.join(DIRECTORY).join(FILE))?.notes)
}

/// Changes the notes of every document of the project under the lock. The
/// file is only written if something changed.
pub fn update_all<T>(root: &Path, change: impl FnOnce(&mut Vec<Note>) -> T) -> Result<T> {
    let directory = root.join(DIRECTORY);
    create_directory(&directory)?;
    let lock = File::create(directory.join(LOCK))
        .with_context(|| format!("cannot lock the notes in {}", directory.display()))?;
    lock.lock()?;
    let path = directory.join(FILE);
    let mut file = read(&path)?;
    let before = file.notes.clone();
    let result = change(&mut file.notes);
    if file.notes != before {
        write(&path, &file)?;
    }
    Ok(result)
}

/// The identifier for a new note.
pub fn next_id(notes: &[Note]) -> u32 {
    notes.iter().map(|note| note.id).max().unwrap_or(0) + 1
}

/// Where the picture of drawing `id` goes, relative to the project root.
pub fn picture(id: u32) -> String {
    format!("{DIRECTORY}/images/note-{id}.png")
}

/// Numbers the notes of the project `root` again from 1, without the gaps
/// left by the deleted ones: see [`renumber`]. The pictures of drawings
/// take their new number too. Gives how many notes there are and each
/// number that changed, old and new.
pub fn renumber_all(root: &Path) -> Result<(usize, Vec<(u32, u32)>)> {
    update_all(root, |notes| {
        let changed = renumber(notes);
        rename_pictures(root, notes, &changed);
        (notes.len(), changed)
    })
}

/// Numbers the notes again from 1 in reading order: the open ones first,
/// by document, page and place on the page, then the resolved ones. Gives
/// each number that changed, old and new.
pub fn renumber(notes: &mut [Note]) -> Vec<(u32, u32)> {
    notes.sort_by(reading_order);
    let mut changed = Vec::new();
    for (id, note) in (1..).zip(notes.iter_mut()) {
        if note.id != id {
            changed.push((note.id, id));
            note.id = id;
        }
    }
    changed
}

fn reading_order(a: &Note, b: &Note) -> std::cmp::Ordering {
    let top = |note: &Note| {
        note.rects
            .first()
            .map_or((f32::MAX, f32::MAX), |rect| (rect.y, rect.x))
    };
    let (a_top, b_top) = (top(a), top(b));
    (a.status != Status::Open)
        .cmp(&(b.status != Status::Open))
        .then_with(|| a.document.cmp(&b.document))
        // Those never placed on a page after the others.
        .then_with(|| (a.page == 0).cmp(&(b.page == 0)))
        .then_with(|| a.page.cmp(&b.page))
        .then_with(|| a_top.0.total_cmp(&b_top.0))
        .then_with(|| a_top.1.total_cmp(&b_top.1))
        .then_with(|| a.file.cmp(&b.file))
        .then_with(|| a.start.cmp(&b.start))
        .then_with(|| a.id.cmp(&b.id))
}

/// Renames the pictures of the renumbered drawings after their new number,
/// so that a drawing given one of their old numbers later does not write
/// over them.
fn rename_pictures(root: &Path, notes: &mut [Note], changed: &[(u32, u32)]) {
    let moved: Vec<u32> = changed.iter().map(|&(_, new)| new).collect();
    // Through a passing name first: a new number can be another's old one.
    for passing in [true, false] {
        for note in notes.iter_mut().filter(|note| moved.contains(&note.id)) {
            let Some(image) = &note.image else {
                continue;
            };
            let mut target = picture(note.id);
            if passing {
                target.push_str(".renumbering");
            }
            if fs::rename(root.join(image), root.join(&target)).is_ok() {
                note.image = Some(target);
            }
        }
    }
}

fn relative(root: &Path, path: &Path) -> String {
    path.strip_prefix(root)
        .unwrap_or(path)
        .to_string_lossy()
        .into_owned()
}

/// Creates the notes directory, which keeps itself out of git.
fn create_directory(directory: &Path) -> Result<()> {
    fs::create_dir_all(directory)
        .with_context(|| format!("cannot create {}", directory.display()))?;
    let ignore = directory.join(".gitignore");
    if !ignore.exists() {
        fs::write(&ignore, "# Notes taken in typster.\n*\n").ok();
    }
    Ok(())
}

fn read(path: &Path) -> Result<NotesFile> {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .with_context(|| format!("{} is not a notes file", path.display())),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(NotesFile::default()),
        Err(error) => Err(error).with_context(|| format!("cannot read {}", path.display())),
    }
}

/// Replaces the file at once: readers see the old notes or the new ones.
fn write(path: &Path, file: &NotesFile) -> Result<()> {
    let mut json = serde_json::to_string_pretty(file)?;
    json.push('\n');
    let temporary = path.with_extension("json.tmp");
    let mut out = File::create(&temporary)
        .with_context(|| format!("cannot write {}", temporary.display()))?;
    out.write_all(json.as_bytes())?;
    out.sync_all()?;
    fs::rename(&temporary, path).with_context(|| format!("cannot write {}", path.display()))
}

/// The current time as UTC RFC 3339, to the second.
pub fn now() -> String {
    timestamp(SystemTime::now())
}

fn timestamp(time: SystemTime) -> String {
    let seconds = time
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let (year, month, day) = civil_from_days((seconds / 86_400) as i64);
    let rest = seconds % 86_400;
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        rest / 3600,
        rest % 3600 / 60,
        rest % 60
    )
}

/// The date of a day counted from 1970-01-01 (Howard Hinnant's algorithm).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let days = days + 719_468;
    let era = days.div_euclid(146_097);
    let day_of_era = days.rem_euclid(146_097);
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let shifted_month = (5 * day_of_year + 2) / 153;
    let day = (day_of_year - (153 * shifted_month + 2) / 5 + 1) as u32;
    let month = if shifted_month < 10 {
        shifted_month + 3
    } else {
        shifted_month - 9
    } as u32;
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    (year, month, day)
}

#[cfg(test)]
pub mod tests {
    use super::*;

    pub fn highlight(text: &str, passage: &str) -> Note {
        let start = text.find(passage).unwrap();
        let mut note = Note {
            id: 1,
            document: "main.typ".into(),
            kind: Kind::Highlight,
            status: Status::Open,
            author: Author::User,
            color: String::new(),
            created: now(),
            comment: String::new(),
            file: "main.typ".into(),
            start: 0,
            end: 0,
            line: 1,
            column: 1,
            source: String::new(),
            before: String::new(),
            after: String::new(),
            quote: passage.into(),
            element: String::new(),
            detached: false,
            page: 1,
            rects: Vec::new(),
            strokes: Vec::new(),
            anchor: None,
            image: None,
        };
        note.set_range(text, start..start + passage.len());
        note
    }

    #[test]
    fn timestamps_are_rfc3339() {
        assert_eq!(timestamp(UNIX_EPOCH), "1970-01-01T00:00:00Z");
        let leap = UNIX_EPOCH + std::time::Duration::from_secs(951_868_800 - 1);
        assert_eq!(timestamp(leap), "2000-02-29T23:59:59Z");
        let new_year = UNIX_EPOCH + std::time::Duration::from_secs(1_704_067_200 + 3723);
        assert_eq!(timestamp(new_year), "2024-01-01T01:02:03Z");
    }

    #[test]
    fn a_note_knows_its_line_and_column() {
        let text = "= Titre\n\nUn élément noté ici.";
        let note = highlight(text, "noté");
        assert_eq!((note.line, note.column), (3, 12));
        assert_eq!(note.source, "noté");
        assert_eq!(note.before, "= Titre\n\nUn élément ");
    }

    #[test]
    fn a_note_whose_text_moved_is_found_again() {
        let text = "Intro.\n\nLe passage noté.";
        let mut note = highlight(text, "passage noté");
        let edited = "Une nouvelle intro, plus longue.\n\nLe passage noté.";
        assert!(note.verify(edited));
        assert_eq!(&edited[note.range()], "passage noté");
        assert_eq!(note.line, 3);
        assert!(!note.verify(edited));
        let rewritten = "Tout a changé.";
        assert!(note.verify(rewritten));
        assert!(note.detached);
        // Put back, it is found again.
        assert!(note.verify(edited));
        assert!(!note.detached);
    }

    #[test]
    fn updates_are_kept_and_only_this_document_is_returned() {
        let root = std::env::temp_dir().join(format!("typster-notes-{}", std::process::id()));
        fs::create_dir_all(&root).unwrap();
        let store = Store::new(&root, &root.join("main.typ"));
        assert_eq!(store.document, "main.typ");

        let (id, notes) = store
            .update(|notes| {
                let id = next_id(notes);
                notes.push(Note {
                    id,
                    ..highlight("a b c", "b")
                });
                notes.push(Note {
                    id: id + 1,
                    document: "other.typ".into(),
                    ..highlight("a b c", "c")
                });
                id
            })
            .unwrap();
        assert_eq!(id, 1);
        assert_eq!(notes.len(), 1);
        assert_eq!(store.notes().unwrap().len(), 1);
        assert!(root.join(".typster/.gitignore").exists());
        let json = fs::read_to_string(store.path()).unwrap();
        assert!(json.contains("\"kind\": \"highlight\""));
        assert!(!json.contains("detached"));
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn renumbering_fills_the_gaps_in_reading_order() {
        let root = std::env::temp_dir().join(format!("typster-renumber-{}", std::process::id()));
        fs::remove_dir_all(&root).ok();
        fs::create_dir_all(root.join(DIRECTORY).join("images")).unwrap();
        let at = |id: u32, page: usize, y: f32| Note {
            id,
            page,
            rects: vec![Rect {
                x: 10.0,
                y,
                width: 5.0,
                height: 5.0,
            }],
            ..highlight("a b c", "b")
        };
        // Drawings 4 and 9 have pictures; 4 goes to 3 while 9 goes to 4,
        // so the picture of 9 cannot take its new name straight away.
        fs::write(root.join(picture(4)), "quatre").unwrap();
        fs::write(root.join(picture(9)), "neuf").unwrap();
        let store = Store::new(&root, &root.join("main.typ"));
        store
            .update(|notes| {
                notes.push(Note {
                    status: Status::Resolved,
                    ..at(2, 1, 0.0)
                });
                notes.push(Note {
                    image: Some(picture(9)),
                    ..at(9, 2, 50.0)
                });
                notes.push(at(7, 1, 300.0));
                notes.push(Note {
                    image: Some(picture(4)),
                    ..at(4, 2, 10.0)
                });
                notes.push(at(12, 1, 20.0));
            })
            .unwrap();

        let (count, changed) = renumber_all(&root).unwrap();
        assert_eq!(count, 5);
        assert_eq!(changed, [(12, 1), (7, 2), (4, 3), (9, 4), (2, 5)]);
        let notes = all(&root).unwrap();
        let ids: Vec<u32> = notes.iter().map(|note| note.id).collect();
        assert_eq!(ids, [1, 2, 3, 4, 5]);
        assert_eq!(notes[2].image.as_deref(), Some(picture(3).as_str()));
        assert_eq!(notes[3].image.as_deref(), Some(picture(4).as_str()));
        assert_eq!(fs::read_to_string(root.join(picture(3))).unwrap(), "quatre");
        assert_eq!(fs::read_to_string(root.join(picture(4))).unwrap(), "neuf");
        assert!(!root.join(picture(9)).exists());
        assert_eq!(next_id(&notes), 6);

        // Numbered already: nothing changes.
        assert_eq!(renumber_all(&root).unwrap(), (5, Vec::new()));
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn strokes_are_written_as_svg_paths() {
        let stroke = Stroke {
            width: 2.0,
            color: "#d20f39".into(),
            points: vec![[10.0, 20.04], [30.26, -0.01], [5.5, 6.0]],
        };
        let json = serde_json::to_string(&stroke).unwrap();
        assert_eq!(
            json,
            r##"{"width":2.0,"color":"#d20f39","path":"M 10 20 L 30.3 0 5.5 6"}"##
        );
        let back: Stroke = serde_json::from_str(&json).unwrap();
        assert_eq!(back.points, vec![[10.0, 20.0], [30.3, 0.0], [5.5, 6.0]]);
        let odd = r##"{"width":2.0,"color":"#d20f39","path":"M 1 2 L 3"}"##;
        assert!(serde_json::from_str::<Stroke>(odd).is_err());
    }
}
