//! Background rasterisation of pages with typst-render.
//!
//! A few worker threads draw pages on the CPU. The viewer hands over the
//! pages it wants, most important first; that list replaces whatever was
//! still queued, so pages scrolled past are never drawn. A page is cheap to
//! hand over: its frames are shared with the document.
//!
//! A texture is known by the fingerprint of its page, not by compilation, so
//! a page that an edit left alone keeps its texture.

use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use futures::channel::mpsc::UnboundedSender;
use gpui::RenderImage;
use typst::utils::Scalar;
use typst_layout::Page;
use typst_render::RenderOptions;

/// Scales are quantised to thousandths so that requests and textures can be
/// compared exactly.
pub fn quantize_scale(scale: f32) -> u32 {
    (scale * 1000.0).round().max(1.0) as u32
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Job {
    pub page: usize,
    /// Fingerprint of the page drawn.
    pub hash: u128,
    pub scale_milli: u32,
}

impl Job {
    fn scale(&self) -> f32 {
        self.scale_milli as f32 / 1000.0
    }
}

pub struct Rendered {
    pub job: Job,
    pub image: Arc<RenderImage>,
    pub took: Duration,
}

#[derive(Default)]
struct State {
    queue: Vec<(Job, Page)>,
    in_progress: Vec<Job>,
    shutdown: bool,
}

type Shared = Arc<(Mutex<State>, Condvar)>;

pub struct RenderPool {
    shared: Shared,
}

impl RenderPool {
    pub fn new(worker_count: usize, results: UnboundedSender<Rendered>) -> Self {
        let shared: Shared = Arc::default();
        for index in 0..worker_count.max(1) {
            let shared = shared.clone();
            let results = results.clone();
            thread::Builder::new()
                .name(format!("typster-render-{index}"))
                .spawn(move || worker(shared, results))
                .expect("cannot start a render thread");
        }
        Self { shared }
    }

    /// Replaces the queue with `jobs`, leaving out those already drawing.
    pub fn request(&self, jobs: Vec<(Job, Page)>) {
        let (lock, condvar) = &*self.shared;
        let mut state = lock.lock().unwrap();
        let in_progress = std::mem::take(&mut state.in_progress);
        state.queue = jobs
            .into_iter()
            .filter(|(job, _)| !in_progress.contains(job))
            .collect();
        state.in_progress = in_progress;
        if !state.queue.is_empty() {
            condvar.notify_all();
        }
    }
}

impl Drop for RenderPool {
    fn drop(&mut self) {
        let (lock, condvar) = &*self.shared;
        lock.lock().unwrap().shutdown = true;
        condvar.notify_all();
    }
}

fn worker(shared: Shared, results: UnboundedSender<Rendered>) {
    let (lock, condvar) = &*shared;
    loop {
        let (job, page) = {
            let mut state = lock.lock().unwrap();
            loop {
                if state.shutdown {
                    return;
                }
                if !state.queue.is_empty() {
                    let (job, page) = state.queue.remove(0);
                    state.in_progress.push(job);
                    break (job, page);
                }
                state = condvar.wait(state).unwrap();
            }
        };
        let started = Instant::now();
        let image = to_image(&page, job.scale());
        let took = started.elapsed();
        lock.lock()
            .unwrap()
            .in_progress
            .retain(|other| *other != job);
        if results
            .unbounded_send(Rendered { job, image, took })
            .is_err()
        {
            return;
        }
    }
}

/// Draws a page to RGBA bytes: `(width, height, pixels)`. Pages are drawn
/// on their fill, white unless they say otherwise.
pub fn rasterize(page: &Page, scale: f32) -> (u32, u32, Vec<u8>) {
    let pixmap = typst_render::render(
        page,
        &RenderOptions {
            pixel_per_pt: Scalar::new(f64::from(scale)),
            render_bleed: false,
        },
    );
    (pixmap.width(), pixmap.height(), pixmap.take())
}

/// Draws a page into an image GPUI can upload.
pub fn to_image(page: &Page, scale: f32) -> Arc<RenderImage> {
    let (width, height, mut pixels) = rasterize(page, scale);
    // GPUI expects premultiplied BGRA, and tiny-skia gives premultiplied
    // RGBA.
    for pixel in pixels.as_chunks_mut::<4>().0 {
        pixel.swap(0, 2);
    }
    let buffer = image::RgbaImage::from_raw(width, height, pixels)
        .expect("typst-render returned a buffer of the wrong size");
    Arc::new(RenderImage::new(vec![image::Frame::new(buffer)]))
}
