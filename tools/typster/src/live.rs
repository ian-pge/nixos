//! The viewer's side of the relays: every relay running (one per Zed
//! window with a Typst file open) is found and listened to, and the texts it
//! gives for files of the project go to the compiler.

use std::collections::HashSet;
use std::io::{BufRead, BufReader};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use notify::{EventKind, RecommendedWatcher, RecursiveMode, Watcher};

use crate::compiler::Command;
use crate::ipc;
use crate::relay::{self, Update};

/// Listens to the relays. Dropping it stops looking for new ones.
pub struct Live {
    _watcher: Option<RecommendedWatcher>,
    /// How many relays are connected.
    pub connected: Arc<AtomicUsize>,
}

#[derive(Clone)]
struct Shared {
    root: PathBuf,
    commands: Sender<Command>,
    connected: Arc<AtomicUsize>,
    /// The sockets listened to.
    sockets: Arc<Mutex<HashSet<PathBuf>>>,
    next_id: Arc<AtomicU64>,
}

impl Live {
    pub fn start(root: PathBuf, commands: Sender<Command>) -> Self {
        let connected = Arc::new(AtomicUsize::new(0));
        let shared = Shared {
            root,
            commands,
            connected: connected.clone(),
            sockets: Arc::default(),
            next_id: Arc::new(AtomicU64::new(1)),
        };
        let directory = ipc::runtime_directory();
        std::fs::create_dir_all(&directory).ok();
        let watching = shared.clone();
        let watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            let Ok(event) = event else { return };
            if matches!(event.kind, EventKind::Create(_)) {
                for path in event.paths {
                    if is_relay(&path) {
                        watching.connect(path);
                    }
                }
            }
        })
        .and_then(|mut watcher| {
            watcher.watch(&directory, RecursiveMode::NonRecursive)?;
            Ok(watcher)
        });
        let watcher = match watcher {
            Ok(watcher) => Some(watcher),
            Err(error) => {
                log::warn!("not watching for relays: {error}");
                None
            }
        };
        if let Ok(entries) = std::fs::read_dir(&directory) {
            for path in entries.flatten().map(|entry| entry.path()) {
                if is_relay(&path) {
                    shared.connect(path);
                }
            }
        }
        Self {
            _watcher: watcher,
            connected,
        }
    }
}

fn is_relay(path: &Path) -> bool {
    path.file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| name.starts_with("relay-") && name.ends_with(".sock"))
}

impl Shared {
    fn connect(&self, socket: PathBuf) {
        if !self.sockets.lock().unwrap().insert(socket.clone()) {
            return;
        }
        let shared = self.clone();
        std::thread::Builder::new()
            .name("typster-live".into())
            .spawn(move || {
                // A relay that just bound its socket may not listen yet.
                let mut stream = None;
                for _ in 0..20 {
                    match UnixStream::connect(&socket) {
                        Ok(connected) => {
                            stream = Some(connected);
                            break;
                        }
                        Err(error) if error.kind() == std::io::ErrorKind::ConnectionRefused => {
                            // Left behind by a relay that died.
                            std::fs::remove_file(&socket).ok();
                            break;
                        }
                        Err(_) => std::thread::sleep(Duration::from_millis(25)),
                    }
                }
                if let Some(stream) = stream {
                    shared.listen(stream, &socket);
                }
                shared.sockets.lock().unwrap().remove(&socket);
            })
            .ok();
    }

    fn listen(&self, stream: UnixStream, socket: &Path) {
        let relay = self.next_id.fetch_add(1, Ordering::SeqCst);
        self.connected.fetch_add(1, Ordering::SeqCst);
        log::debug!("listening to {}", socket.display());
        for line in BufReader::new(stream).lines() {
            let Ok(line) = line else { break };
            let Ok(update) = serde_json::from_str::<Update>(&line) else {
                continue;
            };
            let path =
                std::fs::canonicalize(update.path()).unwrap_or_else(|_| update.path().into());
            if !path.starts_with(&self.root) {
                continue;
            }
            let command = match update {
                // What an older relay may add, where the edit is, is
                // found again from the texts.
                Update::Text { text, sent, .. } => Command::Text {
                    relay,
                    path,
                    text: Some(text),
                    sent: sent.map(instant_of),
                },
                Update::Closed { .. } => Command::Text {
                    relay,
                    path,
                    text: None,
                    sent: None,
                },
                // For the relay only.
                Update::Saved { .. } => continue,
            };
            if self.commands.send(command).is_err() {
                break;
            }
        }
        self.connected.fetch_sub(1, Ordering::SeqCst);
        self.commands.send(Command::RelayGone(relay)).ok();
        log::debug!("{} is gone", socket.display());
    }
}

/// The moment a relay's timestamp stands for.
fn instant_of(sent: f64) -> Instant {
    let ago = (relay::now_millis() - sent).max(0.0);
    Instant::now()
        .checked_sub(Duration::from_secs_f64(ago / 1000.0))
        .unwrap_or_else(Instant::now)
}
