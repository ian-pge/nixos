//! Which document a file belongs to: the main file compiled and the root
//! Typst resolves absolute paths from.
//!
//! The main file is the file that includes or imports this one, directly or
//! through others, found among the `.typ` files of the directories above it:
//! a chapter leads to the thesis that includes it, whatever its name. Among
//! several, a `main.typ`, or else the one using the most files. If no file
//! leads to it, the nearest `main.typ` above, or else the file itself.
//!
//! The root is the git repository of the main file. Outside of git, it is
//! the directory holding the main file and every file it uses, so that a
//! chapter importing `../macros.typ` compiles.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};

use anyhow::{Context as _, Result, bail};
use typst::syntax::{SyntaxNode, ast};

/// Name of the main file looked for above a file when none includes it.
pub const MAIN_NAME: &str = "main.typ";

/// Outside of git, how many directories above a file are searched for its
/// main file.
const LEVELS_OUTSIDE_GIT: usize = 4;
/// How many `.typ` files of one directory are read at most.
const FILES_PER_DIRECTORY: usize = 200;
/// How many files are read at most to find the main file.
const FILES_READ: usize = 1000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Project {
    /// Canonical.
    pub root: PathBuf,
    /// Canonical, inside the root.
    pub main: PathBuf,
}

impl Project {
    /// The project `file` belongs to. `main` and `root` override what would
    /// be guessed.
    pub fn locate(file: &Path, main: Option<&Path>, root: Option<&Path>) -> Result<Self> {
        let file = canonical(file)?;
        if !file.is_file() {
            bail!("{} is not a file", file.display());
        }
        let mut graph = Graph::default();
        let main = match main {
            Some(main) => canonical(main)?,
            None => find_main(&file, &mut graph),
        };
        let given = root.map(canonical).transpose()?;
        let root = match given {
            Some(root) if main.starts_with(&root) => root,
            // A main file outside the root given by hand gets its own.
            _ => repository(&main).unwrap_or_else(|| graph.root_of(&main)),
        };
        Ok(Self { root, main })
    }

    pub fn main_name(&self) -> String {
        file_name(&self.main)
    }

    /// Where the PDF goes: next to the main file, with its name.
    pub fn pdf_path(&self) -> PathBuf {
        self.main.with_extension("pdf")
    }

    /// The path relative to the root, when it is inside.
    pub fn relative(&self, path: &Path) -> String {
        path.strip_prefix(&self.root)
            .unwrap_or(path)
            .to_string_lossy()
            .into_owned()
    }
}

pub fn canonical(path: &Path) -> Result<PathBuf> {
    std::fs::canonicalize(path).with_context(|| format!("cannot open {}", path.display()))
}

fn parent(path: &Path) -> &Path {
    path.parent().unwrap_or(Path::new("/"))
}

/// The nearest directory above `file` holding a git repository.
fn repository(file: &Path) -> Option<PathBuf> {
    parent(file)
        .ancestors()
        .find(|directory| directory.join(".git").exists())
        .map(Path::to_path_buf)
}

/// The directories searched for the main file of `file`: from its own up
/// to its git repository, or else a few levels up, never the home directory
/// or the top of the file system.
fn search_directories(file: &Path) -> Vec<PathBuf> {
    let directories = parent(file).ancestors();
    match repository(file) {
        Some(repository) => directories
            .take_while(|directory| directory.starts_with(&repository))
            .map(Path::to_path_buf)
            .collect(),
        None => {
            let home = std::env::var_os("HOME").map(PathBuf::from);
            directories
                .take_while(|directory| {
                    directory.parent().is_some() && Some(*directory) != home.as_deref()
                })
                .take(LEVELS_OUTSIDE_GIT)
                .map(Path::to_path_buf)
                .collect()
        }
    }
}

/// The `.typ` files of a directory, by name.
fn typst_files(directory: &Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(directory) else {
        return Vec::new();
    };
    let mut files: Vec<PathBuf> = entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|extension| extension == "typ"))
        .filter(|path| path.is_file())
        .take(FILES_PER_DIRECTORY)
        .collect();
    files.sort();
    files
}

/// The main file of the document `file` belongs to; see the module.
fn find_main(file: &Path, graph: &mut Graph) -> PathBuf {
    let directories = search_directories(file);
    let mut leading = Vec::new();
    for directory in &directories {
        for candidate in typst_files(directory) {
            let Ok(candidate) = canonical(&candidate) else {
                continue;
            };
            if candidate != file && graph.reaches(&candidate, file) {
                leading.push(candidate);
            }
        }
    }
    // The documents themselves rather than the parts in between: a chapter
    // that imports this file is itself included by the thesis.
    let mut tops = Vec::new();
    for candidate in &leading {
        let used = leading
            .iter()
            .any(|other| other != candidate && graph.reaches(other, candidate));
        if !used {
            tops.push(candidate.clone());
        }
    }
    let choices = if tops.is_empty() { leading } else { tops };
    // A `main.typ`, or else the biggest document: the thesis rather than a
    // plan that shares its macros.
    let sized: Vec<(PathBuf, usize)> = choices
        .into_iter()
        .map(|candidate| {
            let size = graph.used_by(&candidate).len();
            (candidate, size)
        })
        .collect();
    sized
        .into_iter()
        .min_by_key(|(candidate, size)| {
            (
                file_name(candidate) != MAIN_NAME,
                std::cmp::Reverse(*size),
                candidate.components().count(),
                candidate.clone(),
            )
        })
        .map(|(candidate, _)| candidate)
        .or_else(|| {
            directories
                .iter()
                .map(|directory| directory.join(MAIN_NAME))
                .find(|candidate| candidate.is_file())
                .and_then(|candidate| canonical(&candidate).ok())
        })
        .unwrap_or_else(|| file.to_path_buf())
}

/// Which files include or import which, as their text says. Paths built at
/// run time are not seen.
#[derive(Default)]
struct Graph {
    uses: HashMap<PathBuf, Vec<PathBuf>>,
}

impl Graph {
    /// The files `file` includes or imports, read once.
    fn uses(&mut self, file: &Path) -> &[PathBuf] {
        if !self.uses.contains_key(file) {
            let uses = if self.uses.len() < FILES_READ {
                read_uses(file)
            } else {
                Vec::new()
            };
            self.uses.insert(file.to_path_buf(), uses);
        }
        &self.uses[file]
    }

    /// The files `from` uses, through any number of others, itself first.
    fn used_by(&mut self, from: &Path) -> Vec<PathBuf> {
        let mut seen = HashSet::from([from.to_path_buf()]);
        let mut order = vec![from.to_path_buf()];
        let mut queue = VecDeque::from([from.to_path_buf()]);
        while let Some(file) = queue.pop_front() {
            for next in self.uses(&file).to_vec() {
                if seen.insert(next.clone()) {
                    order.push(next.clone());
                    queue.push_back(next);
                }
            }
        }
        order
    }

    fn reaches(&mut self, from: &Path, to: &Path) -> bool {
        self.used_by(from).iter().skip(1).any(|file| file == to)
    }

    /// The directory holding `main` and every file it uses, unless that is
    /// the home directory, one above it or the top of the file system: then
    /// the main file's own.
    fn root_of(&mut self, main: &Path) -> PathBuf {
        let own = parent(main).to_path_buf();
        let mut root = own.clone();
        for file in self.used_by(main) {
            while !file.starts_with(&root) {
                match root.parent() {
                    Some(above) => root = above.to_path_buf(),
                    None => break,
                }
            }
        }
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let too_high = root.parent().is_none() || home.is_some_and(|home| home.starts_with(&root));
        if too_high { own } else { root }
    }
}

/// The project files a Typst file includes or imports with a plain string:
/// relative to its directory, or for `/...`, to the nearest directory above
/// that has it. Packages are left out.
fn read_uses(file: &Path) -> Vec<PathBuf> {
    fn walk(node: &SyntaxNode, out: &mut Vec<String>) {
        let source = node
            .cast::<ast::ModuleInclude>()
            .map(|include| include.source())
            .or_else(|| {
                node.cast::<ast::ModuleImport>()
                    .map(|import| import.source())
            });
        if let Some(ast::Expr::Str(path)) = source {
            out.push(path.get().to_string());
        }
        for child in node.children() {
            walk(child, out);
        }
    }
    let Ok(text) = std::fs::read_to_string(file) else {
        return Vec::new();
    };
    let mut paths = Vec::new();
    walk(&typst::syntax::parse(&text), &mut paths);
    let directory = parent(file);
    paths
        .into_iter()
        .filter(|path| !path.starts_with('@'))
        .filter_map(|path| match path.strip_prefix('/') {
            Some(inside) => directory
                .ancestors()
                .map(|above| above.join(inside))
                .find(|candidate| candidate.is_file()),
            None => Some(directory.join(path)),
        })
        .filter_map(|path| std::fs::canonicalize(path).ok())
        .filter(|path| path.is_file())
        .collect()
}

pub fn file_name(path: &Path) -> String {
    path.file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| path.display().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let directory =
            std::env::temp_dir().join(format!("typster-project-{name}-{}", std::process::id()));
        std::fs::remove_dir_all(&directory).ok();
        std::fs::create_dir_all(&directory).unwrap();
        canonical(&directory).unwrap()
    }

    fn write(root: &Path, files: &[(&str, &str)]) {
        for (path, text) in files {
            let path = root.join(path);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        }
    }

    #[test]
    fn a_chapter_belongs_to_the_main_file_above_it() {
        let root = scratch("chapter");
        std::fs::create_dir_all(root.join(".git")).unwrap();
        write(
            &root,
            &[("thesis/main.typ", ""), ("thesis/chapters/intro.typ", "")],
        );
        let project = Project::locate(&root.join("thesis/chapters/intro.typ"), None, None).unwrap();
        assert_eq!(project.root, root);
        assert_eq!(project.main, root.join("thesis/main.typ"));
        assert_eq!(project.pdf_path(), root.join("thesis/main.pdf"));
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_lone_file_is_its_own_main_file() {
        let root = scratch("lone");
        write(&root, &[("notes.typ", "")]);
        let project = Project::locate(&root.join("notes.typ"), None, None).unwrap();
        assert_eq!(project.main, root.join("notes.typ"));
        assert_eq!(project.root, root);
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_chapter_belongs_to_the_file_that_includes_it_whatever_its_name() {
        let root = scratch("include");
        write(
            &root,
            &[
                (
                    "these/thesis.typ",
                    "#import \"macros.typ\": *\n#include \"chapters/ch1.typ\"\n",
                ),
                ("these/outline.typ", "#import \"macros.typ\": *\nUn plan.\n"),
                ("these/macros.typ", "#let x = 1\n"),
                (
                    "these/chapters/ch1.typ",
                    "#import \"../macros.typ\": *\n#import \"common.typ\"\n",
                ),
                ("these/chapters/ch2.typ", "#import \"common.typ\"\n"),
                ("these/chapters/common.typ", ""),
            ],
        );
        let these = root.join("these");
        for file in ["chapters/ch1.typ", "chapters/common.typ", "macros.typ"] {
            let project = Project::locate(&these.join(file), None, None).unwrap();
            assert_eq!(project.main, these.join("thesis.typ"), "{file}");
            assert_eq!(project.root, these, "{file}");
        }
        // A file no document uses is its own.
        let project = Project::locate(&these.join("outline.typ"), None, None).unwrap();
        assert_eq!(project.main, these.join("outline.typ"));
        std::fs::remove_dir_all(root).ok();
    }

    #[test]
    fn a_lone_chapter_takes_as_root_the_directory_of_what_it_imports() {
        let root = scratch("lone-chapter");
        write(
            &root,
            &[
                ("these/macros.typ", ""),
                ("these/chapters/ch1.typ", "#import \"../macros.typ\": *\n"),
            ],
        );
        let file = root.join("these/chapters/ch1.typ");
        let project = Project::locate(&file, None, None).unwrap();
        assert_eq!(project.main, file);
        assert_eq!(project.root, root.join("these"));
        std::fs::remove_dir_all(root).ok();
    }
}
