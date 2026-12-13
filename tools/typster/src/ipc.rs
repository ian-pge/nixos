//! Talking to the viewer of a document.
//!
//! Each viewer listens on a Unix socket named after its main file, under
//! `$XDG_RUNTIME_DIR/typster/`. Commands are one JSON object per line and get
//! one JSON reply. That is how `typster show`, run from Zed, reaches the
//! window that is already open instead of opening another, and how
//! `typster mcp` asks what is in view.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::Duration;

use anyhow::{Context as _, Result, anyhow};
use futures::channel::mpsc::UnboundedSender;
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "snake_case")]
pub enum Request {
    /// Is a viewer there?
    Ping,
    /// Raise the window.
    Focus,
    /// Show where a place of a source file is. Line and column count from
    /// 1; the column counts bytes when `bytes`, as Zed's task variables do,
    /// and characters otherwise.
    Show {
        path: PathBuf,
        line: usize,
        column: usize,
        #[serde(default)]
        bytes: bool,
    },
    /// Highlight a passage of a source file, a byte range of its text on
    /// disk, until the user presses Escape, and show it. Its text and the
    /// text around it find it again if the window's text differs, as while
    /// Zed has edits not yet saved. `color` is `#rrggbb`, or empty for
    /// yellow; `add` keeps what is highlighted already.
    Highlight {
        path: PathBuf,
        start: usize,
        end: usize,
        source: String,
        #[serde(default)]
        before: String,
        #[serde(default)]
        after: String,
        #[serde(default)]
        color: String,
        #[serde(default)]
        add: bool,
    },
    /// Is this file part of the document?
    Includes { path: PathBuf },
    /// What is in view.
    View,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Response {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<serde_json::Value>,
}

impl Response {
    pub fn ok() -> Self {
        Self {
            ok: true,
            error: None,
            data: None,
        }
    }

    pub fn with(data: serde_json::Value) -> Self {
        Self {
            data: Some(data),
            ..Self::ok()
        }
    }

    pub fn error(message: impl Into<String>) -> Self {
        Self {
            ok: false,
            error: Some(message.into()),
            data: None,
        }
    }
}

/// A request waiting for the viewer, with the way back to the client.
pub struct Incoming {
    pub request: Request,
    pub reply: mpsc::Sender<Response>,
}

/// Where typster keeps its sockets. Without `XDG_RUNTIME_DIR`, as in the MCP
/// servers Codex starts with a bare environment, the user's runtime directory
/// is still the one systemd made, so that every typster finds the windows.
pub fn runtime_directory() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .or_else(|| {
            let uid = std::fs::metadata("/proc/self").ok()?.uid();
            let directory = PathBuf::from(format!("/run/user/{uid}"));
            directory.is_dir().then_some(directory)
        })
        .unwrap_or_else(std::env::temp_dir)
        .join("typster")
}

/// The socket of the viewer for the document with main file `main`, which
/// must be canonical: every way of naming the file has to lead to the same
/// socket.
pub fn socket_path(main: &Path) -> PathBuf {
    // Unix socket paths are limited to about 100 bytes: use a hash of the
    // path. FNV-1a is stable across builds, so an old viewer and a newer
    // client agree on the name.
    let mut hash: u64 = 0xcbf29ce484222325;
    for byte in main.as_os_str().as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    runtime_directory().join(format!("viewer-{hash:016x}.sock"))
}

/// The sockets of the viewers that may be running.
pub fn viewer_sockets() -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(runtime_directory()) else {
        return Vec::new();
    };
    entries
        .filter_map(|entry| entry.ok().map(|entry| entry.path()))
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("viewer-") && name.ends_with(".sock"))
        })
        .collect()
}

/// The socket of the viewer whose document includes the file at `path`:
/// first the viewer of `main`, the main file the file seems to belong to,
/// then any other.
pub fn viewer_for(path: &Path, main: &Path) -> Option<PathBuf> {
    let includes = |socket: &Path| {
        send(
            socket,
            &Request::Includes {
                path: path.to_path_buf(),
            },
        )
        .is_ok_and(|response| response.ok)
    };
    let own = socket_path(main);
    if includes(&own) {
        return Some(own);
    }
    viewer_sockets()
        .into_iter()
        .filter(|socket| *socket != own)
        .find(|socket| includes(socket))
}

/// Sends one request to the viewer listening on `socket`.
pub fn send(socket: &Path, request: &Request) -> Result<Response> {
    let mut stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    let mut line = serde_json::to_string(request)?;
    line.push('\n');
    stream.write_all(line.as_bytes())?;
    let mut reply = String::new();
    BufReader::new(stream).read_line(&mut reply)?;
    serde_json::from_str(&reply).with_context(|| format!("bad reply from the viewer: {reply:?}"))
}

/// The socket of a running viewer. Dropping it removes the socket file,
/// unless another viewer has replaced it since.
pub struct Server {
    socket: PathBuf,
    inode: u64,
}

impl Drop for Server {
    fn drop(&mut self) {
        if std::fs::metadata(&self.socket).is_ok_and(|metadata| metadata.ino() == self.inode) {
            std::fs::remove_file(&self.socket).ok();
        }
    }
}

/// Starts listening on `socket` and hands requests to `requests`. Returns
/// `None` if another viewer already answers there; a socket left behind by a
/// viewer that died is replaced.
pub fn serve(socket: &Path, requests: UnboundedSender<Incoming>) -> Result<Option<Server>> {
    if let Some(directory) = socket.parent() {
        std::fs::create_dir_all(directory)
            .with_context(|| format!("cannot create {}", directory.display()))?;
    }
    let listener = match UnixListener::bind(socket) {
        Ok(listener) => listener,
        Err(error) if error.kind() == std::io::ErrorKind::AddrInUse => {
            if send(socket, &Request::Ping).is_ok() {
                return Ok(None);
            }
            std::fs::remove_file(socket).ok();
            UnixListener::bind(socket)?
        }
        Err(error) => {
            return Err(error).with_context(|| format!("cannot listen on {}", socket.display()));
        }
    };
    let server = Server {
        socket: socket.to_path_buf(),
        inode: std::fs::metadata(socket)?.ino(),
    };

    std::thread::Builder::new()
        .name("typster-ipc".into())
        .spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { continue };
                if let Err(error) = answer(stream, &requests) {
                    log::warn!("ipc: {error:#}");
                }
                if requests.is_closed() {
                    break;
                }
            }
        })?;
    Ok(Some(server))
}

fn answer(stream: UnixStream, requests: &UnboundedSender<Incoming>) -> Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    let response = match serde_json::from_str::<Request>(&line) {
        // Answered here, so a viewer still starting up is already found.
        Ok(Request::Ping) => Response::ok(),
        Ok(request) => {
            let (reply, answer) = mpsc::channel();
            requests
                .unbounded_send(Incoming { request, reply })
                .map_err(|_| anyhow!("the viewer is closing"))?;
            answer
                .recv_timeout(Duration::from_secs(5))
                .unwrap_or_else(|_| Response::error("the viewer did not answer"))
        }
        Err(error) => Response::error(format!("bad request: {error}")),
    };
    let mut text = serde_json::to_string(&response)?;
    text.push('\n');
    (&stream).write_all(text.as_bytes())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures::StreamExt;

    #[test]
    fn requests_are_one_json_object_per_line() {
        let request = Request::Show {
            path: "/project/main.typ".into(),
            line: 12,
            column: 3,
            bytes: true,
        };
        let text = serde_json::to_string(&request).unwrap();
        assert_eq!(
            text,
            r#"{"command":"show","path":"/project/main.typ","line":12,"column":3,"bytes":true}"#
        );
        assert_eq!(serde_json::from_str::<Request>(&text).unwrap(), request);
    }

    #[test]
    fn socket_names_are_stable_and_short() {
        let path = socket_path(Path::new("/project/main.typ"));
        assert_eq!(
            path.file_name().unwrap().len(),
            "viewer-0123456789abcdef.sock".len()
        );
        assert!(path.parent().unwrap().ends_with("typster"));
        assert_eq!(path, socket_path(Path::new("/project/main.typ")));
        assert_ne!(path, socket_path(Path::new("/project/other.typ")));
    }

    #[test]
    fn a_viewer_answers_and_a_second_one_is_refused() {
        let directory =
            std::env::temp_dir().join(format!("typster-ipc-test-{}", std::process::id()));
        let socket = directory.join("viewer.sock");
        let (sender, mut receiver) = futures::channel::mpsc::unbounded();
        let server = serve(&socket, sender).unwrap().expect("the socket is free");

        // The viewer side: answer every request.
        std::thread::spawn(move || {
            futures::executor::block_on(async {
                while let Some(incoming) = receiver.next().await {
                    let response = match incoming.request {
                        Request::Show { line: 0, .. } => Response::error("no line 0"),
                        _ => Response::ok(),
                    };
                    incoming.reply.send(response).ok();
                }
            })
        });

        assert_eq!(send(&socket, &Request::Ping).unwrap(), Response::ok());
        let refused = send(
            &socket,
            &Request::Show {
                path: "a.typ".into(),
                line: 0,
                column: 1,
                bytes: false,
            },
        )
        .unwrap();
        assert_eq!(refused.error.as_deref(), Some("no line 0"));

        let (second, _receiver) = futures::channel::mpsc::unbounded();
        assert!(
            serve(&socket, second).unwrap().is_none(),
            "the socket is taken"
        );

        drop(server);
        assert!(
            !socket.exists(),
            "a viewer removes its socket when it closes"
        );
        std::fs::remove_dir_all(directory).ok();
    }

    #[test]
    fn a_replaced_socket_is_left_alone() {
        let directory =
            std::env::temp_dir().join(format!("typster-ipc-replaced-{}", std::process::id()));
        let socket = directory.join("viewer.sock");
        let (sender, _receiver) = futures::channel::mpsc::unbounded();
        let server = serve(&socket, sender).unwrap().unwrap();
        // Another viewer took the name over, as after a crash and a restart.
        std::fs::remove_file(&socket).unwrap();
        let _other = UnixListener::bind(&socket).unwrap();
        drop(server);
        assert!(socket.exists());
        std::fs::remove_dir_all(directory).ok();
    }

    #[test]
    fn a_stale_socket_is_replaced() {
        let directory =
            std::env::temp_dir().join(format!("typster-ipc-stale-{}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        let socket = directory.join("viewer.sock");
        // A socket file nobody listens on, as left by a viewer that crashed.
        drop(UnixListener::bind(&socket).unwrap());
        let (sender, _receiver) = futures::channel::mpsc::unbounded();
        assert!(serve(&socket, sender).unwrap().is_some());
        std::fs::remove_dir_all(directory).ok();
    }
}
