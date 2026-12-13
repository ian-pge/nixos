//! Catppuccin Latte: light, as word processors and readers of documents are,
//! beside Zed and the desktop in Macchiato. Its colours are deeper than
//! Macchiato's pastels: over the white pages, they are laid thinly.

use gpui::{Rgba, rgb};

/// Around the pages: a grey a little darker than the window, so that the
/// white pages stand out.
pub fn desk() -> Rgba {
    rgb(0xdce0e8)
}

/// The status bar and the side panel.
pub fn mantle() -> Rgba {
    rgb(0xe6e9ef)
}

/// The fields and the bubbles.
pub fn base() -> Rgba {
    rgb(0xeff1f5)
}

/// Borders.
pub fn surface0() -> Rgba {
    rgb(0xccd0da)
}

pub fn overlay0() -> Rgba {
    rgb(0x9ca0b0)
}

pub fn subtext0() -> Rgba {
    rgb(0x6c6f85)
}

pub fn text() -> Rgba {
    rgb(0x4c4f69)
}

pub fn red() -> Rgba {
    rgb(0xd20f39)
}

/// Lines found by a search flash in yellow, and highlights are yellow.
pub fn yellow() -> Rgba {
    rgb(0xdf8e1d)
}

/// The accent: the line cursor and the selection.
pub fn sapphire() -> Rgba {
    rgb(0x209fb5)
}

/// Text search matches.
pub fn peach() -> Rgba {
    rgb(0xfe640b)
}

/// The note being looked at.
pub fn mauve() -> Rgba {
    rgb(0x8839ef)
}

/// What was just written: the bar beside it, and its lines highlighted.
pub fn pink() -> Rgba {
    rgb(0xea76cb)
}

/// The live connection to Zed, and resolved notes.
pub fn green() -> Rgba {
    rgb(0x40a02b)
}

pub fn page() -> Rgba {
    rgb(0xffffff)
}

pub const UI_FONT: &str = "Ubuntu Nerd Font";
/// For what is written as in Vim, where every character is as wide.
pub const MONO_FONT: &str = "JetBrainsMono Nerd Font";
