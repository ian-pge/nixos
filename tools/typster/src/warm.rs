//! Typst's compilation, started from what the previous document knew about
//! itself rather than from nothing.
//!
//! Typst lays a document out again until what it asks about itself (page
//! numbers, positions, counters) stops changing, at most five times, and it
//! always starts from nothing. A thesis with an outline, running headers and
//! figure counters needs all five passes, at every keystroke. Starting from
//! the previous document's answers, an edit settles in one or two passes.
//! Each pass is checked against the answers it used, as Typst checks it, so
//! the document is one Typst accepts as settled. If the passes run out, or
//! anything fails, the compilation starts over from nothing as Typst's own,
//! which also gives Typst's own diagnostics.

use comemo::Track;
use typst::World;
use typst::diag::{SourceResult, Warned};
use typst::engine::{Engine, Route, Sink, Traced};
use typst::foundations::{Output, StyleChain, TargetElem};
use typst::introspection::Introspector;
use typst::utils::Protected;
use typst_layout::PagedDocument;

/// How many passes a warm start gets before starting over.
const PASSES: usize = 3;

/// Compiles the document, starting from `previous` when there is one.
pub fn compile(
    world: &dyn World,
    previous: Option<&PagedDocument>,
) -> Warned<SourceResult<PagedDocument>> {
    if let Some(previous) = previous
        && let Some(document) = warm(world, previous)
    {
        return document;
    }
    typst::compile::<PagedDocument>(world)
}

/// The document, if it settles within a few passes without any error.
fn warm(
    world: &dyn World,
    previous: &PagedDocument,
) -> Option<Warned<SourceResult<PagedDocument>>> {
    let world = world.track();
    let traced = Traced::default();
    let traced = traced.track();
    let library = world.library();
    let base = StyleChain::new(&library.styles);
    let target = TargetElem::target.set(PagedDocument::target()).wrap();
    let styles = base.chain(&target);

    let main = world.source(world.main()).ok()?;
    let mut sink = Sink::new();
    let content = typst_eval::eval(
        world,
        library,
        traced,
        sink.track_mut(),
        Route::default().track(),
        &main,
    )
    .ok()?
    .content();

    let mut last: Option<PagedDocument> = None;
    for pass in 1..=PASSES {
        let introspector: &dyn Introspector = match &last {
            Some(document) => Output::introspector(document),
            None => Output::introspector(previous),
        };
        let constraint = comemo::Constraint::new();
        let mut subsink = Sink::new();
        let document = {
            let mut engine = Engine {
                library,
                world,
                introspector: Protected::new(introspector.track_with(&constraint)),
                traced,
                sink: subsink.track_mut(),
                route: Route::default(),
            };
            PagedDocument::create(&mut engine, &content, styles).ok()?
        };
        if constraint.validate(Output::introspector(&document)) {
            log::debug!("settled in {pass} passes from the previous document");
            sink.extend_from_sink(subsink);
            if !sink.delayed().is_empty() {
                return None;
            }
            return Some(Warned {
                output: Ok(document),
                warnings: sink.warnings(),
            });
        }
        last = Some(document);
    }
    log::debug!("not settled in {PASSES} passes from the previous document");
    None
}

#[cfg(test)]
mod tests {
    use crate::compiler::{Event, Session};
    use crate::document::Snapshot;
    use crate::project::Project;
    use crate::render;
    use std::path::PathBuf;
    use std::sync::Arc;

    fn compiled(session: &mut Session) -> Arc<Snapshot> {
        match session.compile() {
            Event::Compiled(snapshot) => snapshot,
            Event::Failed { errors, .. } => panic!("{errors:?}"),
            Event::Exported(_) => unreachable!(),
        }
    }

    fn pictures(snapshot: &Snapshot) -> Vec<u128> {
        snapshot
            .document
            .pages()
            .iter()
            .map(|page| typst::utils::hash128(&render::rasterize(page, 0.5)))
            .collect()
    }

    /// A document that asks a lot about itself: an outline with page
    /// numbers, running headers, "page X of N", numbered figures.
    const DOCUMENT: &str = "#set page(width: 200pt, height: 160pt, margin: 24pt,
  header: context {
    let before = query(selector(heading).before(here()))
    if before.len() > 0 { emph(before.last().body) }
  },
  footer: context [#counter(page).display() / #counter(page).final().first()])
#set text(font: \"Libertinus Serif\", size: 9pt)
#set heading(numbering: \"1.\")
#outline()
= Un
#lorem(40)
#figure(rect(width: 40pt, height: 20pt), caption: [Une figure])
= Deux
EDIT
#lorem(30)
#figure(rect(width: 40pt, height: 20pt), caption: [Une autre, voir @trois])
= Trois <trois>
#lorem(50)
";

    #[test]
    fn a_document_built_from_the_previous_one_is_the_one_built_from_nothing() {
        let root = std::env::temp_dir().join(format!("typster-warm-{}", std::process::id()));
        std::fs::remove_dir_all(&root).ok();
        std::fs::create_dir_all(&root).unwrap();
        let root = std::fs::canonicalize(&root).unwrap();
        let main: PathBuf = root.join("main.typ");
        std::fs::write(&main, DOCUMENT.replace("EDIT", "")).unwrap();
        let project = Project::locate(&main, None, Some(&root)).unwrap();

        let mut session = Session::new(project.clone()).unwrap();
        let before = compiled(&mut session).pages.len();
        // Words typed one at a time, then text that pushes the later
        // headings and figures onto new pages, a heading and a figure
        // more, then everything taken away.
        let typed = "Des mots tapés un à un, assez nombreux pour déplacer une ligne.";
        let mut edits: Vec<String> = (1..=typed.len())
            .filter(|end| typed.is_char_boundary(*end))
            .step_by(5)
            .map(|end| typed[..end].to_string())
            .collect();
        edits.extend(
            [
                "#lorem(60)",
                "#lorem(60)\n\n= Ajouté\n#lorem(40)",
                "#lorem(60)\n\n= Ajouté\n#lorem(40)\n#figure(rect(), caption: [En plus])",
                "",
            ]
            .map(String::from),
        );
        let mut most = before;
        for edit in edits {
            let text = DOCUMENT.replace("EDIT", &edit);
            session.set_text(&main, text.clone());
            let warm = compiled(&mut session);
            let mut fresh = Session::new(project.clone()).unwrap();
            fresh.set_text(&main, text);
            let scratch = compiled(&mut fresh);
            assert_eq!(pictures(&warm), pictures(&scratch), "after {edit:?}");
            most = most.max(warm.pages.len());
        }
        assert!(most > before, "the edits add pages");
        std::fs::remove_dir_all(root).ok();
    }
}
