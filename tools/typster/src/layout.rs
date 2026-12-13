//! Where each page sits in the scrollable column, in logical pixels.

use std::ops::Range;

use crate::document::PageInfo;

/// Vertical space between pages and above the first one.
pub const PAGE_GAP: f32 = 12.0;
/// Horizontal space kept around the widest page: none, so that fitting the
/// width fills the window from edge to edge.
pub const MARGIN: f32 = 0.0;
pub const MIN_ZOOM: f32 = 0.1;
pub const MAX_ZOOM: f32 = 6.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Zoom {
    /// The widest page fills the window width, and follows resizes.
    FitWidth,
    /// Logical pixels per point.
    Fixed(f32),
}

pub struct Layout {
    /// Logical pixels per point.
    pub zoom: f32,
    tops: Vec<f32>,
    sizes: Vec<(f32, f32)>,
    max_width: f32,
    pub content_width: f32,
    pub content_height: f32,
}

impl Layout {
    pub fn new(pages: &[PageInfo], zoom: Zoom, viewport_width: f32) -> Self {
        let widest = pages.iter().map(|page| page.width).fold(1.0, f32::max);
        let zoom = match zoom {
            Zoom::FitWidth if pages.is_empty() => 1.0,
            Zoom::FitWidth => (viewport_width - 2.0 * MARGIN) / widest,
            Zoom::Fixed(zoom) => zoom,
        }
        .clamp(MIN_ZOOM, MAX_ZOOM);

        let mut tops = Vec::with_capacity(pages.len());
        let mut sizes = Vec::with_capacity(pages.len());
        let mut y = PAGE_GAP;
        for page in pages {
            let size = (page.width * zoom, page.height * zoom);
            tops.push(y);
            sizes.push(size);
            y += size.1 + PAGE_GAP;
        }
        let max_width = widest * zoom;
        Self {
            zoom,
            tops,
            sizes,
            max_width,
            content_width: max_width + 2.0 * MARGIN,
            content_height: y,
        }
    }

    pub fn page_count(&self) -> usize {
        self.tops.len()
    }

    pub fn top(&self, page: usize) -> f32 {
        self.tops.get(page).copied().unwrap_or(0.0)
    }

    pub fn size(&self, page: usize) -> (f32, f32) {
        self.sizes.get(page).copied().unwrap_or((1.0, 1.0))
    }

    /// The page at content height `y`, and how far down that page `y` is as
    /// a fraction of its height. A point in the gap below a page belongs to
    /// that page, with a fraction above 1.
    pub fn locate(&self, y: f32) -> (usize, f32) {
        if self.tops.is_empty() {
            return (0, 0.0);
        }
        let page = self.tops.partition_point(|top| *top <= y).saturating_sub(1);
        let (_, height) = self.sizes[page];
        (page, (y - self.tops[page]) / height)
    }

    /// The page shown at the top of a viewport starting at `y`. The gap above
    /// a page counts as part of it, so a page whose top edge is just in view
    /// is the current one.
    pub fn page_at_top(&self, y: f32) -> usize {
        self.tops
            .partition_point(|top| *top <= y + PAGE_GAP + 0.5)
            .saturating_sub(1)
    }

    /// Scroll offset that shows the top of `page`, with half a gap above it.
    pub fn scroll_to_page(&self, page: usize) -> f32 {
        if self.tops.is_empty() {
            return 0.0;
        }
        (self.tops[page.min(self.tops.len() - 1)] - PAGE_GAP / 2.0).max(0.0)
    }

    /// Inverse of [`Layout::locate`].
    pub fn y_of(&self, page: usize, fraction: f32) -> f32 {
        if self.tops.is_empty() {
            return 0.0;
        }
        let page = page.min(self.tops.len() - 1);
        self.tops[page] + fraction * self.sizes[page].1
    }

    /// Left edge of a page on screen. Pages are centred while they fit in the
    /// window, otherwise the column scrolls horizontally.
    pub fn page_x(&self, page: usize, viewport_width: f32, scroll_x: f32) -> f32 {
        let (width, _) = self.size(page);
        if self.content_width <= viewport_width {
            (viewport_width - width) / 2.0
        } else {
            MARGIN + (self.max_width - width) / 2.0 - scroll_x
        }
    }

    pub fn max_scroll(&self, viewport_width: f32, viewport_height: f32) -> (f32, f32) {
        (
            (self.content_width - viewport_width).max(0.0),
            (self.content_height - viewport_height).max(0.0),
        )
    }

    /// Pages that intersect the content range `top..bottom`.
    pub fn visible_pages(&self, top: f32, bottom: f32) -> Range<usize> {
        let first = self
            .tops
            .iter()
            .zip(&self.sizes)
            .position(|(page_top, (_, height))| page_top + height > top)
            .unwrap_or(self.tops.len());
        let end = self.tops.partition_point(|page_top| *page_top < bottom);
        first..end.max(first)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn a4_pages(count: usize) -> Vec<PageInfo> {
        vec![
            PageInfo {
                width: 595.0,
                height: 842.0,
                hash: 0,
            };
            count
        ]
    }

    #[test]
    fn fit_width_fills_the_window_minus_margins() {
        let layout = Layout::new(&a4_pages(3), Zoom::FitWidth, 595.0 + 2.0 * MARGIN);
        assert!((layout.zoom - 1.0).abs() < 1e-6);
        assert_eq!(layout.page_x(0, 595.0 + 2.0 * MARGIN, 0.0), MARGIN);
    }

    #[test]
    fn locate_and_y_of_round_trip() {
        let layout = Layout::new(&a4_pages(3), Zoom::Fixed(1.0), 800.0);
        let y = layout.y_of(1, 0.25);
        let (page, fraction) = layout.locate(y);
        assert_eq!(page, 1);
        assert!((fraction - 0.25).abs() < 1e-5);
    }

    #[test]
    fn gap_below_a_page_belongs_to_it() {
        let layout = Layout::new(&a4_pages(2), Zoom::Fixed(1.0), 800.0);
        let (page, fraction) = layout.locate(layout.top(0) + 842.0 + PAGE_GAP / 2.0);
        assert_eq!(page, 0);
        assert!(fraction > 1.0);
    }

    #[test]
    fn page_steps_land_on_page_tops() {
        let layout = Layout::new(&a4_pages(3), Zoom::Fixed(1.0), 800.0);
        // From the very top, and from each page's own scroll position, the
        // current page is the one whose top is in view.
        assert_eq!(layout.page_at_top(0.0), 0);
        for page in 0..3 {
            assert_eq!(layout.page_at_top(layout.scroll_to_page(page)), page);
        }
        // Halfway down a page, that page is still the current one.
        assert_eq!(layout.page_at_top(layout.top(1) + 400.0), 1);
    }

    #[test]
    fn visible_pages_cover_the_viewport() {
        let layout = Layout::new(&a4_pages(5), Zoom::Fixed(1.0), 800.0);
        let top = layout.top(1) + 100.0;
        assert_eq!(layout.visible_pages(top, top + 900.0), 1..3);
        assert_eq!(layout.visible_pages(0.0, 1.0), 0..0);
        assert_eq!(layout.visible_pages(0.0, PAGE_GAP + 1.0), 0..1);
    }
}
