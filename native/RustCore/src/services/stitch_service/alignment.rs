//! All candidates arrive in document order. Only this module decides
//! whether an offset has enough supporting pixels to form a seam.
use super::{ScrollStep, MIN_MEANINGFUL_DELTA};
use image::RgbaImage;

const MIN_MATCH_SCORE: f32 = 0.82;
const ROW_SAMPLES: u32 = 36;
const COLUMN_SAMPLES: u32 = 64;
const MIN_CONTENT_OVERLAP: u32 = 24;
const MIN_FIXED_BAND: u32 = 6;
const PATCH_ROWS: u32 = 20;
const PATCH_HEIGHT: u32 = 5;
const PATCH_COLUMNS: usize = 64;
const MIN_PATCH_SCORE: f32 = 0.88;
const MIN_RELAXED_SCORE: f32 = 0.88;
const MIN_DISTINCT_DELTA_MARGIN: f32 = 0.012;
const MAX_PATCH_CANDIDATES: usize = 24;

#[derive(Clone, Copy)]
pub(super) enum Evidence {
    // Distributed row correspondences already identify the motion.
    Correspondence,
    // Structural search and Vision both need independent overlap checks.
    Estimate(f32),
}

pub(super) fn verify_step(
    upper: &RgbaImage,
    lower: &RgbaImage,
    delta: u32,
    evidence: Evidence,
) -> Option<ScrollStep> {
    let height = upper.height();
    if upper.dimensions() != lower.dimensions()
        || upper.width() == 0
        || delta < MIN_MEANINGFUL_DELTA
        || delta >= height
    {
        return None;
    }
    let step = ScrollStep {
        top_trim: detect_fixed_edge(upper, lower, true),
        bottom_trim: detect_fixed_edge(upper, lower, false),
        delta,
        score: match evidence {
            Evidence::Correspondence => 1.0,
            Evidence::Estimate(score) => score,
        },
    };
    if height - delta <= step.top_trim + step.bottom_trim
        || has_split_motion(upper, lower, step)
        || (matches!(evidence, Evidence::Estimate(_)) && !overlap_agrees(upper, lower, step))
    {
        return None;
    }
    Some(step)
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
    samples: Vec<(u32, u8)>,
    is_informative: bool,
}

pub(super) struct OffsetVerificationPlan<'a> {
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
            let mut edges = Vec::new();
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
                edges.push((x, value));
                if value.abs_diff(pixel_luma(previous.get_pixel(x, y).0)) <= 6 {
                    unchanged += 1;
                }
            }
            let spread = (maximum - minimum).max(vertical_change);
            if samples == 0 || spread < 12 {
                continue;
            }
            let stayed_ratio = unchanged as f32 / edges.len().max(1) as f32;
            rows.push(VerificationRow {
                y,
                is_informative: edges.len() >= 3 && stayed_ratio < 0.8,
                samples: edges,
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
            rows_with_content += 1;
            if !row.is_informative {
                continue;
            }
            informative_rows += 1;
            let matching_columns = row
                .samples
                .iter()
                .filter(|(x, value)| {
                    pixel_luma(self.previous.get_pixel(*x, row.y + offset).0).abs_diff(*value) <= 24
                })
                .count();
            if matching_columns as f32 / row.samples.len() as f32 >= 0.8 {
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
    // A repeated template can occupy nearly all the pixels. Require the
    // detail to agree locally too, so identical titles and white margins
    // cannot outvote an entire column of different record identifiers.
    const BANDS: usize = 16;
    let mut detail = [(0_u32, 0_u32); BANDS];
    let mut low = u8::MAX;
    let mut high = 0;
    let inset = (b.width() / 50).max(2);
    for y in (start..end - 2).step_by(((end - start) / 160).max(1) as usize) {
        for x in (inset..b.width().saturating_sub(inset)).step_by((b.width() / 192).max(1) as usize)
        {
            let old = &a.get_pixel(x, y + step.delta).0;
            let new = &b.get_pixel(x, y).0;
            let error = distance(old, new);
            samples += 1;
            consistent += u32::from(error <= 10);
            let luma = pixel_luma(*new);
            low = low.min(luma);
            high = high.max(luma);
            if error > 28
                || distance(new, &b.get_pixel(x + 2, y + 2).0) >= 12
                || distance(old, &a.get_pixel(x + 2, y + step.delta + 2).0) >= 12
            {
                let (count, aligned) = &mut detail[x as usize * BANDS / b.width() as usize];
                *count += 1;
                *aligned += u32::from(error <= 28);
            }
        }
    }
    let mut edges = 0;
    let mut aligned_edges = 0;
    for (count, aligned) in detail {
        if count >= 16 && aligned * 3 < count * 2 {
            return false;
        }
        edges += count;
        aligned_edges += aligned;
    }
    samples > 0
        && consistent * 100 >= samples * 88
        && if edges >= 8 {
            aligned_edges * 100 >= edges * 75
        } else {
            high.saturating_sub(low) >= 8 && consistent * 100 >= samples * 98
        }
}

// ScreenCaptureKit can deliver a partial WebKit tile update. A travelling
// block of text can win an otherwise exact vote while the adjacent columns
// still show the previous viewport. Check for a broad, textured, stationary
// region that contradicts the proposed offset. Ignore flat space and badges.
fn has_split_motion(upper: &RgbaImage, lower: &RgbaImage, step: ScrollStep) -> bool {
    let height = upper.height();
    let start = step.top_trim.max(height / 10);
    let end = height.saturating_sub(step.bottom_trim.max(height / 10) + step.delta);
    if frozen_edge_region(upper, lower, step) {
        return true;
    }
    if end <= start + 12 {
        return false;
    }
    let mut adjacent = 0;
    let width = upper.width();
    for band in 0..16 {
        let mut differing = 0;
        let mut stationary = 0;
        for y in (start..end).step_by(((end - start) / 48).max(1) as usize) {
            for sample in 0..6 {
                let x = ((band * 6 + sample) * width + width / 2) / 96;
                let pixel = |image: &RgbaImage, row| pixel_luma(image.get_pixel(x, row).0);
                let a = pixel(upper, y + step.delta);
                let b = pixel(lower, y);
                if a.abs_diff(b) < 20 {
                    continue;
                }
                differing += 1;
                if pixel(upper, y).abs_diff(b) <= 5 && pixel(lower, y + step.delta).abs_diff(a) <= 5
                {
                    stationary += 1;
                }
            }
        }
        if differing >= 8 && stationary * 10 >= differing * 9 {
            adjacent += 1;
            if adjacent >= 3 {
                return true;
            }
        } else {
            adjacent = 0;
        }
    }
    false
}

// A partial update can fall outside the shared region at any horizontal
// position. Slide a window across both exposed edges. Frozen texture only
// contradicts motion if the same columns are scrolling in the body.
// The sampling budget is independent of image width.
fn frozen_edge_region(a: &RgbaImage, b: &RgbaImage, step: ScrollStep) -> bool {
    let (width, height) = a.dimensions();
    let depth = step.delta.min(height / 8).min(72);
    const TEXT_ROWS: usize = 8;
    if depth < (TEXT_ROWS as u32 * 2) || width < 120 {
        return false;
    }
    let span = width / 5;
    let step_x = (span / 72).max(1) as usize;
    let frozen_text = |left: u32, top: bool| {
        let mut detailed_rows = 0;
        for offset in (0..depth).step_by(2) {
            let y = if top {
                step.top_trim + offset
            } else {
                height - 1 - step.bottom_trim - offset
            };
            let mut dark = 255;
            let mut light = 0;
            for x in (left..left + span).step_by(step_x) {
                let luma = pixel_luma(a.get_pixel(x, y).0);
                if luma.abs_diff(pixel_luma(b.get_pixel(x, y).0)) > 4 {
                    return false;
                }
                dark = dark.min(luma);
                light = light.max(luma);
            }
            detailed_rows += usize::from(light - dark > 36);
            if detailed_rows >= TEXT_ROWS {
                return true;
            }
        }
        false
    };
    // Overlapping windows prevent a tile crossing a grid line from
    // disappearing between probes. Include both margins even on odd widths.
    for index in 0..=12 {
        let left = ((width - span) as u64 * index / 12) as u32;
        if !frozen_text(left, true) && !frozen_text(left, false) {
            continue;
        }
        let mut moving_rows = 0;
        for y in (height / 4..height * 3 / 4).step_by((height / 80).max(1) as usize) {
            for x in (left..left + span).step_by(step_x) {
                if pixel_luma(a.get_pixel(x, y).0).abs_diff(pixel_luma(b.get_pixel(x, y).0)) > 24 {
                    moving_rows += 1;
                    break;
                }
            }
        }
        if moving_rows >= 8 {
            return true;
        }
    }
    false
}

pub(super) fn patch_step(
    previous: &RgbaImage,
    next: &RgbaImage,
    preferred_delta: Option<u32>,
) -> Option<ScrollStep> {
    if previous.dimensions() != next.dimensions() {
        return None;
    }
    let height = previous.height();
    let minimum_overlap = minimum_overlap(height);
    if height < minimum_overlap * 3 {
        return None;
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
    let detected_bottom = detect_fixed_edge(previous, next, false);
    let verifier = OffsetVerificationPlan::new(previous, next);
    let bottom_candidates = if detected_bottom >= MIN_FIXED_BAND {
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
    verify_step(
        previous,
        next,
        refined.delta,
        Evidence::Estimate(refined.score),
    )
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
pub(super) fn find_expected_low_overlap_step(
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

#[cfg(test)]
pub(super) fn find_scroll_step_relaxed(
    previous: &RgbaImage,
    next: &RgbaImage,
    preferred_delta: Option<u32>,
    verifier: Option<&OffsetVerificationPlan>,
) -> Option<ScrollStep> {
    if previous.dimensions() != next.dimensions() {
        return None;
    }
    let detected_top = detect_fixed_top(previous, next);
    let detected_bottom = detect_fixed_edge(previous, next, false);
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
    let bottom_candidates = if detected_bottom >= MIN_FIXED_BAND {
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
            let coarse = (1..=max_delta).step_by(coarse_step as usize);
            let selected = preferred_delta
                .filter(|delta| *delta > 0 && *delta <= max_delta)
                .unwrap_or(1);
            let nearby = selected.saturating_sub(coarse_step).max(1)
                ..=selected.saturating_add(coarse_step).min(max_delta);
            for delta in coarse.chain(nearby.filter(|&v| !(v - 1).is_multiple_of(coarse_step))) {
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
    let best = candidates
        .iter()
        .copied()
        .reduce(|a, b| if b.score > a.score { b } else { a })?;
    let has_ambiguous_distinct_shift = candidates.iter().any(|candidate| {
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

pub(super) fn minimum_overlap(height: u32) -> u32 {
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
pub(super) fn content_changed(
    previous: &RgbaImage,
    next: &image::ImageBuffer<image::Rgba<u8>, impl std::ops::Deref<Target = [u8]>>,
    per_mille: u64,
) -> bool {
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
fn solid_edge_height(a: &RgbaImage, b: &RgbaImage, limit: u32, top: bool) -> Option<u32> {
    let height = a.height();
    let columns = a.width().min(COLUMN_SAMPLES);
    if columns < 8 || height == 0 {
        return None;
    }
    let edge = |n| if top { n } else { height - 1 - n };
    let color = a.get_pixel(a.width() / 2, edge(0)).0;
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
        let y = edge(n);
        let old = fraction(a, y);
        let new = fraction(b, y);
        if old < 72 || new < 72 {
            return (n >= MIN_FIXED_BAND && old < 25 && new < 25).then_some(n);
        }
    }
    None
}

pub(super) fn detect_fixed_edge(previous: &RgbaImage, next: &RgbaImage, top: bool) -> u32 {
    let height = previous.height().min(next.height());
    let limit = height / 3;
    if limit < MIN_FIXED_BAND {
        return 0;
    }
    if let Some(rows) = solid_edge_height(previous, next, limit, top) {
        return rows;
    }
    let mut matching_rows = 0_u32;
    let mut active_rows = 0_u32;
    for n in 0..limit {
        let y = if top { n } else { height - 1 - n };
        let comparison = row_comparison(previous, y, next, y);
        if comparison.score < 0.965 {
            break;
        }
        matching_rows += 1;
        if comparison.activity >= 0.035 {
            active_rows += 1;
        }
    }
    if matching_rows < MIN_FIXED_BAND {
        return 0;
    }
    // An opaque, flat bar has no internal texture. Require a strong edge
    // at the same boundary on both frames to distinguish it from whitespace.
    let boundary = if top {
        matching_rows
    } else {
        height - matching_rows
    };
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

pub(super) struct RowComparison {
    pub(super) score: f32,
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

pub(super) fn row_comparison(a: &RgbaImage, y_a: u32, b: &RgbaImage, y_b: u32) -> RowComparison {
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
