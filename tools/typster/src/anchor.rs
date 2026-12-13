//! Keeping a passage of a source file in sight while the file is edited.
//!
//! A note is anchored to a byte range of a file. When the file changes, the
//! range is carried over the edit: a single edit (typing) moves it or
//! stretches it, and larger rewrites go through a character diff of the part
//! that changed. When the positions are lost altogether, as after the agent
//! rewrote the file while no viewer was watching, the passage is looked for
//! again by its text and the text around it.

use std::ops::Range;
use std::time::Duration;

use similar::{Algorithm, DiffTag, TextDiff};

/// Bytes of context kept on each side of a passage, to tell its
/// occurrences apart.
pub const CONTEXT: usize = 60;

/// Where a passage went after an edit.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Moved {
    /// Here, with the text in it unchanged.
    Kept(Range<usize>),
    /// Here, but the edit was inside it: its text changed.
    Edited(Range<usize>),
    /// It was deleted.
    Gone,
}

/// Carries `range` of `old` over to `new`.
pub fn carry(old: &str, new: &str, range: Range<usize>) -> Moved {
    if old == new {
        return Moved::Kept(range);
    }
    let (prefix, suffix) = common_ends(old, new);
    let old_change = prefix..old.len() - suffix;
    let new_change = prefix..new.len() - suffix;
    let shift = |offset: usize| offset + new_change.end - old_change.end;
    if range.end <= old_change.start {
        return Moved::Kept(range);
    }
    if range.start >= old_change.end {
        return Moved::Kept(shift(range.start)..shift(range.end));
    }
    // The edit touches the passage. Around it, or inside a passage that
    // contains it, the ends move with the text they are in.
    let start = if range.start < old_change.start {
        range.start
    } else {
        diff_offset(
            &old[old_change.clone()],
            &new[new_change.clone()],
            range.start - prefix,
            false,
        ) + prefix
    };
    let end = if range.end > old_change.end {
        shift(range.end)
    } else {
        diff_offset(
            &old[old_change.clone()],
            &new[new_change.clone()],
            range.end - prefix,
            true,
        ) + prefix
    };
    if start >= end {
        Moved::Gone
    } else if new.get(start..end) == old.get(range) {
        // The edits were on both sides of it.
        Moved::Kept(start..end)
    } else {
        Moved::Edited(start..end)
    }
}

/// The lengths of the common start and end of two texts, on character
/// boundaries, not overlapping.
fn common_ends(old: &str, new: &str) -> (usize, usize) {
    let mut prefix = old
        .bytes()
        .zip(new.bytes())
        .take_while(|(a, b)| a == b)
        .count();
    while !old.is_char_boundary(prefix) || !new.is_char_boundary(prefix) {
        prefix -= 1;
    }
    let limit = old.len().min(new.len()) - prefix;
    let mut suffix = old
        .bytes()
        .rev()
        .zip(new.bytes().rev())
        .take(limit)
        .take_while(|(a, b)| a == b)
        .count();
    while !old.is_char_boundary(old.len() - suffix) || !new.is_char_boundary(new.len() - suffix) {
        suffix -= 1;
    }
    (prefix, suffix)
}

/// Where byte `offset` of `old` is in `new`, following a character diff.
/// Inside deleted or replaced text, the start of the replacement, or its end
/// when `after`.
fn diff_offset(old: &str, new: &str, offset: usize, after: bool) -> usize {
    let diff = TextDiff::configure()
        .algorithm(Algorithm::Myers)
        .timeout(Duration::from_millis(50))
        .diff_chars(old, new);
    let old_bytes = char_offsets(old);
    let new_bytes = char_offsets(new);
    let index = old_bytes.partition_point(|at| *at < offset);
    for op in diff.ops() {
        let (tag, old_range, new_range) = op.as_tag_tuple();
        let inside = old_range.contains(&index)
            || (after && old_range.end == index && tag != DiffTag::Equal);
        if !inside {
            continue;
        }
        return match tag {
            DiffTag::Equal => new_bytes[new_range.start + (index - old_range.start)],
            _ if after => new_bytes[new_range.end],
            _ => new_bytes[new_range.start],
        };
    }
    new.len()
}

/// The byte offset of each character, and the length at the end.
fn char_offsets(text: &str) -> Vec<usize> {
    text.char_indices()
        .map(|(at, _)| at)
        .chain(std::iter::once(text.len()))
        .collect()
}

/// The text just before and after a range, up to [`CONTEXT`] bytes.
pub fn context(text: &str, range: &Range<usize>) -> (String, String) {
    let mut start = range.start.saturating_sub(CONTEXT);
    while !text.is_char_boundary(start) {
        start += 1;
    }
    let mut end = (range.end + CONTEXT).min(text.len());
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    (
        text[start..range.start].to_string(),
        text[range.end..end].to_string(),
    )
}

/// Looks for a passage again: its text, best surrounded by the same context
/// and nearest to where it was. Whitespace may have changed, as when lines
/// were rewrapped.
pub fn find_again(
    text: &str,
    passage: &str,
    before: &str,
    after: &str,
    near: usize,
) -> Option<Range<usize>> {
    if passage.trim().is_empty() {
        return None;
    }
    let exact: Vec<Range<usize>> = text
        .match_indices(passage)
        .map(|(at, found)| at..at + found.len())
        .collect();
    let candidates = if exact.is_empty() {
        find_loosely(text, passage)
    } else {
        exact
    };
    candidates.into_iter().max_by_key(|range| {
        let context =
            common_suffix(&text[..range.start], before) + common_prefix(&text[range.end..], after);
        (context, std::cmp::Reverse(range.start.abs_diff(near)))
    })
}

/// Where a passage appears if runs of whitespace count as one space.
fn find_loosely(text: &str, passage: &str) -> Vec<Range<usize>> {
    let squeeze = |text: &str| -> (String, Vec<usize>) {
        let mut out = String::with_capacity(text.len());
        let mut offsets = Vec::with_capacity(text.len());
        let mut blank = false;
        for (at, ch) in text.char_indices() {
            if ch.is_whitespace() {
                if !blank {
                    out.push(' ');
                    offsets.push(at);
                }
                blank = true;
            } else {
                out.push(ch);
                offsets.extend(std::iter::repeat_n(at, ch.len_utf8()));
                blank = false;
            }
        }
        offsets.push(text.len());
        (out, offsets)
    };
    let (squeezed, offsets) = squeeze(text);
    let (wanted, _) = squeeze(passage.trim());
    if wanted.is_empty() {
        return Vec::new();
    }
    squeezed
        .match_indices(&wanted)
        .map(|(at, found)| {
            let start = offsets[at];
            let last = at + found.len() - 1;
            let end = offsets[last]
                + text[offsets[last]..]
                    .chars()
                    .next()
                    .map_or(0, char::len_utf8);
            start..end
        })
        .collect()
}

fn common_prefix(a: &str, b: &str) -> usize {
    a.chars().zip(b.chars()).take_while(|(a, b)| a == b).count()
}

fn common_suffix(a: &str, b: &str) -> usize {
    a.chars()
        .rev()
        .zip(b.chars().rev())
        .take_while(|(a, b)| a == b)
        .count()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn range_of(text: &str, part: &str) -> Range<usize> {
        let at = text.find(part).unwrap();
        at..at + part.len()
    }

    #[test]
    fn typing_before_moves_and_after_keeps() {
        let old = "Le chat dort. Le chien aboie.";
        let range = range_of(old, "chien");
        let new = "Le gros chat dort. Le chien aboie.";
        assert_eq!(
            carry(old, new, range.clone()),
            Moved::Kept(range_of(new, "chien"))
        );
        let new = "Le chat dort. Le chien aboie fort.";
        assert_eq!(carry(old, new, range.clone()), Moved::Kept(range));
    }

    #[test]
    fn typing_inside_stretches() {
        let old = "un passage important ici";
        let range = range_of(old, "passage important");
        let new = "un passage très important ici";
        assert_eq!(
            carry(old, new, range),
            Moved::Edited(range_of(new, "passage très important"))
        );
    }

    #[test]
    fn deleting_the_passage_loses_it() {
        let old = "avant [supprimé] après";
        let new = "avant  après";
        assert_eq!(carry(old, new, range_of(old, "[supprimé]")), Moved::Gone);
    }

    #[test]
    fn a_rewrite_around_keeps_the_unchanged_passage() {
        let old = "Première phrase. Le passage noté reste. Dernière phrase.";
        let range = range_of(old, "Le passage noté reste.");
        let new = "Autre début, réécrit. Le passage noté reste. Une fin différente !";
        assert_eq!(
            carry(old, new, range),
            Moved::Kept(range_of(new, "Le passage noté reste."))
        );
    }

    #[test]
    fn multibyte_text_stays_on_char_boundaries() {
        let old = "é à ç";
        let new = "é è à ç";
        let range = range_of(old, "à");
        assert_eq!(carry(old, new, range), Moved::Kept(range_of(new, "à")));
    }

    #[test]
    fn passages_are_found_again_by_context() {
        let text = "le chat noir. puis le chat blanc.";
        let found = find_again(text, "le chat", "puis ", " blanc", 0).unwrap();
        assert_eq!(found.start, text.rfind("le chat").unwrap());
    }

    #[test]
    fn rewrapped_passages_are_found_again() {
        let text = "début\nun passage\n  coupé en deux lignes\nfin";
        let found = find_again(text, "un passage coupé en deux", "", "", 0).unwrap();
        assert_eq!(&text[found], "un passage\n  coupé en deux");
    }

    #[test]
    fn context_stays_on_char_boundaries() {
        let text = "é".repeat(100);
        let (before, after) = context(&text, &(100..102));
        assert!(before.len() <= CONTEXT && after.len() <= CONTEXT);
        assert!(before.chars().all(|ch| ch == 'é'));
    }
}
