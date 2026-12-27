//! Bidirectional capture in document coordinates. The two exposed viewports
//! bound a continuous interval. A proposal may extend one edge, leave the
//! interval intact or fail to establish a position. Only commit writes pixels.
mod alignment;
mod registration;
use alignment::{content_changed, patch_step, verify_step, Evidence};
use image::RgbaImage;
use registration::{OutputHistory, Viewport};
use std::collections::VecDeque;

use crate::domain::AppError;

const MIN_MEANINGFUL_DELTA: u32 = 4;
const MAX_UNMATCHED_FRAMES: usize = 3;
const MAX_OUTPUT_BYTES: usize = 128 * 1024 * 1024;
const MAX_OUTPUT_HEIGHT: usize = 32_768;

/// The matching routines always see the upper viewport first. Changing direction
/// swaps two references, never the row order of the captured pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Edge {
    Top,
    Bottom,
}

impl Edge {
    fn opposite(self) -> Self {
        match self {
            Self::Top => Self::Bottom,
            Self::Bottom => Self::Top,
        }
    }

    fn ordered<'a>(
        self,
        anchor: &'a RgbaImage,
        incoming: &'a RgbaImage,
    ) -> (&'a RgbaImage, &'a RgbaImage) {
        match self {
            Self::Top => (incoming, anchor),
            Self::Bottom => (anchor, incoming),
        }
    }

    fn from_delta(delta: i32) -> Self {
        if delta < 0 {
            Self::Top
        } else {
            Self::Bottom
        }
    }

    fn signed(self, distance: u32) -> i32 {
        match self {
            Self::Top => -(distance as i32),
            Self::Bottom => distance as i32,
        }
    }
}

/// Values form the typed return contract of etch_core_stitcher_push.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i32)]
pub(crate) enum FrameMatch {
    Unchanged = 0,
    Appended = 1,
    LostOverlap = 2,
    Pending = 3,
    Unmatched = 4,
}

struct Endpoints {
    active: Edge,
    latest: Viewport,
    other: Option<Viewport>,
}

impl Endpoints {
    fn new(first: RgbaImage) -> Self {
        Self {
            active: Edge::Bottom,
            latest: first.into(),
            other: None,
        }
    }

    fn at(&self, edge: Edge) -> &Viewport {
        if edge == self.active {
            &self.latest
        } else {
            self.other.as_ref().unwrap_or(&self.latest)
        }
    }

    fn extend(&mut self, edge: Edge, frame: Viewport) {
        let old = std::mem::replace(&mut self.latest, frame);
        if self.active != edge || self.other.is_none() {
            self.other = Some(old);
        }
        self.active = edge;
    }
}

pub struct ScrollStitcher {
    width: u32,
    ends: Endpoints,
    fixed_rows: [u32; 2],
    output: VecDeque<u8>,
    history: OutputHistory,
    last_delta: Option<u32>,
    last_step: Option<ScrollStep>,
    expected_delta: Option<u32>,
    matched_frames: usize,
    unmatched_frames: usize,
    resynchronizations: usize,
    pending: Option<PendingStep>,
    detached: bool,
    max_output_height: u32,
    hit_output_limit: bool,
}

struct PendingStep {
    edge: Edge,
    frame: Viewport,
    step: ScrollStep,
}

enum Registration {
    Extend(Edge, ScrollStep),
    Covered,
    Unknown,
}

impl ScrollStitcher {
    pub fn new(first: RgbaImage) -> Self {
        Self::with_output_budget(first, MAX_OUTPUT_BYTES)
    }

    fn with_output_budget(first: RgbaImage, bytes: usize) -> Self {
        let row_bytes = first.width() as usize * 4;
        let max_output_height = (bytes / row_bytes.max(1)).min(MAX_OUTPUT_HEIGHT) as u32;
        Self {
            width: first.width(),
            ends: Endpoints::new(first.clone()),
            max_output_height: max_output_height.max(first.height()),
            fixed_rows: [0; 2],
            output: first.into_raw().into(),
            history: OutputHistory::default(),
            last_delta: None,
            last_step: None,
            expected_delta: None,
            matched_frames: 0,
            unmatched_frames: 0,
            resynchronizations: 0,
            pending: None,
            detached: false,
            hit_output_limit: false,
        }
    }

    fn leading_edge(&self) -> Edge {
        self.pending.as_ref().map_or(self.ends.active, |p| p.edge)
    }

    fn anchor(&self, edge: Edge) -> &Viewport {
        if let Some(pending) = &self.pending {
            if pending.edge == edge {
                return &pending.frame;
            }
        }
        self.ends.at(edge)
    }

    pub fn push(&mut self, frame: RgbaImage) -> bool {
        self.match_frame(frame) == FrameMatch::Appended
    }

    // FFI supplies a borrowed slice, native Rust callers an owned Vec.
    // Inspect stationary frames in place. Only persist owned pixels.
    pub(crate) fn match_frame<C>(
        &mut self,
        frame: image::ImageBuffer<image::Rgba<u8>, C>,
    ) -> FrameMatch
    where
        C: std::ops::Deref<Target = [u8]> + AsRef<[u8]> + Into<Vec<u8>>,
    {
        self.last_step = None;
        let expected = self.expected_delta.take();
        if self.reached_output_limit() || frame.dimensions() != self.ends.latest.dimensions() {
            return FrameMatch::Unchanged;
        }
        if !content_changed(self.anchor(self.leading_edge()), &frame, 3) {
            // The initial screenshot and stream may round sRGB differently.
            if self.matched_frames == 0
                && self.pending.is_none()
                && !self.detached
                && self.ends.latest.as_raw().as_slice() != frame.as_raw().as_ref()
                && self
                    .ends
                    .latest
                    .iter()
                    .zip(frame.iter())
                    .all(|(a, b)| a.abs_diff(*b) <= 3)
            {
                self.ends.latest = frame.into();
            }
            self.unmatched_frames = 0;
            return if self.pending.is_some() {
                FrameMatch::Pending
            } else {
                FrameMatch::Unchanged
            };
        }
        let frame = Viewport::from(frame);
        let (edge, step) = match self.register(&frame, expected) {
            Registration::Extend(edge, step) => (edge, step),
            Registration::Covered => {
                self.unmatched_frames = 0;
                return FrameMatch::Unchanged;
            }
            Registration::Unknown => {
                self.unmatched_frames = self.unmatched_frames.saturating_add(1);
                return if self.unmatched_frames == MAX_UNMATCHED_FRAMES {
                    FrameMatch::LostOverlap
                } else {
                    FrameMatch::Unmatched
                };
            }
        };
        self.unmatched_frames = 0;
        if self.pending.is_some() {
            // Only report this frame as appended if it became the new anchor.
            return if self.flush_pending() && self.append_step(edge, frame, step) {
                FrameMatch::Appended
            } else {
                FrameMatch::Unchanged
            };
        }
        if self.output_height().saturating_add(self.growth(edge, step)) > self.max_output_height {
            self.hit_output_limit = true;
            return FrameMatch::Unchanged;
        }
        self.pending = Some(PendingStep { edge, frame, step });
        FrameMatch::Pending
    }

    fn register(&mut self, frame: &Viewport, expected: Option<u32>) -> Registration {
        let near = self.leading_edge();
        let shared = self.ends.other.is_none() && self.pending.is_none();
        let span = self.output_height().saturating_sub(frame.height())
            + self.pending.as_ref().map_or(0, |p| p.step.delta);
        let previous = self
            .pending
            .as_ref()
            .map(|p| p.step.delta)
            .or(self.last_delta);
        let mut covered = false;
        for edge in [near, near.opposite()] {
            // The initial viewport represents both ends. The sign of the
            // measured travel selects its edge without registering it twice.
            if shared && edge != near {
                break;
            }
            let anchor = self.anchor(edge);
            let prior = previous.filter(|_| edge == near).map(|d| edge.signed(d));
            let Some(shift) = registration::viewport_translation(anchor, frame, prior) else {
                continue;
            };
            let distance = shift.unsigned_abs();
            let direction = Edge::from_delta(shift);
            if distance < MIN_MEANINGFUL_DELTA {
                covered = true;
                continue;
            }
            if !shared && direction != edge {
                if distance <= span {
                    return Registration::Covered;
                }
                // Past the other end. Measure from there so only the new rows grow.
                continue;
            }
            let (upper, lower) = direction.ordered(anchor, frame);
            return verify_step(upper, lower, distance, Evidence::Correspondence)
                .map_or(Registration::Covered, |step| {
                    Registration::Extend(direction, step)
                });
        }
        if covered || self.already_captured(frame) {
            return Registration::Covered;
        }
        // A template may fit at both ends. Never use iteration order to
        // resolve two competing guesses about which end should grow.
        let estimate = |edge: Edge| {
            let (upper, lower) = edge.ordered(self.anchor(edge), frame);
            patch_step(upper, lower, expected.or(previous))
        };
        match (estimate(Edge::Top), estimate(Edge::Bottom)) {
            (Some(step), None) => Registration::Extend(Edge::Top, step),
            (None, Some(step)) => Registration::Extend(Edge::Bottom, step),
            _ => Registration::Unknown,
        }
    }

    fn already_captured(&mut self, frame: &RgbaImage) -> bool {
        self.history.contains(&self.output, frame)
    }

    fn trim(&self, edge: Edge, step: ScrollStep) -> u32 {
        let fixed = self.fixed_rows[edge as usize];
        if fixed != 0 {
            fixed
        } else {
            match edge {
                Edge::Top => step.top_trim,
                Edge::Bottom => step.bottom_trim,
            }
        }
    }

    fn growth(&self, edge: Edge, step: ScrollStep) -> u32 {
        step.delta
            + if self.detached {
                self.trim(edge, step)
            } else {
                0
            }
    }

    fn append_step(&mut self, edge: Edge, frame: Viewport, step: ScrollStep) -> bool {
        let top = self.trim(Edge::Top, step);
        let bottom = self.trim(Edge::Bottom, step);
        if step.delta < MIN_MEANINGFUL_DELTA || step.delta + top + bottom >= frame.height() {
            return false;
        }
        let fixed = self.trim(edge, step);
        let growth = self.growth(edge, step);
        let stride = self.width as usize * 4;
        let length = (step.delta + fixed) as usize * stride;
        if stride == 0 || !self.reserve_appended_rows(growth) {
            return false;
        }
        // Replace the previous sticky band and add only newly exposed rows.
        // Both endpoints include their sticky pixels exactly once in output.
        let pixels = frame.as_raw();
        let inserted = match edge {
            Edge::Top => &pixels[..length],
            Edge::Bottom => &pixels[pixels.len() - length..],
        };
        let added = growth as usize * stride;
        match edge {
            Edge::Top => {
                self.output.resize(self.output.len() + added, 0);
                self.output.rotate_right(added);
                let (a, b) = self.output.as_mut_slices();
                let split = length.min(a.len());
                a[..split].copy_from_slice(&inserted[..split]);
                b[..length - split].copy_from_slice(&inserted[split..]);
            }
            Edge::Bottom => {
                let keep = self.output.len() + added - length;
                self.output.truncate(keep);
                self.output.extend(inserted);
            }
        }
        self.history
            .replace_edge(edge, (length - added) / stride, inserted, stride);
        self.fixed_rows[edge as usize] = fixed;
        self.ends.extend(edge, frame);
        self.detached = false;
        self.last_delta = Some(step.delta);
        self.last_step = Some(step);
        self.expected_delta = None;
        self.matched_frames += 1;
        self.unmatched_frames = 0;
        true
    }

    fn reserve_appended_rows(&mut self, count: u32) -> bool {
        let next_height = self.output_height().saturating_add(count);
        if self.hit_output_limit || next_height > self.max_output_height {
            self.hit_output_limit = true;
            return false;
        }
        let row_bytes = self.width as usize * 4;
        let needed_bytes = next_height as usize * row_bytes;
        if needed_bytes > self.output.capacity() {
            let target = self
                .output
                .capacity()
                .saturating_mul(2)
                .min(self.max_output_height as usize * row_bytes)
                .max(needed_bytes);
            // Growing a wrapped deque via realloc retained large resident
            // mappings across repeated captures on macOS. Copy only live rows
            // into a fresh allocation, and keep the old image on failure.
            let mut next = Vec::new();
            if next.try_reserve_exact(target).is_err() {
                self.hit_output_limit = true;
                return false;
            }
            let (head, tail) = self.output.as_slices();
            next.extend_from_slice(head);
            next.extend_from_slice(tail);
            self.output = next.into();
        }
        true
    }

    pub fn reached_output_limit(&self) -> bool {
        self.hit_output_limit || self.output_height() >= self.max_output_height
    }

    pub fn extending_up(&self) -> bool {
        self.leading_edge() == Edge::Top
    }

    pub fn current_frame(&self) -> &RgbaImage {
        &self.ends.latest
    }

    pub fn last_match(&self) -> Option<(u32, f32)> {
        self.last_step.map(|step| (step.delta, step.score))
    }

    pub fn resynchronizations(&self) -> usize {
        self.resynchronizations + usize::from(self.unmatched_frames >= MAX_UNMATCHED_FRAMES)
    }

    pub fn matched_frames(&self) -> usize {
        self.matched_frames
    }

    pub fn output_height(&self) -> u32 {
        (self.output.len() / (self.width as usize * 4).max(1)) as u32
    }

    pub fn set_expected_delta(&mut self, signed_delta: i32) {
        let magnitude = signed_delta.unsigned_abs();
        self.expected_delta = (magnitude >= MIN_MEANINGFUL_DELTA).then_some(magnitude);
    }

    pub fn resync(&mut self, frame: RgbaImage) -> bool {
        if frame.dimensions() != self.ends.latest.dimensions() {
            return false;
        }
        // A large jump can leave no reliable overlap. Keep the newest frame as
        // the next anchor so later frames can recover instead of stalling the
        // whole session; the skipped gap is reported to the UI as a
        // resynchronization rather than being treated as a fatal error.
        self.resynchronizations += 1;
        self.ends = Endpoints::new(frame);
        self.fixed_rows = [0; 2];
        self.detached = true;
        self.last_delta = None;
        self.last_step = None;
        self.unmatched_frames = 0;
        self.pending = None;
        self.expected_delta = None;
        true
    }

    pub fn append_signed(&mut self, frame: RgbaImage, delta: i32) -> bool {
        let edge = Edge::from_delta(delta);
        self.recover(edge, frame, delta.unsigned_abs())
    }

    pub fn append_with_delta(&mut self, frame: RgbaImage, delta: u32) -> bool {
        self.recover(Edge::Bottom, frame, delta)
    }

    fn recover(&mut self, edge: Edge, frame: RgbaImage, delta: u32) -> bool {
        // Vision compares against the last committed viewport. An inward
        // movement relative to that viewport cannot extend the opposite end.
        if self.reached_output_limit()
            || (self.ends.other.is_some() && edge != self.ends.active)
            || frame.dimensions() != self.ends.latest.dimensions()
            || delta < MIN_MEANINGFUL_DELTA
            || delta >= frame.height()
            || self
                .pending
                .as_ref()
                .is_some_and(|p| p.edge != edge || delta < p.step.delta)
            || !content_changed(&self.ends.latest, &frame, 3)
        {
            return false;
        }
        let (upper, lower) = edge.ordered(&self.ends.latest, &frame);
        let evidence = match registration::translation(upper, lower, None) {
            Some(shift) if shift == delta as i32 => Evidence::Correspondence,
            Some(_) => return false,
            None => Evidence::Estimate(0.0),
        };
        let Some(step) = verify_step(upper, lower, delta, evidence) else {
            return false;
        };
        if matches!(evidence, Evidence::Estimate(_)) && self.already_captured(&frame) {
            return false;
        }
        let appended = self.append_step(edge, frame.into(), step);
        if appended {
            self.pending = None;
        }
        appended
    }

    fn flush_pending(&mut self) -> bool {
        if let Some(pending) = self.pending.take() {
            self.append_step(pending.edge, pending.frame, pending.step)
        } else {
            false
        }
    }

    pub fn finish(mut self) -> Result<RgbaImage, AppError> {
        // A capture that never scrolled is a valid one-viewport result. The
        // caller distinguishes it from a successful stitch by inspecting the
        // matched-frame count and supplies the appropriate user message.
        //
        // The live path normally confirms a pending step with the next
        // frame. At Done the user has explicitly sealed the current viewport,
        // so its already verified step must not be left behind.
        self.flush_pending();
        let output = Vec::from(self.output);
        if self.width == 0 || output.is_empty() {
            return Err(AppError::Stitch("长图尺寸无效".to_owned()));
        }
        let height = (output.len() / (self.width as usize * 4)) as u32;
        RgbaImage::from_raw(self.width, height, output)
            .ok_or_else(|| AppError::Stitch("长图内存布局无效".to_owned()))
    }

    pub fn preview(&self, max_width: u32, max_height: u32) -> Result<RgbaImage, AppError> {
        let row_bytes = self.width as usize * 4;
        let height = self.output_height();
        if self.width == 0 || height == 0 {
            return Err(AppError::Stitch("预览内存布局无效".to_owned()));
        }
        let scale = (1.0_f64)
            .min(max_width.max(1) as f64 / self.width as f64)
            .min(max_height.max(1) as f64 / height as f64);
        let target_width = ((self.width as f64 * scale).round() as u32).max(1);
        let target_height = ((height as f64 * scale).round() as u32).max(1);
        let (front, back) = self.output.as_slices();
        let read_pixel = |offset: usize| -> [u8; 4] {
            let bytes = if offset >= front.len() {
                &back[offset - front.len()..]
            } else {
                &front[offset..]
            };
            if let Some(pixel) = bytes.first_chunk::<4>() {
                *pixel
            } else {
                // An externally supplied Vec may have an odd spare capacity.
                std::array::from_fn(|c| self.output[offset + c])
            }
        };
        // Reuse quarter-pixel positions across rows. Neither the four integer
        // divisions nor the row offsets need to be recomputed per output pixel.
        let positions = |coordinate: u32, source: u32, target: u32| {
            [1, 3].map(|quarter| {
                (((u64::from(coordinate) * 4 + quarter) * u64::from(source))
                    / (u64::from(target) * 4)) as usize
            })
        };
        let columns: Vec<_> = (0..target_width)
            .map(|x| positions(x, self.width, target_width).map(|offset| offset * 4))
            .collect();
        let mut preview = RgbaImage::new(target_width, target_height);
        for (y, row) in preview.rows_mut().enumerate() {
            let [top, bottom] =
                positions(y as u32, height, target_height).map(|offset| offset * row_bytes);
            for (out, &[left, right]) in row.zip(&columns) {
                let a = read_pixel(top + left);
                let b = read_pixel(top + right);
                let c = read_pixel(bottom + left);
                let d = read_pixel(bottom + right);
                out.0 = std::array::from_fn(|i| {
                    ((u16::from(a[i]) + u16::from(b[i]) + u16::from(c[i]) + u16::from(d[i])) / 4)
                        as u8
                });
            }
        }
        Ok(preview)
    }
}

#[cfg(test)]
pub fn stitch_downward(frames: &[RgbaImage]) -> Result<RgbaImage, AppError> {
    let Some(first) = frames.first() else {
        return Err(AppError::Stitch("没有可用截图帧".to_owned()));
    };
    let mut stitcher = ScrollStitcher::new(first.clone());
    for frame in frames.iter().skip(1) {
        stitcher.push(frame.clone());
    }
    stitcher.flush_pending();
    stitcher.finish()
}

#[derive(Debug, Clone, Copy)]
struct ScrollStep {
    top_trim: u32,
    delta: u32,
    bottom_trim: u32,
    score: f32,
}

#[cfg(test)]
mod tests;
