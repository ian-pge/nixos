//! `typster mcp`: the server the agent working on the project talks to, in
//! the Model Context Protocol, over stdio (one JSON-RPC message per line).
//!
//! It serves the notes taken in typster: the passages with their comments,
//! where they are in the sources now, and pictures of the drawings. The
//! agent can answer them and resolve them, leave comments of its own, change
//! or delete any, ask what the user is looking at in the preview, and show
//! the user a place of the document.

use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};

use anyhow::{Context as _, Result, anyhow, bail};
use serde_json::{Value, json};

use crate::anchor;
use crate::ipc::{self, Request};
use crate::notes::{self, Author, Kind, Note};
use crate::project::{self, Project};

/// The protocol version spoken when the client does not ask for another.
const PROTOCOL_VERSION: &str = "2025-06-18";
/// Lines of source shown around a passage.
const CONTEXT_LINES: usize = 3;
/// Pictures of drawings given at most with a list of notes.
const MAX_PICTURES: usize = 6;

const INSTRUCTIONS: &str = "typster is the live preview of the Typst document the user \
is writing. In it, the user leaves notes for you on the document: highlighted passages with \
a comment, and drawings with a picture of what they were drawn on. Each note is anchored in \
the source (file, line, byte range) and follows the edits. Read them with list_notes and look \
at one with get_note. Notes take no answers: answer the user in the conversation. \
You can comment too: add_note leaves a comment on a passage of a source file, shown with a \
mark in the margin, violet unless you give it a colour, as when the user sets colour codes \
(their own marks are blue); edit_note changes a comment or its colour and delete_note removes \
a note, the user's or yours. Notes keep their number when others are deleted: \
renumber_notes numbers them all again from 1 in reading order, when the user asks for \
clean numbers. \
current_view tells what the user is looking at and what they selected in typster: when they \
speak of \"this\", of what they selected or highlighted, or of \"here\", look there first. \
To comment there, give add_note the file, from and to of that selection: a line of the \
source is often a whole paragraph, while the user selected lines of the page. \
To show the user something, show_in_preview scrolls typster to a passage and highlights it \
in the text until they press Escape: point at what you speak of with it. typster compiles the document again at every \
change of its files, whether made in Zed or on disk, and writes the PDF next to the main \
file: there is no need to compile it yourself to see the result or to check it, \
current_view gives the compilation errors.";

/// Serves the notes of the project `root`, or else of the project found at
/// each call: see [`Server::root`].
pub fn run(root: Option<PathBuf>) -> Result<()> {
    let server = Server { given: root };
    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout().lock();
    for line in stdin.lock().lines() {
        let line = line.context("cannot read from the client")?;
        if line.trim().is_empty() {
            continue;
        }
        let replies = match serde_json::from_str::<Value>(&line) {
            Ok(Value::Array(batch)) => batch
                .into_iter()
                .filter_map(|message| server.handle(message))
                .collect(),
            Ok(message) => server.handle(message).into_iter().collect(),
            Err(error) => vec![failure(Value::Null, -32700, &format!("not JSON: {error}"))],
        };
        for reply in replies {
            serde_json::to_writer(&mut stdout, &reply)?;
            stdout.write_all(b"\n")?;
            stdout.flush()?;
        }
    }
    Ok(())
}

/// An open typster window: the project of its document, and when it opened.
struct Window {
    root: PathBuf,
    opened: std::time::SystemTime,
}

/// The typster windows open, as their sockets answer.
fn windows() -> Vec<Window> {
    ipc::viewer_sockets()
        .into_iter()
        .filter_map(|socket| {
            let response = ipc::send(&socket, &Request::View).ok()?;
            let data = response.data.filter(|_| response.ok)?;
            let root = match data.get("root").and_then(Value::as_str) {
                Some(root) => PathBuf::from(root),
                // A window of an older typster.
                None => {
                    let main = Path::new(data.get("main")?.as_str()?);
                    Project::locate(main, None, None).ok()?.root
                }
            };
            let opened = std::fs::metadata(&socket)
                .and_then(|file| file.modified())
                .ok()?;
            Some(Window { root, opened })
        })
        .collect()
}

fn failure(id: Value, code: i64, message: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

struct Server {
    /// The project given with `--root`.
    given: Option<PathBuf>,
}

impl Server {
    /// The project the tools work on: the one given, or else the one of the
    /// typster windows open (the one holding the current directory, or else
    /// the latest opened), or else the git repository of the current
    /// directory, or the directory itself. Zed starts one server for all its
    /// projects, wherever it likes: the windows tell what the user works on.
    fn root(&self) -> Result<PathBuf> {
        if let Some(root) = &self.given {
            return Ok(root.clone());
        }
        let here = project::canonical(&std::env::current_dir()?)?;
        let windows = windows();
        let holding = windows.iter().find(|window| here.starts_with(&window.root));
        let latest = windows.iter().max_by_key(|window| window.opened);
        if let Some(window) = holding.or(latest) {
            return Ok(window.root.clone());
        }
        Ok(here
            .ancestors()
            .find(|directory| directory.join(".git").exists())
            .map(Path::to_path_buf)
            .unwrap_or(here))
    }

    /// Answers a message; notifications get no answer.
    fn handle(&self, message: Value) -> Option<Value> {
        let id = message.get("id").cloned()?;
        let method = message.get("method").and_then(Value::as_str).unwrap_or("");
        let params = message.get("params").cloned().unwrap_or(Value::Null);
        let result = match method {
            "initialize" => Ok(self.initialize(&params)),
            "ping" => Ok(json!({})),
            "tools/list" => Ok(json!({"tools": tools()})),
            "tools/call" => Ok(self.call(&params)),
            _ => return Some(failure(id, -32601, &format!("unknown method {method}"))),
        };
        Some(match result {
            Ok(result) => json!({"jsonrpc": "2.0", "id": id, "result": result}),
            Err::<Value, anyhow::Error>(error) => failure(id, -32603, &format!("{error:#}")),
        })
    }

    fn initialize(&self, params: &Value) -> Value {
        let version = params
            .get("protocolVersion")
            .and_then(Value::as_str)
            .unwrap_or(PROTOCOL_VERSION);
        json!({
            "protocolVersion": version,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "typster", "version": env!("CARGO_PKG_VERSION")},
            "instructions": INSTRUCTIONS,
        })
    }

    /// Runs a tool. Its failures are results too, for the agent to read.
    fn call(&self, params: &Value) -> Value {
        let name = params.get("name").and_then(Value::as_str).unwrap_or("");
        let arguments = params.get("arguments").cloned().unwrap_or(json!({}));
        let outcome = self.root().and_then(|root| {
            let tools = Tools { root };
            match name {
                "list_notes" => tools.list_notes(&arguments),
                "get_note" => tools.get_note(&arguments),
                "add_note" => tools.add_note(&arguments),
                "edit_note" => tools.edit_note(&arguments),
                "delete_note" => tools.delete_note(&arguments),
                "renumber_notes" => tools.renumber_notes(),
                "current_view" => tools.current_view(),
                "show_in_preview" => tools.show_in_preview(&arguments),
                _ => Err(anyhow!("unknown tool {name}")),
            }
        });
        match outcome {
            Ok(content) => json!({"content": content, "isError": false}),
            Err(error) => json!({
                "content": [{"type": "text", "text": format!("{error:#}")}],
                "isError": true,
            }),
        }
    }
}

/// The tools, on the project of one call.
struct Tools {
    root: PathBuf,
}

impl Tools {
    /// The notes of the project, checked against the files on disk: a
    /// passage the text moved away from is looked for again.
    fn notes(&self) -> Result<Vec<Note>> {
        let mut notes = notes::all(&self.root)?;
        for note in &mut notes {
            if note.file.is_empty() {
                continue;
            }
            if let Ok(text) = std::fs::read_to_string(self.root.join(&note.file)) {
                note.verify(&text);
            }
        }
        Ok(notes)
    }

    fn note(&self, arguments: &Value) -> Result<Note> {
        let id = note_id(arguments)?;
        self.notes()?
            .into_iter()
            .find(|note| note.id == id)
            .ok_or_else(|| anyhow!("there is no note {}", id))
    }

    fn list_notes(&self, arguments: &Value) -> Result<Vec<Value>> {
        let document = arguments.get("document").and_then(Value::as_str);
        let pictures = arguments
            .get("include_images")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        let notes: Vec<Note> = self
            .notes()?
            .into_iter()
            .filter(|note| document.is_none_or(|document| note.document == document))
            .collect();
        if notes.is_empty() {
            return Ok(vec![text_block(
                "No notes on this project. What the user selected in typster without \
                 making a note is in current_view."
                    .to_string(),
            )]);
        }
        let summary: Vec<Value> = notes.iter().map(describe).collect();
        let mut content = vec![text_block(serde_json::to_string_pretty(&summary)?)];
        if pictures {
            let drawings = notes
                .iter()
                .filter(|note| note.kind == Kind::Drawing && note.image.is_some());
            for note in drawings.take(MAX_PICTURES) {
                if let Some(image) = self.picture(note) {
                    content.push(text_block(format!("Drawing of note {}:", note.id)));
                    content.push(image);
                }
            }
        }
        Ok(content)
    }

    fn get_note(&self, arguments: &Value) -> Result<Vec<Value>> {
        let note = self.note(arguments)?;
        let mut details = describe(&note);
        if !note.file.is_empty()
            && let Ok(text) = std::fs::read_to_string(self.root.join(&note.file))
        {
            details["context"] = source_context(&text, &note).into();
        }
        let mut content = vec![text_block(serde_json::to_string_pretty(&details)?)];
        if let Some(image) = self.picture(&note) {
            content.push(text_block(format!(
                "Drawing of note {}, over the page:",
                note.id
            )));
            content.push(image);
        }
        Ok(content)
    }

    /// Leaves a comment of the agent's on a passage of a source file: from a
    /// place to another, as current_view gives what the user selected, or
    /// lines, or a passage of them.
    fn add_note(&self, arguments: &Value) -> Result<Vec<Value>> {
        let file = arguments
            .get("file")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("give the file"))?;
        let comment = arguments
            .get("comment")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|comment| !comment.is_empty())
            .ok_or_else(|| anyhow!("give the comment"))?;
        let path = project::canonical(&self.root.join(file))?;
        let text = std::fs::read_to_string(&path)
            .with_context(|| format!("cannot read {}", path.display()))?;
        let range = passage_argument(&text, arguments)?;
        let project = Project::locate(&path, None, None)?;
        let store = notes::Store::new(&self.root, &project.main);
        let mut note = Note {
            id: 0,
            document: store.document.clone(),
            kind: Kind::Highlight,
            author: Author::Agent,
            color: color_argument(arguments)?.unwrap_or_default(),
            created: notes::now(),
            comment: comment.to_string(),
            file: store.relative(&path),
            start: 0,
            end: 0,
            line: 1,
            column: 1,
            source: String::new(),
            before: String::new(),
            after: String::new(),
            quote: String::new(),
            element: String::new(),
            detached: false,
            page: 1,
            rects: Vec::new(),
            strokes: Vec::new(),
            anchor: None,
            image: None,
        };
        note.set_range(&text, range);
        note.quote = note.source.split_whitespace().collect::<Vec<_>>().join(" ");
        let (line, column, color) = (note.line, note.column, color_name(&note.color));
        let id = notes::update_all(&self.root, |notes| {
            let id = notes::next_id(notes);
            notes.push(Note { id, ..note });
            id
        })?;
        Ok(vec![text_block(format!(
            "Note {} left on {file}:{line}:{column}; it shows in typster with a {color} mark.",
            id
        ))])
    }

    /// Changes the comment of a note, the user's or the agent's, or the
    /// colour of its mark.
    fn edit_note(&self, arguments: &Value) -> Result<Vec<Value>> {
        let id = note_id(arguments)?;
        let comment = arguments
            .get("comment")
            .and_then(Value::as_str)
            .map(|comment| comment.trim().to_string());
        let color = color_argument(arguments)?;
        if comment.is_none() && color.is_none() {
            bail!("give the comment or the color");
        }
        let found = notes::update_all(&self.root, |notes| {
            let note = notes.iter_mut().find(|note| note.id == id)?;
            if let Some(comment) = comment {
                note.comment = comment;
            }
            if let Some(color) = &color {
                note.color.clone_from(color);
            }
            Some(())
        })?;
        if found.is_none() {
            bail!("there is no note {}", id);
        }
        let text = match color {
            Some(color) => format!("Note {} changed; its mark is {}.", id, color_name(&color)),
            None => format!("Note {} changed.", id),
        };
        Ok(vec![text_block(text)])
    }

    /// Removes a note, the user's or the agent's.
    fn delete_note(&self, arguments: &Value) -> Result<Vec<Value>> {
        let id = note_id(arguments)?;
        let removed = notes::update_all(&self.root, |notes| {
            let index = notes.iter().position(|note| note.id == id)?;
            Some(notes.remove(index))
        })?;
        let Some(note) = removed else {
            bail!("there is no note {}", id);
        };
        if let Some(image) = &note.image {
            std::fs::remove_file(self.root.join(image)).ok();
        }
        Ok(vec![text_block(format!("Note {id} deleted."))])
    }

    /// Numbers the notes again from 1, without the gaps left by deleted ones.
    fn renumber_notes(&self) -> Result<Vec<Value>> {
        let (count, changed) = notes::renumber_all(&self.root)?;
        let text = if count == 0 {
            "There are no notes to renumber.".to_string()
        } else if changed.is_empty() {
            format!("The notes were already numbered 1 to {count}.")
        } else {
            let moves: Vec<String> = changed
                .iter()
                .map(|(old, new)| format!("{old}→{new}"))
                .collect();
            format!(
                "Renumbered the notes 1 to {count}, in reading order. \
                 Changed: {}. Older numbers no longer refer to the same notes.",
                moves.join(", ")
            )
        };
        Ok(vec![text_block(text)])
    }

    /// What the windows of the project's documents show.
    fn current_view(&self) -> Result<Vec<Value>> {
        let views: Vec<Value> = ipc::viewer_sockets()
            .iter()
            .filter_map(|socket| {
                let response = ipc::send(socket, &Request::View).ok()?;
                let data = response.data.filter(|_| response.ok)?;
                let main = data.get("main")?.as_str()?;
                Path::new(main).starts_with(&self.root).then_some(data)
            })
            .collect();
        if views.is_empty() {
            return Ok(vec![text_block(
                "No typster window is open on this project.".into(),
            )]);
        }
        Ok(vec![text_block(serde_json::to_string_pretty(&views)?)])
    }

    /// Highlights a passage of a source file in the preview, and scrolls
    /// there: it stays highlighted until the user presses Escape.
    fn show_in_preview(&self, arguments: &Value) -> Result<Vec<Value>> {
        let file = arguments
            .get("file")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("give the file"))?;
        let path = project::canonical(&self.root.join(file))?;
        let text = std::fs::read_to_string(&path)
            .with_context(|| format!("cannot read {}", path.display()))?;
        let range = passage_argument(&text, arguments)?;
        let color = color_argument(arguments)?.unwrap_or_default();
        let add = arguments
            .get("add")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let project = Project::locate(&path, None, None)?;
        let socket = ipc::viewer_for(&path, &project.main)
            .or_else(|| {
                let own = ipc::socket_path(&project.main);
                ipc::send(&own, &Request::Ping).is_ok().then_some(own)
            })
            .ok_or_else(|| anyhow!("no typster window shows the document of {file}"))?;
        let (before, after) = anchor::context(&text, &range);
        let (from, to) = (
            notes::line_column(&text, range.start),
            notes::line_column(&text, range.end),
        );
        let response = ipc::send(
            &socket,
            &Request::Highlight {
                path,
                start: range.start,
                end: range.end,
                source: text[range].to_string(),
                before,
                after,
                color: color.clone(),
                add,
            },
        )?;
        if !response.ok {
            bail!(
                response
                    .error
                    .unwrap_or_else(|| "the window refused".into())
            );
        }
        let name = if color.is_empty() {
            "yellow".to_string()
        } else {
            color_name(&color)
        };
        let also = if add {
            ", along with what was highlighted already"
        } else {
            ""
        };
        Ok(vec![text_block(format!(
            "typster shows {file} from {}:{} to {}:{}, highlighted in {name}{also}. It stays \
             highlighted until the user presses Escape or you show something else.",
            from.0, from.1, to.0, to.1
        ))])
    }

    /// The picture of a drawing, as an image block.
    fn picture(&self, note: &Note) -> Option<Value> {
        let path = self.root.join(note.image.as_ref()?);
        let bytes = std::fs::read(path).ok()?;
        Some(json!({"type": "image", "data": base64(&bytes), "mimeType": "image/png"}))
    }
}

/// The colours a mark can take, by name: Catppuccin Latte, as the window.
const COLORS: [(&str, &str, &str); 14] = [
    ("red", "rouge", "#d20f39"),
    ("maroon", "bordeaux", "#e64553"),
    ("orange", "orange", "#fe640b"),
    ("yellow", "jaune", "#df8e1d"),
    ("green", "vert", "#40a02b"),
    ("teal", "turquoise", "#179299"),
    ("sky", "ciel", "#04a5e5"),
    ("sapphire", "saphir", "#209fb5"),
    ("blue", "bleu", "#1e66f5"),
    ("lavender", "lavande", "#7287fd"),
    ("violet", "mauve", "#8839ef"),
    ("pink", "rose", "#ea76cb"),
    ("flamingo", "flamant", "#dd7878"),
    ("grey", "gris", "#7c7f93"),
];

/// The `color` argument, as `#rrggbb`: a name of [`COLORS`], in English or
/// French, or a colour of its own.
fn color_argument(arguments: &Value) -> Result<Option<String>> {
    let Some(given) = arguments.get("color").and_then(Value::as_str) else {
        return Ok(None);
    };
    let name = given.trim().to_lowercase();
    if let Some((_, _, hex)) = COLORS
        .iter()
        .find(|(english, french, _)| name == *english || name == *french)
    {
        return Ok(Some(hex.to_string()));
    }
    let digits = name.trim_start_matches('#');
    if digits.len() == 6 && digits.chars().all(|ch| ch.is_ascii_hexdigit()) {
        return Ok(Some(format!("#{digits}")));
    }
    let names: Vec<&str> = COLORS.iter().map(|(english, _, _)| *english).collect();
    bail!(
        "unknown color « {given} »: one of {}, or #rrggbb",
        names.join(", ")
    )
}

/// The name of the colour of a mark, `#rrggbb` or empty for the agent's
/// violet, as the agent may tell the user.
fn color_name(color: &str) -> String {
    if color.is_empty() {
        return "violet".into();
    }
    COLORS
        .iter()
        .find(|(_, _, hex)| hex.eq_ignore_ascii_case(color))
        .map_or_else(|| color.to_string(), |(english, _, _)| english.to_string())
}

/// The byte offset of `line:column` in `text`, both from 1, the column in
/// characters, as current_view gives places; past the end of a line is its
/// end.
fn offset_of_place(text: &str, place: &str) -> Result<usize> {
    let (line, column) = place
        .trim()
        .split_once(':')
        .and_then(|(line, column)| {
            Some((
                line.trim().parse::<usize>().ok()?,
                column.trim().parse::<usize>().ok()?,
            ))
        })
        .ok_or_else(|| anyhow!("« {place} » is not line:column"))?;
    let mut starts = vec![0];
    starts.extend(text.match_indices('\n').map(|(at, _)| at + 1));
    if line == 0 || line > starts.len() {
        bail!("the file has {} lines", starts.len());
    }
    let start = starts[line - 1];
    let rest = &text[start..];
    let end = rest.find('\n').unwrap_or(rest.len());
    let skipped: usize = rest[..end]
        .chars()
        .take(column.saturating_sub(1))
        .map(char::len_utf8)
        .sum();
    Ok(start + skipped)
}

/// The `id` argument: the note's number, given as a number or as text.
fn note_id(arguments: &Value) -> Result<u32> {
    let id = arguments.get("id");
    id.and_then(Value::as_u64)
        .and_then(|id| u32::try_from(id).ok())
        .or_else(|| {
            id.and_then(Value::as_str)
                .and_then(|id| id.trim().parse().ok())
        })
        .ok_or_else(|| anyhow!("give the id of the note"))
}

/// The bytes of lines `line` to `end_line` of `text`, from 1, without the
/// spaces around them; or of `quote` within those lines.
/// The passage of `text` the arguments give: from and to, as current_view
/// gives them, or else lines, or a passage of them.
fn passage_argument(text: &str, arguments: &Value) -> Result<std::ops::Range<usize>> {
    if let Some(from) = arguments.get("from").and_then(Value::as_str) {
        let start = offset_of_place(text, from)?;
        let end = match arguments.get("to").and_then(Value::as_str) {
            Some(to) => offset_of_place(text, to)?,
            None => text[start..]
                .find('\n')
                .map_or(text.len(), |end| start + end),
        };
        if end <= start {
            bail!("« to » must come after « from »");
        }
        return Ok(start..end);
    }
    let line = arguments
        .get("line")
        .and_then(Value::as_u64)
        .ok_or_else(|| anyhow!("give the line, or from and to"))? as usize;
    let end_line = arguments
        .get("end_line")
        .and_then(Value::as_u64)
        .map_or(line, |end| end as usize);
    let quote = arguments.get("text").and_then(Value::as_str);
    passage(text, line, end_line, quote)
}

fn passage(
    text: &str,
    line: usize,
    end_line: usize,
    quote: Option<&str>,
) -> Result<std::ops::Range<usize>> {
    let mut starts = vec![0];
    starts.extend(text.match_indices('\n').map(|(at, _)| at + 1));
    let count = starts.len();
    if line == 0 || line > count {
        bail!("the file has {count} lines");
    }
    let last = end_line.clamp(line, count);
    let start = starts[line - 1];
    let end = starts
        .get(last)
        .map_or(text.len(), |next| next.saturating_sub(1));
    let lines = &text[start..end];
    let range = match quote.map(str::trim).filter(|quote| !quote.is_empty()) {
        Some(quote) => {
            let at = lines
                .find(quote)
                .ok_or_else(|| anyhow!("« {quote} » is not on those lines"))?;
            start + at..start + at + quote.len()
        }
        None => {
            let trimmed = lines.trim();
            if trimmed.is_empty() {
                bail!("those lines are blank");
            }
            let at = start + (lines.len() - lines.trim_start().len());
            at..at + trimmed.len()
        }
    };
    Ok(range)
}

fn text_block(text: String) -> Value {
    json!({"type": "text", "text": text})
}

/// A note as the agent reads it.
fn describe(note: &Note) -> Value {
    let mut value = json!({
        "id": note.id,
        "document": note.document,
        "kind": note.kind,
        "author": note.author,
        "page": note.page,
    });
    let fields = [
        ("comment", &note.comment),
        ("color", &note.color),
        ("quote", &note.quote),
    ];
    for (name, text) in fields {
        if !text.is_empty() {
            value[name] = text.as_str().into();
        }
    }
    if !note.file.is_empty() {
        value["file"] = note.file.as_str().into();
        value["line"] = note.line.into();
        value["column"] = note.column.into();
        value["bytes"] = json!([note.start, note.end]);
        value["source"] = note.source.as_str().into();
    }
    if note.kind == Kind::Drawing && !note.element.is_empty() {
        value["drawn_on"] = note.element.as_str().into();
    }
    if note.detached {
        value["detached"] = true.into();
        value["note"] = "the passage was deleted or rewritten beyond recognition".into();
    }
    if let Some(image) = &note.image {
        value["image"] = image.as_str().into();
    }
    value
}

/// The lines around a note's passage, numbered, the passage between
/// `«` and `»`.
fn source_context(text: &str, note: &Note) -> String {
    let start = note.start.min(text.len());
    let end = note.end.clamp(start, text.len());
    if !text.is_char_boundary(start) || !text.is_char_boundary(end) {
        return String::new();
    }
    let marked = format!("{}«{}»{}", &text[..start], &text[start..end], &text[end..]);
    let first = note.line.saturating_sub(1 + CONTEXT_LINES);
    let last_line = notes::line_column(text, end).0;
    marked
        .lines()
        .enumerate()
        .skip(first)
        .take(last_line + CONTEXT_LINES - first)
        .map(|(index, line)| format!("{:>5} | {line}", index + 1))
        .collect::<Vec<_>>()
        .join("\n")
}

/// The tools, for `tools/list`.
fn tools() -> Value {
    json!([
        {
            "name": "list_notes",
            "description": "The notes on the document in typster: comments on passages, the \
                user's (author user) and yours (author agent), and the user's drawings. \
                Each has its source file, line and \
                column, the current source text of the passage, and how it reads in the \
                document. Pictures of the drawings come along.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "document": {
                        "type": "string",
                        "description": "Only the notes of this main file, relative to the project root."
                    },
                    "include_images": {
                        "type": "boolean",
                        "description": "Send the pictures of the drawings; true by default."
                    }
                }
            }
        },
        {
            "name": "get_note",
            "description": "One note, with the source lines around its passage and the \
                picture of a drawing.",
            "inputSchema": {
                "type": "object",
                "properties": {"id": {"type": "integer"}},
                "required": ["id"]
            }
        },
        {
            "name": "add_note",
            "description": "Leave a comment for the user on a passage of a source file: it \
                shows in typster as a mark in the margin beside the lines of the page it \
                covers, violet unless given a color (the user's own marks are blue). Give \
                from and to, as current_view gives the user's selection or the line under \
                their cursor, to comment exactly that; or else line, with end_line or text. \
                A source line is often a whole paragraph. The user may give colour codes, \
                such as red for what is wrong: follow them. To point the user at something \
                in the document, rather than answering in the chat only.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "file": {"type": "string", "description": "Relative to the project root, or absolute."},
                    "from": {"type": "string", "description": "Where the passage starts, as line:column from 1, the column in characters: the from of current_view's selection."},
                    "to": {"type": "string", "description": "Where it ends, just after it, as line:column: the to of current_view's selection. The end of the line of from by default."},
                    "line": {"type": "integer", "description": "Without from: the first line, from 1."},
                    "end_line": {"type": "integer", "description": "The last line, the first by default."},
                    "text": {"type": "string", "description": "A passage of those lines to comment rather than all of them, as written in the source."},
                    "comment": {"type": "string"},
                    "color": {"type": "string", "description": "The colour of the mark: red, maroon, orange, yellow, green, teal, sky, sapphire, blue, lavender, violet, pink, flamingo or grey (or in French), or #rrggbb. Violet by default."}
                },
                "required": ["file", "comment"]
            }
        },
        {
            "name": "edit_note",
            "description": "Replace the comment of a note, the user's or yours, or the colour \
                of its mark.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": {"type": "integer"},
                    "comment": {"type": "string"},
                    "color": {"type": "string", "description": "As for add_note."}
                },
                "required": ["id"]
            }
        },
        {
            "name": "delete_note",
            "description": "Delete a note, the user's or yours.",
            "inputSchema": {
                "type": "object",
                "properties": {"id": {"type": "integer"}},
                "required": ["id"]
            }
        },
        {
            "name": "renumber_notes",
            "description": "Number all the notes of the project again from 1, without the \
                gaps left by deleted notes, in reading order (document, page, place on the \
                page). Call it when the user asks to \
                clean up, reorder or compact the numbers of the notes. Gives each number \
                that changed; numbers read before no longer apply.",
            "inputSchema": {"type": "object", "properties": {}}
        },
        {
            "name": "current_view",
            "description": "What the user is looking at in typster: the document, the page, \
                the text in the middle of the window and where it comes from, the \
                compilation errors if any, and what the user selected there (lines or \
                text, highlighted in blue, not yet a note) or the line their cursor is on, \
                with its text and its place in the source (file, from and to as \
                line:column, which add_note takes as they are). Look here first when the \
                user speaks of what they selected, highlighted or pointed at. typster \
                compiles again at every change: call this \
                to check for errors after an edit rather than compiling the document.",
            "inputSchema": {"type": "object", "properties": {}}
        },
        {
            "name": "show_in_preview",
            "description": "Show the user a passage of a source file in typster: the preview \
                scrolls there and highlights exactly that passage in the text, as with a \
                highlighter pen, yellow unless given a color. It stays highlighted until the \
                user presses Escape; the next call replaces it, unless add is true, which \
                keeps what is highlighted already, to show several passages at once. Give \
                from and to (line:column, as current_view gives them), or else line, with \
                end_line or text. Use it to point at something while answering, rather than \
                quoting it only; leave a note (add_note) for what should stay.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "file": {"type": "string", "description": "Relative to the project root, or absolute."},
                    "from": {"type": "string", "description": "Where the passage starts, as line:column from 1, the column in characters."},
                    "to": {"type": "string", "description": "Where it ends, just after it, as line:column. The end of the line of from by default."},
                    "line": {"type": "integer", "description": "Without from: the first line, from 1."},
                    "end_line": {"type": "integer", "description": "The last line, the first by default."},
                    "text": {"type": "string", "description": "A passage of those lines to highlight rather than all of them, as written in the source."},
                    "color": {"type": "string", "description": "As for add_note. Yellow by default."},
                    "add": {"type": "boolean", "description": "Keep what is highlighted already. False by default."}
                },
                "required": ["file"]
            }
        }
    ])
}

/// Standard base64, with padding.
fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let triple = (u32::from(chunk[0]) << 16)
            | (u32::from(*chunk.get(1).unwrap_or(&0)) << 8)
            | u32::from(*chunk.get(2).unwrap_or(&0));
        for index in 0..4 {
            if index <= chunk.len() {
                out.push(ALPHABET[(triple >> (18 - 6 * index) & 0x3f) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_matches_the_standard() {
        assert_eq!(base64(b""), "");
        assert_eq!(base64(b"f"), "Zg==");
        assert_eq!(base64(b"fo"), "Zm8=");
        assert_eq!(base64(b"foo"), "Zm9v");
        assert_eq!(base64(b"foob"), "Zm9vYg==");
        assert_eq!(base64(&[0xff, 0xfe, 0x00]), "//4A");
    }

    #[test]
    fn the_context_marks_the_passage() {
        let text = "a\nb\nc\nd la phrase\ne\nf\ng\nh\n";
        let note = notes::tests::highlight(text, "phrase");
        let context = source_context(text, &note);
        assert!(context.contains("    4 | d la «phrase»"));
        assert!(context.starts_with("    1 | a"));
        assert!(context.ends_with("    7 | g"));
    }

    fn scratch(name: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("typster-mcp-{name}-{}", std::process::id()));
        std::fs::remove_dir_all(&root).ok();
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    #[test]
    fn notes_are_listed_added_and_renumbered() {
        let root = scratch("notes");
        let text = "= Titre\n\nUne phrase à revoir.\n";
        std::fs::write(root.join("main.typ"), text).unwrap();
        let store = notes::Store::new(&root, &root.join("main.typ"));
        store
            .update(|notes| {
                notes.push(Note {
                    comment: "plus court".into(),
                    ..notes::tests::highlight(text, "phrase à revoir")
                })
            })
            .unwrap();
        // The file changed while no viewer was open.
        std::fs::write(root.join("main.typ"), format!("// début\n{text}")).unwrap();

        let server = Server {
            given: Some(root.clone()),
        };
        let initialize = server
            .handle(json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}))
            .unwrap();
        assert_eq!(initialize["result"]["protocolVersion"], "2025-03-26");
        assert!(
            server
                .handle(json!({"jsonrpc": "2.0", "method": "notifications/initialized"}))
                .is_none()
        );
        let listed = server
            .handle(json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}))
            .unwrap();
        assert_eq!(listed["result"]["tools"].as_array().unwrap().len(), 8);

        let call = |name: &str, arguments: Value| {
            server
                .handle(json!({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": name, "arguments": arguments}}))
                .unwrap()["result"]
                .clone()
        };
        let list = call("list_notes", json!({}));
        let text = list["content"][0]["text"].as_str().unwrap();
        let notes: Value = serde_json::from_str(text).unwrap();
        assert_eq!(notes[0]["line"], 4, "found again after the line added");
        assert_eq!(notes[0]["source"], "phrase à revoir");
        assert_eq!(notes[0]["comment"], "plus court");

        // Notes take no answers: there is no tool for it.
        let names: Vec<&str> = listed["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|tool| tool["name"].as_str())
            .collect();
        assert!(!names.contains(&"reply_to_note") && !names.contains(&"resolve_note"));
        let unknown = call("reply_to_note", json!({"id": 1, "reply": "?"}));
        assert_eq!(unknown["isError"], true);

        let missing = call("get_note", json!({"id": 9}));
        assert_eq!(missing["isError"], true);

        // The agent comments a passage of a line, changes its comment, and
        // deletes it.
        let added = call(
            "add_note",
            json!({"file": "main.typ", "line": 4, "text": "phrase", "comment": "Un mot plus précis ?"}),
        );
        assert_eq!(added["isError"], false, "{added}");
        let stored = notes::all(&root).unwrap();
        let note = stored.iter().find(|note| note.id == 2).unwrap();
        assert_eq!(note.author, Author::Agent);
        assert_eq!((note.line, note.source.as_str()), (4, "phrase"));
        assert_eq!(note.document, "main.typ");
        let edited = call("edit_note", json!({"id": 2, "comment": "Ou plus court."}));
        assert_eq!(edited["isError"], false);
        assert_eq!(notes::all(&root).unwrap()[1].comment, "Ou plus court.");
        assert_eq!(notes::all(&root).unwrap()[1].color, "", "violet by default");
        let recoloured = call("edit_note", json!({"id": 2, "color": "Rouge"}));
        assert_eq!(recoloured["isError"], false);
        assert_eq!(notes::all(&root).unwrap()[1].color, "#d20f39");
        assert_eq!(notes::all(&root).unwrap()[1].comment, "Ou plus court.");
        let unknown = call("edit_note", json!({"id": 2, "color": "fuchsia"}));
        assert_eq!(unknown["isError"], true);
        assert!(
            recoloured["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("red")
        );
        let coloured = call(
            "add_note",
            json!({"file": "main.typ", "line": 4, "comment": "À vérifier", "color": "#04A5E5"}),
        );
        assert_eq!(coloured["isError"], false);
        assert_eq!(notes::all(&root).unwrap()[2].color, "#04a5e5");
        // The confirmation tells the colour given, not violet.
        let message = coloured["content"][0]["text"].as_str().unwrap();
        assert!(
            message.contains("sky") && !message.contains("violet"),
            "{message}"
        );
        call("delete_note", json!({"id": 3}));
        // What current_view gives of a selection, from and to: only that
        // part of the line, which the line alone would not say.
        let selected = call(
            "add_note",
            json!({"file": "main.typ", "from": "4:5", "to": "4:13", "comment": "Ici", "color": "rouge"}),
        );
        assert_eq!(selected["isError"], false, "{selected}");
        let note = notes::all(&root)
            .unwrap()
            .into_iter()
            .find(|note| note.comment == "Ici")
            .unwrap();
        assert_eq!(
            (note.line, note.column, note.source.as_str()),
            (4, 5, "phrase à")
        );
        assert!(
            selected["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("red mark")
        );
        call("delete_note", json!({"id": note.id}));
        let backwards = call(
            "add_note",
            json!({"file": "main.typ", "from": "4:12", "to": "4:5", "comment": "?"}),
        );
        assert_eq!(backwards["isError"], true);
        let deleted = call("delete_note", json!({"id": 2}));
        assert_eq!(deleted["isError"], false);
        assert_eq!(notes::all(&root).unwrap().len(), 1);
        let elsewhere = call(
            "add_note",
            json!({"file": "main.typ", "line": 4, "text": "absent", "comment": "?"}),
        );
        assert_eq!(elsewhere["isError"], true);

        // Notes 1, 2 and 4 are left after 3 goes: renumbering closes the gap,
        // in the order of the places stored (that of 1 is from before the line
        // added at the top, so it comes first).
        for (text, comment) in [("phrase", "deux"), ("revoir", "trois"), ("Une", "quatre")] {
            let added = call(
                "add_note",
                json!({"file": "main.typ", "line": 4, "text": text, "comment": comment}),
            );
            assert_eq!(added["isError"], false, "{added}");
        }
        call("delete_note", json!({"id": 3}));
        let renumbered = call("renumber_notes", json!({}));
        assert_eq!(renumbered["isError"], false, "{renumbered}");
        let message = renumbered["content"][0]["text"].as_str().unwrap();
        assert!(message.contains("4→2, 2→3"), "{message}");
        let numbered: Vec<(u32, String)> = notes::all(&root)
            .unwrap()
            .into_iter()
            .map(|note| (note.id, note.comment))
            .collect();
        assert_eq!(
            numbered,
            [
                (1, "plus court".to_string()),
                (2, "quatre".to_string()),
                (3, "deux".to_string()),
            ]
        );
        let again = call("renumber_notes", json!({}));
        assert!(
            again["content"][0]["text"]
                .as_str()
                .unwrap()
                .contains("already numbered 1 to 3")
        );
        std::fs::remove_dir_all(root).ok();
    }
}
