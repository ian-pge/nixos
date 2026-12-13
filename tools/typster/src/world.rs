//! The world typster compiles in: the project's files, read from disk or
//! taken from the editor's unsaved buffers, the fonts and the packages.
//!
//! Files are read once and kept until they change. A change on disk or in
//! the editor marks that file only: it is read again at the next compilation
//! and its previous parse is edited in place, so the syntax nodes that did
//! not change keep their spans and Typst reuses everything it computed for
//! them. That is what makes compiling after a keystroke fast.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, LibraryExt, World};
use typst_kit::datetime::Time;
use typst_kit::downloader::SystemDownloader;
use typst_kit::files::{FileLoader, FsRoot, SystemFiles};
use typst_kit::fonts::FontStore;
use typst_kit::packages::SystemPackages;

use crate::project::Project;

/// Sent to the package registry when downloading packages.
const USER_AGENT: &str = concat!("typster/", env!("CARGO_PKG_VERSION"));

/// The fonts Typst can use: those of `TYPST_FONT_PATHS`, the system's, then
/// the ones embedded in Typst, in the order the Typst CLI uses.
pub fn load_fonts() -> FontStore {
    let started = std::time::Instant::now();
    let mut fonts = FontStore::new();
    if let Some(paths) = std::env::var_os("TYPST_FONT_PATHS") {
        for path in std::env::split_paths(&paths) {
            fonts.extend(typst_kit::fonts::scan(&path));
        }
    }
    fonts.extend(typst_kit::fonts::system());
    fonts.extend(typst_kit::fonts::embedded());
    log::debug!(
        "loaded {} fonts in {:?}",
        fonts.book().families().count(),
        started.elapsed()
    );
    fonts
}

/// What is known of a file.
#[derive(Default)]
struct Slot {
    /// The parsed text, while up to date.
    source: Option<FileResult<Source>>,
    /// The raw bytes, while up to date.
    bytes: Option<FileResult<Bytes>>,
    /// The parse from before the file changed, edited in place when the file
    /// is read again.
    stale: Option<Source>,
    /// Read during the current compilation.
    accessed: bool,
}

pub struct TypstWorld {
    project: Project,
    main: FileId,
    library: Arc<LazyHash<Library>>,
    fonts: Arc<FontStore>,
    files: SystemFiles,
    slots: Mutex<HashMap<FileId, Slot>>,
    /// The editor's unsaved texts, by path.
    overlay: HashMap<PathBuf, String>,
    time: Time,
}

impl TypstWorld {
    pub fn new(project: Project, fonts: Arc<FontStore>) -> anyhow::Result<Self> {
        let main = project_file(&project.root, &project.main)
            .ok_or_else(|| anyhow::anyhow!("{} is outside the project", project.main.display()))?;
        let files = SystemFiles::new(
            FsRoot::new(project.root.clone()),
            SystemPackages::new(SystemDownloader::new(USER_AGENT)),
        );
        Ok(Self {
            project,
            main,
            library: Arc::new(LazyHash::new(Library::builder().build())),
            fonts,
            files,
            slots: Mutex::default(),
            overlay: HashMap::new(),
            time: Time::system(),
        })
    }

    pub fn fonts(&self) -> &Arc<FontStore> {
        &self.fonts
    }

    pub fn shared_library(&self) -> &Arc<LazyHash<Library>> {
        &self.library
    }

    /// The file of the project at `path`, if it is inside the root.
    pub fn file_id(&self, path: &Path) -> Option<FileId> {
        project_file(&self.project.root, path)
    }

    /// Where a file is on disk, packages included.
    pub fn path(&self, id: FileId) -> Option<PathBuf> {
        self.files.resolve(id).ok()
    }

    /// Takes the editor's text of a file instead of the one on disk, or with
    /// `None` goes back to the disk. Returns whether that changed a project
    /// file, and the editor's text it replaced.
    pub fn set_overlay(&mut self, path: &Path, text: Option<String>) -> (bool, Option<String>) {
        let (changed, replaced) = match text {
            Some(text) if self.overlay.get(path) == Some(&text) => (false, None),
            Some(text) => (true, self.overlay.insert(path.to_path_buf(), text)),
            None => {
                let replaced = self.overlay.remove(path);
                (replaced.is_some(), replaced)
            }
        };
        if changed {
            self.invalidate(path);
        }
        (changed && self.file_id(path).is_some(), replaced)
    }

    /// The editor's text of a file, if it gave one.
    pub fn overlay(&self, path: &Path) -> Option<&str> {
        self.overlay.get(path).map(String::as_str)
    }

    /// A file changed on disk: it is read again at the next compilation,
    /// unless the editor's text stands for it.
    pub fn file_changed(&mut self, path: &Path) -> bool {
        if self.overlay.contains_key(path) {
            return false;
        }
        self.invalidate(path)
    }

    /// Reads every file again at the next compilation.
    pub fn reload(&mut self) {
        for slot in self.slots.get_mut().unwrap().values_mut() {
            mark_stale(slot);
        }
    }

    fn invalidate(&mut self, path: &Path) -> bool {
        let Some(id) = self.file_id(path) else {
            return false;
        };
        match self.slots.get_mut().unwrap().get_mut(&id) {
            Some(slot) => {
                let read = slot.source.is_some() || slot.bytes.is_some();
                mark_stale(slot);
                read
            }
            None => false,
        }
    }

    /// Gets ready for a compilation: the time moves on, and the files read
    /// are counted again.
    pub fn start_compilation(&mut self) {
        self.time = Time::system();
        for slot in self.slots.get_mut().unwrap().values_mut() {
            slot.accessed = false;
        }
    }

    /// The sources read by the last compilation, which spans of its document
    /// point into.
    pub fn accessed_sources(&self) -> HashMap<FileId, Source> {
        self.slots
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, slot)| slot.accessed)
            .filter_map(|(id, slot)| match &slot.source {
                Some(Ok(source)) => Some((*id, source.clone())),
                _ => None,
            })
            .collect()
    }

    /// The text of a file: the editor's, or the one on disk.
    fn read(&self, id: FileId) -> FileResult<Bytes> {
        if let VirtualRoot::Project = id.root()
            && let Ok(path) = id.vpath().realize(&self.project.root)
            && let Some(text) = self.overlay.get(&path)
        {
            return Ok(Bytes::from_string(text.clone()));
        }
        self.files.load(id)
    }
}

fn mark_stale(slot: &mut Slot) {
    if let Some(Ok(source)) = slot.source.take() {
        slot.stale = Some(source);
    }
    slot.bytes = None;
}

fn project_file(root: &Path, path: &Path) -> Option<FileId> {
    let vpath = VirtualPath::virtualize(root, path).ok()?;
    Some(RootedPath::new(VirtualRoot::Project, vpath).intern())
}

/// Decodes a text file, dropping a byte order mark.
fn decode(bytes: &Bytes) -> FileResult<&str> {
    let bytes = bytes.as_slice();
    let bytes = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes);
    std::str::from_utf8(bytes).map_err(|_| FileError::InvalidUtf8)
}

impl World for TypstWorld {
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
        let mut slots = self.slots.lock().unwrap();
        let slot = slots.entry(id).or_default();
        slot.accessed = true;
        if let Some(result) = &slot.source {
            return result.clone();
        }
        let result = self.read(id).and_then(|bytes| {
            let text = decode(&bytes)?;
            Ok(match slot.stale.take() {
                Some(mut source) => {
                    source.replace(text);
                    source
                }
                None => Source::new(id, text.to_string()),
            })
        });
        slot.source = Some(result.clone());
        result
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        let mut slots = self.slots.lock().unwrap();
        let slot = slots.entry(id).or_default();
        slot.accessed = true;
        if let Some(result) = &slot.bytes {
            return result.clone();
        }
        let result = self.read(id);
        slot.bytes = Some(result.clone());
        result
    }

    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.font(index)
    }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        self.time.today(offset)
    }
}
