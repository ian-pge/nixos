//! The compiler thread. It keeps the world, takes the editor's texts and the
//! changes on disk as they come, and compiles. Whatever arrives while it
//! compiles is taken all at once afterwards, so it never spends time on a
//! text that is already outdated.
//!
//! Each successful compilation goes to the viewer as a [`Snapshot`]; a failed
//! one only sends its errors, and the viewer keeps showing the last good
//! document. The PDF is written in the background from the same document,
//! once the edits pause.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};

use anyhow::Result;
use futures::channel::mpsc::UnboundedSender;
use typst::World;
use typst::WorldExt;
use typst::diag::{Severity, SourceDiagnostic, Warned};
use typst::syntax::{DiagSpan, FileId};
use typst_layout::PagedDocument;

use crate::document::{Diagnostic, Edit, Files, PageInfo, Place, Snapshot};
use crate::project::Project;
use crate::warm;
use crate::world::{self, TypstWorld};

/// How long the edits must pause before the PDF is written.
const EXPORT_DELAY: Duration = Duration::from_millis(800);

pub enum Command {
    /// The editor's text of a file, given by relay `relay`, or `None` once
    /// the editor closed it. Where it differs from the text before is the
    /// edit the viewer follows.
    Text {
        relay: u64,
        path: PathBuf,
        text: Option<String>,
        sent: Option<Instant>,
    },
    /// A relay went away: the files it gave are read from disk again.
    RelayGone(u64),
    /// Files changed on disk.
    Disk(Vec<PathBuf>),
    /// Read every file again.
    Reload,
}

pub enum Event {
    Compiled(Arc<Snapshot>),
    Failed {
        errors: Vec<Diagnostic>,
        compiled_in: Duration,
    },
    /// The PDF was written, or could not be.
    Exported(Result<(PathBuf, Duration), String>),
}

pub struct Compiler {
    commands: Sender<Command>,
}

impl Compiler {
    pub fn spawn(project: Project, export: bool, events: UnboundedSender<Event>) -> Result<Self> {
        let (commands, receiver) = mpsc::channel();
        std::thread::Builder::new()
            .name("typster-compile".into())
            .spawn(move || run(project, export, receiver, events))?;
        Ok(Self { commands })
    }

    pub fn sender(&self) -> Sender<Command> {
        self.commands.clone()
    }

    pub fn send(&self, command: Command) {
        self.commands.send(command).ok();
    }
}

/// What the thread keeps between compilations.
struct State {
    world: TypstWorld,
    /// Which relay gave the editor's text of each file.
    owners: HashMap<PathBuf, u64>,
    /// Where files are on disk, which never changes.
    paths: HashMap<FileId, PathBuf>,
    generation: u64,
    /// The file last edited since the last compilation, as it was then.
    edited: Option<Edited>,
    /// The last document compiled, which the next compilation starts from.
    last: Option<Arc<PagedDocument>>,
}

/// A file the editor changed, with its text before: what differs is the
/// edit, worked out once the texts that came in a row are all taken.
struct Edited {
    path: PathBuf,
    before: String,
    /// When the newest of its texts was typed.
    sent: Option<Instant>,
}

impl State {
    /// Takes a command in. Returns whether the document may have changed.
    fn apply(&mut self, command: Command) -> bool {
        match command {
            Command::Text {
                relay,
                path,
                text,
                sent,
            } => {
                let path = std::fs::canonicalize(&path).unwrap_or(path);
                let typed = text.is_some();
                match typed {
                    true => self.owners.insert(path.clone(), relay),
                    false => self.owners.remove(&path),
                };
                let (changed, replaced) = self.world.set_overlay(&path, text);
                // A file's first text, as Zed opens it, is no edit.
                if changed
                    && typed
                    && let Some(replaced) = replaced
                {
                    match &mut self.edited {
                        Some(edited) if edited.path == path => edited.sent = sent,
                        _ => {
                            self.edited = Some(Edited {
                                path,
                                before: replaced,
                                sent,
                            })
                        }
                    }
                }
                changed
            }
            Command::RelayGone(relay) => {
                let gone: Vec<PathBuf> = self
                    .owners
                    .iter()
                    .filter(|(_, owner)| **owner == relay)
                    .map(|(path, _)| path.clone())
                    .collect();
                let mut changed = false;
                for path in gone {
                    self.owners.remove(&path);
                    changed |= self.world.set_overlay(&path, None).0;
                }
                changed
            }
            Command::Disk(paths) => {
                let mut changed = false;
                for path in paths {
                    changed |= self.world.file_changed(&path);
                }
                changed
            }
            Command::Reload => {
                self.world.reload();
                true
            }
        }
    }

    /// Where the file edited since the last compilation differs from what
    /// it was then.
    fn take_edit(&mut self) -> Option<Edit> {
        let Edited { path, before, sent } = self.edited.take()?;
        let range = edited(&before, self.world.overlay(&path)?)?;
        Some(Edit {
            path,
            start: range.start,
            offset: range.end,
            sent,
        })
    }

    fn path(&mut self, id: FileId) -> Option<PathBuf> {
        if let Some(path) = self.paths.get(&id) {
            return Some(path.clone());
        }
        let path = self.world.path(id)?;
        self.paths.insert(id, path.clone());
        Some(path)
    }

    fn compile(&mut self, exporter: Option<&Exporter>) -> Event {
        let started = Instant::now();
        self.world.start_compilation();
        let Warned { output, warnings } = warm::compile(&self.world, self.last.as_deref());
        let compiled_in = started.elapsed();
        let event = match output {
            Ok(document) => {
                self.generation += 1;
                let document = Arc::new(document);
                self.last = Some(document.clone());
                let pages = document
                    .pages()
                    .iter()
                    .map(|page| {
                        let size = page.frame.size();
                        PageInfo {
                            width: size.x.to_pt() as f32,
                            height: size.y.to_pt() as f32,
                            hash: typst::utils::hash128(page),
                        }
                    })
                    .collect();
                let sources = self.world.accessed_sources();
                let paths = sources
                    .keys()
                    .filter_map(|id| Some((*id, self.path(*id)?)))
                    .collect();
                let files = Files::new(
                    self.world.main(),
                    sources,
                    paths,
                    self.world.shared_library().clone(),
                    self.world.fonts().clone(),
                );
                let snapshot = Snapshot {
                    generation: self.generation,
                    document: document.clone(),
                    pages,
                    files: Arc::new(files),
                    warnings: diagnostics(&self.world, &warnings),
                    compiled_in,
                    edit: self.take_edit(),
                };
                log::debug!(
                    "compiled {} pages in {compiled_in:?} ({:?} with the snapshot)",
                    snapshot.pages.len(),
                    started.elapsed()
                );
                if let Some(exporter) = exporter {
                    exporter.export(document);
                }
                Event::Compiled(Arc::new(snapshot))
            }
            Err(errors) => {
                self.edited = None;
                log::debug!("compilation failed in {compiled_in:?}");
                Event::Failed {
                    errors: diagnostics(&self.world, &errors),
                    compiled_in,
                }
            }
        };
        // Forget what has not been used for a while.
        comemo::evict(10);
        event
    }
}

/// Compilations on the calling thread, for the command line: one-off
/// compilations and measurements.
pub struct Session {
    state: State,
}

impl Session {
    pub fn new(project: Project) -> Result<Self> {
        let fonts = Arc::new(world::load_fonts());
        let world = TypstWorld::new(project, fonts)?;
        Ok(Self {
            state: State {
                world,
                owners: HashMap::new(),
                paths: HashMap::new(),
                generation: 0,
                edited: None,
                last: None,
            },
        })
    }

    /// Compiles what the files hold now.
    pub fn compile(&mut self) -> Event {
        self.state.compile(None)
    }

    /// Replaces the text of a file, as the editor does while typing.
    pub fn set_text(&mut self, path: &Path, text: String) {
        self.state.apply(Command::Text {
            relay: 0,
            path: path.to_path_buf(),
            text: Some(text),
            sent: Some(Instant::now()),
        });
    }

    /// The text of a file as the compiler sees it.
    pub fn text(&self, path: &Path) -> Option<String> {
        let id = self.state.world.file_id(path)?;
        Some(self.state.world.source(id).ok()?.text().to_string())
    }
}

fn run(
    project: Project,
    export: bool,
    commands: Receiver<Command>,
    events: UnboundedSender<Event>,
) {
    let pdf = project.pdf_path();
    let fonts = Arc::new(world::load_fonts());
    let world = match TypstWorld::new(project, fonts) {
        Ok(world) => world,
        Err(error) => {
            let failure = Event::Failed {
                errors: vec![Diagnostic {
                    error: true,
                    message: format!("{error:#}"),
                    place: None,
                    hints: Vec::new(),
                }],
                compiled_in: Duration::ZERO,
            };
            events.unbounded_send(failure).ok();
            return;
        }
    };
    let exporter = export.then(|| Exporter::spawn(pdf, events.clone()));
    let mut state = State {
        world,
        owners: HashMap::new(),
        paths: HashMap::new(),
        generation: 0,
        edited: None,
        last: None,
    };
    let mut dirty = true;
    loop {
        if !dirty {
            match commands.recv() {
                Ok(command) => dirty |= state.apply(command),
                Err(_) => return,
            }
        }
        // Everything already waiting: the latest texts win.
        while let Ok(command) = commands.try_recv() {
            dirty |= state.apply(command);
        }
        if !dirty {
            continue;
        }
        dirty = false;
        if events
            .unbounded_send(state.compile(exporter.as_ref()))
            .is_err()
        {
            return;
        }
    }
}

/// Writes the PDF in the background once the compilations pause.
struct Exporter {
    documents: Sender<Arc<PagedDocument>>,
}

impl Exporter {
    fn spawn(path: PathBuf, events: UnboundedSender<Event>) -> Self {
        let (documents, receiver) = mpsc::channel::<Arc<PagedDocument>>();
        std::thread::Builder::new()
            .name("typster-pdf".into())
            .spawn(move || {
                let mut written = None;
                while let Ok(mut document) = receiver.recv() {
                    let mut last = false;
                    loop {
                        match receiver.recv_timeout(EXPORT_DELAY) {
                            Ok(newer) => document = newer,
                            Err(RecvTimeoutError::Timeout) => break,
                            Err(RecvTimeoutError::Disconnected) => {
                                last = true;
                                break;
                            }
                        }
                    }
                    let hash = typst::utils::hash128(&*document);
                    if written != Some(hash) {
                        let result = export_pdf(&document, &path);
                        if result.is_ok() {
                            written = Some(hash);
                        }
                        if events.unbounded_send(Event::Exported(result)).is_err() {
                            return;
                        }
                    }
                    if last {
                        return;
                    }
                }
            })
            .expect("cannot start the PDF thread");
        Self { documents }
    }

    fn export(&self, document: Arc<PagedDocument>) {
        self.documents.send(document).ok();
    }
}

/// Writes the PDF of `document` to `path`, replacing the file at once so
/// that a PDF viewer never reads half of it.
pub fn export_pdf(document: &PagedDocument, path: &Path) -> Result<(PathBuf, Duration), String> {
    let started = Instant::now();
    let bytes = typst_pdf::pdf(document, &typst_pdf::PdfOptions::default()).map_err(|errors| {
        errors
            .first()
            .map(|error| error.message.to_string())
            .unwrap_or_else(|| "the PDF export failed".into())
    })?;
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    let temporary = path.with_file_name(format!(".{name}.typster"));
    std::fs::write(&temporary, &bytes)
        .and_then(|()| std::fs::rename(&temporary, path))
        .map_err(|error| format!("cannot write {}: {error}", path.display()))?;
    log::debug!("wrote {} in {:?}", path.display(), started.elapsed());
    Ok((path.to_path_buf(), started.elapsed()))
}

pub fn diagnostics(world: &TypstWorld, list: &[SourceDiagnostic]) -> Vec<Diagnostic> {
    list.iter()
        .map(|diagnostic| Diagnostic {
            error: diagnostic.severity == Severity::Error,
            message: diagnostic.message.to_string(),
            place: place_of(world, diagnostic),
            hints: diagnostic
                .hints
                .iter()
                .map(|hint| hint.v.to_string())
                .collect(),
        })
        .collect()
}

/// Where a problem is: its own place if it is in the project, or else the
/// first call that leads to it from the project, as when a package fails.
fn place_of(world: &TypstWorld, diagnostic: &SourceDiagnostic) -> Option<Place> {
    let spans = std::iter::once(diagnostic.span).chain(
        diagnostic
            .trace
            .iter()
            .map(|point| DiagSpan::from(point.span)),
    );
    let mut first = None;
    for span in spans {
        let Some(place) = place_of_span(world, span) else {
            continue;
        };
        if span
            .id()
            .is_some_and(|id| matches!(id.root(), typst::syntax::VirtualRoot::Project))
        {
            return Some(place);
        }
        first.get_or_insert(place);
    }
    first
}

fn place_of_span(world: &TypstWorld, span: DiagSpan) -> Option<Place> {
    let id = span.id()?;
    let range = world.range(span)?;
    let text = match world.source(id) {
        Ok(source) => source.text().to_string(),
        Err(_) => String::from_utf8(world.file(id).ok()?.to_vec()).ok()?,
    };
    let offset = range.start.min(text.len());
    let head = text.get(..offset)?;
    Some(Place {
        path: world.path(id)?,
        offset,
        line: head.matches('\n').count() + 1,
        column: head.rsplit('\n').next().unwrap_or("").chars().count() + 1,
    })
}

/// Where `new` differs from `old`: what was written, from its first byte
/// changed to just after it, or an empty range where text was deleted. An
/// agent's edit comes as a whole passage put back with a word changed: only
/// that word counts. The spaces and line breaks around what was written are
/// left out: a paragraph added comes with a blank line, which would put its
/// end at the start of the next one. Only spaces typed stay as they are.
fn edited(old: &str, new: &str) -> Option<std::ops::Range<usize>> {
    let range = changed(old, new)?;
    let inside = &new[range.clone()];
    let trimmed = inside.trim();
    if trimmed.is_empty() {
        return Some(range);
    }
    let start = range.start + (inside.len() - inside.trim_start().len());
    Some(start..start + trimmed.len())
}

/// The span of `new` that differs from `old`, between what they start and
/// end with in common.
fn changed(old: &str, new: &str) -> Option<std::ops::Range<usize>> {
    let mut prefix = old
        .bytes()
        .zip(new.bytes())
        .take_while(|(a, b)| a == b)
        .count();
    if prefix == old.len() && prefix == new.len() {
        return None;
    }
    while !old.is_char_boundary(prefix) || !new.is_char_boundary(prefix) {
        prefix -= 1;
    }
    let limit = old.len().min(new.len()) - prefix;
    let mut suffix = old
        .bytes()
        .rev()
        .zip(new.bytes().rev())
        .take(limit)
        .take_while(|(a, b)| a == b)
        .count();
    while !new.is_char_boundary(new.len() - suffix) {
        suffix -= 1;
    }
    Some(prefix..new.len() - suffix)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_changed_is_between_what_the_texts_share() {
        assert_eq!(changed("abc", "abXc"), Some(2..3));
        assert_eq!(changed("abXc", "abc"), Some(2..2));
        assert_eq!(changed("abc", "abc"), None);
        assert_eq!(changed("é", "è"), Some(0..2));
        assert_eq!(changed("a\n\nc", "a\n\nb\n\nc"), Some(3..6));
    }

    #[test]
    fn a_passage_put_back_with_one_word_changed_is_that_word() {
        let old = "= Titre\n\nUne phrase avec un mot faux, et la suite.\n\nAutre.\n";
        let new = old.replace("faux", "juste");
        let at = old.find("faux").unwrap();
        assert_eq!(edited(old, &new), Some(at..at + "juste".len()));
    }

    #[test]
    fn what_was_written_leaves_out_the_blank_lines_around_it() {
        let old = "a\n\nc";
        let new = "a\n\nb b \n\nc";
        assert_eq!(edited(old, new), Some(3..6));
        // Spaces typed are what was written.
        assert_eq!(edited("ab", "a  b"), Some(1..3));
        assert_eq!(edited("abc", "ac"), Some(1..1));
    }
}
