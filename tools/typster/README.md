# typster

Live preview of the Typst documents edited in Zed. typster compiles the
document itself, in memory, with the Typst 0.15 crates, and draws the pages
with `typst-render`: the window shows the same frames the PDF is made of. The
text comes straight from Zed as it is typed, before any save, through a relay
in front of tinymist. A keystroke is on screen in about 10 ms in a short
document, 60 ms in a 150-page thesis. The PDF is written next to the main file
in the background.

Notes can be left on the document: highlighted passages with a comment, and
freehand drawings. They are anchored in the source and follow the edits, and
an MCP server gives them to the agent in Zed, with pictures of the drawings.

## Usage

```sh
typster                       # the document of ./main.typ
typster chapitres/deux.typ    # the document that file belongs to
typster show main.typ 42 7    # show line 42, column 7 (bytes, as Zed counts)
```

The main file is found among the `.typ` files of the directories above the
file: the one that includes or imports it, directly or through others (a
`main.typ`, or else the one using the most files), or else the nearest
`main.typ` above, or else the file itself; `--main` chooses it. The project
root is the git repository, or else the directory holding every file the
document uses (`--root`). Each document
has one window, reached through a socket under `$XDG_RUNTIME_DIR/typster/`:
running `typster` again raises it, and `typster show` scrolls it to the place
and highlights the line for a moment, without taking the focus. With no window
open, `show` opens one in the background, whose output goes to a `.log` file
next to the socket.

## In Zed

Home Manager installs typster with Zed (`home_manager/zed/`):

- typster provides a `tinymist` command. Zed's Typst extension starts the
  first `tinymist` on the PATH, so it starts `typster relay`, which starts the
  real tinymist and passes every message along unchanged. On the way, it reads
  the opened and changed texts and sends them to the typster windows that
  show those files. Neither Zed, nor the extension, nor tinymist is changed.
  Without the relay (another editor, or Zed closed), typster watches the files
  on disk.
- The first time Zed opens a file of a document, the relay opens its window,
  so that opening a Typst project in Zed brings its preview up. A Hyprland
  rule (`home_manager/hyprland/rules.nix`) keeps the keyboard in Zed. Once
  closed with `q`, the window stays closed until Zed starts again, or until a
  Typst file is saved (`ctrl-s`): saving opens the window of its document
  whenever it is not open. `TYPSTER_AUTO_OPEN=0` in the environment of Zed
  turns off opening with the files, not with saving. Files of packages opened
  by going to a definition never open a window.
- The task "typster : montre-moi ici" runs `typster show` at the cursor. It is
  bound to `ctrl-alt-t` in Typst files, and to `space t` in Vim's normal mode.
- `e` in the window opens Zed at the first error (`zeditor %f:%l:%c`;
  `--editor` or `TYPSTER_EDITOR` change it). Nothing else leads from the
  pages to the source: the text is written by agents, not by hand.

While text is typed, the window follows it: the page where it is shows, and
what changed is highlighted in pink in the text, character by character, then
fades out. A word an agent changed in a paragraph is that word only; where
text was only taken out, a thin pink mark shows the spot. Text written at
once, by an agent or a paste, shows whole from its start. A heading typed in
leads to the heading, not to its copy in the outline. `f` turns this off and
on.

When the document does not compile, the last good pages stay on screen and
the status bar shows the first error in red; `e` opens it in Zed.

## Keys

| Keys | Action |
| --- | --- |
| `j` `k` `h` `l`, arrows | Scroll |
| `ctrl-d` `ctrl-u`, `space` `shift-space`, page keys | One screen down or up |
| `d` `u` | Next page, start of this page or the previous one |
| `g g` `G`, `home` `end` | Start or end of the document |
| `+` `-`, `ctrl` + wheel | Zoom around the centre or the pointer |
| `=`, `ctrl-0` | Fit the width, and follow window resizes |
| `/`, then `n` `N` | Search, then next and previous match (case counts once the search has a capital; spaces, line breaks and hyphenation do not) |
| `ctrl-j` `ctrl-k`, `}` `{` | Move the line cursor, the dot always in the margin of a line in view: next or previous line, paragraph, across pages (a click puts it on a line; when scrolling takes it off the window, it comes back on the line in the middle). A formula, a table, a figure or an image is one step, taken whole |
| `J` `K` | Move the line cursor selecting the lines from where it was, within the page; `}` `{` then go to the end or start of a paragraph, `ctrl-j` `ctrl-k` or `Escape` let go |
| `Enter` | Comment the line of the cursor, or the lines selected, whatever comments are there already: type the comment, `Enter` again to keep it (left empty, the note goes). The field edits as Vim, in a monospaced font: it opens in insert mode with a blinking bar, `Escape` goes to normal mode with a blinking block (motions, `d` `c` `y` with motions and text objects, `x` `p` `u` `ctrl-r`, `v`…), `Escape` again drops a new note |
| `shift-Enter` | The comments beside the line of the cursor (or the lines selected): a single one opens in the field to be changed; several are listed at the bottom, `j` `k` choose, `Enter` opens the one chosen, `x` deletes it, `Escape` closes the list |
| `alt-j` `alt-k` (or `]` `[`) | The line cursor to the next or previous line with a note, across pages, the note taken (a click on a mark does the same for its note) |
| `x` / `y` on a note taken | Delete it / copy it |
| `tab` | The notes on the screen, as scrolled, in their order on the pages: each its dot, its number and its comment, those on the line of the cursor (or the lines selected) lit in their colour; its text is the size of the pages' text |
| `ctrl-h` `ctrl-l` | Move the edge of the list of notes to the left or right, the list wider or narrower (the mouse drags it too) |
| `p` | Take the pen to draw with the mouse; `p` again or `Enter` put it down and ask for the drawing's comment, which it always has (left empty, the drawing goes). A drawing stays on the page it was begun on |
| `u`, `ctrl-z` while drawing | Remove the last stroke |
| `e` | Open the first error in Zed |
| `f` | Follow the typing, or not |
| `r` | Read the files on disk again |
| `Escape` | Step back: the keys, the list of comments, the drawing, what the agent highlighted, the selection, the note, the search |
| `ctrl-/` | Every key, over the pages, until `ctrl-/` or `Escape` |

## Notes

A comment shows as a mark in the right margin, beside its lines: a dot beside
one line, a bar beside several; in the colour of the line cursor for the
user's, in violet for those the agent leaves through the MCP server, unless it
gives them a colour (red, orange, green… or `#rrggbb`), as for colour codes
the user sets. The dots are the line cursor's, and a bar is such a dot drawn
out from the first line to the last, as the cursor's when selecting. Marks
that would overlap go side by side, so that several comments on one line stay
apart. The text itself is never tinted, and no box pops up over the pages:
the comments are read in the list (`tab`). A click on a mark puts the line
cursor on the first line of its note and takes it.

Notes live in `.typster/notes.json` at the project root, with the pictures of
the drawings in `.typster/images/`. A `.gitignore` there keeps them out of
git; remove it to share the notes. Each note keeps its file, byte range, line and the quoted
text, with some text before and after:

- An edit before a note moves it; an edit inside it keeps what is left. If
  the passage was replaced wholesale, the note is looked for again by its
  quote and context, and marked as detached if it is gone.
- A passage shown several times (in the outline and as the heading, or in a
  `#for` loop) shows where it was noted.
- A drawing on text is anchored to the words under it; on a figure, table or
  equation, to that element; elsewhere, to the nearest line. It moves with
  what it is anchored to.

Several windows and the MCP server share the file under a lock, and each
window reloads it when it changes.

## MCP server

`typster mcp` serves on stdio the notes and the window of the project the
user works on: the one given with `--root`, or else that of the typster
window open (the one holding the current directory, or else the latest
opened), or else the git repository of the current directory.

| Tool | What it does |
| --- | --- |
| `list_notes` | The notes with their places, comments and pictures |
| `get_note` | One note, with the source lines around its passage |
| `add_note` | Leaves a comment of the agent's on a passage of a source file, violet or in a colour given: from and to as `current_view` gives the selection or the line of the cursor (a source line is often a whole paragraph), or else lines, or a passage of them |
| `edit_note` | Changes the comment of any note, or the colour of its mark |
| `delete_note` | Deletes any note |
| `renumber_notes` | Numbers all the notes again from 1 without the gaps left by deleted ones, in reading order (page, then place on the page); drawings' pictures are renamed with them, and an open window follows its notes |
| `current_view` | The document, page and source place the user is looking at, and what they selected (or the line of their cursor) with its text and source range |
| `show_in_preview` | Highlights a passage of a source file in the text, as with a highlighter pen (yellow, or a colour given), and scrolls there: from and to, or lines, or a passage of them, as for `add_note`. It stays until the user presses `Escape` and follows the edits; the next call replaces it, or adds to it with `add` |

Zed starts it for its agents (`context_servers` in
`home_manager/zed/settings.nix`): its own agent, and the external ones
(Claude, Codex, Antigravity), to which it forwards its MCP servers over ACP;
that is the only place it is declared. An agent that declares a server of the
same name itself keeps its own: Zed's Codex adapter then shows a red card
saying so at the start of each thread. To have it in an agent run in a
terminal, register it with the agent:

```sh
codex mcp add typster -- typster mcp
claude mcp add --scope user typster -- typster mcp
```

## Checking without the window

```sh
typster compile main.typ             # write the PDF, print the problems
typster bench main.typ --edits 30    # time compiling, editing, drawing, export
typster bench chapitre.typ --timings trace.json  # what Typst did for one key
typster text main.typ 2              # the text of page 2, with the source of each line
typster text main.typ 2 --find renard
typster render main.typ 2 page2.png --scale 2
```

`bench` types in the file given, in memory, and checks at the end that the
pages are those a compilation from scratch gives. `--timings` writes a trace
of Typst's work for the last key, to open in Perfetto.

With a release build, on the test document: a first compilation in 30 ms, a
keystroke recompiled in 2 ms and its page redrawn in 2 ms; the PDF export
takes 4 ms. On a 154-page thesis with an outline, running headers and
packages: a first compilation in 2.5 s, then 40 to 55 ms per keystroke and
3 ms to redraw the page; the PDF export takes 150 ms.

## How it works

- `relay.rs` is the `tinymist` stand-in. It copies messages both ways as they
  come, and taps `didOpen`, `didChange` (UTF-16 positions, incremental or
  whole) and `didClose` to keep the texts, which it sends to the windows
  listening on its socket. It does no more than that, and opening windows:
  it lives as long as Zed, so what it does only changes once Zed is
  restarted after a rebuild. The windows it opens are started with the
  typster installed now, not with its own.
- `live.rs` connects the window to the relays, `watch.rs` watches the files on
  disk, and `compiler.rs` compiles on its own thread: the newest edit wins,
  and Typst's caches make a recompilation cost the changed part only. It
  also finds where each edit is, by comparing the new text with the one
  before: what the window shows and highlights.
  `world.rs` and `document.rs` are the Typst world: files, fonts, packages,
  and what a span is in the source.
- `warm.rs` starts each compilation from the previous document. Typst lays a
  document out again until what it asks about itself (page numbers,
  positions, counters) settles, and starts from nothing each time: the
  thesis above took its five passes at every keystroke, 160 ms. Started from
  the previous document's answers, an edit settles in one pass. Each pass is
  checked as Typst checks it; after three passes, or on any error, the
  compilation starts over as Typst's own.
- `render.rs` draws pages on a pool of threads, the edited page first, only
  the pages that changed. The window keeps the old pictures until the new
  ones are ready.
- `text.rs` reads the characters of a page with their boxes and sources, for
  the line cursor (rows and paragraphs), the search, the notes and the
  following of edits.
- `notes.rs` and `anchor.rs` store the notes and carry them across edits;
  `sketch.rs` anchors drawings.
- `viewer/` is the GPUI window: `mod.rs` the view, scrolling and status bar,
  `lines.rs` the line cursor and the marks in the margin, `caret.rs` the
  selection and the mouse, `search.rs`, `annotate.rs` the notes, `draw.rs` the
  pen, `shown.rs` what an agent highlights, `keys.rs` the list of keys.
  `input.rs` is the text field of comments and searches, and `vim.rs`
  the Vim editing of comments, as in the desktop's messenger.
- `ipc.rs` is the window's socket (JSON lines: `ping`, `show`, `highlight`, `focus`,
  `view`, `includes`), `mcp.rs` the MCP server, `editor.rs` starts Zed in its
  own process group, so closing the window leaves Zed alone.

## Development

```sh
# From the repository root:
nix develop .#rust
cd tools/typster
cargo test
cargo run --release -- fixtures/main.typ
RUST_LOG=typster=debug cargo run --release -- fixtures/main.typ
```

The Nix package (`packages/typster.nix`) is built with crane in two steps:
the crates typster depends on, kept by Nix until `Cargo.toml` or `Cargo.lock`
changes, then typster itself, about a minute. It does not run the tests:
`cargo test` does, while working on it.

`fixtures/main.typ` is a three-page document with maths, a figure, a table,
an outline and an included chapter (`fixtures/chapitres/suite.typ`).

`tests/headless.sh` runs typster in a headless sway: no window on the desktop,
no input from it, screenshots of that compositor only. It types keys with
wtype, moves a virtual mouse (`examples/pointer.rs`), plays Zed through a
relay, and replaces the editor with a script that writes what would be opened
to `OUTDIR/editor.log`. Notes are written next to the document, so try them
on a copy:

```sh
cargo build --release --examples
cp -r fixtures /tmp/doc && mkdir /tmp/doc/.git
tests/headless.sh target/release/typster /tmp/doc/main.typ /tmp/shots \
  'open:/tmp/doc/main.typ' \
  'edit:/tmp/doc/main.typ:21s/Introduction/Introduction générale/' \
  'pointer:drag 120 520 330 520' a 'text:À reformuler' enter \
  '@"$TYPSTER" show /tmp/doc/main.typ 34 30' ']' enter
```

Every step leaves a screenshot in `/tmp/shots` (`00.png`, `01.png`, ...);
`tests/headless.sh` without arguments lists the steps.
