//! The tinymist relay.
//!
//! Zed's Typst extension starts `tinymist lsp`, and the `tinymist` it finds
//! on the PATH is a wrapper around `typster relay`. The relay starts the
//! real tinymist and passes every byte through unchanged, both ways: Zed and
//! tinymist do not know it is there. On the side, it reads the texts Zed
//! sends (`didOpen`, `didChange`, `didClose`) and hands them to the typster
//! viewers, which compile what is being typed rather than what was saved.
//!
//! Nothing on the path between Zed and tinymist waits for the viewers:
//! messages are copied to another thread, which keeps the texts up to date
//! and gives each viewer the newest text of each file, skipping the ones it
//! had no time for.

use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context as _, Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::ipc;

/// What a relay tells the viewers, one JSON object per line.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Update {
    /// The editor's text of a file, `sent` when it was typed, in
    /// milliseconds since the Unix epoch. Where it changed is for the viewer
    /// to find, from the text before: the relay lives as long as Zed, a
    /// viewer is started again at will.
    Text {
        path: PathBuf,
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sent: Option<f64>,
    },
    /// The editor closed the file: what is on disk counts again.
    Closed { path: PathBuf },
    /// The editor saved the file. For the relay only: it opens the window
    /// of the document if it is not open.
    Saved { path: PathBuf },
}

impl Update {
    pub fn path(&self) -> &Path {
        match self {
            Update::Text { path, .. } | Update::Closed { path } | Update::Saved { path } => path,
        }
    }
}

/// Runs as `tinymist`: relays a language server session, or hands any
/// other use over to the real tinymist.
pub fn run(args: Vec<OsString>) -> Result<ExitCode> {
    let real = real_tinymist()?;
    if args.first().is_none_or(|first| first != "lsp") {
        let error = Command::new(&real).args(&args).exec();
        return Err(anyhow!("cannot start {}: {error}", real.display()));
    }
    let mut child = Command::new(&real)
        .args(&args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .with_context(|| format!("cannot start {}", real.display()))?;
    let hub = Hub::start();
    let encoding = Arc::new(Mutex::new(Encoding::Utf16));
    let (taps, tapped) = mpsc::channel::<Vec<u8>>();

    let mut to_server = child.stdin.take().context("no stdin for tinymist")?;
    std::thread::Builder::new()
        .name("relay-in".into())
        .spawn(move || {
            let mut from_editor = BufReader::with_capacity(1 << 16, io::stdin().lock());
            forward(&mut from_editor, &mut to_server, |body| {
                taps.send(body.to_vec()).ok();
            });
            // Dropping the pipe tells tinymist the session is over.
        })?;

    let from_server = child.stdout.take().context("no stdout for tinymist")?;
    let negotiated = encoding.clone();
    std::thread::Builder::new()
        .name("relay-out".into())
        .spawn(move || {
            let mut from_server = BufReader::with_capacity(1 << 16, from_server);
            let mut to_editor = io::stdout().lock();
            let mut known = false;
            forward(&mut from_server, &mut to_editor, |body| {
                if !known && let Some(found) = position_encoding(body) {
                    *negotiated.lock().unwrap() = found;
                    known = true;
                }
            });
        })?;

    let tap_hub = hub.clone();
    let mut opener = Opener::from_env();
    std::thread::Builder::new()
        .name("relay-tap".into())
        .spawn(move || {
            let mut documents = Documents::default();
            for body in tapped {
                let encoding = *encoding.lock().unwrap();
                for update in documents.take(&body, encoding) {
                    opener.saw(&update);
                    if !matches!(update, Update::Saved { .. }) {
                        tap_hub.publish(update);
                    }
                }
            }
        })?;

    let status = child.wait()?;
    hub.close();
    Ok(ExitCode::from(
        status.code().unwrap_or(1).clamp(0, 255) as u8
    ))
}

/// Opens the window of a document when Zed first opens one of its files, as
/// at startup with Typst files in the tabs, once per document and session: a
/// window closed with `q` stays closed until Zed starts again, or until one
/// of the files is saved (ctrl-s), which opens it whenever it is not open.
/// Opening files opens nothing with `TYPSTER_AUTO_OPEN=0`; saving still does.
#[derive(Default)]
struct Opener {
    /// Whether opening a file opens the window.
    on_open: bool,
    /// The files Zed opened.
    seen: HashSet<PathBuf>,
    /// The main files whose window was opened, or found open.
    documents: Arc<Mutex<HashSet<PathBuf>>>,
}

impl Opener {
    fn from_env() -> Self {
        let off = std::env::var_os("TYPSTER_AUTO_OPEN").is_some_and(|value| value == "0");
        Opener {
            on_open: !off,
            ..Opener::default()
        }
    }

    fn saw(&mut self, update: &Update) {
        let (path, saved) = match update {
            Update::Text { path, .. } if self.on_open => (path, false),
            Update::Saved { path } => (path, true),
            _ => return,
        };
        if !wants_window(path) || (!saved && !self.seen.insert(path.clone())) {
            return;
        }
        let path = path.clone();
        let documents = self.documents.clone();
        // Finding the document reads files: not on the way of the edits.
        std::thread::spawn(move || {
            let Ok(path) = crate::project::canonical(&path) else {
                return;
            };
            let Ok(project) = crate::project::Project::locate(&path, None, None) else {
                return;
            };
            let first = documents.lock().unwrap().insert(project.main.clone());
            if !first && !saved {
                return;
            }
            match crate::open_quietly(&path, &project) {
                Ok(true) => log::info!("opened the window of {}", project.main.display()),
                Ok(false) => {}
                Err(error) => log::warn!("cannot open a window: {error:#}"),
            }
        });
    }
}

/// Whether a file Zed opens deserves a window: a Typst file of the user's,
/// not one of a package looked into.
fn wants_window(path: &Path) -> bool {
    path.extension().is_some_and(|extension| extension == "typ")
        && !path.starts_with("/nix/store")
        && !path.to_string_lossy().contains("/typst/packages/")
}

/// The tinymist the relay stands for: `TYPSTER_TINYMIST`, or else the first
/// `tinymist` on the PATH that is not this program.
fn real_tinymist() -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("TYPSTER_TINYMIST") {
        return Ok(PathBuf::from(path));
    }
    let me = std::env::current_exe().and_then(std::fs::canonicalize).ok();
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .map(|directory| directory.join("tinymist"))
        .filter(|candidate| candidate.is_file())
        .find(|candidate| std::fs::canonicalize(candidate).ok() != me)
        .ok_or_else(|| anyhow!("no tinymist found: set TYPSTER_TINYMIST"))
}

/// Copies language server messages from `reader` to `writer` as they are,
/// handing the body of each to `tap` once it is written. Anything that does
/// not look like a message is copied through untouched.
fn forward(reader: &mut impl BufRead, writer: &mut impl Write, mut tap: impl FnMut(&[u8])) {
    loop {
        let mut raw = Vec::new();
        let mut length = None;
        // The header, line by line, up to the empty line.
        loop {
            let start = raw.len();
            match reader.read_until(b'\n', &mut raw) {
                Ok(0) => {
                    writer.write_all(&raw).ok();
                    writer.flush().ok();
                    return;
                }
                Ok(_) => {}
                Err(_) => return,
            }
            let line = &raw[start..];
            if line == b"\r\n" || line == b"\n" {
                break;
            }
            if let Some(value) = header_value(line, "content-length") {
                length = value.trim().parse::<usize>().ok();
            }
        }
        let Some(length) = length else {
            // Not a message after all: give up looking and just copy.
            writer.write_all(&raw).ok();
            io::copy(reader, writer).ok();
            return;
        };
        let header = raw.len();
        raw.resize(header + length, 0);
        if reader.read_exact(&mut raw[header..]).is_err() {
            writer.write_all(&raw).ok();
            return;
        }
        if writer
            .write_all(&raw)
            .and_then(|()| writer.flush())
            .is_err()
        {
            return;
        }
        tap(&raw[header..]);
    }
}

fn header_value<'a>(line: &'a [u8], name: &str) -> Option<&'a str> {
    let line = std::str::from_utf8(line).ok()?;
    let (key, value) = line.split_once(':')?;
    key.trim().eq_ignore_ascii_case(name).then_some(value)
}

/// How positions count characters in a line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Encoding {
    Utf8,
    Utf16,
    Utf32,
}

/// The position encoding a server chose, from its `initialize` answer.
fn position_encoding(body: &[u8]) -> Option<Encoding> {
    // Most messages are not that one: skip parsing them.
    if !body.windows(16).any(|window| window == b"positionEncoding") {
        return None;
    }
    let message: Value = serde_json::from_slice(body).ok()?;
    match message
        .pointer("/result/capabilities/positionEncoding")?
        .as_str()?
    {
        "utf-8" => Some(Encoding::Utf8),
        "utf-32" => Some(Encoding::Utf32),
        _ => Some(Encoding::Utf16),
    }
}

/// The documents the editor has open, as it has them.
#[derive(Default)]
struct Documents {
    texts: HashMap<String, (PathBuf, String)>,
}

impl Documents {
    /// Takes a message from the editor in, and returns what the viewers
    /// should know of it.
    fn take(&mut self, body: &[u8], encoding: Encoding) -> Vec<Update> {
        // Only notifications about documents matter, and they say so early.
        let head = &body[..body.len().min(256)];
        if !head.windows(16).any(|window| window == b"textDocument/did") {
            return Vec::new();
        }
        let Ok(message) = serde_json::from_slice::<Value>(body) else {
            return Vec::new();
        };
        let params = &message["params"];
        let Some(uri) = params["textDocument"]["uri"].as_str() else {
            return Vec::new();
        };
        let Some(path) = path_of_uri(uri) else {
            return Vec::new();
        };
        let sent = Some(now_millis());
        match message["method"].as_str() {
            Some("textDocument/didOpen") => {
                let text = params["textDocument"]["text"]
                    .as_str()
                    .unwrap_or_default()
                    .to_string();
                self.texts
                    .insert(uri.to_string(), (path.clone(), text.clone()));
                vec![Update::Text { path, text, sent }]
            }
            Some("textDocument/didChange") => {
                let Some((_, text)) = self.texts.get_mut(uri) else {
                    return Vec::new();
                };
                let changes = params["contentChanges"].as_array().into_iter().flatten();
                for change in changes {
                    let new = change["text"].as_str().unwrap_or_default();
                    match change.get("range") {
                        Some(range) => {
                            let start = offset(text, &range["start"], encoding);
                            let end = offset(text, &range["end"], encoding).max(start);
                            text.replace_range(start..end, new);
                        }
                        None => *text = new.to_string(),
                    }
                }
                vec![Update::Text {
                    path,
                    text: text.clone(),
                    sent,
                }]
            }
            Some("textDocument/didClose") => {
                self.texts.remove(uri);
                vec![Update::Closed { path }]
            }
            Some("textDocument/didSave") => vec![Update::Saved { path }],
            _ => Vec::new(),
        }
    }
}

/// The byte offset of a language server position in `text`.
fn offset(text: &str, position: &Value, encoding: Encoding) -> usize {
    let line = position["line"].as_u64().unwrap_or(0) as usize;
    let character = position["character"].as_u64().unwrap_or(0) as usize;
    let mut start = 0;
    for _ in 0..line {
        match text[start..].find('\n') {
            Some(newline) => start += newline + 1,
            None => return text.len(),
        }
    }
    let rest = &text[start..];
    let end = rest.find('\n').unwrap_or(rest.len());
    let mut units = 0;
    for (at, ch) in rest[..end].char_indices() {
        if units >= character {
            return start + at;
        }
        units += match encoding {
            Encoding::Utf8 => ch.len_utf8(),
            Encoding::Utf16 => ch.len_utf16(),
            Encoding::Utf32 => 1,
        };
    }
    start + end
}

/// The path of a `file://` URI.
pub fn path_of_uri(uri: &str) -> Option<PathBuf> {
    let encoded = uri.strip_prefix("file://")?;
    let mut bytes = Vec::with_capacity(encoded.len());
    let mut chars = encoded.bytes();
    while let Some(byte) = chars.next() {
        if byte == b'%' {
            let high = chars.next()?;
            let low = chars.next()?;
            let hex = [high, low];
            let value = u8::from_str_radix(std::str::from_utf8(&hex).ok()?, 16).ok()?;
            bytes.push(value);
        } else {
            bytes.push(byte);
        }
    }
    Some(PathBuf::from(String::from_utf8(bytes).ok()?))
}

pub fn now_millis() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs_f64() * 1000.0)
        .unwrap_or(0.0)
}

/// The viewers listening, and the texts they should all have.
#[derive(Clone)]
struct Hub {
    state: Arc<Mutex<HubState>>,
}

#[derive(Default)]
struct HubState {
    /// The newest text of each open file.
    texts: HashMap<PathBuf, Update>,
    viewers: Vec<Arc<Viewer>>,
    socket: Option<PathBuf>,
}

/// What a viewer has yet to be sent, newest per file.
#[derive(Default)]
struct Viewer {
    pending: Mutex<Vec<Update>>,
    ready: Condvar,
    gone: AtomicBool,
}

impl Viewer {
    fn queue(&self, update: Update) {
        let mut pending = self.pending.lock().unwrap();
        pending.retain(|other| other.path() != update.path());
        pending.push(update);
        self.ready.notify_one();
    }
}

impl Hub {
    /// Listens for viewers. Without a socket, the relay still relays.
    fn start() -> Self {
        let hub = Hub {
            state: Arc::default(),
        };
        let socket = ipc::runtime_directory().join(format!("relay-{}.sock", std::process::id()));
        let listener = std::fs::create_dir_all(ipc::runtime_directory()).and_then(|()| {
            std::fs::remove_file(&socket).ok();
            UnixListener::bind(&socket)
        });
        match listener {
            Ok(listener) => {
                hub.state.lock().unwrap().socket = Some(socket);
                let accepting = hub.clone();
                std::thread::Builder::new()
                    .name("relay-hub".into())
                    .spawn(move || {
                        for stream in listener.incoming().flatten() {
                            accepting.welcome(stream);
                        }
                    })
                    .ok();
            }
            Err(error) => log::warn!("not sharing texts with viewers: {error}"),
        }
        hub
    }

    /// A viewer connected: it gets every open text, then the changes.
    fn welcome(&self, stream: UnixStream) {
        let viewer = Arc::new(Viewer::default());
        {
            let mut state = self.state.lock().unwrap();
            for update in state.texts.values() {
                viewer.queue(update.clone());
            }
            state.viewers.push(viewer.clone());
        }
        let hub = self.clone();
        std::thread::Builder::new()
            .name("relay-viewer".into())
            .spawn(move || {
                let mut stream = stream;
                loop {
                    let updates = {
                        let mut pending = viewer.pending.lock().unwrap();
                        while pending.is_empty() && !viewer.gone.load(Ordering::SeqCst) {
                            pending = viewer.ready.wait(pending).unwrap();
                        }
                        std::mem::take(&mut *pending)
                    };
                    if viewer.gone.load(Ordering::SeqCst) {
                        break;
                    }
                    let mut lines = Vec::new();
                    for update in &updates {
                        if serde_json::to_writer(&mut lines, update).is_ok() {
                            lines.push(b'\n');
                        }
                    }
                    if stream.write_all(&lines).is_err() {
                        break;
                    }
                }
                viewer.gone.store(true, Ordering::SeqCst);
                hub.state
                    .lock()
                    .unwrap()
                    .viewers
                    .retain(|other| !Arc::ptr_eq(other, &viewer));
            })
            .ok();
    }

    fn publish(&self, update: Update) {
        let mut state = self.state.lock().unwrap();
        match &update {
            Update::Text { path, .. } => {
                state.texts.insert(path.clone(), update.clone());
            }
            Update::Closed { path } => {
                state.texts.remove(path);
            }
            Update::Saved { .. } => return,
        }
        for viewer in &state.viewers {
            viewer.queue(update.clone());
        }
    }

    fn close(&self) {
        let mut state = self.state.lock().unwrap();
        if let Some(socket) = state.socket.take() {
            std::fs::remove_file(socket).ok();
        }
        for viewer in &state.viewers {
            viewer.gone.store(true, Ordering::SeqCst);
            viewer.ready.notify_one();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn frame(value: &Value) -> Vec<u8> {
        let body = serde_json::to_vec(value).unwrap();
        let mut message = format!("Content-Length: {}\r\n\r\n", body.len()).into_bytes();
        message.extend(body);
        message
    }

    #[test]
    fn messages_pass_through_byte_for_byte() {
        let mut input = frame(&json!({"jsonrpc": "2.0", "method": "initialized"}));
        // Headers as some clients write them.
        input.extend(b"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\ncontent-length: 2\r\n\r\n{}");
        let mut output = Vec::new();
        let mut bodies = Vec::new();
        forward(&mut &input[..], &mut output, |body| {
            bodies.push(body.to_vec())
        });
        assert_eq!(output, input);
        assert_eq!(bodies.len(), 2);
        assert_eq!(bodies[1], b"{}");
    }

    #[test]
    fn a_stream_that_is_not_messages_is_copied_as_is() {
        let input = b"garbage without headers\r\n\r\nmore".to_vec();
        let mut output = Vec::new();
        forward(&mut &input[..], &mut output, |_| panic!("not a message"));
        assert_eq!(output, input);
    }

    #[test]
    fn edits_are_applied_in_utf16_positions() {
        let mut documents = Documents::default();
        let uri = "file:///tmp/th%C3%A8se/main.typ";
        let open = json!({"method": "textDocument/didOpen", "params": {"textDocument": {
            "uri": uri, "languageId": "typst", "version": 1, "text": "= Thèse\n😀 abc\n"}}});
        let updates = documents.take(&serde_json::to_vec(&open).unwrap(), Encoding::Utf16);
        assert_eq!(updates[0].path(), Path::new("/tmp/thèse/main.typ"));
        // Two edits in one notification, as with several cursors: after the
        // emoji (two UTF-16 units), then at the start.
        let change = json!({"method": "textDocument/didChange", "params": {
        "textDocument": {"uri": uri, "version": 2},
        "contentChanges": [
            {"range": {"start": {"line": 1, "character": 3}, "end": {"line": 1, "character": 6}}, "text": "xyz!"},
            {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}, "text": "=="}
        ]}});
        let updates = documents.take(&serde_json::to_vec(&change).unwrap(), Encoding::Utf16);
        let Update::Text { text, .. } = &updates[0] else {
            panic!("expected a text");
        };
        assert_eq!(text, "== Thèse\n😀 xyz!\n");
        // A whole new text.
        let change = json!({"method": "textDocument/didChange", "params": {
        "textDocument": {"uri": uri, "version": 3},
        "contentChanges": [{"text": "= Autre\n"}]}});
        let updates = documents.take(&serde_json::to_vec(&change).unwrap(), Encoding::Utf16);
        let Update::Text { text, .. } = &updates[0] else {
            panic!("expected a text");
        };
        assert_eq!(text, "= Autre\n");
        let close =
            json!({"method": "textDocument/didClose", "params": {"textDocument": {"uri": uri}}});
        let save =
            json!({"method": "textDocument/didSave", "params": {"textDocument": {"uri": uri}}});
        let updates = documents.take(&serde_json::to_vec(&save).unwrap(), Encoding::Utf16);
        assert!(matches!(updates[0], Update::Saved { .. }));
        let updates = documents.take(&serde_json::to_vec(&close).unwrap(), Encoding::Utf16);
        assert!(matches!(updates[0], Update::Closed { .. }));
    }

    #[test]
    fn the_encoding_comes_from_the_initialize_answer() {
        let answer = json!({"id": 0, "result": {"capabilities": {"positionEncoding": "utf-8"}}});
        assert_eq!(
            position_encoding(&serde_json::to_vec(&answer).unwrap()),
            Some(Encoding::Utf8)
        );
        assert_eq!(position_encoding(b"{\"id\":1,\"result\":null}"), None);
    }

    #[test]
    fn viewers_get_the_newest_text_of_each_file() {
        let viewer = Viewer::default();
        let text = |path: &str, text: &str| Update::Text {
            path: path.into(),
            text: text.into(),
            sent: None,
        };
        viewer.queue(text("/a.typ", "1"));
        viewer.queue(text("/b.typ", "1"));
        viewer.queue(text("/a.typ", "2"));
        let pending = viewer.pending.lock().unwrap();
        assert_eq!(pending.len(), 2);
        assert_eq!(pending[1], text("/a.typ", "2"));
    }
}
