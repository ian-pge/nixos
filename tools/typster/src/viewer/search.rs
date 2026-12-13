//! Searching the text: `/` to type, matches found as you type, `n` and `N`
//! to go through them. Spaces, line breaks and hyphens do not count, and
//! letter case only does when the search has capitals. The matches are
//! found again after each compilation.

use std::ops::Range;

use gpui::{Context, Point, SharedString, Window};

use super::caret::Mode;
use super::{Overlay, Prompt, Viewer};
use crate::document::Rect;
use crate::layout::Layout;
use crate::{text, theme};

pub(super) struct Search {
    query: String,
    matches: Vec<Match>,
    current: Option<usize>,
    /// Where the window was when the search began, to go back on Escape.
    origin: Point<f32>,
}

struct Match {
    page: usize,
    rects: Vec<Rect>,
}

impl Viewer {
    /// /: opens the search field, with the last search in it.
    pub(super) fn open_search(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let query = self
            .search
            .as_ref()
            .map(|search| search.query.clone())
            .unwrap_or_default();
        self.mode = Mode::Normal;
        self.search = Some(Search {
            query: String::new(),
            matches: Vec::new(),
            current: None,
            origin: self.target,
        });
        self.open_prompt(
            Prompt::Search,
            query.clone(),
            "Rechercher dans le document",
            window,
            cx,
        );
        if !query.is_empty() {
            self.update_search(&query, cx);
        }
    }

    /// Finds the matches of what is typed, and shows the first one after
    /// where the search began.
    pub(super) fn update_search(&mut self, query: &str, cx: &mut Context<Self>) {
        let origin = self
            .search
            .as_ref()
            .map_or(self.target, |search| search.origin);
        let matches = self.find_matches(query);
        let layout = self.layout();
        let (page, fraction) = layout.locate(origin.y);
        let y = fraction * self.pages.get(page).map_or(0.0, |page| page.height);
        let current = (!matches.is_empty()).then(|| {
            matches
                .iter()
                .position(|found| (found.page, top(found)) >= (page, y))
                .unwrap_or(0)
        });
        self.search = Some(Search {
            query: query.to_string(),
            matches,
            current,
            origin,
        });
        match current {
            Some(index) => self.show_match(index),
            None => self.target = origin,
        }
        cx.notify();
    }

    fn find_matches(&self, query: &str) -> Vec<Match> {
        let folded = text::fold_str(query);
        if folded.is_empty() {
            return Vec::new();
        }
        let match_case = folded.iter().any(|ch| ch.is_uppercase());
        let mut matches = Vec::new();
        for (page, text) in self.texts.iter().enumerate() {
            let Some(text) = text else {
                continue;
            };
            for range in text.find(&folded, match_case) {
                matches.push(Match {
                    page,
                    rects: text.rects(range),
                });
            }
        }
        matches
    }

    fn show_match(&mut self, index: usize) {
        let Some(found) = self
            .search
            .as_ref()
            .and_then(|search| search.matches.get(index))
        else {
            return;
        };
        let (page, rects) = (found.page, found.rects.clone());
        let layout = self.layout();
        if page < layout.page_count() {
            self.bring_into_view(page, &rects, &layout);
        }
    }

    /// Enter in the search field: keeps the matches for `n` and `N`.
    pub(super) fn finish_search(&mut self, cx: &mut Context<Self>) {
        let Some(search) = &self.search else {
            return;
        };
        if search.query.is_empty() {
            self.search = None;
        } else if search.matches.is_empty() {
            let message = format!("« {} » n'est pas dans le document", search.query);
            self.show_notice(message, cx);
        }
        cx.notify();
    }

    /// Escape in the search field: forgets it and goes back.
    pub(super) fn cancel_search(&mut self, cx: &mut Context<Self>) {
        if let Some(search) = self.search.take() {
            self.target = search.origin;
        }
        cx.notify();
    }

    /// n and N.
    pub(super) fn step_match(&mut self, forward: bool, cx: &mut Context<Self>) {
        let Some(search) = &mut self.search else {
            self.show_notice("aucune recherche", cx);
            return;
        };
        let count = search.matches.len();
        if count == 0 {
            let message = format!("« {} » n'est pas dans le document", search.query);
            self.show_notice(message, cx);
            return;
        }
        let next = match search.current {
            Some(index) if forward => (index + 1) % count,
            Some(index) => (index + count - 1) % count,
            None => 0,
        };
        let wrapped = search
            .current
            .is_some_and(|index| if forward { next < index } else { next > index });
        search.current = Some(next);
        self.show_match(next);
        if wrapped {
            let message = if forward {
                "recherche reprise au début"
            } else {
                "recherche reprise à la fin"
            };
            self.show_info(message, cx);
        }
        cx.notify();
    }

    /// The text changed: finds the matches again, keeping the current one
    /// where it was.
    pub(super) fn refresh_search(&mut self) {
        let Some(search) = &self.search else {
            return;
        };
        let query = search.query.clone();
        let current = search
            .current
            .and_then(|index| search.matches.get(index))
            .map(|found| (found.page, top(found)));
        let matches = self.find_matches(&query);
        if let Some(search) = &mut self.search {
            search.current = match current {
                Some(spot) => matches
                    .iter()
                    .position(|found| (found.page, top(found)) >= spot)
                    .or((!matches.is_empty()).then_some(0)),
                None => None,
            };
            search.matches = matches;
        }
    }

    pub(super) fn match_overlays(
        &self,
        layout: &Layout,
        visible: &Range<usize>,
        out: &mut Vec<Overlay>,
    ) {
        let Some(search) = &self.search else {
            return;
        };
        for (index, found) in search.matches.iter().enumerate() {
            if !visible.contains(&found.page) {
                continue;
            }
            let current = search.current == Some(index);
            for rect in &found.rects {
                let band = self.screen_rect(layout, found.page, rect, 0.5);
                let strength = if current { 0.35 } else { 0.15 };
                out.push((band, theme::peach().opacity(strength)));
            }
        }
    }

    /// The search and where it stands, for the status bar.
    pub(super) fn search_text(&self) -> Option<SharedString> {
        let search = self.search.as_ref()?;
        if search.query.is_empty() {
            return None;
        }
        let text = match search.current {
            Some(index) => format!("/{}  {}/{}", search.query, index + 1, search.matches.len()),
            None => format!("/{}  introuvable", search.query),
        };
        Some(text.into())
    }
}

fn top(found: &Match) -> f32 {
    found.rects.first().map_or(0.0, |rect| rect.y)
}
