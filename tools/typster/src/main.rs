//! typster: a live preview of Typst documents edited in Zed.
//!
//! The document is compiled in memory as it is typed, from the texts Zed
//! sends to its language server (see [`relay`]), and drawn page by page.

mod anchor;
mod compiler;
mod document;
mod editor;
mod input;
mod ipc;
mod layout;
mod live;
mod mcp;
mod notes;
mod project;
mod relay;
mod render;
mod sketch;
mod text;
mod theme;
mod viewer;
mod vim;
mod warm;
mod watch;
mod world;

use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::time::{Duration, Instant};

use anyhow::{Context as _, Result, anyhow, bail};
use clap::{Parser, Subcommand};

use crate::compiler::{Event, Session};
use crate::editor::Editor;
use crate::ipc::Request;
use crate::project::Project;

#[derive(Parser)]
#[command(
    name = "typster",
    version,
    about = "Live preview of Typst documents edited in Zed",
    args_conflicts_with_subcommands = true
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Subcommands>,

    #[command(flatten)]
    open: OpenArgs,
}

#[derive(clap::Args)]
struct OpenArgs {
    /// A file of the document to show; `main.typ` here by default. If a
    /// window already shows the document, that window is used.
    file: Option<PathBuf>,

    #[command(flatten)]
    project: ProjectArgs,

    /// Once open, show where this place of FILE is (LINE:COLUMN, from 1).
    #[arg(long, value_name = "LINE:COLUMN")]
    at: Option<String>,

    /// The column of --at counts bytes, as Zed's task variables do.
    #[arg(long, hide = true)]
    bytes: bool,

    /// Command that opens a place of a source file; %f is the file, %l the
    /// line and %c the column, in characters.
    #[arg(long, env = "TYPSTER_EDITOR", default_value = Editor::DEFAULT)]
    editor: String,

    /// Do not write the PDF next to the main file.
    #[arg(long)]
    no_pdf: bool,
}

#[derive(clap::Args, Clone)]
struct ProjectArgs {
    /// The main file of the document; by default the file above that
    /// includes or imports this one, or else the nearest `main.typ` above.
    #[arg(long)]
    main: Option<PathBuf>,

    /// The root of the project, from which absolute paths are resolved;
    /// the git repository by default, or else the directory holding every
    /// file of the document.
    #[arg(long)]
    root: Option<PathBuf>,
}

#[derive(Subcommand)]
enum Subcommands {
    /// Show a place of a source file in the window of its document, opening
    /// one in the background if needed. Meant for a Zed task:
    /// `typster show "$ZED_FILE" "$ZED_ROW" "$ZED_COLUMN"`.
    Show {
        file: PathBuf,
        /// From 1.
        line: usize,
        /// From 1, in bytes as Zed counts them.
        column: usize,
        /// The column counts characters instead.
        #[arg(long)]
        chars: bool,
    },
    /// Run the server the agent reads the notes from (MCP, on stdio).
    Mcp {
        /// The project; by default the one of the typster windows open (the
        /// one holding the current directory, or else the latest), or else
        /// the git repository of the current directory.
        #[arg(long)]
        root: Option<PathBuf>,
    },
    /// Compile once, write the PDF and print the problems.
    Compile {
        file: PathBuf,
        #[command(flatten)]
        project: ProjectArgs,
        /// Where to write the PDF; next to the main file by default.
        #[arg(long, short)]
        output: Option<PathBuf>,
    },
    /// Measure how long each step takes: compiling, compiling again after an
    /// edit, drawing the pages, writing the PDF.
    Bench {
        file: PathBuf,
        #[command(flatten)]
        project: ProjectArgs,
        /// How many edits to time.
        #[arg(long, default_value_t = 20)]
        edits: usize,
        /// Pixels per point when drawing pages.
        #[arg(long, default_value_t = 2.0)]
        scale: f32,
        /// Write what Typst did during the last edit to this file, in
        /// Chrome's trace format (Perfetto, chrome://tracing).
        #[arg(long)]
        timings: Option<PathBuf>,
    },
    /// Print the text of a page, line by line, as the viewer reads it, with
    /// where each line comes from.
    Text {
        file: PathBuf,
        /// From 1.
        page: usize,
        #[command(flatten)]
        project: ProjectArgs,
        /// Print where each match of this text is instead.
        #[arg(long)]
        find: Option<String>,
    },
    /// Draw a page to a PNG file.
    Render {
        file: PathBuf,
        /// From 1.
        page: usize,
        out: PathBuf,
        #[command(flatten)]
        project: ProjectArgs,
        /// Pixels per point.
        #[arg(long, default_value_t = 2.0)]
        scale: f32,
    },
}

fn main() -> ExitCode {
    let mut args: Vec<OsString> = std::env::args_os().collect();
    // Run as `tinymist`, or as `typster relay`: Zed's language server. This
    // is checked before anything else, so that no option of typster gets in
    // the way of tinymist's.
    let called = args
        .first()
        .and_then(|first| Path::new(first).file_name())
        .map(OsStr::to_os_string);
    let relay_args = if called.as_deref() == Some(OsStr::new("tinymist")) {
        Some(args.split_off(1))
    } else if args.get(1).is_some_and(|arg| arg == "relay") {
        Some(args.split_off(2))
    } else {
        None
    };
    if let Some(relay_args) = relay_args {
        env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("warn")).init();
        return match relay::run(relay_args) {
            Ok(code) => code,
            Err(error) => {
                eprintln!("typster relay: {error:#}");
                ExitCode::FAILURE
            }
        };
    }

    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("warn,zbus=error"))
        .init();
    let cli = Cli::parse();
    let result = match cli.command {
        Some(Subcommands::Show {
            file,
            line,
            column,
            chars,
        }) => show(&file, line, column, !chars),
        Some(Subcommands::Mcp { root }) => root
            .as_deref()
            .map(project::canonical)
            .transpose()
            .and_then(mcp::run),
        Some(Subcommands::Compile {
            file,
            project,
            output,
        }) => compile(&file, &project, output.as_deref()),
        Some(Subcommands::Bench {
            file,
            project,
            edits,
            scale,
            timings,
        }) => bench(&file, &project, edits, scale, timings.as_deref()),
        Some(Subcommands::Text {
            file,
            page,
            project,
            find,
        }) => print_text(&file, &project, page, find.as_deref()),
        Some(Subcommands::Render {
            file,
            page,
            out,
            project,
            scale,
        }) => render_page(&file, &project, page, &out, scale),
        None => open(cli.open),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("typster: {error:#}");
            ExitCode::FAILURE
        }
    }
}

fn locate(file: &Path, project: &ProjectArgs) -> Result<Project> {
    Project::locate(file, project.main.as_deref(), project.root.as_deref())
}

/// `LINE:COLUMN`, both from 1.
fn parse_place(text: &str) -> Result<(usize, usize)> {
    let (line, column) = text.split_once(':').unwrap_or((text, "1"));
    let number = |value: &str| {
        value
            .trim()
            .parse::<usize>()
            .with_context(|| format!("expected LINE:COLUMN, got {text:?}"))
    };
    Ok((number(line)?, number(column)?))
}

/// Opens the window of a document, or hands over to the one already
/// showing it.
fn open(args: OpenArgs) -> Result<()> {
    let file = match args.file {
        Some(file) => file,
        None if Path::new(project::MAIN_NAME).is_file() => PathBuf::from(project::MAIN_NAME),
        None => bail!(
            "no {} here: give the file to show (see typster --help)",
            project::MAIN_NAME
        ),
    };
    let project = locate(&file, &args.project)?;
    let editor = Editor::new(&args.editor)?;
    let show = args
        .at
        .as_deref()
        .map(parse_place)
        .transpose()?
        .map(|(line, column)| -> Result<viewer::ShowRequest> {
            Ok(viewer::ShowRequest {
                path: project::canonical(&file)?,
                line,
                column,
                bytes: args.bytes,
            })
        })
        .transpose()?;
    let socket = ipc::socket_path(&project.main);
    viewer::run(viewer::Options {
        project,
        socket,
        show,
        editor,
        export_pdf: !args.no_pdf,
    })
}

/// Zed's "show me here": reaches the window of the document, or starts one
/// in the background and returns at once, so that Zed never waits.
fn show(file: &Path, line: usize, column: usize, bytes: bool) -> Result<()> {
    let path = project::canonical(file)?;
    let project = Project::locate(&path, None, None)?;
    let request = Request::Show {
        path: path.clone(),
        line,
        column,
        bytes,
    };
    if let Some(socket) = ipc::viewer_for(&path, &project.main) {
        return expect_ok(ipc::send(&socket, &request)?);
    }
    // The window of the document may not have compiled the file yet.
    let socket = ipc::socket_path(&project.main);
    if ipc::send(&socket, &Request::Ping).is_ok() {
        return expect_ok(ipc::send(&socket, &request)?);
    }

    start_window(&path, &socket, Some((line, column, bytes)))?;
    Ok(())
}

/// Opens the window of `project`, the document of `path`, in the background
/// unless it is open. Returns whether it opened one.
fn open_quietly(path: &Path, project: &Project) -> Result<bool> {
    let socket = ipc::socket_path(&project.main);
    if ipc::viewer_for(path, &project.main).is_some() || ipc::send(&socket, &Request::Ping).is_ok()
    {
        return Ok(false);
    }
    let mut window = start_window(path, &socket, None)?;
    // The relay lives on with Zed: it collects the window once closed, which
    // would otherwise stay as a zombie process until then.
    std::thread::spawn(move || window.wait());
    Ok(true)
}

/// The program a window is started with. An installed typster starts the one
/// installed now: the relay was started with Zed, maybe before a rebuild
/// changed it. A development build starts itself.
fn window_program() -> Result<PathBuf> {
    let me = std::env::current_exe()?;
    if !me.starts_with("/nix/store") {
        return Ok(me);
    }
    let path = std::env::var_os("PATH").unwrap_or_default();
    let installed = std::env::split_paths(&path)
        .map(|directory| directory.join("typster"))
        .find(|candidate| candidate.is_file())
        .and_then(|candidate| std::fs::canonicalize(candidate).ok())
        .filter(|found| found.starts_with("/nix/store"));
    Ok(installed.unwrap_or(me))
}

/// Starts a window on `path`, at a line and column if given, detached from
/// this process.
fn start_window(
    path: &Path,
    socket: &Path,
    at: Option<(usize, usize, bool)>,
) -> Result<std::process::Child> {
    // The window's own output goes next to its socket, for debugging.
    if let Some(directory) = socket.parent() {
        std::fs::create_dir_all(directory).ok();
    }
    let log = File::create(socket.with_extension("log"))?;
    let mut command = Command::new(window_program()?);
    command.arg(path);
    if let Some((line, column, bytes)) = at {
        command.arg("--at").arg(format!("{line}:{column}"));
        if bytes {
            command.arg("--bytes");
        }
    }
    command
        .stdin(Stdio::null())
        .stdout(log.try_clone()?)
        .stderr(log)
        // Its own process group: closing the terminal does not close it.
        .process_group(0)
        .spawn()
        .context("cannot start the viewer")
}

fn expect_ok(response: ipc::Response) -> Result<()> {
    if response.ok {
        Ok(())
    } else {
        bail!(
            response
                .error
                .unwrap_or_else(|| "the viewer refused".into())
        )
    }
}

/// Compiles, and returns the document or prints the errors.
fn compile_document(session: &mut Session) -> Result<std::sync::Arc<document::Snapshot>> {
    match session.compile() {
        Event::Compiled(snapshot) => Ok(snapshot),
        Event::Failed { errors, .. } => {
            for error in &errors {
                print_diagnostic(error);
            }
            bail!("the document does not compile")
        }
        Event::Exported(_) => Err(anyhow!("unexpected export")),
    }
}

fn print_diagnostic(diagnostic: &document::Diagnostic) {
    let kind = if diagnostic.error { "error" } else { "warning" };
    match &diagnostic.place {
        Some(place) => eprintln!(
            "{kind}: {}:{}:{}: {}",
            place.path.display(),
            place.line,
            place.column,
            diagnostic.message
        ),
        None => eprintln!("{kind}: {}", diagnostic.message),
    }
    for hint in &diagnostic.hints {
        eprintln!("  hint: {hint}");
    }
}

fn milliseconds(duration: Duration) -> String {
    format!("{:.1} ms", duration.as_secs_f64() * 1000.0)
}

fn compile(file: &Path, project: &ProjectArgs, output: Option<&Path>) -> Result<()> {
    let project = locate(file, project)?;
    let output = output.map_or_else(|| project.pdf_path(), Path::to_path_buf);
    let mut session = Session::new(project)?;
    let snapshot = compile_document(&mut session)?;
    for warning in &snapshot.warnings {
        print_diagnostic(warning);
    }
    let (path, took) =
        compiler::export_pdf(&snapshot.document, &output).map_err(|error| anyhow!(error))?;
    println!(
        "{} pages compiled in {}, PDF written to {} in {}",
        snapshot.pages.len(),
        milliseconds(snapshot.compiled_in),
        path.display(),
        milliseconds(took)
    );
    Ok(())
}

/// The middle of a sorted list of durations.
fn median(times: &mut [Duration]) -> Duration {
    times.sort();
    times.get(times.len() / 2).copied().unwrap_or_default()
}

/// Times each step of the way from a keystroke to the page on screen.
fn bench(
    file: &Path,
    project: &ProjectArgs,
    edits: usize,
    scale: f32,
    timings: Option<&Path>,
) -> Result<()> {
    let project = locate(file, project)?;
    // The file given is the one typed in.
    let edited = project::canonical(file)?;

    let started = Instant::now();
    let mut session = Session::new(project.clone())?;
    println!(
        "fonts loaded            {}",
        milliseconds(started.elapsed())
    );

    let snapshot = compile_document(&mut session)?;
    println!(
        "first compilation       {}  ({} pages)",
        milliseconds(snapshot.compiled_in),
        snapshot.pages.len()
    );
    let again = compile_document(&mut session)?;
    println!(
        "same text again         {}",
        milliseconds(again.compiled_in)
    );

    // Typing: a word added in a paragraph of the file, one key at a
    // time, as Zed sends it.
    let original = session
        .text(&edited)
        .ok_or_else(|| anyhow!("cannot read {}", edited.display()))?;
    let at = typing_spot(&original);
    let mut compile_times = Vec::new();
    let mut render_times = Vec::new();
    let mut changed_pages = Vec::new();
    let mut text = original.clone();
    let mut previous = again.pages.clone();
    let word = "lorem ";
    for step in 0..edits {
        let ch = word.chars().nth(step % word.len()).unwrap_or('x');
        let offset = at + text[at..].len() - original[at..].len();
        text.insert(offset, ch);
        session.set_text(&edited, text.clone());
        let timings = timings.filter(|_| step + 1 == edits);
        if timings.is_some() {
            typst_timing::enable();
        }
        let started = Instant::now();
        let snapshot = compile_document(&mut session)?;
        compile_times.push(started.elapsed());
        if let Some(path) = timings {
            typst_timing::disable();
            let out = std::fs::File::create(path)?;
            typst_timing::export_json(out, |_| (String::new(), 0)).map_err(|e| anyhow!(e))?;
        }
        let changed = snapshot.changed_pages(&previous);
        changed_pages.push(changed.len());
        // The pages that changed are drawn again, in parallel in the
        // viewer: the slowest one counts.
        let slowest = changed
            .iter()
            .map(|page| {
                let started = Instant::now();
                render::rasterize(&snapshot.document.pages()[*page], scale);
                started.elapsed()
            })
            .max()
            .unwrap_or_default();
        render_times.push(slowest);
        previous = snapshot.pages.clone();
    }
    if edits > 0 {
        let pages = changed_pages.iter().sum::<usize>() as f64 / edits as f64;
        let compile_median = median(&mut compile_times);
        let render_median = median(&mut render_times);
        println!(
            "compilation after a key {}  (median of {edits}, max {})",
            milliseconds(compile_median),
            milliseconds(*compile_times.last().unwrap_or(&Duration::ZERO))
        );
        println!(
            "pages drawn again       {}  (median, {pages:.1} pages changed per key)",
            milliseconds(render_median)
        );
        println!(
            "key to picture          {}  (median, without the relay and the upload)",
            milliseconds(compile_median + render_median)
        );

        // Each compilation starts from the previous document: the pages
        // must be those of a compilation from scratch of the same text.
        let mut fresh = Session::new(project)?;
        fresh.set_text(&edited, text.clone());
        let scratch = compile_document(&mut fresh)?;
        let warm = compile_document(&mut session)?;
        let draw = |snapshot: &document::Snapshot| -> Vec<u128> {
            snapshot
                .document
                .pages()
                .iter()
                .map(|page| typst::utils::hash128(&render::rasterize(page, 1.0)))
                .collect()
        };
        let different = draw(&scratch)
            .iter()
            .zip(draw(&warm))
            .filter(|(a, b)| **a != *b)
            .count()
            + scratch.pages.len().abs_diff(warm.pages.len());
        println!(
            "same as from scratch    {}",
            if different == 0 {
                format!("yes, {} pages", warm.pages.len())
            } else {
                format!("NO, {different} pages differ")
            }
        );
    }

    let snapshot = compile_document(&mut session)?;
    let mut page_times: Vec<Duration> = snapshot
        .document
        .pages()
        .iter()
        .map(|page| {
            let started = Instant::now();
            render::rasterize(page, scale);
            started.elapsed()
        })
        .collect();
    let total: Duration = page_times.iter().sum();
    println!(
        "drawing a page          {}  (median at {scale}x, {} for all)",
        milliseconds(median(&mut page_times)),
        milliseconds(total)
    );
    let started = Instant::now();
    let texts: Vec<_> = snapshot
        .document
        .pages()
        .iter()
        .map(text::extract)
        .collect();
    println!(
        "reading the text        {}  (all pages, {} characters)",
        milliseconds(started.elapsed()),
        texts.iter().map(|text| text.chars.len()).sum::<usize>()
    );
    let started = Instant::now();
    let bytes = typst_pdf::pdf(&snapshot.document, &typst_pdf::PdfOptions::default())
        .map_err(|_| anyhow!("the PDF export failed"))?;
    println!(
        "PDF export              {}  ({} KB)",
        milliseconds(started.elapsed()),
        bytes.len() / 1024
    );
    Ok(())
}

/// Where to type in a text for the measurements: the middle of the longest
/// line of plain prose, after a space.
fn typing_spot(text: &str) -> usize {
    let mut best = (0, text.len());
    let mut offset = 0;
    for line in text.split_inclusive('\n') {
        let markup = [
            '#', '$', '(', ')', '[', ']', '{', '}', '"', '<', '>', '@', '*', '_', '`',
        ];
        let prose = !line.trim_start().starts_with(['=', '/', '-', '+'])
            && !line.contains(markup)
            && line.trim().len() > best.0;
        let mut middle = line.len() / 2;
        while !line.is_char_boundary(middle) {
            middle += 1;
        }
        if prose && let Some(space) = line[middle..].find(' ') {
            best = (line.trim().len(), offset + middle + space + 1);
        }
        offset += line.len();
    }
    best.1.min(text.len())
}

fn page_index(snapshot: &document::Snapshot, page: usize) -> Result<usize> {
    page.checked_sub(1)
        .filter(|index| *index < snapshot.pages.len())
        .ok_or_else(|| {
            anyhow!(
                "page {page} does not exist, the document has {} pages",
                snapshot.pages.len()
            )
        })
}

fn print_text(file: &Path, project: &ProjectArgs, page: usize, find: Option<&str>) -> Result<()> {
    let project = locate(file, project)?;
    let root = project.root.clone();
    let mut session = Session::new(project)?;
    let snapshot = compile_document(&mut session)?;
    let index = page_index(&snapshot, page)?;
    let started = Instant::now();
    let text = text::extract(&snapshot.document.pages()[index]);
    let elapsed = started.elapsed();
    let source = |char_index: usize| {
        let ch = text.chars[char_index..]
            .iter()
            .find(|ch| !ch.span.is_detached())?;
        let (id, offset) = snapshot.files.offset(ch.span, ch.offset)?;
        let place = snapshot.files.place(id, offset)?;
        Some(format!(
            "{}:{}:{}",
            place
                .path
                .strip_prefix(&root)
                .unwrap_or(&place.path)
                .display(),
            place.line,
            place.column
        ))
    };
    match find {
        Some(query) => {
            let query = text::fold_str(query);
            let match_case = query.iter().any(|ch| ch.is_uppercase());
            for range in text.find(&query, match_case) {
                let rects = text.rects(range.clone());
                let first = rects[0];
                println!(
                    "x {:7.2} y {:7.2}  {} line(s)  {:?}  {}",
                    first.x,
                    first.y,
                    rects.len(),
                    text.text(range.clone()),
                    source(range.start).unwrap_or_default()
                );
            }
        }
        None => {
            for line in &text.lines {
                let rect = line.rect;
                println!(
                    "y {:7.2} h {:5.2} x {:7.2} w {:7.2}  {:<24}  {}",
                    rect.y,
                    rect.height,
                    rect.x,
                    rect.width,
                    source(line.range.start).unwrap_or_default(),
                    text.text(line.range.clone())
                );
            }
            for element in &text.elements {
                let rect = element.rect;
                println!(
                    "element {:<10} x {:7.2} y {:7.2} w {:7.2} h {:7.2}",
                    element.kind, rect.x, rect.y, rect.width, rect.height
                );
            }
        }
    }
    eprintln!("read in {}", milliseconds(elapsed));
    Ok(())
}

fn render_page(
    file: &Path,
    project: &ProjectArgs,
    page: usize,
    out: &Path,
    scale: f32,
) -> Result<()> {
    let project = locate(file, project)?;
    let mut session = Session::new(project)?;
    let snapshot = compile_document(&mut session)?;
    let index = page_index(&snapshot, page)?;
    let started = Instant::now();
    let (width, height, pixels) = render::rasterize(&snapshot.document.pages()[index], scale);
    let elapsed = started.elapsed();
    // typst-render gives premultiplied pixels; pages are opaque, so they
    // are the same as straight ones.
    image::RgbaImage::from_raw(width, height, pixels)
        .context("typst-render returned a buffer of the wrong size")?
        .save(out)
        .with_context(|| format!("cannot write {}", out.display()))?;
    println!(
        "page {page}: {width}x{height} px in {}",
        milliseconds(elapsed)
    );
    Ok(())
}
