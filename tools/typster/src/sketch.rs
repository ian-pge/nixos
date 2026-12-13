//! Drawings: where they sit, what they hang on to, and the picture the
//! agent gets of them.
//!
//! A drawing follows what is under it: the words it covers, or else the
//! element of the page it is drawn on (a figure, an image, an equation…),
//! or else the nearest line of text. When the document changes, that is
//! found again and the strokes move with it.

use std::ops::Range;
use std::path::Path;

use anyhow::{Context as _, Result};
use image::{Rgba, RgbaImage};
use typst_layout::Page;

use crate::document::{Rect, union};
use crate::notes::Stroke;
use crate::render;
use crate::text::{self, Element, PageText};

/// Room left around the strokes in the picture, in points.
const MARGIN: f32 = 60.0;
/// Smallest picture, in points, so that there is some context.
const MIN_WIDTH: f32 = 200.0;
const MIN_HEIGHT: f32 = 120.0;
/// Pixels per point in the picture, and the largest side it may have.
const SCALE: f32 = 2.0;
const MAX_SIDE: f32 = 1600.0;
/// Elements covering more of the page than this are the page's frame
/// rather than something drawn on.
const MAX_ELEMENT_SHARE: f32 = 0.6;

/// The box around all the strokes, their width included.
pub fn bounds(strokes: &[Stroke]) -> Rect {
    let points = strokes.iter().flat_map(|stroke| {
        let half = stroke.width / 2.0;
        stroke.points.iter().map(move |[x, y]| Rect {
            x: x - half,
            y: y - half,
            width: 2.0 * half,
            height: 2.0 * half,
        })
    });
    union(points)
}

/// The part of the page the picture shows: the strokes with room around
/// them, kept inside the page.
pub fn region(bounds: &Rect, page_width: f32, page_height: f32) -> Rect {
    let grow = |start: f32, length: f32, minimum: f32, limit: f32| {
        let center = start + length / 2.0;
        let length = (length + 2.0 * MARGIN).max(minimum).min(limit);
        let start = (center - length / 2.0).clamp(0.0, (limit - length).max(0.0));
        (start, length)
    };
    let (x, width) = grow(bounds.x, bounds.width, MIN_WIDTH, page_width);
    let (y, height) = grow(bounds.y, bounds.height, MIN_HEIGHT, page_height);
    Rect {
        x,
        y,
        width,
        height,
    }
}

/// The text a drawing hangs on to: the words under it, on its first line
/// of text, or else the line nearest to it with some words on it, rather
/// than a page number.
pub fn anchor_text(text: &PageText, area: &Rect) -> Option<Range<usize>> {
    if let Some(words) = covered_words(text, area) {
        return Some(words);
    }
    let center = area.y + area.height / 2.0;
    let worded = |line: &&text::Line| {
        let letters = text.chars[line.range.clone()]
            .iter()
            .filter(|char| char.ch.is_alphanumeric())
            .count();
        letters >= 4
    };
    let line = nearest_line(text.lines.iter().filter(worded), center)
        .or_else(|| nearest_line(text.lines.iter(), center))?;
    Some(line.range.clone())
}

/// The words under a drawing, on the first line of text it covers.
pub fn covered_words(text: &PageText, area: &Rect) -> Option<Range<usize>> {
    let inside = |rect: &Rect| {
        let (x, y) = rect.center();
        area.contains(x, y)
    };
    let under: Vec<usize> = (0..text.chars.len())
        .filter(|index| text.chars[*index].ch != ' ' && inside(&text.chars[*index].rect))
        .collect();
    let &first = under.first()?;
    let line = &text.lines[text.line_of(first)].range;
    let last = under
        .iter()
        .copied()
        .take_while(|index| line.contains(index))
        .last()
        .unwrap_or(first);
    let start = text.word_at(first).start.min(first);
    let end = text.word_at(last).end.max(last + 1);
    Some(start..end)
}

fn nearest_line<'a>(
    lines: impl Iterator<Item = &'a text::Line>,
    center: f32,
) -> Option<&'a text::Line> {
    let distance = |line: &text::Line| (line.rect.y + line.rect.height / 2.0 - center).abs();
    lines.min_by(|a, b| distance(a).total_cmp(&distance(b)))
}

/// Drops the points of a stroke that change its shape by less than
/// `tolerance` (Ramer–Douglas–Peucker).
pub fn simplify(points: &[[f32; 2]], tolerance: f32) -> Vec<[f32; 2]> {
    if points.len() < 3 {
        return points.to_vec();
    }
    let mut keep = vec![false; points.len()];
    keep[0] = true;
    keep[points.len() - 1] = true;
    let mut spans = vec![(0, points.len() - 1)];
    while let Some((start, end)) = spans.pop() {
        let farthest = (start + 1..end)
            .map(|index| {
                (
                    index,
                    distance_to_segment(points[index], points[start], points[end]),
                )
            })
            .max_by(|a, b| a.1.total_cmp(&b.1));
        if let Some((index, distance)) = farthest
            && distance > tolerance
        {
            keep[index] = true;
            spans.push((start, index));
            spans.push((index, end));
        }
    }
    points
        .iter()
        .zip(keep)
        .filter_map(|(point, kept)| kept.then_some(*point))
        .collect()
}

fn distance_to_segment(point: [f32; 2], start: [f32; 2], end: [f32; 2]) -> f32 {
    let (dx, dy) = (end[0] - start[0], end[1] - start[1]);
    let length = dx * dx + dy * dy;
    let t = if length == 0.0 {
        0.0
    } else {
        (((point[0] - start[0]) * dx + (point[1] - start[1]) * dy) / length).clamp(0.0, 1.0)
    };
    (point[0] - (start[0] + t * dx)).hypot(point[1] - (start[1] + t * dy))
}

/// Moves strokes by `(dx, dy)` PDF points.
pub fn shift_strokes(strokes: &[Stroke], dx: f32, dy: f32) -> Vec<Stroke> {
    strokes
        .iter()
        .map(|stroke| Stroke {
            points: stroke
                .points
                .iter()
                .map(|[x, y]| [x + dx, y + dy])
                .collect(),
            ..stroke.clone()
        })
        .collect()
}

pub fn shift_rect(rect: &Rect, dx: f32, dy: f32) -> Rect {
    Rect {
        x: rect.x + dx,
        y: rect.y + dy,
        ..*rect
    }
}

/// `#rrggbb` as a number, red if it cannot be read.
pub fn parse_color(color: &str) -> u32 {
    u32::from_str_radix(color.trim_start_matches('#'), 16).unwrap_or(0xd20f39)
}

/// The element a drawing is on: the smallest one under its middle, or else
/// the one it overlaps most, leaving out those that fill the page.
pub fn anchor_element<'a>(
    text: &'a PageText,
    area: &Rect,
    page: (f32, f32),
) -> Option<&'a Element> {
    let limit = MAX_ELEMENT_SHARE * page.0 * page.1;
    let (x, y) = area.center();
    let candidates = || {
        text.elements
            .iter()
            .filter(move |element| element.rect.area() <= limit && element.rect.area() > 0.0)
    };
    let under = candidates()
        .filter(|element| element.rect.contains(x, y))
        .min_by(|a, b| a.rect.area().total_cmp(&b.rect.area()));
    under.or_else(|| {
        candidates()
            .map(|element| (element, overlap(&element.rect, area)))
            .filter(|(_, shared)| *shared > 0.0)
            .max_by(|a, b| a.1.total_cmp(&b.1))
            .map(|(element, _)| element)
    })
}

fn overlap(a: &Rect, b: &Rect) -> f32 {
    let width = a.right().min(b.right()) - a.x.max(b.x);
    let height = a.bottom().min(b.bottom()) - a.y.max(b.y);
    width.max(0.0) * height.max(0.0)
}

/// Renders `region` of a page and draws the strokes over it.
pub fn picture(page: &Page, region: &Rect, strokes: &[Stroke]) -> Result<RgbaImage> {
    let scale = SCALE.min(MAX_SIDE / region.width.max(region.height));
    let (width, height, pixels) = render::rasterize(page, scale);
    let full = RgbaImage::from_raw(width, height, pixels)
        .context("typst-render returned a buffer of the wrong size")?;
    let left = ((region.x * scale) as u32).min(width.saturating_sub(1));
    let top = ((region.y * scale) as u32).min(height.saturating_sub(1));
    let crop_width = ((region.width * scale) as u32).clamp(1, width - left);
    let crop_height = ((region.height * scale) as u32).clamp(1, height - top);
    let mut image = image::imageops::crop_imm(&full, left, top, crop_width, crop_height).to_image();
    for stroke in strokes {
        draw_stroke(
            &mut image,
            stroke,
            (left as f32 / scale, top as f32 / scale),
            scale,
        );
    }
    Ok(image)
}

/// Writes the picture of a drawing as a PNG file.
pub fn write_picture(page: &Page, region: &Rect, strokes: &[Stroke], path: &Path) -> Result<()> {
    let image = picture(page, region, strokes)?;
    if let Some(directory) = path.parent() {
        std::fs::create_dir_all(directory)
            .with_context(|| format!("cannot create {}", directory.display()))?;
    }
    image
        .save(path)
        .with_context(|| format!("cannot write {}", path.display()))
}

/// Draws a stroke with round ends. `origin` is the page point at the image's
/// top-left corner.
fn draw_stroke(image: &mut RgbaImage, stroke: &Stroke, origin: (f32, f32), scale: f32) {
    let color = parse_color(&stroke.color);
    let pixel = Rgba([(color >> 16) as u8, (color >> 8) as u8, color as u8, 255]);
    let radius = (stroke.width * scale / 2.0).max(1.0);
    let to_image = |[x, y]: [f32; 2]| ((x - origin.0) * scale, (y - origin.1) * scale);
    let mut points = stroke.points.iter().copied().map(to_image);
    let Some(mut last) = points.next() else {
        return;
    };
    stamp(image, last, radius, pixel);
    for point in points {
        let length = (point.0 - last.0).hypot(point.1 - last.1);
        let steps = (length / 0.5).ceil().max(1.0) as usize;
        for step in 1..=steps {
            let t = step as f32 / steps as f32;
            let center = (
                last.0 + (point.0 - last.0) * t,
                last.1 + (point.1 - last.1) * t,
            );
            stamp(image, center, radius, pixel);
        }
        last = point;
    }
}

/// Fills a disc.
fn stamp(image: &mut RgbaImage, center: (f32, f32), radius: f32, pixel: Rgba<u8>) {
    let (width, height) = image.dimensions();
    let left = (center.0 - radius).floor().max(0.0) as u32;
    let top = (center.1 - radius).floor().max(0.0) as u32;
    let right = ((center.0 + radius).ceil().max(0.0) as u32).min(width);
    let bottom = ((center.1 + radius).ceil().max(0.0) as u32).min(height);
    for y in top..bottom {
        for x in left..right {
            let dx = x as f32 + 0.5 - center.0;
            let dy = y as f32 + 0.5 - center.1;
            if dx * dx + dy * dy <= radius * radius {
                image.put_pixel(x, y, pixel);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::text::PlacedGlyph;

    fn stroke(points: &[[f32; 2]]) -> Stroke {
        Stroke {
            width: 2.0,
            color: "#d20f39".into(),
            points: points.to_vec(),
        }
    }

    fn page(lines: &[(&str, f32)]) -> PageText {
        let mut glyphs = Vec::new();
        for (line, baseline) in lines {
            for (index, ch) in line.chars().enumerate() {
                let left = 100.0 + index as f32 * 6.0;
                if ch != ' ' {
                    glyphs.push(PlacedGlyph {
                        text: ch.to_string(),
                        left,
                        right: left + 5.0,
                        top: baseline - 7.5,
                        bottom: baseline + 2.5,
                        baseline: *baseline,
                        size: 10.0,
                        span: typst::syntax::Span::detached(),
                        offset: 0,
                    });
                }
            }
        }
        PageText::from_glyphs(&glyphs)
    }

    #[test]
    fn bounds_include_the_width() {
        let rect = bounds(&[stroke(&[[10.0, 20.0], [30.0, 25.0]])]);
        assert_eq!(
            (rect.x, rect.y, rect.width, rect.height),
            (9.0, 19.0, 22.0, 7.0)
        );
    }

    #[test]
    fn the_region_has_room_and_stays_on_the_page() {
        let near_corner = Rect {
            x: 5.0,
            y: 5.0,
            width: 20.0,
            height: 10.0,
        };
        let region = region(&near_corner, 595.0, 842.0);
        assert_eq!((region.x, region.y), (0.0, 0.0));
        assert_eq!((region.width, region.height), (200.0, 130.0));
        let wide = Rect {
            x: 100.0,
            y: 400.0,
            width: 300.0,
            height: 50.0,
        };
        let region = super::region(&wide, 595.0, 842.0);
        assert_eq!((region.x, region.width), (40.0, 420.0));
        assert!(region.y <= 400.0 - 30.0 && region.bottom() >= 450.0 + 30.0);
    }

    #[test]
    fn a_drawing_hangs_on_the_words_under_it() {
        let text = page(&[("first line here", 100.0), ("second one", 112.0)]);
        // Over "line" of the first line.
        let area = Rect {
            x: 136.0,
            y: 90.0,
            width: 24.0,
            height: 12.0,
        };
        let range = anchor_text(&text, &area).unwrap();
        assert_eq!(text.text(range), "line");
        // Below everything: the nearest line.
        let below = Rect {
            x: 0.0,
            y: 140.0,
            width: 50.0,
            height: 10.0,
        };
        let range = anchor_text(&text, &below).unwrap();
        assert_eq!(text.text(range), "second one");
    }

    #[test]
    fn strokes_are_drawn_on_the_picture() {
        let mut image = RgbaImage::from_pixel(40, 20, Rgba([255, 255, 255, 255]));
        draw_stroke(
            &mut image,
            &stroke(&[[2.0, 5.0], [18.0, 5.0]]),
            (0.0, 0.0),
            2.0,
        );
        assert_eq!(image.get_pixel(20, 10), &Rgba([0xd2, 0x0f, 0x39, 255]));
        assert_eq!(image.get_pixel(20, 2), &Rgba([255, 255, 255, 255]));
    }

    #[test]
    fn a_partly_covered_word_is_taken_whole() {
        let text = page(&[("first line here", 100.0)]);
        // Over "in" of "line" only.
        let area = Rect {
            x: 141.0,
            y: 90.0,
            width: 10.0,
            height: 12.0,
        };
        let range = anchor_text(&text, &area).unwrap();
        assert_eq!(text.text(range), "line");
    }

    #[test]
    fn page_numbers_are_not_anchors() {
        let text = page(&[("some words on a line", 100.0), ("12", 300.0)]);
        let near_the_number = Rect {
            x: 100.0,
            y: 280.0,
            width: 20.0,
            height: 10.0,
        };
        let range = anchor_text(&text, &near_the_number).unwrap();
        assert_eq!(text.text(range), "some words on a line");
    }

    #[test]
    fn simplifying_keeps_corners_and_drops_straight_runs() {
        let line: Vec<[f32; 2]> = (0..=10).map(|x| [x as f32, 0.0]).collect();
        assert_eq!(simplify(&line, 0.25), vec![[0.0, 0.0], [10.0, 0.0]]);
        let corner = [
            [0.0, 0.0],
            [5.0, 0.1],
            [10.0, 0.0],
            [10.0, 5.0],
            [10.0, 10.0],
        ];
        assert_eq!(
            simplify(&corner, 0.25),
            vec![[0.0, 0.0], [10.0, 0.0], [10.0, 10.0]]
        );
        let loop_back = [[0.0, 0.0], [5.0, 5.0], [0.0, 0.0]];
        assert_eq!(simplify(&loop_back, 0.25).len(), 3);
    }

    #[test]
    fn shifting_moves_every_point() {
        let moved = shift_strokes(&[stroke(&[[1.0, 2.0], [3.0, 4.0]])], 10.0, -1.0);
        assert_eq!(moved[0].points, vec![[11.0, 1.0], [13.0, 3.0]]);
    }

    #[test]
    fn a_drawing_hangs_on_the_element_under_it() {
        let element = |kind, x, y, width, height| Element {
            kind,
            span: typst::syntax::Span::detached(),
            rect: Rect {
                x,
                y,
                width,
                height,
            },
        };
        let mut text = page(&[("caption text", 400.0)]);
        text.elements = vec![
            element("figure", 100.0, 100.0, 300.0, 250.0),
            element("image", 120.0, 110.0, 260.0, 200.0),
            element("columns", 0.0, 0.0, 595.0, 842.0),
        ];
        let page_size = (595.0, 842.0);
        let on_image = Rect {
            x: 200.0,
            y: 150.0,
            width: 40.0,
            height: 40.0,
        };
        assert_eq!(
            anchor_element(&text, &on_image, page_size).unwrap().kind,
            "image"
        );
        let beside = Rect {
            x: 390.0,
            y: 320.0,
            width: 40.0,
            height: 40.0,
        };
        assert_eq!(
            anchor_element(&text, &beside, page_size).unwrap().kind,
            "figure"
        );
        let elsewhere = Rect {
            x: 450.0,
            y: 700.0,
            width: 20.0,
            height: 20.0,
        };
        assert!(anchor_element(&text, &elsewhere, page_size).is_none());
    }
}
