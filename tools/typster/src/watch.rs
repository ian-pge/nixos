//! Notices files changing on disk: the project's sources, for documents
//! edited outside Zed or saved, and the notes file, which the agent changes.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use anyhow::Result;
use futures::channel::mpsc::{UnboundedReceiver, unbounded};
use notify::{EventKind, RecommendedWatcher, RecursiveMode, Watcher};

/// Directories whose changes never matter to a document.
const SKIPPED: [&str; 5] = [".git", ".typster", "target", "node_modules", ".jj"];

/// Watches everything below `root`. The receiver gets the paths that were
/// created, written, renamed or removed, except in [`SKIPPED`] directories
/// and those `ignored`.
pub fn watch_tree(
    root: &Path,
    ignored: Vec<PathBuf>,
) -> Result<(RecommendedWatcher, UnboundedReceiver<Vec<PathBuf>>)> {
    let (sender, receiver) = unbounded();
    let base = root.to_path_buf();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        let Ok(event) = event else { return };
        if !matches!(
            event.kind,
            EventKind::Create(_) | EventKind::Modify(_) | EventKind::Remove(_)
        ) {
            return;
        }
        let paths: Vec<PathBuf> = event
            .paths
            .into_iter()
            .filter(|path| !ignored.contains(path))
            .filter(|path| {
                let inside = path.strip_prefix(&base).unwrap_or(path);
                !inside
                    .components()
                    .any(|part| SKIPPED.iter().any(|skipped| part.as_os_str() == *skipped))
            })
            .filter(|path| {
                // Editors' and typster's own temporary files.
                path.file_name()
                    .and_then(|name| name.to_str())
                    .is_none_or(|name| !name.ends_with('~') && !name.ends_with(".typster"))
            })
            .collect();
        if !paths.is_empty() {
            sender.unbounded_send(paths).ok();
        }
    })?;
    watcher.watch(root, RecursiveMode::Recursive)?;
    Ok((watcher, receiver))
}

/// Watches the files of `names` in `directory`. The receiver gets a message
/// whenever one of them is created, written or renamed into place.
pub fn watch(
    directory: &Path,
    names: Vec<OsString>,
) -> Result<(RecommendedWatcher, UnboundedReceiver<()>)> {
    let (sender, receiver) = unbounded();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        let Ok(event) = event else { return };
        let relevant_kind = matches!(event.kind, EventKind::Create(_) | EventKind::Modify(_));
        let concerns_files = event.paths.iter().any(|changed| {
            changed
                .file_name()
                .is_some_and(|name| names.iter().any(|wanted| wanted == name))
        });
        if relevant_kind && concerns_files {
            sender.unbounded_send(()).ok();
        }
    })?;
    let directory = if directory.as_os_str().is_empty() {
        Path::new(".")
    } else {
        directory
    };
    watcher.watch(directory, RecursiveMode::NonRecursive)?;
    Ok((watcher, receiver))
}
