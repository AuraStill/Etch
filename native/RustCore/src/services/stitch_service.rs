//! 增量向下滚动长图拼接引擎（`DownwardStitcher`）。
//!
//! 核心阶段：
//! 1. 扫描线快速位移估计（`scanline_translation`）处理纯垂直平滑滚动；
//! 2. 固定顶栏/底栏检测（`detect_fixed_top` / `detect_fixed_bottom`），避免重复拼接固定导航条；
//! 3. 栈上零堆分配 `LumaStats` 行对比 + Patch 结构评分 + 全重叠行验证（`overlap_agrees`）；
//! 4. 严格执行 128 MiB / 32,768 px 内存与高度上限，并提供零克隆 2×2 实时缩略预览。

mod registration;
use image::RgbaImage;
use registration::{scanline_translation, OutputHistory};

use crate::domain::AppError;

const MIN_MATCH_SCORE: f32 = 0.82;
const ROW_SAMPLES: u32 = 36;
const COLUMN_SAMPLES: u32 = 64;
const MIN_CONTENT_OVERLAP: u32 = 24;
const MIN_FIXED_FOOTER: u32 = 6;
const PATCH_ROWS: u32 = 20;
const PATCH_HEIGHT: u32 = 5;
const PATCH_COLUMNS: usize = 64;
const MIN_PATCH_SCORE: f32 = 0.88;
const MIN_RELAXED_SCORE: f32 = 0.88;
const MIN_MEANINGFUL_DELTA: u32 = 4;
const MIN_DISTINCT_DELTA_MARGIN: f32 = 0.012;
const MAX_UNMATCHED_FRAMES: usize = 3;
const MAX_PATCH_CANDIDATES: usize = 24;
const MAX_OUTPUT_BYTES: usize = 128 * 1024 * 1024;
const MAX_OUTPUT_HEIGHT: usize = 32_768;

pub struct DownwardStitcher {
    width: u32,
    previous: RgbaImage,
    output: Vec<u8>,
    history: OutputHistory,
    last_delta: Option<u32>,
    last_step: Option<ScrollStep>,
    expected_delta: Option<u32>,
    matched_frames: usize,
    unmatched_frames: usize,
    resynchronizations: usize,
    fixed_footer: Option<FixedFooter>,
    tentative: Option<TentativeStep>,
    previous_is_output_tail: bool,
    lost_overlap_on_push: bool,
    max_output_height: u32,
    hit_output_limit: bool,
}

struct FixedFooter {
    rows: u32,
    rgba: Vec<u8>,
}

struct TentativeStep {
    frame: RgbaImage,
    step: ScrollStep,
}

impl DownwardStitcher {
    pub fn new(first: RgbaImage) -> Self {
        Self::with_output_budget(first, MAX_OUTPUT_BYTES)
    }

    fn with_output_budget(first: RgbaImage, bytes: usize) -> Self {
        let row_bytes = first.width() as usize * 4;
        let max_output_height = (bytes / row_bytes.max(1)).min(MAX_OUTPUT_HEIGHT) as u32;
        Self {
            width: first.width(),
            previous: first.clone(),
            max_output_height: max_output_height.max(first.height()),
            output: first.into_raw(),
            history: OutputHistory::default(),
            last_delta: None,
            last_step: None,
            expected_delta: None,
            matched_frames: 0,
            unmatched_frames: 0,
            resynchronizations: 0,
            fixed_footer: None,
            tentative: None,
            previous_is_output_tail: true,
            lost_overlap_on_push: false,
            hit_output_limit: false,
        }
    }

    pub fn push(&mut self, frame: RgbaImage) -> bool {
        self.last_step = None;
        self.lost_overlap_on_push = false;
        if self.reached_output_limit() || frame.dimensions() != self.previous.dimensions() {
            return false;
        }

        // A single candidate can be caused by focus/layout repainting. Hold it
        // until the next changed frame confirms the same vertical motion, then
        // commit both steps. Continuous scrolling normally supplies many
        // candidates; a one-frame visual jitter no longer corrupts the output.
        if let Some(tentative) = self.tentative.as_ref() {
            let changed = content_changed(&tentative.frame, &frame, 3);
            if !changed {
                return false;
            }
            let shift = scanline_translation(&tentative.frame, &frame);
            // A bounce is relative to the furthest verified viewport, even
            // before the two-step commit. Never replace it with a shorter one.
            if shift.is_some_and(|value| value <= 0) {
                self.unmatched_frames = 0;
                return false;
            }
            if shift.is_none() && self.already_captured(&frame) {
                self.unmatched_frames = 0;
                return false;
            }
            if let Some(step) = self.confirm_tentative(&frame, shift) {
                return self.append_step(frame, step);
            }
        }

        // Ignore title-bar activation, cursor and small repaint changes.
        let changed = content_changed(&self.previous, &frame, 3);
        if !changed {
            // A still first stream frame can differ by a rounding unit from
            // the single-frame screenshot. Match subsequent frames against
            // that exact stream rendering, without changing output pixels.
            if self.matched_frames == 0
                && self.tentative.is_none()
                && self.previous_is_output_tail
                && self
                    .previous
                    .iter()
                    .zip(frame.iter())
                    .all(|(a, b)| a.abs_diff(*b) <= 3)
            {
                self.previous = frame;
                self.unmatched_frames = 0;
            }
            return false;
        }
        let preferred_delta = self.expected_delta.take().or(self.last_delta);
        let shift = scanline_translation(&self.previous, &frame);
        if shift.is_some_and(|value| value < MIN_MEANINGFUL_DELTA as i32)
            || (shift.is_none() && self.already_captured(&frame))
        {
            self.unmatched_frames = 0;
            return false;
        }
        let Some(step) = find_scroll_step(&self.previous, &frame, preferred_delta, shift) else {
            // A distant jump has no defensible seam. Keep the trusted tail
            // and signal one gap per burst. Scrolling back can then bridge
            // the missing interval without splicing unrelated page content.
            self.unmatched_frames = self.unmatched_frames.saturating_add(1);
            self.lost_overlap_on_push = self.unmatched_frames == MAX_UNMATCHED_FRAMES;
            return false;
        };
        self.unmatched_frames = 0;
        // The UI checks the limit before consuming the stitcher at Done.
        // Never advertise a pending step that cannot fit in the final image.
        if self.would_exceed_limit(step) {
            let appended = self.flush_pending();
            self.hit_output_limit = true;
            return appended;
        }
        self.tentative = Some(TentativeStep { frame, step });
        false
    }

    fn already_captured(&mut self, frame: &RgbaImage) -> bool {
        let footer = self.fixed_footer.as_ref().map_or(0, |value| value.rows);
        self.history.contains(&self.output, frame, footer)
    }

    fn confirm_tentative(&mut self, frame: &RgbaImage, shift: Option<i32>) -> Option<ScrollStep> {
        let tentative = self.tentative.as_ref()?;
        let step = find_scroll_step(&tentative.frame, frame, Some(tentative.step.delta), shift)?;
        let bottom_trim = self.fixed_footer.as_ref().map_or_else(
            || {
                if tentative.step.bottom_trim > 0 {
                    tentative.step.bottom_trim
                } else {
                    step.bottom_trim
                }
            },
            |footer| footer.rows,
        );
        // The second offset is relative to the tentative frame.
        Self::source_rows(frame.height(), step, bottom_trim)?;
        let verified = self.tentative.take()?;
        self.append_step(verified.frame, verified.step)
            .then_some(step)
    }

    fn append_step(&mut self, frame: RgbaImage, step: ScrollStep) -> bool {
        // Once a fixed footer has been seen, keep excluding that band for
        // subsequent frames. Detection can temporarily miss a footer when a
        // progress indicator or date changes, and appending the band as page
        // content would duplicate it inside the final image.
        let bottom_trim = self
            .fixed_footer
            .as_ref()
            .map_or(step.bottom_trim, |footer| footer.rows);
        let Some(rows) = Self::source_rows(frame.height(), step, bottom_trim) else {
            return false;
        };
        if !self.reserve_appended_rows(step.delta + self.new_footer_rows(step)) {
            return false;
        }
        let row_bytes = self.width as usize * 4;
        if row_bytes == 0 {
            return false;
        }
        let source_start = rows.start as usize * row_bytes;
        let source_end = rows.end as usize * row_bytes;
        let Some(new_rows_slice) = frame.as_raw().get(source_start..source_end) else {
            return false;
        };
        if self.fixed_footer.is_none() && step.bottom_trim > 0 {
            let Some(footer_slice) = self.previous.as_raw().get(source_end..) else {
                return false;
            };
            let rgba = footer_slice.to_vec();
            if self.previous_is_output_tail {
                let Some(truncated_len) = self.output.len().checked_sub(rgba.len()) else {
                    return false;
                };
                // A footer may appear after several successful appends.
                self.output.truncate(truncated_len);
                self.history.truncate(truncated_len / row_bytes);
            }
            self.fixed_footer = Some(FixedFooter {
                rows: bottom_trim,
                rgba,
            });
        }
        self.output.extend_from_slice(new_rows_slice);
        // Preserve the bottom of the latest accepted viewport. A sticky footer
        // may change while scrolling, and a flat page margin can resemble one.
        if let Some(footer) = self.fixed_footer.as_mut() {
            if let Some(tail) = frame.as_raw().get(source_end..) {
                if tail.len() == footer.rgba.len() {
                    footer.rgba.copy_from_slice(tail);
                }
            }
        }
        self.previous = frame;
        self.previous_is_output_tail = true;
        self.last_delta = Some(step.delta);
        self.last_step = Some(step);
        self.expected_delta = None;
        self.matched_frames += 1;
        self.unmatched_frames = 0;
        true
    }

    fn source_rows(
        height: u32,
        step: ScrollStep,
        bottom_trim: u32,
    ) -> Option<std::ops::Range<u32>> {
        let end = height.checked_sub(bottom_trim)?;
        let start = end.checked_sub(step.delta)?;
        (start > step.top_trim && start < end).then_some(start..end)
    }

    fn new_footer_rows(&self, step: ScrollStep) -> u32 {
        if self.fixed_footer.is_none() && !self.previous_is_output_tail {
            step.bottom_trim
        } else {
            0
        }
    }

    fn would_exceed_limit(&self, step: ScrollStep) -> bool {
        self.output_height()
            .saturating_add(step.delta)
            .saturating_add(self.new_footer_rows(step))
            > self.max_output_height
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
            if self
                .output
                .try_reserve_exact(target - self.output.len())
                .is_err()
            {
                self.hit_output_limit = true;
                return false;
            }
        }
        true
    }

    pub fn reached_output_limit(&self) -> bool {
        self.hit_output_limit || self.output_height() >= self.max_output_height
    }

    pub fn current_frame(&self) -> &RgbaImage {
        &self.previous
    }

    pub(crate) fn lost_overlap_on_push(&self) -> bool {
        self.lost_overlap_on_push
    }

    pub(crate) fn has_pending_step(&self) -> bool {
        self.tentative.is_some()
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
        let footer = self
            .fixed_footer
            .as_ref()
            .map_or(0, |value| value.rgba.len());
        ((self.output.len() + footer) / (self.width as usize * 4).max(1)) as u32
    }

    pub fn set_expected_delta(&mut self, signed_delta: i32) {
        let magnitude = signed_delta.unsigned_abs();
        self.expected_delta = (magnitude >= MIN_MEANINGFUL_DELTA).then_some(magnitude);
    }

    pub fn resync(&mut self, frame: RgbaImage) -> bool {
        if frame.dimensions() != self.previous.dimensions() {
            return false;
        }
        // A large jump can leave no reliable overlap. Keep the newest frame as
        // the next anchor so later frames can recover instead of stalling the
        // whole session; the skipped gap is reported to the UI as a
        // resynchronization rather than being treated as a fatal error.
        self.resynchronizations += 1;
        self.previous = frame;
        self.previous_is_output_tail = false;
        self.last_delta = None;
        self.last_step = None;
        self.unmatched_frames = 0;
        self.tentative = None;
        self.expected_delta = None;
        true
    }

    pub fn append_with_delta(&mut self, frame: RgbaImage, delta: u32) -> bool {
        if frame.dimensions() != self.previous.dimensions()
            || delta < MIN_MEANINGFUL_DELTA
            || delta >= frame.height()
            || self
                .tentative
                .as_ref()
                .is_some_and(|pending| delta < pending.step.delta)
            || !content_changed(&self.previous, &frame, 3)
        {
            return false;
        }
        let bottom_trim = self.fixed_footer.as_ref().map_or_else(
            || detect_fixed_bottom(&self.previous, &frame),
            |footer| footer.rows,
        );
        let step = ScrollStep {
            top_trim: 0,
            delta,
            bottom_trim,
            score: 0.0,
        };
        match scanline_translation(&self.previous, &frame) {
            Some(shift) if shift != delta as i32 => return false,
            None if self.already_captured(&frame)
                || !overlap_agrees(&self.previous, &frame, step) =>
            {
                return false
            }
            _ => {}
        }
        let appended = self.append_step(frame, step);
        if appended {
            self.tentative = None;
        }
        appended
    }

    fn flush_pending(&mut self) -> bool {
        if let Some(tentative) = self.tentative.take() {
            self.append_step(tentative.frame, tentative.step)
        } else {
            false
        }
    }

    pub fn finish(mut self) -> Result<RgbaImage, AppError> {
        // A capture that never scrolled is a valid one-viewport result. The
        // caller distinguishes it from a successful stitch by inspecting the
        // matched-frame count and supplies the appropriate user message.
        //
        // The live path normally confirms a tentative step with the next
        // frame. At Done the user has explicitly sealed the current viewport,
        // so its already verified step must not be left behind.
        self.flush_pending();
        let mut output = self.output;
        if let Some(footer) = self.fixed_footer {
            output.extend_from_slice(&footer.rgba);
        }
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
        let footer = self
            .fixed_footer
            .as_ref()
            .map_or(&[][..], |footer| footer.rgba.as_slice());
        let read_pixel = |x: usize, y: usize| -> [u8; 4] {
            let offset = y
                .saturating_mul(row_bytes)
                .saturating_add(x.saturating_mul(4));
            let slice = if offset < self.output.len() {
                self.output.get(offset..offset + 4)
            } else {
                let footer_offset = offset - self.output.len();
                footer.get(footer_offset..footer_offset + 4)
            };
            slice
                .and_then(|bytes| bytes.try_into().ok())
                .unwrap_or([0, 0, 0, 255])
        };
        // Sample the stitched rows directly, keeping preview cost proportional
        // to the preview dimensions regardless of the accumulated image size.
        Ok(RgbaImage::from_fn(target_width, target_height, |x, y| {
            let sample = |coordinate: u32, source: u32, target: u32, quarter: u64| {
                (((u64::from(coordinate) * 4 + quarter) * u64::from(source))
                    / (u64::from(target) * 4)) as usize
            };
            let left = sample(x, self.width, target_width, 1);
            let right = sample(x, self.width, target_width, 3);
            let top = sample(y, height, target_height, 1);
            let bottom = sample(y, height, target_height, 3);
            let pixels = [
                read_pixel(left, top),
                read_pixel(right, top),
                read_pixel(left, bottom),
                read_pixel(right, bottom),
            ];
            image::Rgba(std::array::from_fn(|channel| {
                (pixels
                    .iter()
                    .map(|pixel| u16::from(pixel[channel]))
                    .sum::<u16>()
                    / 4) as u8
            }))
        }))
    }
}

#[cfg(test)]
pub fn stitch_downward(frames: &[RgbaImage]) -> Result<RgbaImage, AppError> {
    let Some(first) = frames.first() else {
        return Err(AppError::Stitch("没有可用截图帧".to_owned()));
    };
    let mut stitcher = DownwardStitcher::new(first.clone());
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

struct MatchCandidate {
    top_trim: u32,
    delta: u32,
    bottom_trim: u32,
    content_score: f32,
    fixed_score: f32,
    adjustment: f32,
    preliminary_score: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum OffsetVerdict {
    Verified,
    Rejected,
    Blank,
    NoEvidence,
}

// Whole-overlap voting is adapted from Snapzy's BSD-3-Clause scrolling
// capture offset verifier. See docs/THIRD-PARTY-NOTICES.md.
struct VerificationRow {
    y: u32,
    columns: Vec<u32>,
    values: Vec<u8>,
    has_content: bool,
    is_informative: bool,
}

struct OffsetVerificationPlan<'a> {
    rows: Vec<VerificationRow>,
    previous: &'a RgbaImage,
    height: u32,
}

impl<'a> OffsetVerificationPlan<'a> {
    fn new(previous: &'a RgbaImage, current: &RgbaImage) -> Option<Self> {
        if previous.dimensions() != current.dimensions() {
            return None;
        }
        let width = current.width();
        let height = current.height();
        let row_step = (height / 160).max(1);
        let column_start = width / 10;
        let column_end = width.saturating_sub(width / 10).max(column_start + 1);
        let column_step = ((column_end - column_start) / 64).max(1);
        let mut rows = Vec::new();

        for y in (0..height).step_by(row_step as usize) {
            let mut columns = Vec::new();
            let mut values = Vec::new();
            let mut unchanged = 0_u32;
            let mut minimum = 255_u8;
            let mut maximum = 0_u8;
            let mut vertical_change = 0_u8;
            let row_above = y.saturating_sub(1);
            let mut samples = 0_u32;
            for x in (column_start..column_end).step_by(column_step as usize) {
                let value = pixel_luma(current.get_pixel(x, y).0);
                let neighbour_x = (x + column_step).min(column_end - 1);
                let neighbour = pixel_luma(current.get_pixel(neighbour_x, y).0);
                let above = pixel_luma(current.get_pixel(x, row_above).0);
                minimum = minimum.min(value);
                maximum = maximum.max(value);
                vertical_change = vertical_change.max(value.abs_diff(above));
                samples += 1;
                if value.abs_diff(neighbour) < 12 {
                    continue;
                }
                columns.push(x);
                values.push(value);
                if value.abs_diff(pixel_luma(previous.get_pixel(x, y).0)) <= 6 {
                    unchanged += 1;
                }
            }
            let spread = (maximum - minimum).max(vertical_change);
            if samples == 0 || spread < 12 {
                continue;
            }
            let stayed_ratio = unchanged as f32 / columns.len().max(1) as f32;
            rows.push(VerificationRow {
                y,
                has_content: true,
                is_informative: columns.len() >= 3 && stayed_ratio < 0.8,
                columns,
                values,
            });
        }
        if rows.len() < 4 {
            return None;
        }
        Some(Self {
            rows,
            previous,
            height,
        })
    }

    fn verdict(&self, offset: u32, top_trim: u32, bottom_trim: u32) -> OffsetVerdict {
        if offset == 0 {
            return OffsetVerdict::Rejected;
        }
        let content_bottom = self.height.saturating_sub(bottom_trim);
        let upper = content_bottom.saturating_sub(offset);
        if upper.saturating_sub(top_trim) < 16 {
            return OffsetVerdict::NoEvidence;
        }
        let mut rows_with_content = 0_u32;
        let mut informative_rows = 0_u32;
        let mut matching_rows = 0_u32;
        for row in &self.rows {
            if row.y < top_trim || row.y >= upper {
                continue;
            }
            if row.has_content {
                rows_with_content += 1;
            }
            if !row.is_informative {
                continue;
            }
            informative_rows += 1;
            let matching_columns = row
                .columns
                .iter()
                .zip(row.values.iter())
                .filter(|(x, value)| {
                    pixel_luma(self.previous.get_pixel(**x, row.y + offset).0).abs_diff(**value)
                        <= 24
                })
                .count();
            if matching_columns as f32 / row.columns.len().max(1) as f32 >= 0.8 {
                matching_rows += 1;
            }
        }
        if rows_with_content < 4 {
            OffsetVerdict::Blank
        } else if informative_rows < 4 {
            OffsetVerdict::NoEvidence
        } else if matching_rows as f32 / informative_rows.max(1) as f32 >= 0.5 {
            OffsetVerdict::Verified
        } else {
            OffsetVerdict::Rejected
        }
    }
}

/// Check the proposed seam in both images. A near-white strip can match
/// another blank strip while the text above it has moved in the opposite
/// direction (Safari's elastic overscroll). Score ink from either image so a
/// missing title counts against a match just as much as a duplicated title.
fn overlap_agrees(a: &RgbaImage, b: &RgbaImage, step: ScrollStep) -> bool {
    let start = step.top_trim;
    let end = b
        .height()
        .saturating_sub(step.bottom_trim)
        .saturating_sub(step.delta);
    if end <= start + 4 {
        return false;
    }
    let distance =
        |p: &[u8; 4], q: &[u8; 4]| (0..3).map(|c| p[c].abs_diff(q[c])).max().unwrap_or(0);
    let mut samples = 0;
    let mut consistent = 0;
    let mut edges = 0;
    let mut aligned_edges = 0;
    let mut low = u8::MAX;
    let mut high = 0;
    for y in (start..end - 2).step_by(((end - start) / 100).max(1) as usize) {
        for x in (1..b.width().saturating_sub(2)).step_by((b.width() / 96).max(1) as usize) {
            let old = &a.get_pixel(x, y + step.delta).0;
            let new = &b.get_pixel(x, y).0;
            let error = distance(old, new);
            samples += 1;
            consistent += u32::from(error <= 10);
            let luma = pixel_luma(*new);
            low = low.min(luma);
            high = high.max(luma);
            if distance(new, &b.get_pixel(x + 2, y + 2).0) >= 12
                || distance(old, &a.get_pixel(x + 2, y + step.delta + 2).0) >= 12
            {
                edges += 1;
                aligned_edges += u32::from(error <= 28);
            }
        }
    }
    samples > 0
        && consistent * 100 >= samples * 88
        && if edges >= 8 {
            aligned_edges * 100 >= edges * 75
        } else {
            high.saturating_sub(low) >= 8 && consistent * 100 >= samples * 98
        }
}

fn find_scroll_step(
    previous: &RgbaImage,
    next: &RgbaImage,
    preferred_delta: Option<u32>,
    shift: Option<i32>,
) -> Option<ScrollStep> {
    if previous.dimensions() != next.dimensions() {
        return None;
    }
    let height = previous.height();
    let minimum_overlap = minimum_overlap(height);
    if height < minimum_overlap * 3 {
        return None;
    }
    if let Some(shift) = shift {
        if shift < MIN_MEANINGFUL_DELTA as i32 {
            return None;
        }
        let delta = shift as u32;
        let bottom_trim = detect_fixed_bottom(previous, next);
        if delta + bottom_trim < height {
            return Some(ScrollStep {
                top_trim: 0,
                delta,
                bottom_trim,
                score: 1.0,
            });
        }
    }
    let detected_top = detect_fixed_top(previous, next);
    let top_candidates = if detected_top > 0 {
        vec![0, detected_top]
    } else {
        vec![0]
    };
    // Only remove a bottom band when it remains genuinely fixed and contains
    // enough visible structure. Blank margins are deliberately ignored: they
    // can look identical across frames but become real page content later.
    let detected_bottom = detect_fixed_bottom(previous, next);
    let verifier = OffsetVerificationPlan::new(previous, next);
    let bottom_candidates = if detected_bottom >= MIN_FIXED_FOOTER {
        vec![0, detected_bottom]
    } else {
        vec![0]
    };
    let candidates = collect_scroll_candidates(
        previous,
        next,
        preferred_delta,
        minimum_overlap,
        &top_candidates,
        &bottom_candidates,
    );
    let strict = select_best_patch_candidate(previous, next, candidates, verifier.as_ref())
        .filter(|step| step.delta >= MIN_MEANINGFUL_DELTA && step.score >= MIN_MATCH_SCORE);
    let best = strict
        .or_else(|| {
            find_scroll_step_relaxed_with_chrome(
                previous,
                next,
                preferred_delta,
                verifier.as_ref(),
                detected_top,
                detected_bottom,
            )
        })
        .or_else(|| {
            find_expected_low_overlap_step(previous, next, preferred_delta, verifier.as_ref())
        })?;
    let refined = refine_scroll_step(previous, next, best, minimum_overlap, verifier.as_ref());
    overlap_agrees(previous, next, refined).then_some(refined)
}

fn collect_scroll_candidates(
    previous: &RgbaImage,
    next: &RgbaImage,
    preferred_delta: Option<u32>,
    minimum_overlap: u32,
    top_candidates: &[u32],
    bottom_candidates: &[u32],
) -> Vec<MatchCandidate> {
    let height = previous.height();
    let mut candidates = Vec::new();
    for &top_trim in top_candidates {
        let fixed_header_score = fixed_region_score(previous, next, 0, top_trim);
        if top_trim > 0 && fixed_header_score < 0.58 {
            continue;
        }
        for &bottom_trim in bottom_candidates {
            let max_delta = height.saturating_sub(top_trim + bottom_trim + minimum_overlap);
            if max_delta == 0 {
                continue;
            }
            let fixed_footer_score =
                fixed_region_score(previous, next, height.saturating_sub(bottom_trim), height);
            if bottom_trim > 0 && fixed_footer_score < 0.78 {
                continue;
            }
            let fixed_score = fixed_header_score.min(fixed_footer_score);
            // Prefer the smallest fixed chrome region when content evidence
            // is otherwise equivalent, but let real non-empty chrome win.
            let chrome_penalty = (top_trim + bottom_trim) as f32 / height.max(1) as f32 * 0.04;
            let delta_step = if max_delta >= 256 { 4 } else { 1 };
            for delta in (0..=max_delta).step_by(delta_step) {
                let content_score =
                    score_candidate_rows(previous, next, top_trim, bottom_trim, delta);
                let continuity_bonus = preferred_delta.map_or(0.0, |preferred| {
                    let distance = preferred.abs_diff(delta);
                    let window = (height / 8).max(24);
                    if distance <= window {
                        0.025 * (1.0 - distance as f32 / window as f32)
                    } else {
                        0.0
                    }
                });
                let adjustment = continuity_bonus - chrome_penalty;
                candidates.push(MatchCandidate {
                    top_trim,
                    delta,
                    bottom_trim,
                    content_score,
                    fixed_score,
                    adjustment,
                    preliminary_score: content_score * 0.82 + fixed_score * 0.12 + adjustment,
                });
            }
        }
    }
    // Structural row scoring is cheap and narrows hundreds of possible
    // offsets to a small set. Patch matching is the expensive stage, so only
    // validate the strongest candidates rather than every row offset.
    candidates.sort_by(|left, right| right.preliminary_score.total_cmp(&left.preliminary_score));
    candidates.truncate(MAX_PATCH_CANDIDATES);
    candidates
}

fn score_candidate_rows(
    previous: &RgbaImage,
    next: &RgbaImage,
    top_trim: u32,
    bottom_trim: u32,
    delta: u32,
) -> f32 {
    let available = previous.height() - top_trim - bottom_trim - delta;
    let rows = ROW_SAMPLES.min(available);
    let mut content_score = 0.0;
    let mut weighted_content_score = 0.0;
    let mut content_weight = 0.0;
    let mut activity_total = 0.0;
    let mut structural_penalty = 0.0;
    for sample in 0..rows {
        let offset = (sample * available.saturating_sub(1)) / rows.saturating_sub(1).max(1);
        let y_prev = top_trim + delta + offset;
        let y_next = top_trim + offset;
        let comparison = row_comparison(previous, y_prev, next, y_next);
        content_score += comparison.score;
        let weight = 0.08 + comparison.activity;
        weighted_content_score += comparison.score * weight;
        content_weight += weight;
        activity_total += comparison.activity;
        if comparison.activity >= 0.08 && comparison.score < 0.92 {
            structural_penalty += 0.92 - comparison.score;
        }
    }
    content_score /= rows.max(1) as f32;
    if activity_total / rows.max(1) as f32 >= 0.03 {
        content_score = weighted_content_score / content_weight.max(f32::EPSILON);
    }
    content_score - structural_penalty / rows.max(1) as f32 * 0.35
}

fn select_best_patch_candidate(
    previous: &RgbaImage,
    next: &RgbaImage,
    candidates: Vec<MatchCandidate>,
    verifier: Option<&OffsetVerificationPlan>,
) -> Option<ScrollStep> {
    let mut best: Option<ScrollStep> = None;
    for candidate in candidates {
        let patch_score = patch_match_score(
            previous,
            next,
            candidate.top_trim,
            candidate.bottom_trim,
            candidate.delta,
        );
        if patch_score < MIN_PATCH_SCORE {
            continue;
        }
        let verdict = verifier
            .map(|value| value.verdict(candidate.delta, candidate.top_trim, candidate.bottom_trim))
            .unwrap_or(OffsetVerdict::NoEvidence);
        if verdict == OffsetVerdict::Rejected {
            continue;
        }
        let verification_bonus = if verdict == OffsetVerdict::Verified {
            0.04
        } else {
            0.0
        };
        let score = patch_score * 0.72
            + candidate.content_score * 0.22
            + candidate.fixed_score * 0.06
            + candidate.adjustment
            + verification_bonus;
        if best.is_none_or(|current| score > current.score + 0.00001) {
            best = Some(ScrollStep {
                top_trim: candidate.top_trim,
                delta: candidate.delta,
                bottom_trim: candidate.bottom_trim,
                score,
            });
        }
    }
    best
}

fn refine_scroll_step(
    previous: &RgbaImage,
    next: &RgbaImage,
    mut best: ScrollStep,
    minimum_overlap: u32,
    verifier: Option<&OffsetVerificationPlan>,
) -> ScrollStep {
    let height = previous.height();
    let max_delta = height.saturating_sub(best.top_trim + best.bottom_trim + minimum_overlap);
    let mut refined_delta = best.delta;
    let mut refined_score =
        direct_patch_score(previous, next, best.top_trim, best.bottom_trim, best.delta);
    for delta in best.delta.saturating_sub(3)..=best.delta.saturating_add(3) {
        if delta < MIN_MEANINGFUL_DELTA || delta > max_delta {
            continue;
        }
        let verdict = verifier
            .map(|value| value.verdict(delta, best.top_trim, best.bottom_trim))
            .unwrap_or(OffsetVerdict::NoEvidence);
        if verdict == OffsetVerdict::Rejected {
            continue;
        }
        let score = direct_patch_score(previous, next, best.top_trim, best.bottom_trim, delta);
        if score > refined_score + 0.00001 {
            refined_delta = delta;
            refined_score = score;
        }
    }
    best.delta = refined_delta;
    best.score = best.score.max(refined_score);
    best
}

/// A fast wheel or keyboard page can settle before the frame scheduler gets
/// another chance to commit, leaving only a shallow strip of overlap. The
/// normal search rejects that pair because there is too little content to
/// prove an offset independently. When the global scroll monitor supplied a
/// concrete expected travel, use it as a prior and accept only a nearby offset
/// that the whole-overlap verifier did not actively contradict.
fn find_expected_low_overlap_step(
    previous: &RgbaImage,
    next: &RgbaImage,
    preferred_delta: Option<u32>,
    verifier: Option<&OffsetVerificationPlan>,
) -> Option<ScrollStep> {
    let expected = preferred_delta?;
    if previous.dimensions() != next.dimensions() || !content_changed(previous, next, 80) {
        return None;
    }
    let height = previous.height();
    let maximum_delta = height.saturating_sub(16);
    let search_radius = (height / 10).max(48);
    let start = expected
        .saturating_sub(search_radius)
        .max(MIN_MEANINGFUL_DELTA);
    let end = expected.saturating_add(search_radius).min(maximum_delta);
    let mut best: Option<ScrollStep> = None;
    for delta in start..=end {
        let verdict = verifier
            .map(|value| value.verdict(delta, 0, 0))
            .unwrap_or(OffsetVerdict::NoEvidence);
        if verdict == OffsetVerdict::Rejected {
            continue;
        }
        let direct = direct_patch_score(previous, next, 0, 0, delta);
        if direct < 0.55 {
            continue;
        }
        let distance_penalty = expected.abs_diff(delta) as f32 / search_radius as f32 * 0.04;
        let score = direct - distance_penalty;
        if best.is_none_or(|current| score > current.score) {
            best = Some(ScrollStep {
                top_trim: 0,
                delta,
                bottom_trim: 0,
                score,
            });
        }
    }
    best
}

#[cfg_attr(not(test), allow(dead_code))]
fn find_scroll_step_relaxed(
    previous: &RgbaImage,
    next: &RgbaImage,
    preferred_delta: Option<u32>,
    verifier: Option<&OffsetVerificationPlan>,
) -> Option<ScrollStep> {
    if previous.dimensions() != next.dimensions() {
        return None;
    }
    let detected_top = detect_fixed_top(previous, next);
    let detected_bottom = detect_fixed_bottom(previous, next);
    find_scroll_step_relaxed_with_chrome(
        previous,
        next,
        preferred_delta,
        verifier,
        detected_top,
        detected_bottom,
    )
}

fn find_scroll_step_relaxed_with_chrome(
    previous: &RgbaImage,
    next: &RgbaImage,
    preferred_delta: Option<u32>,
    verifier: Option<&OffsetVerificationPlan>,
    detected_top: u32,
    detected_bottom: u32,
) -> Option<ScrollStep> {
    if previous.dimensions() != next.dimensions() {
        return None;
    }
    let height = previous.height();
    let minimum_overlap = minimum_overlap(height);
    if height < minimum_overlap * 3 {
        return None;
    }
    let top_candidates = if detected_top > 0 {
        vec![detected_top, 0]
    } else {
        vec![0]
    };
    let bottom_candidates = if detected_bottom >= MIN_FIXED_FOOTER {
        vec![detected_bottom, 0]
    } else {
        vec![0]
    };
    let mut candidates = Vec::new();
    for &top_trim in &top_candidates {
        for &bottom_trim in &bottom_candidates {
            let max_delta = height.saturating_sub(top_trim + bottom_trim + minimum_overlap);
            if max_delta == 0 {
                continue;
            }
            let coarse_step: u32 = if max_delta >= 320 { 6 } else { 2 };
            let mut deltas = (1..=max_delta)
                .step_by(coarse_step as usize)
                .collect::<Vec<_>>();
            let selected = preferred_delta
                .filter(|delta| *delta > 0 && *delta <= max_delta)
                .unwrap_or(1);
            for offset in
                selected.saturating_sub(coarse_step)..=selected.saturating_add(coarse_step)
            {
                if offset > 0 && offset <= max_delta && !deltas.contains(&offset) {
                    deltas.push(offset);
                }
            }
            for delta in deltas {
                if delta < MIN_MEANINGFUL_DELTA {
                    continue;
                }
                let available = height - top_trim - bottom_trim - delta;
                let rows = 32_u32.min(available);
                if rows == 0 {
                    continue;
                }
                let mut scores = [(0.0_f32, 0.0_f32); 32];
                let mut active_rows = 0_u32;
                for (sample, score) in (0..rows).zip(&mut scores) {
                    let offset =
                        sample * available.saturating_sub(1) / rows.saturating_sub(1).max(1);
                    let comparison = relaxed_row_comparison(
                        previous,
                        top_trim + delta + offset,
                        next,
                        top_trim + offset,
                    );
                    if comparison.1 >= 0.015 {
                        active_rows += 1;
                    }
                    *score = comparison;
                }
                if active_rows < (rows / 10).max(2) {
                    continue;
                }
                let scores = scores.get_mut(..rows as usize)?;
                scores.sort_unstable_by(|left, right| right.0.total_cmp(&left.0));
                let retained = (scores.len() * 3 / 4).max(1);
                let content_score = scores
                    .iter()
                    .take(retained)
                    .map(|value| value.0)
                    .sum::<f32>()
                    / retained as f32;
                let continuity_bonus = preferred_delta.map_or(0.0, |preferred| {
                    let distance = preferred.abs_diff(delta);
                    let window = (height / 6).max(32);
                    if distance <= window {
                        0.025 * (1.0 - distance as f32 / window as f32)
                    } else {
                        0.0
                    }
                });
                let score = content_score + continuity_bonus;
                if score >= MIN_RELAXED_SCORE {
                    let verdict = verifier
                        .map(|value| value.verdict(delta, top_trim, bottom_trim))
                        .unwrap_or(OffsetVerdict::NoEvidence);
                    if verdict == OffsetVerdict::Rejected {
                        continue;
                    }
                    candidates.push(ScrollStep {
                        top_trim,
                        delta,
                        bottom_trim,
                        score: score
                            + if verdict == OffsetVerdict::Verified {
                                0.035
                            } else {
                                0.0
                            },
                    });
                }
            }
        }
    }
    candidates.sort_by(|left, right| right.score.total_cmp(&left.score));
    let best = candidates.first().copied()?;
    let has_ambiguous_distinct_shift = candidates.iter().skip(1).any(|candidate| {
        candidate.delta.abs_diff(best.delta) > 3
            && candidate.score + MIN_DISTINCT_DELTA_MARGIN > best.score
    });
    if best.score < 0.99 && has_ambiguous_distinct_shift {
        None
    } else {
        Some(best)
    }
}

fn relaxed_row_comparison(
    previous: &RgbaImage,
    previous_y: u32,
    next: &RgbaImage,
    next_y: u32,
) -> (f32, f32) {
    let width = previous.width().min(next.width());
    let start = width / 10;
    let end = width.saturating_sub(width / 10).max(start + 1);
    let step = ((end - start) / 48).max(1);
    let mut difference = 0_u64;
    let mut samples = 0_u64;
    let mut luma_stats = LumaStats::default();
    for x in (start..end).step_by(step as usize) {
        let left = previous.get_pixel(x, previous_y).0;
        let right = next.get_pixel(x, next_y).0;
        difference += (0..3)
            .map(|channel| u64::from(left[channel].abs_diff(right[channel])))
            .sum::<u64>();
        luma_stats.push(luma(left));
        samples += 1;
    }
    if samples == 0 {
        return (0.0, 0.0);
    }
    (
        1.0 - difference as f32 / (samples as f32 * 3.0 * 255.0),
        luma_stats.activity(),
    )
}

fn minimum_overlap(height: u32) -> u32 {
    // A normal wheel flick often settles near three quarters of a viewport,
    // leaving materially less than height/6 in common. Snapzy's verifier
    // accepts 16 informative rows; keep Etch conservative but scale that
    // expectation down so a real 180-row overlap on a Retina viewport is not
    // discarded before scoring even starts.
    let scaled = if height <= 512 {
        height / 6
    } else {
        height / 12
    };
    MIN_CONTENT_OVERLAP.max(scaled)
}

/// All callers need only a lower bound. Stop sampling once that bound is
/// met rather than reading the entire viewport on every moving frame.
fn content_changed(previous: &RgbaImage, next: &RgbaImage, per_mille: u64) -> bool {
    let height = previous.height().min(next.height());
    let width = previous.width().min(next.width());
    let top = height / 8;
    let bottom = height.saturating_mul(7) / 8;
    let samples = u64::from((bottom - top).div_ceil(4)) * u64::from(width.div_ceil(4));
    let required = samples.saturating_mul(per_mille).div_ceil(1000);
    let mut changed = 0;
    for y in (top..bottom).step_by(4) {
        for x in (0..width).step_by(4) {
            let a = previous.get_pixel(x, y).0;
            let b = next.get_pixel(x, y).0;
            if a.iter().zip(b).take(3).any(|(l, r)| l.abs_diff(r) > 4) {
                changed += 1;
                if changed >= required {
                    return true;
                }
            }
        }
    }
    false
}

fn patch_match_score(
    previous: &RgbaImage,
    next: &RgbaImage,
    top_trim: u32,
    bottom_trim: u32,
    delta: u32,
) -> f32 {
    let height = previous.height();
    let content_bottom = height.saturating_sub(bottom_trim);
    let available = content_bottom.saturating_sub(top_trim + delta);
    if available < PATCH_HEIGHT {
        return 0.0;
    }
    let max_y = available.saturating_sub(PATCH_HEIGHT);
    let mut block_scores = [0.0_f32; PATCH_ROWS as usize];
    let mut count = 0;
    for patch in 0..PATCH_ROWS {
        let y = if PATCH_ROWS == 1 {
            0
        } else {
            patch * max_y / (PATCH_ROWS - 1)
        };
        let next_y = top_trim + y;
        let previous_y = next_y + delta;
        let (next_signature, next_active, next_count) = block_signature(next, next_y);
        let (previous_signature, previous_active, previous_count) =
            block_signature(previous, previous_y);
        if next_count.max(previous_count) < 4 {
            continue;
        }
        let mut difference = 0.0;
        let mut active = 0_u32;
        for column in 0..PATCH_COLUMNS {
            if next_active[column] || previous_active[column] {
                for channel in 0..3 {
                    difference += (next_signature[column][channel]
                        - previous_signature[column][channel])
                        .abs();
                }
                active += 1;
            }
        }
        if active >= 4 {
            if let Some(score) = block_scores.get_mut(count) {
                *score = 1.0 - difference / (active as f32 * 3.0 * 255.0);
                count += 1;
            }
        }
    }
    let direct_score = direct_patch_score(previous, next, top_trim, bottom_trim, delta);
    if count < 6 {
        return direct_score;
    }
    block_scores.sort_unstable_by(|a, b| b.total_cmp(a));
    let retained = count * 3 / 4;
    let structural_score = block_scores.iter().take(retained).sum::<f32>() / retained as f32;
    structural_score * 0.85 + direct_score * 0.15
}

fn direct_patch_score(
    previous: &RgbaImage,
    next: &RgbaImage,
    top_trim: u32,
    bottom_trim: u32,
    delta: u32,
) -> f32 {
    let content_bottom = previous.height().saturating_sub(bottom_trim);
    let available = content_bottom.saturating_sub(top_trim + delta);
    if available < PATCH_HEIGHT {
        return 0.0;
    }
    let max_y = available.saturating_sub(PATCH_HEIGHT);
    let column_step = (next.width() / PATCH_COLUMNS as u32).max(1);
    let mut difference = 0_u64;
    let mut samples = 0_u64;
    for patch in 0..PATCH_ROWS {
        let y = if PATCH_ROWS <= 1 {
            0
        } else {
            patch * max_y / (PATCH_ROWS - 1)
        };
        for row in 0..PATCH_HEIGHT {
            let next_y = top_trim + y + row;
            let previous_y = next_y + delta;
            for x in (0..next.width()).step_by(column_step as usize) {
                let a = previous.get_pixel(x, previous_y).0;
                let b = next.get_pixel(x, next_y).0;
                difference += (0..3)
                    .map(|channel| u64::from(a[channel].abs_diff(b[channel])))
                    .sum::<u64>();
                samples += 3;
            }
        }
    }
    if samples == 0 {
        return 0.0;
    }
    1.0 - difference as f32 / (samples as f32 * 255.0)
}

fn block_signature(
    image: &RgbaImage,
    start_y: u32,
) -> ([[f32; 3]; PATCH_COLUMNS], [bool; PATCH_COLUMNS], u32) {
    let row_step = (image.width() / PATCH_COLUMNS as u32).max(1);
    let mut averages = [[0.0_f32; 3]; PATCH_COLUMNS];
    let mut minimum = [[255.0_f32; 3]; PATCH_COLUMNS];
    let mut maximum = [[0.0_f32; 3]; PATCH_COLUMNS];
    for (column, x) in (0..image.width())
        .step_by(row_step as usize)
        .take(PATCH_COLUMNS)
        .enumerate()
    {
        for row in 0..PATCH_HEIGHT {
            let pixel = image
                .get_pixel(x, (start_y + row).min(image.height() - 1))
                .0;
            for channel in 0..3 {
                let value = f32::from(pixel[channel]);
                averages[column][channel] += value;
                minimum[column][channel] = minimum[column][channel].min(value);
                maximum[column][channel] = maximum[column][channel].max(value);
            }
        }
        for value in &mut averages[column] {
            *value /= PATCH_HEIGHT as f32;
        }
    }

    let mut active = [false; PATCH_COLUMNS];
    let mut count = 0_u32;
    for column in 0..PATCH_COLUMNS {
        let vertical_contrast = (0..3)
            .map(|channel| maximum[column][channel] - minimum[column][channel])
            .fold(0.0, f32::max);
        let left = column.saturating_sub(1);
        let right = (column + 1).min(PATCH_COLUMNS - 1);
        let horizontal_contrast = (0..3)
            .map(|channel| (averages[right][channel] - averages[left][channel]).abs())
            .fold(0.0, f32::max);
        if vertical_contrast >= 18.0 || horizontal_contrast >= 8.0 {
            active[column] = true;
            count += 1;
        }
    }
    (averages, active, count)
}

fn detect_fixed_top(previous: &RgbaImage, next: &RgbaImage) -> u32 {
    let height = previous.height().min(next.height());
    let limit = height / 3;
    let step = (height / 240).max(2);
    let window = (height / 16).max(24);
    for y in (0..limit).step_by(step as usize) {
        let end = (y + window).min(height);
        if end <= y {
            continue;
        }
        let rows = ROW_SAMPLES.min(end - y);
        let mut score = 0.0;
        for sample in 0..rows {
            let offset = (sample * (end - y - 1)) / rows.saturating_sub(1).max(1);
            score += row_comparison(previous, y + offset, next, y + offset).score;
        }
        if score / (rows.max(1) as f32) < 0.92 {
            return y;
        }
    }
    limit
}

// A changing clock or counter can break exact row equality inside an
// otherwise opaque toolbar. Follow its dominant background up to a shared
// horizontal edge, accepting only a sharp transition in both viewports.
fn solid_footer_height(a: &RgbaImage, b: &RgbaImage, limit: u32) -> Option<u32> {
    let height = a.height();
    let columns = a.width().min(COLUMN_SAMPLES);
    if columns < 8 || height == 0 {
        return None;
    }
    let color = a.get_pixel(a.width() / 2, height - 1).0;
    let fraction = |image: &RgbaImage, y: u32| {
        let mut hits = 0;
        for i in 0..columns {
            let x = i * (image.width() / columns);
            let pixel = image.get_pixel(x, y).0;
            if (0..3).all(|c| pixel[c].abs_diff(color[c]) <= 10) {
                hits += 1;
            }
        }
        hits * 100 / columns
    };
    for n in 0..=limit {
        let y = height - 1 - n;
        let old = fraction(a, y);
        let new = fraction(b, y);
        if old < 72 || new < 72 {
            return (n >= MIN_FIXED_FOOTER && old < 25 && new < 25).then_some(n);
        }
    }
    None
}

fn detect_fixed_bottom(previous: &RgbaImage, next: &RgbaImage) -> u32 {
    let height = previous.height().min(next.height());
    let limit = height / 3;
    if limit < MIN_FIXED_FOOTER {
        return 0;
    }
    if let Some(rows) = solid_footer_height(previous, next, limit) {
        return rows;
    }
    let mut matching_rows = 0_u32;
    let mut active_rows = 0_u32;
    for y in (height - limit..height).rev() {
        let comparison = row_comparison(previous, y, next, y);
        if comparison.score < 0.965 {
            break;
        }
        matching_rows += 1;
        if comparison.activity >= 0.035 {
            active_rows += 1;
        }
    }
    if matching_rows < MIN_FIXED_FOOTER {
        return 0;
    }
    // An opaque, flat bar has no internal texture. Require a strong edge
    // at the same boundary on both frames to distinguish it from whitespace.
    let boundary = height - matching_rows;
    let has_edge = |frame| row_comparison(frame, boundary, frame, boundary - 1).score < 0.82;
    if active_rows >= (matching_rows / 12).max(2)
        || (matching_rows < limit && has_edge(previous) && has_edge(next))
    {
        matching_rows
    } else {
        0
    }
}

fn fixed_region_score(previous: &RgbaImage, next: &RgbaImage, start_y: u32, end_y: u32) -> f32 {
    let height = end_y.saturating_sub(start_y);
    if height == 0 {
        return 1.0;
    }
    let rows = ROW_SAMPLES.min(height);
    let mut score = 0.0;
    for sample in 0..rows {
        let offset = (sample * height.saturating_sub(1)) / rows.saturating_sub(1).max(1);
        let y = start_y + offset;
        score += row_comparison(previous, y, next, y).score;
    }
    score / rows.max(1) as f32
}

struct RowComparison {
    score: f32,
    activity: f32,
}

#[derive(Default)]
struct LumaStats {
    sum: f64,
    sum_sq: f64,
    count: u32,
}

impl LumaStats {
    #[inline]
    fn push(&mut self, value: f32) {
        let value = f64::from(value);
        self.sum += value;
        self.sum_sq += value * value;
        self.count += 1;
    }

    #[inline]
    fn activity(&self) -> f32 {
        if self.count == 0 {
            return 0.0;
        }
        let n = f64::from(self.count);
        let mean = self.sum / n;
        let variance = (self.sum_sq / n - mean * mean).max(0.0);
        ((variance.sqrt() / 64.0) as f32).min(1.0)
    }
}

fn row_comparison(a: &RgbaImage, y_a: u32, b: &RgbaImage, y_b: u32) -> RowComparison {
    if a.width() != b.width() {
        return RowComparison {
            score: 0.0,
            activity: 0.0,
        };
    }
    let step = (a.width() / COLUMN_SAMPLES).max(1);
    let mut samples = 0;
    let mut near = 0_u64;
    let mut difference = 0_u64;
    let mut squared_difference = 0_u64;
    let mut left_luma = LumaStats::default();
    let mut right_luma = LumaStats::default();
    for x in (0..a.width()).step_by(step as usize) {
        let left = a.get_pixel(x, y_a);
        let right = b.get_pixel(x, y_b);
        let max_difference = left
            .0
            .iter()
            .zip(right.0.iter())
            .map(|(l, r)| l.abs_diff(*r))
            .max()
            .unwrap_or(0);
        if max_difference <= 8 {
            near += 1;
        }
        difference += u64::from(max_difference);
        squared_difference += u64::from(max_difference) * u64::from(max_difference);
        left_luma.push(luma(left.0));
        right_luma.push(luma(right.0));
        samples += 1;
    }
    if samples == 0 {
        return RowComparison {
            score: 0.0,
            activity: 0.0,
        };
    }
    let near_ratio = near as f32 / samples as f32;
    let normalized_difference = difference as f32 / (samples as f32 * 255.0);
    let normalized_rmse = (squared_difference as f32 / samples as f32).sqrt() / 255.0;
    RowComparison {
        score: near_ratio * 0.05
            + (1.0 - normalized_difference) * 0.35
            + (1.0 - normalized_rmse) * 0.6,
        activity: left_luma.activity().max(right_luma.activity()),
    }
}

fn luma(pixel: [u8; 4]) -> f32 {
    pixel[0] as f32 * 0.2126 + pixel[1] as f32 * 0.7152 + pixel[2] as f32 * 0.0722
}

fn pixel_luma(pixel: [u8; 4]) -> u8 {
    ((u32::from(pixel[0]) * 299 + u32::from(pixel[1]) * 587 + u32::from(pixel[2]) * 114) / 1_000)
        as u8
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgba;

    fn document_page(height: u32) -> RgbaImage {
        RgbaImage::from_fn(192, height, |x, y| {
            let n = y.wrapping_mul(0x9e37_79b9) ^ x.wrapping_mul(0x85eb_ca77);
            Rgba([n as u8, (n >> 16) as u8, (n >> 24) as u8, 255])
        })
    }

    #[test]
    fn contrast_matches_scroll_in_both_directions_after_color_rounding() {
        // No pixel colors match across captures. Only the shape of the
        // dark region survives, with a changing scrollbar in the gutter.
        let frame = |offset: u32, rounding: u8| {
            RgbaImage::from_fn(127, 80, |x, y| {
                let dark = x < 8 + y + offset || (x >= 125 && rounding == 0);
                let value = if dark { 24 } else { 230 } + rounding;
                Rgba([value, value, value, 255])
            })
        };
        let first = frame(0, 0);
        let second = frame(17, 1);
        assert_eq!(scanline_translation(&first, &second), Some(17));
        assert_eq!(scanline_translation(&second, &first), Some(-17));
    }

    #[test]
    fn moving_scrollbar_and_rerasterized_cards_resist_wrong_wheel_estimates() {
        let frame = |offset: u32, phase: u8| {
            RgbaImage::from_fn(640, 400, |x, y| {
                let row = offset + y;
                let ink = if (50..55).contains(&x) && row % 64 < 12 {
                    (row / 64) as u8 * 17
                } else if x >= 630 && (y + 400 - offset / 3) % 400 < 45 {
                    75
                } else {
                    ((x / 32 + row % 64) * 11 % 210) as u8
                };
                Rgba([ink + phase, ink + phase, ink + phase, 255])
            })
        };
        let mut stitcher = DownwardStitcher::new(frame(0, 0));
        for (y, phase) in [(93, 1), (186, 0), (144, 1), (207, 0), (297, 1), (340, 0)] {
            stitcher.set_expected_delta(157);
            stitcher.push(frame(y, phase));
        }
        let output = stitcher.finish().unwrap();
        assert_eq!(output.height(), 740);
        for y in 0..740 {
            let value = output.get_pixel(52, y).0[0];
            let expected = if y % 64 < 12 {
                (y / 64) as u8 * 17
            } else {
                ((1 + y % 64) * 11 % 210) as u8
            };
            assert!(value.abs_diff(expected) <= 1, "row {y}");
        }
    }

    #[test]
    fn solid_toolbar_must_not_occlude_rows_at_every_seam() {
        let page = document_page(500);
        let frame = |offset| {
            RgbaImage::from_fn(192, 200, |x, y| {
                if y >= 180 {
                    Rgba([15, 32, 40, 255])
                } else {
                    *page.get_pixel(x, y + offset)
                }
            })
        };
        let output = stitch_downward(&[frame(0), frame(50), frame(120), frame(176)]).unwrap();
        assert_eq!(output.height(), 376);
        assert!(output
            .rows()
            .take(356)
            .zip(page.rows())
            .all(|(a, b)| a.eq(b)));
    }

    #[test]
    fn pending_tail_is_not_shortened_by_reversing_before_done() {
        let page = document_page(274);
        let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
        let mut stitcher = DownwardStitcher::new(frame(0));
        stitcher.push(frame(74));
        stitcher.push(frame(53));
        assert_eq!(stitcher.finish().unwrap().height(), 274);
    }

    #[test]
    fn narrow_identifiers_between_sparse_columns_disambiguate_repeated_cards() {
        let page = RgbaImage::from_fn(960, 740, |x, y| {
            let local = y % 64;
            let marker = if (40..44).contains(&x) && local < 12 {
                (y / 64) as u8 * 21
            } else {
                0
            };
            Rgba([(local * 3) as u8, marker, (x * 3) as u8, 255])
        });
        let frame = |y| image::imageops::crop_imm(&page, 0, y, 960, 400).to_image();
        let mut stitcher = DownwardStitcher::new(frame(0));
        for y in [93, 186, 144, 207, 297, 340] {
            stitcher.set_expected_delta(157);
            stitcher.push(frame(y));
        }
        let output = stitcher.finish().unwrap();
        assert_eq!(output.height(), 740);
        assert!(output == page);
    }

    #[test]
    fn invalid_geometry_cannot_reach_pixel_reads() {
        assert!(DownwardStitcher::new(RgbaImage::new(0, 200))
            .finish()
            .is_err());
        let mut stitcher = DownwardStitcher::new(fixed_footer_frame(0));
        assert!(!stitcher.append_with_delta(fixed_footer_frame(64), u32::MAX));
    }

    #[test]
    fn rewind_beyond_one_screen_then_resume_does_not_reappend_history() {
        let page = document_page(920);
        let viewport = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
        let mut stitcher = DownwardStitcher::new(viewport(0));
        for y in [
            90, 180, 270, 360, 450, 540, 190, 130, 70, 130, 220, 310, 400, 490, 580, 670, 720,
        ] {
            stitcher.push(viewport(y));
        }
        let output = stitcher.finish().unwrap();
        assert_eq!(output.height(), page.height());
        assert_eq!(output, page);
    }

    #[test]
    fn a_single_unique_record_in_a_short_overlap_beats_two_repeated_cards() {
        let frame = |offset: u32| {
            RgbaImage::from_fn(320, 440, |x, y| {
                if !(36..422).contains(&y) {
                    return Rgba([15, y as u8, 30, 255]);
                }
                let row = y + offset;
                let marker = if (38..52).contains(&(row % 76)) && x < 80 {
                    (row / 76) as u8 * 13
                } else {
                    0
                };
                Rgba([(row % 76 * 3) as u8, marker, x as u8, 255])
            })
        };
        assert_eq!(scanline_translation(&frame(260), &frame(560)), Some(300));
        assert_eq!(scanline_translation(&frame(560), &frame(260)), Some(-300));
    }

    #[test]
    fn animated_chrome_and_two_badges_cannot_advance_a_pending_list() {
        let frame = |offset: u32, t: u32| {
            RgbaImage::from_fn(640, 440, |x, y| {
                if !(36..422).contains(&y) {
                    return Rgba([15, 30, if x < 240 { (t * 32) as u8 } else { 90 }, 255]);
                }
                if x > 550 && ((90 + t..120 + t).contains(&y) || (200 + t..206 + t).contains(&y)) {
                    return Rgba([150, (t * 40) as u8, 80, 255]);
                }
                let row = (y + offset) % 76;
                let ink = if row < 14 && x < 400 {
                    (x + row) as u8
                } else if row < 32 && (55..78).contains(&x) {
                    ((y + offset) / 76 * 13) as u8
                } else {
                    250
                };
                Rgba([ink, ink, ink, 255])
            })
        };
        let mut stitcher = DownwardStitcher::new(frame(0, 0));
        stitcher.push(frame(125, 1));
        for t in 2..6 {
            stitcher.push(frame(125, t));
        }
        assert_eq!(stitcher.resynchronizations(), 0);
        assert_eq!(stitcher.finish().unwrap().height(), 565);
    }

    #[test]
    fn a_moving_widget_cannot_vote_for_a_stationary_page() {
        let frame = |offset| {
            RgbaImage::from_fn(192, 320, |x, y| {
                if (100..160).contains(&y) && (30..105).contains(&x) {
                    let row: u32 = y + offset;
                    return Rgba([(row * 13) as u8, (row ^ x) as u8, 52, 255]);
                }
                Rgba([if y % 28 < 4 && x < 172 { 30 } else { 245 }; 4])
            })
        };
        let mut stitcher = DownwardStitcher::new(frame(0));
        for y in [13, 29, 51] {
            stitcher.push(frame(y));
        }
        assert_eq!(stitcher.finish().unwrap().height(), 320);
    }

    #[test]
    fn changing_footer_at_first_scroll_does_not_hide_the_last_text_lines() {
        let page = document_page(390);
        let frame = |offset| {
            RgbaImage::from_fn(192, 210, |x, y| {
                if y < 192 {
                    return *page.get_pixel(x, y + offset);
                }
                if (197..205).contains(&y) && (28..58).contains(&x) && offset > 0 {
                    return Rgba([232, 239, 242, 255]);
                }
                Rgba([15, 32, 40, 255])
            })
        };
        let result = stitch_downward(&[frame(0), frame(44), frame(103), frame(180)]).unwrap();
        assert_eq!(result.height(), 390);
        assert!(result
            .rows()
            .take(372)
            .zip(page.rows())
            .all(|(a, b)| a.eq(b)));
        assert!(result
            .rows()
            .skip(372)
            .zip(frame(180).rows().skip(192))
            .all(|(a, b)| a.eq(b)));
    }

    #[test]
    fn short_fixed_footer_is_present_exactly_once() {
        let page = document_page(400);
        let frame = |offset| {
            RgbaImage::from_fn(192, 210, |x, y| {
                if y >= 192 {
                    return Rgba([(x * 7) as u8, 18, 42, 255]);
                }
                *page.get_pixel(x, y + offset)
            })
        };
        let result = stitch_downward(&[frame(0), frame(44), frame(103), frame(180)]).unwrap();
        assert_eq!(result.height(), 390);
        assert!(result
            .rows()
            .take(372)
            .zip(page.rows())
            .all(|(a, b)| a.eq(b)));
        assert!(result
            .rows()
            .skip(372)
            .zip(frame(180).rows().skip(192))
            .all(|(a, b)| a.eq(b)));
    }

    #[test]
    fn periodic_rows_cannot_turn_a_small_reversal_into_a_forward_repeat() {
        let frame = |offset| {
            RgbaImage::from_fn(192, 320, |x, y| {
                let row: u32 = (y + offset) % 40;
                Rgba([(row * 6) as u8, (x * 3) as u8, (row * 5) as u8, 255])
            })
        };
        let mut stitcher = DownwardStitcher::new(frame(8));
        stitcher.set_expected_delta(32);
        stitcher.push(frame(0));
        assert!(!stitcher.append_with_delta(frame(0), 32));
        assert_eq!(stitcher.finish().unwrap().height(), 320);
    }

    #[test]
    fn an_oversized_first_step_signals_the_limit_before_done() {
        let page = document_page(400);
        let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
        let mut stitcher = DownwardStitcher::with_output_budget(frame(0), 192 * 4 * 260);
        assert!(!stitcher.push(frame(80)));
        assert!(stitcher.reached_output_limit());
        assert!(!stitcher.has_pending_step());
        assert_eq!(stitcher.finish().unwrap(), frame(0));
    }

    #[test]
    fn limits_preserve_the_pending_step_that_still_fits() {
        let page = document_page(400);
        let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
        let mut stitcher = DownwardStitcher::with_output_budget(frame(0), 192 * 4 * 260);
        stitcher.push(frame(45));
        stitcher.push(frame(90));
        assert!(stitcher.reached_output_limit());
        assert_eq!(stitcher.finish().unwrap().height(), 245);
    }

    #[test]
    fn removes_overlapping_rows() {
        let mut first = RgbaImage::new(100, 100);
        for y in 0..100 {
            image::imageops::replace(
                &mut first,
                &RgbaImage::from_pixel(100, 1, Rgba([y as u8, 2, 3, 255])),
                0,
                y,
            );
        }
        let mut second = RgbaImage::new(100, 100);
        for y in 0..100 {
            image::imageops::replace(
                &mut second,
                &RgbaImage::from_pixel(100, 1, Rgba([(y + 60) as u8, 2, 3, 255])),
                0,
                y,
            );
        }
        let output = stitch_downward(&[first, second]).expect("stitch succeeds");
        assert_eq!(output.height(), 160);
    }

    #[test]
    fn accepts_antialiasing_noise_in_otherwise_identical_rows() {
        let left = RgbaImage::from_pixel(20, 1, Rgba([120, 120, 120, 255]));
        let mut close = left.clone();
        close.put_pixel(3, 0, Rgba([121, 120, 119, 255]));
        close.put_pixel(4, 0, Rgba([119, 121, 120, 255]));
        let different = RgbaImage::from_pixel(20, 1, Rgba([100, 100, 100, 255]));

        assert!(row_comparison(&left, 0, &close, 0).score >= 0.9);
        assert!(row_comparison(&left, 0, &different, 0).score < 0.9);
    }

    #[test]
    fn stitches_small_movements_with_less_than_sixteen_pixel_shift() {
        let first = image::RgbaImage::from_fn(100, 100, |_, y| image::Rgba([y as u8, 40, 80, 255]));
        let second =
            image::RgbaImage::from_fn(100, 100, |_, y| image::Rgba([(y + 8) as u8, 40, 80, 255]));
        let output = stitch_downward(&[first, second]).expect("small scroll should stitch");
        assert_eq!(output.height(), 108);
    }

    #[test]
    fn relaxed_alignment_recovers_a_clean_vertical_scroll() {
        let width = 240;
        let height = 300;
        let page = |scroll: u32| {
            RgbaImage::from_fn(width, height, |x, y| {
                let page_y = y + scroll;
                let block = if page_y % 41 < 5 { 210 } else { 70 };
                Rgba([block, ((x / 11) % 8) as u8 * 24, (page_y / 9) as u8, 255])
            })
        };
        let first = page(0);
        let second = page(54);
        let step = find_scroll_step_relaxed(&first, &second, None, None)
            .expect("relaxed matcher finds the true scroll");
        assert!((step.delta as i32 - 54).abs() <= 1);
    }

    #[test]
    fn tolerates_fixed_browser_header_and_dynamic_pixels() {
        let header = 14;
        let shift = 32;
        let width = 120;
        let height = 100;
        let page = |scroll: u32, timestamp: u8| {
            RgbaImage::from_fn(width, height, |x, y| {
                if y < header {
                    if x == 3 && y == 3 {
                        Rgba([timestamp, 80, 120, 255])
                    } else {
                        Rgba([24, 31, 46, 255])
                    }
                } else {
                    let page_y = y + scroll;
                    Rgba([(page_y * 2) as u8, (x / 7) as u8, 180, 255])
                }
            })
        };

        let output =
            stitch_downward(&[page(0, 10), page(shift, 11)]).expect("fixed header must not fail");
        assert!((output.height() as i32 - (height + shift) as i32).abs() <= 1);
    }

    #[test]
    fn stitches_multiple_scroll_steps_in_a_fixed_header_page() {
        let width = 140;
        let height = 110;
        let header = 18;
        let frame = |scroll: u32| {
            RgbaImage::from_fn(width, height, |x, y| {
                if y < header {
                    Rgba([18, 38, 68, 255])
                } else {
                    let row = y + scroll;
                    Rgba([(row % 211) as u8, (x % 47) as u8, 155, 255])
                }
            })
        };

        let output = stitch_downward(&[frame(0), frame(29), frame(63), frame(91)])
            .expect("multiple scroll steps should stitch");
        assert_eq!(output.height(), height + 91);
    }

    #[test]
    fn trims_a_fixed_footer_without_losing_scrolling_content() {
        let width = 180;
        let height = 160;
        let header = 16;
        let footer = 30;
        let frame = |scroll: u32| {
            RgbaImage::from_fn(width, height, |x, y| {
                if y < header {
                    return Rgba([20, 34, 58, 255]);
                }
                if y >= height - footer {
                    let marker = ((x / 9) % 7) as u8 * 21;
                    return Rgba([marker, 52, 82, 255]);
                }
                let page_y = y + scroll;
                Rgba([
                    (page_y.wrapping_mul(7) % 251) as u8,
                    (x / 5) as u8,
                    (page_y / 3) as u8,
                    255,
                ])
            })
        };

        let output = stitch_downward(&[frame(0), frame(24), frame(48)])
            .expect("fixed footer should not prevent stitching");
        assert_eq!(output.height(), height + 48);
        assert_eq!(
            output.get_pixel(0, output.height() - 1),
            frame(48).get_pixel(0, height - 1)
        );
    }

    #[test]
    fn finishing_after_external_confirmation_appends_each_row_once() {
        let frame =
            |offset| RgbaImage::from_fn(100, 100, |_, y| Rgba([(y + offset) as u8, 2, 3, 255]));
        let mut stitcher = DownwardStitcher::new(frame(0));
        let next = frame(60);
        assert!(!stitcher.push(next.clone()));
        assert!(!stitcher.push(next.clone()));
        assert!(stitcher.append_with_delta(next.clone(), 60));
        assert!(!stitcher.append_with_delta(next, 60));
        assert_eq!(stitcher.matched_frames(), 1);
        let result = stitcher.finish().unwrap();
        assert_eq!(result.height(), 160);
        for y in 0..result.height() {
            assert_eq!(result.get_pixel(0, y).0, [y as u8, 2, 3, 255]);
        }
    }

    fn fixed_footer_frame(scroll: u32) -> RgbaImage {
        RgbaImage::from_fn(180, 160, |x, y| {
            if y < 16 {
                return Rgba([20, 34, 58, 255]);
            }
            if y >= 130 {
                return Rgba([((x / 9) % 7) as u8 * 21, 52, 82, 255]);
            }
            let row = y + scroll;
            Rgba([((row * 7) % 251) as u8, (x / 5) as u8, (row / 3) as u8, 255])
        })
    }

    #[test]
    fn recovered_frames_keep_sticky_footer_once_and_reject_impossible_deltas() {
        let first_frame = fixed_footer_frame(0);
        let mut stitcher = DownwardStitcher::new(first_frame.clone());
        assert!(stitcher.append_with_delta(fixed_footer_frame(24), 24));
        assert!(!stitcher.push(fixed_footer_frame(48)));
        assert!(stitcher.push(fixed_footer_frame(72)));
        assert_eq!(stitcher.output_height(), 232);
        assert!(!stitcher.append_with_delta(fixed_footer_frame(210), 138));
        let result = stitcher.finish().unwrap();
        assert_eq!(result.height(), 232);
        for y in 0..232 {
            let expected = if y < 130 {
                *first_frame.get_pixel(0, y)
            } else if y < 202 {
                Rgba([((y * 7) % 251) as u8, 0, (y / 3) as u8, 255])
            } else {
                Rgba([0, 52, 82, 255])
            };
            assert_eq!(*result.get_pixel(0, y), expected, "row {y}");
        }
    }

    #[test]
    fn a_late_footer_detection_trims_only_the_latest_output_tail() {
        let mut stitcher = DownwardStitcher::new(fixed_footer_frame(0));
        assert!(stitcher.append_step(
            fixed_footer_frame(24),
            ScrollStep {
                top_trim: 16,
                delta: 24,
                bottom_trim: 0,
                score: 0.0
            },
        ));
        let preserved_prefix = stitcher.output[..154 * 180 * 4].to_vec();
        assert!(stitcher.append_with_delta(fixed_footer_frame(48), 24));
        let result = stitcher.finish().unwrap();
        assert_eq!(result.height(), 208);
        assert_eq!(
            &result.as_raw()[..preserved_prefix.len()],
            &preserved_prefix
        );
    }

    #[test]
    fn keeps_a_detected_footer_trimmed_when_its_dynamic_edge_changes() {
        let width = 180;
        let height = 160;
        let footer = 30;
        let frame = |scroll: u32, phase: u8| {
            RgbaImage::from_fn(width, height, |x, y| {
                if y >= height - footer {
                    if y == height - footer && x < 16 {
                        return Rgba([phase, 52, 82, 255]);
                    }
                    return Rgba([((x / 9) % 7) as u8 * 21, 52, 82, 255]);
                }
                let page_y = y + scroll;
                Rgba([
                    (page_y.wrapping_mul(7) % 251) as u8,
                    (x / 5) as u8,
                    (page_y / 3) as u8,
                    255,
                ])
            })
        };

        let output = stitch_downward(&[frame(0, 1), frame(24, 1), frame(48, 190)])
            .expect("a changing footer edge must not corrupt stitched content");
        assert_eq!(output.height(), height + 48);
        assert_eq!(output.get_pixel(0, 135), frame(48, 190).get_pixel(0, 87));
    }

    #[test]
    fn a_non_scrolling_capture_returns_the_original_viewport() {
        let first = RgbaImage::from_fn(120, 180, |x, y| {
            Rgba([(y / 3) as u8, (x / 5) as u8, 90, 255])
        });
        let mut stitcher = DownwardStitcher::new(first.clone());
        assert!(!stitcher.push(first.clone()));
        assert!(!stitcher.push(first.clone()));
        let output = stitcher.finish().expect("static frames are a valid result");
        assert_eq!(output.dimensions(), first.dimensions());
        assert_eq!(output, first);
    }

    #[test]
    fn upward_bounce_does_not_duplicate_the_last_card_or_drop_the_pending_tail() {
        let page = RgbaImage::from_fn(160, 450, |x, y| {
            let ink = if y % 73 < 24 { (x + y * 7) as u8 } else { 245 };
            Rgba([ink, (y / 73) as u8 * 30, 90, 255])
        });
        let viewport = |offset| image::imageops::crop_imm(&page, 0, offset, 160, 200).to_image();
        let mut stitcher = DownwardStitcher::new(viewport(0));
        for offset in [64, 128, 192, 250, 230, 250, 250] {
            stitcher.push(viewport(offset));
        }
        assert_eq!(stitcher.finish().unwrap(), page);
        assert_eq!(
            scanline_translation(&viewport(250), &viewport(230)),
            Some(-20)
        );
        let mut tail = DownwardStitcher::new(viewport(250));
        assert!(!tail.append_with_delta(viewport(230), 20));
    }

    #[test]
    fn avoids_periodic_card_misalignment() {
        let width = 180;
        let height = 260;
        let header = 42;
        let frame = |scroll: u32| {
            RgbaImage::from_fn(width, height, |x, y| {
                if y < header {
                    return Rgba([20, 34, 58, 255]);
                }
                let page_y = y + scroll;
                let card = page_y / 120;
                let within_card = page_y % 120;
                let marker = if within_card < 24 {
                    (card as u8).wrapping_mul(47)
                } else {
                    ((within_card / 6) as u8).wrapping_mul(13)
                };
                Rgba([marker, (x / 9) as u8, 170, 255])
            })
        };

        let output = stitch_downward(&[frame(0), frame(108)])
            .expect("periodic cards should align by unique card markers");
        assert_eq!(output.height(), height + 108);
    }

    #[test]
    fn skips_an_unmatched_frame_and_continues() {
        let page = |offset: u32| {
            RgbaImage::from_fn(100, 100, |_, y| Rgba([(offset + y) as u8, 40, 80, 255]))
        };
        let unrelated = RgbaImage::from_fn(100, 100, |x, y| {
            Rgba([(x * 3) as u8, (y * 5) as u8, 10, 255])
        });

        let output = stitch_downward(&[page(0), unrelated, page(24)])
            .expect("later valid frame should still be stitched");
        assert_eq!(output.height(), 124);
    }

    #[test]
    fn ignores_animation_without_vertical_scroll() {
        let frame = |timestamp: u8| {
            RgbaImage::from_fn(180, 220, |x, y| {
                let glyph = ((x / 7 + y / 13) % 5) as u8;
                let changed = if x < 4 && y < 4 { timestamp } else { 0 };
                Rgba([
                    34_u8.saturating_add(glyph * 18).saturating_add(changed),
                    (y / 3) as u8,
                    (x / 5) as u8,
                    255,
                ])
            })
        };
        let first = frame(10);
        let second = frame(190);
        let mut stitcher = DownwardStitcher::new(first);
        assert!(!stitcher.push(second));
        assert_eq!(stitcher.current_frame().height(), 220);
    }

    #[test]
    fn ignores_a_one_pixel_repaint_as_scroll() {
        let first = RgbaImage::from_fn(180, 220, |x, y| {
            let mut value = u64::from(y).wrapping_add(0x9E37_79B9_7F4A_7C15);
            value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
            Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
        });
        let one_pixel_shift = RgbaImage::from_fn(180, 220, |x, y| {
            let source_y = y.saturating_add(1).min(219);
            let mut value = u64::from(source_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
            value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
            Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
        });
        let mut stitcher = DownwardStitcher::new(first.clone());
        assert!(
            !stitcher.push(one_pixel_shift),
            "one-pixel repaint matched as {:?}",
            stitcher.last_match()
        );
        assert_eq!(
            stitcher.finish().expect("static capture").dimensions(),
            first.dimensions()
        );
    }

    #[test]
    fn requires_a_second_frame_before_committing_a_scroll_step() {
        let page = |scroll: u32| {
            RgbaImage::from_fn(180, 220, |x, y| {
                let page_y = y + scroll;
                let mut value = u64::from(page_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
                value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
                Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
            })
        };
        let mut stitcher = DownwardStitcher::new(page(0));
        assert!(!stitcher.push(page(12)));
        assert_eq!(stitcher.matched_frames(), 0);
        assert!(stitcher.push(page(24)));
        assert_eq!(stitcher.matched_frames(), 2);
        let output = stitcher.finish().expect("confirmed scroll stitches");
        assert_eq!(output.height(), 244);
    }

    #[test]
    fn finish_seals_a_verified_pending_tail() {
        let page = |scroll: u32| {
            RgbaImage::from_fn(180, 220, |x, y| {
                let page_y = y + scroll;
                let mut value = u64::from(page_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
                value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                value ^= u64::from(x).wrapping_mul(0x94D0_49BB_1331_11EB);
                Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
            })
        };
        let mut stitcher = DownwardStitcher::new(page(0));
        assert!(!stitcher.push(page(32)));
        assert_eq!(stitcher.matched_frames(), 0);

        let output = stitcher.finish().expect("pending final frame is sealed");
        assert_eq!(output.height(), 252);
    }

    #[test]
    fn preview_is_bounded_and_does_not_consume_the_stitcher() {
        let frame = RgbaImage::from_fn(240, 320, |x, y| {
            Rgba([(x % 255) as u8, (y % 255) as u8, 130, 255])
        });
        let stitcher = DownwardStitcher::new(frame);
        let preview = stitcher.preview(120, 80).expect("preview renders");
        assert!(preview.width() <= 120);
        assert!(preview.height() <= 80);
        assert_eq!(
            stitcher
                .finish()
                .expect("stitcher remains valid")
                .dimensions(),
            (240, 320)
        );
    }

    #[test]
    fn byte_budget_stops_before_growing_the_buffer_past_the_limit() {
        let page =
            |offset| RgbaImage::from_fn(100, 100, |_, y| Rgba([(y + offset) as u8, 0, 0, 255]));
        let budget = 140 * 100 * 4;
        let mut stitcher = DownwardStitcher::with_output_budget(page(0), budget);
        assert!(stitcher.append_with_delta(page(24), 24));
        assert!(!stitcher.reached_output_limit());
        assert!(!stitcher.append_with_delta(page(44), 20));
        assert!(stitcher.reached_output_limit());
        assert!(stitcher.output.capacity() <= budget);
        let full_preview = stitcher.preview(100, 140).unwrap();
        assert_eq!(full_preview.height(), 124);
        let result = stitcher.finish().unwrap();
        assert_eq!(result, full_preview);
        assert_eq!(result.get_pixel(0, 123).0, [123, 0, 0, 255]);
    }

    #[test]
    fn expected_delta_guides_a_large_scroll() {
        let width = 240;
        let height = 360;
        let expected = 132;
        let page = |scroll: u32| {
            RgbaImage::from_fn(width, height, |x, y| {
                let page_y = y + scroll;
                let row = page_y.wrapping_mul(0x9E37_79B9).rotate_left(13);
                let column = x.wrapping_mul(0x85EB_CA77).rotate_left(7);
                Rgba([
                    (row ^ column) as u8,
                    ((row >> 8) ^ column) as u8,
                    (page_y / 5) as u8,
                    255,
                ])
            })
        };
        let mut stitcher = DownwardStitcher::new(page(0));
        stitcher.set_expected_delta(-(expected as i32));
        assert!(!stitcher.push(page(expected)));
        stitcher.set_expected_delta(-(expected as i32));
        assert!(stitcher.push(page(expected * 2)));
        assert!(stitcher
            .last_match()
            .is_some_and(|(delta, _)| delta == expected));
        assert_eq!(
            stitcher
                .finish()
                .expect("expected scroll stitches")
                .height(),
            height + expected * 2
        );
    }

    #[test]
    fn expected_travel_recovers_a_shallow_low_overlap_step() {
        let width = 240;
        let height = 360;
        let expected = 280;
        let page = |scroll: u32| {
            RgbaImage::from_fn(width, height, |x, y| {
                let page_y = y + scroll;
                let row = page_y.wrapping_mul(0x9E37_79B9).rotate_left(13);
                let column = x.wrapping_mul(0x85EB_CA77).rotate_left(7);
                let value = row ^ column ^ (page_y / 7);
                Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
            })
        };
        let first = page(0);
        let second = page(expected);
        assert!(minimum_overlap(height) < height - expected);
        let step = find_expected_low_overlap_step(&first, &second, Some(expected), None)
            .expect("expected travel should recover the shallow overlap");
        assert_eq!(step.delta, expected);
    }

    #[test]
    fn can_resynchronize_after_a_large_unmatched_jump() {
        let mut random = 0x1234_5678_u32;
        let unrelated = RgbaImage::from_fn(120, 160, |x, y| {
            random ^= random << 13;
            random ^= random >> 17;
            random ^= random << 5;
            let noise = (random as u8).wrapping_add((x * 17 + y * 31) as u8);
            Rgba([noise, noise.wrapping_mul(3), (x / 4) as u8, 255])
        });
        let page = |offset: u32| {
            RgbaImage::from_fn(120, 160, |x, y| {
                Rgba([
                    ((offset + y) * 3) as u8,
                    ((x / 5) as u8).wrapping_mul(17),
                    90,
                    255,
                ])
            })
        };
        let mut stitcher = DownwardStitcher::new(page(0));
        assert!(!stitcher.push(unrelated));
        assert!(stitcher.resync(page(220)));
        assert_eq!(stitcher.resynchronizations(), 1);
        assert!(!stitcher.push(page(250)));
        assert!(stitcher.push(page(280)));
        assert_eq!(
            stitcher.finish().expect("stitch after resync").height(),
            220
        );
    }

    #[test]
    fn appends_a_vision_confirmed_thin_overlap() {
        let page = |offset: u32| {
            RgbaImage::from_fn(64, 120, |x, y| {
                Rgba([((offset + y) * 3) as u8, (x * 5) as u8, 90, 255])
            })
        };
        let mut stitcher = DownwardStitcher::new(page(0));
        assert!(stitcher.append_with_delta(page(100), 100));
        assert_eq!(stitcher.matched_frames(), 1);
        assert_eq!(stitcher.finish().expect("forced append").height(), 220);
    }

    #[test]
    fn a_gap_cannot_splice_unrelated_rows_before_the_user_scrolls_back() {
        let page = document_page(1400);
        let frame = |y| image::imageops::crop_imm(&page, 0, y, 192, 200).to_image();
        let mut stitcher = DownwardStitcher::new(frame(0));
        for y in [80, 160, 840, 905, 970, 1040, 1120] {
            stitcher.push(frame(y));
        }
        assert_eq!(stitcher.output_height(), 360);
        assert!(stitcher.resynchronizations() > 0);
        for y in [
            80, 160, 240, 320, 400, 480, 560, 640, 720, 800, 880, 960, 1040, 1120, 1200,
        ] {
            stitcher.push(frame(y));
        }
        assert_eq!(stitcher.resynchronizations(), 0);
        assert!(stitcher.finish().unwrap() == page);
    }

    #[test]
    fn recovers_later_motion_after_consecutive_frames_miss_the_old_anchor() {
        let width = 240;
        let height = 300;
        let page = |scroll: u32, phase: u8| {
            RgbaImage::from_fn(width, height, |x, y| {
                let page_y = y + scroll;
                let mut value = u64::from(page_y).wrapping_add(0x9E37_79B9_7F4A_7C15);
                value = (value ^ (value >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                value = (value ^ (value >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
                value ^= value >> 31;
                value ^= u64::from(x).wrapping_mul(0x9E37_79B9);
                if x < 3 && y < 3 {
                    value ^= u64::from(phase).wrapping_mul(0xD6E8_FEB8_6659_FD93);
                }
                Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
            })
        };

        let first = page(0, 0);
        let jumped = page(620, 1);
        let unexpected =
            find_scroll_step(&first, &jumped, None, scanline_translation(&first, &jumped));
        assert!(unexpected.is_none(), "large jump matched: {unexpected:?}");
        let mut stitcher = DownwardStitcher::new(first);
        assert!(!stitcher.push(jumped));
        assert!(!stitcher.push(page(640, 2)));
        assert!(!stitcher.push(page(660, 3)));
        assert_eq!(
            stitcher.resynchronizations(),
            1,
            "a non-overlapping initial jump must report the gap"
        );
        assert!(!stitcher.push(page(690, 4)));
        assert!(!stitcher.push(page(720, 5)));
        assert_eq!(stitcher.output_height(), height);
        assert!(!stitcher.push(page(30, 6)));
        assert!(stitcher.push(page(60, 7)));
        assert_eq!(stitcher.resynchronizations(), 0);

        let output = stitcher.finish().expect("later frames recover");
        assert_eq!(output.height(), height + 60);
    }

    #[test]
    #[ignore = "uses real browser screenshots supplied through ETCH_STITCH_TEST_FRAMES"]
    fn stitches_real_browser_frames_from_environment() {
        let paths = std::env::var("ETCH_STITCH_TEST_FRAMES")
            .expect("set ETCH_STITCH_TEST_FRAMES to comma-separated image paths");
        // Stream long replays instead of keeping every uncompressed frame.
        let mut frames = paths.split(',').map(|path| {
            let bytes = std::fs::read(path).expect("read browser frame");
            image::load_from_memory(&bytes)
                .expect("decode browser frame")
                .into_rgba8()
        });
        let first = frames.next().expect("initial viewport");
        let initial_height = first.height();
        let expected_delta = std::env::var("ETCH_STITCH_EXPECTED_DELTA")
            .ok()
            .and_then(|value| value.parse::<u32>().ok());
        let mut stitcher = DownwardStitcher::new(first);
        for frame in frames {
            if let Some(expected_delta) = expected_delta {
                stitcher.set_expected_delta(expected_delta as i32);
            }
            stitcher.push(frame);
        }
        let output = stitcher
            .finish()
            .expect("real browser frames should stitch");
        assert!(output.height() > initial_height);
        if let Ok(path) = std::env::var("ETCH_STITCH_REFERENCE") {
            let expected = image::open(path).unwrap().to_rgba8();
            assert_eq!(output.dimensions(), expected.dimensions());
            for (i, (a, b)) in output.rows().zip(expected.rows()).enumerate() {
                assert!(a.eq(b), "first different row: {i}");
            }
        }
        if let Ok(result_path) = std::env::var("ETCH_STITCH_TEST_OUTPUT") {
            output.save(result_path).expect("save stitched output");
        }
    }

    #[test]
    #[ignore = "manual performance regression for a Retina-sized browser viewport"]
    fn benchmark_large_frame_matching() {
        let width = 1_600;
        let height = 1_200;
        let frame = |scroll: u32| {
            RgbaImage::from_fn(width, height, |x, y| {
                let page_y = y + scroll;
                let row = page_y.wrapping_mul(0x9E37_79B9).rotate_left(13);
                let column = x.wrapping_mul(0x85EB_CA77).rotate_left(7);
                let value = row ^ column ^ (page_y / 7);
                Rgba([value as u8, (value >> 8) as u8, (value >> 16) as u8, 255])
            })
        };
        let mut stitcher = DownwardStitcher::new(frame(0));
        let first_scroll = frame(180);
        let second_scroll = frame(360);
        let started = std::time::Instant::now();
        assert!(!stitcher.push(first_scroll));
        assert!(stitcher.push(second_scroll));
        assert_eq!(stitcher.output_height(), 1_560);
        eprintln!("1600x1200 two-frame match: {:?}", started.elapsed());
    }
}
