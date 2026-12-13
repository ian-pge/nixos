//! The viewer window: the pages of the document in a column driven by the
//! keyboard, following what is typed in Zed.
//!
//! The compiler sends a snapshot after each successful compilation; only the
//! pages whose content changed are drawn again, and the old picture of a page
//! stays until the new one is ready, so the column never flashes. The text,
//! notes, drawings and search parts live in the submodules, as more
//! `impl Viewer` blocks.

mod annotate;
mod caret;
mod draw;
mod keys;
mod lines;
mod search;
mod shown;

use std::cell::Cell;
use std::collections::HashMap;
use std::num::NonZeroUsize;
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use futures::StreamExt;
use futures::channel::mpsc::{UnboundedReceiver, unbounded};
use gpui::{
    App, Bounds, ContentMask, Context, Corners, Entity, FocusHandle, KeyBinding, KeyContext,
    MouseButton, MouseMoveEvent, NoAction, Pixels, Point, RenderImage, Rgba, ScrollDelta,
    ScrollEvent, SharedString, TitlebarOptions, Window, WindowBounds, WindowOptions, actions,
    canvas, div, fill, point, prelude::*, px, size,
};
use gpui_platform::application;
use typst::introspection::PagedPosition;
use typst_ide::Jump;

use crate::compiler::{Command, Compiler, Event};
use crate::document::{Diagnostic, Edit, PageInfo, Place, Rect, Snapshot, union};
use crate::editor::Editor;
use crate::input::{self, InputEvent, TextInput};
use crate::ipc::{self, Incoming, Request, Response};
use crate::layout::{Layout, MAX_ZOOM, MIN_ZOOM, Zoom};
use crate::live::Live;
use crate::notes::{Note, Store};
use crate::project::{Project, file_name};
use crate::render::{Job, RenderPool, Rendered, quantize_scale};
use crate::text::{self, PageText};
use crate::{theme, watch};

use caret::{Drag, Mode};

actions!(
    typster,
    [
        ScrollDown,
        ScrollUp,
        ScrollLeft,
        ScrollRight,
        ScreenDown,
        ScreenUp,
        NextPage,
        PreviousPage,
        Top,
        Bottom,
        ZoomIn,
        ZoomOut,
        FitWidth,
        /// Opens Zed at the first error.
        OpenError,
        /// Follows the edits made in Zed, or stops.
        ToggleFollow,
        /// Leaves the current mode, or lets go of the note, or hides the
        /// search matches.
        Escape,
        Reload,
        /// Moves the cursor a line down or up, selecting the lines from
        /// where it was.
        SelectDown,
        SelectUp,
        LineDown,
        LineUp,
        ParagraphDown,
        ParagraphUp,
        /// Comments the line of the cursor, or the selected lines.
        CommentLine,
        /// Opens the comments beside the line of the cursor, to change one.
        ChooseComment,
        /// In the comments opened: the next or previous one, change it,
        /// delete it.
        ChooseNext,
        ChoosePrevious,
        EditChosen,
        DeleteChosen,
        /// Shows every key, or hides them.
        ToggleKeys,
        Search,
        NextMatch,
        PreviousMatch,
        NextNote,
        PreviousNote,
        ToggleNotes,
        /// Moves the edge of the notes panel to the left, the panel wider.
        WidenNotes,
        /// Moves the edge of the notes panel to the right.
        NarrowNotes,
        DeleteNote,
        YankNote,
        /// Takes the pen to draw with the mouse, or puts it down.
        ToggleDrawing,
        /// Takes the last stroke back.
        UndoStroke,
        /// Keeps the drawing as a note and asks for its comment.
        FinishDrawing,
    ]
);

const KEY_CONTEXT: &str = "TypstViewer";
const LINE_STEP: f32 = 60.0;
const WHEEL_LINE: f32 = 48.0;
/// As tall as Zed's status bar with its 18 px interface font: a 22/16 rem
/// button, 4/16 rem above and below, and the line on top.
const STATUS_HEIGHT: f32 = 35.0;
/// The dot before "direct" in the status bar, in pixels.
const LIVE_DOT: f32 = 6.0;
/// The text of the notes panel (Tab) and of the comment field is the size of
/// the pages' text: a body text of this many points at their zoom, within
/// bounds in pixels.
const BODY_TEXT: f32 = 11.0;
const TEXT_MIN: f32 = 12.0;
const TEXT_MAX: f32 = 22.0;
/// The field at the bottom is this many times as tall as its text.
const INPUT_LINES: f32 = 2.4;
/// The notes panel is at first as wide as this many times its text size.
const SIDEBAR_EMS: f32 = 22.0;
/// Moving its edge: by this many pixels a key, and the narrowest the panel
/// and the pages beside it get, in pixels.
const SIDEBAR_STEP: f32 = 48.0;
const SIDEBAR_WIDTH_MIN: f32 = 140.0;
const PAGES_WIDTH_MIN: f32 = 240.0;
const ZOOM_STEP: f32 = 1.15;
/// Exponential approach rate of smooth scrolling, per second.
const SCROLL_RATE: f32 = 20.0;
/// GPUs commonly cap texture sides at 8192 pixels; above that a page is drawn
/// from a lower-resolution render.
const MAX_TEXTURE_SIDE: f32 = 8192.0;
/// Pages kept rendered beyond the visible ones, in each direction.
const PRELOAD_PAGES: usize = 1;
const KEEP_PAGES: usize = 3;
/// Space kept between what is shown and the edges of the window.
const SHOW_MARGIN: f32 = 48.0;
/// Seconds what was asked for stays highlighted, then fades out.
const FLASH_HOLD: f32 = 0.5;
const FLASH_FADE: f32 = 0.8;
/// Seconds what was just written stays highlighted, then fades out.
const WRITTEN_HOLD: f32 = 1.5;
/// Bytes from which an edit is not typing but text written at once, by an
/// agent or a paste: it is shown whole and highlighted.
const WRITTEN_BYTES: usize = 20;
/// Padding around highlighted lines, in points.
const LINE_PADDING: f32 = 1.5;
const NOTICE_DURATION: Duration = Duration::from_secs(5);
/// How long changes on disk must pause before they are compiled.
const DISK_DELAY: Duration = Duration::from_millis(30);

/// A place of a source file to show.
#[derive(Clone, Debug)]
pub struct ShowRequest {
    pub path: PathBuf,
    pub line: usize,
    pub column: usize,
    /// The column counts bytes, as Zed's task variables do.
    pub bytes: bool,
}

pub struct Options {
    pub project: Project,
    pub socket: PathBuf,
    pub show: Option<ShowRequest>,
    pub editor: Editor,
    pub export_pdf: bool,
}

pub fn run(options: Options) -> anyhow::Result<()> {
    let Options {
        project,
        socket,
        show,
        editor,
        export_pdf,
    } = options;

    // Listen before the window opens: a second `typster` started meanwhile
    // hands its request over instead of opening another window.
    let (requests, incoming) = unbounded::<Incoming>();
    let server = match ipc::serve(&socket, requests) {
        Ok(Some(server)) => Some(server),
        Ok(None) => {
            let request = match show {
                Some(show) => Request::Show {
                    path: show.path,
                    line: show.line,
                    column: show.column,
                    bytes: show.bytes,
                },
                None => Request::Focus,
            };
            ipc::send(&socket, &request)?;
            return Ok(());
        }
        Err(error) => {
            log::warn!("not listening for requests: {error:#}");
            None
        }
    };

    application().run(move |cx: &mut App| {
        bind_keys(cx);
        input::bind_keys(cx);
        cx.on_window_closed(|cx: &mut App, _| {
            if cx.windows().is_empty() {
                cx.quit();
            }
        })
        .detach();

        let title: SharedString = format!("{} — typster", project.main_name()).into();
        let bounds = Bounds::centered(None, size(px(920.0), px(1080.0)), cx);
        cx.open_window(
            WindowOptions {
                window_bounds: Some(WindowBounds::Windowed(bounds)),
                titlebar: Some(TitlebarOptions {
                    title: Some(title),
                    ..Default::default()
                }),
                app_id: Some("typster".into()),
                ..Default::default()
            },
            move |window, cx| {
                cx.new(|cx| Viewer::new(project, export_pdf, incoming, show, editor, window, cx))
            },
        )
        .detach_and_log_err(cx);
        cx.activate(true);
    });
    drop(server);
    Ok(())
}

fn bind_keys(cx: &mut App) {
    let context = Some(KEY_CONTEXT);
    cx.bind_keys([
        KeyBinding::new("j", ScrollDown, context),
        KeyBinding::new("down", ScrollDown, context),
        KeyBinding::new("k", ScrollUp, context),
        KeyBinding::new("up", ScrollUp, context),
        KeyBinding::new("h", ScrollLeft, context),
        KeyBinding::new("left", ScrollLeft, context),
        KeyBinding::new("l", ScrollRight, context),
        KeyBinding::new("right", ScrollRight, context),
        KeyBinding::new("ctrl-d", ScreenDown, context),
        KeyBinding::new("ctrl-u", ScreenUp, context),
        KeyBinding::new("space", ScreenDown, context),
        KeyBinding::new("shift-space", ScreenUp, context),
        KeyBinding::new("pagedown", ScreenDown, context),
        KeyBinding::new("pageup", ScreenUp, context),
        KeyBinding::new("d", NextPage, context),
        KeyBinding::new("u", PreviousPage, context),
        KeyBinding::new("g g", Top, context),
        KeyBinding::new("home", Top, context),
        KeyBinding::new("shift-g", Bottom, context),
        KeyBinding::new("end", Bottom, context),
        KeyBinding::new("+", ZoomIn, context),
        KeyBinding::new("shift-=", ZoomIn, context),
        KeyBinding::new("ctrl-=", ZoomIn, context),
        KeyBinding::new("-", ZoomOut, context),
        KeyBinding::new("ctrl--", ZoomOut, context),
        KeyBinding::new("=", FitWidth, context),
        KeyBinding::new("ctrl-0", FitWidth, context),
        KeyBinding::new("e", OpenError, context),
        KeyBinding::new("f", ToggleFollow, context),
        KeyBinding::new("escape", Escape, context),
        KeyBinding::new("r", Reload, context),
        KeyBinding::new("ctrl-/", ToggleKeys, context),
        KeyBinding::new("ctrl-j", LineDown, context),
        KeyBinding::new("ctrl-down", LineDown, context),
        KeyBinding::new("ctrl-k", LineUp, context),
        KeyBinding::new("ctrl-up", LineUp, context),
        KeyBinding::new("shift-j", SelectDown, context),
        KeyBinding::new("shift-down", SelectDown, context),
        KeyBinding::new("shift-k", SelectUp, context),
        KeyBinding::new("shift-up", SelectUp, context),
        KeyBinding::new("}", ParagraphDown, context),
        KeyBinding::new("shift-]", ParagraphDown, context),
        KeyBinding::new("{", ParagraphUp, context),
        KeyBinding::new("shift-[", ParagraphUp, context),
        KeyBinding::new("/", Search, context),
        KeyBinding::new("n", NextMatch, context),
        KeyBinding::new("shift-n", PreviousMatch, context),
        KeyBinding::new("alt-j", NextNote, context),
        KeyBinding::new("alt-down", NextNote, context),
        KeyBinding::new("alt-k", PreviousNote, context),
        KeyBinding::new("alt-up", PreviousNote, context),
        KeyBinding::new("]", NextNote, context),
        KeyBinding::new("[", PreviousNote, context),
        KeyBinding::new("tab", ToggleNotes, context),
        KeyBinding::new("ctrl-h", WidenNotes, context),
        KeyBinding::new("ctrl-left", WidenNotes, context),
        KeyBinding::new("ctrl-l", NarrowNotes, context),
        KeyBinding::new("ctrl-right", NarrowNotes, context),
        KeyBinding::new("p", ToggleDrawing, context),
    ]);
    // Bound after the keys above, these win over them in their mode. Enter
    // always comments the line of the cursor, or the lines selected;
    // shift-enter opens the comments already there.
    let cursor = Some("TypstViewer && !drawing && !choosing");
    cx.bind_keys([
        KeyBinding::new("enter", CommentLine, cursor),
        KeyBinding::new("shift-enter", ChooseComment, cursor),
    ]);
    let note = Some("TypstViewer && note");
    cx.bind_keys([
        KeyBinding::new("x", DeleteNote, note),
        KeyBinding::new("delete", DeleteNote, note),
        KeyBinding::new("y", YankNote, note),
    ]);
    let choosing = Some("TypstViewer && choosing");
    cx.bind_keys([
        KeyBinding::new("j", ChooseNext, choosing),
        KeyBinding::new("down", ChooseNext, choosing),
        KeyBinding::new("k", ChoosePrevious, choosing),
        KeyBinding::new("up", ChoosePrevious, choosing),
        KeyBinding::new("enter", EditChosen, choosing),
        KeyBinding::new("x", DeleteChosen, choosing),
        KeyBinding::new("delete", DeleteChosen, choosing),
    ]);
    let drawing = Some("TypstViewer && drawing");
    cx.bind_keys([
        KeyBinding::new("u", UndoStroke, drawing),
        KeyBinding::new("ctrl-z", UndoStroke, drawing),
        KeyBinding::new("enter", FinishDrawing, drawing),
        // The pen is for drawing: no lines selected meanwhile.
        KeyBinding::new("shift-j", NoAction {}, drawing),
        KeyBinding::new("shift-k", NoAction {}, drawing),
    ]);
}

struct Texture {
    /// Fingerprint of the page drawn.
    hash: u128,
    scale_milli: u32,
    image: Arc<RenderImage>,
}

/// Text highlighted for a moment: in yellow what was asked to be shown, in
/// pink what was just written, by an agent or in Zed.
struct Flash {
    /// Rectangles of pages, by page.
    parts: Vec<(usize, Vec<Rect>)>,
    color: Rgba,
    /// Its opacity at full strength.
    opacity: f32,
    /// Seconds at full strength before fading out.
    hold: f32,
    started: Instant,
}

impl Flash {
    /// Something asked to be shown.
    fn shown(page: usize, rects: Vec<Rect>) -> Self {
        Flash {
            parts: vec![(page, rects)],
            color: theme::yellow(),
            opacity: 0.25,
            hold: FLASH_HOLD,
            started: Instant::now(),
        }
    }

    /// Opacity factor: full, then fading out to nothing.
    fn strength(&self) -> f32 {
        fade(self.started, self.hold, FLASH_FADE)
    }
}

/// Rectangles of lines grown by `padding` on every side, without
/// overlapping: where two lines would, they share the space between them,
/// so that a highlight over several lines has no darker seam.
fn padded(rects: &[Rect], padding: f32) -> Vec<Rect> {
    let mut out: Vec<Rect> = rects
        .iter()
        .map(|rect| Rect {
            x: rect.x - padding,
            y: rect.y - padding,
            width: rect.width + 2.0 * padding,
            height: rect.height + 2.0 * padding,
        })
        .collect();
    for index in 1..out.len() {
        let (above, below) = (out[index - 1], out[index]);
        let side_by_side = above.x < below.right() && below.x < above.right();
        if side_by_side && above.y < below.y && above.bottom() > below.y {
            let middle = (above.bottom() + below.y) / 2.0;
            out[index - 1].height = middle - above.y;
            out[index].y = middle;
            out[index].height = below.bottom() - middle;
        }
    }
    out
}

fn fade(started: Instant, hold: f32, out: f32) -> f32 {
    let elapsed = started.elapsed().as_secs_f32();
    (1.0 - (elapsed - hold).max(0.0) / out).max(0.0)
}

/// What the text field at the bottom is open for.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Prompt {
    Search,
    /// The comment of a note; `fresh` when the note was made for it, and goes
    /// if the comment is left empty.
    Comment {
        note: u32,
        fresh: bool,
    },
}

/// A passing message in the status bar.
struct Notice {
    text: SharedString,
    since: Instant,
    error: bool,
}

/// A rectangle to fill over the pages, in canvas coordinates.
type Overlay = (Bounds<f32>, Rgba);

/// An edit waiting for its page to be drawn, to measure how long it took.
struct Awaited {
    page: usize,
    hash: u128,
    sent: Instant,
}

pub struct Viewer {
    focus_handle: FocusHandle,
    project: Project,
    compiler: Compiler,
    live: Live,
    /// The last document compiled without errors.
    snapshot: Option<Arc<Snapshot>>,
    pages: Vec<PageInfo>,
    /// The errors of the last compilation, if it failed.
    errors: Vec<Diagnostic>,
    /// A compilation has finished, with or without errors.
    compiled: bool,
    compiled_in: Option<Duration>,
    /// From typing in Zed to the page shown, for the last edit.
    latency: Option<Duration>,
    awaited: Option<Awaited>,
    pool: RenderPool,
    textures: HashMap<usize, Texture>,
    zoom: Zoom,
    /// Scroll offset currently shown, in logical pixels.
    scroll: Point<f32>,
    /// Offset smooth scrolling is heading to.
    target: Point<f32>,
    last_frame: Option<Instant>,
    /// Viewport of the last frame, used by actions between frames.
    viewport: (f32, f32),
    /// Where the pages were last painted, in window coordinates.
    canvas_bounds: Rc<Cell<Bounds<Pixels>>>,
    notice: Option<Notice>,
    flash: Option<Flash>,
    /// The line cursor, once the pages have text.
    cursor: Option<lines::Cursor>,
    /// The line cursor gliding to its line.
    glide: Option<lines::Glide>,
    /// Scroll to the edits made in Zed.
    follow: bool,
    /// Waiting for the text of the pages.
    pending_show: Option<ShowRequest>,
    pending_edit: Option<Edit>,
    editor: Editor,
    /// The text of each page, read in the background after each
    /// compilation, and kept by page fingerprint.
    texts: Vec<Option<Arc<PageText>>>,
    text_cache: HashMap<u128, Arc<PageText>>,
    mode: Mode,
    drag: Option<Drag>,
    input: Entity<TextInput>,
    prompt: Option<Prompt>,
    search: Option<search::Search>,
    store: Store,
    /// The notes of this document, with their passages kept up to date.
    notes: Vec<Note>,
    /// Where each note is on the pages.
    places: HashMap<u32, annotate::NotePlace>,
    /// The notes whose place changed since they were last written.
    moved_notes: bool,
    /// Their places will be written shortly.
    save_scheduled: bool,
    selected_note: Option<u32>,
    show_notes: bool,
    /// How wide the notes panel is, in times its text size.
    sidebar_ems: f32,
    /// Whether the edge of the notes panel is being dragged.
    resizing_sidebar: bool,
    /// The drawing being made while the pen is taken.
    drawing: Option<draw::Drawing>,
    /// The comments beside the line of the cursor, opened with shift-enter
    /// to change one.
    chooser: Option<annotate::Chooser>,
    /// What an agent highlighted to show it, until Escape.
    shown: Vec<shown::Shown>,
    /// Every key, shown with ctrl-/.
    show_keys: bool,
    _watcher: Option<notify::RecommendedWatcher>,
    notes_watcher: Option<notify::RecommendedWatcher>,
}

impl Viewer {
    fn new(
        project: Project,
        export_pdf: bool,
        mut requests: UnboundedReceiver<Incoming>,
        show: Option<ShowRequest>,
        editor: Editor,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let focus_handle = cx.focus_handle();
        window.focus(&focus_handle, cx);

        let (events, mut compiled) = unbounded::<Event>();
        let compiler = Compiler::spawn(project.clone(), export_pdf, events)
            .expect("cannot start the compiler thread");
        cx.spawn(async move |this, cx| {
            while let Some(first) = compiled.next().await {
                // Only the newest snapshot matters; errors and exports all do.
                let mut batch = vec![first];
                while let Ok(more) = compiled.try_recv() {
                    batch.push(more);
                }
                if this
                    .update(cx, |this, cx| this.accept_events(batch, cx))
                    .is_err()
                {
                    break;
                }
            }
        })
        .detach();

        let (results, mut rendered) = unbounded::<Rendered>();
        let workers = std::thread::available_parallelism()
            .map(|count| (count.get() / 2).clamp(1, 6))
            .unwrap_or(2);
        let pool = RenderPool::new(workers, results);
        cx.spawn(async move |this, cx| {
            while let Some(first) = rendered.next().await {
                // Take everything already finished to repaint once.
                let mut batch = vec![first];
                while let Ok(more) = rendered.try_recv() {
                    batch.push(more);
                }
                if this
                    .update(cx, |this, cx| this.accept_renders(batch, cx))
                    .is_err()
                {
                    break;
                }
            }
        })
        .detach();

        cx.spawn_in(window, async move |this, cx| {
            while let Some(Incoming { request, reply }) = requests.next().await {
                let response = this
                    .update_in(cx, |this, window, cx| this.handle(request, window, cx))
                    .unwrap_or_else(|_| Response::error("the viewer is closing"));
                reply.send(response).ok();
            }
        })
        .detach();

        let input = cx.new(TextInput::new);
        cx.subscribe_in(&input, window, Self::on_input).detach();
        // The notes moved by the last edits are written before the window
        // goes, rather than a second after.
        cx.on_app_quit(|this: &mut Self, cx| {
            this.save_positions(cx);
            async {}
        })
        .detach();

        let live = Live::start(project.root.clone(), compiler.sender());
        let watcher = Self::watch_files(&project, compiler.sender(), cx);
        let store = Store::new(&project.root, &project.main);
        let mut viewer = Self {
            focus_handle,
            project,
            compiler,
            live,
            snapshot: None,
            pages: Vec::new(),
            errors: Vec::new(),
            compiled: false,
            compiled_in: None,
            latency: None,
            awaited: None,
            pool,
            textures: HashMap::new(),
            zoom: Zoom::FitWidth,
            scroll: point(0.0, 0.0),
            target: point(0.0, 0.0),
            last_frame: None,
            viewport: (0.0, 0.0),
            canvas_bounds: Rc::default(),
            notice: None,
            flash: None,
            cursor: None,
            glide: None,
            follow: true,
            pending_show: show,
            pending_edit: None,
            editor,
            texts: Vec::new(),
            text_cache: HashMap::new(),
            mode: Mode::Normal,
            drag: None,
            input,
            prompt: None,
            search: None,
            store,
            notes: Vec::new(),
            places: HashMap::new(),
            moved_notes: false,
            save_scheduled: false,
            selected_note: None,
            show_notes: false,
            sidebar_ems: SIDEBAR_EMS,
            resizing_sidebar: false,
            drawing: None,
            chooser: None,
            shown: Vec::new(),
            show_keys: false,
            _watcher: watcher,
            notes_watcher: None,
        };
        viewer.load_notes(cx);
        viewer.watch_notes(cx);
        viewer
    }

    /// Compiles again whenever a file of the project changes on disk.
    fn watch_files(
        project: &Project,
        commands: std::sync::mpsc::Sender<Command>,
        cx: &mut Context<Self>,
    ) -> Option<notify::RecommendedWatcher> {
        let pdf = project.pdf_path();
        let (watcher, mut changes) = match watch::watch_tree(&project.root, vec![pdf]) {
            Ok(watching) => watching,
            Err(error) => {
                log::warn!("not watching {}: {error:#}", project.root.display());
                return None;
            }
        };
        let executor = cx.background_executor().clone();
        cx.background_executor()
            .spawn(async move {
                while let Some(mut paths) = changes.next().await {
                    // Saving often touches a file several times.
                    executor.timer(DISK_DELAY).await;
                    while let Ok(more) = changes.try_recv() {
                        paths.extend(more);
                    }
                    paths.sort();
                    paths.dedup();
                    if commands.send(Command::Disk(paths)).is_err() {
                        return;
                    }
                }
            })
            .detach();
        Some(watcher)
    }

    fn handle(
        &mut self,
        request: Request,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Response {
        match request {
            Request::Ping => Response::ok(),
            Request::Focus => {
                window.activate_window();
                Response::ok()
            }
            Request::Show {
                path,
                line,
                column,
                bytes,
            } => {
                // Zed keeps the focus: the preview follows along.
                self.pending_show = Some(ShowRequest {
                    path,
                    line,
                    column,
                    bytes,
                });
                self.run_pending(cx);
                Response::ok()
            }
            Request::Highlight {
                path,
                start,
                end,
                source,
                before,
                after,
                color,
                add,
            } => {
                let asked = shown::Asked {
                    path,
                    range: start..end,
                    source,
                    before,
                    after,
                    color,
                    add,
                };
                match self.highlight(asked, cx) {
                    Ok(()) => Response::ok(),
                    Err(error) => Response::error(error),
                }
            }
            Request::Includes { path } => {
                let path = std::fs::canonicalize(&path).unwrap_or(path);
                let included = path == self.project.main
                    || self
                        .snapshot
                        .as_ref()
                        .is_some_and(|snapshot| snapshot.files.id(&path).is_some());
                if included {
                    Response::ok()
                } else {
                    Response::error("not part of this document")
                }
            }
            Request::View => Response::with(self.view_report()),
        }
    }

    /// What is in view, for the agent: the page, and the source of the
    /// text in the middle of the window.
    fn view_report(&mut self) -> serde_json::Value {
        let layout = self.layout();
        let (page, fraction) = layout.locate(self.scroll.y + self.viewport.1 / 2.0);
        let mut report = serde_json::json!({
            "main": self.project.main.display().to_string(),
            "root": self.project.root.display().to_string(),
            "document": self.project.relative(&self.project.main),
            "page": page + 1,
            "pages": layout.page_count(),
            "errors": self.errors.iter().map(|error| error.summary(&self.project.root)).collect::<Vec<_>>(),
        });
        let y = fraction * self.pages.get(page).map_or(0.0, |page| page.height);
        if let Some(text) = self.page_text(page)
            && let Some(index) = text.char_at(0.0, y)
        {
            let line = &text.lines[text.line_of(index)];
            report["text"] = text.text(line.range.clone()).into();
            if let Some(place) = self.char_place(page, line.range.start) {
                report["source"] = format!(
                    "{}:{}:{}",
                    self.project.relative(&place.path),
                    place.line,
                    place.column
                )
                .into();
            }
        }
        if let Some(selection) = self.selection_report() {
            report["selection"] = selection;
        }
        report
    }

    /// What the user selected, with the keyboard or the mouse, or else the
    /// line under the line cursor: its text and where it is in the source.
    fn selection_report(&mut self) -> Option<serde_json::Value> {
        let (kind, (page, chars)) = match self.selection() {
            Some(selection) => ("selected", selection),
            None => ("line under the cursor", self.cursor_chars()?),
        };
        let text = self.page_text(page)?.text(chars.clone());
        let mut report = serde_json::json!({
            "what": kind,
            "page": page + 1,
            "text": text,
        });
        if let Some((id, bytes)) = self.source_of_chars(page, chars)
            && let Some(snapshot) = &self.snapshot
            && let (Some(from), Some(to)) = (
                snapshot.files.place(id, bytes.start),
                snapshot.files.place(id, bytes.end),
            )
        {
            let file = self.project.relative(&from.path);
            report["file"] = file.into();
            report["from"] = format!("{}:{}", from.line, from.column).into();
            report["to"] = format!("{}:{}", to.line, to.column).into();
        }
        Some(report)
    }

    fn layout(&self) -> Layout {
        Layout::new(&self.pages, self.zoom, self.viewport.0)
    }

    fn accept_events(&mut self, events: Vec<Event>, cx: &mut Context<Self>) {
        // Of several snapshots, only the newest is worth showing.
        let newest = events
            .iter()
            .rposition(|event| matches!(event, Event::Compiled(_)));
        for (index, event) in events.into_iter().enumerate() {
            match event {
                Event::Compiled(snapshot) if Some(index) == newest => {
                    self.accept_snapshot(snapshot, cx)
                }
                Event::Compiled(_) => {}
                Event::Failed {
                    errors,
                    compiled_in,
                } => {
                    if newest.is_none_or(|newest| index > newest) {
                        log::debug!("{} errors in {compiled_in:?}", errors.len());
                        self.errors = errors;
                        self.compiled = true;
                        self.compiled_in = Some(compiled_in);
                    }
                }
                Event::Exported(Err(error)) => self.show_notice(format!("PDF : {error}"), cx),
                Event::Exported(Ok((path, took))) => {
                    log::debug!("PDF written to {} in {took:?}", path.display());
                }
            }
        }
        cx.notify();
    }

    fn accept_snapshot(&mut self, snapshot: Arc<Snapshot>, cx: &mut Context<Self>) {
        log::debug!(
            "compilation {}: {} pages, {} changed, in {:?}",
            snapshot.generation,
            snapshot.pages.len(),
            snapshot.changed_pages(&self.pages).len(),
            snapshot.compiled_in
        );
        // Keep the same spot of the same page at the top of the window.
        let old = self.layout();
        let scroll = old.locate(self.scroll.y);
        let target = old.locate(self.target.y);
        let first = self.snapshot.is_none();

        let previous = self.snapshot.replace(snapshot.clone());
        let old_pages = std::mem::replace(&mut self.pages, snapshot.pages.clone());
        self.errors.clear();
        self.compiled = true;
        self.compiled_in = Some(snapshot.compiled_in);

        // Pictures of pages that are gone go too; the others stay on screen
        // until their new picture is ready.
        let count = self.pages.len();
        let removed: Vec<usize> = self
            .textures
            .keys()
            .copied()
            .filter(|page| *page >= count)
            .collect();
        for page in removed {
            if let Some(texture) = self.textures.remove(&page) {
                cx.drop_image(texture.image, None);
            }
        }

        if !first {
            let new = self.layout();
            self.scroll.y = new.y_of(scroll.0, scroll.1);
            self.target.y = new.y_of(target.0, target.1);
        }

        // The selection and the line cursor point into pages that may have
        // changed: a selection goes, the cursor stays at the same height.
        let page_changed = |page: usize| {
            old_pages.get(page).map(|info| info.hash) != self.pages.get(page).map(|info| info.hash)
        };
        let cursor_height = self
            .cursor
            .filter(|cursor| page_changed(cursor.page))
            .and_then(|_| self.cursor_spot())
            .map(|(page, _, y)| (page, y));
        if cursor_height.is_some() && matches!(self.mode, Mode::Line { .. }) {
            self.mode = Mode::Normal;
        }

        self.texts = self
            .pages
            .iter()
            .map(|page| self.text_cache.get(&page.hash).cloned())
            .collect();
        if let Some((page, y)) = cursor_height {
            self.put_cursor_at(page, y);
        }
        self.pending_edit = snapshot.edit.clone();
        match &previous {
            Some(previous) => {
                self.carry_notes(&previous.files, &snapshot.files, cx);
                self.carry_shown(&previous.files, &snapshot.files);
            }
            None => self.verify_notes(cx),
        }
        self.read_texts(cx);
        cx.notify();
    }

    /// Reads the text of the pages that do not have it yet, in the
    /// background.
    fn read_texts(&mut self, cx: &mut Context<Self>) {
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let missing: Vec<usize> = (0..self.pages.len())
            .filter(|page| self.texts.get(*page).is_some_and(Option::is_none))
            .collect();
        if missing.is_empty() {
            self.texts_ready(cx);
            return;
        }
        let task = cx.background_executor().spawn(async move {
            let started = Instant::now();
            let texts: Vec<(u128, Arc<PageText>)> = missing
                .into_iter()
                .map(|page| {
                    (
                        snapshot.pages[page].hash,
                        Arc::new(text::extract(&snapshot.document.pages()[page])),
                    )
                })
                .collect();
            log::debug!(
                "read the text of {} pages in {:?}",
                texts.len(),
                started.elapsed()
            );
            texts
        });
        cx.spawn(async move |this, cx| {
            let texts = task.await;
            this.update(cx, |this, cx| this.accept_texts(texts, cx))
                .ok();
        })
        .detach();
    }

    fn accept_texts(&mut self, texts: Vec<(u128, Arc<PageText>)>, cx: &mut Context<Self>) {
        for (hash, text) in texts {
            self.text_cache.insert(hash, text);
        }
        for (page, info) in self.pages.iter().enumerate() {
            if self.texts[page].is_none() {
                self.texts[page] = self.text_cache.get(&info.hash).cloned();
            }
        }
        // Forget the text of pages that no longer exist.
        let current: std::collections::HashSet<u128> =
            self.pages.iter().map(|page| page.hash).collect();
        self.text_cache.retain(|hash, _| current.contains(hash));
        if self.texts.iter().all(Option::is_some) {
            self.texts_ready(cx);
        }
    }

    /// The text of every page is known: what waited for it can be done.
    fn texts_ready(&mut self, cx: &mut Context<Self>) {
        self.place_notes(cx);
        self.place_shown();
        self.refresh_search();
        self.run_pending(cx);
        cx.notify();
    }

    /// Shows what was asked for, and follows the last edit, once the text
    /// of the pages is known.
    fn run_pending(&mut self, cx: &mut Context<Self>) {
        if self.snapshot.is_none() || self.texts.iter().any(Option::is_none) {
            return;
        }
        if let Some(edit) = self.pending_edit.take() {
            self.follow_edit(edit);
        }
        if let Some(show) = self.pending_show.take() {
            self.show_place(show, cx);
        }
        cx.notify();
    }

    /// Highlights in pink what the edit made in Zed wrote, character by
    /// character, or the spot where it took text out, and brings it into
    /// view when following. What an agent wrote, or a paste, is shown whole
    /// from its start rather than just its end.
    fn follow_edit(&mut self, edit: Edit) {
        let Some((page, rect)) = self.locate(&edit.path, edit.offset) else {
            return;
        };
        let written = self.written(&edit, page);
        if self.follow && self.drawing.is_none() && self.prompt.is_none() {
            let layout = self.layout();
            let long = edit.offset.saturating_sub(edit.start) >= WRITTEN_BYTES;
            match written.as_ref().and_then(|parts| parts.first()) {
                Some((first, rects)) if long => self.bring_into_view(*first, rects, &layout),
                _ => self.reveal(page, &rect, &layout),
            }
        }
        // Where text was only taken out, a thin mark, more opaque.
        let opacity = if written.is_some() { 0.25 } else { 0.6 };
        self.flash = Some(Flash {
            parts: written.unwrap_or_else(|| vec![(page, vec![rect])]),
            color: theme::pink(),
            opacity,
            hold: WRITTEN_HOLD,
            started: Instant::now(),
        });
        if let Some(sent) = edit.sent
            && let Some(info) = self.pages.get(page)
        {
            self.awaited = Some(Awaited {
                page,
                hash: info.hash,
                sent,
            });
        }
    }

    /// Where the characters an edit wrote show, page by page, one rectangle
    /// per line: the showing nearest to `near`, the page where it ends.
    /// Nothing for text taken out, or markup that shows no character.
    fn written(&self, edit: &Edit, near: usize) -> Option<Vec<(usize, Vec<Rect>)>> {
        if edit.start >= edit.offset {
            return None;
        }
        let snapshot = self.snapshot.as_ref()?;
        let id = snapshot.files.id(&edit.path)?;
        let texts = self.all_texts()?;
        annotate::find_source(id, edit.start..edit.offset, near, &snapshot.files, &texts)
            .filter(|parts| parts.iter().any(|(_, rects)| !rects.is_empty()))
    }

    /// Shows a place of a source file asked for by Zed.
    fn show_place(&mut self, show: ShowRequest, cx: &mut Context<Self>) {
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let path = std::fs::canonicalize(&show.path).unwrap_or(show.path.clone());
        let Some(id) = snapshot.files.id(&path) else {
            let name = file_name(&path);
            self.show_notice(format!("{name} n'est pas dans le document"), cx);
            return;
        };
        let offset = if show.bytes {
            snapshot.files.source_of(id).and_then(|source| {
                let lines = source.lines();
                let line = show
                    .line
                    .saturating_sub(1)
                    .min(lines.len_lines().saturating_sub(1));
                let range = lines.line_to_range(line)?;
                let mut at = (range.start + show.column.saturating_sub(1)).min(range.end);
                while !source.text().is_char_boundary(at) {
                    at -= 1;
                }
                Some(at)
            })
        } else {
            snapshot.files.offset_of(id, show.line, show.column)
        };
        let Some(offset) = offset else {
            return;
        };
        match self.locate(&path, offset) {
            Some((page, rect)) => {
                let line = self
                    .texts
                    .get(page)
                    .and_then(|text| text.as_ref())
                    .and_then(|text| {
                        let index = text.char_at(rect.x, rect.y + rect.height / 2.0)?;
                        Some(text.lines[text.line_of(index)].rect)
                    })
                    .unwrap_or(rect);
                self.show(page, vec![line]);
            }
            None => self.show_notice(
                format!(
                    "{}:{} n'apparaît pas dans le document",
                    file_name(&path),
                    show.line
                ),
                cx,
            ),
        }
    }

    /// Where a byte of a source file shows on the pages: the page, and a
    /// thin box at that spot. Of several places, the one nearest to the
    /// window.
    fn locate(&self, path: &Path, offset: usize) -> Option<(usize, Rect)> {
        let snapshot = self.snapshot.as_ref()?;
        let id = snapshot.files.id(path)?;
        let (span, inner) = snapshot.files.text_at(id, offset)?;
        let layout = self.layout();
        // The character at the offset, or the nearest before it. The same
        // text can show several times, even on one page, as a heading in
        // the outline: each showing has that character. The one nearest to
        // where its heading or figure was laid out wins, or else the one
        // nearest to the middle of the view.
        let center = snapshot
            .element_at(id, offset)
            .map(|(page, y)| layout.top(page) + y * layout.zoom)
            .unwrap_or(self.target.y + self.viewport.1 / 2.0);
        let key = |ch: &text::Char| (ch.offset > inner, inner.abs_diff(ch.offset));
        let candidates: Vec<(usize, text::Char)> = self
            .texts
            .iter()
            .enumerate()
            .filter_map(|(page, text)| Some((page, text.as_ref()?)))
            .flat_map(|(page, text)| {
                text.chars_of(span)
                    .iter()
                    .map(move |index| (page, text.chars[*index]))
            })
            .collect();
        let best = candidates.iter().map(|(_, ch)| key(ch)).min()?;
        let distance = |(page, ch): &(usize, text::Char)| {
            (layout.top(*page) + ch.rect.y * layout.zoom - center).abs()
        };
        let (page, ch) = candidates
            .into_iter()
            .filter(|(_, ch)| key(ch) == best)
            .min_by(|a, b| distance(a).total_cmp(&distance(b)))?;
        let x = if inner > ch.offset {
            ch.rect.right()
        } else {
            ch.rect.x
        };
        let rect = Rect {
            x: x - 0.75,
            width: 1.5,
            ..ch.rect
        };
        Some((page, rect))
    }

    /// The place in the source a character of a page comes from.
    fn char_place(&self, page: usize, index: usize) -> Option<Place> {
        let snapshot = self.snapshot.as_ref()?;
        let text = self.texts.get(page)?.as_ref()?;
        // Spaces put back between pieces of text have no source: take the
        // next character that has one.
        let ch = text.chars[index..]
            .iter()
            .chain(text.chars[..index].iter().rev())
            .find(|ch| !ch.span.is_detached())?;
        let (id, offset) = snapshot.files.offset(ch.span, ch.offset)?;
        snapshot.files.place(id, offset)
    }

    /// Shows a problem for a few seconds.
    fn show_notice(&mut self, text: impl Into<SharedString>, cx: &mut Context<Self>) {
        self.set_notice(text.into(), true, cx);
    }

    /// Shows that something was done, for a few seconds.
    fn show_info(&mut self, text: impl Into<SharedString>, cx: &mut Context<Self>) {
        self.set_notice(text.into(), false, cx);
    }

    fn set_notice(&mut self, text: SharedString, error: bool, cx: &mut Context<Self>) {
        self.notice = Some(Notice {
            text,
            since: Instant::now(),
            error,
        });
        self.notify_later(NOTICE_DURATION, cx);
        cx.notify();
    }

    /// Makes sure a frame is drawn after `delay`, for state that expires.
    fn notify_later(&self, delay: Duration, cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(delay).await;
            this.update(cx, |_, cx| cx.notify()).ok();
        })
        .detach();
    }

    /// Brings rectangles of `page` into view unless they already are, and
    /// highlights them for a moment.
    fn show(&mut self, page: usize, rects: Vec<Rect>) {
        let layout = self.layout();
        self.bring_into_view(page, &rects, &layout);
        self.flash = Some(Flash::shown(page, rects));
    }

    /// Scrolls to rectangles of `page` unless they are in view already: a
    /// third of the way down, where the eye looks first.
    fn bring_into_view(&mut self, page: usize, rects: &[Rect], layout: &Layout) {
        if rects.is_empty() {
            return;
        }
        let span = union(rects.iter().copied());
        let (_, height) = self.viewport;
        let top = layout.top(page) + span.y * layout.zoom;
        let bottom = layout.top(page) + span.bottom() * layout.zoom;
        let margin = SHOW_MARGIN.min(height / 4.0);
        let in_view = top >= self.target.y + margin && bottom <= self.target.y + height - margin;
        if !in_view {
            // Long spans are centred, and their top kept in view.
            let above = (height / 3.0)
                .min((height - (bottom - top)) / 2.0)
                .max(margin);
            self.target.y = top - above;
        }
        self.reveal_horizontally(page, &span, layout);
    }

    /// Scrolls just enough to keep a rectangle of `page` in view.
    fn reveal(&mut self, page: usize, rect: &Rect, layout: &Layout) {
        let (_, height) = self.viewport;
        let top = layout.top(page) + rect.y * layout.zoom;
        let bottom = layout.top(page) + rect.bottom() * layout.zoom;
        let margin = SHOW_MARGIN.min(height / 4.0);
        if top < self.target.y + margin {
            self.target.y = top - margin;
        } else if bottom > self.target.y + height - margin {
            self.target.y = bottom - height + margin;
        }
        self.reveal_horizontally(page, rect, layout);
    }

    fn reveal_horizontally(&mut self, page: usize, rect: &Rect, layout: &Layout) {
        let (width, _) = self.viewport;
        let left = layout.page_x(page, width, self.target.x) + rect.x * layout.zoom;
        let right = left + rect.width * layout.zoom;
        if left < 0.0 || right > width {
            self.target.x += left - SHOW_MARGIN.min(width / 4.0);
        }
    }

    /// e: opens Zed at the first error.
    fn open_error(&mut self, cx: &mut Context<Self>) {
        let place = self.errors.iter().find_map(|error| error.place.clone());
        match place {
            Some(place) => self.open_editor(&place, cx),
            None if self.errors.is_empty() => self.show_info("aucune erreur", cx),
            None => self.show_notice("l'erreur n'a pas d'emplacement", cx),
        }
    }

    fn open_editor(&mut self, place: &Place, cx: &mut Context<Self>) {
        log::debug!(
            "opening {}:{}:{}",
            place.path.display(),
            place.line,
            place.column
        );
        if let Err(error) = self.editor.open(&place.path, place.line, place.column) {
            self.show_notice(format!("{error:#}"), cx);
        }
    }

    /// The page under a window position, and the position on it in points.
    /// A position between pages belongs to the page above.
    fn page_point(&self, position: Point<Pixels>) -> (usize, f32, f32) {
        let layout = self.layout();
        let origin = self.canvas_bounds.get().origin;
        let content_y = self.scroll.y + f32::from(position.y - origin.y);
        let (page, _) = layout.locate(content_y);
        let (x, y) = self.point_on_page(position, page);
        (page, x, y)
    }

    /// A window position in points relative to `page`, even outside it.
    fn point_on_page(&self, position: Point<Pixels>, page: usize) -> (f32, f32) {
        let layout = self.layout();
        let origin = self.canvas_bounds.get().origin;
        let content_y = self.scroll.y + f32::from(position.y - origin.y);
        let screen_x =
            f32::from(position.x - origin.x) - layout.page_x(page, self.viewport.0, self.scroll.x);
        (
            screen_x / layout.zoom,
            (content_y - layout.top(page)) / layout.zoom,
        )
    }

    /// What a click at a point of a page leads to, as Typst's IDE sees it.
    fn jump_at(&self, page: usize, x: f32, y: f32) -> Option<Jump> {
        let snapshot = self.snapshot.as_ref()?;
        let position = PagedPosition {
            page: NonZeroUsize::new(page + 1)?,
            point: typst::layout::Point::new(
                typst::layout::Abs::pt(f64::from(x)),
                typst::layout::Abs::pt(f64::from(y)),
            ),
        };
        typst_ide::jump_from_click(&*snapshot.files, &*snapshot.document, &position)
    }

    /// A plain click on a link follows it.
    fn follow_link(&mut self, page: usize, x: f32, y: f32, cx: &mut Context<Self>) -> bool {
        match self.jump_at(page, x, y) {
            Some(Jump::Url(url)) => {
                let opened = std::process::Command::new("xdg-open")
                    .arg(url.as_str())
                    .stdin(std::process::Stdio::null())
                    .stdout(std::process::Stdio::null())
                    .stderr(std::process::Stdio::null())
                    .spawn();
                if opened.is_err() {
                    self.show_notice(format!("impossible d'ouvrir {}", url.as_str()), cx);
                }
                true
            }
            Some(Jump::Position(position)) => {
                let target = position.page.get() - 1;
                let y = position.point.y.to_pt() as f32;
                let rect = Rect {
                    x: position.point.x.to_pt() as f32,
                    y,
                    width: 1.0,
                    height: 12.0,
                };
                self.show(target, vec![rect]);
                cx.notify();
                true
            }
            _ => false,
        }
    }

    fn accept_renders(&mut self, batch: Vec<Rendered>, cx: &mut Context<Self>) {
        for rendered in batch {
            let Some(info) = self.pages.get(rendered.job.page) else {
                cx.drop_image(rendered.image, None);
                continue;
            };
            if let Some(awaited) = &self.awaited
                && awaited.page == rendered.job.page
                && awaited.hash == rendered.job.hash
            {
                let latency = awaited.sent.elapsed();
                log::info!(
                    "edit shown after {latency:?} (page drawn in {:?})",
                    rendered.took
                );
                self.latency = Some(latency);
                self.awaited = None;
            }
            // Even a picture of an older version of the page is closer to
            // the current one than an older still.
            let current = self.textures.get(&rendered.job.page);
            let newer = current
                .is_none_or(|texture| texture.hash != info.hash || rendered.job.hash == info.hash);
            if !newer {
                cx.drop_image(rendered.image, None);
                continue;
            }
            let texture = Texture {
                hash: rendered.job.hash,
                scale_milli: rendered.job.scale_milli,
                image: rendered.image,
            };
            if let Some(old) = self.textures.insert(rendered.job.page, texture) {
                cx.drop_image(old.image, None);
            }
        }
        cx.notify();
    }

    /// Goes to the top of the next page, or back to the top of the current
    /// page (the previous one when already at its top).
    fn move_pages(&mut self, delta: isize, cx: &mut Context<Self>) {
        let layout = self.layout();
        if layout.page_count() == 0 {
            return;
        }
        let page = layout.page_at_top(self.target.y);
        let past_top = self.target.y > layout.scroll_to_page(page) + 1.0;
        let destination = if delta < 0 && past_top {
            page.saturating_add_signed(delta + 1)
        } else {
            page.saturating_add_signed(delta)
        }
        .min(layout.page_count() - 1);
        self.target.y = layout.scroll_to_page(destination);
        cx.notify();
    }

    fn scroll_by(&mut self, dx: f32, dy: f32, cx: &mut Context<Self>) {
        self.target.x += dx;
        self.target.y += dy;
        cx.notify();
    }

    /// Changes the zoom while keeping the point at `anchor` (canvas
    /// coordinates) in place.
    fn set_zoom(&mut self, zoom: Zoom, anchor: (f32, f32), cx: &mut Context<Self>) {
        let old = self.layout();
        let scroll = old.locate(self.scroll.y + anchor.1);
        let target = old.locate(self.target.y + anchor.1);
        let ratio_x = (self.scroll.x + anchor.0) / old.content_width.max(1.0);

        self.zoom = match zoom {
            Zoom::Fixed(value) => Zoom::Fixed(value.clamp(MIN_ZOOM, MAX_ZOOM)),
            other => other,
        };
        let new = self.layout();
        self.scroll.y = new.y_of(scroll.0, scroll.1) - anchor.1;
        self.target.y = new.y_of(target.0, target.1) - anchor.1;
        self.scroll.x = ratio_x * new.content_width - anchor.0;
        self.target.x = self.scroll.x;
        cx.notify();
    }

    fn viewport_center(&self) -> (f32, f32) {
        (self.viewport.0 / 2.0, self.viewport.1 / 2.0)
    }

    fn zoom_by(&mut self, factor: f32, anchor: (f32, f32), cx: &mut Context<Self>) {
        let current = self.layout().zoom;
        self.set_zoom(Zoom::Fixed(current * factor), anchor, cx);
    }

    fn on_scroll(&mut self, event: &ScrollEvent, window: &mut Window, cx: &mut Context<Self>) {
        let delta = event.delta.pixel_delta(px(WHEEL_LINE));
        let (dx, dy) = (f32::from(delta.x), f32::from(delta.y));
        if event.modifiers.control {
            let origin = self.canvas_bounds.get().origin;
            let anchor = (
                f32::from(event.position.x - origin.x),
                f32::from(event.position.y - origin.y),
            );
            self.zoom_by(ZOOM_STEP.powf(dy / WHEEL_LINE), anchor, cx);
            return;
        }
        match event.delta {
            // Touchpads report exact distances: follow the fingers.
            ScrollDelta::Pixels(_) => {
                self.scroll.x -= dx;
                self.scroll.y -= dy;
                self.target = self.scroll;
            }
            // Wheel notches animate like the keyboard.
            ScrollDelta::Lines(_) => {
                self.target.x -= dx;
                self.target.y -= dy;
            }
        }
        window.refresh();
        cx.notify();
    }

    /// Escape: steps back one level, from the most specific state. Putting
    /// the pen down keeps the drawing: `x` then deletes it.
    fn escape(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.show_keys {
            self.show_keys = false;
        } else if self.chooser.is_some() {
            self.chooser = None;
        } else if self.drawing.is_some() {
            self.finish_drawing(window, cx);
        } else if !self.shown.is_empty() {
            self.shown.clear();
        } else if !matches!(self.mode, Mode::Normal) {
            self.mode = Mode::Normal;
        } else if self.selected_note.is_some() {
            self.selected_note = None;
        } else if self.search.is_some() {
            self.search = None;
        } else if self.show_notes {
            self.show_notes = false;
        }
        cx.notify();
    }

    /// The size of the text of the notes panel, in pixels: that of the
    /// pages' text. Fitting the width, the pages get smaller with the panel
    /// beside them, and the panel with them: the zoom they get with a panel
    /// as wide as `sidebar_ems` times its text is found at once, from the
    /// window's width.
    fn sidebar_text(&self, window_width: f32) -> f32 {
        let zoom = match self.zoom {
            Zoom::Fixed(zoom) => zoom,
            Zoom::FitWidth => {
                (window_width - 2.0 * crate::layout::MARGIN)
                    / (self.widest_page() + self.sidebar_ems * BODY_TEXT)
            }
        };
        (BODY_TEXT * zoom).clamp(TEXT_MIN, TEXT_MAX)
    }

    /// The size of the pages' text, in pixels, the pages `pages_width`
    /// pixels wide: for what is written beside them.
    fn text_size(&self, pages_width: f32) -> f32 {
        let zoom = match self.zoom {
            Zoom::Fixed(zoom) => zoom,
            Zoom::FitWidth => (pages_width - 2.0 * crate::layout::MARGIN) / self.widest_page(),
        };
        (BODY_TEXT * zoom).clamp(TEXT_MIN, TEXT_MAX)
    }

    fn widest_page(&self) -> f32 {
        self.pages.iter().map(|page| page.width).fold(1.0, f32::max)
    }

    /// Makes the notes panel `width` pixels wide, within bounds: its text
    /// stays the size of the pages' text, at the zoom they get beside it.
    fn set_sidebar_width(&mut self, width: f32, window_width: f32) {
        let width = width.clamp(
            SIDEBAR_WIDTH_MIN,
            (window_width - PAGES_WIDTH_MIN).max(SIDEBAR_WIDTH_MIN),
        );
        self.sidebar_ems = width / self.text_size(window_width - width);
    }

    /// ctrl-h and ctrl-l: the edge of the notes panel to the left, the
    /// panel wider, or to the right.
    fn move_sidebar_edge(&mut self, left: bool, window: &Window, cx: &mut Context<Self>) {
        if !self.show_notes {
            return;
        }
        let window_width = f32::from(window.viewport_size().width);
        let width = self.sidebar_text(window_width) * self.sidebar_ems;
        let step = if left { SIDEBAR_STEP } else { -SIDEBAR_STEP };
        self.set_sidebar_width(width + step, window_width);
        cx.notify();
    }

    /// The edge of the notes panel dragged with the mouse.
    fn on_window_mouse_move(
        &mut self,
        event: &MouseMoveEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.resizing_sidebar {
            return;
        }
        if event.pressed_button != Some(MouseButton::Left) {
            self.resizing_sidebar = false;
            return;
        }
        let window_width = f32::from(window.viewport_size().width);
        self.set_sidebar_width(window_width - f32::from(event.position.x), window_width);
        cx.notify();
    }

    /// Takes the size of the window, keeping the same spot at the top when
    /// a resize changes the zoom.
    fn set_viewport(&mut self, viewport: (f32, f32)) {
        if viewport == self.viewport {
            return;
        }
        let width_changed = viewport.0 != self.viewport.0;
        if width_changed && self.zoom == Zoom::FitWidth && self.viewport.0 > 0.0 {
            let old = self.layout();
            let scroll = old.locate(self.scroll.y);
            let target = old.locate(self.target.y);
            self.viewport = viewport;
            let new = self.layout();
            self.scroll.y = new.y_of(scroll.0, scroll.1);
            self.target.y = new.y_of(target.0, target.1);
        } else {
            self.viewport = viewport;
        }
    }

    /// Moves the shown offset towards the target and keeps both in range.
    fn advance_scroll(&mut self, layout: &Layout, window: &mut Window) {
        let (max_x, max_y) = layout.max_scroll(self.viewport.0, self.viewport.1);
        self.target.x = self.target.x.clamp(0.0, max_x);
        self.target.y = self.target.y.clamp(0.0, max_y);

        // A long jump skips the pages in between, which would only be
        // rendered to fly past: just the last screen slides.
        let height = self.viewport.1;
        let distance = self.target.y - self.scroll.y;
        if distance.abs() > 2.0 * height {
            self.scroll.y = self.target.y - distance.signum() * height;
        }

        let now = Instant::now();
        let elapsed = self
            .last_frame
            .map(|last| now.duration_since(last).as_secs_f32().min(0.1))
            .unwrap_or(1.0 / 60.0);
        let step = 1.0 - (-SCROLL_RATE * elapsed).exp();
        let mut moving = false;
        for (shown, target) in [
            (&mut self.scroll.x, self.target.x),
            (&mut self.scroll.y, self.target.y),
        ] {
            if (target - *shown).abs() < 0.5 {
                *shown = target;
            } else {
                *shown += (target - *shown) * step;
                moving = true;
            }
        }
        self.scroll.x = self.scroll.x.clamp(0.0, max_x);
        self.scroll.y = self.scroll.y.clamp(0.0, max_y);

        if moving {
            self.last_frame = Some(now);
            window.request_animation_frame();
        } else {
            self.last_frame = None;
        }
    }

    /// Asks for the pages around the viewport at the window's resolution.
    /// `scale_factor` is the number of device pixels per logical pixel.
    fn request_renders(
        &mut self,
        layout: &Layout,
        visible: Range<usize>,
        scale_factor: f32,
        cx: &mut Context<Self>,
    ) {
        let Some(snapshot) = self.snapshot.clone() else {
            return;
        };
        let page_count = layout.page_count().min(snapshot.document.pages().len());
        let wanted_scale = |page: usize| {
            // Device pixels per point, lowered if the page would exceed the
            // texture size limit.
            let (width, height) = layout.size(page);
            let fit = MAX_TEXTURE_SIDE / (width.max(height) * scale_factor);
            quantize_scale(layout.zoom * scale_factor * fit.min(1.0))
        };

        let visible = visible.start.min(page_count)..visible.end.min(page_count);
        let before = visible.start.saturating_sub(PRELOAD_PAGES)..visible.start;
        let after = visible.end..(visible.end + PRELOAD_PAGES).min(page_count);
        // The page being edited first, then the others in view.
        let edited = self
            .awaited
            .as_ref()
            .map(|awaited| awaited.page)
            .filter(|page| visible.contains(page));
        let order = edited
            .into_iter()
            .chain(visible.clone().filter(|page| Some(*page) != edited))
            .chain(after)
            .chain(before.rev());
        let jobs: Vec<_> = order
            .filter_map(|page| {
                let scale_milli = wanted_scale(page);
                let hash = self.pages[page].hash;
                let up_to_date = self.textures.get(&page).is_some_and(|texture| {
                    texture.hash == hash && texture.scale_milli == scale_milli
                });
                (!up_to_date).then(|| {
                    (
                        Job {
                            page,
                            hash,
                            scale_milli,
                        },
                        snapshot.document.pages()[page].clone(),
                    )
                })
            })
            .collect();
        if !jobs.is_empty() {
            self.pool.request(jobs);
        }

        // Free textures of pages far from the viewport.
        let keep = visible.start.saturating_sub(KEEP_PAGES)..visible.end + KEEP_PAGES;
        let far: Vec<usize> = self
            .textures
            .keys()
            .copied()
            .filter(|page| !keep.contains(page))
            .collect();
        for page in far {
            if let Some(texture) = self.textures.remove(&page) {
                cx.drop_image(texture.image, None);
            }
        }
    }

    /// A rectangle of `page`, in points, on screen relative to the page
    /// canvas, grown by `padding` points on each side.
    fn screen_rect(&self, layout: &Layout, page: usize, rect: &Rect, padding: f32) -> Bounds<f32> {
        let zoom = layout.zoom;
        let x = layout.page_x(page, self.viewport.0, self.scroll.x) + (rect.x - padding) * zoom;
        let y = layout.top(page) - self.scroll.y + (rect.y - padding) * zoom;
        Bounds::new(
            point(x, y),
            size(
                (rect.width + 2.0 * padding) * zoom,
                (rect.height + 2.0 * padding) * zoom,
            ),
        )
    }

    /// Everything painted over the pages, from bottom to top: notes, search
    /// matches and what was asked for.
    fn overlays(
        &self,
        layout: &Layout,
        visible: &Range<usize>,
        window: &mut Window,
    ) -> Vec<Overlay> {
        let mut overlays = Vec::new();
        self.note_overlays(layout, visible, &mut overlays);
        self.shown_overlays(layout, visible, &mut overlays);
        self.match_overlays(layout, visible, &mut overlays);
        if let Some(flash) = &self.flash {
            let strength = flash.strength();
            if strength > 0.0 {
                for (page, rects) in &flash.parts {
                    if *page >= layout.page_count() {
                        continue;
                    }
                    for rect in padded(rects, LINE_PADDING) {
                        overlays.push((
                            self.screen_rect(layout, *page, &rect, 0.0),
                            flash.color.opacity(flash.opacity * strength),
                        ));
                    }
                }
                window.request_animation_frame();
            }
        }
        overlays
    }

    /// The page in the middle of the view, beside the file name.
    fn status_text(&self, layout: &Layout) -> String {
        if layout.page_count() == 0 {
            return String::new();
        }
        let (page, _) = layout.locate(self.scroll.y + self.viewport.1 / 2.0);
        format!("page {} / {}", page + 1, layout.page_count())
    }

    /// Whether the preview follows the typing, and how fast it is.
    /// Where the text comes from, for the status bar: its words, its colour,
    /// and whether it is live, which a dot says, full or hollow.
    fn live_text(&self) -> (String, Rgba, bool) {
        let timing = match (self.latency, self.compiled_in) {
            (Some(latency), _) => format!("  {} ms", latency.as_millis()),
            (None, Some(compiled)) => format!("  {} ms", compiled.as_millis()),
            _ => String::new(),
        };
        let follow = if self.follow {
            ""
        } else {
            "  ·  suivi coupé"
        };
        if self.live.connected.load(Ordering::Relaxed) > 0 {
            (format!("direct{timing}{follow}"), theme::green(), true)
        } else {
            (
                format!("enregistrement{timing}{follow}"),
                theme::overlay0(),
                false,
            )
        }
    }

    /// What is going on, for the status bar: a drawing, or a search.
    fn mode_text(&self) -> Option<(SharedString, Rgba)> {
        if self.drawing.is_some() {
            return Some(("dessin".into(), theme::red()));
        }
        self.search_text().map(|text| (text, theme::peach()))
    }

    /// The problem to show in the status bar: the first error, then passing
    /// notices.
    fn message(&mut self) -> Option<(SharedString, Rgba)> {
        if self
            .notice
            .as_ref()
            .is_some_and(|notice| notice.since.elapsed() >= NOTICE_DURATION)
        {
            self.notice = None;
        }
        if let Some(error) = self.errors.iter().find(|error| error.error) {
            let more = match self.errors.len() {
                1 => String::new(),
                count => format!("  (+{})", count - 1),
            };
            let text = format!("✗ {}{more}", error.summary(&self.project.root));
            return Some((text.into(), theme::red()));
        }
        let notice = self.notice.as_ref()?;
        let color = if notice.error {
            theme::red()
        } else {
            theme::green()
        };
        Some((notice.text.clone(), color))
    }

    fn key_context(&self) -> KeyContext {
        let mut context = KeyContext::default();
        context.add(KEY_CONTEXT);
        if self.drawing.is_some() {
            context.add("drawing");
            return context;
        }
        if self.chooser.is_some() {
            context.add("choosing");
            return context;
        }
        match &self.mode {
            Mode::Line { .. } => context.add("selecting"),
            Mode::Normal if self.selected_note.is_some() => context.add("note"),
            Mode::Normal => {}
        }
        context
    }

    fn on_input(
        &mut self,
        _: &Entity<TextInput>,
        event: &InputEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let text = self.input.read(cx).text().to_string();
        match (self.prompt, event) {
            (Some(Prompt::Search), InputEvent::Changed) => self.update_search(&text, cx),
            (Some(Prompt::Search), InputEvent::Submitted) => {
                self.close_prompt(window, cx);
                self.finish_search(cx);
            }
            (Some(Prompt::Search), InputEvent::Cancelled) => {
                self.close_prompt(window, cx);
                self.cancel_search(cx);
            }
            (Some(Prompt::Comment { note, fresh }), InputEvent::Submitted) => {
                self.close_prompt(window, cx);
                if fresh {
                    // Enter goes on to the line of the cursor again.
                    self.selected_note = None;
                }
                if fresh && text.trim().is_empty() {
                    self.remove_note(note, cx);
                } else {
                    self.save_comment(note, &text, cx);
                }
            }
            (Some(Prompt::Comment { note, fresh }), InputEvent::Cancelled) => {
                self.close_prompt(window, cx);
                if fresh {
                    self.selected_note = None;
                    self.remove_note(note, cx);
                }
            }
            _ => {}
        }
    }

    fn open_prompt(
        &mut self,
        prompt: Prompt,
        text: String,
        placeholder: &'static str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.prompt = Some(prompt);
        // Comments are written as in Vim; a search is typed plainly.
        let vim = matches!(prompt, Prompt::Comment { .. });
        self.input
            .update(cx, |input, cx| input.set_text(text, placeholder, vim, cx));
        let focus = self.input.read(cx).focus_handle().clone();
        window.focus(&focus, cx);
        cx.notify();
    }

    fn close_prompt(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.prompt = None;
        self.input.update(cx, |input, _| input.close());
        window.focus(&self.focus_handle, cx);
        cx.notify();
    }

    /// The field at the bottom, its text `text` pixels high, as the pages'.
    fn render_prompt(&self, prompt: Prompt, text: f32) -> impl IntoElement {
        let label = match prompt {
            Prompt::Search => "/".to_string(),
            Prompt::Comment { note, .. } => format!("Note {note}"),
        };
        div()
            .h(px(text * INPUT_LINES))
            .flex_none()
            .w_full()
            .px(px(text * 0.85))
            .flex()
            .items_center()
            .gap(px(text * 0.8))
            .text_size(px(text))
            .line_height(px(text * 1.4))
            .bg(theme::base())
            .border_t_1()
            .border_color(theme::surface0())
            .text_color(theme::text())
            .child(div().flex_none().text_color(theme::sapphire()).child(label))
            .child(self.input.clone())
    }

    /// What the window shows before there are pages: the compilation going
    /// on, or what stops it.
    fn render_placeholder(&self) -> impl IntoElement {
        let (title, details): (String, Vec<String>) = if !self.compiled {
            (
                format!("Compilation de {}…", self.project.main_name()),
                Vec::new(),
            )
        } else if self.errors.is_empty() {
            ("Le document n'a aucune page.".into(), Vec::new())
        } else {
            (
                format!("{} ne compile pas encore", self.project.main_name()),
                self.errors
                    .iter()
                    .take(8)
                    .map(|error| error.summary(&self.project.root))
                    .collect(),
            )
        };
        div()
            .absolute()
            .inset_0()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap_2()
            .px_8()
            .text_color(theme::subtext0())
            .child(div().text_color(theme::text()).child(title))
            .children(
                details
                    .into_iter()
                    .map(|line| div().text_sm().text_color(theme::red()).child(line)),
            )
    }
}

impl Render for Viewer {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let viewport = window.viewport_size();
        let sidebar_text = self
            .show_notes
            .then(|| self.sidebar_text(f32::from(viewport.width)));
        let sidebar = sidebar_text.map_or(0.0, |text| text * self.sidebar_ems);
        let pages_width = (f32::from(viewport.width) - sidebar).max(1.0);
        // The field at the bottom writes as large as the pages' text.
        let input_text = self.text_size(pages_width);
        let input = if self.prompt.is_some() {
            input_text * INPUT_LINES
        } else {
            self.chooser_height(input_text)
        };
        self.set_viewport((
            pages_width,
            (f32::from(viewport.height) - STATUS_HEIGHT - input).max(1.0),
        ));
        let layout = self.layout();
        self.advance_scroll(&layout, window);

        let visible = layout.visible_pages(self.scroll.y, self.scroll.y + self.viewport.1);
        self.request_renders(&layout, visible.clone(), window.scale_factor(), cx);

        let pages: Vec<(Bounds<f32>, Option<Arc<RenderImage>>)> = visible
            .clone()
            .map(|page| {
                let (width, height) = layout.size(page);
                let origin = point(
                    layout.page_x(page, self.viewport.0, self.scroll.x),
                    layout.top(page) - self.scroll.y,
                );
                let bounds = Bounds::new(origin, size(width, height));
                (
                    bounds,
                    self.textures
                        .get(&page)
                        .map(|texture| texture.image.clone()),
                )
            })
            .collect();
        self.keep_cursor_in_view();
        let overlays = self.overlays(&layout, &visible, window);
        let marks = self.marks(&layout, &visible, window);
        let inks = self.inks(&layout, &visible);
        let drawing = self.drawing.is_some();
        let empty = layout.page_count() == 0;

        let status = self.status_text(&layout);
        let (live, live_color, is_live) = self.live_text();
        let mode = self.mode_text();
        let message = self.message();
        let canvas_bounds = self.canvas_bounds.clone();

        let pages_area = div()
            .id("viewer")
            .relative()
            .flex_1()
            .h_full()
            .overflow_hidden()
            .track_focus(&self.focus_handle)
            .key_context(self.key_context())
            .on_action(
                cx.listener(|this, _: &ScrollDown, _, cx| this.scroll_by(0.0, LINE_STEP, cx)),
            )
            .on_action(cx.listener(|this, _: &ScrollUp, _, cx| this.scroll_by(0.0, -LINE_STEP, cx)))
            .on_action(
                cx.listener(|this, _: &ScrollLeft, _, cx| this.scroll_by(-LINE_STEP, 0.0, cx)),
            )
            .on_action(
                cx.listener(|this, _: &ScrollRight, _, cx| this.scroll_by(LINE_STEP, 0.0, cx)),
            )
            .on_action(cx.listener(|this, _: &ScreenDown, _, cx| {
                let step = this.viewport.1 * 0.9;
                this.scroll_by(0.0, step, cx)
            }))
            .on_action(cx.listener(|this, _: &ScreenUp, _, cx| {
                let step = this.viewport.1 * 0.9;
                this.scroll_by(0.0, -step, cx)
            }))
            .on_action(cx.listener(|this, _: &NextPage, _, cx| this.move_pages(1, cx)))
            .on_action(cx.listener(|this, _: &PreviousPage, _, cx| this.move_pages(-1, cx)))
            .on_action(cx.listener(|this, _: &Top, _, cx| {
                this.target.y = 0.0;
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &Bottom, _, cx| {
                this.target.y = f32::MAX;
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &ZoomIn, _, cx| {
                let anchor = this.viewport_center();
                this.zoom_by(ZOOM_STEP, anchor, cx)
            }))
            .on_action(cx.listener(|this, _: &ZoomOut, _, cx| {
                let anchor = this.viewport_center();
                this.zoom_by(1.0 / ZOOM_STEP, anchor, cx)
            }))
            .on_action(cx.listener(|this, _: &FitWidth, _, cx| {
                let anchor = this.viewport_center();
                this.set_zoom(Zoom::FitWidth, anchor, cx)
            }))
            .on_action(cx.listener(|this, _: &OpenError, _, cx| this.open_error(cx)))
            .on_action(cx.listener(|this, _: &ToggleFollow, _, cx| {
                this.follow = !this.follow;
                let text = if this.follow {
                    "l'aperçu suit la saisie"
                } else {
                    "l'aperçu ne suit plus la saisie"
                };
                this.show_info(text, cx);
            }))
            .on_action(cx.listener(|this, _: &Escape, window, cx| this.escape(window, cx)))
            .on_action(cx.listener(|this, _: &ToggleKeys, _, cx| {
                this.show_keys = !this.show_keys;
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &Reload, _, cx| {
                this.compiler.send(Command::Reload);
                this.show_info("relecture des fichiers", cx);
            }))
            .on_action(cx.listener(|this, _: &SelectDown, _, cx| this.select_line(true, cx)))
            .on_action(cx.listener(|this, _: &SelectUp, _, cx| this.select_line(false, cx)))
            .on_action(cx.listener(|this, _: &LineDown, _, cx| this.move_line(true, cx)))
            .on_action(cx.listener(|this, _: &LineUp, _, cx| this.move_line(false, cx)))
            .on_action(cx.listener(|this, _: &ParagraphDown, _, cx| this.move_paragraph(true, cx)))
            .on_action(cx.listener(|this, _: &ParagraphUp, _, cx| this.move_paragraph(false, cx)))
            .on_action(
                cx.listener(|this, _: &CommentLine, window, cx| this.comment_cursor(window, cx)),
            )
            .on_action(
                cx.listener(|this, _: &ChooseComment, window, cx| this.choose_comment(window, cx)),
            )
            .on_action(cx.listener(|this, _: &ChooseNext, _, cx| this.step_chosen(true, cx)))
            .on_action(cx.listener(|this, _: &ChoosePrevious, _, cx| this.step_chosen(false, cx)))
            .on_action(cx.listener(|this, _: &EditChosen, window, cx| this.edit_chosen(window, cx)))
            .on_action(cx.listener(|this, _: &DeleteChosen, _, cx| this.delete_chosen(cx)))
            .on_action(cx.listener(|this, _: &Search, window, cx| this.open_search(window, cx)))
            .on_action(cx.listener(|this, _: &NextMatch, _, cx| this.step_match(true, cx)))
            .on_action(cx.listener(|this, _: &PreviousMatch, _, cx| this.step_match(false, cx)))
            .on_action(cx.listener(|this, _: &NextNote, _, cx| this.step_note(true, cx)))
            .on_action(cx.listener(|this, _: &PreviousNote, _, cx| this.step_note(false, cx)))
            .on_action(cx.listener(|this, _: &WidenNotes, window, cx| {
                this.move_sidebar_edge(true, window, cx)
            }))
            .on_action(cx.listener(|this, _: &NarrowNotes, window, cx| {
                this.move_sidebar_edge(false, window, cx)
            }))
            .on_action(cx.listener(|this, _: &ToggleNotes, _, cx| {
                this.show_notes = !this.show_notes;
                cx.notify();
            }))
            .on_action(cx.listener(|this, _: &DeleteNote, _, cx| this.delete_note(cx)))
            .on_action(cx.listener(|this, _: &YankNote, _, cx| this.yank_note(cx)))
            .on_action(
                cx.listener(|this, _: &ToggleDrawing, window, cx| this.toggle_drawing(window, cx)),
            )
            .on_action(cx.listener(|this, _: &UndoStroke, _, cx| this.undo_stroke(cx)))
            .on_action(
                cx.listener(|this, _: &FinishDrawing, window, cx| this.finish_drawing(window, cx)),
            )
            .when(drawing, |area| area.cursor_crosshair())
            .on_scroll(cx.listener(Self::on_scroll))
            .on_mouse_down(MouseButton::Left, cx.listener(Self::on_mouse_down))
            .on_mouse_move(cx.listener(Self::on_mouse_move))
            .on_mouse_up(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .on_mouse_up_out(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .child(
                canvas(
                    move |bounds, _, _| canvas_bounds.set(bounds),
                    move |bounds, (), window, _| {
                        let on_screen = |rect: Bounds<f32>| {
                            Bounds::new(
                                point(
                                    bounds.origin.x + px(rect.origin.x),
                                    bounds.origin.y + px(rect.origin.y),
                                ),
                                size(px(rect.size.width), px(rect.size.height)),
                            )
                        };
                        window.with_content_mask(Some(ContentMask { bounds }), |window| {
                            for (page, image) in pages {
                                let page_bounds = on_screen(page);
                                window.paint_quad(fill(page_bounds, theme::page()));
                                if let Some(image) = image {
                                    window
                                        .paint_image(
                                            page_bounds,
                                            page_bounds,
                                            Corners::default(),
                                            image,
                                            0,
                                            false,
                                        )
                                        .ok();
                                }
                            }
                            for (rect, color) in overlays {
                                window.paint_quad(fill(on_screen(rect), color));
                            }
                            for (rect, color, radius) in marks {
                                window.paint_quad(
                                    fill(on_screen(rect), color).corner_radii(px(radius)),
                                );
                            }
                            for ink in &inks {
                                draw::paint_ink(window, ink, bounds.origin);
                            }
                        });
                    },
                )
                .size_full(),
            )
            .when(empty, |area| area.child(self.render_placeholder()))
            .when(self.show_keys, |area| {
                area.child(self.render_keys(keys::keys_text(input_text, pages_width)))
            });

        div()
            .size_full()
            .flex()
            .flex_col()
            .bg(theme::desk())
            .font_family(theme::UI_FONT)
            // The edge of the notes panel follows the mouse anywhere in the
            // window while dragged.
            .on_mouse_move(cx.listener(Self::on_window_mouse_move))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|this, _, _, _| this.resizing_sidebar = false),
            )
            .child(
                div()
                    .flex_1()
                    .min_h_0()
                    .w_full()
                    .flex()
                    .flex_row()
                    .child(pages_area)
                    .children(sidebar_text.map(|text| self.render_sidebar(text, &layout, cx))),
            )
            .children(
                self.prompt
                    .map(|prompt| self.render_prompt(prompt, input_text).into_any_element())
                    .or_else(|| self.render_chooser(input_text)),
            )
            .child(
                div()
                    .h(px(STATUS_HEIGHT))
                    .flex_none()
                    .w_full()
                    .px_3()
                    .flex()
                    .items_center()
                    .gap_4()
                    .bg(theme::mantle())
                    .border_t_1()
                    .border_color(theme::surface0())
                    .text_sm()
                    .text_color(theme::subtext0())
                    // Two sides as wide as each other: the page is in the
                    // middle of the bar.
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .items_center()
                            .gap_4()
                            .child(
                                div()
                                    .flex_none()
                                    .flex()
                                    .items_center()
                                    .gap(px(LIVE_DOT))
                                    .text_color(live_color)
                                    // A small dot, full when live, else hollow.
                                    .child(div().size(px(LIVE_DOT)).rounded_full().map(|dot| {
                                        if is_live {
                                            dot.bg(live_color)
                                        } else {
                                            dot.border_1().border_color(live_color)
                                        }
                                    }))
                                    .child(live),
                            )
                            .children(mode.map(|(text, color)| {
                                div().flex_none().text_color(color).child(text)
                            }))
                            .children(message.map(|(message, color)| {
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .truncate()
                                    .text_color(color)
                                    .child(message)
                            })),
                    )
                    .child(div().flex_none().text_color(theme::text()).child(status))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .justify_end()
                            .text_color(theme::text())
                            .child(div().truncate().child(self.project.main_name())),
                    ),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_highlighted_together_meet_without_overlapping() {
        let line = |y: f32, width: f32| Rect {
            x: 10.0,
            y,
            width,
            height: 10.0,
        };
        // 1 point apart, grown by 1.5: they would overlap by 2.
        let rects = padded(&[line(0.0, 100.0), line(11.0, 40.0)], 1.5);
        assert_eq!(rects[0].y, -1.5);
        assert_eq!(rects[0].bottom(), 10.5);
        assert_eq!(rects[1].y, 10.5);
        assert_eq!(rects[1].bottom(), 22.5);
        assert_eq!(rects[1].width, 43.0);
        // Far apart, each keeps all its padding.
        let rects = padded(&[line(0.0, 100.0), line(30.0, 100.0)], 1.5);
        assert_eq!((rects[0].bottom(), rects[1].y), (11.5, 28.5));
    }
}
